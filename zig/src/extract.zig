const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Ast = std.zig.Ast;
const Io = std.Io;
const model = @import("model.zig");

const Model = model.Model;
const Gpa = model.Gpa;

const Ctrl = struct {
    node: Ast.Node.Index,
    start: u32,
    end: u32,
    depth: u32 = 0,
    is_if: bool = false,
};

fn isControlTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .if_simple, .@"if", .while_simple, .while_cont, .@"while", .for_simple, .@"for", .@"switch", .switch_comma, .@"catch" => true,
        else => false,
    };
}

fn lessBySize(_: void, a: Ctrl, b: Ctrl) bool {
    // Outer control-flow nodes span more source; process them before children.
    return (a.end - a.start) > (b.end - b.start);
}

fn isElseIf(ast: *const Ast, parent: Ast.Node.Index, child: Ast.Node.Index) bool {
    const info = ast.fullIf(parent) orelse return false;
    const else_expr = info.ast.else_expr.unwrap() orelse return false;
    return else_expr == child;
}

/// Maximum control-flow nesting inside [start, end], ignoring struct/array
/// literal braces. Else-if chains count as the same level.
fn nestingDepth(ast: *const Ast, start: u32, end: u32) u32 {
    var nested_fns: std.ArrayList(struct { start: u32, end: u32 }) = .empty;
    const gpa = std.heap.page_allocator;
    defer nested_fns.deinit(gpa);

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const s = model.spanStart(ast, node);
        const e = model.spanEnd(ast, node);
        if (s > start and e < end) {
            nested_fns.append(gpa, .{ .start = s, .end = e }) catch {};
        }
    }

    var list: std.ArrayList(Ctrl) = .empty;
    defer list.deinit(gpa);

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (!isControlTag(tag)) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const s = model.spanStart(ast, node);
        const e = model.spanEnd(ast, node);
        if (s < start or e > end) continue;
        var skip = false;
        for (nested_fns.items) |nf| {
            if (s >= nf.start and e <= nf.end) {
                skip = true;
                break;
            }
        }
        if (skip) continue;
        list.append(gpa, .{
            .node = node,
            .start = s,
            .end = e,
            .is_if = tag == .@"if" or tag == .if_simple,
        }) catch {};
    }

    mem.sort(Ctrl, list.items, {}, lessBySize);
    var max: u32 = 0;
    for (list.items, 0..) |*item, i| {
        var best_parent: ?*const Ctrl = null;
        for (list.items[0..i]) |*candidate| {
            if (candidate.start <= item.start and candidate.end >= item.end) {
                if (best_parent == null or candidate.depth > best_parent.?.depth) {
                    best_parent = candidate;
                }
            }
        }
        if (best_parent) |parent| {
            if (item.is_if and parent.is_if and isElseIf(ast, parent.node, item.node)) {
                item.depth = parent.depth;
            } else {
                item.depth = parent.depth + 1;
            }
        } else {
            item.depth = 1;
        }
        if (item.depth > max) max = item.depth;
    }
    return max;
}

fn isContainerTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

const Container = struct {
    node: Ast.Node.Index,
    name: []const u8,
    start: u32,
    end: u32,
    type_id: u32,
    has_allocator_field: bool = false,
    has_io_field: bool = false,
    is_pub: bool = false,
};

fn containerFor(containers: []Container, start: u32, end: u32) ?*Container {
    var best: ?*Container = null;
    for (containers) |*c| {
        if (start >= c.start and end <= c.end) {
            if (best == null or (c.end - c.start) < (best.?.end - best.?.start)) best = c;
        }
    }
    return best;
}

fn collectContainers(model_ptr: *Model, ast: *const Ast, source: []const u8, file_idx: u32, test_spans: []const TestSpan) ![]Container {
    const gpa = model_ptr.gpa;
    const Decl = struct { name: []const u8, is_pub: bool };
    var names: std.AutoHashMapUnmanaged(u32, Decl) = .empty;
    defer names.deinit(gpa);

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const vd = ast.fullVarDecl(node) orelse continue;
        const init = vd.ast.init_node.unwrap() orelse continue;
        if (!isContainerTag(ast.nodeTag(init))) continue;
        const is_pub = vd.ast.mut_token > 0 and
            mem.eql(u8, ast.tokenSlice(vd.ast.mut_token - 1), "pub");
        try names.put(gpa, @backingInt(init), .{
            .name = ast.tokenSlice(vd.ast.mut_token + 1),
            .is_pub = is_pub,
        });
    }

    var list: std.ArrayList(Container) = .empty;
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (!isContainerTag(tag)) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const decl = names.get(@backingInt(node)) orelse continue;
        const name = decl.name;
        const start = model.spanStart(ast, node);
        const type_id: u32 = @intCast(model_ptr.types.items.len);
        try model_ptr.types.append(gpa, .{
            .name = name,
            .file = file_idx,
            .line = Model.lineOf(source, start),
            .start = start,
            .end = model.spanEnd(ast, node),
            .is_pub = decl.is_pub,
            .in_test = insideNamedTestSpan(test_spans, start),
        });
        try model_ptr.files.items[file_idx].type_names.put(gpa, name, type_id);
        try model_ptr.files.items[file_idx].types.append(gpa, type_id);
        try list.append(gpa, .{
            .node = node,
            .name = name,
            .start = start,
            .is_pub = decl.is_pub,
            .end = model.spanEnd(ast, node),
            .type_id = type_id,
        });
    }

    // Qualified identity: link each type to its innermost enclosing named
    // container so same-named types in different parents stay distinct.
    for (list.items) |c| {
        var best: ?*const Container = null;
        for (list.items) |*other| {
            if (other.type_id == c.type_id) continue;
            if (c.start < other.start or c.end > other.end) continue;
            if (other.end - other.start <= c.end - c.start) continue;
            if (best == null or (other.end - other.start) < (best.?.end - best.?.start)) best = other;
        }
        model_ptr.types.items[c.type_id].parent = if (best) |b| b.type_id else null;
    }

    // Effective visibility: a syntactic `pub` nested inside a non-pub
    // container is not public API. Process widest spans first so enclosing
    // containers are already resolved when their members are checked.
    {
        const order = try gpa.alloc(u32, list.items.len);
        defer gpa.free(order);
        for (0..order.len) |i| order[i] = @intCast(i);
        mem.sort(u32, order, list.items, struct {
            fn less(containers: []Container, a: u32, b: u32) bool {
                return (containers[a].end - containers[a].start) > (containers[b].end - containers[b].start);
            }
        }.less);
        const effective = try gpa.alloc(bool, list.items.len);
        defer gpa.free(effective);
        for (order) |idx| {
            const c = list.items[idx];
            var eff = c.is_pub;
            if (eff) {
                for (list.items, 0..) |other, oi| {
                    if (oi == idx) continue;
                    if (c.start >= other.start and c.end <= other.end and !effective[oi]) {
                        // Only strictly enclosing containers count; equal-span
                        // duplicates were already resolved by sort order.
                        if (other.end - other.start > c.end - c.start) eff = false;
                    }
                }
            }
            effective[idx] = eff;
            model_ptr.types.items[c.type_id].is_pub = eff;
        }
    }

    var anonymous: std.ArrayList(struct { start: u32, end: u32 }) = .empty;
    defer anonymous.deinit(gpa);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (!isContainerTag(tag)) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        if (names.contains(@backingInt(node))) continue;
        try anonymous.append(gpa, .{ .start = model.spanStart(ast, node), .end = model.spanEnd(ast, node) });
    }

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .container_field_init, .container_field_align, .container_field => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const field = ast.fullContainerField(node) orelse continue;
        const type_expr = field.ast.type_expr.unwrap() orelse continue;
        const field_type = model.tokenTextRange(ast, type_expr, source);
        const field_start = model.spanStart(ast, node);
        const field_end = model.spanEnd(ast, node);
        const container = containerFor(list.items, field_start, field_end) orelse continue;
        // Fields of an anonymous container (`inner: union(enum) { x: u8 }`)
        // belong to that container, not to the named one around it.
        var in_anonymous = false;
        for (anonymous.items) |span| {
            if (field_start >= span.start and field_end <= span.end and
                span.start >= container.start and span.end <= container.end)
            {
                in_anonymous = true;
                break;
            }
        }
        if (in_anonymous) continue;
        if (looksAllocator(field_type)) container.has_allocator_field = true;
        if (looksIoType(field_type)) container.has_io_field = true;

        const field_id: u32 = @intCast(model_ptr.fields.items.len);
        try model_ptr.fields.append(gpa, .{
            .name = ast.tokenSlice(ast.nodeMainToken(node)),
            .type_text = field_type,
            .container = container.name,
            .file = file_idx,
            .line = Model.lineOf(source, model.spanStart(ast, node)),
            .default_text = if (field.ast.value_expr.unwrap()) |value_expr|
                mem.trim(u8, model.tokenTextRange(ast, value_expr, source), " \t\r\n")
            else
                null,
            .is_pointer = mem.findScalar(u8, field_type, '*') != null,
            .is_slice = mem.startsWith(u8, mem.trimStart(u8, field_type, " \t"), "["),
            .is_allocator = looksAllocator(field_type),
            .is_io = looksIoType(field_type),
        });
        try model_ptr.types.items[container.type_id].fields.append(gpa, field_id);
    }

    return list.toOwnedSlice(gpa);
}

const ContainerSpan = struct { start: u32, end: u32 };

/// Spans of every container node, named or anonymous. A function outside all
/// of them is declared at file scope.
fn collectContainerSpans(gpa: Gpa, ast: *const Ast) ![]ContainerSpan {
    var list: std.ArrayList(ContainerSpan) = .empty;
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (!isContainerTag(tag)) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        try list.append(gpa, .{ .start = model.spanStart(ast, node), .end = model.spanEnd(ast, node) });
    }
    return list.toOwnedSlice(gpa);
}

fn insideAnyContainer(spans: []const ContainerSpan, start: u32, end: u32) bool {
    for (spans) |span| {
        if (start >= span.start and end <= span.end) return true;
    }
    return false;
}

/// Records whether the file is itself a struct (top-level fields or a
/// file-scope `const Self = @This();`) and every `@This()` alias with the
/// container it names. Aliases declared inside anonymous containers are
/// skipped: their type has no name to resolve calls against.
fn collectRootInfo(
    model_ptr: *Model,
    ast: *const Ast,
    file_idx: u32,
    containers: []const Container,
    spans: []const ContainerSpan,
) !void {
    const gpa = model_ptr.gpa;
    const file = &model_ptr.files.items[file_idx];

    for (ast.rootDecls()) |decl| {
        switch (ast.nodeTag(decl)) {
            .container_field_init, .container_field_align, .container_field => file.root_is_struct = true,
            else => {},
        }
    }

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const vd = ast.fullVarDecl(node) orelse continue;
        const init = vd.ast.init_node.unwrap() orelse continue;
        switch (ast.nodeTag(init)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        if (!mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(init)), "@This")) continue;

        const start = model.spanStart(ast, node);
        const end = model.spanEnd(ast, node);
        var innermost: ?ContainerSpan = null;
        for (spans) |span| {
            if (start < span.start or end > span.end) continue;
            if (innermost == null or (span.end - span.start) < (innermost.?.end - innermost.?.start)) innermost = span;
        }

        var scope: ?u32 = null;
        if (innermost) |span| {
            for (containers) |c| {
                if (c.start == span.start and c.end == span.end) scope = c.type_id;
            }
            if (scope == null) continue;
        } else {
            file.root_is_struct = true;
        }
        try file.this_aliases.append(gpa, .{ .name = ast.tokenSlice(vd.ast.mut_token + 1), .scope = scope });
    }
}

