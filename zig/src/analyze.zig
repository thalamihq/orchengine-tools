const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const model = @import("model.zig");
const graph = @import("graph.zig");
const architecture = @import("architecture.zig");

const Model = model.Model;
const Gpa = model.Gpa;
const no_fn = model.no_fn;

pub fn run(model_ptr: *Model) !void {
    try buildIndices(model_ptr);
    if (model_ptr.config.track_capabilities) computeCapabilities(model_ptr);
    try findCycles(model_ptr);
    try findModuleCycles(model_ptr);
    try addImportCycleFindings(model_ptr);
    try addModuleCycleFindings(model_ptr);
    try addCallCycleFindings(model_ptr);
    try addUncalledPrivateFindings(model_ptr);
    try addTestOnlyImportFindings(model_ptr);
    try architecture.addFindings(model_ptr);
    model_ptr.applySuppressions();
    computeDebt(model_ptr);
    try computeChains(model_ptr);
}

fn buildIndices(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;

    // Per-file function name index. Duplicate names are marked ambiguous.
    for (model_ptr.files.items) |*file| {
        for (file.fns.items) |fn_idx| {
            const name = model_ptr.fns.items[fn_idx].name;
            const gop = try file.fn_names.getOrPut(gpa, name);
            if (!gop.found_existing) {
                gop.value_ptr.* = fn_idx;
            } else if (gop.value_ptr.* != no_fn) {
                gop.value_ptr.* = no_fn;
            }

            // `alias.name()` reaches only the imported file's own declarations,
            // never the methods of types nested in it.
            if (model_ptr.fns.items[fn_idx].in_container) continue;
            const root_gop = try file.root_fn_names.getOrPut(gpa, name);
            if (!root_gop.found_existing) {
                root_gop.value_ptr.* = fn_idx;
            } else if (root_gop.value_ptr.* != no_fn) {
                root_gop.value_ptr.* = no_fn;
            }
        }
    }

    // Globally unique function names.
    for (model_ptr.fns.items, 0..) |f, i| {
        const gop = try model_ptr.global_fn.getOrPut(gpa, f.name);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(i);
        } else if (gop.value_ptr.* != no_fn) {
            gop.value_ptr.* = no_fn;
            model_ptr.ambiguous_names += 1;
        }
    }

    // Resolve imports and aliases.
    for (model_ptr.files.items, 0..) |*file, file_idx| {
        for (file.imports.items) |*imp| {
            imp.resolved = model_ptr.resolveImport(@intCast(file_idx), imp.raw);
            if (imp.resolved) |target| {
                if (imp.alias) |alias| {
                    try file.aliases.put(gpa, alias, target);
                }
                for (imp.extra_aliases) |alias| {
                    try file.aliases.put(gpa, alias, target);
                }
            } else if (!Model.isExternalImport(imp.raw) and !file.generated) {
                if (model_ptr.resolveImportPath(@intCast(file_idx), imp.raw)) |target_path| {
                    if (model_ptr.excluded_by_path.contains(target_path)) {
                        imp.excluded = true;
                        continue;
                    }
                }
                try model_ptr.module_imports.append(gpa, .{
                    .raw = imp.raw,
                    .file = @intCast(file_idx),
                    .line = imp.line,
                });
            }
        }
    }

    // Resolve calls.
    for (model_ptr.calls.items, 0..) |*call, call_idx| {
        const caller = call.caller orelse continue;
        const caller_info = model_ptr.fns.items[caller];
        const caller_file = caller_info.file;
        const file = &model_ptr.files.items[caller_file];
        var found: ?u32 = null;
        var confidence: model.Confidence = .unresolved;

        if (call.receiver) |recv| {
            if (isExternalReceiver(recv)) {
                call.confidence = .external;
                model_ptr.external_calls += 1;
                continue;
            }

            if (mem.eql(u8, recv, "self")) {
                if (selfScope(model_ptr, caller_info)) |scope| {
                    if (findMethod(model_ptr, caller_file, scope, call.name)) |fn_idx| {
                        found = fn_idx;
                        confidence = .method;
                    }
                }
            } else if (thisAliasScope(model_ptr, caller_info, recv)) |scope| {
                if (findMethod(model_ptr, caller_file, scope, call.name)) |fn_idx| {
                    found = fn_idx;
                    confidence = .method;
                }
            } else if (file.aliases.get(recv)) |target_file| {
                if (model_ptr.files.items[target_file].root_fn_names.get(call.name)) |fn_idx| {
                    if (fn_idx != no_fn) {
                        found = fn_idx;
                        confidence = .alias;
                    }
                }
            } else if (resolveTypeScope(model_ptr, caller_info, recv)) |scope| {
                if (findMethod(model_ptr, caller_file, scope, call.name)) |fn_idx| {
                    found = fn_idx;
                    confidence = .method;
                }
            }
        } else {
            if (file.fn_names.get(call.name)) |fn_idx| {
                if (fn_idx != no_fn) {
                    found = fn_idx;
                    confidence = .same_file;
                }
            } else if (model_ptr.global_fn.get(call.name)) |fn_idx| {
                if (fn_idx != no_fn) {
                    const target_file = model_ptr.fns.items[fn_idx].file;
                    if (importsFile(model_ptr, caller_file, target_file)) {
                        found = fn_idx;
                        confidence = .global;
                    }
                }
            }
        }

        if (found) |callee| {
            call.resolved = callee;
            call.confidence = confidence;
            model_ptr.resolved_calls += 1;
            try model_ptr.fns.items[callee].callers.append(gpa, caller);
            try model_ptr.fns.items[caller].call_sites.append(gpa, @intCast(call_idx));
        } else {
            model_ptr.unresolved_calls += 1;
        }
    }
}

fn isExternalReceiver(recv: []const u8) bool {
    if (mem.eql(u8, recv, "std") or mem.eql(u8, recv, "builtin")) return true;
    if (mem.startsWith(u8, recv, "std.")) return true;
    if (mem.startsWith(u8, recv, "@")) return true;
    return false;
}

fn importsFile(model_ptr: *Model, from: u32, target: u32) bool {
    for (model_ptr.files.items[from].imports.items) |imp| {
        if (imp.resolved == target) return true;
    }
    return false;
}

/// The container a function's declarations live in: a named type, or the file
/// itself when the file is a struct.
const Scope = union(enum) {
    root,
    type: u32,

    fn typeId(self: Scope) ?u32 {
        return switch (self) {
            .root => null,
            .type => |id| id,
        };
    }
};

/// Where a function's own declarations (and its lexical lookups) start.
fn lexicalStart(f: model.FnInfo) Scope {
    return if (f.parent_type) |id| .{ .type = id } else .root;
}

fn enclosingScope(model_ptr: *Model, scope: Scope) ?Scope {
    const id = scope.typeId() orelse return null;
    return if (model_ptr.types.items[id].parent) |parent| .{ .type = parent } else .root;
}

/// The type `self` refers to inside `f`. File-scope functions only have one
/// when the file is itself a struct; functions inside anonymous containers
/// have none.
fn selfScope(model_ptr: *Model, f: model.FnInfo) ?Scope {
    if (f.parent_type) |id| return .{ .type = id };
    if (!f.in_container and model_ptr.files.items[f.file].root_is_struct) return .root;
    return null;
}

