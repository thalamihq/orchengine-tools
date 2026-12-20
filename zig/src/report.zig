const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const model = @import("model.zig");
const graph = @import("graph.zig");
const diff = @import("diff.zig");
const extract = @import("extract.zig");
const analyze = @import("analyze.zig");

const graph_view_js = @embedFile("graph_view.js");
const diff_inspector_js = @embedFile("diff_inspector.js");

const Model = model.Model;
const Gpa = model.Gpa;

pub const WriteOptions = struct {
    single_file: bool = false,
};

pub const Paths = struct {
    html: []const u8,
    imports_dot: []const u8,
    imports_svg: []const u8,
    calls_dot: ?[]const u8 = null,
    calls_svg: ?[]const u8 = null,
    fields_dot: ?[]const u8 = null,
    fields_svg: ?[]const u8 = null,
    imports_rendered: bool,
    calls_rendered: bool = false,
    fields_rendered: bool = false,
    html_bytes: usize = 0,
    chunk_count: usize = 0,
    chunk_bytes: usize = 0,
    graph_bytes: usize = 0,
};

const ChunkPlan = struct {
    fn_head_chunk: std.StringHashMapUnmanaged([]const u8) = .empty,
    fn_base_chunk: std.StringHashMapUnmanaged([]const u8) = .empty,
    file_chunk: std.StringHashMapUnmanaged([]const u8) = .empty,
    inline_chunks: std.StringHashMapUnmanaged([]const u8) = .empty,
    chunk_count: usize = 0,
    chunk_bytes: usize = 0,
};

pub fn write(
    model_ptr: *Model,
    io: Io,
    out_dir: []const u8,
    with_graphs: bool,
    diff_opt: ?*const diff.DiffReport,
    opts: WriteOptions,
) !Paths {
    const gpa = model_ptr.gpa;
    try Io.Dir.cwd().createDirPath(io, out_dir);
    const trimmed_diff = if (diff_opt) |d| !d.full_report else false;

    const html_path = try std.Io.Dir.path.join(gpa, &.{ out_dir, "report.html" });
    const imports_dot = try std.Io.Dir.path.join(gpa, &.{ out_dir, "imports.dot" });
    const imports_svg = try std.Io.Dir.path.join(gpa, &.{ out_dir, "imports.svg" });
    const calls_dot: ?[]const u8 = if (trimmed_diff) null else try std.Io.Dir.path.join(gpa, &.{ out_dir, "calls.dot" });
    const calls_svg: ?[]const u8 = if (trimmed_diff) null else try std.Io.Dir.path.join(gpa, &.{ out_dir, "calls.svg" });
    const fields_dot: ?[]const u8 = if (trimmed_diff) null else try std.Io.Dir.path.join(gpa, &.{ out_dir, "fields.dot" });
    const fields_svg: ?[]const u8 = if (trimmed_diff) null else try std.Io.Dir.path.join(gpa, &.{ out_dir, "fields.svg" });

    var hierarchy = try graph.build(model_ptr);
    defer hierarchy.deinit();

    try writeImportDot(model_ptr, &hierarchy, io, imports_dot, diff_opt);
    if (calls_dot) |cd| try writeCallDot(model_ptr, io, cd);
    if (fields_dot) |fd| {
        if (model_ptr.config.track_fields) try writeFieldDot(model_ptr, io, fd);
    }

    var layout = graph.Layout.load(gpa, io, imports_dot) catch graph.Layout.empty(gpa);
    defer layout.deinit();
    var payload = std.Io.Writer.Allocating.init(gpa);
    defer payload.deinit();
    try graph.writePayload(&payload.writer, model_ptr, &hierarchy, &layout, diff_opt);

    var imports_rendered = false;
    var calls_rendered = false;
    var fields_rendered = false;
    if (with_graphs) {
        imports_rendered = renderSvg(io, imports_dot, imports_svg);
        if (!imports_rendered) std.debug.print("zigdepends: graphviz failed for {s}\n", .{imports_dot});
        if (calls_dot) |cd| {
            calls_rendered = renderSvg(io, cd, calls_svg.?);
            if (!calls_rendered) std.debug.print("zigdepends: graphviz failed for {s}\n", .{cd});
        }
        if (fields_dot) |fd| {
            if (model_ptr.config.track_fields) {
                fields_rendered = renderSvgEngine(io, "sfdp", fd, fields_svg.?);
                if (!fields_rendered) std.debug.print("zigdepends: graphviz failed for {s}\n", .{fd});
            }
        }
    }

    var chunk_plan = ChunkPlan{};
    var graph_chunk_rel: ?[]const u8 = null;
    var graph_bytes: usize = payload.written().len;
    if (diff_opt) |d| {
        chunk_plan = try emitSourceChunks(gpa, io, out_dir, d, opts.single_file);
        if (!opts.single_file) {
            const graph_dir = try std.Io.Dir.path.join(gpa, &.{ out_dir, "graph" });
            try Io.Dir.cwd().createDirPath(io, graph_dir);
            const graph_js_path = try std.Io.Dir.path.join(gpa, &.{ graph_dir, "dependencies.js" });
            var gaw = std.Io.Writer.Allocating.init(gpa);
            defer gaw.deinit();
            try gaw.writer.writeAll("window.dependencyGraphData = ");
            try gaw.writer.writeAll(payload.written());
            try gaw.writer.writeAll(";\nif (window.__zdependsOnGraphLoaded) window.__zdependsOnGraphLoaded();\n");
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = graph_js_path, .data = gaw.written() });
            graph_chunk_rel = "graph/dependencies.js";
            graph_bytes = gaw.written().len;
        }
    }

    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try writeHtml(
        model_ptr,
        io,
        w,
        calls_svg orelse "",
        fields_svg orelse "",
        imports_rendered,
        calls_rendered,
        fields_rendered,
        if (graph_chunk_rel != null) "" else payload.written(),
        diff_opt,
        &chunk_plan,
        graph_chunk_rel,
        opts.single_file,
    );
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = html_path, .data = aw.written() });

    return .{
        .html = html_path,
        .imports_dot = imports_dot,
        .imports_svg = imports_svg,
        .calls_dot = calls_dot,
        .calls_svg = calls_svg,
        .fields_dot = fields_dot,
        .fields_svg = fields_svg,
        .imports_rendered = imports_rendered,
        .calls_rendered = calls_rendered,
        .fields_rendered = fields_rendered,
        .html_bytes = aw.written().len,
        .chunk_count = chunk_plan.chunk_count,
        .chunk_bytes = chunk_plan.chunk_bytes,
        .graph_bytes = graph_bytes,
    };
}

fn renderSvg(io: Io, dot_path: []const u8, svg_path: []const u8) bool {
    return renderSvgEngine(io, "dot", dot_path, svg_path);
}

fn renderSvgEngine(io: Io, engine: []const u8, dot_path: []const u8, svg_path: []const u8) bool {
    const argv = [_][]const u8{ engine, "-Tsvg", dot_path, "-o", svg_path };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return term.success();
}

fn dotStr(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => {},
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn writeImportDot(model_ptr: *Model, hierarchy: *const graph.Hierarchy, io: Io, path: []const u8, diff_opt: ?*const diff.DiffReport) !void {
    var aw = std.Io.Writer.Allocating.init(model_ptr.gpa);
    defer aw.deinit();
    try graph.writeDetailed(&aw.writer, model_ptr, hierarchy, diff_opt);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
}

fn writeCallDot(model_ptr: *Model, io: Io, path: []const u8) !void {
    const gpa = model_ptr.gpa;
    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("digraph calls {\n");
    try w.writeAll("  graph [rankdir=LR, bgcolor=\"white\", fontname=\"Helvetica\", fontsize=10, nodesep=0.3, ranksep=0.7];\n");
    try w.writeAll("  node [shape=box, style=\"rounded,filled\", fontname=\"Helvetica\", fontsize=8];\n");
    try w.writeAll("  edge [fontname=\"Helvetica\", fontsize=6, arrowsize=0.6, color=\"#8c959f\"];\n");

    const nfns = model_ptr.fns.items.len;
    const selected = try gpa.alloc(bool, nfns);
    @memset(selected, false);

    // Always include cycle members and call-chain members.
    for (model_ptr.fns.items, 0..) |f, i| {
        if (f.in_call_cycle) selected[i] = true;
    }
    for (model_ptr.chains.items) |chain| {
        for (chain.nodes) |fn_idx| selected[fn_idx] = true;
    }

    // Add highest-debt functions until the cap.
    var order = try gpa.alloc(u32, nfns);
    for (0..nfns) |i| order[i] = @intCast(i);
    mem.sort(u32, order, model_ptr, lessDebt);
    var count: usize = 0;
    for (selected) |s| {
        if (s) count += 1;
    }
    for (order) |fn_idx| {
        if (count >= model_ptr.settings.max_call_nodes) break;
        if (selected[fn_idx]) continue;
        selected[fn_idx] = true;
        count += 1;
    }

    for (model_ptr.fns.items, 0..) |f, i| {
        if (!selected[i]) continue;
        const label = try gpa.print("{s}\n{s}", .{
            f.name,
            model_ptr.fileLabel(f.file),
        });
        try w.print("  fn{d} [fillcolor=", .{i});
        if (f.in_call_cycle) {
            try w.writeAll("\"#fbe9e7\", color=\"#d93025\", penwidth=1.6");
        } else if (f.debt_min >= 60) {
            try w.writeAll("\"#fff3cd\", color=\"#e37400\"");
        } else {
            try w.writeAll("\"#eef2f7\", color=\"#8c959f\"");
        }
        try w.writeAll(", label=");
        try dotStr(w, label);
        try w.writeAll(", tooltip=");
        try dotStr(w, model_ptr.fileLabel(f.file));
        try w.writeAll("];\n");
    }

    for (model_ptr.calls.items) |call| {
        const caller = call.caller orelse continue;
        const callee = call.resolved orelse continue;
        if (!selected[caller] or !selected[callee]) continue;
        const caller_fn = model_ptr.fns.items[caller];
        try w.print("  fn{d} -> fn{d} [tooltip=", .{ caller, callee });
        const tip = try gpa.print("{s}", .{model_ptr.fileLabel(caller_fn.file)});
        try dotStr(w, tip);
        if (caller_fn.cycle_id != null and caller_fn.cycle_id == model_ptr.fns.items[callee].cycle_id) {
            try w.writeAll(", color=\"#d93025\", penwidth=1.6");
        }
        try w.writeAll("];\n");
    }

    try w.writeAll("}\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
}

fn writeFieldDot(model_ptr: *Model, io: Io, path: []const u8) !void {
    const gpa = model_ptr.gpa;
    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    try buildFieldDot(model_ptr, &aw.writer);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
}

fn buildFieldDot(model_ptr: *Model, w: *std.Io.Writer) !void {
    const gpa = model_ptr.gpa;

    try w.writeAll("digraph fields {\n");
    try w.writeAll("  graph [rankdir=LR, bgcolor=\"white\", fontname=\"Helvetica\", fontsize=10, nodesep=0.35, ranksep=0.7];\n");
    try w.writeAll("  node [shape=box, style=\"rounded,filled\", fontname=\"Helvetica\", fontsize=8];\n");
    try w.writeAll("  edge [fontname=\"Helvetica\", fontsize=7, arrowsize=0.7];\n");

    const type_used = try gpa.alloc(bool, model_ptr.types.items.len);
    const fn_used = try gpa.alloc(bool, model_ptr.fns.items.len);
    @memset(type_used, false);
    @memset(fn_used, false);
    for (model_ptr.field_accesses.items) |access| {
        if (model_ptr.types.items[access.type_id].isTestOnly()) continue;
        type_used[access.type_id] = true;
        fn_used[access.fn_idx] = true;
    }

    for (model_ptr.types.items, 0..) |t, type_idx| {
        if (t.isTestOnly()) continue;
        if (!type_used[type_idx]) continue;
        var allocator_field = false;
        var io_field = false;
        for (t.fields.items) |field_id| {
            const field = model_ptr.fields.items[field_id];
            if (field.is_allocator) allocator_field = true;
            if (field.is_io) io_field = true;
        }
        try w.print("  ty{d} [fillcolor=", .{type_idx});
        if (allocator_field or io_field) {
            try w.writeAll("\"#e8f5e9\", color=\"#1a7f37\"");
        } else {
            try w.writeAll("\"#eef2f7\", color=\"#8c959f\"");
        }
        const label = try gpa.print("{s}\n{d} fields", .{ t.name, t.fields.items.len });
        try w.writeAll(", label=");
        try dotStr(w, label);
        try w.writeAll(", tooltip=");
        try dotStr(w, model_ptr.fileLabel(t.file));
        try w.writeAll("];\n");
    }

    for (model_ptr.fns.items, 0..) |f, fn_idx| {
        if (!fn_used[fn_idx]) continue;
        const label = try gpa.print("{s}\n{s}", .{ f.name, model_ptr.fileLabel(f.file) });
        try w.print("  fn{d} [fillcolor=\"#f3e8fd\", color=\"#8250df\", label=", .{fn_idx});
        try dotStr(w, label);
        try w.writeAll(", tooltip=");
        try dotStr(w, model_ptr.fileLabel(f.file));
        try w.writeAll("];\n");
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (model_ptr.field_accesses.items) |access| {
        if (model_ptr.types.items[access.type_id].isTestOnly()) continue;
        const key = try gpa.print("{d}:{d}:{d}:{d}", .{
            access.fn_idx,
            access.type_id,
            access.field_id,
            @backingInt(access.kind),
        });
        const gop = try seen.getOrPut(gpa, key);
        if (gop.found_existing) continue;

        const field = model_ptr.fields.items[access.field_id];
        const fn_info = model_ptr.fns.items[access.fn_idx];
        const label = switch (access.kind) {
            .read => try gpa.print("read {s}", .{field.name}),
            .write => try gpa.print("write {s}", .{field.name}),
            .read_write => try gpa.print("read+write {s}", .{field.name}),
        };
        try w.print("  fn{d} -> ty{d} [label=", .{ access.fn_idx, access.type_id });
        try dotStr(w, label);
        try w.writeAll(", color=");
        try w.writeAll(switch (access.kind) {
            .read => "\"#1a73e8\"",
            .write => "\"#d93025\"",
            .read_write => "\"#8250df\"",
        });
        try w.writeAll(", tooltip=");
        const tip = try gpa.print("{s}", .{model_ptr.fileLabel(fn_info.file)});
        try dotStr(w, tip);
        try w.writeAll("];\n");
    }

    try w.writeAll("}\n");
}

fn lessDebt(model_ptr: *Model, a: u32, b: u32) bool {
    return model_ptr.fns.items[a].debt_min > model_ptr.fns.items[b].debt_min;
}

fn lessFileDebt(model_ptr: *Model, a: u32, b: u32) bool {
    return model_ptr.files.items[a].debt_min > model_ptr.files.items[b].debt_min;
}

fn lessFieldActivity(model_ptr: *Model, a: u32, b: u32) bool {
    const fa = model_ptr.fields.items[a];
    const fb = model_ptr.fields.items[b];
    return (fa.reads + fa.writes) > (fb.reads + fb.writes);
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

fn htmlEscape(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(c),
        }
    }
}

fn writeFindings(model_ptr: *Model, w: *std.Io.Writer) !void {
    try w.writeAll("<section><h2>Findings</h2>\n");
    if (model_ptr.findings.items.len == 0) {
        try w.writeAll("<p class=\"muted\">None.</p></section>\n");
        return;
    }

    try w.writeAll("<div class=\"table-wrap\"><table><thead><tr><th>Severity</th><th>Rule</th><th>Location</th><th>Message</th><th>Source</th></tr></thead><tbody>\n");
    for (model_ptr.findings.items) |finding| {
        const pill = switch (finding.severity) {
            .@"error" => "red",
            .warning => "orange",
            .note => "",
        };
        try w.print("<tr><td><span class=\"pill {s}\">{s}</span></td><td class=\"mono\">", .{
            pill,
            @tagName(finding.severity),
        });
        try htmlEscape(w, finding.rule_id);
        try w.writeAll("</td><td class=\"mono\">");
        if (model_ptr.fileIndexByPath(finding.path)) |file_idx| {
            try htmlEscape(w, model_ptr.fileLabel(file_idx));
        } else {
            try htmlEscape(w, finding.path);
        }
        try w.writeAll("</td><td>");
        try htmlEscape(w, finding.message);
        if (finding.suppressed) {
            try w.writeAll(" <span class=\"pill\">suppressed");
            if (finding.suppression_reason) |reason| {
                try w.writeAll(": ");
                try htmlEscape(w, reason);
            }
            try w.writeAll("</span>");
        }
        try w.print("</td><td>{s}</td></tr>\n", .{@tagName(finding.source)});
    }
    try w.writeAll("</tbody></table></div></section>\n");
}

fn jsStringEscape(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            '<' => try w.writeAll("\\u003c"),
            '>' => try w.writeAll("\\u003e"),
            '&' => try w.writeAll("\\u0026"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Writes serialized JSON into an inline `<script>`. The characters escaped here
/// only occur inside JSON strings, so the decoded value does not change.
fn writeScriptSafeJson(w: *std.Io.Writer, json: []const u8) !void {
    var i: usize = 0;
    while (i < json.len) {
        const rest = json[i..];
        if (mem.startsWith(u8, rest, "\u{2028}")) {
            try w.writeAll("\\u2028");
            i += "\u{2028}".len;
            continue;
        }
        if (mem.startsWith(u8, rest, "\u{2029}")) {
            try w.writeAll("\\u2029");
            i += "\u{2029}".len;
            continue;
        }
        switch (json[i]) {
            '<' => try w.writeAll("\\u003c"),
            '>' => try w.writeAll("\\u003e"),
            '&' => try w.writeAll("\\u0026"),
            else => |c| try w.writeByte(c),
        }
        i += 1;
    }
}

const SpanBucketItem = struct {
    fn_id: []const u8,
    span: diff.SourceSpan,
};

fn emitSourceChunks(
    gpa: Gpa,
    io: Io,
    out_dir: []const u8,
    d: *const diff.DiffReport,
    single_file: bool,
) !ChunkPlan {
    var plan = ChunkPlan{};
    const max_snippet_bytes: usize = 32 * 1024;

    var buckets: std.StringHashMapUnmanaged(std.ArrayList(SpanBucketItem)) = .empty;
    var bucket_keys: std.ArrayList([]const u8) = .empty;

    var it = d.fn_catalog.iterator();
    while (it.next()) |entry| {
        const fn_id = entry.key_ptr.*;
        const info = entry.value_ptr.*;
        if (info.head_span) |sp| {
            const bk = try gpa.print("h:{s}", .{sp.file});
            const gop = try buckets.getOrPut(gpa, bk);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
                try bucket_keys.append(gpa, bk);
            }
            try gop.value_ptr.append(gpa, .{ .fn_id = fn_id, .span = sp });
        }
        if (info.base_span) |sp| {
            const bk = try gpa.print("b:{s}", .{sp.file});
            const gop = try buckets.getOrPut(gpa, bk);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
                try bucket_keys.append(gpa, bk);
            }
            try gop.value_ptr.append(gpa, .{ .fn_id = fn_id, .span = sp });
        }
    }

    mem.sort([]const u8, bucket_keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return mem.order(u8, a, b) == .lt;
        }
    }.less);

    const sources_dir = if (!single_file and (bucket_keys.items.len > 0 or d.file_diffs.items.len > 0)) blk: {
        const sd = try std.Io.Dir.path.join(gpa, &.{ out_dir, "sources" });
        try Io.Dir.cwd().createDirPath(io, sd);
        break :blk sd;
    } else "";

    var written_hashes: std.StringHashMapUnmanaged(void) = .empty;
    for (bucket_keys.items) |bk| {
        const items = buckets.get(bk) orelse continue;
        const is_head = mem.startsWith(u8, bk, "h:");

        mem.sort(SpanBucketItem, items.items, {}, struct {
            fn less(_: void, a: SpanBucketItem, b: SpanBucketItem) bool {
                return mem.order(u8, a.fn_id, b.fn_id) == .lt;
            }
        }.less);

        var body = std.Io.Writer.Allocating.init(gpa);
        defer body.deinit();
        const bw = &body.writer;
        try bw.writeByte('{');
        for (items.items, 0..) |item, idx| {
            if (idx != 0) try bw.writeByte(',');
            try jsStringEscape(bw, item.fn_id);
            try bw.print(":{{\"s\":{d},\"e\":{d},\"c\":", .{ item.span.start_line, item.span.end_line });
            const truncated = item.span.source.len > max_snippet_bytes;
            const code = if (truncated) item.span.source[0..max_snippet_bytes] else item.span.source;
            try jsStringEscape(bw, code);
            if (truncated) try bw.writeAll(",\"t\":true");
            try bw.writeByte('}');
        }
        try bw.writeByte('}');
        const obj_json = try gpa.dupe(u8, body.written());

        const h64 = std.hash.Wyhash.hash(0x73726363686e6b, obj_json);
        const hash_id = try gpa.print("{x:0>12}", .{h64 & 0xffffffffffff});

        for (items.items) |item| {
            if (is_head) {
                try plan.fn_head_chunk.put(gpa, item.fn_id, hash_id);
            } else {
                try plan.fn_base_chunk.put(gpa, item.fn_id, hash_id);
            }
        }

        if (!(try written_hashes.getOrPut(gpa, hash_id)).found_existing) {
            plan.chunk_count += 1;
            if (single_file) {
                try plan.inline_chunks.put(gpa, hash_id, obj_json);
                plan.chunk_bytes += obj_json.len;
            } else {
                var file_aw = std.Io.Writer.Allocating.init(gpa);
                defer file_aw.deinit();
                try file_aw.writer.writeAll("window.__zdependsRegisterChunk(");
                try jsStringEscape(&file_aw.writer, hash_id);
                try file_aw.writer.writeByte(',');
                try file_aw.writer.writeAll(obj_json);
                try file_aw.writer.writeAll(");\n");
                const file_path = try std.Io.Dir.path.join(gpa, &.{ sources_dir, try gpa.print("{s}.js", .{hash_id}) });
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = file_aw.written() });
                plan.chunk_bytes += file_aw.written().len;
            }
        }
    }

    // Emit complete file source chunks for the Files tab (untruncated).
    for (d.file_diffs.items) |fd| {
        if (fd.base_source == null and fd.head_source == null) continue;
        var body = std.Io.Writer.Allocating.init(gpa);
        defer body.deinit();
        const bw = &body.writer;
        try bw.writeAll("{\"base\":");
        if (fd.base_source) |bs| try jsStringEscape(bw, bs) else try bw.writeAll("null");
        try bw.writeAll(",\"head\":");
        if (fd.head_source) |hs| try jsStringEscape(bw, hs) else try bw.writeAll("null");
        try bw.writeByte('}');
        const obj_json = try gpa.dupe(u8, body.written());

        const h64 = std.hash.Wyhash.hash(0x66696c6563686e6b, obj_json);
        const hash_id = try gpa.print("f-{x:0>12}", .{h64 & 0xffffffffffff});
        try plan.file_chunk.put(gpa, fd.path, hash_id);

        if (!(try written_hashes.getOrPut(gpa, hash_id)).found_existing) {
            plan.chunk_count += 1;
            if (single_file) {
                try plan.inline_chunks.put(gpa, hash_id, obj_json);
                plan.chunk_bytes += obj_json.len;
            } else {
                var file_aw = std.Io.Writer.Allocating.init(gpa);
                defer file_aw.deinit();
                try file_aw.writer.writeAll("window.__zdependsRegisterChunk(");
                try jsStringEscape(&file_aw.writer, hash_id);
                try file_aw.writer.writeByte(',');
                try file_aw.writer.writeAll(obj_json);
                try file_aw.writer.writeAll(");\n");
                const file_path = try std.Io.Dir.path.join(gpa, &.{ sources_dir, try gpa.print("{s}.js", .{hash_id}) });
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = file_aw.written() });
                plan.chunk_bytes += file_aw.written().len;
            }
        }
    }

    return plan;
}