fn parentOf(containers: []const Container, start: u32, end: u32) ?[]const u8 {
    var best: ?*const Container = null;
    for (containers) |*c| {
        if (start >= c.start and end <= c.end) {
            if (best == null or (c.end - c.start) < (best.?.end - best.?.start)) best = c;
        }
    }
    return if (best) |c| c.name else null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

fn defaultGeneratedMarker(text: []const u8) bool {
    if (containsIgnoreCase(text, "code generated")) return true;
    if (containsIgnoreCase(text, "@generated")) return true;
    if (containsIgnoreCase(text, "generated") and
        (containsIgnoreCase(text, "do not edit") or containsIgnoreCase(text, "automatically generated")))
        return true;
    return false;
}

fn detectGenerated(model_ptr: *Model, source: []const u8, rel_path: []const u8) ?[]const u8 {
    var lines = mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    while (line_no < 20) : (line_no += 1) {
        const raw = lines.next() orelse break;
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (!mem.startsWith(u8, line, "//")) break;
        const text = mem.trimStart(u8, line, "/! \t");
        if (defaultGeneratedMarker(text)) return "generated header";
        for (model_ptr.config.generated_markers.items) |marker| {
            if (containsIgnoreCase(text, marker)) return "configured generated marker";
        }
    }

    for (model_ptr.config.generated_paths.items) |pattern| {
        if (model.pathMatches(pattern, rel_path)) return "configured generated path";
    }
    return null;
}

fn isExcluded(model_ptr: *Model, rel_path: []const u8) bool {
    for (model_ptr.config.exclude.items) |pattern| {
        if (model.pathMatches(pattern, rel_path)) return true;
    }
    return false;
}

fn listFile(model_ptr: *Model, kind: []const u8, rel_path: []const u8, reason: []const u8) void {
    if (!model_ptr.list_files) return;
    if (reason.len == 0) {
        std.debug.print("{s:<12}{s}\n", .{ kind, rel_path });
    } else {
        std.debug.print("{s:<12}{s}  ({s})\n", .{ kind, rel_path, reason });
    }
}

fn looksAllocator(text: []const u8) bool {
    if (containsIgnoreCase(text, "allocator")) return true;
    if (mem.eql(u8, text, "gpa") or mem.eql(u8, text, "arena")) return true;
    if (mem.find(u8, text, ".gpa") != null) return true;
    if (mem.find(u8, text, ".arena") != null) return true;
    if (containsIgnoreCase(text, "std.heap.")) return true;
    return false;
}

fn looksIo(text: []const u8) bool {
    if (mem.eql(u8, text, "io")) return true;
    if (mem.startsWith(u8, text, "io.")) return true;
    if (mem.startsWith(u8, text, "std.Io")) return true;
    if (containsIgnoreCase(text, "std.Io.")) return true;
    if (mem.eql(u8, text, "writer") or mem.startsWith(u8, text, "writer.")) return true;
    if (mem.eql(u8, text, "reader") or mem.startsWith(u8, text, "reader.")) return true;
    if (mem.eql(u8, text, "self.io") or mem.eql(u8, text, "self.writer") or mem.eql(u8, text, "self.reader")) return true;
    if (mem.find(u8, text, ".io") != null) return true;
    if (mem.find(u8, text, ".writer") != null) return true;
    if (mem.find(u8, text, ".reader") != null) return true;
    return false;
}

/// Type-shaped Io detection for signatures and fields. This is intentionally
/// separate from expression detection so a variable named `request` is not
/// treated as an Io method receiver.
fn looksIoType(text: []const u8) bool {
    if (looksIo(text)) return true;
    const io_types = [_][]const u8{
        "Request", "Response", "Writer", "Reader", "Stream", "Socket", "Connection", "Server", "Client",
    };
    for (io_types) |name| {
        if (containsIgnoreCase(text, name)) return true;
    }
    return false;
}

const allocator_method_map = std.StaticStringMap(void).initComptime(.{
    .{ "alloc", {} },  .{ "allocWithOptions", {} }, .{ "allocSentinel", {} }, .{ "allocPrint", {} },
    .{ "dupe", {} },   .{ "dupeZ", {} },            .{ "free", {} },          .{ "realloc", {} },
    .{ "create", {} }, .{ "destroy", {} },          .{ "toOwnedSlice", {} },
});

fn isAllocatorMethod(name: []const u8) bool {
    return allocator_method_map.has(name);
}

const io_method_name_map = std.StaticStringMap(void).initComptime(.{
    .{ "print", {} },     .{ "write", {} },           .{ "writeAll", {} },      .{ "writeAllAlloc", {} },
    .{ "writeByte", {} }, .{ "writeByteNTimes", {} }, .{ "writeFile", {} },     .{ "read", {} },
    .{ "readAll", {} },   .{ "readAllAlloc", {} },    .{ "readFileAlloc", {} }, .{ "readUntilDelimiter", {} },
    .{ "openFile", {} },  .{ "createFile", {} },      .{ "openDir", {} },       .{ "flush", {} },
    .{ "json", {} },      .{ "body", {} },            .{ "send", {} },          .{ "recv", {} },
    .{ "listen", {} },    .{ "accept", {} },          .{ "connect", {} },       .{ "close", {} },
    .{ "spawn", {} },     .{ "sleep", {} },
});

fn isIoMethodName(name: []const u8) bool {
    return io_method_name_map.has(name);
}

fn isIoReceiver(text: []const u8) bool {
    if (mem.eql(u8, text, "io") or mem.eql(u8, text, "writer") or
        mem.eql(u8, text, "reader") or mem.eql(u8, text, "file") or
        mem.eql(u8, text, "dir") or mem.eql(u8, text, "res") or
        mem.eql(u8, text, "req") or mem.eql(u8, text, "response") or
        mem.eql(u8, text, "request") or mem.eql(u8, text, "stream") or
        mem.eql(u8, text, "conn") or mem.eql(u8, text, "socket") or
        mem.eql(u8, text, "server") or mem.eql(u8, text, "client"))
        return true;
    if (mem.find(u8, text, ".writer") != null or
        mem.find(u8, text, ".reader") != null or
        mem.find(u8, text, ".io") != null or
        mem.find(u8, text, ".file") != null or
        mem.find(u8, text, ".dir") != null)
        return true;
    return false;
}

fn betterAllocSource(current: model.CapSource, candidate: model.CapSource) model.CapSource {
    if (current == .param or current == .field or current == .global or current == .local) return current;
    if (candidate == .param) return .param;
    if (current == .none) return candidate;
    return current;
}

fn betterIoSource(current: model.CapSource, candidate: model.CapSource) model.CapSource {
    if (current == .param or current == .field or current == .global or current == .local) return current;
    if (candidate == .param) return .param;
    if (current == .none) return candidate;
    return current;
}

fn markAllocatorUse(f: *model.FnInfo, expr: []const u8) void {
    f.direct_allocator = true;
    var source: model.CapSource = .local;
    if (mem.find(u8, expr, ".allocator") != null or
        mem.find(u8, expr, ".arena") != null or
        mem.find(u8, expr, ".gpa") != null or
        mem.startsWith(u8, expr, "self.") or
        mem.startsWith(u8, expr, "this."))
    {
        source = .field;
    } else if (containsIgnoreCase(expr, "std.heap.") or containsIgnoreCase(expr, "std.testing.")) {
        source = .global;
    } else if (f.sig_allocator and mem.findScalar(u8, expr, '.') == null) {
        source = .param;
    }
    f.alloc_source = betterAllocSource(f.alloc_source, source);
}

fn markIoUse(f: *model.FnInfo, expr: []const u8) void {
    f.direct_io = true;
    var source: model.CapSource = .local;
    if (mem.find(u8, expr, ".io") != null or
        mem.find(u8, expr, ".writer") != null or
        mem.find(u8, expr, ".reader") != null or
        mem.startsWith(u8, expr, "self.") or
        mem.startsWith(u8, expr, "this."))
    {
        source = .field;
    } else if (containsIgnoreCase(expr, "std.testing.")) {
        source = .global;
    } else if (f.sig_io and mem.findScalar(u8, expr, '.') == null) {
        source = .param;
    }
    f.io_source = betterIoSource(f.io_source, source);
}

fn markCallCapabilities(
    f: *model.FnInfo,
    ast: *const Ast,
    source: []const u8,
    call: Ast.full.Call,
    callee: []const u8,
    receiver: ?[]const u8,
    name: []const u8,
) void {
    if (containsIgnoreCase(callee, "std.debug.print")) f.debug_io = true;
    if (mem.startsWith(u8, callee, "std.log.")) f.logging = true;
    if (containsIgnoreCase(callee, "std.heap.")) markAllocatorUse(f, callee);
    if (mem.startsWith(u8, callee, "std.Io")) markIoUse(f, callee);

    if (receiver) |recv| {
        if (looksAllocator(recv)) markAllocatorUse(f, recv);
        if (looksIo(recv) or (isIoMethodName(name) and isIoReceiver(recv))) markIoUse(f, recv);
    }

    var arg_has_allocator = false;
    for (call.ast.params) |param_node| {
        const text = mem.trim(u8, model.tokenTextRange(ast, param_node, source), " \t\r\n");
        if (text.len == 0) continue;
        if (looksAllocator(text)) {
            arg_has_allocator = true;
            markAllocatorUse(f, text);
        }
        if (looksIo(text)) markIoUse(f, text);
    }

    if (isAllocatorMethod(name)) {
        const recv_alloc = if (receiver) |recv| looksAllocator(recv) else false;
        if (recv_alloc or arg_has_allocator) {
            if (receiver) |recv| markAllocatorUse(f, recv) else markAllocatorUse(f, "");
        }
    }
}

fn isAssignTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        => true,
        else => false,
    };
}

fn isCompoundAssign(tag: Ast.Node.Tag) bool {
    return tag != .assign and isAssignTag(tag);
}

fn containsWord(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return false;
    var i: usize = 0;
    while (mem.findPos(u8, haystack, i, needle)) |found| {
        const before_ok = found == 0 or !std.ascii.isAlphanumeric(haystack[found - 1]) and haystack[found - 1] != '_';
        const end = found + needle.len;
        const after_ok = end == haystack.len or !std.ascii.isAlphanumeric(haystack[end]) and haystack[end] != '_';
        if (before_ok and after_ok) return true;
        i = found + 1;
    }
    return false;
}