/// Resolves a `const Self = @This();` receiver by walking outward from the
/// caller's container to the first one that declares the alias.
fn thisAliasScope(model_ptr: *Model, f: model.FnInfo, recv: []const u8) ?Scope {
    const file = &model_ptr.files.items[f.file];
    var scope: ?Scope = lexicalStart(f);
    while (scope) |s| : (scope = enclosingScope(model_ptr, s)) {
        for (file.this_aliases.items) |alias| {
            if (alias.scope == s.typeId() and mem.eql(u8, alias.name, recv)) return s;
        }
    }
    return null;
}

/// The type named `name` declared directly in `scope`, or null when there is
/// none or more than one.
fn childType(model_ptr: *Model, file_idx: u32, scope: Scope, name: []const u8) ?u32 {
    var found: ?u32 = null;
    for (model_ptr.files.items[file_idx].types.items) |type_id| {
        const t = model_ptr.types.items[type_id];
        if (t.parent != scope.typeId()) continue;
        if (!mem.eql(u8, t.name, name)) continue;
        if (found != null) return null;
        found = type_id;
    }
    return found;
}

/// Resolves a (possibly dotted) type reference the way Zig scopes names: the
/// first segment is looked up in the caller's container and then each
/// enclosing one, and later segments are members of the previous type.
fn resolveTypeScope(model_ptr: *Model, f: model.FnInfo, recv: []const u8) ?Scope {
    var parts = mem.splitScalar(u8, recv, '.');
    const first = parts.next() orelse return null;
    var current: ?u32 = null;
    var scope: ?Scope = lexicalStart(f);
    while (scope) |s| : (scope = enclosingScope(model_ptr, s)) {
        if (childType(model_ptr, f.file, s, first)) |id| {
            current = id;
            break;
        }
    }
    var type_id = current orelse return null;
    while (parts.next()) |segment| {
        type_id = childType(model_ptr, f.file, .{ .type = type_id }, segment) orelse return null;
    }
    return .{ .type = type_id };
}

fn findMethod(model_ptr: *Model, file_idx: u32, scope: Scope, fn_name: []const u8) ?u32 {
    var found: ?u32 = null;
    for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
        const f = model_ptr.fns.items[fn_idx];
        const is_member = switch (scope) {
            .root => !f.in_container,
            .type => |id| f.parent_type == id,
        };
        if (!is_member) continue;
        if (!mem.eql(u8, f.name, fn_name)) continue;
        if (found != null) return null;
        found = fn_idx;
    }
    return found;
}

// ---------------------------------------------------------------------------
// Capabilities (allocator / Io)

fn computeCapabilities(model_ptr: *Model) void {
    const gpa = model_ptr.gpa;
    const nfns = model_ptr.fns.items.len;
    if (nfns == 0) return;

    const in_queue = gpa.alloc(bool, nfns) catch return;
    defer gpa.free(in_queue);
    @memset(in_queue, false);

    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(gpa);

    for (model_ptr.fns.items) |*f| {
        f.needs_allocator = f.sig_allocator or f.direct_allocator;
        f.needs_io = f.sig_io or f.direct_io or (model_ptr.config.debug_io and f.debug_io);
        if (model_ptr.config.debug_io and f.debug_io and f.io_source == .none) f.io_source = .local;
    }

    for (model_ptr.fns.items, 0..) |f, i| {
        if (f.needs_allocator or f.needs_io) {
            in_queue[i] = true;
            queue.append(gpa, @intCast(i)) catch return;
        }
    }

    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const callee_idx = queue.items[index];
        in_queue[callee_idx] = false;
        const callee = model_ptr.fns.items[callee_idx];

        for (callee.callers.items) |caller_idx| {
            var changed = false;
            const caller = &model_ptr.fns.items[caller_idx];

            if (callee.needs_allocator and !caller.needs_allocator) {
                caller.needs_allocator = true;
                if (!caller.sig_allocator and !caller.direct_allocator) {
                    caller.inherited_allocator = true;
                    if (caller.alloc_source == .none) {
                        caller.alloc_source = if (caller.parent_allocator) .field else .inherited;
                    }
                }
                changed = true;
            }
            if (callee.needs_io and !caller.needs_io) {
                caller.needs_io = true;
                if (!caller.sig_io and !caller.direct_io) {
                    caller.inherited_io = true;
                    if (caller.io_source == .none) {
                        caller.io_source = if (caller.parent_io) .field else .inherited;
                    }
                }
                changed = true;
            }

            if (changed and !in_queue[caller_idx]) {
                in_queue[caller_idx] = true;
                queue.append(gpa, caller_idx) catch return;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Cycles (Tarjan strongly connected components)

const ImportTarjan = struct {
    model: *Model,
    index: []i32,
    low: []u32,
    on_stack: []bool,
    stack: std.ArrayList(u32) = .empty,
    next_index: u32 = 0,
    cycles: *std.ArrayList(model.Cycle),
};

fn importStrongconnect(t: *ImportTarjan, v: u32) !void {
    const gpa = t.model.gpa;
    t.index[v] = @intCast(t.next_index);
    t.low[v] = t.next_index;
    t.next_index += 1;
    try t.stack.append(gpa, v);
    t.on_stack[v] = true;

    for (t.model.files.items[v].imports.items) |imp| {
        const w = imp.resolved orelse continue;
        if (t.index[w] < 0) {
            try importStrongconnect(t, w);
            t.low[v] = @min(t.low[v], t.low[w]);
        } else if (t.on_stack[w]) {
            t.low[v] = @min(t.low[v], @as(u32, @intCast(t.index[w])));
        }
    }

    if (t.low[v] == @as(u32, @intCast(t.index[v]))) {
        var component: std.ArrayList(u32) = .empty;
        defer component.deinit(gpa);
        while (true) {
            const w = t.stack.pop().?;
            t.on_stack[w] = false;
            try component.append(gpa, w);
            if (w == v) break;
        }

        var self_loop = false;
        if (component.items.len == 1) {
            const only = component.items[0];
            for (t.model.files.items[only].imports.items) |imp| {
                if (imp.resolved == only) {
                    self_loop = true;
                    break;
                }
            }
        }
        if (component.items.len > 1 or self_loop) {
            const nodes = try gpa.dupe(u32, component.items);
            const cycle_id: u32 = @intCast(t.cycles.items.len);
            try t.cycles.append(gpa, .{ .nodes = nodes });
            for (nodes) |file_idx| {
                t.model.files.items[file_idx].in_import_cycle = true;
                t.model.files.items[file_idx].cycle_id = cycle_id;
            }
        }
    }
}

const CallTarjan = struct {
    model: *Model,
    index: []i32,
    low: []u32,
    on_stack: []bool,
    stack: std.ArrayList(u32) = .empty,
    next_index: u32 = 0,
    cycles: *std.ArrayList(model.Cycle),
};

fn callStrongconnect(t: *CallTarjan, v: u32) !void {
    const gpa = t.model.gpa;
    t.index[v] = @intCast(t.next_index);
    t.low[v] = t.next_index;
    t.next_index += 1;
    try t.stack.append(gpa, v);
    t.on_stack[v] = true;

    for (t.model.fns.items[v].call_sites.items) |call_idx| {
        const w = t.model.calls.items[call_idx].resolved orelse continue;
        if (t.index[w] < 0) {
            try callStrongconnect(t, w);
            t.low[v] = @min(t.low[v], t.low[w]);
        } else if (t.on_stack[w]) {
            t.low[v] = @min(t.low[v], @as(u32, @intCast(t.index[w])));
        }
    }

    if (t.low[v] == @as(u32, @intCast(t.index[v]))) {
        var component: std.ArrayList(u32) = .empty;
        defer component.deinit(gpa);
        while (true) {
            const w = t.stack.pop().?;
            t.on_stack[w] = false;
            try component.append(gpa, w);
            if (w == v) break;
        }

        var self_loop = false;
        if (component.items.len == 1) {
            const only = component.items[0];
            for (t.model.fns.items[only].call_sites.items) |call_idx| {
                if (t.model.calls.items[call_idx].resolved == only) {
                    self_loop = true;
                    break;
                }
            }
        }
        if (component.items.len > 1 or self_loop) {
            const nodes = try gpa.dupe(u32, component.items);
            const cycle_id: u32 = @intCast(t.cycles.items.len);
            try t.cycles.append(gpa, .{ .nodes = nodes });
            for (nodes) |fn_idx| {
                t.model.fns.items[fn_idx].in_call_cycle = true;
                t.model.fns.items[fn_idx].cycle_id = cycle_id;
            }
        }
    }
}

fn findCycles(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;

    const nfiles = model_ptr.files.items.len;
    const iindex = try gpa.alloc(i32, nfiles);
    const ilow = try gpa.alloc(u32, nfiles);
    const ion = try gpa.alloc(bool, nfiles);
    @memset(iindex, -1);
    @memset(ilow, 0);
    @memset(ion, false);
    var it = ImportTarjan{
        .model = model_ptr,
        .index = iindex,
        .low = ilow,
        .on_stack = ion,
        .cycles = &model_ptr.import_cycles,
    };
    for (0..nfiles) |v| {
        if (it.index[v] < 0) try importStrongconnect(&it, @intCast(v));
    }

    const nfns = model_ptr.fns.items.len;
    const cindex = try gpa.alloc(i32, nfns);
    const clow = try gpa.alloc(u32, nfns);
    const con = try gpa.alloc(bool, nfns);
    @memset(cindex, -1);
    @memset(clow, 0);
    @memset(con, false);
    var ct = CallTarjan{
        .model = model_ptr,
        .index = cindex,
        .low = clow,
        .on_stack = con,
        .cycles = &model_ptr.call_cycles,
    };
    for (0..nfns) |v| {
        if (ct.index[v] < 0) try callStrongconnect(&ct, @intCast(v));
    }

    for (model_ptr.call_cycles.items) |cycle| {
        if (cycle.nodes.len > 1) model_ptr.mutual_call_cycles += 1;
    }
}

fn findModuleCycles(model_ptr: *Model) !void {
    var hierarchy = try graph.build(model_ptr);
    defer hierarchy.deinit();
    const cycles = try graph.detectModuleCycles(model_ptr.gpa, model_ptr, &hierarchy);
    try model_ptr.module_cycles.appendSlice(model_ptr.gpa, cycles);
}

// ---------------------------------------------------------------------------
// Project findings

fn addModuleCycleFindings(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const severity = model_ptr.projectSeverity("module-cycle") orelse return;
    for (model_ptr.module_cycles.items) |cycle| {
        if (cycle.modules.len == 0) continue;
        try model_ptr.findings.append(gpa, .{
            .rule_id = "module-cycle",
            .severity = severity,
            .message = try moduleCycleMessage(model_ptr, cycle),
            .path = cycle.path,
            .line = cycle.line,
            .source = .project,
            .weight = model_ptr.findingWeight("module-cycle", severity),
            .key = try moduleCycleKey(model_ptr, cycle),
        });
    }
}

fn moduleCycleKey(model_ptr: *Model, cycle: model.ModuleCycle) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cycle.modules, 0..) |module_path, i| {
        if (i != 0) try out.append(model_ptr.gpa, ',');
        try out.appendSlice(model_ptr.gpa, module_path);
    }
    return out.toOwnedSlice(model_ptr.gpa);
}

fn moduleCycleMessage(model_ptr: *Model, cycle: model.ModuleCycle) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(model_ptr.gpa);
    defer aw.deinit();
    try aw.writer.writeAll("module cycle: ");
    for (cycle.modules, 0..) |module_path, i| {
        if (i != 0) try aw.writer.writeAll(", ");
        try aw.writer.writeAll(module_path);
    }
    return model_ptr.gpa.dupe(u8, aw.written());
}