fn writeDiffPayload(
    w: *std.Io.Writer,
    gpa: Gpa,
    title: []const u8,
    d: *const diff.DiffReport,
    chunk_plan: *const ChunkPlan,
    graph_chunk_rel: ?[]const u8,
    single_file: bool,
) !void {
    try w.writeAll("{\"title\":");
    try jsStringEscape(w, title);
    try w.writeAll(",\"baseLabel\":");
    try jsStringEscape(w, d.base_label);
    try w.print(",\"singleFile\":{s},\"graphChunk\":", .{if (single_file) "true" else "false"});
    if (graph_chunk_rel) |gc| {
        try jsStringEscape(w, gc);
    } else {
        try w.writeAll("null");
    }

    try w.writeAll(",\"changedIds\":[");
    for (d.changed_fn_ids.items, 0..) |id, idx| {
        if (idx != 0) try w.writeByte(',');
        try jsStringEscape(w, id);
    }

    try w.writeAll("],\"fns\":{");
    var fn_keys: std.ArrayList([]const u8) = .empty;
    var kit = d.fn_catalog.keyIterator();
    while (kit.next()) |kp| try fn_keys.append(gpa, kp.*);
    mem.sort([]const u8, fn_keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return mem.order(u8, a, b) == .lt;
        }
    }.less);

    for (fn_keys.items, 0..) |id, idx| {
        const f = d.fn_catalog.get(id).?;
        if (idx != 0) try w.writeByte(',');
        try jsStringEscape(w, id);
        try w.writeAll(":{\"id\":");
        try jsStringEscape(w, f.id);
        try w.writeAll(",\"file\":");
        try jsStringEscape(w, f.file);
        try w.writeAll(",\"name\":");
        try jsStringEscape(w, f.name);
        try w.writeAll(",\"parent\":");
        if (f.parent) |p| try jsStringEscape(w, p) else try w.writeAll("null");
        try w.print(",\"line\":{d},\"baseLine\":{d},\"status\":\"{s}\",\"isPub\":{s},\"sigChanged\":{s},\"bodyChanged\":{s},\"capChanged\":{s},\"callers\":{d},\"hash\":\"{x:0>16}\"", .{
            f.line,
            f.base_line,
            @tagName(f.status),
            if (f.is_pub) "true" else "false",
            if (f.sig_changed) "true" else "false",
            if (f.body_changed) "true" else "false",
            if (f.cap_changed) "true" else "false",
            f.caller_count,
            f.change_hash,
        });
        try w.writeAll(",\"sig\":");
        try jsStringEscape(w, f.display_sig);
        try w.writeAll(",\"baseSig\":");
        try jsStringEscape(w, f.base_display_sig);
        try w.writeAll(",\"ret\":");
        try jsStringEscape(w, f.return_text);
        try w.writeAll(",\"baseRet\":");
        try jsStringEscape(w, f.base_return_text);
        try w.writeAll(",\"alloc\":");
        try jsStringEscape(w, f.alloc);
        try w.writeAll(",\"baseAlloc\":");
        try jsStringEscape(w, f.base_alloc);
        try w.writeAll(",\"io\":");
        try jsStringEscape(w, f.io);
        try w.writeAll(",\"baseIo\":");
        try jsStringEscape(w, f.base_io);

        try w.writeAll(",\"headChunk\":");
        if (chunk_plan.fn_head_chunk.get(id)) |hc| try jsStringEscape(w, hc) else try w.writeAll("null");
        try w.writeAll(",\"baseChunk\":");
        if (chunk_plan.fn_base_chunk.get(id)) |bc| try jsStringEscape(w, bc) else try w.writeAll("null");

        try w.writeAll(",\"params\":[");
        for (f.params, 0..) |p, pi| {
            if (pi != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try jsStringEscape(w, p.name);
            try w.writeAll(",\"type\":");
            try jsStringEscape(w, p.type_text);
            if (p.is_mutable_ptr) try w.writeAll(",\"mut\":true");
            if (p.is_const_ptr) try w.writeAll(",\"ro\":true");
            if (p.is_comptime) try w.writeAll(",\"ct\":true");
            try w.writeByte('}');
        }
        try w.writeAll("],\"baseParams\":[");
        for (f.base_params, 0..) |p, pi| {
            if (pi != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try jsStringEscape(w, p.name);
            try w.writeAll(",\"type\":");
            try jsStringEscape(w, p.type_text);
            if (p.is_mutable_ptr) try w.writeAll(",\"mut\":true");
            if (p.is_const_ptr) try w.writeAll(",\"ro\":true");
            if (p.is_comptime) try w.writeAll(",\"ct\":true");
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }

    try w.writeAll("},\"callSites\":[");
    for (d.call_sites.items, 0..) |cs, idx| {
        if (idx != 0) try w.writeByte(',');
        try w.writeAll("{\"caller\":");
        try jsStringEscape(w, cs.caller_id);
        try w.writeAll(",\"callee\":");
        try jsStringEscape(w, cs.callee_id);
        try w.print(",\"line\":{d},\"edge\":\"{s}\",\"receiver\":", .{ cs.line, @tagName(cs.edge) });
        if (cs.receiver) |r| try jsStringEscape(w, r) else try w.writeAll("null");
        try w.writeAll(",\"args\":[");
        for (cs.args, 0..) |a, ai| {
            if (ai != 0) try w.writeByte(',');
            try jsStringEscape(w, a);
        }
        try w.writeAll("],\"text\":");
        try jsStringEscape(w, cs.call_line_text);
        try w.writeAll(",\"result\":");
        try jsStringEscape(w, cs.result_usage);
        try w.writeByte('}');
    }

    try w.writeAll("],\"structs\":{");
    var st_keys: std.ArrayList([]const u8) = .empty;
    var sit = d.struct_catalog.keyIterator();
    while (sit.next()) |sk| try st_keys.append(gpa, sk.*);
    mem.sort([]const u8, st_keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (st_keys.items, 0..) |sk, idx| {
        const st = d.struct_catalog.get(sk).?;
        if (idx != 0) try w.writeByte(',');
        try jsStringEscape(w, sk);
        try w.writeAll(":{\"name\":");
        try jsStringEscape(w, st.name);
        try w.writeAll(",\"file\":");
        try jsStringEscape(w, st.file);
        try w.print(",\"line\":{d},\"members\":[", .{st.line});
        for (st.members, 0..) |m, mi| {
            if (mi != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try jsStringEscape(w, m.member);
            try w.writeAll(",\"before\":");
            if (m.before) |b| try jsStringEscape(w, b) else try w.writeAll("null");
            try w.writeAll(",\"after\":");
            if (m.after) |a| try jsStringEscape(w, a) else try w.writeAll("null");
            try w.print(",\"change\":\"{s}\"}}", .{@tagName(m.change)});
        }
        try w.writeAll("]}");
    }
    try w.writeAll("},\"files\":[");
    for (d.file_diffs.items, 0..) |fd, idx| {
        if (idx != 0) try w.writeByte(',');
        try w.writeAll("{\"path\":");
        try jsStringEscape(w, fd.path);
        try w.print(",\"status\":\"{s}\",\"added\":{d},\"removed\":{d},\"hash\":\"{x:0>16}\",\"chunk\":", .{
            @tagName(fd.status),
            fd.added_lines,
            fd.removed_lines,
            fd.content_hash,
        });
        if (chunk_plan.file_chunk.get(fd.path)) |cid| try jsStringEscape(w, cid) else try w.writeAll("null");
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

fn writeHtml(
    model_ptr: *Model,
    io: Io,
    w: *std.Io.Writer,
    calls_svg: []const u8,
    fields_svg: []const u8,
    imports_rendered: bool,
    calls_rendered: bool,
    fields_rendered: bool,
    dependency_json: []const u8,
    diff_opt: ?*const diff.DiffReport,
    chunk_plan: *const ChunkPlan,
    graph_chunk_rel: ?[]const u8,
    single_file: bool,
) !void {
    const s = model_ptr.settings;
    var total_loc: u32 = 0;
    for (model_ptr.fns.items) |f| total_loc += f.loc;

    const hours = @as(f64, @floatFromInt(model_ptr.total_debt)) / 60.0;
    const days = hours / 6.0;

    try w.writeAll("<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">\n");
    try w.writeAll("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
    try htmlEscape(w, model_ptr.title);
    try w.writeAll(" — zigdepends</title>\n<style>\n");
    try w.writeAll(
        \\:root{--bg:#fff;--fg:#1f2328;--muted:#6a737d;--line:#d8dee4;--panel:#f6f8fa;--accent:#8250df;--red:#d93025;--orange:#e37400;--green:#1a7f37}
        \\*{box-sizing:border-box}
        \\body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 Helvetica,Arial,sans-serif}
        \\header{padding:28px 36px 18px;border-bottom:1px solid var(--line);background:linear-gradient(180deg,#faf5ff,#fff)}
        \\h1{margin:2px 0 4px;font-size:26px;letter-spacing:-.02em}
        \\h2{font-size:18px;margin:0 0 12px}
        \\h3{font-size:14px;margin:18px 0 8px}
        \\main{max-width:1280px;margin:0 auto;padding:24px 36px 60px}
        \\.eyebrow{color:var(--accent);font-size:11px;font-weight:700;letter-spacing:.12em;text-transform:uppercase;margin:0}
        \\.root{color:var(--muted);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;margin:0}
        \\.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));gap:12px;margin-bottom:26px}
        \\.card{border:1px solid var(--line);border-radius:10px;padding:12px 14px;background:var(--panel)}
        \\.card b{display:block;font-size:22px;line-height:1.2}
        \\.card span{color:var(--muted);font-size:11px;text-transform:uppercase;letter-spacing:.06em}
        \\.card.hot{border-color:#f0c2bd;background:#fff8f7}
        \\.card.warn{border-color:#f2d3a4;background:#fffaf0}
        \\section{border:1px solid var(--line);border-radius:12px;padding:20px;margin:0 0 22px;background:#fff}
        \\table{width:100%;border-collapse:collapse;font-size:12px}
        \\th,td{text-align:left;padding:7px 8px;border-bottom:1px solid var(--line);vertical-align:top}
        \\th{color:var(--muted);font-size:11px;text-transform:uppercase;letter-spacing:.05em;cursor:pointer;user-select:none;white-space:nowrap;position:sticky;top:0;background:#fff;z-index:1}
        \\.table-wrap{max-height:62vh;overflow:auto;border:1px solid var(--line);border-radius:8px}
        \\.table-wrap table{font-size:12px}
        \\tr:last-child td{border-bottom:0}
        \\tbody tr:hover{background:#fafbfc}
        \\code,.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11.5px}
        \\.muted{color:var(--muted)}
        \\.pill{display:inline-block;border-radius:999px;padding:1px 7px;font-size:10px;border:1px solid var(--line);margin-right:3px;color:var(--muted);white-space:nowrap}
        \\.pill.red{border-color:#f0c2bd;background:#fff1f0;color:var(--red)}
        \\.pill.orange{border-color:#f2d3a4;background:#fff8e8;color:var(--orange)}
        \\.pill.purple{border-color:#d8c2f5;background:#faf5ff;color:var(--accent)}
        \\.pill.blue{border-color:#b6d7ff;background:#f0f7ff;color:#1a5fb4}
        \\.pill.green{border-color:#b7e1c1;background:#f0fff4;color:var(--green)}
        \\.score{font-weight:700;white-space:nowrap}
        \\.score.red{color:var(--red)}
        \\.score.orange{color:var(--orange)}
        \\.cycle{border-left:3px solid var(--red);background:#fffafa;padding:8px 12px;margin:8px 0;border-radius:0 8px 8px 0}
        \\.cycle.import{border-left-color:var(--orange);background:#fffaf2}
        \\.chain{display:flex;flex-wrap:wrap;align-items:center;gap:4px;margin:6px 0 12px;font-size:12px}
        \\.chain .node{background:var(--panel);border:1px solid var(--line);border-radius:6px;padding:2px 6px}
        \\.chain .arrow{color:var(--muted)}
        \\.graph-shell{margin:8px 0 18px}
        \\.graph-tools{display:flex;align-items:center;gap:6px;margin-bottom:6px;flex-wrap:wrap}
        \\.graph-tools button{border:1px solid var(--line);background:#fff;color:var(--fg);border-radius:6px;padding:3px 9px;font:12px Helvetica,Arial,sans-serif;cursor:pointer}
        \\.graph-tools button:hover:not(:disabled){background:var(--panel);border-color:#b6a2d8}
        \\.graph-tools button:disabled{opacity:.42;cursor:not-allowed}
        \\.graph-tools button.active{background:#f3e8fd;border-color:var(--accent);color:var(--accent);font-weight:600}
        \\.graph-scope{display:inline-flex;align-items:center;gap:4px;background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:2px 4px}
        \\.graph-scope-label{font-size:12px;font-weight:600;color:var(--fg);padding:0 6px;white-space:nowrap}
        \\.graph-tools select{border:1px solid var(--line);background:#fff;color:var(--fg);border-radius:6px;padding:3px 7px;font:12px Helvetica,Arial,sans-serif}
        \\.graph-tools .hint{color:var(--muted);font-size:11px;margin-left:auto}
        \\.graph-stage{display:grid;grid-template-columns:1fr;gap:12px;align-items:start}
        \\.graph-stage.has-inspector{grid-template-columns:minmax(0,1fr) 360px}
        \\.struct-inspector{border:1px solid var(--line);border-radius:8px;background:var(--panel);padding:12px;max-height:76vh;overflow:auto}
        \\.struct-inspector[hidden]{display:none}
        \\.struct-inspector-head{display:flex;align-items:flex-start;justify-content:space-between;gap:8px;margin-bottom:10px;padding-bottom:8px;border-bottom:1px solid var(--line)}
        \\.struct-inspector-head h3{margin:0;font-size:13px;word-break:break-word}
        \\.struct-inspector-close{border:1px solid var(--line);background:#fff;border-radius:6px;padding:2px 7px;cursor:pointer;font-size:11px;color:var(--muted)}
        \\.struct-card{border:1px solid var(--line);border-radius:8px;background:#fff;margin-bottom:10px;overflow:hidden}
        \\.struct-card.has-contract{border-color:#d8c2f5}
        \\.struct-contract{padding:6px 10px;background:#faf5ff;border-bottom:1px solid var(--line)}
        \\.struct-contract-row{display:flex;align-items:center;gap:5px;flex-wrap:wrap;font-size:11px;padding:2px 0}
        \\.struct-field.changed{background:#fff8e8}
        \\.struct-card-head{display:flex;align-items:center;justify-content:space-between;gap:6px;padding:7px 10px;background:#faf5ff;border-bottom:1px solid var(--line);font-weight:700;font-size:12px;list-style:none;cursor:pointer}
        \\.struct-card-head::-webkit-details-marker{display:none}
        \\.struct-card-head::marker{content:''}
        \\.struct-fields{padding:4px 0}
        \\.struct-field{display:flex;align-items:baseline;justify-content:space-between;gap:8px;padding:4px 10px;border-bottom:1px solid #f0f2f5;font-size:11.5px}
        \\.struct-field.added{background:#f0fff4}
        \\.struct-field.removed{background:#fff1f0;color:#a40e26;text-decoration:line-through}
        \\.struct-field:last-child{border-bottom:0}
        \\.struct-field-name{font-weight:600;color:var(--fg)}
        \\.struct-field-type{color:var(--muted);word-break:break-word}
        \\.struct-field-meta{display:flex;gap:4px;align-items:center;flex-shrink:0;font-size:10px;color:var(--muted)}
        \\.diff-tabs{display:flex;gap:6px;flex-wrap:wrap;margin:12px 0}
        \\.diff-tab{border:1px solid var(--line);background:#fff;color:var(--fg);border-radius:6px;padding:5px 10px;font:12px Helvetica,Arial,sans-serif;cursor:pointer}
        \\.diff-tab.active{background:#f3e8fd;border-color:var(--accent);color:var(--accent);font-weight:600}
        \\.diff-panel{display:none;overflow-x:auto}
        \\.diff-panel.active{display:block}
        \\.stack-card{border:1px solid var(--line);border-radius:8px;padding:10px 12px;margin:8px 0;background:var(--panel)}
        \\.stack-card.removed{background:#fff8f7;border-color:#f0c2bd}
        \\.stack-meta{display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin-bottom:6px;font-size:11.5px}
        \\.chain .node.added{background:#f0fff4;border-color:#2da44e;color:#116329;font-weight:600}
        \\.chain .node.removed{background:#fff1f0;border-color:#d93025;color:#a40e26;text-decoration:line-through}
        \\.chain .arrow.added{color:#1a7f37;font-weight:700}
        \\.chain .arrow.removed{color:#d93025;font-weight:700}
        \\.diff-tree,.diff-tree ul{list-style:none;margin:0;padding:0}
        \\.diff-tree ul{margin-left:8px;padding-left:4px;border-left:1px solid var(--line)}
        \\.diff-tree li{position:relative;margin:4px 0}
        \\.diff-tree ul>li::before{content:'';position:absolute;left:-4px;top:12px;width:8px;height:1px;background:var(--line)}
        \\.tree-node>summary{list-style:none;cursor:pointer}
        \\.tree-node>summary::-webkit-details-marker{display:none}
        \\.tree-node>summary::marker{content:''}
        \\.tree-node:has(>.tree-body:empty)>summary{cursor:default}
        \\.tree-node>summary::before{content:'▸';display:grid;place-items:center;width:22px;height:22px;border-radius:5px;background:#eee9fa;color:var(--accent);font-size:16px}
        \\.tree-node[open]>summary::before{content:'▾'}
        \\.tree-node>summary:hover::before{background:#ded2f9}
        \\.tree-node:has(>.tree-body:empty)>summary::before{visibility:hidden}
        \\.stack-tools button,.dep-tools button{background:white;border:1px solid var(--line);border-radius:6px;color:var(--fg);cursor:pointer;padding:5px 9px;font-size:12px}
        \\.stack-tools button:hover,.dep-tools button:hover,.dep-tools button[aria-pressed=true]{background:#f3e8fd;color:var(--accent);border-color:var(--accent)}
        \\.dep-tools{display:flex;align-items:center;gap:7px;flex-wrap:wrap;margin:12px 0}
        \\.dep-tools input{min-width:180px;flex:1;padding:6px}
        \\.dep-map{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.35fr);gap:12px;align-items:center;border-top:1px solid var(--line);padding:10px 0;overflow-wrap:anywhere}
        \\.dep-map[hidden],.dep-target[hidden]{display:none}
        \\.dep-file{border:1px solid var(--line);border-radius:6px;padding:7px 10px;background:var(--panel);font-size:12px}
        \\.dep-target{display:flex;align-items:center;gap:8px;color:#116329}
        \\.dep-target+.dep-target{margin-top:5px}
        \\.dep-target .dep-file{flex:1;background:#f0fff4;border-color:#a9dfba}
        \\.dep-target.removed{color:#a40e26}
        \\.dep-target.removed .dep-file{background:#fff1f0;border-color:#f0c2bd}
        \\.dep-target b{width:82px;font-size:12px}
        \\.tree-body{margin-left:0}
        \\.tree-row{display:inline-flex;align-items:center;gap:6px;flex-wrap:wrap;max-width:100%;padding:2px 0;font-size:12px}
        \\.tree-row .node{background:var(--panel);border:1px solid var(--line);border-radius:6px;padding:2px 7px}
        \\.tree-row .node.added{background:#f0fff4;border-color:#2da44e;color:#116329;font-weight:600}
        \\.tree-row .node.removed{background:#fff1f0;border-color:#d93025;color:#a40e26;text-decoration:line-through}
        \\.tree-row .arrow{color:var(--muted)}
        \\.tree-row .arrow.added{color:#1a7f37;font-weight:700}
        \\.tree-row .arrow.removed{color:#d93025;font-weight:700}
        \\.diff-details{margin-top:12px;border:1px solid var(--line);border-radius:8px;padding:8px 12px;background:var(--panel)}
        \\.diff-details summary{cursor:pointer;font-weight:600;font-size:12px;color:var(--fg)}
        \\.mod-edge-group{border:1px solid var(--line);border-radius:8px;padding:8px 12px;margin:8px 0;background:var(--panel)}
        \\.mod-edge-head{display:flex;align-items:center;gap:6px;flex-wrap:wrap;font-size:12px;font-weight:600}
        \\.mod-edge-group>summary{cursor:pointer}
        \\.neighbor-details{margin:4px 0 8px 18px;font-size:11.5px}
        \\.neighbor-details summary{cursor:pointer;color:var(--accent)}
        \\.neighbor-cols{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:12px;margin-top:6px}
        \\.neighbor-cols h4{margin:0 0 4px;font-size:11px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted)}
        \\.neighbor-list{list-style:none;margin:0;padding:0}
        \\.neighbor-list li{display:flex;align-items:center;gap:5px;flex-wrap:wrap;padding:2px 0;border-bottom:1px dotted var(--line)}
        \\.neighbor-list .arrow.added{color:#1a7f37;font-weight:700}
        \\.neighbor-list .arrow.removed{color:#d93025;font-weight:700}
        \\.neighbor-list .added-fn{color:#116329;font-weight:600}
        \\.contract-card{border:1px solid var(--line);border-radius:8px;padding:8px 12px;margin:8px 0;background:var(--panel)}
        \\.contract-card>summary{cursor:pointer;font-size:12px}
        \\.contract-body{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:10px;margin-top:8px}
        \\.contract-group h4{margin:0 0 4px;font-size:11px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted)}
        \\.contract-group ul{list-style:none;margin:0;padding:0;font-size:12px}
        \\.contract-group li{padding:2px 0;border-bottom:1px dotted var(--line);word-break:break-word}
        \\.contract-line{padding:2px 6px;border-radius:4px;font-size:12px;margin:1px 0;word-break:break-word}
        \\.contract-line.added{background:#f0fff4;color:#116329}
        \\.contract-line.removed{background:#fff1f0;color:#a40e26;text-decoration:line-through}
        \\.contract-line.changed{background:#fff8e8}
        \\.contract-line.unchanged{color:var(--muted)}
        \\.contract-mark{font-weight:700;margin-right:4px}
        \\.contract-key{padding:0 4px;border-radius:4px}
        \\.contract-key.added{background:#f0fff4;color:#116329}
        \\.contract-key.removed{background:#fff1f0;color:#a40e26}
        \\.contract-key.changed{background:#fff8e8}
        \\@media(max-width:1020px){.graph-stage.has-inspector{grid-template-columns:1fr}}
        \\.graph{border:1px solid var(--line);border-radius:8px;background:#fff;overflow:hidden;padding:0;height:76vh;min-height:440px;position:relative;touch-action:none}
        \\.graph svg{width:100%;height:100%;display:block;cursor:grab;user-select:none}
        \\.graph.dragging svg{cursor:grabbing}
        \\.graph-interactive .graph-file text,.graph-interactive .graph-group text{pointer-events:none}
        \\.graph-interactive .graph-header{cursor:pointer}
        \\.graph-interactive .graph-node{cursor:grab}
        \\.graph-interactive .graph-node.dragging{cursor:grabbing}
        \\.graph-interactive .graph-edge{pointer-events:none}
        \\.graph-links{font-size:11px;margin:-4px 0 10px}
        \\.graph-links a{color:var(--accent);text-decoration:none;margin-right:10px}
        \\.toolbar{display:flex;gap:8px;align-items:center;margin-bottom:10px;flex-wrap:wrap}
        \\input[type=search]{border:1px solid var(--line);border-radius:7px;padding:6px 9px;font:12px Helvetica,Arial,sans-serif;min-width:220px}
        \\footer{color:var(--muted);font-size:11px;padding:0 36px 30px;max-width:1280px;margin:0 auto}
        \\.cols{display:grid;grid-template-columns:1fr 1fr;gap:18px}
        \\@media(max-width:900px){.cols{grid-template-columns:1fr}header,main,footer{padding-left:18px;padding-right:18px}}
        \\body.diff-mode header{padding:14px 24px 12px}
        \\body.diff-mode main{max-width:1680px;padding:14px 24px 36px}
        \\body.diff-mode footer{max-width:1680px;padding:0 24px 20px}
        \\.ws-summary{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin:0 0 10px;padding:8px 12px;border:1px solid var(--line);border-radius:10px;background:var(--panel);font-size:12px}
        \\.ws-stat{display:inline-flex;align-items:center;gap:4px;font-weight:600;padding:2px 8px;border-radius:999px;border:1px solid var(--line);background:#fff}
        \\.ws-stat.added{color:#116329;border-color:#b7e1c1;background:#f0fff4}
        \\.ws-stat.modified{color:#9a6700;border-color:#f2d3a4;background:#fffaf0}
        \\.ws-stat.removed{color:#a40e26;border-color:#f0c2bd;background:#fff1f0}
        \\.ws-stat.contract{color:var(--accent);border-color:#d8c2f5;background:#faf5ff}
        \\.ws-progress{margin-left:auto;display:flex;align-items:center;gap:8px;font-size:11.5px;color:var(--muted)}
        \\.ws-progress-bar{width:110px;height:7px;border-radius:999px;background:#e6ebf1;overflow:hidden}
        \\.ws-progress-fill{height:100%;background:var(--green);width:0%;transition:width .18s ease}
        \\.ws-tabs{display:flex;gap:6px;flex-wrap:wrap;margin:0 0 10px;align-items:center}
        \\.ws-tab{border:1px solid var(--line);background:#fff;color:var(--fg);border-radius:7px;padding:5px 11px;font:12px Helvetica,Arial,sans-serif;cursor:pointer}
        \\.ws-tab:hover{background:var(--panel)}
        \\.ws-tab.active{background:#f3e8fd;border-color:var(--accent);color:var(--accent);font-weight:600}
        \\.ws-panel{display:none}
        \\.ws-panel.active{display:block}
        \\.ws-split{display:grid;grid-template-columns:minmax(260px,var(--left-pct,35%)) 6px minmax(360px,1fr);gap:0;border:1px solid var(--line);border-radius:12px;background:#fff;height:calc(100vh - 210px);min-height:540px;overflow:hidden}
        \\.ws-split.resizing{user-select:none;cursor:col-resize}
        \\.ws-left{display:flex;flex-direction:column;min-width:0;min-height:0;overflow:hidden;background:#fbfcfd}
        \\.ws-divider{background:var(--line);cursor:col-resize;position:relative}
        \\.ws-divider:hover,.ws-split.resizing .ws-divider{background:var(--accent)}
        \\.ws-right{display:flex;flex-direction:column;min-width:0;min-height:0;overflow:hidden;background:#fff}
        \\.ws-left-tools{display:flex;gap:6px;flex-wrap:wrap;padding:8px 10px;border-bottom:1px solid var(--line);background:#fff}
        \\.ws-left-tools input[type=search]{flex:1 1 140px;min-width:120px;padding:5px 8px;font-size:12px}
        \\.ws-left-tools select{border:1px solid var(--line);border-radius:6px;padding:4px 6px;font-size:11.5px;background:#fff;color:var(--fg)}
        \\.ws-left-scroll{flex:1 1 auto;overflow:auto;padding:6px 8px}
        \\.fn-group{margin:0 0 6px}
        \\.fn-group-head{display:flex;align-items:center;justify-content:space-between;gap:6px;padding:4px 6px;border-radius:6px;cursor:pointer;font-size:11.5px;color:var(--muted);background:#f3f5f8;list-style:none}
        \\.fn-group-head::-webkit-details-marker{display:none}
        \\.fn-group-title{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        \\.fn-group-count{font-size:10.5px;background:#fff;border:1px solid var(--line);border-radius:999px;padding:0 6px}
        \\.fn-group-list{list-style:none;margin:3px 0 0;padding:0}
        \\.fn-row{display:flex;align-items:center;gap:6px;padding:5px 6px;border-radius:6px;cursor:pointer;font-size:12px;border:1px solid transparent}
        \\.fn-row:hover{background:#eef2f7}
        \\.fn-row.selected{background:#f3e8fd;border-color:#d8c2f5}
        \\.fn-row.reviewed .fn-name{opacity:.62}
        \\.fn-check{border:0;background:transparent;cursor:pointer;padding:0 2px;font-size:13px;color:var(--muted);line-height:1}
        \\.fn-row.reviewed .fn-check{color:var(--green)}
        \\.fn-status{font-weight:700;width:12px;text-align:center;flex-shrink:0}
        \\.fn-status.added{color:var(--green)}
        \\.fn-status.modified{color:var(--orange)}
        \\.fn-status.removed{color:var(--red)}
        \\.fn-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1 1 auto}
        \\.fn-tags{display:flex;gap:2px;flex-shrink:0}
        \\.fn-empty{padding:16px;text-align:center;font-size:12px}
        \\.insp-header{padding:10px 14px;border-bottom:1px solid var(--line);background:#fafbfc}
        \\.insp-nav{display:flex;align-items:center;gap:6px;margin-bottom:6px;flex-wrap:wrap}
        \\.insp-title-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
        \\.insp-fn-name{margin:0;font-size:15px}
        \\.insp-file{font-size:11.5px;margin-top:2px}
        \\.insp-empty{padding:12px 0;font-size:12.5px}
        \\.btn-sm{border:1px solid var(--line);background:#fff;color:var(--fg);border-radius:6px;padding:3px 8px;font:11.5px Helvetica,Arial,sans-serif;cursor:pointer}
        \\.btn-sm:hover:not(:disabled){background:var(--panel);border-color:#b6a2d8}
        \\.btn-sm:disabled{opacity:.45;cursor:default}
        \\.btn-sm.active{background:#f0fff4;border-color:#2da44e;color:#116329;font-weight:600}
        \\.insp-contract{padding:10px 14px;border-bottom:1px solid var(--line);background:#fff;max-height:220px;overflow:auto}
        \\.contract-grid{display:grid;grid-template-columns:minmax(0,1.2fr) minmax(0,1fr);gap:14px}
        \\.contract-label{font-size:10px;font-weight:700;letter-spacing:.08em;color:var(--muted);margin-bottom:4px}
        \\.cap-label{margin-top:8px}
        \\.io-row{display:flex;align-items:baseline;gap:6px;flex-wrap:wrap;padding:2px 5px;border-radius:4px;font-size:12px;margin:1px 0}
        \\.io-row.added{background:#f0fff4;color:#116329}
        \\.io-row.removed{background:#fff1f0;color:#a40e26;text-decoration:line-through}
        \\.io-row.changed{background:#fff8e8}
        \\.io-mark{font-weight:700;width:11px;flex-shrink:0}
        \\.io-pname{font-weight:600}
        \\.io-hint{font-size:10px;color:var(--muted);border:1px solid var(--line);border-radius:999px;padding:0 5px;background:#fff}
        \\.type-link{border:0;background:#f3e8fd;color:var(--accent);border-radius:4px;padding:0 5px;cursor:pointer;font-size:11.5px;text-decoration:underline dotted}
        \\.type-link:hover{background:#e8d5fb}
        \\.struct-expand{margin-top:8px;padding:8px 10px;border:1px solid #d8c2f5;border-radius:8px;background:#faf5ff}
        \\.struct-expand-head{display:flex;align-items:center;gap:8px;margin-bottom:4px}
        \\.struct-expand-head button{margin-left:auto}
        \\.insp-callsite{padding:8px 14px;border-bottom:1px solid var(--line);background:#f6f9ff;max-height:190px;overflow:auto}
        \\.insp-callsite[hidden]{display:none}
        \\.callsite-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:6px;font-size:12px}
        \\.callsite-card{background:#fff;border:1px solid var(--line);border-radius:7px;padding:7px 9px;margin-bottom:6px}
        \\.code-mini{margin:0 0 6px;padding:5px 8px;background:#f6f8fa;border-radius:5px;font:11.5px/1.45 ui-monospace,SFMono-Regular,Menlo,monospace;overflow-x:auto}
        \\.arg-map{width:100%;border-collapse:collapse;font-size:11.5px;margin-bottom:5px}
        \\.arg-map th,.arg-map td{padding:3px 6px;border-bottom:1px solid #edf0f3;text-align:left}
        \\.callsite-result{font-size:11.5px;color:var(--fg)}
        \\.insp-src-tabs{display:flex;align-items:center;gap:4px;padding:6px 14px;border-bottom:1px solid var(--line);background:#fafbfc}
        \\.insp-src-tabs .kbd-hint{margin-left:auto;font-size:10.5px;color:var(--muted)}
        \\.insp-src-body{flex:1 1 auto;overflow:auto;background:#fff;font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}
        \\.code-view{padding:6px 0;min-width:max-content}
        \\.code-line{display:flex;align-items:baseline;padding:0 12px 0 0;white-space:pre}
        \\.code-line.diff-add{background:#e6ffec}
        \\.code-line.diff-del{background:#ffebe9}
        \\.gutter{display:inline-block;width:44px;padding:0 8px 0 4px;text-align:right;color:#8c959f;user-select:none;flex-shrink:0;font-size:11px}
        \\.diff-sign{display:inline-block;width:16px;text-align:center;user-select:none;flex-shrink:0;font-weight:700;color:#6a737d}
        \\.code-line.diff-add .diff-sign{color:#1a7f37}
        \\.code-line.diff-del .diff-sign{color:#cf222e}
        \\.code-text{flex:1 1 auto}
        \\.tok-kw{color:#cf222e;font-weight:600}
        \\.tok-type{color:#0550ae}
        \\.tok-str{color:#0a3069}
        \\.tok-com{color:#6e7781;font-style:italic}
        \\.tok-num{color:#0550ae}
        \\.tok-builtin{color:#8250df}
        \\.insp-msg{padding:16px;font-family:Helvetica,Arial,sans-serif;font-size:12.5px}
        \\.insp-error{padding:16px;font-family:Helvetica,Arial,sans-serif;font-size:12.5px;color:var(--red);display:flex;align-items:center;gap:10px}
        \\.ref-heading{margin:12px 14px 6px;font-size:11px;text-transform:uppercase;letter-spacing:.05em;color:var(--muted);font-family:Helvetica,Arial,sans-serif}
        \\.ref-item{margin:0 14px 8px;padding:7px 9px;border:1px solid var(--line);border-radius:7px;background:#fafbfc;font-family:Helvetica,Arial,sans-serif}
        \\.ref-item-top{display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin-bottom:4px}
        \\.ref-link{border:0;background:transparent;color:var(--accent);cursor:pointer;padding:0;font-weight:600;text-decoration:underline dotted}
        \\.ref-res{font-size:11px}
        \\.insp-footer{display:flex;align-items:center;justify-content:space-between;padding:7px 14px;border-top:1px solid var(--line);background:#fafbfc}
        \\.tree-row .node[data-inspect-fn]{cursor:pointer}
        \\.tree-row .node[data-inspect-fn]:hover{border-color:var(--accent);box-shadow:0 0 0 1px var(--accent)}
        \\.tree-row .arrow[data-inspect-edge-caller]{cursor:pointer;padding:0 3px;border-radius:4px}
        \\.tree-row .arrow[data-inspect-edge-caller]:hover{background:#f3e8fd;color:var(--accent)}
        \\.ws-left-sub{display:none;flex:1 1 auto;min-height:0;overflow:auto;flex-direction:column}
        \\.ws-left-sub.active{display:flex}
        \\.files-ws{display:grid;grid-template-columns:280px minmax(0,1fr);gap:14px;align-items:start}
        \\.files-sidebar{position:sticky;top:12px;max-height:calc(100vh - 24px);display:flex;flex-direction:column;border:1px solid var(--line);border-radius:10px;background:#fbfcfd;overflow:hidden}
        \\.files-sidebar-tools{display:flex;flex-direction:column;gap:6px;padding:8px 10px;border-bottom:1px solid var(--line);background:#fff}
        \\.files-sidebar-tools input[type=search]{width:100%;min-width:0;padding:5px 8px;font-size:12px}
        \\.files-sidebar-row{display:flex;align-items:center;gap:6px}
        \\.files-sidebar-row select{flex:1 1 auto;border:1px solid var(--line);border-radius:6px;padding:4px 6px;font-size:11.5px;background:#fff;color:var(--fg)}
        \\.files-viewed-stat{font-size:11px;color:var(--muted);white-space:nowrap}
        \\.files-tree{flex:1 1 auto;overflow:auto;padding:6px 6px 10px;font-size:12px}
        \\.ft-dir{margin:0}
        \\.ft-dir-head{display:flex;align-items:center;gap:5px;padding:3px 6px;border-radius:5px;cursor:pointer;color:var(--muted);font-size:11.5px;list-style:none;user-select:none}
        \\.ft-dir-head::-webkit-details-marker{display:none}
        \\.ft-dir-head:hover{background:#eef2f7;color:var(--fg)}
        \\.ft-dir-head::before{content:"▾";font-size:10px;width:10px;display:inline-block;text-align:center}
        \\.ft-dir:not([open])>.ft-dir-head::before{content:"▸"}
        \\.ft-children{padding-left:12px}
        \\.ft-file{display:flex;align-items:center;gap:5px;width:100%;text-align:left;border:1px solid transparent;background:transparent;padding:4px 6px;border-radius:6px;cursor:pointer;font-size:12px;color:var(--fg)}
        \\.ft-file:hover{background:#eef2f7}
        \\.ft-file.active{background:#f3e8fd;border-color:#d8c2f5}
        \\.ft-file.viewed .ft-name{opacity:.58}
        \\.ft-name{flex:1 1 auto;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        \\.ft-stat{font-size:10.5px;display:inline-flex;gap:3px;flex-shrink:0}
        \\.ft-stat .add{color:#1a7f37}
        \\.ft-stat .del{color:#cf222e}
        \\.ft-check{font-size:11px;color:var(--green);width:12px;text-align:center;flex-shrink:0}
        \\.files-main{min-width:0}
        \\.files-toolbar{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin:0 0 10px;padding:7px 12px;border:1px solid var(--line);border-radius:9px;background:var(--panel);font-size:12px}
        \\.files-toolbar-actions{margin-left:auto;display:flex;gap:6px}
        \\.files-stack{display:flex;flex-direction:column;gap:12px}
        \\.file-card{border:1px solid var(--line);border-radius:10px;background:#fff;overflow:clip}
        \\.file-card-head{position:sticky;top:0;z-index:2;display:flex;align-items:center;gap:8px;padding:7px 12px;background:#f6f8fa;border-bottom:1px solid var(--line);font-size:12px}
        \\.file-card.collapsed .file-card-head{border-bottom-color:transparent}
        \\.file-toggle{border:0;background:transparent;cursor:pointer;padding:2px 4px;font-size:12px;color:var(--muted);line-height:1}
        \\.file-toggle:hover{color:var(--fg)}
        \\.file-path{font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        \\.file-diffstat{display:inline-flex;align-items:center;gap:5px;font-size:11.5px;font-weight:600;flex-shrink:0}
        \\.file-diffstat .add{color:#1a7f37}
        \\.file-diffstat .del{color:#cf222e}
        \\.file-viewed-label{margin-left:auto;display:inline-flex;align-items:center;gap:5px;cursor:pointer;font-size:11.5px;color:var(--muted);user-select:none;padding:2px 7px;border:1px solid var(--line);border-radius:6px;background:#fff;flex-shrink:0}
        \\.file-viewed-label.viewed{background:#f0fff4;border-color:#2da44e;color:#116329;font-weight:600}
        \\.file-viewed-label input{margin:0;cursor:pointer}
        \\.file-card-body{overflow-x:auto;background:#fff;font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}
        \\.file-card.collapsed .file-card-body{display:none}
        \\.file-card-msg{padding:14px 16px;font-family:Helvetica,Arial,sans-serif;font-size:12px;color:var(--muted)}
        \\.diff-expand{display:flex;align-items:center;justify-content:flex-start;padding:4px 0;background:#f6f8fa;border-top:1px solid #d0d7de;border-bottom:1px solid #d0d7de;color:#57606a;font:11px/1.4 Helvetica,Arial,sans-serif;white-space:normal}
        \\.diff-expand-inner{position:sticky;left:0;display:inline-flex;align-items:center;gap:10px;padding:0 14px}
        \\.diff-expand-btn{display:inline-flex;align-items:center;gap:4px;border:0;background:transparent;color:#0969da;cursor:pointer;font-family:inherit;font-size:11px;font-weight:600;padding:2px 6px;border-radius:4px}
        \\.diff-expand-btn:hover{background:#ddf4ff}
        \\.diff-expand-chev{font-size:10px;line-height:1;display:inline-block}
        \\.diff-expand-count{color:#57606a;font-size:11px}
        \\.diff-expand-all{border:0;background:transparent;color:#57606a;cursor:pointer;font-family:inherit;font-size:11px;padding:2px 6px;border-radius:4px;text-decoration:underline dotted}
        \\.diff-expand-all:hover{background:#eaeef2;color:#24292f}
        \\@media(max-width:960px){.ws-split{grid-template-columns:1fr;height:auto}.ws-divider{display:none}.ws-left{max-height:42vh}.ws-right{min-height:480px}.files-ws{grid-template-columns:1fr}.files-sidebar{position:static;max-height:36vh}}
    );
    try w.writeAll("</style></head><body");
    if (diff_opt != null) try w.writeAll(" class=\"diff-mode\"");
    try w.writeAll(">\n<header>\n<p class=\"eyebrow\">zigdepends</p>\n<h1>");
    try htmlEscape(w, model_ptr.title);
    try w.writeAll("</h1>\n<p class=\"root\">");
    try htmlEscape(w, model_ptr.root);
    try w.writeAll("</p>\n</header>\n<main>\n");

    const trimmed_diff = if (diff_opt) |d| !d.full_report else false;
    var source_files: usize = 0;
    var generated_files: usize = 0;
    for (model_ptr.files.items) |file| {
        if (file.generated) generated_files += 1 else source_files += 1;
    }
    if (!trimmed_diff) {
        // Cards.
        try w.writeAll("<div class=\"cards\">\n");
        try card(w, "Source files", source_files, false, false);
        try card(w, "Generated", generated_files, false, false);
        try card(w, "Functions", model_ptr.fns.items.len, false, false);
        try card(w, "Function LOC", total_loc, false, false);
        try w.writeAll("<div class=\"card");
        if (model_ptr.import_cycles.items.len > 0) try w.writeAll(" hot");
        try w.writeAll("\"><b>");
        try w.print("{d}</b><span>{s}</span></div>\n", .{
            model_ptr.import_cycles.items.len,
            if (model_ptr.import_cycles.items.len == 1) "import cycle" else "import cycles",
        });
        try w.writeAll("<div class=\"card");
        if (model_ptr.module_cycles.items.len > 0) try w.writeAll(" warn");
        try w.writeAll("\"><b>");
        try w.print("{d}</b><span>{s}</span></div>\n", .{
            model_ptr.module_cycles.items.len,
            if (model_ptr.module_cycles.items.len == 1) "module cycle" else "module cycles",
        });
        try w.writeAll("<div class=\"card");
        if (model_ptr.call_cycles.items.len > 0) try w.writeAll(" warn");
        try w.writeAll("\"><b>");
        try w.print("{d}</b><span>{s}</span></div>\n", .{
            model_ptr.call_cycles.items.len,
            if (model_ptr.call_cycles.items.len == 1) "recursion group" else "recursion groups",
        });
        try w.writeAll("<div class=\"card warn\"><b>");
        try w.print("{d:.1}h", .{hours});
        try w.writeAll("</b><span>debt · ");
        try w.print("{d:.1}", .{days});
        try w.writeAll(" dev-days</span></div>\n");
        try card(w, "Unresolved calls", model_ptr.unresolved_calls, false, false);
        try w.writeAll("</div>\n");
    }

    if (diff_opt) |d| {
        try writeDiffSection(w, model_ptr, d, imports_rendered, graph_chunk_rel != null);
    }

    if (!trimmed_diff) {
        // Capabilities.
        if (model_ptr.config.track_capabilities) {
            var direct_alloc: u32 = 0;
            var direct_io: u32 = 0;
            var inherited_caps: u32 = 0;
            var pure: u32 = 0;
            var hidden: u32 = 0;
            var debug_prints: u32 = 0;
            for (model_ptr.fns.items) |f| {
                if (f.sig_allocator or f.direct_allocator) direct_alloc += 1;
                if (f.sig_io or f.direct_io) direct_io += 1;
                if (f.inherited_allocator or f.inherited_io) inherited_caps += 1;
                if (!f.needs_allocator and !f.needs_io) pure += 1;
                if ((f.needs_allocator and f.alloc_source == .inherited) or
                    (f.needs_io and f.io_source == .inherited)) hidden += 1;
                if (f.debug_io) debug_prints += 1;
            }

            try w.writeAll("<section><h2>Capabilities</h2>\n");
            try w.writeAll("<p class=\"muted\">Direct requirements come from signatures and allocator/Io calls; inherited requirements are propagated through the call graph (callee → caller). Debug prints are tracked separately and only count as Io with <code>--debug-io</code>.</p>\n");
            try w.writeAll("<div class=\"cards\">\n");
            try card(w, "Direct allocator", direct_alloc, false, false);
            try card(w, "Direct Io", direct_io, false, false);
            try card(w, "Inherited", inherited_caps, false, false);
            try card(w, "Pure", pure, false, false);
            try card(w, "Unattributed", hidden, false, true);
            try card(w, "Debug prints", debug_prints, false, false);
            try w.writeAll("</div>\n");

            try w.writeAll("<div class=\"cols\"><div><h3>Entry points</h3>\n");
            if (model_ptr.chains.items.len == 0) {
                try w.writeAll("<p class=\"muted\">No entry points detected.</p>\n");
            } else {
                for (model_ptr.chains.items) |chain| {
                    const f = model_ptr.fns.items[chain.root];
                    try w.writeAll("<div class=\"chain\"><span class=\"node mono\">");
                    try htmlEscape(w, model_ptr.fileLabel(f.file));
                    try w.writeAll(" / ");
                    try htmlEscape(w, f.name);
                    try w.writeAll("</span>");
                    try capabilityPills(w, f);
                    try w.writeAll("</div>\n");
                }
            }
            try w.writeAll("</div><div><h3>Unattributed requirements</h3>\n");
            if (hidden == 0) {
                try w.writeAll("<p class=\"muted\">None. Every inherited requirement has a visible parameter, field, or local source.</p>\n");
            } else {
                try w.writeAll("<p class=\"muted\">Needs allocator/Io through calls, but the source is not a direct parameter, known field, or local. This is an analysis gap, not a Zig runtime feature — check context structs, nested fields, generics, and external types.</p>\n");
                var hidden_shown: u32 = 0;
                for (model_ptr.fns.items, 0..) |f, idx| {
                    if (hidden_shown >= 40) break;
                    const alloc_hidden = f.needs_allocator and f.alloc_source == .inherited;
                    const io_hidden = f.needs_io and f.io_source == .inherited;
                    if (!alloc_hidden and !io_hidden) continue;
                    hidden_shown += 1;
                    try w.writeAll("<div class=\"chain\"><span class=\"mono\">");
                    try htmlEscape(w, f.name);
                    try w.writeAll("</span><span class=\"muted mono\">");
                    try htmlEscape(w, model_ptr.fileLabel(f.file));
                    try w.writeAll("</span>");
                    if (alloc_hidden) try w.writeAll("<span class=\"pill blue\">alloc*</span>");
                    if (io_hidden) try w.writeAll("<span class=\"pill orange\">io*</span>");
                    try w.writeAll("</div>\n");
                    _ = idx;
                }
            }
            try w.writeAll("</div></div>\n");

            // Capability table, highest debt first.
            try w.writeAll("<h3>Functions with requirements</h3>\n<div class=\"table-wrap\"><table><thead><tr><th>Function</th><th>Location</th><th>Allocator</th><th>Io</th><th>Source</th></tr></thead><tbody>\n");
            var cap_order = try model_ptr.gpa.alloc(u32, model_ptr.fns.items.len);
            for (0..cap_order.len) |idx| cap_order[idx] = @intCast(idx);
            mem.sort(u32, cap_order, model_ptr, lessDebt);
            var cap_shown: usize = 0;
            for (cap_order) |fn_idx| {
                const f = model_ptr.fns.items[fn_idx];
                if (!f.needs_allocator and !f.needs_io) continue;
                if (cap_shown >= 250) break;
                cap_shown += 1;
                try w.writeAll("<tr><td class=\"mono\">");
                try htmlEscape(w, f.name);
                try w.writeAll("</td><td class=\"mono muted\">");
                try htmlEscape(w, model_ptr.fileLabel(f.file));
                try w.writeAll("</td><td>");
                try capabilityCell(w, f, true);
                try w.writeAll("</td><td>");
                try capabilityCell(w, f, false);
                try w.writeAll("</td><td class=\"muted\">");
                var wrote_source = false;
                if (f.needs_allocator) {
                    try htmlEscape(w, sourceLabel(f.alloc_source));
                    wrote_source = true;
                }
                if (f.needs_io) {
                    if (wrote_source) try w.writeAll(" / ");
                    try htmlEscape(w, sourceLabel(f.io_source));
                    wrote_source = true;
                }
                if (!wrote_source) try w.writeAll("<span class=\"muted\">—</span>");
                try w.writeAll("</td></tr>\n");
            }
            if (cap_shown == 0) try w.writeAll("<tr><td colspan=\"5\" class=\"muted\">No functions require allocator or Io.</td></tr>\n");
            try w.writeAll("</tbody></table></div></section>\n");
        }

        if (model_ptr.config.track_fields) {
            var allocator_types: u32 = 0;
            var io_types: u32 = 0;
            var pointer_types: u32 = 0;
            var no_deinit: u32 = 0;
            var visible_types: usize = 0;
            var visible_fields: usize = 0;
            var visible_accesses: usize = 0;
            for (model_ptr.field_accesses.items) |access| {
                if (!model_ptr.types.items[access.type_id].isTestOnly()) visible_accesses += 1;
            }
            for (model_ptr.types.items) |t| {
                if (t.isTestOnly()) continue;
                visible_types += 1;
                visible_fields += t.fields.items.len;
                var has_alloc_field = false;
                var has_io_field = false;
                var has_pointer = false;
                for (t.fields.items) |field_id| {
                    const field = model_ptr.fields.items[field_id];
                    if (field.is_allocator) has_alloc_field = true;
                    if (field.is_io) has_io_field = true;
                    if (field.is_pointer or field.is_slice) has_pointer = true;
                }
                if (has_alloc_field) allocator_types += 1;
                if (has_io_field) io_types += 1;
                if (has_pointer) pointer_types += 1;
                if ((has_alloc_field or has_io_field) and !t.has_deinit) no_deinit += 1;
            }

            try w.writeAll("<section><h2>Object ownership &amp; field access</h2>\n");
            try w.writeAll("<p class=\"muted\">Field access is resolved through <code>self</code>, typed parameters/locals, and nested fields. Ownership markers are signals, not verification: allocator/Io fields, pointer/slice fields, and init/deinit candidates.</p>\n");
            try w.writeAll("<div class=\"cards\">\n");
            try card(w, "Types", visible_types, false, false);
            try card(w, "Fields", visible_fields, false, false);
            try card(w, "Field accesses", visible_accesses, false, false);
            try card(w, "Allocator types", allocator_types, false, false);
            try card(w, "Io types", io_types, false, false);
            try card(w, "No deinit", no_deinit, false, true);
            try w.writeAll("</div>\n");

            // Ownership signals.
            if (no_deinit > 0) {
                try w.writeAll("<h3>Ownership signals</h3><p class=\"muted\">Types with an allocator/Io field but no detected <code>deinit</code>/<code>destroy</code>/<code>free</code> method.</p><div class=\"chain\">\n");
                var shown_signals: u32 = 0;
                for (model_ptr.types.items) |t| {
                    if (t.isTestOnly()) continue;
                    if (shown_signals >= 30) break;
                    var has_alloc_field = false;
                    var has_io_field = false;
                    for (t.fields.items) |field_id| {
                        const field = model_ptr.fields.items[field_id];
                        if (field.is_allocator) has_alloc_field = true;
                        if (field.is_io) has_io_field = true;
                    }
                    if (!(has_alloc_field or has_io_field) or t.has_deinit) continue;
                    shown_signals += 1;
                    try w.writeAll("<span class=\"node mono\">");
                    try htmlEscape(w, t.name);
                    try w.writeAll(" <span class=\"muted\">");
                    try htmlEscape(w, model_ptr.fileLabel(t.file));
                    try w.writeAll("</span></span>");
                }
                try w.writeAll("</div>\n");
            }

            // Type table.
            try w.writeAll("<h3>Types</h3><div class=\"table-wrap\"><table><thead><tr><th>Type</th><th>Location</th><th data-sort=\"num\">Fields</th><th data-sort=\"num\">Reads</th><th data-sort=\"num\">Writes</th><th>Lifecycle</th></tr></thead><tbody>\n");
            for (model_ptr.types.items) |t| {
                if (t.isTestOnly()) continue;
                var reads: u32 = 0;
                var writes: u32 = 0;
                var has_alloc_field = false;
                var has_io_field = false;
                var has_pointer = false;
                for (t.fields.items) |field_id| {
                    const field = model_ptr.fields.items[field_id];
                    reads += field.reads;
                    writes += field.writes;
                    if (field.is_allocator) has_alloc_field = true;
                    if (field.is_io) has_io_field = true;
                    if (field.is_pointer or field.is_slice) has_pointer = true;
                }
                try w.writeAll("<tr><td class=\"mono\">");
                try htmlEscape(w, t.name);
                try w.writeAll("</td><td class=\"mono muted\">");
                try htmlEscape(w, model_ptr.fileLabel(t.file));
                try w.print("</td><td>{d}</td><td>{d}</td><td>{d}</td><td>", .{ t.fields.items.len, reads, writes });
                if (t.has_init) try w.writeAll("<span class=\"pill green\">init</span>");
                if (t.has_deinit) try w.writeAll("<span class=\"pill purple\">deinit</span>");
                if (has_alloc_field) try w.writeAll("<span class=\"pill blue\">alloc field</span>");
                if (has_io_field) try w.writeAll("<span class=\"pill orange\">io field</span>");
                if (has_pointer) try w.writeAll("<span class=\"pill\">pointer/slice</span>");
                try w.writeAll("</td></tr>\n");
            }
            try w.writeAll("</tbody></table></div>\n");

            // Top fields.
            var field_order = try model_ptr.gpa.alloc(u32, model_ptr.fields.items.len);
            for (0..field_order.len) |i| field_order[i] = @intCast(i);
            mem.sort(u32, field_order, model_ptr, lessFieldActivity);
            try w.writeAll("<h3>Most accessed fields</h3><div class=\"table-wrap\"><table><thead><tr><th>Field</th><th>Type</th><th data-sort=\"num\">Reads</th><th data-sort=\"num\">Writes</th><th>Shape</th></tr></thead><tbody>\n");
            var field_shown: usize = 0;
            for (field_order) |field_id| {
                const field = model_ptr.fields.items[field_id];
                if (model_ptr.files.items[field.file].type_names.get(field.container)) |tid| {
                    if (model_ptr.types.items[tid].isTestOnly()) continue;
                }
                if (field.reads + field.writes == 0) break;
                if (field_shown >= 100) break;
                field_shown += 1;
                try w.writeAll("<tr><td class=\"mono\">");
                try htmlEscape(w, field.name);
                try w.writeAll("</td><td class=\"mono muted\">");
                try htmlEscape(w, field.container);
                try w.print("</td><td>{d}</td><td>{d}</td><td>", .{ field.reads, field.writes });
                if (field.is_allocator) try w.writeAll("<span class=\"pill blue\">allocator</span>");
                if (field.is_io) try w.writeAll("<span class=\"pill orange\">io</span>");
                if (field.is_pointer) try w.writeAll("<span class=\"pill\">pointer</span>");
                if (field.is_slice) try w.writeAll("<span class=\"pill\">slice</span>");
                try w.writeAll("</td></tr>\n");
            }
            if (field_shown == 0) try w.writeAll("<tr><td colspan=\"5\" class=\"muted\">No resolved field accesses.</td></tr>\n");
            try w.writeAll("</tbody></table></div>\n");

            try w.writeAll("<h3>Field access graph</h3><p class=\"graph-links\"><a href=\"fields.svg\">fields.svg</a><a href=\"fields.dot\">fields.dot</a></p>\n<p class=\"muted\">Blue = read, red = write, purple = read+write. Types with allocator/Io fields are green.</p>\n");
            try writeGraphBlock(w, io, fields_svg, fields_rendered);
            try w.writeAll("</section>\n");
        }

        // Debt table.
        try w.writeAll("<section><h2>Technical debt</h2>\n");
        try w.print("<p class=\"muted\">Findings estimate: {d} minutes total — {d} zlint, {d} project. Assumes 6 productive hours per dev-day.</p>\n", .{
            model_ptr.total_debt,
            model_ptr.zlint_debt,
            model_ptr.project_debt,
        });
        try w.writeAll("<div class=\"toolbar\"><input type=\"search\" id=\"debt-filter\" placeholder=\"filter functions…\"><span class=\"muted\">Click a header to sort. Showing up to 250 highest-debt functions.</span></div>\n");
        try w.writeAll("<div class=\"table-wrap\"><table id=\"debt-table\"><thead><tr><th data-sort=\"num\">Score</th><th>Function</th><th>Location</th><th data-sort=\"num\">LOC</th><th data-sort=\"num\">Cx</th><th data-sort=\"num\">Nest</th><th data-sort=\"num\">Params</th><th>Flags</th></tr></thead><tbody>\n");

        var order = try model_ptr.gpa.alloc(u32, model_ptr.fns.items.len);
        for (0..order.len) |i| order[i] = @intCast(i);
        mem.sort(u32, order, model_ptr, lessDebt);
        var shown: usize = 0;
        for (order) |fn_idx| {
            const f = model_ptr.fns.items[fn_idx];
            if (f.debt_min < s.min_debt) continue;
            if (f.debt_min == 0 and shown >= 40) break;
            if (shown >= 250) break;
            shown += 1;
            try w.writeAll("<tr><td class=\"score");
            if (f.debt_min >= 120) try w.writeAll(" red") else if (f.debt_min >= 60) try w.writeAll(" orange");
            try w.print("\">{d}</td><td class=\"mono\">", .{f.debt_min});
            try htmlEscape(w, f.name);
            try w.writeAll("</td><td class=\"mono muted\">");
            try htmlEscape(w, model_ptr.fileLabel(f.file));
            try w.print("</td><td>{d}</td><td>{d}</td><td>{d}</td><td>{d}</td><td>", .{
                f.loc,
                f.complexity,
                f.nesting,
                f.params,
            });
            if (f.in_call_cycle) try w.writeAll("<span class=\"pill red\">call cycle</span>");
            if (model_ptr.config.track_capabilities) try capabilityPills(w, f);
            if (f.is_pub) try w.writeAll("<span class=\"pill purple\">pub</span>");
            try w.writeAll("</td></tr>\n");
        }
        if (shown == 0) try w.writeAll("<tr><td colspan=\"8\" class=\"muted\">No debt above the current threshold.</td></tr>\n");
        try w.writeAll("</tbody></table></div></section>\n");

        try writeFindings(model_ptr, w);

        // Cycles.
        try w.writeAll("<section><h2>Circular references</h2>\n<p class=\"muted\">Import cycles usually indicate architectural coupling. Module cycles aggregate imports between top-level facades and are advisory debt, not a hard gate. Call cycles are recursion; self-recursion is normal, mutual recursion is worth reviewing.</p>\n<div class=\"cols\"><div><h3>Import cycles</h3>\n");
        if (model_ptr.import_cycles.items.len == 0) {
            try w.writeAll("<p class=\"muted\">None found.</p>\n");
        } else {
            for (model_ptr.import_cycles.items, 0..) |cycle, i| {
                try w.writeAll("<div class=\"cycle import\"><strong>Import cycle ");
                try w.print("{d}</strong> <span class=\"muted\">({d} {s})</span><br>", .{ i + 1, cycle.nodes.len, plural(cycle.nodes.len, "file", "files") });
                for (cycle.nodes, 0..) |file_idx, j| {
                    if (j != 0) try w.writeAll(", ");
                    try w.writeAll("<span class=\"mono\">");
                    try htmlEscape(w, model_ptr.fileLabel(file_idx));
                    try w.writeAll("</span>");
                }
                try w.writeAll("</div>\n");
            }
        }
        try w.writeAll("<h3>Module cycles</h3>\n");
        if (model_ptr.module_cycles.items.len == 0) {
            try w.writeAll("<p class=\"muted\">None found.</p>\n");
        } else {
            for (model_ptr.module_cycles.items, 0..) |cycle, i| {
                try w.writeAll("<div class=\"cycle import\"><strong>Module cycle ");
                try w.print("{d}</strong> <span class=\"muted\">({d} {s})</span><br>", .{ i + 1, cycle.modules.len, plural(cycle.modules.len, "module", "modules") });
                for (cycle.modules, 0..) |module_path, j| {
                    if (j != 0) try w.writeAll(", ");
                    try w.writeAll("<span class=\"mono\">");
                    try htmlEscape(w, module_path);
                    try w.writeAll("</span>");
                }
                try w.writeAll(" <span class=\"muted mono\">");
                try htmlEscape(w, cycle.path);
                try w.writeAll("</span></div>\n");
            }
        }
        try w.writeAll("</div><div><h3>Call cycles</h3>\n");
        if (model_ptr.call_cycles.items.len == 0) {
            try w.writeAll("<p class=\"muted\">None found.</p>\n");
        } else {
            for (model_ptr.call_cycles.items, 0..) |cycle, i| {
                try w.writeAll("<div class=\"cycle\"><strong>");
                if (cycle.nodes.len == 1) {
                    try w.writeAll("Self-recursion");
                } else {
                    try w.writeAll("Mutual recursion");
                }
                try w.writeAll(" ");
                try w.print("{d}</strong> <span class=\"muted\">({d} {s})</span><br>", .{ i + 1, cycle.nodes.len, plural(cycle.nodes.len, "function", "functions") });
                for (cycle.nodes, 0..) |fn_idx, j| {
                    const f = model_ptr.fns.items[fn_idx];
                    if (j != 0) try w.writeAll(", ");
                    try w.writeAll("<span class=\"mono\">");
                    try htmlEscape(w, f.name);
                    try w.writeAll("</span> <span class=\"muted mono\">");
                    try htmlEscape(w, model_ptr.fileLabel(f.file));
                    try w.writeAll("</span>");
                }
                try w.writeAll("</div>\n");
            }
        }
        try w.writeAll("</div></div></section>\n");

        // Chains.
        try w.writeAll("<section><h2>Call stacks</h2>\n");
        if (model_ptr.chains.items.len == 0) {
            try w.writeAll("<p class=\"muted\">No entry points found (looked for <code>main</code>, then pub functions with no callers).</p>\n");
        } else {
            try w.writeAll("<p class=\"muted\">Longest simple call chains from entry points. Static resolution only; dynamic calls are omitted.</p>\n");
            for (model_ptr.chains.items) |chain| {
                const root = model_ptr.fns.items[chain.root];
                try w.writeAll("<div class=\"chain\"><span class=\"pill purple\">");
                try htmlEscape(w, model_ptr.fileLabel(root.file));
                try w.writeAll("</span>");
                for (chain.nodes, 0..) |fn_idx, i| {
                    if (i != 0) try w.writeAll("<span class=\"arrow\">→</span>");
                    const f = model_ptr.fns.items[fn_idx];
                    try w.writeAll("<span class=\"node mono\" title=\"");
                    try htmlEscape(w, model_ptr.fileLabel(f.file));
                    try w.writeAll("\">");
                    try htmlEscape(w, f.name);
                    try w.writeAll("</span>");
                }
                try w.print("<span class=\"muted\">({d} calls deep)</span></div>\n", .{chain.nodes.len - 1});
            }
        }
        try w.writeAll("</section>\n");
    }

    // Graphs (in diff mode, the dependency graph lives inside the workspace Dependencies tab).
    if (diff_opt == null) {
        try writeDependencyGraphSection(w, model_ptr, imports_rendered, diff_opt, false);
    }
    if (!trimmed_diff) {
        try w.writeAll("<section><h2>Call graph</h2>\n<p class=\"graph-links\"><a href=\"calls.svg\">calls.svg</a><a href=\"calls.dot\">calls.dot</a></p>\n<p class=\"muted\">Top functions by debt, plus every recursion and call-stack node. Red = recursion, amber = high debt.</p>\n");
        try writeGraphBlock(w, io, calls_svg, calls_rendered);
        try w.writeAll("</section>\n");

        // Files.
        try w.writeAll("<section><h2>Files</h2>\n<table><thead><tr><th>File</th><th data-sort=\"num\">Functions</th><th data-sort=\"num\">Debt</th><th data-sort=\"num\">Imports</th></tr></thead><tbody>\n");
        var file_order = try model_ptr.gpa.alloc(u32, model_ptr.files.items.len);
        for (0..file_order.len) |i| file_order[i] = @intCast(i);
        mem.sort(u32, file_order, model_ptr, lessFileDebt);
        for (file_order) |file_idx| {
            const file = model_ptr.files.items[file_idx];
            if (file.generated and !model_ptr.config.include_generated_metrics) continue;
            try w.writeAll("<tr><td class=\"mono\">");
            try htmlEscape(w, model_ptr.fileLabel(file_idx));
            if (file.generated) try w.writeAll(" <span class=\"pill\">generated</span>");
            try w.print("</td><td>{d}</td><td>{d}</td><td>{d}</td></tr>\n", .{
                file.fns.items.len,
                file.debt_min,
                file.imports.items.len,
            });
        }
        try w.writeAll("</tbody></table></section>\n");

        // Generated / excluded files.
        try w.writeAll("<section><h2>Generated and excluded files</h2>\n");
        if (generated_files == 0 and model_ptr.excluded_files.items.len == 0) {
            try w.writeAll("<p class=\"muted\">None.</p>\n");
        } else {
            if (model_ptr.config.include_generated_metrics) {
                try w.writeAll("<p class=\"muted\">Generated files are marked, but their function bodies are included because generated analysis is enabled.</p>\n");
            } else {
                try w.writeAll("<p class=\"muted\">Generated files contribute imports but are excluded from function, debt, capability, and field-access metrics. Use <code>--include-generated</code> to analyze their bodies.</p>\n");
            }
            try w.writeAll("<table><thead><tr><th>File</th><th>Status</th><th>Reason</th></tr></thead><tbody>\n");
            for (model_ptr.files.items, 0..) |file, file_idx| {
                if (!file.generated) continue;
                try w.writeAll("<tr><td class=\"mono\">");
                try htmlEscape(w, model_ptr.fileLabel(@intCast(file_idx)));
                try w.writeAll("</td><td>");
                if (model_ptr.config.include_generated_metrics) {
                    try w.writeAll("<span class=\"pill purple\">analyzed</span>");
                } else {
                    try w.writeAll("<span class=\"pill\">boundary</span>");
                }
                try w.writeAll("</td><td class=\"muted\">");
                try htmlEscape(w, file.generated_reason orelse "generated");
                try w.writeAll("</td></tr>\n");
            }
            for (model_ptr.excluded_files.items) |skipped| {
                try w.writeAll("<tr><td class=\"mono\">");
                try htmlEscape(w, skipped.path);
                try w.writeAll("</td><td><span class=\"pill orange\">excluded</span></td><td class=\"muted\">");
                try htmlEscape(w, skipped.reason);
                try w.writeAll("</td></tr>\n");
            }
            try w.writeAll("</tbody></table>\n");
        }
        try w.writeAll("</section>\n");

        // Unresolved.
        try w.writeAll("<section><h2>Resolution limits</h2>\n<div class=\"cols\"><div><h3>Unresolved module imports</h3>\n");
        if (model_ptr.module_imports.items.len == 0) {
            try w.writeAll("<p class=\"muted\">None. All imports are relative files or std/builtin.</p>\n");
        } else {
            try w.writeAll("<p class=\"muted\">Module names require build.zig mapping; they are treated as external boundaries.</p><table><thead><tr><th>Module</th><th>File</th></tr></thead><tbody>\n");
            for (model_ptr.module_imports.items) |mi| {
                try w.writeAll("<tr><td class=\"mono\">");
                try htmlEscape(w, mi.raw);
                try w.writeAll("</td><td class=\"mono muted\">");
                try htmlEscape(w, model_ptr.fileLabel(mi.file));
                try w.writeAll("</td></tr>\n");
            }
            try w.writeAll("</tbody></table>\n");
        }
        try w.writeAll("</div><div><h3>Calls</h3>\n<p class=\"muted\">Resolved ");
        try w.print("{d}", .{model_ptr.resolved_calls});
        try w.writeAll(", unresolved internal ");
        try w.print("{d}", .{model_ptr.unresolved_calls});
        try w.writeAll(", external ");
        try w.print("{d}", .{model_ptr.external_calls});
        try w.writeAll(", ambiguous global names ");
        try w.print("{d}</p>\n", .{model_ptr.ambiguous_names});
        try w.writeAll("<p class=\"muted\">Comptime dispatch, function pointers, and calls through interface-like values are expected to remain unresolved.</p>\n");
        try w.writeAll("</div></div></section>\n");
    }

    try w.writeAll("</main>\n<footer>Generated by zigdepends. Debt is computed from zlint and project findings. Weights are configurable, not measurements.</footer>\n");

    try w.writeAll(
        \\<script>
        \\const table=document.getElementById('debt-table');
        \\document.getElementById('debt-filter')?.addEventListener('input',e=>{
        \\  const q=e.target.value.toLowerCase();
        \\  table.querySelectorAll('tbody tr').forEach(r=>{r.style.display=r.textContent.toLowerCase().includes(q)?'':'none'});
        \\});
        \\document.querySelectorAll('th[data-sort]').forEach(th=>{
        \\  th.addEventListener('click',()=>{
        \\    const t=th.closest('table'),tb=t.tBodies[0],rows=[...tb.rows];
        \\    const i=th.cellIndex,dir=th.dataset.dir==='asc'?-1:1;
        \\    th.dataset.dir=dir===1?'asc':'desc';
        \\    rows.sort((a,b)=>{
        \\      const av=a.cells[i]?.textContent.trim()||'',bv=b.cells[i]?.textContent.trim()||'';
        \\      return th.dataset.sort==='num'?(parseFloat(av)-parseFloat(bv))*dir:av.localeCompare(bv)*dir;
        \\    });
        \\    rows.forEach(r=>tb.appendChild(r));
        \\  });
        \\});
        \\function clamp(v,lo,hi){return Math.max(lo,Math.min(hi,v));}
        \\function graphViewBox(svg){
        \\  if(svg.viewBox&&svg.viewBox.baseVal&&svg.viewBox.baseVal.width>0){
        \\    const vb=svg.viewBox.baseVal;
        \\    return {x:vb.x,y:vb.y,w:vb.width,h:vb.height};
        \\  }
        \\  const w=parseFloat(svg.getAttribute('width')||'0');
        \\  const h=parseFloat(svg.getAttribute('height')||'0');
        \\  return w>0&&h>0?{x:0,y:0,w:w,h:h}:null;
        \\}
        \\function setGraphView(svg,v){svg.setAttribute('viewBox',v.x+' '+v.y+' '+v.w+' '+v.h);}
        \\function focusBox(svg,el){
        \\  const b=el.getBBox();
        \\  if(!b||b.width<=0||b.height<=0)return null;
        \\  const ctm=el.getCTM(),root=svg.getCTM();
        \\  if(!ctm||!root)return null;
        \\  const m=root.inverse().multiply(ctm);
        \\  const pts=[[b.x,b.y],[b.x+b.width,b.y],[b.x,b.y+b.height],[b.x+b.width,b.y+b.height]].map(p=>{
        \\    const q=svg.createSVGPoint();q.x=p[0];q.y=p[1];return q.matrixTransform(m);
        \\  });
        \\  let x1=Infinity,y1=Infinity,x2=-Infinity,y2=-Infinity;
        \\  pts.forEach(p=>{x1=Math.min(x1,p.x);y1=Math.min(y1,p.y);x2=Math.max(x2,p.x);y2=Math.max(y2,p.y);});
        \\  return {x:x1,y:y1,w:x2-x1,h:y2-y1};
        \\}
        \\function graphHit(svg,box,view,x,y){
        \\  const r=box.getBoundingClientRect();
        \\  const s=Math.min(r.width/view.w,r.height/view.h)||1;
        \\  const ox=(r.width-view.w*s)/2,oy=(r.height-view.h*s)/2;
        \\  const toClient=(px,py)=>({x:r.left+ox+(px-view.x)*s,y:r.top+oy+(py-view.y)*s});
        \\  let best=null,bestArea=Infinity;
        \\  svg.querySelectorAll('g.node, g.cluster').forEach(el=>{
        \\    const b=focusBox(svg,el);
        \\    if(!b||b.w<=0||b.h<=0)return;
        \\    const p1=toClient(b.x,b.y),p2=toClient(b.x+b.w,b.y+b.h);
        \\    if(x<p1.x||x>p2.x||y<p1.y||y>p2.y)return;
        \\    const area=b.w*b.h;
        \\    if(area<bestArea){best=el;bestArea=area;}
        \\  });
        \\  return best;
        \\}
        \\function initGraph(box){
        \\  const svg=box.querySelector('svg');
        \\  if(!svg)return;
        \\  const initial=graphViewBox(svg);
        \\  if(!initial)return;
        \\  svg.removeAttribute('width');
        \\  svg.removeAttribute('height');
        \\  let view=fitView();
        \\  const minW=Math.max(initial.w/50,0.01),maxW=initial.w*10;
        \\  function apply(){setGraphView(svg,view);}
        \\  function fitView(){
        \\    const r=box.getBoundingClientRect();
        \\    if(r.width<=0||r.height<=0)return {x:initial.x,y:initial.y,w:initial.w,h:initial.h};
        \\    const fitH=initial.w*r.height/r.width;
        \\    if(initial.h<=fitH)return {x:initial.x,y:initial.y,w:initial.w,h:initial.h};
        \\    return {x:initial.x,y:initial.y,w:initial.w,h:fitH};
        \\  }
        \\  function pointAt(e){
        \\    const r=box.getBoundingClientRect();
        \\    const s=Math.min(r.width/view.w,r.height/view.h)||1;
        \\    const ox=(r.width-view.w*s)/2,oy=(r.height-view.h*s)/2;
        \\    return {x:view.x+(e.clientX-r.left-ox)/s,y:view.y+(e.clientY-r.top-oy)/s};
        \\  }
        \\  function zoomAt(px,py,factor){
        \\    const nw=clamp(view.w*factor,minW,maxW);
        \\    const k=nw/view.w;
        \\    view.x=px-(px-view.x)*k;
        \\    view.y=py-(py-view.y)*k;
        \\    view.w=nw;
        \\    view.h*=k;
        \\    apply();
        \\  }
        \\  box.addEventListener('wheel',e=>{
        \\    e.preventDefault();
        \\    const p=pointAt(e);
        \\    zoomAt(p.x,p.y,e.deltaY<0?0.82:1.22);
        \\  },{passive:false});
        \\  let drag=null;
        \\  svg.addEventListener('pointerdown',e=>{
        \\    if(e.button!==0)return;
        \\    drag={sx:e.clientX,sy:e.clientY,x:view.x,y:view.y,moved:false,id:e.pointerId};
        \\  });
        \\  svg.addEventListener('pointermove',e=>{
        \\    if(!drag)return;
        \\    if(!drag.moved){
        \\      if(Math.abs(e.clientX-drag.sx)+Math.abs(e.clientY-drag.sy)<3)return;
        \\      drag.moved=true;
        \\      svg.setPointerCapture(drag.id);
        \\      box.classList.add('dragging');
        \\    }
        \\    const r=box.getBoundingClientRect();
        \\    const s=Math.min(r.width/view.w,r.height/view.h)||1;
        \\    view.x=drag.x-(e.clientX-drag.sx)/s;
        \\    view.y=drag.y-(e.clientY-drag.sy)/s;
        \\    apply();
        \\  });
        \\  function endDrag(){
        \\    if(!drag)return;
        \\    if(drag.moved){try{svg.releasePointerCapture(drag.id);}catch(_){}}
        \\    drag=null;
        \\    box.classList.remove('dragging');
        \\  }
        \\  svg.addEventListener('pointerup',endDrag);
        \\  svg.addEventListener('pointercancel',endDrag);
        \\  svg.addEventListener('dblclick',e=>{
        \\    let target=e.target.closest?e.target.closest('g.node, g.cluster'):null;
        \\    if(!target)target=graphHit(svg,box,view,e.clientX,e.clientY);
        \\    if(!target)return;
        \\    const part=focusBox(svg,target);
        \\    if(!part)return;
        \\    const pad=Math.max(part.w,part.h)*0.12;
        \\    view={x:part.x-pad,y:part.y-pad,w:part.w+pad*2,h:part.h+pad*2};
        \\    apply();
        \\    e.preventDefault();
        \\  });
        \\  const shell=box.parentElement;
        \\  if(shell){
        \\    shell.querySelectorAll('[data-graph-action]').forEach(btn=>{
        \\      btn.addEventListener('click',()=>{
        \\        const action=btn.getAttribute('data-graph-action');
        \\        if(action==='reset'){view=fitView();apply();return;}
        \\        zoomAt(view.x+view.w/2,view.y+view.h/2,action==='in'?0.72:1.38);
        \\      });
        \\    });
        \\  }
        \\  apply();
        \\}
        \\document.querySelectorAll('.graph[data-graph]').forEach(initGraph);
        \\document.querySelectorAll('[data-diff-tabs]').forEach(root=>{
        \\  const tabs=root.querySelectorAll('[data-diff-tab]');
        \\  const panels=root.querySelectorAll('[data-diff-panel]');
        \\  tabs.forEach(btn=>{
        \\    btn.addEventListener('click',()=>{
        \\      const id=btn.getAttribute('data-diff-tab');
        \\      tabs.forEach(b=>b.classList.toggle('active',b===btn));
        \\      panels.forEach(p=>p.classList.toggle('active',p.getAttribute('data-diff-panel')===id));
        \\    });
        \\  });
        \\});
        \\</script>
    );
    if (dependency_json.len > 0) {
        try w.writeAll("\n<script>window.dependencyGraphData = ");
        try writeScriptSafeJson(w, dependency_json);
        try w.writeAll(";\n</script>");
    }
    try w.writeAll("\n<script>\n");
    try w.writeAll(graph_view_js);
    try w.writeAll("\n</script>");
    if (diff_opt) |d| {
        if (single_file and chunk_plan.inline_chunks.count() > 0) {
            try w.writeAll("\n<script>window.__zdependsInlineChunks = {");
            var ic_it = chunk_plan.inline_chunks.iterator();
            var first_ic = true;
            while (ic_it.next()) |entry| {
                if (!first_ic) try w.writeByte(',');
                first_ic = false;
                try jsStringEscape(w, entry.key_ptr.*);
                try w.writeByte(':');
                try w.writeAll(entry.value_ptr.*);
            }
            try w.writeAll("};\n</script>");
        }
        try w.writeAll("\n<script>window.__zdependsDiff = ");
        try writeDiffPayload(w, model_ptr.gpa, model_ptr.title, d, chunk_plan, graph_chunk_rel, single_file);
        try w.writeAll(";\n</script>\n<script>\n");
        try w.writeAll(diff_inspector_js);
        try w.writeAll("\n</script>");
    }
    try w.writeAll("\n</body></html>\n");
}

fn capabilityPills(w: *std.Io.Writer, f: model.FnInfo) !void {
    if (f.needs_allocator) {
        const inherited = f.alloc_source == .inherited and !f.sig_allocator and !f.direct_allocator;
        try w.writeAll("<span class=\"pill blue\" title=\"allocator requirement\">");
        try w.writeAll(if (inherited) "alloc*" else "alloc");
        try w.writeAll("</span>");
    }
    if (f.needs_io) {
        const inherited = f.io_source == .inherited and !f.sig_io and !f.direct_io;
        try w.writeAll("<span class=\"pill orange\" title=\"Io requirement\">");
        try w.writeAll(if (inherited) "io*" else "io");
        try w.writeAll("</span>");
    }
    if (!f.needs_allocator and !f.needs_io) {
        try w.writeAll("<span class=\"pill green\">pure</span>");
    }
    if (f.debug_io) try w.writeAll("<span class=\"pill\">debug</span>");
}

fn capabilityCell(w: *std.Io.Writer, f: model.FnInfo, allocator: bool) !void {
    if (allocator) {
        if (f.sig_allocator or f.direct_allocator) {
            try w.writeAll(if (f.inherited_allocator) "direct + inherited" else "direct");
        } else if (f.needs_allocator) {
            try w.writeAll("inherited");
        } else {
            try w.writeAll("<span class=\"muted\">—</span>");
        }
    } else {
        if (f.sig_io or f.direct_io) {
            try w.writeAll(if (f.inherited_io) "direct + inherited" else "direct");
        } else if (f.needs_io) {
            try w.writeAll("inherited");
        } else {
            try w.writeAll("<span class=\"muted\">—</span>");
        }
    }
}

fn sourceLabel(source: model.CapSource) []const u8 {
    return switch (source) {
        .none => "none",
        .param => "param",
        .field => "field",
        .local => "local",
        .global => "global",
        .inherited => "inherited",
    };
}

fn card(w: *std.Io.Writer, label: []const u8, value: anytype, hot: bool, warn: bool) !void {
    try w.writeAll("<div class=\"card");
    if (hot) try w.writeAll(" hot");
    if (warn) try w.writeAll(" warn");
    try w.writeAll("\"><b>");
    try w.print("{d}", .{value});
    try w.writeAll("</b><span>");
    try htmlEscape(w, label);
    try w.writeAll("</span></div>\n");
}

const StackTrieNode = struct {
    id: []const u8 = "",
    file: []const u8,
    name: []const u8,
    parent: ?[]const u8 = null,
    line: u32,
    is_added_fn: bool,
    is_added_edge: bool,
    alloc: []const u8 = "",
    io: []const u8 = "",
    cap_changed: bool = false,
    stack_count: u32 = 0,
    added_weight: u32 = 0,
    children: std.ArrayList(u32) = .empty,
};

const StackTrie = struct {
    nodes: std.ArrayList(StackTrieNode) = .empty,
    roots: std.ArrayList(u32) = .empty,

    fn build(gpa: Gpa, stacks: []const diff.CallStackDiff) !StackTrie {
        var trie = StackTrie{};
        var child_map: std.StringHashMapUnmanaged(u32) = .empty;
        for (stacks) |stack| {
            if (stack.nodes.len == 0) continue;
            var parent_opt: ?u32 = null;
            for (stack.nodes) |sn| {
                const node_id = if (sn.id.len > 0) sn.id else try diff.fnCapKey(gpa, sn.file, sn.parent, sn.name);
                const key = if (parent_opt) |p|
                    try gpa.print("{d}:{s}", .{ p, node_id })
                else
                    try gpa.print("root:{s}", .{node_id});
                const gop = try child_map.getOrPut(gpa, key);
                const node_idx: u32 = if (gop.found_existing)
                    gop.value_ptr.*
                else blk: {
                    const idx: u32 = @intCast(trie.nodes.items.len);
                    try trie.nodes.append(gpa, .{
                        .id = node_id,
                        .file = sn.file,
                        .name = sn.name,
                        .parent = sn.parent,
                        .line = sn.line,
                        .is_added_fn = sn.is_added_fn,
                        .is_added_edge = sn.is_added_edge,
                        .alloc = sn.alloc,
                        .io = sn.io,
                        .cap_changed = sn.cap_changed,
                    });
                    gop.value_ptr.* = idx;
                    if (parent_opt) |p| {
                        try trie.nodes.items[p].children.append(gpa, idx);
                    } else {
                        try trie.roots.append(gpa, idx);
                    }
                    break :blk idx;
                };
                trie.nodes.items[node_idx].stack_count += 1;
                parent_opt = node_idx;
            }
        }
        for (trie.roots.items) |r| _ = computeWeight(&trie, r);
        sortTrieSlice(&trie, trie.roots.items);
        for (trie.nodes.items) |*n| sortTrieSlice(&trie, n.children.items);
        return trie;
    }

    fn computeWeight(trie: *StackTrie, idx: u32) u32 {
        const node = &trie.nodes.items[idx];
        var w: u32 = @as(u32, @intFromBool(node.is_added_fn)) + @as(u32, @intFromBool(node.is_added_edge));
        for (node.children.items) |ch| {
            w += computeWeight(trie, ch);
        }
        trie.nodes.items[idx].added_weight = w;
        return w;
    }

    fn sortTrieSlice(trie: *const StackTrie, indices: []u32) void {
        mem.sort(u32, indices, trie, struct {
            fn less(t: *const StackTrie, a_idx: u32, b_idx: u32) bool {
                const a = t.nodes.items[a_idx];
                const b = t.nodes.items[b_idx];
                if (a.added_weight != b.added_weight) return a.added_weight > b.added_weight;
                const nc = mem.order(u8, a.name, b.name);
                if (nc != .eq) return nc == .lt;
                return mem.order(u8, a.file, b.file) == .lt;
            }
        }.less);
    }
};

fn writeStackTools(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\<div class="ws-left-tools stack-tools">
        \\<input type="search" aria-label="Filter call stacks" placeholder="Filter call stacks…">
        \\<button type="button" data-fold>Collapse all</button><button type="button" data-unfold>Expand all</button>
        \\<small class="muted">▾ Collapse branch · Function: inspect source · → Call site</small>
        \\</div>
    );
}

fn writeStackTree(
    w: *std.Io.Writer,
    gpa: Gpa,
    stacks: []const diff.CallStackDiff,
    is_removed: bool,
    neighborhoods: *const std.StringHashMapUnmanaged(diff.FnNeighborhood),
) !void {
    var trie = try StackTrie.build(gpa, stacks);
    try w.writeAll("<ul class=\"diff-tree\">\n");
    for (trie.roots.items) |root_idx| {
        try writeStackTrieNode(w, &trie, root_idx, null, true, is_removed, neighborhoods);
    }
    try w.writeAll("</ul>\n");
}

fn writeStackTrieNode(
    w: *std.Io.Writer,
    trie: *const StackTrie,
    idx: u32,
    caller_id: ?[]const u8,
    is_root: bool,
    is_removed: bool,
    neighborhoods: *const std.StringHashMapUnmanaged(diff.FnNeighborhood),
) !void {
    const node = trie.nodes.items[idx];
    try w.writeAll("<li><details class=\"tree-node\" open><summary class=\"tree-row\" data-diff-stack>");
    if (!is_root) {
        try w.writeAll("<span class=\"arrow");
        if (node.is_added_edge) {
            try w.writeAll(if (is_removed) " removed" else " added");
        }
        if (caller_id) |cid| {
            try w.writeAll("\" data-inspect-edge-caller=\"");
            try htmlEscape(w, cid);
            try w.writeAll("\" data-inspect-edge-callee=\"");
            try htmlEscape(w, node.id);
            try w.writeAll("\" title=\"Inspect call site arguments &amp; result\">");
        } else {
            try w.writeAll("\">");
        }
        if (node.is_added_edge) {
            try w.writeAll(if (is_removed) "→×" else "→+");
        } else {
            try w.writeAll("→");
        }
        try w.writeAll("</span>");
    }
    try w.writeAll("<span class=\"node mono");
    if (node.is_added_fn) {
        try w.writeAll(if (is_removed) " removed" else " added");
    }
    try w.writeAll("\" data-inspect-fn=\"");
    try htmlEscape(w, node.id);
    try w.writeAll("\" title=\"Inspect ");
    try htmlEscape(w, node.file);
    try w.writeAll("\">");
    if (node.is_added_fn and !is_removed) try w.writeAll("+ ");
    try htmlEscape(w, node.name);
    try w.writeAll("</span>");
    if (node.stack_count > 1) {
        try w.print("<span class=\"pill\">×{d}</span>", .{node.stack_count});
    }
    if (node.cap_changed) {
        try w.writeAll("<span class=\"pill purple\" title=\"capability requirement changed vs base\">Δcap</span>");
    }
    if (node.alloc.len > 0) {
        try w.writeAll("<span class=\"pill blue\" title=\"allocator: ");
        try htmlEscape(w, node.alloc);
        try w.writeAll("\">alloc</span>");
    }
    if (node.io.len > 0) {
        try w.writeAll("<span class=\"pill orange\" title=\"Io: ");
        try htmlEscape(w, node.io);
        try w.writeAll("\">io</span>");
    }
    try w.writeAll("<span class=\"muted mono\">");
    try htmlEscape(w, std.Io.Dir.path.basename(node.file));
    try w.writeAll("</span>");
    try w.writeAll("</summary><div class=\"tree-body\">");

    var key_buf: [512]u8 = undefined;
    const nk = if (node.parent) |p|
        mem.print(&key_buf, "{s}::{s}.{s}", .{ node.file, p, node.name }) catch null
    else
        mem.print(&key_buf, "{s}::{s}", .{ node.file, node.name }) catch null;
    if (nk) |key| {
        if (neighborhoods.get(key)) |nb| {
            if (nb.callers.len > 0 or nb.callees.len > 0) {
                try w.writeAll("<details class=\"neighbor-details\"><summary>Context: ");
                try w.print("{d} caller{s} · {d} callee{s}", .{
                    nb.caller_total,
                    if (nb.caller_total == 1) "" else "s",
                    nb.callee_total,
                    if (nb.callee_total == 1) "" else "s",
                });
                try w.writeAll("</summary><div class=\"neighbor-cols\">");
                try writeNeighborColumn(w, "Callers", nb.callers, nb.caller_total);
                try writeNeighborColumn(w, "Callees", nb.callees, nb.callee_total);
                try w.writeAll("</div></details>\n");
            }
        }
    }

    if (node.children.items.len > 0) {
        try w.writeAll("\n<ul>\n");
        for (node.children.items) |child_idx| {
            try writeStackTrieNode(w, trie, child_idx, node.id, false, is_removed, neighborhoods);
        }
        try w.writeAll("</ul>\n");
    }
    try w.writeAll("</div></details></li>\n");
}

fn writeNeighborColumn(w: *std.Io.Writer, label: []const u8, items: []const diff.Neighbor, total: u32) !void {
    try w.writeAll("<div><h4>");
    try w.writeAll(label);
    try w.print(" ({d})</h4>", .{total});
    if (items.len == 0) {
        try w.writeAll("<p class=\"muted\">None resolved.</p></div>");
        return;
    }
    try w.writeAll("<ul class=\"neighbor-list\">");
    for (items) |n| {
        try w.writeAll("<li>");
        switch (n.edge) {
            .added => try w.writeAll("<span class=\"arrow added\">+</span>"),
            .removed => try w.writeAll("<span class=\"arrow removed\">×</span>"),
            .unchanged => try w.writeAll("<span class=\"arrow\">·</span>"),
        }
        try w.writeAll("<span class=\"mono");
        if (n.is_added_fn) try w.writeAll(" added-fn");
        try w.writeAll("\">");
        try htmlEscape(w, n.name);
        try w.writeAll("</span><span class=\"muted mono\">");
        try htmlEscape(w, std.Io.Dir.path.basename(n.file));
        try w.writeAll("</span>");
        if (n.alloc.len > 0) try w.writeAll("<span class=\"pill blue\">alloc</span>");
        if (n.io.len > 0) try w.writeAll("<span class=\"pill orange\">io</span>");
        if (n.cap_changed) try w.writeAll("<span class=\"pill purple\">Δcap</span>");
        try w.writeAll("</li>");
    }
    if (total > items.len) try w.print("<li class=\"muted\">… {d} more</li>", .{total - items.len});
    try w.writeAll("</ul></div>");
}

fn callEdgeKey(gpa: Gpa, caller_file: []const u8, caller_name: []const u8, callee_file: []const u8, callee_name: []const u8) ![]const u8 {
    return gpa.print("{s}::{s}->{s}::{s}", .{ caller_file, caller_name, callee_file, callee_name });
}

fn collectStackEdgeKeys(gpa: Gpa, stacks: []const diff.CallStackDiff, seen: *std.StringHashMapUnmanaged(void)) !void {
    for (stacks) |stack| {
        if (stack.nodes.len < 2) continue;
        for (0..stack.nodes.len - 1) |i| {
            const a = stack.nodes[i];
            const b = stack.nodes[i + 1];
            const k = try callEdgeKey(gpa, a.file, a.name, b.file, b.name);
            try seen.put(gpa, k, {});
        }
    }
}

fn writeCapPills(w: *std.Io.Writer, alloc: []const u8, io: []const u8) !void {
    if (alloc.len > 0) {
        try w.writeAll("<span class=\"pill blue\" title=\"allocator: ");
        try htmlEscape(w, alloc);
        try w.writeAll("\">alloc</span>");
    }
    if (io.len > 0) {
        try w.writeAll("<span class=\"pill orange\" title=\"Io: ");
        try htmlEscape(w, io);
        try w.writeAll("\">io</span>");
    }
}

fn writeCallEdgeTable(w: *std.Io.Writer, added: []const diff.CallEdgeDiff, removed: []const diff.CallEdgeDiff) !void {
    try w.writeAll("<div class=\"table-wrap\"><table><thead><tr><th>Change</th><th>Caller</th><th>Callee</th><th>Location</th></tr></thead><tbody>\n");
    for (added) |c| {
        try w.writeAll("<tr><td><span class=\"pill green\">+ new call</span></td><td class=\"mono\">");
        try htmlEscape(w, c.caller_name);
        try w.writeAll(" ");
        try writeCapPills(w, c.caller_alloc, c.caller_io);
        try w.writeAll("</td><td class=\"mono\">");
        try htmlEscape(w, c.callee_name);
        try w.writeAll(" ");
        try writeCapPills(w, c.callee_alloc, c.callee_io);
        try w.writeAll("</td><td class=\"mono muted\">");
        try htmlEscape(w, c.caller_file);
        try w.writeAll("</td></tr>\n");
    }
    for (removed) |c| {
        try w.writeAll("<tr><td><span class=\"pill red\">&minus; removed call</span></td><td class=\"mono\">");
        try htmlEscape(w, c.caller_name);
        try w.writeAll(" ");
        try writeCapPills(w, c.caller_alloc, c.caller_io);
        try w.writeAll("</td><td class=\"mono\">");
        try htmlEscape(w, c.callee_name);
        try w.writeAll(" ");
        try writeCapPills(w, c.callee_alloc, c.callee_io);
        try w.writeAll("</td><td class=\"mono muted\">");
        try htmlEscape(w, c.caller_file);
        try w.writeAll("</td></tr>\n");
    }
    try w.writeAll("</tbody></table></div>\n");
}

fn capDeltaPill(w: *std.Io.Writer, delta: diff.CapDelta, before: []const u8, after: []const u8, kind: []const u8) !void {
    switch (delta) {
        .unchanged => try w.writeAll("<span class=\"muted\">—</span>"),
        .added => {
            try w.writeAll("<span class=\"pill red\">+");
            try w.writeAll(kind);
            try w.writeAll("</span>");
        },
        .removed => {
            try w.writeAll("<span class=\"pill green\">&minus;");
            try w.writeAll(kind);
            try w.writeAll("</span>");
        },
        .changed => {
            try w.writeAll("<span class=\"pill orange\">±");
            try w.writeAll(kind);
            try w.writeAll("</span>");
        },
    }
    if (delta != .unchanged) {
        try w.writeAll("<div class=\"muted\" style=\"font-size:10px\">");
        try htmlEscape(w, if (before.len > 0) before else "none");
        try w.writeAll(" → ");
        try htmlEscape(w, if (after.len > 0) after else "none");
        try w.writeAll("</div>");
    }
}

fn writeCapabilityChanges(w: *std.Io.Writer, changes: []const diff.CapabilityChange) !void {
    if (changes.len == 0) return;
    try w.writeAll("<h3>Capability changes</h3>\n<p class=\"muted\">Functions whose allocator or Io requirement changed. <span class=\"pill red\">+alloc</span> means the function now requires an allocator; <span class=\"pill green\">&minus;alloc</span> means it no longer does. The second line shows where the requirement comes from (param, direct call, inherited callee).</p>\n");
    try w.writeAll("<div class=\"table-wrap\"><table><thead><tr><th>Function</th><th>Allocator</th><th>Io</th><th>Location</th></tr></thead><tbody>\n");
    for (changes) |c| {
        try w.writeAll("<tr><td class=\"mono\">");
        try htmlEscape(w, c.name);
        try w.writeAll("</td><td>");
        try capDeltaPill(w, c.alloc, c.alloc_before, c.alloc_after, "alloc");
        try w.writeAll("</td><td>");
        try capDeltaPill(w, c.io, c.io_before, c.io_after, "io");
        try w.writeAll("</td><td class=\"mono muted\">");
        try htmlEscape(w, c.file);
        try w.writeAll("</td></tr>\n");
    }
    try w.writeAll("</tbody></table></div>\n");
}

fn writeContractMembers(w: *std.Io.Writer, label: []const u8, items: []const diff.ContractMember) !void {
    if (items.len == 0) return;
    try w.writeAll("<div class=\"contract-group\"><h4>");
    try w.writeAll(label);
    try w.print(" ({d})</h4>", .{items.len});
    for (items) |m| {
        const cls = switch (m.change) {
            .added, .method_added => "added",
            .removed, .method_removed => "removed",
            .unchanged => "unchanged",
            else => "changed",
        };
        try w.writeAll("<div class=\"contract-line ");
        try w.writeAll(cls);
        try w.writeAll("\"><span class=\"contract-mark\">");
        try w.writeAll(switch (m.change) {
            .added, .method_added => "+",
            .removed, .method_removed => "−",
            .retyped, .default_changed, .signature_changed => "±",
            .unchanged => "·",
        });
        try w.writeAll("</span><span class=\"mono\">");
        try htmlEscape(w, m.member);
        try w.writeAll("</span>");
        const detail = switch (m.change) {
            .unchanged => m.after,
            .added, .method_added => m.after,
            .removed, .method_removed => m.before,
            else => null,
        };
        if (detail) |text| {
            try w.writeAll(" <span class=\"muted\">");
            try htmlEscape(w, text);
            try w.writeAll("</span>");
        }
        switch (m.change) {
            .retyped, .default_changed, .signature_changed => {
                try w.writeAll(" <span class=\"muted\">");
                if (m.before) |b| {
                    try htmlEscape(w, b);
                    try w.writeAll(" → ");
                }
                if (m.after) |a| try htmlEscape(w, a);
                try w.writeAll("</span>");
            },
            else => {},
        }
        try w.writeAll("</div>");
    }
    try w.writeAll("</div>");
}

fn writeStructChanges(w: *std.Io.Writer, changes: []const diff.StructChange) !void {
    if (changes.len == 0) {
        try w.writeAll("<p class=\"muted\">No struct contract changes.</p>\n");
        return;
    }
    try w.writeAll("<p class=\"muted\">Structs are paired by name and field overlap; members are compared by name. The whole struct is shown: <span class=\"contract-key added\">green</span> is added, <span class=\"contract-key removed\">red</span> is removed, <span class=\"contract-key changed\">amber</span> is changed. A changed default is flagged because callers that omit the field can change behavior without touching a line.</p>\n");
    for (changes) |sc| {
        try w.writeAll("<details class=\"contract-card\" open><summary><span class=\"pill ");
        try w.writeAll(switch (sc.kind) {
            .added => "green\">+ new struct",
            .removed => "red\">&minus; removed struct",
            .modified => "purple\">± contract changed",
        });
        try w.writeAll("</span> <span class=\"mono\">");
        try htmlEscape(w, sc.name);
        try w.writeAll("</span> <span class=\"muted mono\">");
        try htmlEscape(w, sc.file);
        try w.writeAll("</span>");
        if (sc.init_added) try w.writeAll(" <span class=\"pill green\">+init</span>");
        if (sc.init_removed) try w.writeAll(" <span class=\"pill red\">&minus;init</span>");
        if (sc.deinit_added) try w.writeAll(" <span class=\"pill green\">+deinit</span>");
        if (sc.deinit_removed) try w.writeAll(" <span class=\"pill red\">&minus;deinit</span>");
        try w.writeAll("</summary><div class=\"contract-body\">");
        try writeContractMembers(w, "Fields", sc.members);
        try writeContractMembers(w, "Methods", sc.method_members);
        try w.writeAll("</div></details>\n");
    }
}

fn writeImportsDiff(w: *std.Io.Writer, gpa: Gpa, d: *const diff.DiffReport) !void {
    const ModPairSummary = struct {
        from: []const u8,
        to: []const u8,
        added: u32 = 0,
        removed: u32 = 0,
        is_new: bool = false,
        is_removed: bool = false,
    };

    var pairs: std.ArrayList(ModPairSummary) = .empty;
    var pair_idx: std.StringHashMapUnmanaged(u32) = .empty;
    var leftover_added: std.ArrayList(diff.FileEdgeDiff) = .empty;
    var leftover_removed: std.ArrayList(diff.FileEdgeDiff) = .empty;

    for (d.added_file_edges.items) |fe| {
        const fm = fe.from_mod orelse {
            try leftover_added.append(gpa, fe);
            continue;
        };
        const tm = fe.to_mod orelse {
            try leftover_added.append(gpa, fe);
            continue;
        };
        if (mem.eql(u8, fm, tm)) {
            try leftover_added.append(gpa, fe);
            continue;
        }
        const key = try gpa.print("{s}->{s}", .{ fm, tm });
        const gop = try pair_idx.getOrPut(gpa, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(pairs.items.len);
            try pairs.append(gpa, .{ .from = fm, .to = tm });
        }
        pairs.items[gop.value_ptr.*].added += 1;
    }
    for (d.removed_file_edges.items) |fe| {
        const fm = fe.from_mod orelse {
            try leftover_removed.append(gpa, fe);
            continue;
        };
        const tm = fe.to_mod orelse {
            try leftover_removed.append(gpa, fe);
            continue;
        };
        if (mem.eql(u8, fm, tm)) {
            try leftover_removed.append(gpa, fe);
            continue;
        }
        const key = try gpa.print("{s}->{s}", .{ fm, tm });
        const gop = try pair_idx.getOrPut(gpa, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(pairs.items.len);
            try pairs.append(gpa, .{ .from = fm, .to = tm });
        }
        pairs.items[gop.value_ptr.*].removed += 1;
    }

    const moduleEdgeIn = struct {
        fn check(edges: []const diff.ModuleEdgeDiff, from: []const u8, to: []const u8) bool {
            for (edges) |e| {
                if (mem.eql(u8, e.from, from) and mem.eql(u8, e.to, to)) return true;
            }
            return false;
        }
    }.check;
    for (pairs.items) |*p| {
        if (p.added > 0 and p.removed == 0) {
            p.is_new = moduleEdgeIn(d.added_module_edges.items, p.from, p.to);
        } else if (p.removed > 0 and p.added == 0) {
            p.is_removed = moduleEdgeIn(d.removed_module_edges.items, p.from, p.to);
        }
    }
    mem.sort(ModPairSummary, pairs.items, {}, struct {
        fn less(_: void, a: ModPairSummary, b: ModPairSummary) bool {
            const c = mem.order(u8, a.from, b.from);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.to, b.to) == .lt;
        }
    }.less);

    try w.writeAll("<h3>Module import changes</h3>\n<p class=\"muted\">Grouped by top-level module. <b>+N / −M</b> counts file-level imports; a swap inside an existing module pair shows both. Open a group to see the exact file edges.</p>\n");
    for (pairs.items) |p| {
        try w.writeAll("<details class=\"mod-edge-group\" open><summary class=\"mod-edge-head\">");
        if (p.is_new) {
            try w.writeAll("<span class=\"pill green\">+ new module import</span>");
        } else if (p.is_removed) {
            try w.writeAll("<span class=\"pill red\">&minus; removed module import</span>");
        } else {
            try w.writeAll("<span class=\"pill purple\">± file imports changed</span>");
        }
        try w.writeAll("<span class=\"mono\">");
        try htmlEscape(w, p.from);
        try w.writeAll(" → ");
        try htmlEscape(w, p.to);
        try w.writeAll("</span>");
        if (p.added > 0) try w.print("<span class=\"pill green\">+{d}</span>", .{p.added});
        if (p.removed > 0) try w.print("<span class=\"pill red\">&minus;{d}</span>", .{p.removed});
        try w.writeAll("</summary><ul class=\"diff-tree\">");
        for (d.added_file_edges.items) |fe| {
            const fm = fe.from_mod orelse continue;
            const tm = fe.to_mod orelse continue;
            if (!mem.eql(u8, fm, p.from) or !mem.eql(u8, tm, p.to)) continue;
            try w.writeAll("<li><div class=\"tree-row\"><span class=\"pill green\">+</span><span class=\"mono\">");
            try htmlEscape(w, fe.from);
            try w.writeAll(" → ");
            try htmlEscape(w, fe.to);
            try w.writeAll("</span></div></li>");
        }
        for (d.removed_file_edges.items) |fe| {
            const fm = fe.from_mod orelse continue;
            const tm = fe.to_mod orelse continue;
            if (!mem.eql(u8, fm, p.from) or !mem.eql(u8, tm, p.to)) continue;
            try w.writeAll("<li><div class=\"tree-row\"><span class=\"pill red\">&minus;</span><span class=\"mono\">");
            try htmlEscape(w, fe.from);
            try w.writeAll(" → ");
            try htmlEscape(w, fe.to);
            try w.writeAll("</span></div></li>");
        }
        try w.writeAll("</ul></details>\n");
    }

    if (leftover_added.items.len > 0 or leftover_removed.items.len > 0) {
        try w.writeAll("<h3>Intra-module &amp; other file imports</h3>\n");
        try w.writeAll("<p class=\"muted\">Edges that stay inside one module, or where a module boundary could not be resolved.</p>\n");
        try w.writeAll("<div class=\"table-wrap\"><table><thead><tr><th>Change</th><th>From file</th><th>To file</th></tr></thead><tbody>\n");
        for (leftover_added.items) |fe| {
            try w.writeAll("<tr><td><span class=\"pill green\">+ new import</span></td><td class=\"mono\">");
            try htmlEscape(w, fe.from);
            try w.writeAll("</td><td class=\"mono\">");
            try htmlEscape(w, fe.to);
            try w.writeAll("</td></tr>\n");
        }
        for (leftover_removed.items) |fe| {
            try w.writeAll("<tr><td><span class=\"pill red\">&minus; removed import</span></td><td class=\"mono\">");
            try htmlEscape(w, fe.from);
            try w.writeAll("</td><td class=\"mono\">");
            try htmlEscape(w, fe.to);
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table></div>\n");
    }
}

fn writeDependencyGraphSection(
    w: *std.Io.Writer,
    model_ptr: *Model,
    imports_rendered: bool,
    diff_opt: ?*const diff.DiffReport,
    lazy_graph: bool,
) !void {
    try w.writeAll("<section id=\"dependency-graph\"><h2>Dependency graph</h2>\n");
    try w.writeAll("<p class=\"muted\">Files are grouped inside their facade and submodule containers. Auto layout ranks dependencies left to right; import cycles appear as red feedback edges. Click a container header to collapse or expand it, drag nodes to arrange the graph, and use the wheel to zoom.</p>\n");
    try w.writeAll("<p class=\"graph-links\"><a href=\"imports.dot\">imports.dot</a>");
    if (imports_rendered) try w.writeAll("<a href=\"imports.svg\">static imports.svg</a>");
    try w.writeAll("</p>\n");
    if (model_ptr.config.graph_exclude.items.len > 0) {
        try w.writeAll("<p class=\"muted\">Excluded from this graph: ");
        for (model_ptr.config.graph_exclude.items, 0..) |pattern, i| {
            if (i != 0) try w.writeAll(", ");
            try w.writeAll("<code>");
            try htmlEscape(w, pattern);
            try w.writeAll("</code>");
        }
        try w.writeAll(".</p>\n");
    }
    if (lazy_graph) {
        try w.writeAll("<p class=\"muted\" data-graph-lazy-status>Open this tab to load the interactive dependency graph on demand.</p>\n");
    }
    try w.writeAll("<div class=\"graph-shell\"><div class=\"graph-tools\">\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"zoom-out\" title=\"Zoom out\">&minus;</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"zoom-in\" title=\"Zoom in\">+</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"layout\" title=\"Lay out imports left to right\">Auto layout</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"fit\" title=\"Fit all visible nodes\">Fit</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"reset\" title=\"Reset to Graphviz positions\">Reset</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"collapse\" title=\"Collapse every facade\">Collapse all</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"expand\" title=\"Expand every facade\">Expand all</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-command=\"toggle-structs\" title=\"Show data structs inside file nodes (auto on zoom)\">Structs: Auto</button>\n");
    if (diff_opt != null) {
        try w.writeAll("<span class=\"graph-scope\" data-graph-scope>");
        try w.writeAll("<button type=\"button\" data-graph-command=\"scope-less\" title=\"Show fewer import hops around changes\">&minus; Less</button>");
        try w.writeAll("<span class=\"graph-scope-label\" data-graph-scope-label>Changes only</span>");
        try w.writeAll("<button type=\"button\" data-graph-command=\"scope-more\" title=\"Expand graph by one import hop\">+1 hop</button>");
        try w.writeAll("<button type=\"button\" data-graph-command=\"scope-all\" title=\"Toggle between the full graph and changes only\">All</button>");
        try w.writeAll("</span>\n");
        try w.writeAll("<button type=\"button\" data-graph-command=\"toggle-removed\" class=\"active\" title=\"Show removed files and imports\">Removed</button>\n");
    }
    try w.writeAll("<span class=\"hint\">Zoom in or click a file/module to inspect structs · click header to collapse · drag to arrange</span>\n");
    try w.writeAll("</div><div class=\"graph-stage\" data-graph-stage><div class=\"graph graph-interactive\" data-dependency-graph></div><aside class=\"struct-inspector\" data-struct-inspector hidden></aside></div></div>\n");
    try w.writeAll("<p class=\"muted\">Red = import cycle, dashed gray = generated target, dashed amber = unresolved module import. Edge labels count aggregated imports when containers are collapsed.</p>\n");
    try w.writeAll("</section>\n");
}

fn writeImportMap(w: *std.Io.Writer, d: *const diff.DiffReport) !void {
    var added = d.added_file_edges.items;
    var removed = d.removed_file_edges.items;
    if (added.len + removed.len == 0) {
        try w.writeAll("<p>No file imports changed.</p>");
        return;
    }
    try w.print(
        \\<div class="dep-tools" data-import-filter>
        \\<button type="button" data-kind="all" aria-pressed="true">All ({d})</button>
        \\<button type="button" data-kind="added" aria-pressed="false">+ Added ({d})</button>
        \\<button type="button" data-kind="removed" aria-pressed="false">− Removed ({d})</button>
        \\<input type="search" aria-label="Filter imports" placeholder="Filter by importing file or dependency…">
        \\</div><p hidden data-no-imports>No matching imports.</p>
    , .{ added.len + removed.len, added.len, removed.len });
    // Merge both sorted lists so replacements appear under the same importer.
    while (added.len + removed.len > 0) {
        const from = if (removed.len == 0 or (added.len > 0 and mem.order(u8, added[0].from, removed[0].from) == .lt)) added[0].from else removed[0].from;
        try w.writeAll("<div class=\"dep-map\"><div class=\"dep-file mono\">");
        try htmlEscape(w, from);
        try w.writeAll("</div><div>");
        for ([_]*[]diff.FileEdgeDiff{ &added, &removed }, 0..) |edges, i| {
            while (edges.len > 0 and mem.eql(u8, edges.*[0].from, from)) {
                try w.writeAll(if (i == 0)
                    "<div class=\"dep-target added\"><b>+ Added →</b>"
                else
                    "<div class=\"dep-target removed\"><b>− Removed →</b>");
                try w.writeAll("<div class=\"dep-file mono\">");
                try htmlEscape(w, edges.*[0].to);
                try w.writeAll("</div></div>");
                edges.* = edges.*[1..];
            }
        }
        try w.writeAll("</div></div>\n");
    }
}

fn writeDiffSection(
    w: *std.Io.Writer,
    model_ptr: *Model,
    d: *const diff.DiffReport,
    imports_rendered: bool,
    lazy_graph: bool,
) !void {
    const gpa = model_ptr.gpa;
    var contract_changes: usize = 0;
    for (d.modified_fns.items) |f| {
        if (f.sig_changed) contract_changes += 1;
    }

    try w.writeAll("<div id=\"diff-report\" data-diff-workspace>\n");

    // Compact summary strip + review progress.
    try w.writeAll("<div class=\"ws-summary\">\n");
    try w.writeAll("<span class=\"muted\">Diff vs <code>");
    try htmlEscape(w, d.base_label);
    try w.writeAll("</code></span>\n");
    try w.print("<span class=\"ws-stat added\">+{d} Added</span>\n", .{d.added_fns.items.len});
    try w.print("<span class=\"ws-stat modified\">~{d} Modified</span>\n", .{d.modified_fns.items.len});
    try w.print("<span class=\"ws-stat removed\">&minus;{d} Removed</span>\n", .{d.removed_fns.items.len});
    try w.print("<span class=\"ws-stat contract\">{d} Contracts</span>\n", .{contract_changes});
    try w.print("<span class=\"ws-stat\">{d} Capabilities</span>\n", .{d.capability_changes.len});
    try w.print("<span class=\"ws-stat\">{d} Structs</span>\n", .{d.struct_changes.len});
    try w.writeAll("<div class=\"ws-progress\"><div class=\"ws-progress-bar\"><div class=\"ws-progress-fill\" data-review-progress-fill></div></div><span data-review-progress-text>0/0 reviewed</span></div>\n");
    try w.writeAll("</div>\n");

    // Workspace tabs.
    const total_imports = d.added_file_edges.items.len + d.removed_file_edges.items.len;
    try w.writeAll("<div class=\"ws-tabs\">\n");
    try w.print("<button type=\"button\" class=\"ws-tab active\" data-ws-tab=\"files\">Files ({d})</button>\n", .{d.file_diffs.items.len});
    try w.print("<button type=\"button\" class=\"ws-tab\" data-ws-tab=\"functions\">Functions ({d})</button>\n", .{d.changed_fn_ids.items.len});
    try w.print("<button type=\"button\" class=\"ws-tab\" data-ws-tab=\"stacks\">Call stacks ({d})</button>\n", .{d.added_stacks.items.len});
    try w.print("<button type=\"button\" class=\"ws-tab\" data-ws-tab=\"structs\">Structs ({d})</button>\n", .{d.struct_changes.len});
    try w.print("<button type=\"button\" class=\"ws-tab\" data-ws-tab=\"dependencies\">Dependencies ({d})</button>\n", .{total_imports});
    try w.print("<button type=\"button\" class=\"ws-tab\" data-ws-tab=\"capabilities\">Capabilities &amp; Calls ({d})</button>\n", .{d.capability_changes.len + d.added_calls.items.len + d.removed_calls.items.len});

    if (d.removed_stacks.items.len > 0) {
        try w.print("<button type=\"button\" class=\"ws-tab\" data-ws-tab=\"removed\">Removed stacks ({d})</button>\n", .{d.removed_stacks.items.len});
    }
    try w.writeAll("</div>\n");

    // Files tab panel (default active, GitHub-style file tree + stacked complete file diffs with collapsed unchanged context).
    try w.writeAll("<div class=\"ws-panel active\" data-ws-panel=\"files\">\n");
    try w.writeAll("<div class=\"files-ws\">\n");
    try w.writeAll("<aside class=\"files-sidebar\">\n");
    try w.writeAll("<div class=\"files-sidebar-tools\">\n");
    try w.writeAll("<input type=\"search\" data-files-search placeholder=\"Filter files…\">\n");
    try w.writeAll("<div class=\"files-sidebar-row\">\n");
    try w.writeAll("<select data-files-filter title=\"Filter files\"><option value=\"all\">All files</option><option value=\"unviewed\">Unviewed only</option><option value=\"added\">Added</option><option value=\"modified\">Modified</option><option value=\"removed\">Removed</option></select>\n");
    try w.writeAll("<span class=\"files-viewed-stat\" data-files-viewed-stat>0/0 viewed</span>\n");
    try w.writeAll("</div>\n</div>\n");
    try w.writeAll("<div class=\"files-tree\" data-files-tree></div>\n");
    try w.writeAll("</aside>\n");
    try w.writeAll("<div class=\"files-main\">\n");
    try w.writeAll("<div class=\"files-toolbar\">\n");
    try w.writeAll("<span data-files-summary></span>\n");
    try w.writeAll("<div class=\"files-toolbar-actions\">\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-files-expand-all>Expand all</button>\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-files-collapse-all>Collapse all</button>\n");
    try w.writeAll("</div>\n</div>\n");
    try w.writeAll("<div class=\"files-stack\" data-files-stack></div>\n");
    try w.writeAll("</div>\n</div>\n</div>\n");

    // Split-pane workspace panel (active for Functions, Call stacks, and Removed stacks).
    try w.writeAll("<div class=\"ws-panel\" data-ws-panel=\"functions\" data-ws-split-host>\n");
    try w.writeAll("<div class=\"ws-split\" data-split-pane>\n");

    // Left pane: navigation (Functions list OR Call stacks tree).
    try w.writeAll("<div class=\"ws-left\">\n");
    try w.writeAll("<div class=\"ws-left-sub active\" data-left-pane=\"functions\">\n");
    try w.writeAll("<div class=\"ws-left-tools\">\n");
    try w.writeAll("<input type=\"search\" data-fn-search placeholder=\"Search functions… (/ or ⌘K)\">\n");
    try w.writeAll("<select data-fn-filter title=\"Filter functions\"><option value=\"all\">All changes</option><option value=\"unreviewed\">Unreviewed only</option><option value=\"contract\">Contract changes</option><option value=\"capability\">Capabilities</option><option value=\"added\">Added</option><option value=\"modified\">Modified</option><option value=\"removed\">Removed</option></select>\n");
    try w.writeAll("<select data-fn-sort title=\"Sort functions\"><option value=\"file\">By file</option><option value=\"priority\">Review priority</option></select>\n");
    try w.writeAll("</div>\n");
    try w.writeAll("<div class=\"ws-left-scroll\" data-fn-list></div>\n");
    try w.writeAll("</div>\n");

    try w.writeAll("<div class=\"ws-left-sub\" data-left-pane=\"stacks\">\n");
    if (d.added_stacks.items.len > 0) try writeStackTools(w);
    try w.writeAll("<div class=\"ws-left-scroll\">\n");
    if (d.added_stacks.items.len == 0) {
        try w.writeAll("<p class=\"muted\" style=\"padding:10px\">No added call stacks detected.</p>\n");
    } else {
        try writeStackTree(w, gpa, d.added_stacks.items, false, &d.head_neighborhoods);
    }
    try w.writeAll("</div>\n</div>\n");

    try w.writeAll("<div class=\"ws-left-sub\" data-left-pane=\"removed\">\n");
    if (d.removed_stacks.items.len > 0) try writeStackTools(w);
    try w.writeAll("<div class=\"ws-left-scroll\">\n");
    if (d.removed_stacks.items.len == 0) {
        try w.writeAll("<p class=\"muted\" style=\"padding:10px\">No removed call stacks.</p>\n");
    } else {
        try writeStackTree(w, gpa, d.removed_stacks.items, true, &d.base_neighborhoods);
    }
    try w.writeAll("</div>\n</div>\n");
    try w.writeAll("</div>\n");

    // Draggable divider.
    try w.writeAll("<div class=\"ws-divider\" data-split-divider title=\"Drag to resize panes\"></div>\n");

    // Right pane: persistent function & call-site inspector.
    try w.writeAll("<div class=\"ws-right\">\n");
    try w.writeAll("<div class=\"insp-header\" data-inspector-header></div>\n");
    try w.writeAll("<div class=\"insp-contract\" data-inspector-contract></div>\n");
    try w.writeAll("<div class=\"insp-callsite\" data-inspector-callsite hidden></div>\n");
    try w.writeAll("<div class=\"insp-src-tabs\">\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm active\" data-src-tab=\"diff\" title=\"Shortcut: D\">Diff</button>\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-src-tab=\"head\" title=\"Shortcut: H\">Head</button>\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-src-tab=\"base\" title=\"Shortcut: B\">Base</button>\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-src-tab=\"refs\" title=\"Shortcut: R\">References</button>\n");
    try w.writeAll("<span class=\"kbd-hint\">J/K next/prev · Space reviewed · D/H/B/R view · / search</span>\n");
    try w.writeAll("</div>\n");
    try w.writeAll("<div class=\"insp-src-body\" data-inspector-source></div>\n");
    try w.writeAll("<div class=\"insp-footer\">\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-prev-fn>← Previous</button>\n");
    try w.writeAll("<button type=\"button\" class=\"btn-sm\" data-next-fn>Next change →</button>\n");
    try w.writeAll("</div>\n");
    try w.writeAll("</div>\n"); // .ws-right

    try w.writeAll("</div>\n</div>\n"); // .ws-split + split host

    // Full-width tab panels: Structs, Dependencies, Capabilities & Calls.
    try w.writeAll("<div class=\"ws-panel\" data-ws-panel=\"structs\"><section><h2>Struct contract changes</h2>\n");
    try writeStructChanges(w, d.struct_changes);
    try w.writeAll("</section></div>\n");

    try w.writeAll("<div class=\"ws-panel\" data-ws-panel=\"dependencies\">\n");
    try w.writeAll(
        \\<div class="dep-tools" data-dep-views>
        \\<button type="button" data-view="changes" aria-pressed="true">Changed imports</button>
        \\<button type="button" data-view="modules" aria-pressed="false">Modules &amp; files</button>
        \\<button type="button" data-view="graph" aria-pressed="false">Diff graph</button>
        \\</div><section data-dep-view="changes"><h2>Changed imports</h2>
    );
    try writeImportMap(w, d);
    try w.writeAll("</section><section data-dep-view=\"modules\" hidden>");
    if (d.added_module_edges.items.len == 0 and d.removed_module_edges.items.len == 0 and
        d.added_file_edges.items.len == 0 and d.removed_file_edges.items.len == 0)
    {
        try w.writeAll("<p class=\"muted\">No module or file import changes.</p>\n");
    } else {
        try writeImportsDiff(w, gpa, d);
    }
    if (d.added_files.items.len > 0 or d.removed_files.items.len > 0) {
        try w.writeAll("<h3>Files added / removed</h3><div class=\"chain\">");
        for (d.added_files.items) |f| {
            try w.writeAll("<span class=\"node mono added\">+ ");
            try htmlEscape(w, f);
            try w.writeAll("</span>");
        }
        for (d.removed_files.items) |f| {
            try w.writeAll("<span class=\"node mono removed\">&minus; ");
            try htmlEscape(w, f);
            try w.writeAll("</span>");
        }
        try w.writeAll("</div>\n");
    }
    try w.writeAll("</section><div data-dep-view=\"graph\" hidden>");
    try writeDependencyGraphSection(w, model_ptr, imports_rendered, d, lazy_graph);
    try w.writeAll("</div>");
    try w.writeAll("</div>\n");

    try w.writeAll("<div class=\"ws-panel\" data-ws-panel=\"capabilities\"><section><h2>Capabilities &amp; call edges</h2>\n");
    try writeCapabilityChanges(w, d.capability_changes);
    if (d.added_calls.items.len == 0 and d.removed_calls.items.len == 0) {
        try w.writeAll("<p class=\"muted\">No call edge changes.</p>\n");
    } else {
        try w.print("<h3>Call edge changes ({d})</h3>\n", .{d.added_calls.items.len + d.removed_calls.items.len});
        try writeCallEdgeTable(w, d.added_calls.items, d.removed_calls.items);
    }
    try w.writeAll("</section></div>\n");

    try w.writeAll("</div>\n"); // #diff-report
}

fn writeGraphBlock(w: *std.Io.Writer, io: Io, svg_path: []const u8, rendered: bool) !void {
    if (!rendered) {
        try w.writeAll("<p class=\"muted\">Graphviz did not render this graph. DOT was written next to the report.</p>\n");
        return;
    }
    try w.writeAll("<div class=\"graph-shell\"><div class=\"graph-tools\">\n");
    try w.writeAll("<button type=\"button\" data-graph-action=\"out\" title=\"Zoom out\">&minus;</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-action=\"in\" title=\"Zoom in\">+</button>\n");
    try w.writeAll("<button type=\"button\" data-graph-action=\"reset\" title=\"Reset zoom\">Reset</button>\n");
    try w.writeAll("<span class=\"hint\">Wheel to zoom · drag to pan · double-click a node or cluster to focus</span>\n");
    try w.writeAll("</div><div class=\"graph\" data-graph>");
    try embedSvg(w, io, svg_path);
    try w.writeAll("</div></div>\n");
}

fn embedSvg(w: *std.Io.Writer, io: Io, path: []const u8) !void {
    const data = Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        std.heap.page_allocator,
        .limited(64 * 1024 * 1024),
        .of(u8),
        0,
    ) catch return;
    defer std.heap.page_allocator.free(data);
    var start: usize = 0;
    if (mem.find(u8, data, "<svg")) |idx| start = idx;
    const end = mem.findLast(u8, data, "</svg>") orelse return;
    try w.writeAll(data[start .. end + 6]);
}

test "report excludes test-only types from field dot and ownership cards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{ .gpa = alloc, .root = ".", .title = "test", .settings = .{} };
    _ = try m.addFile("src/a.zig", "");
    try m.types.append(alloc, .{ .name = "FakeTransport", .file = 0, .line = 1, .test_refs = 1 });
    try m.types.append(alloc, .{ .name = "Widget", .file = 0, .line = 5 });
    try m.fields.append(alloc, .{ .name = "url", .type_text = "[]u8", .container = "FakeTransport", .file = 0, .line = 2, .reads = 1 });
    try m.fields.append(alloc, .{ .name = "count", .type_text = "u32", .container = "Widget", .file = 0, .line = 6, .reads = 1 });
    try m.types.items[0].fields.append(alloc, 0);
    try m.types.items[1].fields.append(alloc, 1);
    try m.files.items[0].type_names.put(alloc, "FakeTransport", 0);
    try m.files.items[0].type_names.put(alloc, "Widget", 1);
    try m.fns.append(alloc, .{
        .name = "fakeSend",
        .parent = "FakeTransport",
        .file = 0,
        .line = 3,
        .end_line = 4,
        .start = 10,
        .end = 40,
        .params = 1,
        .complexity = 1,
        .nesting = 0,
        .loc = 2,
        .is_pub = false,
        .has_doc = false,
    });
    try m.fns.append(alloc, .{
        .name = "prodUse",
        .file = 0,
        .line = 7,
        .end_line = 9,
        .start = 50,
        .end = 90,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
    });
    try m.field_accesses.append(alloc, .{ .fn_idx = 0, .type_id = 0, .field_id = 0, .line = 3, .kind = .read });
    try m.field_accesses.append(alloc, .{ .fn_idx = 1, .type_id = 1, .field_id = 1, .line = 8, .kind = .read });

    var dot_aw = std.Io.Writer.Allocating.init(alloc);
    defer dot_aw.deinit();
    try buildFieldDot(&m, &dot_aw.writer);
    const dot = dot_aw.written();
    try std.testing.expect(mem.find(u8, dot, "FakeTransport") == null);
    try std.testing.expect(mem.find(u8, dot, "fakeSend") == null);
    try std.testing.expect(mem.find(u8, dot, "ty0 [") == null);
    try std.testing.expect(mem.find(u8, dot, "prodUse") != null);
    try std.testing.expect(mem.find(u8, dot, "ty1") != null);

    var html_aw = std.Io.Writer.Allocating.init(alloc);
    defer html_aw.deinit();
    const empty_chunks = ChunkPlan{};
    try writeHtml(&m, std.testing.io, &html_aw.writer, "", "", false, false, false, "{}", null, &empty_chunks, null, false);
    const html = html_aw.written();
    try std.testing.expect(mem.find(u8, html, "FakeTransport") == null);
    try std.testing.expect(mem.find(u8, html, ">Widget<") != null);
    try std.testing.expect(mem.find(u8, html, "<b>1</b><span>Types</span>") != null);
    try std.testing.expect(mem.find(u8, html, "<b>1</b><span>Fields</span>") != null);
    try std.testing.expect(mem.find(u8, html, "<b>1</b><span>Field accesses</span>") != null);
}

test "jsStringEscape neutralizes script and html delimiters" {
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try jsStringEscape(&aw.writer, "const s = \"</script><img onerror=alert(1)>\";\n");
    const out = aw.written();
    try std.testing.expect(mem.find(u8, out, "</script>") == null);
    try std.testing.expect(mem.find(u8, out, "<img") == null);
    try std.testing.expect(mem.find(u8, out, "\\u003c/script\\u003e") != null);
}

test "writeScriptSafeJson escapes only what can leave a script block" {
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    // U+2027 and U+202A share the first two UTF-8 bytes with U+2028.
    try writeScriptSafeJson(&aw.writer, "{\"a<>&\":\"\u{2028}\u{2029}\u{2027}\u{202a} é \\\" \\n /\"}");
    try std.testing.expectEqualStrings(
        "{\"a\\u003c\\u003e\\u0026\":\"\\u2028\\u2029\u{2027}\u{202a} é \\\" \\n /\"}",
        aw.written(),
    );
}

test "report.html keeps analysed text inside its script tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try alloc.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});

    const sources = [_][]const u8{
        \\pub const Widget = struct { label: []const u8 = "" };
        \\
        ,
        \\const x = @import("x</script><script>alert(1)</script>");
        \\pub const Widget = struct { label: []const u8 = "</script><script>alert(2)</script>" };
        \\// An added function puts the file in the `--diff` focus.
        \\pub fn added() void {}
        \\
    };
    var models: [2]Model = undefined;
    var hierarchies: [2]graph.Hierarchy = undefined;
    for (sources, [_][]const u8{ "base", "head" }, &models, &hierarchies) |source, name, *m, *h| {
        const root = try std.Io.Dir.path.join(alloc, &.{ dir, name });
        try Io.Dir.cwd().createDirPath(io, root);
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.Io.Dir.path.join(alloc, &.{ root, "main.zig" }),
            .data = source,
        });
        m.* = .{ .gpa = alloc, .root = root, .title = name, .settings = .{} };
        try extract.addPath(m, io, root);
        try analyze.run(m);
        h.* = try graph.build(m);
    }
    const d = try diff.compute(alloc, &models[0], &hierarchies[0], &models[1], &hierarchies[1], "base", .{});

    // `--diff` only inlines the graph JSON with `--single-file`.
    for ([_]?*const diff.DiffReport{ null, &d }) |diff_opt| {
        const paths = try write(&models[1], io, try std.Io.Dir.path.join(alloc, &.{ dir, "out" }), false, diff_opt, .{ .single_file = true });
        const html = try Io.Dir.cwd().readFileAlloc(io, paths.html, alloc, .limited(16 * 1024 * 1024));
        try std.testing.expect(mem.find(u8, html, "<script>alert(") == null);
        try std.testing.expect(mem.find(u8, html, "x\\u003c/script\\u003e\\u003cscript\\u003ealert(1)") != null);
        if (diff_opt != null) {
            try std.testing.expect(mem.find(u8, html, "\\u003c/script\\u003e\\u003cscript\\u003ealert(2)") != null);
        }
    }
}

test "diff report renders Files tab first and active with complete file payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try alloc.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});

    const base_src =
        \\// untouched header comment
        \\pub fn keep() void {}
        \\pub fn edit() u32 { return 1; }
        \\// untouched footer comment
        \\
    ;
    const head_src =
        \\// untouched header comment
        \\pub fn keep() void {}
        \\pub fn edit() u32 { return 2; }
        \\// untouched footer comment
        \\
    ;
    var models: [2]Model = undefined;
    var hierarchies: [2]graph.Hierarchy = undefined;
    for ([_][]const u8{ base_src, head_src }, [_][]const u8{ "base", "head" }, &models, &hierarchies) |source, name, *m, *h| {
        const root = try std.Io.Dir.path.join(alloc, &.{ dir, name });
        try Io.Dir.cwd().createDirPath(io, root);
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.Io.Dir.path.join(alloc, &.{ root, "main.zig" }),
            .data = source,
        });
        m.* = .{ .gpa = alloc, .root = root, .title = name, .settings = .{} };
        try extract.addPath(m, io, root);
        try analyze.run(m);
        h.* = try graph.build(m);
    }
    const d = try diff.compute(alloc, &models[0], &hierarchies[0], &models[1], &hierarchies[1], "base", .{});
    const out_dir = try std.Io.Dir.path.join(alloc, &.{ dir, "out" });
    const paths = try write(&models[1], io, out_dir, false, &d, .{ .single_file = true });
    const html = try Io.Dir.cwd().readFileAlloc(io, paths.html, alloc, .limited(16 * 1024 * 1024));

    const files_tab_idx = mem.find(u8, html, "class=\"ws-tab active\" data-ws-tab=\"files\">Files (1)") orelse return error.TestUnexpectedResult;
    const fns_tab_idx = mem.find(u8, html, "class=\"ws-tab\" data-ws-tab=\"functions\">Functions (1)") orelse return error.TestUnexpectedResult;
    try std.testing.expect(files_tab_idx < fns_tab_idx);
    try std.testing.expect(mem.find(u8, html, "class=\"ws-panel active\" data-ws-panel=\"files\"") != null);
    try std.testing.expect(mem.find(u8, html, "\"files\":[{\"path\":\"main.zig\",\"status\":\"modified\",\"added\":1,\"removed\":1,") != null);
    // Complete unchanged lines are preserved in the inline file chunk.
    try std.testing.expect(mem.find(u8, html, "// untouched header comment") != null);
    try std.testing.expect(mem.find(u8, html, "// untouched footer comment") != null);
    // The Files tab renders only diff context initially and exposes expand controls for hidden lines.
    try std.testing.expect(mem.find(u8, html, ".diff-expand{") != null);
    try std.testing.expect(mem.find(u8, html, "renderFileDiff(body, ops") != null);
}