fn typeNameFromText(model_ptr: *Model, file_idx: u32, text: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var it = model_ptr.files.items[file_idx].type_names.iterator();
    while (it.next()) |entry| {
        if (!containsWord(text, entry.key_ptr.*)) continue;
        if (best == null or entry.key_ptr.*.len > best.?.len) best = entry.key_ptr.*;
    }
    return best;
}

fn findField(model_ptr: *Model, type_id: u32, field_name: []const u8) ?u32 {
    for (model_ptr.types.items[type_id].fields.items) |field_id| {
        if (mem.eql(u8, model_ptr.fields.items[field_id].name, field_name)) return field_id;
    }
    return null;
}

fn resolveBaseType(
    model_ptr: *Model,
    ast: *const Ast,
    source: []const u8,
    file_idx: u32,
    fn_idx: u32,
    locals: *const std.StringHashMapUnmanaged([]const u8),
    node: Ast.Node.Index,
    depth: u32,
) ?[]const u8 {
    if (depth > 8) return null;
    const fn_info = model_ptr.fns.items[fn_idx];
    switch (ast.nodeTag(node)) {
        .identifier => {
            const text = ast.tokenSlice(ast.nodeMainToken(node));
            if (mem.eql(u8, text, "self")) return fn_info.parent;
            if (locals.get(text)) |name| return name;
            if (model_ptr.files.items[file_idx].type_names.contains(text)) return text;
            return null;
        },
        .field_access => {
            const lhs = ast.nodeData(node).node_and_token[0];
            const field_tok = ast.nodeData(node).node_and_token[1];
            const parent_name = resolveBaseType(model_ptr, ast, source, file_idx, fn_idx, locals, lhs, depth + 1) orelse return null;
            const parent_type_id = model_ptr.files.items[file_idx].type_names.get(parent_name) orelse return null;
            const field_id = findField(model_ptr, parent_type_id, ast.tokenSlice(field_tok)) orelse return null;
            return typeNameFromText(model_ptr, file_idx, model_ptr.fields.items[field_id].type_text);
        },
        .unwrap_optional => {
            const lhs = ast.nodeData(node).node_and_token[0];
            return resolveBaseType(model_ptr, ast, source, file_idx, fn_idx, locals, lhs, depth + 1);
        },
        .deref => {
            const lhs = ast.nodeData(node).node;
            return resolveBaseType(model_ptr, ast, source, file_idx, fn_idx, locals, lhs, depth + 1);
        },
        .grouped_expression => {
            const lhs = ast.nodeData(node).node_and_token[0];
            return resolveBaseType(model_ptr, ast, source, file_idx, fn_idx, locals, lhs, depth + 1);
        },
        else => {
            return typeNameFromText(model_ptr, file_idx, model.tokenTextRange(ast, node, source));
        },
    }
}

fn extractFieldAccesses(model_ptr: *Model, ast: *const Ast, source: []const u8, file_idx: u32) !void {
    const gpa = model_ptr.gpa;

    for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
        const f = model_ptr.fns.items[fn_idx];

        // Find the AST declaration for this function.
        var fn_node: ?Ast.Node.Index = null;
        for (ast.nodes.items(.tag), 0..) |tag, raw| {
            if (tag != .fn_decl) continue;
            const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
            if (model.spanStart(ast, node) == f.start) {
                fn_node = node;
                break;
            }
        }
        const decl_node = fn_node orelse continue;

        var locals: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer locals.deinit(gpa);

        var fbuf_local: [1]Ast.Node.Index = undefined;
        const proto = ast.fullFnProto(&fbuf_local, decl_node) orelse continue;
        var param_it = proto.iterate(ast);
        while (param_it.next()) |param| {
            const name_tok = param.name_token orelse continue;
            const type_expr = param.type_expr orelse continue;
            const type_name = typeNameFromText(model_ptr, file_idx, model.tokenTextRange(ast, type_expr, source)) orelse continue;
            try locals.put(gpa, ast.tokenSlice(name_tok), type_name);
        }

        for (ast.nodes.items(.tag), 0..) |tag, raw| {
            switch (tag) {
                .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {},
                else => continue,
            }
            const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
            const start = model.spanStart(ast, node);
            if (start < f.start or start >= f.end) continue;
            const vd = ast.fullVarDecl(node) orelse continue;
            const name = ast.tokenSlice(vd.ast.mut_token + 1);
            var type_name: ?[]const u8 = null;
            if (vd.ast.type_node.unwrap()) |type_expr| {
                type_name = typeNameFromText(model_ptr, file_idx, model.tokenTextRange(ast, type_expr, source));
            } else if (vd.ast.init_node.unwrap()) |init| {
                var sbuf: [2]Ast.Node.Index = undefined;
                if (ast.fullStructInit(&sbuf, init)) |si| {
                    if (si.ast.type_expr.unwrap()) |te| {
                        type_name = typeNameFromText(model_ptr, file_idx, model.tokenTextRange(ast, te, source));
                    }
                }
            }
            if (type_name) |tn| try locals.put(gpa, name, tn);
        }

        var writes: std.AutoHashMapUnmanaged(u32, model.AccessKind) = .empty;
        defer writes.deinit(gpa);

        for (ast.nodes.items(.tag), 0..) |tag, raw| {
            if (!isAssignTag(tag)) continue;
            const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
            const off = model.spanStart(ast, node);
            if (off < f.start or off >= f.end) continue;
            const pair = ast.nodeData(node).node_and_node;
            const lhs = pair[0];
            if (ast.nodeTag(lhs) != .field_access) continue;
            const kind: model.AccessKind = if (isCompoundAssign(tag)) .read_write else .write;
            try writes.put(gpa, @backingInt(lhs), kind);
        }

        for (ast.nodes.items(.tag), 0..) |tag, raw| {
            if (tag != .field_access) continue;
            const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
            const off = model.spanStart(ast, node);
            if (off < f.start or off >= f.end) continue;
            const lhs = ast.nodeData(node).node_and_token[0];
            const field_tok = ast.nodeData(node).node_and_token[1];
            const base_name = resolveBaseType(model_ptr, ast, source, file_idx, fn_idx, &locals, lhs, 0) orelse continue;
            const type_id = model_ptr.files.items[file_idx].type_names.get(base_name) orelse continue;
            const field_id = findField(model_ptr, type_id, ast.tokenSlice(field_tok)) orelse continue;
            const kind = writes.get(@backingInt(node)) orelse .read;
            try model_ptr.field_accesses.append(gpa, .{
                .fn_idx = fn_idx,
                .type_id = type_id,
                .field_id = field_id,
                .line = Model.lineOf(source, off),
                .kind = kind,
            });
            const field = &model_ptr.fields.items[field_id];
            switch (kind) {
                .read => field.reads += 1,
                .write => field.writes += 1,
                .read_write => {
                    field.reads += 1;
                    field.writes += 1;
                },
            }
        }
    }
}

fn addImport(model_ptr: *Model, file_idx: u32, imp: model.Import) !void {
    const file = &model_ptr.files.items[file_idx];
    for (file.imports.items) |*existing| {
        if (!mem.eql(u8, existing.raw, imp.raw)) continue;
        // Keep file-scope and test-local declarations separate: the former can
        // be used in production, while the latter cannot.
        if (existing.in_test != imp.in_test) continue;
        if (existing.alias == null and imp.alias != null) {
            existing.alias = imp.alias;
            existing.offset = imp.offset;
        } else if (imp.alias) |alias| {
            // A second binding of the same file: keep its alias so calls
            // through either name resolve to the file.
            if (!existing.hasAlias(alias)) {
                const extra = try model_ptr.gpa.alloc([]const u8, existing.extra_aliases.len + 1);
                @memcpy(extra[0..existing.extra_aliases.len], existing.extra_aliases);
                extra[existing.extra_aliases.len] = alias;
                existing.extra_aliases = extra;
            }
        }
        existing.first_line = @min(existing.first_line, imp.line);
        existing.test_refs += imp.test_refs;
        existing.prod_refs += imp.prod_refs;
        if (imp.exported) existing.exported = true;
        return;
    }
    var first = imp;
    first.first_line = imp.line;
    try file.imports.append(model_ptr.gpa, first);
}

pub fn addPath(model_ptr: *Model, io: Io, arg: []const u8) !void {
    const stat = Io.Dir.cwd().statFile(io, arg, .{}) catch |err| {
        std.debug.print("zigdepends: skip {s}: {s}\n", .{ arg, @errorName(err) });
        return;
    };

    switch (stat.kind) {
        .file => try parseFile(model_ptr, io, arg, std.Io.Dir.path.basename(arg)),
        .directory => {
            var dir = try Io.Dir.cwd().openDir(io, arg, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(model_ptr.gpa);
            defer walker.deinit();
            const Linked = struct { display: []const u8, rel: []const u8 };
            var parsed: std.ArrayList([]const u8) = .empty;
            defer parsed.deinit(model_ptr.gpa);
            var links: std.ArrayList(Linked) = .empty;
            defer links.deinit(model_ptr.gpa);
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file and entry.kind != .sym_link) continue;
                if (!mem.endsWith(u8, entry.basename, ".zig")) continue;
                if (hasComponent(entry.path, "zig-cache")) continue;
                if (hasComponent(entry.path, ".zig-cache")) continue;
                if (hasComponent(entry.path, "zig-out")) continue;
                if (hasComponent(entry.path, "zig-pkg")) continue;
                if (hasComponent(entry.path, ".tmp")) continue;
                if (hasComponent(entry.path, "node_modules")) continue;
                if (hasComponent(entry.path, ".git")) continue;
                const display = if (mem.endsWith(u8, arg, "/"))
                    try model_ptr.gpa.print("{s}{s}", .{ arg, entry.path })
                else
                    try model_ptr.gpa.print("{s}/{s}", .{ arg, entry.path });
                if (entry.kind == .sym_link) {
                    try links.append(model_ptr.gpa, .{ .display = display, .rel = try model_ptr.gpa.dupe(u8, entry.path) });
                    continue;
                }
                try parsed.append(model_ptr.gpa, display);
                try parseFile(model_ptr, io, display, entry.path);
            }
            try parseSymlinkedFiles(model_ptr, io, parsed.items, links.items);
        },
        else => {},
    }
}

/// Parses `.zig` symlinks that resolve to regular files. A target already
/// parsed through a regular path (or another link) is not parsed again, and
/// links to directories are ignored so a link cycle cannot recurse.
fn parseSymlinkedFiles(
    model_ptr: *Model,
    io: Io,
    parsed_displays: []const []const u8,
    links: anytype,
) !void {
    if (links.len == 0) return;
    const gpa = model_ptr.gpa;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (parsed_displays) |display| {
        const real = Io.Dir.cwd().realPathFileAlloc(io, display, gpa) catch continue;
        try seen.put(gpa, real, {});
    }
    for (links) |link| {
        const stat = Io.Dir.cwd().statFile(io, link.display, .{}) catch continue;
        if (stat.kind != .file) continue;
        const real = Io.Dir.cwd().realPathFileAlloc(io, link.display, gpa) catch continue;
        if ((try seen.getOrPut(gpa, real)).found_existing) continue;
        try parseFile(model_ptr, io, link.display, link.rel);
    }
}