fn addImportCycleFindings(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const severity = model_ptr.projectSeverity("import-cycle") orelse return;
    for (model_ptr.import_cycles.items) |cycle| {
        if (cycle.nodes.len == 0 or cycleHasGenerated(model_ptr, cycle)) continue;
        try model_ptr.findings.append(gpa, .{
            .rule_id = "import-cycle",
            .severity = severity,
            .message = try cycleMessage(model_ptr, cycle),
            .path = model_ptr.fileLabel(cycle.nodes[0]),
            .line = cycleEdgeLine(model_ptr, cycle),
            .source = .project,
            .weight = model_ptr.findingWeight("import-cycle", severity),
            .key = try cycleKey(model_ptr, cycle),
        });
    }
}

fn addCallCycleFindings(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const severity = model_ptr.projectSeverity("call-cycle") orelse return;
    for (model_ptr.call_cycles.items) |cycle| {
        if (cycle.nodes.len == 0) continue;
        if (callCycleHasGenerated(model_ptr, cycle)) continue;

        const members = try sortedCallCycleMembers(model_ptr, cycle);
        const first = model_ptr.fns.items[members[0]];
        try model_ptr.findings.append(gpa, .{
            .rule_id = "call-cycle",
            .severity = severity,
            .message = try callCycleMessage(model_ptr, members),
            .path = model_ptr.fileLabel(first.file),
            .line = first.line,
            .end_line = first.end_line,
            .source = .project,
            .weight = model_ptr.findingWeight("call-cycle", severity),
            .key = try callCycleKey(model_ptr, members),
        });
    }
}

fn callCycleHasGenerated(model_ptr: *Model, cycle: model.Cycle) bool {
    for (cycle.nodes) |fn_idx| {
        const file_idx = model_ptr.fns.items[fn_idx].file;
        if (model_ptr.files.items[file_idx].generated) return true;
    }
    return false;
}

fn sortedCallCycleMembers(model_ptr: *Model, cycle: model.Cycle) ![]u32 {
    const members = try model_ptr.gpa.dupe(u32, cycle.nodes);
    mem.sort(u32, members, model_ptr, struct {
        fn less(m: *Model, a: u32, b: u32) bool {
            const fa = m.fns.items[a];
            const fb = m.fns.items[b];
            const la = m.fileLabel(fa.file);
            const lb = m.fileLabel(fb.file);
            const file_order = mem.order(u8, la, lb);
            if (file_order != .eq) return file_order == .lt;
            const na = fnDisplayName(m, a);
            const nb = fnDisplayName(m, b);
            return mem.lessThan(u8, na, nb);
        }
    }.less);
    return members;
}

fn fnDisplayName(model_ptr: *Model, fn_idx: u32) []const u8 {
    const f = model_ptr.fns.items[fn_idx];
    if (f.parent) |parent| {
        return model_ptr.gpa.print("{s}.{s}", .{ parent, f.name }) catch f.name;
    }
    return f.name;
}