fn extractImports(
    model_ptr: *Model,
    ast: *const Ast,
    source: []const u8,
    file_idx: u32,
    test_spans: []const TestSpan,
) !void {
    var pbuf: [2]Ast.Node.Index = undefined;

    // Top-level import aliases.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const vd = ast.fullVarDecl(node) orelse continue;
        const init = vd.ast.init_node.unwrap() orelse continue;
        const init_tag = ast.nodeTag(init);
        if (init_tag != .builtin_call_two and init_tag != .builtin_call) continue;
        if (!mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(init)), "@import")) continue;
        const params = ast.builtinCallParams(&pbuf, init) orelse continue;
        if (params.len != 1 or ast.nodeTag(params[0]) != .string_literal) continue;
        const lit = ast.tokenSlice(ast.nodeMainToken(params[0]));
        if (lit.len < 2) continue;
        const offset = ast.tokenStart(ast.nodeMainToken(init));
        const is_pub = vd.ast.mut_token > 0 and
            mem.eql(u8, ast.tokenSlice(vd.ast.mut_token - 1), "pub");
        try addImport(model_ptr, file_idx, .{
            .raw = lit[1 .. lit.len - 1],
            .alias = ast.tokenSlice(vd.ast.mut_token + 1),
            .line = Model.lineOf(source, offset),
            .offset = offset,
            .in_test = insideNamedTestSpan(test_spans, offset),
            .exported = is_pub,
        });
    }

    // Imports used directly in expressions (not bound to a const).
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        if (!mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), "@import")) continue;
        const params = ast.builtinCallParams(&pbuf, node) orelse continue;
        if (params.len != 1 or ast.nodeTag(params[0]) != .string_literal) continue;
        const lit = ast.tokenSlice(ast.nodeMainToken(params[0]));
        if (lit.len < 2) continue;
        const offset = ast.tokenStart(ast.nodeMainToken(node));
        try addImport(model_ptr, file_idx, .{
            .raw = lit[1 .. lit.len - 1],
            .line = Model.lineOf(source, offset),
            .offset = offset,
            .in_test = insideNamedTestSpan(test_spans, offset),
        });
    }
}

const TestSpan = struct {
    start: u32,
    end: u32,
    /// Unnamed `test { ... }` blocks only register other test files. They are
    /// not test bodies, so imports inside them stay file-scope-like.
    named: bool,
};

fn collectTestSpans(gpa: Gpa, ast: *const Ast) ![]TestSpan {
    var spans: std.ArrayList(TestSpan) = .empty;
    errdefer spans.deinit(gpa);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .test_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const name_token = ast.nodeData(node).opt_token_and_node[0].unwrap();
        try spans.append(gpa, .{
            .start = model.spanStart(ast, node),
            .end = model.spanEnd(ast, node),
            .named = name_token != null,
        });
    }
    return spans.toOwnedSlice(gpa);
}

fn insideTestSpan(spans: []const TestSpan, offset: u32) bool {
    for (spans) |span| {
        if (offset >= span.start and offset < span.end) return true;
    }
    return false;
}

fn insideNamedTestSpan(spans: []const TestSpan, offset: u32) bool {
    for (spans) |span| {
        if (span.named and offset >= span.start and offset < span.end) return true;
    }
    return false;
}

/// Classifies alias references as test or production. An import that is only
/// referenced by test declarations is reported by the `test-only-import`
/// project rule.
fn markImportTestUsage(
    model_ptr: *Model,
    ast: *const Ast,
    file_idx: u32,
    spans: []const TestSpan,
) !void {
    const file = &model_ptr.files.items[file_idx];
    if (file.imports.items.len == 0) return;

    var has_alias = false;
    for (file.imports.items) |imp| {
        if (imp.alias != null) has_alias = true;
    }
    if (!has_alias) return;

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .identifier) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const token = ast.nodeMainToken(node);
        const start = ast.tokenStart(token);
        const text = ast.tokenSlice(token);
        for (file.imports.items) |*imp| {
            if (!imp.hasAlias(text)) continue;
            if (insideTestSpan(spans, start)) {
                imp.test_refs += 1;
            } else {
                imp.prod_refs += 1;
            }
        }
    }
}

/// Classifies type and function declarations as test-only or production.
///
/// A declaration counts as production only when it is `pub`/`export` (not
/// nested inside a non-pub container) or reachable from one (fixpoint over
/// fn/type/const decls in this file): capture transports and test helpers hang
/// off file-scope test scaffolding (`capture_vtable`, `testContext`) that is
/// itself only used by tests, so counting those spans as production would keep
/// every test double and helper visible. References inside a type's own span
/// never count, and references from non-production declarations count as
/// neither.
fn markDeclTestUsage(
    model_ptr: *Model,
    ast: *const Ast,
    source: []const u8,
    file_idx: u32,
    spans: []const TestSpan,
) !void {
    const gpa = model_ptr.gpa;
    var has_decls = model_ptr.files.items[file_idx].fns.items.len > 0;
    if (!has_decls) {
        for (model_ptr.types.items) |t| {
            if (t.file == file_idx) {
                has_decls = true;
                break;
            }
        }
    }
    if (!has_decls) return;

    const Decl = struct {
        name: []const u8,
        start: u32,
        end: u32,
        is_pub: bool,
        type_idx: ?u32 = null,
        fn_idx: ?u32 = null,
    };
    var decls: std.ArrayList(Decl) = .empty;
    defer decls.deinit(gpa);
    // The decl graph is file-scope only. Locals and parameters share names
    // across scopes (`ctx`, `capture`, ...), so including them in a
    // name-matched reachability graph lets test locals inherit production
    // reachability from same-named parameters in pub functions. A decl is
    // local when its start lies strictly inside a fn/test span other than
    // its own; container members are not inside any fn/test span.
    const ScopeSpan = struct { start: u32, end: u32 };
    var scope_spans: std.ArrayList(ScopeSpan) = .empty;
    defer scope_spans.deinit(gpa);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl and tag != .test_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        try scope_spans.append(gpa, .{ .start = model.spanStart(ast, node), .end = model.spanEnd(ast, node) });
    }
    const isLocal = struct {
        fn inner(list: []const ScopeSpan, start: u32) bool {
            for (list) |s| {
                if (start > s.start and start < s.end) return true;
            }
            return false;
        }
    }.inner;
    for (model_ptr.types.items, 0..) |t, idx| {
        if (t.file != file_idx) continue;
        if (isLocal(scope_spans.items, t.start)) continue;
        try decls.append(gpa, .{
            .name = t.name,
            .start = t.start,
            .end = t.end,
            .is_pub = t.is_pub,
            .type_idx = @intCast(idx),
        });
    }
    // File-scope and container-member functions from FnInfo.
    for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
        const f = model_ptr.fns.items[fn_idx];
        if (isLocal(scope_spans.items, f.start)) continue;
        const is_export = f.end <= source.len and mem.startsWith(u8, source[f.start..f.end], "export ");
        try decls.append(gpa, .{
            .name = f.name,
            .start = f.start,
            .end = f.end,
            .is_pub = f.is_pub or is_export,
            .fn_idx = fn_idx,
        });
    }
    // Const/var declarations from the AST. Container consts are already type
    // decls above and are skipped by span.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        switch (tag) {
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {
                const vd = ast.fullVarDecl(node) orelse continue;
                const start = model.spanStart(ast, node);
                if (isLocal(scope_spans.items, start)) continue;
                // Container consts are already tracked as type decls.
                if (vd.ast.init_node.unwrap()) |init| {
                    if (isContainerTag(ast.nodeTag(init))) continue;
                }
                var dup = false;
                for (decls.items) |d| {
                    if (d.start == start) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
                try decls.append(gpa, .{
                    .name = ast.tokenSlice(vd.ast.mut_token + 1),
                    .start = start,
                    .end = model.spanEnd(ast, node),
                    .is_pub = vd.ast.mut_token > 0 and mem.eql(u8, ast.tokenSlice(vd.ast.mut_token - 1), "pub"),
                });
            },
            else => continue,
        }
    }

    // Effective pub for seeds: a syntactic `pub` decl nested inside a
    // non-pub container (a test double's methods/consts) must not seed
    // production reachability. Type decls already carry effective pub
    // from collectContainers; fn/const decls inherit it here. Widest
    // spans first so enclosing types resolve before their members.
    {
        const order = try gpa.alloc(u32, decls.items.len);
        defer gpa.free(order);
        for (0..order.len) |i| order[i] = @intCast(i);
        mem.sort(u32, order, decls.items, struct {
            fn less(items: []Decl, a: u32, b: u32) bool {
                return (items[a].end - items[a].start) > (items[b].end - items[b].start);
            }
        }.less);
        for (order) |idx| {
            if (!decls.items[idx].is_pub) continue;
            for (decls.items) |other| {
                if (other.type_idx == null) continue;
                const d = decls.items[idx];
                if (d.start >= other.start and d.end <= other.end and other.end - other.start > d.end - d.start and !other.is_pub) {
                    decls.items[idx].is_pub = false;
                    break;
                }
            }
        }
    }

    const Ref = struct { name: []const u8, start: u32, enclosing: ?u32 };
    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(gpa);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .identifier) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const token = ast.nodeMainToken(node);
        const start = ast.tokenStart(token);
        const text = ast.tokenSlice(token);
        var named = false;
        for (decls.items) |d| {
            if (mem.eql(u8, d.name, text)) {
                named = true;
                break;
            }
        }
        if (!named) continue;
        var enclosing: ?u32 = null;
        var best_span: u32 = std.math.maxInt(u32);
        for (decls.items, 0..) |d, idx| {
            if (start >= d.start and start < d.end and d.end - d.start < best_span) {
                best_span = d.end - d.start;
                enclosing = @intCast(idx);
            }
        }
        try refs.append(gpa, .{ .name = text, .start = start, .enclosing = enclosing });
    }

    // Production reachability: BFS from pub decls along enclosing -> named edges.
    const prod = try gpa.alloc(bool, decls.items.len);
    defer gpa.free(prod);
    @memset(prod, false);
    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(gpa);
    for (decls.items, 0..) |d, idx| {
        if (d.is_pub) {
            prod[idx] = true;
            try queue.append(gpa, @intCast(idx));
        }
    }
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const from = queue.items[qi];
        for (refs.items) |r| {
            if (r.enclosing == null or r.enclosing.? != from) continue;
            for (decls.items, 0..) |d, idx| {
                if (prod[idx] or !mem.eql(u8, d.name, r.name)) continue;
                prod[idx] = true;
                try queue.append(gpa, @intCast(idx));
            }
        }
        // Containment closure: members of a reachable container (methods,
        // nested types) are reachable themselves, even though call sites
        // reach them by field access rather than identifier refs.
        const from_decl = decls.items[from];
        for (decls.items, 0..) |d, idx| {
            if (prod[idx]) continue;
            if (d.start >= from_decl.start and d.end <= from_decl.end and (d.start != from_decl.start or d.end < from_decl.end)) {
                prod[idx] = true;
                try queue.append(gpa, @intCast(idx));
            }
        }
    }

    // Symmetric test reachability: seeds are decls named by refs inside
    // test spans; propagation follows the same enclosing -> named edges.
    // This catches scaffolding reached only indirectly (case-table consts,
    // helper fns, field types inside a test double), whose refs sit in
    // non-production decls rather than in test spans themselves.
    const test_reach = try gpa.alloc(bool, decls.items.len);
    defer gpa.free(test_reach);
    @memset(test_reach, false);
    var tqueue: std.ArrayList(u32) = .empty;
    defer tqueue.deinit(gpa);
    for (refs.items) |r| {
        if (!insideTestSpan(spans, r.start)) continue;
        for (decls.items, 0..) |d, idx| {
            if (!mem.eql(u8, d.name, r.name) or test_reach[idx]) continue;
            if (r.start >= d.start and r.start < d.end and d.type_idx != null) continue;
            test_reach[idx] = true;
            try tqueue.append(gpa, @intCast(idx));
        }
    }
    var tqi: usize = 0;
    while (tqi < tqueue.items.len) : (tqi += 1) {
        const from = tqueue.items[tqi];
        for (refs.items) |r| {
            if (r.enclosing == null or r.enclosing.? != from) continue;
            for (decls.items, 0..) |d, idx| {
                if (test_reach[idx] or !mem.eql(u8, d.name, r.name)) continue;
                test_reach[idx] = true;
                try tqueue.append(gpa, @intCast(idx));
            }
        }
        const from_decl = decls.items[from];
        for (decls.items, 0..) |d, idx| {
            if (test_reach[idx]) continue;
            if (d.start >= from_decl.start and d.end <= from_decl.end and (d.start != from_decl.start or d.end < from_decl.end)) {
                test_reach[idx] = true;
                try tqueue.append(gpa, @intCast(idx));
            }
        }
    }

    for (decls.items) |d| {
        const type_idx = d.type_idx orelse continue;
        const t = &model_ptr.types.items[type_idx];
        for (refs.items) |r| {
            if (!mem.eql(u8, r.name, t.name)) continue;
            if (r.start >= t.start and r.start < t.end) continue;
            if (r.enclosing) |enc| {
                if (prod[enc]) {
                    t.prod_refs += 1;
                    continue;
                }
            }
            if (insideTestSpan(spans, r.start) or (r.enclosing != null and test_reach[r.enclosing.?])) {
                t.test_refs += 1;
            }
        }
    }

    for (decls.items, 0..) |d, idx| {
        const fn_idx = d.fn_idx orelse continue;
        if (!prod[idx] and test_reach[idx]) {
            model_ptr.fns.items[fn_idx].test_only = true;
        }
    }

    // Local functions nested inside a test-only declaration (for example,
    // methods on a struct returned by a test-only helper function).
    for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
        const f = &model_ptr.fns.items[fn_idx];
        if (f.in_test or f.test_only) continue;
        if (!isLocal(scope_spans.items, f.start)) continue;
        for (decls.items, 0..) |d, idx| {
            if (!prod[idx] and test_reach[idx] and f.start > d.start and f.end <= d.end) {
                f.test_only = true;
                break;
            }
        }
    }
}

fn parseFile(model_ptr: *Model, io: Io, path: []const u8, rel_path: []const u8) !void {
    const gpa = model_ptr.gpa;

    if (isExcluded(model_ptr, rel_path)) {
        const reason = "excluded by config/--exclude";
        const rel_copy = try gpa.dupe(u8, rel_path);
        try model_ptr.excluded_files.append(gpa, .{ .path = rel_copy, .reason = reason });
        try model_ptr.excluded_by_path.put(gpa, path, reason);
        listFile(model_ptr, "excluded", rel_path, reason);
        return;
    }

    const source = try Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        gpa,
        .limited(64 * 1024 * 1024),
        .of(u8),
        0,
    );
    try extractSource(model_ptr, path, rel_path, source);
}

pub fn extractSource(model_ptr: *Model, path: []const u8, rel_path: []const u8, source: [:0]const u8) !void {
    const gpa = model_ptr.gpa;
    const generated_reason = detectGenerated(model_ptr, source, rel_path);
    const generated = generated_reason != null;

    const file_idx = try model_ptr.addFile(path, source);
    const file = &model_ptr.files.items[file_idx];
    file.generated = generated;
    file.generated_reason = generated_reason;

    var ast = try Ast.parse(gpa, source, .{});
    file.parse_errors = @intCast(ast.errors.len);
    if (file.parse_errors > 0) {
        std.debug.print("zigdepends: {s}: {d} parse errors, analysis may be incomplete\n", .{ path, file.parse_errors });
    }

    // Imports are always extracted, even for generated files, so the
    // dependency graph keeps its boundary nodes.
    const test_spans = try collectTestSpans(gpa, &ast);
    defer gpa.free(test_spans);
    try extractImports(model_ptr, &ast, source, file_idx, test_spans);
    try markImportTestUsage(model_ptr, &ast, file_idx, test_spans);

    if (generated) {
        listFile(model_ptr, "generated", rel_path, generated_reason.?);
        if (!model_ptr.config.include_generated_metrics) return;
    } else {
        listFile(model_ptr, "source", rel_path, "");
    }

    var fbuf: [1]Ast.Node.Index = undefined;
    const containers = try collectContainers(model_ptr, &ast, source, file_idx, test_spans);
    const container_spans = try collectContainerSpans(gpa, &ast);
    defer gpa.free(container_spans);
    try collectRootInfo(model_ptr, &ast, file_idx, containers, container_spans);

    // Functions.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const proto = ast.fullFnProto(&fbuf, node) orelse continue;
        const name_tok = proto.name_token orelse continue;
        const name = ast.tokenSlice(name_tok);
        if (name.len == 0) continue;

        const first = ast.firstToken(node);
        const last = ast.lastToken(node);
        const start = ast.tokenStart(first);
        const end = ast.tokenStart(last) + @as(u32, @intCast(ast.tokenSlice(last).len));
        const line = Model.lineOf(source, start);
        const end_line = Model.lineOf(source, end);

        var loc: u32 = 0;
        var last_line: u32 = 0;
        var complexity: u32 = 1;
        var t = first;
        while (t <= last) : (t += 1) {
            const ln = Model.lineOf(source, ast.tokenStart(t));
            if (ln != last_line) {
                loc += 1;
                last_line = ln;
            }
            switch (ast.tokenTag(t)) {
                .keyword_if, .keyword_while, .keyword_for, .keyword_switch, .keyword_catch, .keyword_orelse, .keyword_and, .keyword_or => complexity += 1,
                else => {},
            }
        }

        var sig_allocator = false;
        var sig_io = false;
        var sig_buf: std.ArrayList(u8) = .empty;
        var display_buf: std.ArrayList(u8) = .empty;
        var param_infos: std.ArrayList(model.ParamInfo) = .empty;
        const is_pub = proto.visib_token != null;
        if (is_pub) try display_buf.appendSlice(gpa, "pub ");
        try display_buf.appendSlice(gpa, "fn ");
        try display_buf.appendSlice(gpa, name);
        try display_buf.append(gpa, '(');
        try sig_buf.appendSlice(gpa, name);
        try sig_buf.append(gpa, '(');
        var first_param = true;
        var param_it = proto.iterate(&ast);
        while (param_it.next()) |param| {
            if (!first_param) {
                try sig_buf.appendSlice(gpa, ", ");
                try display_buf.appendSlice(gpa, ", ");
            }
            first_param = false;
            const pname = if (param.name_token) |nt| ast.tokenSlice(nt) else "_";
            const is_comptime = if (param.comptime_noalias) |ct|
                mem.eql(u8, ast.tokenSlice(ct), "comptime")
            else
                false;
            if (is_comptime) try display_buf.appendSlice(gpa, "comptime ");
            if (param.name_token != null) {
                try display_buf.appendSlice(gpa, pname);
                try display_buf.appendSlice(gpa, ": ");
            }
            const type_expr = param.type_expr orelse {
                const fallback = if (param.anytype_ellipsis3 != null) "anytype" else "…";
                try sig_buf.appendSlice(gpa, fallback);
                try display_buf.appendSlice(gpa, fallback);
                try param_infos.append(gpa, .{
                    .name = pname,
                    .type_text = fallback,
                    .is_comptime = is_comptime,
                });
                continue;
            };
            const text = mem.trim(u8, model.tokenTextRange(&ast, type_expr, source), " \t\r\n");
            try sig_buf.appendSlice(gpa, text);
            try display_buf.appendSlice(gpa, text);
            const mut_info = classifyParamType(text);
            try param_infos.append(gpa, .{
                .name = pname,
                .type_text = text,
                .is_comptime = is_comptime,
                .is_mutable_ptr = mut_info.is_mutable,
                .is_const_ptr = mut_info.is_const,
            });
            if (looksAllocator(text)) sig_allocator = true;
            if (looksIoType(text)) sig_io = true;
            if (containsIgnoreCase(text, "std.process.Init")) {
                sig_allocator = true;
                sig_io = true;
            }
        }
        try sig_buf.append(gpa, ')');
        try display_buf.append(gpa, ')');
        var return_text: []const u8 = "";
        if (proto.ast.return_type.unwrap()) |ret| {
            return_text = mem.trim(u8, model.tokenTextRange(&ast, ret, source), " \t\r\n");
            try sig_buf.append(gpa, ' ');
            try sig_buf.appendSlice(gpa, return_text);
            try display_buf.append(gpa, ' ');
            try display_buf.appendSlice(gpa, return_text);
        }

        const nesting = nestingDepth(&ast, start, end);
        const has_doc = first > 0 and ast.tokenTag(first - 1) == .doc_comment;

        const fn_idx: u32 = @intCast(model_ptr.fns.items.len);
        const parent_container = containerFor(containers, start, end);
        try model_ptr.fns.append(gpa, .{
            .name = name,
            .parent = if (parent_container) |c| c.name else null,
            .parent_type = if (parent_container) |c| c.type_id else null,
            .in_container = insideAnyContainer(container_spans, start, end),
            .parent_allocator = if (parent_container) |c| c.has_allocator_field else false,
            .parent_io = if (parent_container) |c| c.has_io_field else false,
            .file = file_idx,
            .line = line,
            .end_line = end_line,
            .start = start,
            .end = end,
            .params = @intCast(proto.ast.params.len),
            .sig_text = try sig_buf.toOwnedSlice(gpa),
            .display_sig = try display_buf.toOwnedSlice(gpa),
            .return_text = if (return_text.len > 0) return_text else null,
            .param_list = try param_infos.toOwnedSlice(gpa),
            .complexity = complexity,
            .nesting = nesting,
            .loc = loc,
            .is_pub = is_pub,
            .has_doc = has_doc,
            .sig_allocator = sig_allocator,
            .sig_io = sig_io,
            .alloc_source = if (sig_allocator) .param else .none,
            .io_source = if (sig_io) .param else .none,
            .in_test = insideTestSpan(test_spans, start),
        });
        try model_ptr.files.items[file_idx].fns.append(gpa, fn_idx);
    }

    try markDeclTestUsage(model_ptr, &ast, source, file_idx, test_spans);

    for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
        const f = model_ptr.fns.items[fn_idx];
        const parent = f.parent orelse continue;
        const type_id = model_ptr.files.items[file_idx].type_names.get(parent) orelse continue;
        if (mem.eql(u8, f.name, "init") or mem.eql(u8, f.name, "create")) {
            model_ptr.types.items[type_id].has_init = true;
        }
        if (mem.eql(u8, f.name, "deinit") or mem.eql(u8, f.name, "destroy") or mem.eql(u8, f.name, "free")) {
            model_ptr.types.items[type_id].has_deinit = true;
        }
    }

    // Calls, attributed to the narrowest enclosing function.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        const is_call = switch (tag) {
            .call, .call_comma, .call_one, .call_one_comma => true,
            else => false,
        };
        if (!is_call) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const call = ast.fullCall(&fbuf, node) orelse continue;
        const callee = mem.trim(u8, model.tokenTextRange(&ast, call.ast.fn_expr, source), " \t\r\n");
        if (callee.len == 0 or callee[0] == '@') continue;

        var name = callee;
        var receiver: ?[]const u8 = null;
        if (mem.findScalarLast(u8, callee, '.')) |dot| {
            receiver = mem.trim(u8, callee[0..dot], " \t\r\n");
            name = mem.trim(u8, callee[dot + 1 ..], " \t\r\n");
        }
        if (!isIdent(name)) continue;

        const off = ast.tokenStart(ast.nodeMainToken(node));
        var caller: ?u32 = null;
        var best: u32 = std.math.maxInt(u32);
        for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
            const f = model_ptr.fns.items[fn_idx];
            if (off >= f.start and off < f.end) {
                const span = f.end - f.start;
                if (span < best) {
                    best = span;
                    caller = fn_idx;
                }
            }
        }
        if (caller == null) continue;

        const call_start = model.spanStart(&ast, node);
        const call_end = model.spanEnd(&ast, node);
        var arg_list: std.ArrayList([]const u8) = .empty;
        for (call.ast.params) |param_node| {
            const arg_text = mem.trim(u8, model.tokenTextRange(&ast, param_node, source), " \t\r\n");
            try arg_list.append(gpa, arg_text);
        }
        const call_line_text = extractCallLineContext(source, call_start, call_end);
        const result_usage = try extractResultUsage(gpa, source, call_start, call_end);

        markCallCapabilities(&model_ptr.fns.items[caller.?], &ast, source, call, callee, receiver, name);
        try model_ptr.calls.append(gpa, .{
            .name = name,
            .receiver = receiver,
            .line = Model.lineOf(source, off),
            .caller = caller,
            .start = call_start,
            .end = call_end,
            .args = try arg_list.toOwnedSlice(gpa),
            .call_line_text = call_line_text,
            .result_usage = result_usage,
        });
    }

    // Capability cues outside call arguments (fields, ambient allocators,
    // debug logging).
    for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
        const f = &model_ptr.fns.items[fn_idx];
        const body = source[f.start..f.end];
        if (mem.find(u8, body, "self.allocator") != null or
            mem.find(u8, body, "this.allocator") != null or
            mem.find(u8, body, "self.gpa") != null or
            mem.find(u8, body, "this.gpa") != null)
        {
            markAllocatorUse(f, "self.allocator");
        }
        if (mem.find(u8, body, "self.io") != null or
            mem.find(u8, body, "this.io") != null)
        {
            markIoUse(f, "self.io");
        }
        if (mem.find(u8, body, "std.heap.") != null) {
            markAllocatorUse(f, "std.heap.page_allocator");
        }
        if (mem.find(u8, body, "std.testing.allocator") != null) {
            markAllocatorUse(f, "std.testing.allocator");
        }
        if (mem.find(u8, body, "std.testing.io") != null) {
            markIoUse(f, "std.testing.io");
        }
        if (mem.find(u8, body, "std.Io") != null) {
            markIoUse(f, "std.Io");
        }
        if (mem.find(u8, body, "std.debug.print") != null or
            mem.find(u8, body, "std.debug.info") != null) f.debug_io = true;
        if (mem.find(u8, body, "std.log.") != null) f.logging = true;
    }

    if (model_ptr.config.track_fields) {
        try extractFieldAccesses(model_ptr, &ast, source, file_idx);
    }

    const file_mut = &model_ptr.files.items[file_idx];
    file_mut.todo_count = model.countOccurrences(source, "TODO") +
        model.countOccurrences(source, "FIXME") +
        model.countOccurrences(source, "HACK");
    file_mut.debug_output_count = model.countOccurrences(source, "std.debug.print") +
        model.countOccurrences(source, "std.debug.info") +
        model.countOccurrences(source, "std.log.debug") +
        model.countOccurrences(source, "std.log.info");
    file_mut.unreachable_count = model.countOccurrences(source, "catch unreachable");
    file_mut.swallow_count = model.countOccurrences(source, "catch {}") +
        model.countOccurrences(source, "catch{}");
    file_mut.ptr_cast_count = model.countOccurrences(source, "@ptrCast");
    file_mut.align_cast_count = model.countOccurrences(source, "@alignCast");
    file_mut.const_cast_count = model.countOccurrences(source, "@constCast");
    file_mut.from_int_count = model.countOccurrences(source, "@intFromPtr") +
        model.countOccurrences(source, "@ptrFromInt");
}