fn callCycleKey(model_ptr: *Model, members: []const u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (members, 0..) |fn_idx, index| {
        if (index != 0) try out.append(model_ptr.gpa, ',');
        try out.appendSlice(model_ptr.gpa, model_ptr.fileLabel(model_ptr.fns.items[fn_idx].file));
        try out.append(model_ptr.gpa, ':');
        try out.appendSlice(model_ptr.gpa, fnDisplayName(model_ptr, fn_idx));
    }
    return out.toOwnedSlice(model_ptr.gpa);
}

fn callCycleMessage(model_ptr: *Model, members: []const u32) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(model_ptr.gpa);
    defer aw.deinit();
    if (members.len == 1) {
        try aw.writer.print("self-recursion: {s}", .{fnDisplayName(model_ptr, members[0])});
    } else {
        try aw.writer.writeAll("mutual recursion: ");
        for (members) |fn_idx| {
            try aw.writer.print("{s} -> ", .{fnDisplayName(model_ptr, fn_idx)});
        }
        try aw.writer.writeAll(fnDisplayName(model_ptr, members[0]));
    }
    return aw.toOwnedSlice();
}

fn addUncalledPrivateFindings(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const severity = model_ptr.projectSeverity("uncalled-private-function") orelse return;
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (file.generated) continue;
        for (file.fns.items) |fn_idx| {
            const f = model_ptr.fns.items[fn_idx];
            if (f.is_pub or f.parent != null or f.name.len == 0) continue;
            if (mem.eql(u8, f.name, "main")) continue;
            const decl = file.source[f.start..f.end];
            if (declarationIsExported(decl)) continue;
            if (countNameMentions(model_ptr, f.name) > 1) continue;

            try model_ptr.findings.append(gpa, .{
                .rule_id = "uncalled-private-function",
                .severity = severity,
                .message = try gpa.print("private function '{s}' is not referenced", .{f.name}),
                .path = model_ptr.fileLabel(@intCast(file_idx)),
                .line = f.line,
                .end_line = f.end_line,
                .source = .project,
                .weight = model_ptr.findingWeight("uncalled-private-function", severity),
                .key = try gpa.print("{s}:{s}", .{
                    model_ptr.fileLabel(@intCast(file_idx)),
                    f.name,
                }),
            });
        }
    }
}

/// True when the `export` or `extern` keyword appears before `fn` in the
/// declaration head. Matches whole keyword tokens, so a function named
/// `exportData` or `externalCall` is not treated as exported.
fn declarationIsExported(decl: []const u8) bool {
    var i: usize = 0;
    while (i < decl.len) {
        const c = decl[i];
        if (c == '"') {
            // `extern "c" fn`: skip the library name literal.
            i += 1;
            while (i < decl.len and decl[i] != '"') : (i += 1) {}
            i += 1;
        } else if (std.ascii.isAlphanumeric(c) or c == '_') {
            const start = i;
            while (i < decl.len and (std.ascii.isAlphanumeric(decl[i]) or decl[i] == '_')) : (i += 1) {}
            const word = decl[start..i];
            if (mem.eql(u8, word, "fn")) return false;
            if (mem.eql(u8, word, "export") or mem.eql(u8, word, "extern")) return true;
        } else {
            i += 1;
        }
    }
    return false;
}

fn countNameMentions(model_ptr: *Model, name: []const u8) u32 {
    var count: u32 = 0;
    for (model_ptr.files.items) |file| {
        if (file.generated) continue;
        count += model.countOccurrences(file.source, name);
    }
    return count;
}

fn addTestOnlyImportFindings(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const severity = model_ptr.projectSeverity("test-only-import") orelse return;
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (file.generated) continue;
        const label = model_ptr.fileLabel(@intCast(file_idx));
        const test_root = model_ptr.isTestRoot(label);
        for (file.imports.items) |imp| {
            if (imp.in_test) {
                const name = imp.alias orelse imp.raw;
                try model_ptr.findings.append(gpa, .{
                    .rule_id = "test-only-import",
                    .severity = severity,
                    .message = if (imp.alias != null)
                        try gpa.print("import '{s}' from \"{s}\" is declared inside a test; move the test to the module that owns the dependency or to an integration test", .{ name, imp.raw })
                    else
                        try gpa.print("import \"{s}\" is declared inside a test; move the test to the module that owns the dependency or to an integration test", .{imp.raw}),
                    .path = label,
                    .line = imp.line,
                    .source = .project,
                    .weight = model_ptr.findingWeight("test-only-import", severity),
                    .key = try gpa.print("{s}:{s}", .{ label, name }),
                });
                continue;
            }
            if (test_root or imp.exported) continue;
            const alias = imp.alias orelse continue;
            if (imp.test_refs == 0 or imp.prod_refs > 0) continue;
            try model_ptr.findings.append(gpa, .{
                .rule_id = "test-only-import",
                .severity = severity,
                .message = try gpa.print("import '{s}' from \"{s}\" is only used by tests", .{
                    alias,
                    imp.raw,
                }),
                .path = label,
                .line = imp.line,
                .source = .project,
                .weight = model_ptr.findingWeight("test-only-import", severity),
                .key = try gpa.print("{s}:{s}", .{ label, alias }),
            });
        }
    }
}

fn cycleHasGenerated(model_ptr: *Model, cycle: model.Cycle) bool {
    for (cycle.nodes) |file_idx| {
        if (model_ptr.files.items[file_idx].generated) return true;
    }
    return false;
}

fn cycleKey(model_ptr: *Model, cycle: model.Cycle) ![]const u8 {
    const gpa = model_ptr.gpa;
    const labels = try gpa.alloc([]const u8, cycle.nodes.len);
    for (cycle.nodes, 0..) |file_idx, i| labels[i] = model_ptr.fileLabel(file_idx);
    mem.sort([]const u8, labels, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return mem.lessThan(u8, a, b);
        }
    }.less);

    var out: std.ArrayList(u8) = .empty;
    for (labels, 0..) |label, i| {
        if (i != 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, label);
    }
    return out.toOwnedSlice(gpa);
}

fn cycleMessage(model_ptr: *Model, cycle: model.Cycle) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(model_ptr.gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("import cycle: ");
    for (cycle.nodes, 0..) |file_idx, i| {
        if (i != 0) try w.writeAll(" -> ");
        try w.writeAll(model_ptr.fileLabel(file_idx));
    }
    if (cycle.nodes.len > 0) {
        try w.writeAll(" -> ");
        try w.writeAll(model_ptr.fileLabel(cycle.nodes[0]));
    }
    return model_ptr.gpa.dupe(u8, aw.written());
}