const ParamMutInfo = struct {
    is_mutable: bool = false,
    is_const: bool = false,
};

fn classifyParamType(type_text: []const u8) ParamMutInfo {
    var t = mem.trimStart(u8, type_text, " \t");
    if (mem.startsWith(u8, t, "?")) t = mem.trimStart(u8, t[1..], " \t");
    if (mem.startsWith(u8, t, "*")) {
        const after = mem.trimStart(u8, t[1..], " \t");
        if (mem.startsWith(u8, after, "const ")) return .{ .is_const = true };
        return .{ .is_mutable = true };
    }
    if (mem.startsWith(u8, t, "[")) {
        if (mem.findScalar(u8, t, ']')) |close| {
            const after = mem.trimStart(u8, t[close + 1 ..], " \t");
            if (mem.startsWith(u8, after, "const ")) return .{ .is_const = true };
            if (close == 1 or mem.startsWith(u8, t, "[*")) return .{ .is_mutable = true };
        }
    }
    return .{};
}

fn extractCallLineContext(source: []const u8, start: u32, end: u32) []const u8 {
    if (start >= source.len or end > source.len or start > end) return "";
    var line_start: usize = start;
    while (line_start > 0 and source[line_start - 1] != '\n') line_start -= 1;
    var line_end: usize = end;
    while (line_end < source.len and source[line_end] != '\n') line_end += 1;
    const raw = mem.trim(u8, source[line_start..line_end], " \t\r\n");
    if (raw.len <= 320) return raw;
    return raw[0..320];
}

fn extractResultUsage(gpa: Gpa, source: []const u8, start: u32, end: u32) ![]const u8 {
    if (start >= source.len or end > source.len or start > end) return "";
    var line_start: usize = start;
    while (line_start > 0 and source[line_start - 1] != '\n') line_start -= 1;
    var line_end: usize = end;
    while (line_end < source.len and source[line_end] != '\n') line_end += 1;

    const before = mem.trim(u8, source[line_start..start], " \t\r");
    const after = mem.trim(u8, source[end..line_end], " \t\r");

    const has_try = mem.endsWith(u8, before, "try") or mem.find(u8, before, "try ") != null;
    const has_catch = mem.startsWith(u8, after, "catch") or mem.find(u8, after, " catch ") != null;
    const has_orelse = mem.startsWith(u8, after, "orelse") or mem.find(u8, after, " orelse ") != null;

    var lhs_target: ?[]const u8 = null;
    var is_discard = false;
    var is_return = false;

    if (mem.startsWith(u8, before, "return")) {
        is_return = true;
    } else if (mem.findScalar(u8, before, '=')) |eq| {
        const lhs_raw = mem.trim(u8, before[0..eq], " \t");
        if (mem.eql(u8, lhs_raw, "_")) {
            is_discard = true;
        } else if (lhs_raw.len > 0) {
            var rhs_name = lhs_raw;
            if (mem.startsWith(u8, rhs_name, "const ")) rhs_name = mem.trimStart(u8, rhs_name["const ".len..], " \t");
            if (mem.startsWith(u8, rhs_name, "var ")) rhs_name = mem.trimStart(u8, rhs_name["var ".len..], " \t");
            if (mem.findScalar(u8, rhs_name, ':')) |colon| {
                rhs_name = mem.trim(u8, rhs_name[0..colon], " \t");
            }
            if (rhs_name.len > 0 and rhs_name.len <= 48) lhs_target = rhs_name;
        }
    }

    var buf: std.ArrayList(u8) = .empty;
    if (has_try) try buf.appendSlice(gpa, "try");
    if (has_catch) {
        if (buf.items.len > 0) try buf.appendSlice(gpa, " + ");
        try buf.appendSlice(gpa, "catch");
    }
    if (has_orelse) {
        if (buf.items.len > 0) try buf.appendSlice(gpa, " + ");
        try buf.appendSlice(gpa, "orelse");
    }
    if (is_return) {
        if (buf.items.len > 0) try buf.appendSlice(gpa, " → ");
        try buf.appendSlice(gpa, "return");
    } else if (is_discard) {
        if (buf.items.len > 0) try buf.appendSlice(gpa, " → ");
        try buf.appendSlice(gpa, "discarded (_)");
    } else if (lhs_target) |target| {
        if (buf.items.len > 0) try buf.appendSlice(gpa, " → ");
        try buf.appendSlice(gpa, target);
    }
    return buf.toOwnedSlice(gpa);
}

fn hasComponent(path: []const u8, name: []const u8) bool {
    var it = mem.splitAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (mem.eql(u8, part, name)) return true;
    }
    return false;
}

const is_ident_char_tbl: [256]bool = blk: {
    var t = mem.zeroes([256]bool);
    var c: u8 = 'a';
    while (c <= 'z') : (c += 1) t[c] = true;
    c = 'A';
    while (c <= 'Z') : (c += 1) t[c] = true;
    c = '0';
    while (c <= '9') : (c += 1) t[c] = true;
    t['_'] = true;
    break :blk t;
};

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| {
        if (!is_ident_char_tbl[c]) return false;
    }
    return true;
}

test "generated detection uses headers, not filenames" {
    const alloc = std.testing.allocator;
    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    defer m.config.generated_paths.deinit(alloc);
    defer m.config.generated_markers.deinit(alloc);

    try std.testing.expect(detectGenerated(&m, "// Code generated by codegen. DO NOT EDIT.\nconst x = 1;\n", "src/a.zig") != null);
    try std.testing.expect(detectGenerated(&m, "// @generated\nconst x = 1;\n", "src/a.zig") != null);
    try std.testing.expect(detectGenerated(&m, "// just a normal comment\nconst x = 1;\n", "src/generated.zig") == null);

    try m.config.generated_paths.append(alloc, "src/proto_gen/**");
    try std.testing.expect(detectGenerated(&m, "const x = 1;\n", "src/proto_gen/a.zig") != null);
}

test "allocator and io signature detection" {
    try std.testing.expect(looksAllocator("std.mem.Allocator"));
    try std.testing.expect(looksAllocator("std.heap.ArenaAllocator"));
    try std.testing.expect(looksAllocator("gpa"));
    try std.testing.expect(looksIo("std.Io"));
    try std.testing.expect(looksIo("*std.Io.Writer"));
    try std.testing.expect(looksIo("io"));
    try std.testing.expect(!looksIo("std.mem.Allocator"));
    try std.testing.expect(looksAllocator("req.arena"));
    try std.testing.expect(looksIo("req.io"));
    try std.testing.expect(looksIoType("*http.Response"));
}

test "nesting depth ignores else-if chains and struct literals" {
    const src =
        \\const S = struct { a: u32 };
        \\fn outer(a: bool, b: bool) void {
        \\    const value = S{ .a = 1 };
        \\    _ = value;
        \\    if (a) {
        \\        if (b) {
        \\            call();
        \\        }
        \\    } else if (b) {
        \\        other();
        \\    }
        \\}
    ;
    var ast = try Ast.parse(std.testing.allocator, src, .{});
    defer ast.deinit(std.testing.allocator);

    var fn_node: ?Ast.Node.Index = null;
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag == .fn_decl) {
            fn_node = @fromBackingInt(@intCast(raw));
            break;
        }
    }
    const node = fn_node orelse return error.TestExpectedFunction;
    const depth = nestingDepth(&ast, model.spanStart(&ast, node), model.spanEnd(&ast, node));
    try std.testing.expectEqual(@as(u32, 2), depth);
}

test "nesting depth counts loops and switch" {
    const src =
        \\fn f(items: []const u8) void {
        \\    for (items) |item| {
        \\        while (item == 'x') {
        \\            switch (item) {
        \\                'x' => {},
        \\                else => {},
        \\            }
        \\        }
        \\    }
        \\}
    ;
    var ast = try Ast.parse(std.testing.allocator, src, .{});
    defer ast.deinit(std.testing.allocator);

    var fn_node: ?Ast.Node.Index = null;
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag == .fn_decl) {
            fn_node = @fromBackingInt(@intCast(raw));
            break;
        }
    }
    const node = fn_node orelse return error.TestExpectedFunction;
    const depth = nestingDepth(&ast, model.spanStart(&ast, node), model.spanEnd(&ast, node));
    try std.testing.expectEqual(@as(u32, 3), depth);
}

fn extractTestSource(alloc: Gpa, source: [:0]const u8) !Model {
    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const file_idx = try m.addFile("src/a.zig", source);
    var ast = try Ast.parse(alloc, source, .{});
    const test_spans = try collectTestSpans(alloc, &ast);
    try extractImports(&m, &ast, source, file_idx, test_spans);
    try markImportTestUsage(&m, &ast, file_idx, test_spans);
    return m;
}

fn importByAlias(m: *const Model, file_idx: u32, alias: []const u8) !model.Import {
    for (m.files.items[file_idx].imports.items) |imp| {
        const existing = imp.alias orelse continue;
        if (mem.eql(u8, existing, alias)) return imp;
    }
    return error.TestExpectedImport;
}

test "marks an import used only in tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\const std = @import("std");
        \\const helper = @import("helper.zig");
        \\const prod = @import("prod.zig");
        \\
        \\pub fn use() void {
        \\    _ = prod.value;
        \\}
        \\
        \\test "uses helper" {
        \\    _ = helper.value;
        \\}
    );

    const helper = try importByAlias(&m, 0, "helper");
    try std.testing.expectEqual(@as(u32, 1), helper.test_refs);
    try std.testing.expectEqual(@as(u32, 0), helper.prod_refs);
    try std.testing.expect(!helper.in_test);

    const prod = try importByAlias(&m, 0, "prod");
    try std.testing.expectEqual(@as(u32, 0), prod.test_refs);
    try std.testing.expectEqual(@as(u32, 1), prod.prod_refs);
}

test "marks imports declared inside a test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\test "local helper" {
        \\    const local = @import("local.zig");
        \\    _ = local.value;
        \\}
    );

    const local = try importByAlias(&m, 0, "local");
    try std.testing.expect(local.in_test);
    try std.testing.expectEqual(@as(u32, 1), local.test_refs);
    try std.testing.expectEqual(@as(u32, 0), local.prod_refs);
}

test "direct imports have no alias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\comptime {
        \\    _ = @import("all_tests.zig");
        \\}
    );

    const imp = m.files.items[0].imports.items[0];
    try std.testing.expect(imp.alias == null);
    try std.testing.expectEqual(@as(u32, 0), imp.test_refs);
    try std.testing.expectEqual(@as(u32, 0), imp.prod_refs);
}

test "counts alias references in types and builtins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\const types = @import("types.zig");
        \\const helpers = @import("helpers.zig");
        \\const ignored = @import("ignored.zig");
        \\
        \\pub fn use(x: types.Value) void {
        \\    _ = x;
        \\    _ = @hasDecl(helpers, "answer");
        \\}
        \\
        \\test "ignored" {
        \\    _ = ignored;
        \\}
    );

    const types = try importByAlias(&m, 0, "types");
    try std.testing.expectEqual(@as(u32, 1), types.prod_refs);
    try std.testing.expectEqual(@as(u32, 0), types.test_refs);

    const helpers = try importByAlias(&m, 0, "helpers");
    try std.testing.expectEqual(@as(u32, 1), helpers.prod_refs);

    const ignored = try importByAlias(&m, 0, "ignored");
    try std.testing.expectEqual(@as(u32, 0), ignored.prod_refs);
    try std.testing.expectEqual(@as(u32, 1), ignored.test_refs);
}

test "keeps file-scope and test-local declarations separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\const shared = @import("shared.zig");
        \\
        \\pub fn use() void {
        \\    _ = shared.value;
        \\}
        \\
        \\test "local" {
        \\    const shared = @import("shared.zig");
        \\    _ = shared.value;
        \\    _ = @import("direct.zig");
        \\}
    );

    try std.testing.expectEqual(@as(usize, 3), m.files.items[0].imports.items.len);

    var file_scope = false;
    var test_local = false;
    var direct_local = false;
    for (m.files.items[0].imports.items) |imp| {
        if (mem.eql(u8, imp.raw, "shared.zig") and !imp.in_test) {
            file_scope = true;
            try std.testing.expectEqual(@as(u32, 1), imp.prod_refs);
        } else if (mem.eql(u8, imp.raw, "shared.zig") and imp.in_test) {
            test_local = true;
            try std.testing.expect(imp.isTestOnly());
        } else if (mem.eql(u8, imp.raw, "direct.zig")) {
            direct_local = true;
            try std.testing.expect(imp.alias == null);
            try std.testing.expect(imp.in_test);
        }
    }
    try std.testing.expect(file_scope);
    try std.testing.expect(test_local);
    try std.testing.expect(direct_local);
}

test "unnamed test registration imports stay file-scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\test {
        \\    _ = @import("all_tests.zig");
        \\}
        \\
        \\test "named" {
        \\    _ = @import("local.zig");
        \\}
    );

    for (m.files.items[0].imports.items) |imp| {
        if (mem.eql(u8, imp.raw, "all_tests.zig")) {
            try std.testing.expect(!imp.in_test);
        } else if (mem.eql(u8, imp.raw, "local.zig")) {
            try std.testing.expect(imp.in_test);
        } else {
            return error.TestUnexpectedImport;
        }
    }
}

test "marks public import aliases as exported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\pub const public_helper = @import("public.zig");
        \\const private_helper = @import("private.zig");
    );

    try std.testing.expect((try importByAlias(&m, 0, "public_helper")).exported);
    try std.testing.expect(!(try importByAlias(&m, 0, "private_helper")).exported);
}

fn extractTypesTestSource(alloc: Gpa, source: [:0]const u8) !Model {
    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const file_idx = try m.addFile("src/a.zig", source);
    var ast = try Ast.parse(alloc, source, .{});
    const test_spans = try collectTestSpans(alloc, &ast);
    const containers = try collectContainers(&m, &ast, source, file_idx, test_spans);
    var fbuf: [1]Ast.Node.Index = undefined;
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const proto = ast.fullFnProto(&fbuf, node) orelse continue;
        const name_tok = proto.name_token orelse continue;
        const name = ast.tokenSlice(name_tok);
        if (name.len == 0) continue;
        const start = model.spanStart(&ast, node);
        const end = model.spanEnd(&ast, node);
        const parent_container = containerFor(containers, start, end);
        const fn_idx: u32 = @intCast(m.fns.items.len);
        try m.fns.append(alloc, .{
            .name = name,
            .parent = if (parent_container) |c| c.name else null,
            .file = file_idx,
            .line = Model.lineOf(source, start),
            .end_line = Model.lineOf(source, end),
            .start = start,
            .end = end,
            .params = @intCast(proto.ast.params.len),
            .complexity = 1,
            .nesting = 0,
            .loc = 1,
            .is_pub = proto.visib_token != null,
            .has_doc = false,
            .in_test = insideTestSpan(test_spans, start),
        });
        try m.files.items[file_idx].fns.append(alloc, fn_idx);
    }
    try extractFieldAccesses(&m, &ast, source, file_idx);
    try markDeclTestUsage(&m, &ast, source, file_idx, test_spans);
    return m;
}

fn fnByName(m: *const Model, name: []const u8) !model.FnInfo {
    for (m.fns.items) |f| {
        if (mem.eql(u8, f.name, name)) return f;
    }
    return error.TestExpectedFn;
}

fn typeByName(m: *const Model, name: []const u8) !model.TypeInfo {
    for (m.types.items) |t| {
        if (mem.eql(u8, t.name, name)) return t;
    }
    return error.TestExpectedType;
}