fn cycleEdgeLine(model_ptr: *Model, cycle: model.Cycle) u32 {
    if (cycle.nodes.len == 0) return 0;
    for (cycle.nodes, 0..) |from, i| {
        const to = cycle.nodes[(i + 1) % cycle.nodes.len];
        for (model_ptr.files.items[from].imports.items) |imp| {
            if (imp.resolved == to) return imp.line;
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Debt

fn computeDebt(model_ptr: *Model) void {
    var fn_total: u32 = 0;
    var file_total: u32 = 0;
    var total: u32 = 0;
    var zlint_total: u32 = 0;
    var project_total: u32 = 0;

    for (model_ptr.fns.items) |*f| f.debt_min = 0;
    for (model_ptr.files.items) |*file| file.debt_min = 0;

    for (model_ptr.findings.items) |finding| {
        if (finding.suppressed) continue;
        total += finding.weight;
        switch (finding.source) {
            .zlint => zlint_total += finding.weight,
            .project => project_total += finding.weight,
        }

        const file_idx = model_ptr.fileIndexByPath(finding.path) orelse continue;
        model_ptr.files.items[file_idx].debt_min += finding.weight;
        file_total += finding.weight;

        if (finding.line == 0) continue;
        for (model_ptr.files.items[file_idx].fns.items) |fn_idx| {
            const f = &model_ptr.fns.items[fn_idx];
            if (finding.line >= f.line and finding.line <= f.end_line) {
                f.debt_min += finding.weight;
                fn_total += finding.weight;
                break;
            }
        }
    }

    model_ptr.fn_debt = fn_total;
    model_ptr.file_debt = file_total;
    model_ptr.structural_debt = total - fn_total;
    model_ptr.debug_debt = 0;
    model_ptr.cycle_debt = 0;
    model_ptr.zlint_debt = zlint_total;
    model_ptr.project_debt = project_total;
    model_ptr.total_debt = total;
}

// ---------------------------------------------------------------------------
// Call chains

fn longestFrom(
    model_ptr: *Model,
    fn_idx: u32,
    visited: []bool,
    path: *std.ArrayList(u32),
    best: *std.ArrayList(u32),
    depth: u32,
    steps: *u32,
) !void {
    if (depth > 32) return;
    steps.* += 1;
    if (steps.* > 200_000) return;
    visited[fn_idx] = true;
    try path.append(model_ptr.gpa, fn_idx);
    if (path.items.len > best.items.len) {
        best.clearRetainingCapacity();
        try best.appendSlice(model_ptr.gpa, path.items);
    }

    for (model_ptr.fns.items[fn_idx].call_sites.items) |call_idx| {
        const callee = model_ptr.calls.items[call_idx].resolved orelse continue;
        if (visited[callee]) continue;
        try longestFrom(model_ptr, callee, visited, path, best, depth + 1, steps);
    }

    _ = path.pop();
    visited[fn_idx] = false;
}

fn computeChains(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const nfns = model_ptr.fns.items.len;
    if (nfns == 0) return;

    var roots: std.ArrayList(u32) = .empty;
    defer roots.deinit(gpa);

    for (model_ptr.fns.items, 0..) |f, i| {
        if (mem.eql(u8, f.name, "main")) try roots.append(gpa, @intCast(i));
    }

    if (roots.items.len == 0) {
        for (model_ptr.fns.items, 0..) |f, i| {
            if (roots.items.len >= 8) break;
            if (!f.is_pub) continue;
            if (f.callers.items.len != 0) continue;
            try roots.append(gpa, @intCast(i));
        }
    }

    const visited = try gpa.alloc(bool, nfns);
    var path: std.ArrayList(u32) = .empty;
    defer path.deinit(gpa);

    for (roots.items) |root| {
        @memset(visited, false);
        var best: std.ArrayList(u32) = .empty;
        defer best.deinit(gpa);
        path.clearRetainingCapacity();
        var steps: u32 = 0;
        try longestFrom(model_ptr, root, visited, &path, &best, 0, &steps);
        if (best.items.len > 1) {
            try model_ptr.chains.append(gpa, .{
                .root = root,
                .nodes = try gpa.dupe(u32, best.items),
            });
        }
    }

    mem.sort(model.Chain, model_ptr.chains.items, {}, struct {
        fn less(_: void, a: model.Chain, b: model.Chain) bool {
            return a.nodes.len > b.nodes.len;
        }
    }.less);
}

test "capabilities propagate to callers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    try m.fns.append(alloc, .{
        .name = "callee",
        .file = 0,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 1,
        .params = 1,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = false,
        .has_doc = true,
        .sig_allocator = true,
        .alloc_source = .param,
    });
    try m.fns.append(alloc, .{
        .name = "caller",
        .file = 0,
        .line = 2,
        .end_line = 2,
        .start = 2,
        .end = 3,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = false,
        .has_doc = true,
        .parent_allocator = true,
    });
    try m.fns.items[0].callers.append(alloc, 1);
    computeCapabilities(&m);

    try std.testing.expect(m.fns.items[0].needs_allocator);
    try std.testing.expect(m.fns.items[1].needs_allocator);
    try std.testing.expect(m.fns.items[1].inherited_allocator);
    try std.testing.expectEqual(model.CapSource.field, m.fns.items[1].alloc_source);
    try std.testing.expect(!m.fns.items[1].needs_io);
}

fn testModel(alloc: Allocator) !Model {
    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    _ = try m.addFile("a.zig", "");
    try m.fns.append(alloc, .{
        .name = "f",
        .file = 0,
        .line = 10,
        .end_line = 20,
        .start = 0,
        .end = 1,
        .params = 1,
        .complexity = 1,
        .nesting = 0,
        .loc = 10,
        .is_pub = false,
        .has_doc = true,
    });
    try m.files.items[0].fns.append(alloc, 0);
    return m;
}

test "findings drive debt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var m = try testModel(alloc);
    try m.findings.append(alloc, .{
        .rule_id = "test-rule",
        .severity = .@"error",
        .message = "bad",
        .path = "a.zig",
        .line = 12,
        .source = .zlint,
        .weight = 10,
    });
    computeDebt(&m);

    try std.testing.expectEqual(@as(u32, 10), m.total_debt);
    try std.testing.expectEqual(@as(u32, 10), m.zlint_debt);
    try std.testing.expectEqual(@as(u32, 10), m.fn_debt);
    try std.testing.expectEqual(@as(u32, 10), m.fns.items[0].debt_min);
    try std.testing.expectEqual(@as(u32, 0), m.structural_debt);
}

test "suppressed findings do not drive debt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var m = try testModel(alloc);
    try m.findings.append(alloc, .{
        .rule_id = "test-rule",
        .severity = .@"error",
        .message = "bad",
        .path = "a.zig",
        .line = 12,
        .source = .zlint,
        .weight = 10,
        .suppressed = true,
        .suppression_reason = "accepted",
    });
    computeDebt(&m);

    try std.testing.expectEqual(@as(u32, 0), m.total_debt);
    try std.testing.expectEqual(@as(u32, 0), m.fns.items[0].debt_min);
}

test "findings outside functions are structural" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var m = try testModel(alloc);
    try m.findings.append(alloc, .{
        .rule_id = "test-rule",
        .severity = .warning,
        .message = "bad",
        .path = "a.zig",
        .line = 30,
        .source = .zlint,
        .weight = 3,
    });
    computeDebt(&m);

    try std.testing.expectEqual(@as(u32, 3), m.total_debt);
    try std.testing.expectEqual(@as(u32, 0), m.fn_debt);
    try std.testing.expectEqual(@as(u32, 3), m.structural_debt);
}

test "import cycle finding and suppression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const a = try m.addFile("a.zig", "");
    const b = try m.addFile("b.zig", "");
    try m.files.items[a].imports.append(alloc, .{ .raw = "b.zig", .line = 3, .resolved = b });
    try m.files.items[b].imports.append(alloc, .{ .raw = "a.zig", .line = 4, .resolved = a });

    try findCycles(&m);
    try addImportCycleFindings(&m);

    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    const finding = m.findings.items[0];
    try std.testing.expectEqualStrings("import-cycle", finding.rule_id);
    try std.testing.expectEqual(model.Severity.warning, finding.severity);
    try std.testing.expectEqualStrings("a.zig,b.zig", finding.key.?);
    try std.testing.expect(finding.line > 0);

    try m.config.suppressions.append(alloc, .{
        .rule_id = "import-cycle",
        .key = "a.zig,b.zig",
        .reason = "legacy",
    });
    m.applySuppressions();
    computeDebt(&m);

    try std.testing.expect(m.findings.items[0].suppressed);
    try std.testing.expectEqual(@as(u32, 0), m.total_debt);
}

test "project rules set to off report nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const extract = @import("extract.zig");

    // Trips every implemented project rule.
    const sources = [_]SourceFile{
        .{ .path = "src/a.zig", .source =
        \\const b = @import("b.zig");
        \\const c = @import("c.zig");
        \\pub fn loop() void {
        \\    loop();
        \\    b.run();
        \\}
        \\fn orphan() void {}
        \\test "c" {
        \\    c.run();
        \\}
        },
        .{ .path = "src/b.zig", .source =
        \\const a = @import("a.zig");
        \\pub fn run() void {
        \\    a.loop();
        \\}
        },
        .{ .path = "src/c.zig", .source = "pub fn run() void {}" },
    };
    const implemented = [_][]const u8{
        "import-cycle",
        "module-cycle",
        "call-cycle",
        "uncalled-private-function",
        "test-only-import",
    };

    for ([_]bool{ false, true }) |off| {
        var m = Model{ .gpa = alloc, .root = ".", .title = "test", .settings = .{} };
        if (off) {
            for (model.project_rule_ids) |id| try m.config.project_rule_severities.put(alloc, id, null);
        }
        for (sources) |s| try extract.extractSource(&m, s.path, s.path, s.source);
        try run(&m);

        for (implemented) |id| {
            var found = false;
            for (m.findings.items) |finding| found = found or mem.eql(u8, finding.rule_id, id);
            errdefer std.debug.print("rule {s}, off={}\n", .{ id, off });
            try std.testing.expectEqual(!off, found);
        }
        if (off) try std.testing.expectEqual(@as(usize, 0), m.findings.items.len);
    }
}

test "module cycle finding is advisory debt and suppressible" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const a = try m.addFile("src/a.zig", "");
    _ = try m.addFile("src/a/one.zig", "");
    const b = try m.addFile("src/b.zig", "");
    _ = try m.addFile("src/b/one.zig", "");
    try m.files.items[a].imports.append(alloc, .{ .raw = "b/one.zig", .line = 3, .resolved = 3 });
    try m.files.items[b].imports.append(alloc, .{ .raw = "a/one.zig", .line = 4, .resolved = 1 });

    try findModuleCycles(&m);
    try addModuleCycleFindings(&m);
    computeDebt(&m);

    try std.testing.expectEqual(@as(usize, 1), m.module_cycles.items.len);
    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    const finding = m.findings.items[0];
    try std.testing.expectEqualStrings("module-cycle", finding.rule_id);
    try std.testing.expectEqual(model.Severity.warning, finding.severity);
    try std.testing.expectEqualStrings("a,b", finding.key.?);
    try std.testing.expectEqualStrings("module cycle: a, b", finding.message);
    try std.testing.expectEqual(@as(u32, 1), m.total_debt);
    try std.testing.expectEqual(@as(u32, 1), m.project_debt);

    try m.config.suppressions.append(alloc, .{
        .rule_id = "module-cycle",
        .key = "a,b",
        .reason = "facade split planned",
    });
    m.applySuppressions();
    computeDebt(&m);

    try std.testing.expect(m.findings.items[0].suppressed);
    try std.testing.expectEqual(@as(u32, 0), m.total_debt);
}

test "call cycle finding and suppression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    _ = try m.addFile("a.zig", "");
    try m.fns.append(alloc, .{
        .name = "f",
        .file = 0,
        .line = 1,
        .end_line = 3,
        .start = 0,
        .end = 1,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = false,
        .has_doc = true,
    });
    try m.fns.append(alloc, .{
        .name = "g",
        .file = 0,
        .line = 5,
        .end_line = 7,
        .start = 2,
        .end = 3,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = false,
        .has_doc = true,
    });
    try m.calls.append(alloc, .{ .name = "g", .receiver = null, .line = 2, .caller = 0, .resolved = 1 });
    try m.calls.append(alloc, .{ .name = "f", .receiver = null, .line = 6, .caller = 1, .resolved = 0 });
    try m.fns.items[0].call_sites.append(alloc, 0);
    try m.fns.items[1].call_sites.append(alloc, 1);

    try findCycles(&m);
    try addCallCycleFindings(&m);

    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    const finding = m.findings.items[0];
    try std.testing.expectEqualStrings("call-cycle", finding.rule_id);
    try std.testing.expectEqual(model.Severity.warning, finding.severity);
    try std.testing.expectEqualStrings("a.zig:f,a.zig:g", finding.key.?);
    try std.testing.expect(mem.startsWith(u8, finding.message, "mutual recursion: "));

    try m.config.suppressions.append(alloc, .{
        .rule_id = "call-cycle",
        .key = "a.zig:f,a.zig:g",
        .reason = "bounded parser recursion",
    });
    m.applySuppressions();
    computeDebt(&m);

    try std.testing.expect(m.findings.items[0].suppressed);
    try std.testing.expectEqual(@as(u32, 0), m.total_debt);
}

test "uncalled private function finding and suppression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const source = "fn unused() void {}\nfn used() void {}\ntest { used(); }\n";
    const file = try m.addFile("a.zig", source);
    const unused_start = mem.find(u8, source, "fn unused").?;
    const used_start = mem.find(u8, source, "fn used").?;
    try m.fns.append(alloc, .{
        .name = "unused",
        .file = file,
        .line = 1,
        .end_line = 1,
        .start = @intCast(unused_start),
        .end = @intCast(unused_start + "fn unused() void {}".len),
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = false,
        .has_doc = false,
    });
    try m.fns.append(alloc, .{
        .name = "used",
        .file = file,
        .line = 2,
        .end_line = 2,
        .start = @intCast(used_start),
        .end = @intCast(used_start + "fn used() void {}".len),
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = false,
        .has_doc = false,
    });
    try m.files.items[file].fns.append(alloc, 0);
    try m.files.items[file].fns.append(alloc, 1);

    try addUncalledPrivateFindings(&m);

    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    const finding = m.findings.items[0];
    try std.testing.expectEqualStrings("uncalled-private-function", finding.rule_id);
    try std.testing.expectEqualStrings("a.zig:unused", finding.key.?);

    try m.config.suppressions.append(alloc, .{
        .rule_id = "uncalled-private-function",
        .key = "a.zig:unused",
        .reason = "reserved for the public facade",
    });
    m.applySuppressions();
    computeDebt(&m);

    try std.testing.expect(m.findings.items[0].suppressed);
    try std.testing.expectEqual(@as(u32, 0), m.total_debt);
}