test "marks a private type used only in tests as test-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const std = @import("std");
        \\const CaptureHttp = struct {
        \\    url: []u8 = &.{},
        \\    fn send(self: *CaptureHttp) void {
        \\        _ = self;
        \\    }
        \\};
        \\const capture_vtable = CaptureHttp.send;
        \\fn testContext() void {
        \\    _ = capture_vtable;
        \\}
        \\pub fn prod() void {}
        \\test "uses capture" {
        \\    var c = CaptureHttp{};
        \\    c.send();
        \\    _ = c.url;
        \\}
    );

    const capture = try typeByName(&m, "CaptureHttp");
    try std.testing.expect(!capture.is_pub);
    try std.testing.expectEqual(@as(u32, 1), capture.test_refs);
    // The self-reference inside the struct's own methods is not a prod use.
    try std.testing.expectEqual(@as(u32, 0), capture.prod_refs);
    try std.testing.expect(capture.isTestOnly());
}

test "keeps a private type referenced from production code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Helper = struct {
        \\    x: u32 = 0,
        \\};
        \\pub fn use() u32 {
        \\    const h = Helper{};
        \\    return h.x;
        \\}
        \\test "also in test" {
        \\    _ = Helper{};
        \\}
    );

    const helper = try typeByName(&m, "Helper");
    try std.testing.expectEqual(@as(u32, 1), helper.prod_refs);
    try std.testing.expectEqual(@as(u32, 1), helper.test_refs);
    try std.testing.expect(!helper.isTestOnly());
}

test "keeps a private type reachable only through production helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Helper = struct {
        \\    x: u32 = 0,
        \\};
        \\fn inner() u32 {
        \\    return Helper{}.x;
        \\}
        \\pub fn outer() u32 {
        \\    return inner();
        \\}
        \\test "also in test" {
        \\    _ = Helper{};
        \\}
    );

    const helper = try typeByName(&m, "Helper");
    try std.testing.expectEqual(@as(u32, 1), helper.prod_refs);
    try std.testing.expect(!helper.isTestOnly());
}

test "keeps a public type referenced only from tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\pub const PublicCapture = struct {
        \\    url: []u8 = &.{},
        \\};
        \\test "uses public capture" {
        \\    _ = PublicCapture{};
        \\}
    );

    const capture = try typeByName(&m, "PublicCapture");
    try std.testing.expect(capture.is_pub);
    try std.testing.expect(!capture.isTestOnly());
}

test "marks a type declared inside a test as test-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\test "local case" {
        \\    const Case = struct {
        \\        x: u32,
        \\    };
        \\    _ = Case{ .x = 1 };
        \\}
    );

    const case = try typeByName(&m, "Case");
    try std.testing.expect(case.in_test);
    try std.testing.expect(case.isTestOnly());
}

test "marks a case-table element type used only from tests as test-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Case = struct {
        \\    x: u32,
        \\};
        \\const cases = [_]Case{ .{ .x = 1 }, .{ .x = 2 } };
        \\test "uses cases" {
        \\    _ = cases[0].x;
        \\}
    );

    const case = try typeByName(&m, "Case");
    try std.testing.expectEqual(@as(u32, 0), case.prod_refs);
    try std.testing.expect(case.test_refs > 0);
    try std.testing.expect(case.isTestOnly());
}

test "marks a type used only as a field type inside a test double as test-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Inner = struct {
        \\    v: u32 = 0,
        \\};
        \\const Outer = struct {
        \\    inner: Inner = .{},
        \\};
        \\test "uses outer" {
        \\    var o = Outer{};
        \\    _ = o.inner.v;
        \\}
    );

    try std.testing.expect((try typeByName(&m, "Outer")).isTestOnly());
    try std.testing.expect((try typeByName(&m, "Inner")).isTestOnly());
}

test "same-name locals in tests do not inherit production reachability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const CaptureHttp = struct {
        \\    url: []u8 = &.{},
        \\    fn send(self: *CaptureHttp) void {
        \\        _ = self;
        \\    }
        \\};
        \\const capture_vtable = CaptureHttp.send;
        \\fn testContext() void {
        \\    _ = capture_vtable;
        \\}
        \\pub fn prod(ctx: u32) u32 {
        \\    return ctx;
        \\}
        \\test "uses capture" {
        \\    var ctx = CaptureHttp{};
        \\    ctx.send();
        \\    _ = ctx.url;
        \\    testContext();
        \\}
    );

    const capture = try typeByName(&m, "CaptureHttp");
    try std.testing.expectEqual(@as(u32, 0), capture.prod_refs);
    try std.testing.expect(capture.isTestOnly());
}

test "nested pub under a private container is not public" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Double = struct {
        \\    pub const Opts = struct {
        \\        x: u32 = 0,
        \\    };
        \\    fn make() Opts {
        \\        return .{};
        \\    }
        \\    pub fn send(self: *Double) void {
        \\        _ = self;
        \\    }
        \\};
        \\test "uses double" {
        \\    var d = Double{};
        \\    _ = d.make();
        \\    d.send();
        \\}
    );

    try std.testing.expect(!(try typeByName(&m, "Opts")).is_pub);
    try std.testing.expect((try typeByName(&m, "Opts")).isTestOnly());
    try std.testing.expect((try typeByName(&m, "Double")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "make")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "send")).isTestOnly());
}

test "marks test-only functions, transitive helpers, and in-test functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\fn prodHelper() u32 {
        \\    return 1;
        \\}
        \\pub fn prodEntry() u32 {
        \\    return prodHelper();
        \\}
        \\fn leafTestHelper() u32 {
        \\    return 2;
        \\}
        \\fn testHelper() u32 {
        \\    return leafTestHelper();
        \\}
        \\fn makeFakeType() type {
        \\    return struct {
        \\        pub fn fakeMethod() void {}
        \\    };
        \\}
        \\test "exercises helpers" {
        \\    const Local = struct {
        \\        pub fn localMethod() void {}
        \\    };
        \\    Local.localMethod();
        \\    _ = testHelper();
        \\    const Fake = makeFakeType();
        \\    Fake.fakeMethod();
        \\    _ = prodEntry();
        \\}
    );

    try std.testing.expect(!(try fnByName(&m, "prodEntry")).isTestOnly());
    try std.testing.expect(!(try fnByName(&m, "prodHelper")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "testHelper")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "leafTestHelper")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "makeFakeType")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "fakeMethod")).isTestOnly());
    try std.testing.expect((try fnByName(&m, "localMethod")).isTestOnly());
}

test "tagged unions are recorded as types and own their methods" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Kind = enum { a, b, c };
        \\pub const Msg = union(enum) {
        \\    a: u8,
        \\    b: u16,
        \\    c: u32,
        \\    pub fn describe(self: Msg) u8 {
        \\        _ = self;
        \\        return 0;
        \\    }
        \\};
        \\const Small = union(enum) {
        \\    a: u8,
        \\    fn smallMethod() void {}
        \\};
        \\const Tagged = union(Kind) {
        \\    a: u8,
        \\    b: u16,
        \\    c: u32,
        \\    fn taggedMethod() void {}
        \\};
    );

    try std.testing.expectEqual(@as(usize, 3), (try typeByName(&m, "Msg")).fields.items.len);
    _ = try typeByName(&m, "Small");
    _ = try typeByName(&m, "Tagged");
    try std.testing.expectEqualStrings("Msg", (try fnByName(&m, "describe")).parent.?);
    try std.testing.expectEqualStrings("Small", (try fnByName(&m, "smallMethod")).parent.?);
    try std.testing.expectEqualStrings("Tagged", (try fnByName(&m, "taggedMethod")).parent.?);
}

test "fields of an inline union or struct field stay out of the outer container" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Holder = struct {
        \\    inner: union(enum) { x: u8, y: u16 },
        \\    pair: struct { p: u8, q: u8 },
        \\    z: u8,
        \\};
    );

    const holder = try typeByName(&m, "Holder");
    try std.testing.expectEqual(@as(usize, 3), holder.fields.items.len);
    for (m.fields.items) |field| {
        try std.testing.expect(mem.eql(u8, field.name, "inner") or
            mem.eql(u8, field.name, "pair") or
            mem.eql(u8, field.name, "z"));
    }
}

test "locals initialised with any struct literal form get the struct type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTypesTestSource(alloc,
        \\const Foo = struct { a: u32 = 0, b: u32 = 0 };
        \\fn empty() u32 {
        \\    const f = Foo{};
        \\    return f.a;
        \\}
        \\fn one() u32 {
        \\    const f = Foo{ .a = 1 };
        \\    return f.a;
        \\}
        \\fn oneComma() u32 {
        \\    const f = Foo{ .a = 1, };
        \\    return f.a;
        \\}
        \\fn two() u32 {
        \\    const f = Foo{ .a = 1, .b = 2 };
        \\    return f.a;
        \\}
        \\fn twoComma() u32 {
        \\    const f = Foo{ .a = 1, .b = 2, };
        \\    return f.a;
        \\}
    );

    const foo = try typeByName(&m, "Foo");
    try std.testing.expectEqual(@as(u32, 5), m.fields.items[foo.fields.items[0]].reads);
}

test "two imports of one file keep both aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractTestSource(alloc,
        \\const one = @import("shared.zig");
        \\const two = @import("shared.zig");
        \\pub fn use() void {
        \\    _ = one.x;
        \\    _ = two.y;
        \\}
    );

    try std.testing.expectEqual(@as(usize, 1), m.files.items[0].imports.items.len);
    const imp = m.files.items[0].imports.items[0];
    try std.testing.expect(imp.hasAlias("one"));
    try std.testing.expect(imp.hasAlias("two"));
    try std.testing.expect(!imp.hasAlias("three"));
    try std.testing.expectEqual(@as(u32, 2), imp.prod_refs);
}

test "directory walk follows symlinks to regular files once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tree/inner");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/inner/real.zig", .data = "pub fn real() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/ext.zig", .data = "pub fn ext() void {}\n" });
    // Two links to a file outside the tree: parsed once.
    try tmp.dir.symLink(io, "../outside/ext.zig", "tree/linked.zig", .{});
    try tmp.dir.symLink(io, "../outside/ext.zig", "tree/again.zig", .{});
    // A link to a file already reached through the walk: not parsed twice.
    try tmp.dir.symLink(io, "inner/real.zig", "tree/to_real.zig", .{});
    // Links to directories, including a cycle, are not followed.
    try tmp.dir.symLink(io, "inner", "tree/dir.zig", .{ .is_directory = true });
    try tmp.dir.symLink(io, ".", "tree/loop.zig", .{ .is_directory = true });
    // A dangling link is ignored.
    try tmp.dir.symLink(io, "missing.zig", "tree/dangling.zig", .{});

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const arg = try alloc.print(".zig-cache/tmp/{s}/tree", .{&tmp.sub_path});
    try addPath(&m, io, arg);

    try std.testing.expectEqual(@as(usize, 2), m.files.items.len);
    var saw_real = false;
    var saw_ext = false;
    for (m.fns.items) |f| {
        if (mem.eql(u8, f.name, "real")) saw_real = true;
        if (mem.eql(u8, f.name, "ext")) saw_ext = true;
    }
    try std.testing.expect(saw_real);
    try std.testing.expect(saw_ext);
}