test "export detection matches the keyword, not a name prefix" {
    try std.testing.expect(declarationIsExported("export fn run() void {}"));
    try std.testing.expect(declarationIsExported("pub export fn run() void {}"));
    try std.testing.expect(declarationIsExported("extern \"c\" fn puts(s: [*:0]const u8) c_int;"));
    try std.testing.expect(declarationIsExported("pub extern fn puts() void;"));
    try std.testing.expect(!declarationIsExported("fn exportData() void {}"));
    try std.testing.expect(!declarationIsExported("fn externalCall() void {}"));
    try std.testing.expect(!declarationIsExported("fn export_all() void { return; }"));
}

test "uncalled private function check does not skip names containing export" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const source = "fn exportData() void {}\nexport fn entry() void {}\n";
    const file = try m.addFile("a.zig", source);
    const names = [_][]const u8{ "exportData", "entry" };
    const decls = [_][]const u8{ "fn exportData() void {}", "export fn entry() void {}" };
    for (names, decls, 0..) |name, decl, i| {
        const start = mem.find(u8, source, decl).?;
        try m.fns.append(alloc, .{
            .name = name,
            .file = file,
            .line = @intCast(i + 1),
            .end_line = @intCast(i + 1),
            .start = @intCast(start),
            .end = @intCast(start + decl.len),
            .params = 0,
            .complexity = 1,
            .nesting = 0,
            .loc = 1,
            .is_pub = false,
            .has_doc = false,
        });
        try m.files.items[file].fns.append(alloc, @intCast(i));
    }

    try addUncalledPrivateFindings(&m);

    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    try std.testing.expectEqualStrings("a.zig:exportData", m.findings.items[0].key.?);
}

test "calls through every alias of a doubly imported file resolve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const a = try m.addFile("a.zig", "");
    const b = try m.addFile("b.zig", "");
    try m.files.items[a].imports.append(alloc, .{
        .raw = "b.zig",
        .alias = "one",
        .extra_aliases = &.{"two"},
        .line = 1,
    });
    const fn_template: model.FnInfo = .{
        .name = "",
        .file = 0,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 0,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    };
    var caller = fn_template;
    caller.name = "caller";
    caller.file = a;
    var work = fn_template;
    work.name = "work";
    work.file = b;
    try m.fns.append(alloc, caller);
    try m.fns.append(alloc, work);
    try m.files.items[a].fns.append(alloc, 0);
    try m.files.items[b].fns.append(alloc, 1);
    for ([_][]const u8{ "one", "two" }) |recv| {
        try m.calls.append(alloc, .{ .name = "work", .receiver = recv, .line = 1, .caller = 0 });
    }

    try buildIndices(&m);

    for (m.calls.items) |call| {
        try std.testing.expectEqual(@as(?u32, 1), call.resolved);
        try std.testing.expectEqual(model.Confidence.alias, call.confidence);
    }
}

test "test-only import finding and suppression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const source = try m.addFile("a.zig", "");
    const helper = try m.addFile("helper.zig", "");
    try m.files.items[source].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .prod_refs = 0,
        .resolved = helper,
    });

    try addTestOnlyImportFindings(&m);

    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    const finding = m.findings.items[0];
    try std.testing.expectEqualStrings("test-only-import", finding.rule_id);
    try std.testing.expectEqual(model.Severity.warning, finding.severity);
    try std.testing.expectEqualStrings("a.zig", finding.path);
    try std.testing.expectEqual(@as(u32, 2), finding.line);
    try std.testing.expectEqualStrings("a.zig:helper", finding.key.?);
    try std.testing.expect(mem.find(u8, finding.message, "only used by tests") != null);

    try m.config.suppressions.append(alloc, .{
        .rule_id = "test-only-import",
        .key = "a.zig:helper",
        .reason = "test helper",
    });
    m.applySuppressions();
    computeDebt(&m);

    try std.testing.expect(m.findings.items[0].suppressed);
    try std.testing.expectEqual(@as(u32, 0), m.total_debt);
}

test "test-only import skips generated files and file-scope roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const helper = try m.addFile("helper.zig", "");

    const root_idx = try m.addFile("src/unit_tests.zig", "");
    try m.files.items[root_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .resolved = helper,
    });
    try m.files.items[root_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "root_helper",
        .line = 3,
        .test_refs = 1,
        .in_test = true,
        .resolved = helper,
    });

    const generated_idx = try m.addFile("src/gen.zig", "");
    m.files.items[generated_idx].generated = true;
    try m.files.items[generated_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .in_test = true,
        .resolved = helper,
    });

    const local_idx = try m.addFile("src/local.zig", "");
    try m.files.items[local_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .in_test = true,
        .resolved = helper,
    });

    const prod_idx = try m.addFile("src/prod.zig", "");
    try m.files.items[prod_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .prod_refs = 1,
        .resolved = helper,
    });

    const unresolved_idx = try m.addFile("src/unresolved.zig", "");
    try m.files.items[unresolved_idx].imports.append(alloc, .{
        .raw = "missing.zig",
        .alias = "missing",
        .line = 2,
        .test_refs = 1,
    });

    const facade_idx = try m.addFile("src/facade.zig", "");
    try m.files.items[facade_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .resolved = helper,
        .exported = true,
    });

    try m.config.test_roots.append(alloc, "src/custom_root.zig");
    const custom_idx = try m.addFile("src/custom_root.zig", "");
    try m.files.items[custom_idx].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .resolved = helper,
    });

    try addTestOnlyImportFindings(&m);
    try std.testing.expectEqual(@as(usize, 3), m.findings.items.len);
    try std.testing.expectEqualStrings("src/unit_tests.zig:root_helper", m.findings.items[0].key.?);
    try std.testing.expect(mem.find(u8, m.findings.items[0].message, "declared inside a test") != null);
    try std.testing.expectEqualStrings("src/local.zig:helper", m.findings.items[1].key.?);
    try std.testing.expect(mem.find(u8, m.findings.items[1].message, "declared inside a test") != null);
    try std.testing.expectEqualStrings("src/unresolved.zig:missing", m.findings.items[2].key.?);
    try std.testing.expect(mem.find(u8, m.findings.items[2].message, "only used by tests") != null);
}

test "test-only import flags direct imports declared inside tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const source = try m.addFile("src/a.zig", "");
    try m.files.items[source].imports.append(alloc, .{
        .raw = "helper.zig",
        .line = 7,
        .in_test = true,
    });

    try addTestOnlyImportFindings(&m);
    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    try std.testing.expectEqualStrings("src/a.zig:helper.zig", m.findings.items[0].key.?);
    try std.testing.expect(mem.find(u8, m.findings.items[0].message, "declared inside a test") != null);
}

test "test-only import uses configured severity and weight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    const source = try m.addFile("a.zig", "");
    const helper = try m.addFile("helper.zig", "");
    try m.files.items[source].imports.append(alloc, .{
        .raw = "helper.zig",
        .alias = "helper",
        .line = 2,
        .test_refs = 1,
        .resolved = helper,
    });
    try m.config.project_rule_severities.put(alloc, "test-only-import", .@"error");

    try addTestOnlyImportFindings(&m);

    try std.testing.expectEqual(@as(usize, 1), m.findings.items.len);
    try std.testing.expectEqual(model.Severity.@"error", m.findings.items[0].severity);
    try std.testing.expectEqual(@as(u32, 10), m.findings.items[0].weight);
}

const SourceFile = struct { path: []const u8, source: [:0]const u8 };

/// Extracts the sources into one model and runs call resolution and cycle
/// detection, the stages `run` performs before findings.
fn extractAndResolve(alloc: Allocator, files: []const SourceFile) !Model {
    const extract = @import("extract.zig");
    var m = Model{
        .gpa = alloc,
        .root = "/proj",
        .title = "test",
        .settings = .{},
    };
    for (files) |file| try extract.extractSource(&m, file.path, file.path, file.source);
    try buildIndices(&m);
    try findCycles(&m);
    return m;
}

fn callFrom(m: *const Model, caller: []const u8) !model.Call {
    for (m.calls.items) |call| {
        const idx = call.caller orelse continue;
        if (mem.eql(u8, m.fns.items[idx].name, caller)) return call;
    }
    return error.TestExpectedCall;
}

/// `Outer.Inner` style qualified name of the type that owns the function.
fn ownerOf(alloc: Allocator, m: *const Model, fn_idx: u32) ![]const u8 {
    const f = m.fns.items[fn_idx];
    var name: []const u8 = if (f.in_container) "" else "<file>";
    var current = f.parent_type;
    while (current) |id| : (current = m.types.items[id].parent) {
        name = if (name.len == 0)
            m.types.items[id].name
        else
            try alloc.print("{s}.{s}", .{ m.types.items[id].name, name });
    }
    return name;
}

test "file-as-struct methods resolve self calls and form a call cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractAndResolve(alloc, &.{.{ .path = "/proj/Machine.zig", .source =
        \\const Self = @This();
        \\count: u32 = 0,
        \\fn a(self: *Self) void {
        \\    self.b();
        \\}
        \\fn b(self: *Self) void {
        \\    self.a();
        \\}
    }});

    try std.testing.expectEqual(@as(usize, 2), m.calls.items.len);
    try std.testing.expectEqual(@as(u32, 0), m.unresolved_calls);
    try std.testing.expectEqual(@as(usize, 1), m.call_cycles.items.len);
    try std.testing.expectEqual(@as(u32, 1), m.mutual_call_cycles);
    try std.testing.expect(m.files.items[0].root_is_struct);
}

test "file-as-struct detected by top-level fields alone and Self alias calls resolve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractAndResolve(alloc, &.{.{ .path = "/proj/Machine.zig", .source =
        \\const Self = @This();
        \\count: u32 = 0,
        \\fn a(self: *Self) void {
        \\    Self.b(self);
        \\}
        \\fn b(self: *Self) void {
        \\    Self.a(self);
        \\}
        \\fn c(self: *@This()) void {
        \\    self.d();
        \\}
        \\fn d(self: *@This()) void {
        \\    _ = self;
        \\}
    }});

    try std.testing.expectEqual(@as(u32, 0), m.unresolved_calls);
    try std.testing.expectEqual(@as(usize, 1), m.call_cycles.items.len);
    try std.testing.expectEqual(model.Confidence.method, (try callFrom(&m, "a")).confidence);
}

test "file-scope functions of a namespace file do not get a self type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractAndResolve(alloc, &.{.{ .path = "/proj/util.zig", .source =
        \\const Other = struct { x: u32 };
        \\fn a(self: *Other) void {
        \\    self.b();
        \\}
        \\fn b(self: *Other) void {
        \\    _ = self;
        \\}
    }});

    try std.testing.expect(!m.files.items[0].root_is_struct);
    try std.testing.expectEqual(@as(u32, 1), m.unresolved_calls);
    try std.testing.expectEqual(@as(usize, 0), m.call_cycles.items.len);
}

test "self inside an anonymous container never resolves to file-scope functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractAndResolve(alloc, &.{.{ .path = "/proj/Machine.zig", .source =
        \\count: u32 = 0,
        \\fn helper(self: *@This()) void {
        \\    _ = self;
        \\}
        \\fn List(comptime T: type) type {
        \\    return struct {
        \\        items: []T = &.{},
        \\        fn push(self: *@This()) void {
        \\            self.helper();
        \\        }
        \\    };
        \\}
    }});

    try std.testing.expectEqual(@as(u32, 1), m.unresolved_calls);
    try std.testing.expectEqual(@as(?u32, null), (try callFrom(&m, "push")).resolved);
}

test "alias calls resolve against file-scope functions next to a nested type's same-named method" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractAndResolve(alloc, &.{
        .{ .path = "/proj/Foo.zig", .source =
        \\pub fn init() u32 {
        \\    return 0;
        \\}
        \\pub const Iterator = struct {
        \\    pub fn init() Iterator {
        \\        return .{};
        \\    }
        \\};
        },
        .{ .path = "/proj/main.zig", .source =
        \\const Foo = @import("Foo.zig");
        \\pub fn run() u32 {
        \\    return Foo.init();
        \\}
        },
    });

    const call = try callFrom(&m, "run");
    try std.testing.expectEqual(model.Confidence.alias, call.confidence);
    const target = call.resolved orelse return error.TestExpectedResolved;
    try std.testing.expectEqualStrings("<file>", try ownerOf(alloc, &m, target));
    try std.testing.expectEqual(@as(u32, 0), m.unresolved_calls);
}

test "same-named nested types resolve to their own methods" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const m = try extractAndResolve(alloc, &.{.{ .path = "/proj/two.zig", .source =
        \\const A = struct {
        \\    const Node = struct {
        \\        fn work() void {}
        \\        fn only() void {}
        \\        fn step(self: *Node) void {
        \\            _ = self;
        \\            work();
        \\            Node.work();
        \\        }
        \\    };
        \\    fn runA() void {
        \\        Node.work();
        \\    }
        \\};
        \\const B = struct {
        \\    const Node = struct {
        \\        fn work() void {}
        \\        fn stepB(self: *Node) void {
        \\            self.work();
        \\            Node.only();
        \\        }
        \\    };
        \\    fn runB() void {
        \\        Node.work();
        \\        B.Node.work();
        \\    }
        \\};
    }});

    var run_a: ?model.Call = null;
    var run_b: std.ArrayList(model.Call) = .empty;
    var step_b: std.ArrayList(model.Call) = .empty;
    for (m.calls.items) |call| {
        const name = m.fns.items[call.caller.?].name;
        if (mem.eql(u8, name, "runA")) run_a = call;
        if (mem.eql(u8, name, "runB")) try run_b.append(alloc, call);
        if (mem.eql(u8, name, "stepB")) try step_b.append(alloc, call);
    }

    try std.testing.expectEqualStrings("A.Node", try ownerOf(alloc, &m, run_a.?.resolved.?));
    try std.testing.expectEqual(@as(usize, 2), run_b.items.len);
    for (run_b.items) |call| {
        try std.testing.expectEqualStrings("B.Node", try ownerOf(alloc, &m, call.resolved.?));
    }
    // `self.work()` stays inside B.Node; `Node.only()` must not reach A.Node.only.
    try std.testing.expectEqual(@as(usize, 2), step_b.items.len);
    try std.testing.expectEqualStrings("B.Node", try ownerOf(alloc, &m, step_b.items[0].resolved.?));
    try std.testing.expectEqual(@as(?u32, null), step_b.items[1].resolved);
}
