const std = @import("std");
const mem = std.mem;
const model = @import("model.zig");
const graph = @import("graph.zig");

const Model = model.Model;
const Gpa = model.Gpa;

pub const SourceSpan = struct {
    file: []const u8,
    source: []const u8,
    start_line: u32,
    end_line: u32,
};

pub const FnDiffStatus = enum {
    added,
    modified,
    removed,
    unchanged,
};

pub const FnCatalogEntry = struct {
    id: []const u8,
    file: []const u8,
    name: []const u8,
    parent: ?[]const u8 = null,
    line: u32 = 0,
    base_line: u32 = 0,
    status: FnDiffStatus = .unchanged,
    is_pub: bool = false,
    sig_changed: bool = false,
    body_changed: bool = false,
    cap_changed: bool = false,
    display_sig: []const u8 = "",
    base_display_sig: []const u8 = "",
    params: []const model.ParamInfo = &.{},
    base_params: []const model.ParamInfo = &.{},
    return_text: []const u8 = "",
    base_return_text: []const u8 = "",
    alloc: []const u8 = "",
    base_alloc: []const u8 = "",
    io: []const u8 = "",
    base_io: []const u8 = "",
    caller_count: u32 = 0,
    change_hash: u64 = 0,
    head_span: ?SourceSpan = null,
    base_span: ?SourceSpan = null,
};

pub const CallSiteInfo = struct {
    caller_id: []const u8,
    callee_id: []const u8,
    line: u32 = 0,
    edge: EdgeMark = .unchanged,
    receiver: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    call_line_text: []const u8 = "",
    result_usage: []const u8 = "",
};

pub const StructCatalogEntry = struct {
    name: []const u8,
    file: []const u8,
    line: u32 = 0,
    kind: ?StructChangeKind = null,
    members: []const ContractMember = &.{},
};

pub const FnRef = struct {
    id: []const u8 = "",
    file: []const u8,
    name: []const u8,
    parent: ?[]const u8 = null,
    line: u32,
    alloc: []const u8 = "",
    io: []const u8 = "",
    sig_changed: bool = false,
    body_changed: bool = false,
    cap_changed: bool = false,
};

pub const CallEdgeDiff = struct {
    caller_id: []const u8 = "",
    callee_id: []const u8 = "",
    caller_file: []const u8,
    caller_name: []const u8,
    callee_file: []const u8,
    callee_name: []const u8,
    line: u32,
    caller_alloc: []const u8 = "",
    caller_io: []const u8 = "",
    callee_alloc: []const u8 = "",
    callee_io: []const u8 = "",
};

pub const EdgeMark = enum { unchanged, added, removed };

pub const Neighbor = struct {
    id: []const u8 = "",
    file: []const u8,
    name: []const u8,
    line: u32,
    is_added_fn: bool = false,
    edge: EdgeMark = .unchanged,
    alloc: []const u8 = "",
    io: []const u8 = "",
    cap_changed: bool = false,
};

pub const FnNeighborhood = struct {
    callers: []const Neighbor = &.{},
    callees: []const Neighbor = &.{},
    caller_total: u32 = 0,
    callee_total: u32 = 0,
};

pub const StackNode = struct {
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
};

pub const CallStackDiff = struct {
    root_file: []const u8,
    root_name: []const u8,
    nodes: []StackNode,
    added_fn_count: u32,
    added_edge_count: u32,
    is_new_root: bool,
};

pub const FileEdgeDiff = struct {
    from: []const u8,
    to: []const u8,
    from_mod: ?[]const u8 = null,
    to_mod: ?[]const u8 = null,
};

pub const ModuleEdgeDiff = struct {
    from: []const u8,
    to: []const u8,
};

pub const MemberChange = struct {
    member: []const u8,
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
};

pub const MemberChangeKind = enum {
    unchanged,
    added,
    removed,
    retyped,
    default_changed,
    method_added,
    method_removed,
    signature_changed,
};

pub const ContractMember = struct {
    member: []const u8,
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
    change: MemberChangeKind = .unchanged,
};

pub const StructChangeKind = enum { added, removed, modified };

pub const StructChange = struct {
    name: []const u8,
    file: []const u8,
    line: u32 = 0,
    base_line: u32 = 0,
    head_type_idx: ?u32 = null,
    kind: StructChangeKind,
    added_fields: []const MemberChange = &.{},
    removed_fields: []const MemberChange = &.{},
    retyped_fields: []const MemberChange = &.{},
    default_changes: []const MemberChange = &.{},
    init_added: bool = false,
    init_removed: bool = false,
    deinit_added: bool = false,
    deinit_removed: bool = false,
    methods_added: []const MemberChange = &.{},
    methods_removed: []const MemberChange = &.{},
    methods_changed: []const MemberChange = &.{},
    /// Whole head struct in declaration order, with removed members appended.
    members: []const ContractMember = &.{},
    /// Whole head method list, with removed methods appended.
    method_members: []const ContractMember = &.{},

    pub fn hasChanges(self: *const StructChange) bool {
        return self.kind != .modified or
            self.added_fields.len > 0 or
            self.removed_fields.len > 0 or
            self.retyped_fields.len > 0 or
            self.default_changes.len > 0 or
            self.init_added or self.init_removed or
            self.deinit_added or self.deinit_removed or
            self.methods_added.len > 0 or
            self.methods_removed.len > 0 or
            self.methods_changed.len > 0;
    }
};

pub const CapDelta = enum { unchanged, added, removed, changed };

pub const CapabilityChange = struct {
    id: []const u8 = "",
    file: []const u8,
    name: []const u8,
    parent: ?[]const u8 = null,
    line: u32,
    alloc: CapDelta = .unchanged,
    io: CapDelta = .unchanged,
    alloc_before: []const u8 = "",
    alloc_after: []const u8 = "",
    io_before: []const u8 = "",
    io_after: []const u8 = "",
};

pub const FileDiffStatus = enum {
    unchanged,
    added,
    modified,
};

pub const FileDiffKind = enum {
    added,
    modified,
    removed,
};

pub const FileDiffEntry = struct {
    path: []const u8,
    status: FileDiffKind,
    base_source: ?[]const u8 = null,
    head_source: ?[]const u8 = null,
    added_lines: u32 = 0,
    removed_lines: u32 = 0,
    content_hash: u64 = 0,
};

pub const DiffReport = struct {
    base_label: []const u8,
    added_fns: std.ArrayList(FnRef) = .empty,
    modified_fns: std.ArrayList(FnRef) = .empty,
    removed_fns: std.ArrayList(FnRef) = .empty,
    changed_fn_ids: std.ArrayList([]const u8) = .empty,
    fn_catalog: std.StringHashMapUnmanaged(FnCatalogEntry) = .empty,
    call_sites: std.ArrayList(CallSiteInfo) = .empty,
    struct_catalog: std.StringHashMapUnmanaged(StructCatalogEntry) = .empty,
    added_calls: std.ArrayList(CallEdgeDiff) = .empty,
    removed_calls: std.ArrayList(CallEdgeDiff) = .empty,
    added_stacks: std.ArrayList(CallStackDiff) = .empty,
    removed_stacks: std.ArrayList(CallStackDiff) = .empty,
    added_files: std.ArrayList([]const u8) = .empty,
    removed_files: std.ArrayList([]const u8) = .empty,
    modified_files: std.ArrayList([]const u8) = .empty,
    file_diffs: std.ArrayList(FileDiffEntry) = .empty,
    added_file_edges: std.ArrayList(FileEdgeDiff) = .empty,
    removed_file_edges: std.ArrayList(FileEdgeDiff) = .empty,
    added_module_edges: std.ArrayList(ModuleEdgeDiff) = .empty,
    removed_module_edges: std.ArrayList(ModuleEdgeDiff) = .empty,
    struct_changes: []StructChange = &.{},
    capability_changes: []CapabilityChange = &.{},
    head_neighborhoods: std.StringHashMapUnmanaged(FnNeighborhood) = .empty,
    base_neighborhoods: std.StringHashMapUnmanaged(FnNeighborhood) = .empty,
    cap_changed_keys: std.StringHashMapUnmanaged(void) = .empty,
    struct_change_by_type: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    file_status: std.StringHashMapUnmanaged(FileDiffStatus) = .empty,
    added_edge_keys: std.StringHashMapUnmanaged(void) = .empty,

    focus_depth: u32 = 2,
    full_report: bool = false,
    focus: std.StringHashMapUnmanaged(void) = .empty,

    pub fn structChangeForType(self: *const DiffReport, type_idx: u32) ?*const StructChange {
        const idx = self.struct_change_by_type.get(type_idx) orelse return null;
        if (idx >= self.struct_changes.len) return null;
        return &self.struct_changes[idx];
    }

    pub fn fileStatus(self: *const DiffReport, file_path: []const u8) FileDiffStatus {
        return self.file_status.get(file_path) orelse .unchanged;
    }

    pub fn inFocus(self: *const DiffReport, file_path: []const u8) bool {
        return self.focus.contains(file_path);
    }

    pub fn hasAddedEdge(self: *const DiffReport, gpa: Gpa, from_path: []const u8, to_path: []const u8) bool {
        const key = gpa.print("{s}->{s}", .{ from_path, to_path }) catch return false;
        defer gpa.free(key);
        return self.added_edge_keys.contains(key);
    }
};

fn isTestOnlyFn(m: *const Model, f: model.FnInfo) bool {
    if (f.isTestOnly()) return true;
    return m.isTestRoot(m.fileLabel(f.file));
}

fn isTestOnlyType(m: *const Model, t: model.TypeInfo) bool {
    if (t.isTestOnly()) return true;
    return m.isTestRoot(m.fileLabel(t.file));
}

fn fnKey(gpa: Gpa, file_label: []const u8, fn_name: []const u8) ![]const u8 {
    return gpa.print("{s}::{s}", .{ file_label, fn_name });
}

/// Function identity that keeps same-named methods of different containers apart.
pub fn fnCapKey(gpa: Gpa, file_label: []const u8, parent: ?[]const u8, fn_name: []const u8) ![]const u8 {
    if (parent) |p| return gpa.print("{s}::{s}.{s}", .{ file_label, p, fn_name });
    return fnKey(gpa, file_label, fn_name);
}

fn buildFnIds(gpa: Gpa, m: *const Model) ![]const []const u8 {
    const ids = try gpa.alloc([]const u8, m.fns.items.len);
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer counts.deinit(gpa);
    for (m.fns.items, 0..) |f, idx| {
        const base = try fnCapKey(gpa, m.fileLabel(f.file), f.parent, f.name);
        const gop = try counts.getOrPut(gpa, base);
        if (!gop.found_existing) {
            gop.value_ptr.* = 1;
            ids[idx] = base;
        } else {
            gop.value_ptr.* += 1;
            ids[idx] = try gpa.print("{s}#{d}", .{ base, gop.value_ptr.* });
        }
    }
    return ids;
}

fn fnSourceSpan(m: *const Model, f: model.FnInfo) ?SourceSpan {
    if (f.file >= m.files.items.len) return null;
    const src = m.files.items[f.file].source;
    if (f.start >= f.end or f.end > src.len) return null;
    return .{
        .file = m.fileLabel(f.file),
        .source = src[f.start..f.end],
        .start_line = f.line,
        .end_line = if (f.end_line >= f.line) f.end_line else f.line,
    };
}

fn computeChangeHash(base_src: []const u8, head_src: []const u8, base_sig: []const u8, head_sig: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x5a6967446570);
    h.update(base_sig);
    h.update("\x00");
    h.update(head_sig);
    h.update("\x00");
    h.update(base_src);
    h.update("\x00");
    h.update(head_src);
    return h.final();
}

fn edgeKey(gpa: Gpa, from: []const u8, to: []const u8) ![]const u8 {
    return gpa.print("{s}->{s}", .{ from, to });
}

fn callIdKey(gpa: Gpa, caller_id: []const u8, callee_id: []const u8) ![]const u8 {
    return gpa.print("{s}->{s}", .{ caller_id, callee_id });
}

fn topModuleName(h: *const graph.Hierarchy, file_idx: u32) ?[]const u8 {
    if (file_idx >= h.file_groups.len) return null;
    var g_idx = h.file_groups[file_idx];
    if (g_idx == graph.root_group) return null;
    while (g_idx < h.groups.items.len) {
        const g = h.groups.items[g_idx];
        const p = g.parent orelse return null;
        if (p == graph.root_group) return g.name;
        g_idx = p;
    }
    return null;
}

pub const ComputeOptions = struct {
    focus_depth: u32 = 2,
    full_report: bool = false,
    extra_changed_files: []const []const u8 = &.{},
};

pub fn compute(
    gpa: Gpa,
    base_model: *const Model,
    base_h: *const graph.Hierarchy,
    head_model: *const Model,
    head_h: *const graph.Hierarchy,
    base_label: []const u8,
    opts: ComputeOptions,
) !DiffReport {
    var out = DiffReport{
        .base_label = base_label,
        .focus_depth = opts.focus_depth,
        .full_report = opts.full_report,
    };

    // 1. Files diff.
    var base_files: std.StringHashMapUnmanaged(u32) = .empty;
    var head_files: std.StringHashMapUnmanaged(u32) = .empty;
    for (base_model.files.items, 0..) |_, idx| {
        const label = base_model.fileLabel(@intCast(idx));
        try base_files.put(gpa, label, @intCast(idx));
    }
    for (head_model.files.items, 0..) |_, idx| {
        const label = head_model.fileLabel(@intCast(idx));
        try head_files.put(gpa, label, @intCast(idx));
        if (!base_files.contains(label)) {
            try out.added_files.append(gpa, label);
            try out.file_status.put(gpa, label, .added);
        }
    }
    for (base_model.files.items, 0..) |_, idx| {
        const label = base_model.fileLabel(@intCast(idx));
        if (!head_files.contains(label)) {
            try out.removed_files.append(gpa, label);
        }
    }

    // 2. Functions diff (using container-qualified, disambiguated IDs).
    const base_ids = try buildFnIds(gpa, base_model);
    const head_ids = try buildFnIds(gpa, head_model);

    var base_fn_set: std.StringHashMapUnmanaged(u32) = .empty;
    var head_fn_set: std.StringHashMapUnmanaged(u32) = .empty;
    for (base_model.fns.items, 0..) |f, idx| {
        if (isTestOnlyFn(base_model, f)) continue;
        try base_fn_set.put(gpa, base_ids[idx], @intCast(idx));
    }
    const head_fn_is_added = try gpa.alloc(bool, head_model.fns.items.len);
    @memset(head_fn_is_added, false);

    var changed_files: std.StringHashMapUnmanaged(void) = .empty;
    for (head_model.fns.items, 0..) |f, idx| {
        if (isTestOnlyFn(head_model, f)) continue;
        const fl = head_model.fileLabel(f.file);
        const k = head_ids[idx];
        try head_fn_set.put(gpa, k, @intCast(idx));
        if (!base_fn_set.contains(k)) {
            head_fn_is_added[idx] = true;
            try out.added_fns.append(gpa, .{
                .id = k,
                .file = fl,
                .name = f.name,
                .parent = f.parent,
                .line = f.line,
                .alloc = try capLabel(gpa, f, true),
                .io = try capLabel(gpa, f, false),
            });
            try changed_files.put(gpa, fl, {});
        }
    }
    for (base_model.fns.items, 0..) |f, idx| {
        if (isTestOnlyFn(base_model, f)) continue;
        const fl = base_model.fileLabel(f.file);
        const k = base_ids[idx];
        if (!head_fn_set.contains(k)) {
            try out.removed_fns.append(gpa, .{
                .id = k,
                .file = fl,
                .name = f.name,
                .parent = f.parent,
                .line = f.line,
                .alloc = try capLabel(gpa, f, true),
                .io = try capLabel(gpa, f, false),
            });
            try changed_files.put(gpa, fl, {});
        }
    }

    // 3. Call edges diff.
    var base_call_set: std.StringHashMapUnmanaged(void) = .empty;
    var head_call_set: std.StringHashMapUnmanaged(void) = .empty;
    for (base_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        if (isTestOnlyFn(base_model, base_model.fns.items[caller_idx]) or
            isTestOnlyFn(base_model, base_model.fns.items[callee_idx])) continue;
        const k = try callIdKey(gpa, base_ids[caller_idx], base_ids[callee_idx]);
        try base_call_set.put(gpa, k, {});
    }

    var added_call_set: std.StringHashMapUnmanaged(void) = .empty;
    for (head_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        const caller_fn = head_model.fns.items[caller_idx];
        const callee_fn = head_model.fns.items[callee_idx];
        if (isTestOnlyFn(head_model, caller_fn) or isTestOnlyFn(head_model, callee_fn)) continue;
        const caller_file = head_model.fileLabel(caller_fn.file);
        const callee_file = head_model.fileLabel(callee_fn.file);
        const k = try callIdKey(gpa, head_ids[caller_idx], head_ids[callee_idx]);
        const gop = try head_call_set.getOrPut(gpa, k);
        if (gop.found_existing) continue;
        if (!base_call_set.contains(k)) {
            try added_call_set.put(gpa, k, {});
            try out.added_calls.append(gpa, .{
                .caller_id = head_ids[caller_idx],
                .callee_id = head_ids[callee_idx],
                .caller_file = caller_file,
                .caller_name = caller_fn.name,
                .callee_file = callee_file,
                .callee_name = callee_fn.name,
                .line = call.line,
                .caller_alloc = try capLabel(gpa, caller_fn, true),
                .caller_io = try capLabel(gpa, caller_fn, false),
                .callee_alloc = try capLabel(gpa, callee_fn, true),
                .callee_io = try capLabel(gpa, callee_fn, false),
            });
            try changed_files.put(gpa, caller_file, {});
        }
    }

    var seen_removed_calls: std.StringHashMapUnmanaged(void) = .empty;
    for (base_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        const caller_fn = base_model.fns.items[caller_idx];
        const callee_fn = base_model.fns.items[callee_idx];
        if (isTestOnlyFn(base_model, caller_fn) or isTestOnlyFn(base_model, callee_fn)) continue;
        const caller_file = base_model.fileLabel(caller_fn.file);
        const callee_file = base_model.fileLabel(callee_fn.file);
        const k = try callIdKey(gpa, base_ids[caller_idx], base_ids[callee_idx]);
        if (seen_removed_calls.contains(k)) continue;
        try seen_removed_calls.put(gpa, k, {});
        if (!head_call_set.contains(k)) {
            try out.removed_calls.append(gpa, .{
                .caller_id = base_ids[caller_idx],
                .callee_id = base_ids[callee_idx],
                .caller_file = caller_file,
                .caller_name = caller_fn.name,
                .callee_file = callee_file,
                .callee_name = callee_fn.name,
                .line = call.line,
                .caller_alloc = try capLabel(gpa, caller_fn, true),
                .caller_io = try capLabel(gpa, caller_fn, false),
                .callee_alloc = try capLabel(gpa, callee_fn, true),
                .callee_io = try capLabel(gpa, callee_fn, false),
            });
            try changed_files.put(gpa, caller_file, {});
        }
    }

    // 4. File and module import graph diff.
    var base_file_edges: std.StringHashMapUnmanaged(FileEdgeDiff) = .empty;
    var head_file_edges: std.StringHashMapUnmanaged(FileEdgeDiff) = .empty;
    var base_mod_edges: std.StringHashMapUnmanaged(ModuleEdgeDiff) = .empty;
    var head_mod_edges: std.StringHashMapUnmanaged(ModuleEdgeDiff) = .empty;

    try collectImportEdges(gpa, base_model, base_h, &base_file_edges, &base_mod_edges);
    try collectImportEdges(gpa, head_model, head_h, &head_file_edges, &head_mod_edges);

    var it_hfe = head_file_edges.iterator();
    while (it_hfe.next()) |entry| {
        if (!base_file_edges.contains(entry.key_ptr.*)) {
            try out.added_file_edges.append(gpa, entry.value_ptr.*);
            try out.added_edge_keys.put(gpa, entry.key_ptr.*, {});
            try changed_files.put(gpa, entry.value_ptr.from, {});
        }
    }
    var it_bfe = base_file_edges.iterator();
    while (it_bfe.next()) |entry| {
        if (!head_file_edges.contains(entry.key_ptr.*)) {
            try out.removed_file_edges.append(gpa, entry.value_ptr.*);
            try changed_files.put(gpa, entry.value_ptr.from, {});
        }
    }

    var it_hme = head_mod_edges.iterator();
    while (it_hme.next()) |entry| {
        if (!base_mod_edges.contains(entry.key_ptr.*)) {
            try out.added_module_edges.append(gpa, entry.value_ptr.*);
        }
    }
    var it_bme = base_mod_edges.iterator();
    while (it_bme.next()) |entry| {
        if (!head_mod_edges.contains(entry.key_ptr.*)) {
            try out.removed_module_edges.append(gpa, entry.value_ptr.*);
        }
    }

    for (opts.extra_changed_files) |fl| {
        try changed_files.put(gpa, fl, {});
    }
    for (head_model.files.items, 0..) |hf, idx| {
        const label = head_model.fileLabel(@intCast(idx));
        if (base_files.get(label)) |bi| {
            if (!mem.eql(u8, base_model.files.items[bi].source, hf.source)) {
                try changed_files.put(gpa, label, {});
            }
        }
    }

    var it_cf = changed_files.keyIterator();
    while (it_cf.next()) |file_ptr| {
        const fl = file_ptr.*;
        if (head_files.contains(fl) and !out.file_status.contains(fl)) {
            try out.file_status.put(gpa, fl, .modified);
            try out.modified_files.append(gpa, fl);
        }
    }

    // 5. Capability and struct-contract changes.
    try computeCapabilityChanges(gpa, base_model, base_ids, head_model, head_ids, &out);
    try computeStructChanges(gpa, base_model, head_model, &out);
    // A struct contract change (field, default, method set) marks its file as
    // changed even when no function or import in it changed.
    for (out.struct_changes) |sc| {
        if (head_files.contains(sc.file) and !out.file_status.contains(sc.file)) {
            try out.file_status.put(gpa, sc.file, .modified);
            try out.modified_files.append(gpa, sc.file);
        }
    }

    // 5b. Modified functions (signature, body, or capability changes).
    for (head_model.fns.items, 0..) |hf, idx| {
        if (isTestOnlyFn(head_model, hf)) continue;
        const k = head_ids[idx];
        const base_idx = base_fn_set.get(k) orelse continue;
        const bf = base_model.fns.items[base_idx];
        const h_sig = hf.display_sig orelse hf.sig_text orelse hf.name;
        const b_sig = bf.display_sig orelse bf.sig_text orelse bf.name;
        const sig_changed = !mem.eql(u8, b_sig, h_sig) or bf.is_pub != hf.is_pub;
        const h_span = fnSourceSpan(head_model, hf);
        const b_span = fnSourceSpan(base_model, bf);
        const body_changed = if (h_span != null and b_span != null)
            !mem.eql(u8, b_span.?.source, h_span.?.source)
        else
            false;
        const cap_changed = out.cap_changed_keys.contains(k);
        if (sig_changed or body_changed or cap_changed) {
            const fl = head_model.fileLabel(hf.file);
            try out.modified_fns.append(gpa, .{
                .id = k,
                .file = fl,
                .name = hf.name,
                .parent = hf.parent,
                .line = hf.line,
                .alloc = try capLabel(gpa, hf, true),
                .io = try capLabel(gpa, hf, false),
                .sig_changed = sig_changed,
                .body_changed = body_changed,
                .cap_changed = cap_changed,
            });
            try changed_files.put(gpa, fl, {});
            if (head_files.contains(fl) and !out.file_status.contains(fl)) {
                try out.file_status.put(gpa, fl, .modified);
                try out.modified_files.append(gpa, fl);
            }
        }
    }

    // 5c. Focus set, built once every added/modified file is known: seed with added/modified head files, BFS forward over resolved imports up to focus_depth.
    const FocusItem = struct { idx: u32, depth: u32 };
    var focus_queue: std.ArrayList(FocusItem) = .empty;
    for (out.added_files.items) |fl| {
        if (head_files.get(fl)) |idx| {
            if (head_h.file_visible[idx] and !(try out.focus.getOrPut(gpa, fl)).found_existing) {
                try focus_queue.append(gpa, .{ .idx = idx, .depth = 0 });
            }
        }
    }
    for (out.modified_files.items) |fl| {
        if (head_files.get(fl)) |idx| {
            if (head_h.file_visible[idx] and !(try out.focus.getOrPut(gpa, fl)).found_existing) {
                try focus_queue.append(gpa, .{ .idx = idx, .depth = 0 });
            }
        }
    }
    var q_head: usize = 0;
    while (q_head < focus_queue.items.len) : (q_head += 1) {
        const cur = focus_queue.items[q_head];
        if (cur.depth >= opts.focus_depth) continue;
        for (head_model.files.items[cur.idx].imports.items) |imp| {
            if (imp.excluded) continue;
            const target = imp.resolved orelse continue;
            if (!head_h.file_visible[target]) continue;
            const target_label = head_model.fileLabel(target);
            if ((try out.focus.getOrPut(gpa, target_label)).found_existing) continue;
            try focus_queue.append(gpa, .{ .idx = target, .depth = cur.depth + 1 });
        }
    }

    // 6. Added call stacks & removed call stacks.
    try computeAddedCallStacks(gpa, head_model, head_ids, &base_fn_set, head_fn_is_added, &added_call_set, &out.added_stacks);
    try computeRemovedCallStacks(gpa, base_model, base_ids, &head_fn_set, &head_call_set, &out.removed_stacks);

    try fillStackCaps(gpa, head_model, head_ids, &out.cap_changed_keys, out.added_stacks.items);
    try fillStackCaps(gpa, base_model, base_ids, &out.cap_changed_keys, out.removed_stacks.items);
    try computeNeighborhoods(gpa, head_model, head_ids, .head, &head_fn_set, &base_fn_set, &added_call_set, &head_call_set, &out.cap_changed_keys, out.added_stacks.items, out.added_calls.items, &out.head_neighborhoods);
    try computeNeighborhoods(gpa, base_model, base_ids, .base, &base_fn_set, &head_fn_set, &added_call_set, &head_call_set, &out.cap_changed_keys, out.removed_stacks.items, out.removed_calls.items, &out.base_neighborhoods);

    // 7. Function catalog, call sites, and struct catalog for the inspector.
    try populateCatalogAndCallSites(
        gpa,
        base_model,
        base_ids,
        &base_fn_set,
        head_model,
        head_ids,
        &head_fn_set,
        &added_call_set,
        &head_call_set,
        &out,
    );
    try populateStructCatalog(gpa, head_model, &out);

    sortFnRefs(out.added_fns.items);
    sortFnRefs(out.modified_fns.items);
    sortFnRefs(out.removed_fns.items);
    sortFileEdges(out.added_file_edges.items);
    sortFileEdges(out.removed_file_edges.items);
    sortModEdges(out.added_module_edges.items);
    sortModEdges(out.removed_module_edges.items);
    mem.sort([]const u8, out.added_files.items, {}, lessStr);
    mem.sort([]const u8, out.removed_files.items, {}, lessStr);
    mem.sort([]const u8, out.modified_files.items, {}, lessStr);

    try populateFileDiffs(gpa, base_model, &base_files, head_model, &head_files, &out);

    return out;
}

fn collectImportEdges(
    gpa: Gpa,
    m: *const Model,
    h: *const graph.Hierarchy,
    file_edges: *std.StringHashMapUnmanaged(FileEdgeDiff),
    mod_edges: *std.StringHashMapUnmanaged(ModuleEdgeDiff),
) !void {
    for (m.files.items, 0..) |file, file_idx| {
        if (!h.file_visible[file_idx]) continue;
        const from_label = m.fileLabel(@intCast(file_idx));
        const from_mod = topModuleName(h, @intCast(file_idx));
        for (file.imports.items) |imp| {
            if (imp.excluded) continue;
            const target = imp.resolved orelse continue;
            if (!h.file_visible[target]) continue;
            const to_label = m.fileLabel(target);
            const to_mod = topModuleName(h, target);
            const fk = try edgeKey(gpa, from_label, to_label);
            try file_edges.put(gpa, fk, .{
                .from = from_label,
                .to = to_label,
                .from_mod = from_mod,
                .to_mod = to_mod,
            });

            if (from_mod) |fm| {
                if (to_mod) |tm| {
                    if (!mem.eql(u8, fm, tm)) {
                        const mk = try edgeKey(gpa, fm, tm);
                        try mod_edges.put(gpa, mk, .{ .from = fm, .to = tm });
                    }
                }
            }
        }
    }
}

fn computeAddedCallStacks(
    gpa: Gpa,
    head_model: *const Model,
    head_ids: []const []const u8,
    base_fn_set: *const std.StringHashMapUnmanaged(u32),
    head_fn_is_added: []const bool,
    added_call_set: *const std.StringHashMapUnmanaged(void),
    out_stacks: *std.ArrayList(CallStackDiff),
) !void {
    const nfns = head_model.fns.items.len;
    if (nfns == 0) return;

    // Reverse-reachability: which functions can reach an added function or an added call edge?
    const reaches_added = try gpa.alloc(bool, nfns);
    @memset(reaches_added, false);

    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(gpa);

    for (head_fn_is_added, 0..) |is_added, idx| {
        if (is_added) {
            reaches_added[idx] = true;
            try queue.append(gpa, @intCast(idx));
        }
    }
    for (head_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        if (isTestOnlyFn(head_model, head_model.fns.items[caller_idx]) or
            isTestOnlyFn(head_model, head_model.fns.items[callee_idx])) continue;
        const k = try callIdKey(gpa, head_ids[caller_idx], head_ids[callee_idx]);
        if (added_call_set.contains(k) and !reaches_added[caller_idx]) {
            reaches_added[caller_idx] = true;
            try queue.append(gpa, caller_idx);
        }
    }

    var q_head: usize = 0;
    while (q_head < queue.items.len) : (q_head += 1) {
        const cur = queue.items[q_head];
        for (head_model.fns.items[cur].callers.items) |caller_idx| {
            if (isTestOnlyFn(head_model, head_model.fns.items[caller_idx])) continue;
            if (!reaches_added[caller_idx]) {
                reaches_added[caller_idx] = true;
                try queue.append(gpa, caller_idx);
            }
        }
    }

    // Collect entry points that can reach added nodes/edges.
    var roots: std.ArrayList(u32) = .empty;
    defer roots.deinit(gpa);
    const is_root = try gpa.alloc(bool, nfns);
    @memset(is_root, false);

    for (head_model.fns.items, 0..) |f, idx| {
        if (!reaches_added[idx] or isTestOnlyFn(head_model, f)) continue;
        if (mem.eql(u8, f.name, "main") or (f.is_pub and f.callers.items.len == 0)) {
            is_root[idx] = true;
            try roots.append(gpa, @intCast(idx));
        }
    }
    // Fallback: if some added functions/calls are not reachable from main/0-caller pub fns,
    // include roots with 0 callers (e.g. private entry points) that reach added code.
    for (head_model.fns.items, 0..) |f, idx| {
        if (!reaches_added[idx] or is_root[idx] or isTestOnlyFn(head_model, f)) continue;
        if (f.callers.items.len == 0) {
            is_root[idx] = true;
            try roots.append(gpa, @intCast(idx));
        }
    }

    const max_stacks: usize = 120;
    const max_depth: usize = 20;
    const max_per_root: usize = 20;

    var seen_sigs: std.StringHashMapUnmanaged(void) = .empty;
    const on_path = try gpa.alloc(bool, nfns);
    @memset(on_path, false);

    var path_fns: std.ArrayList(u32) = .empty;
    defer path_fns.deinit(gpa);
    var path_edges: std.ArrayList(bool) = .empty;
    defer path_edges.deinit(gpa);

    for (roots.items) |root_idx| {
        if (out_stacks.items.len >= max_stacks) break;
        var root_count: usize = 0;
        const is_new_root = !base_fn_set.contains(head_ids[root_idx]);

        try dfsAddedStacks(
            gpa,
            head_model,
            head_ids,
            root_idx,
            root_idx,
            is_new_root,
            reaches_added,
            head_fn_is_added,
            added_call_set,
            on_path,
            &path_fns,
            &path_edges,
            &seen_sigs,
            out_stacks,
            &root_count,
            max_per_root,
            max_depth,
            max_stacks,
        );
    }

    mem.sort(CallStackDiff, out_stacks.items, {}, struct {
        fn less(_: void, a: CallStackDiff, b: CallStackDiff) bool {
            const sa = a.added_edge_count + a.added_fn_count;
            const sb = b.added_edge_count + b.added_fn_count;
            if (sa != sb) return sa > sb;
            return a.nodes.len > b.nodes.len;
        }
    }.less);
}

fn dfsAddedStacks(
    gpa: Gpa,
    m: *const Model,
    head_ids: []const []const u8,
    root_idx: u32,
    fn_idx: u32,
    is_new_root: bool,
    reaches_added: []const bool,
    head_fn_is_added: []const bool,
    added_call_set: *const std.StringHashMapUnmanaged(void),
    on_path: []bool,
    path_fns: *std.ArrayList(u32),
    path_edges: *std.ArrayList(bool),
    seen_sigs: *std.StringHashMapUnmanaged(void),
    out_stacks: *std.ArrayList(CallStackDiff),
    root_count: *usize,
    max_per_root: usize,
    max_depth: usize,
    max_stacks: usize,
) !void {
    if (out_stacks.items.len >= max_stacks or root_count.* >= max_per_root) return;
    if (path_fns.items.len >= max_depth) return;

    on_path[fn_idx] = true;
    try path_fns.append(gpa, fn_idx);
    defer {
        _ = path_fns.pop();
        on_path[fn_idx] = false;
    }

    var extended = false;
    const caller_fn = m.fns.items[fn_idx];

    for (caller_fn.call_sites.items) |call_idx| {
        if (out_stacks.items.len >= max_stacks or root_count.* >= max_per_root) break;
        const callee_idx = m.calls.items[call_idx].resolved orelse continue;
        if (on_path[callee_idx]) continue;
        if (!reaches_added[callee_idx] or isTestOnlyFn(m, m.fns.items[callee_idx])) continue;

        const ck = try callIdKey(gpa, head_ids[fn_idx], head_ids[callee_idx]);
        const is_added_edge = added_call_set.contains(ck);

        extended = true;
        try path_edges.append(gpa, is_added_edge);
        try dfsAddedStacks(
            gpa,
            m,
            head_ids,
            root_idx,
            callee_idx,
            is_new_root,
            reaches_added,
            head_fn_is_added,
            added_call_set,
            on_path,
            path_fns,
            path_edges,
            seen_sigs,
            out_stacks,
            root_count,
            max_per_root,
            max_depth,
            max_stacks,
        );
        _ = path_edges.pop();
    }

    if (!extended) {
        var added_fn_count: u32 = 0;
        var added_edge_count: u32 = 0;
        for (path_fns.items, 0..) |idx, i| {
            if (head_fn_is_added[idx]) added_fn_count += 1;
            if (i > 0 and path_edges.items[i - 1]) added_edge_count += 1;
        }
        if (added_fn_count == 0 and added_edge_count == 0) return;

        var sig_buf: std.ArrayList(u8) = .empty;
        for (path_fns.items, 0..) |idx, i| {
            if (i != 0) try sig_buf.appendSlice(gpa, "->");
            try sig_buf.appendSlice(gpa, head_ids[idx]);
        }
        const sig = try sig_buf.toOwnedSlice(gpa);
        if (seen_sigs.contains(sig)) return;
        try seen_sigs.put(gpa, sig, {});

        const nodes = try gpa.alloc(StackNode, path_fns.items.len);
        for (path_fns.items, 0..) |idx, i| {
            const f = m.fns.items[idx];
            nodes[i] = .{
                .id = head_ids[idx],
                .file = m.fileLabel(f.file),
                .name = f.name,
                .parent = f.parent,
                .line = f.line,
                .is_added_fn = head_fn_is_added[idx],
                .is_added_edge = if (i > 0) path_edges.items[i - 1] else false,
            };
        }

        const root_fn = m.fns.items[root_idx];
        try out_stacks.append(gpa, .{
            .root_file = m.fileLabel(root_fn.file),
            .root_name = root_fn.name,
            .nodes = nodes,
            .added_fn_count = added_fn_count,
            .added_edge_count = added_edge_count,
            .is_new_root = is_new_root,
        });
        root_count.* += 1;
    }
}

fn computeRemovedCallStacks(
    gpa: Gpa,
    base_model: *const Model,
    base_ids: []const []const u8,
    head_fn_set: *const std.StringHashMapUnmanaged(u32),
    head_call_set: *const std.StringHashMapUnmanaged(void),
    out_stacks: *std.ArrayList(CallStackDiff),
) !void {
    for (base_model.chains.items) |chain| {
        if (chain.nodes.len < 2) continue;
        var has_test_only = false;
        for (chain.nodes) |fn_idx| {
            if (isTestOnlyFn(base_model, base_model.fns.items[fn_idx])) {
                has_test_only = true;
                break;
            }
        }
        if (has_test_only) continue;
        var has_missing = false;
        const nodes = try gpa.alloc(StackNode, chain.nodes.len);
        for (chain.nodes, 0..) |fn_idx, i| {
            const f = base_model.fns.items[fn_idx];
            const fl = base_model.fileLabel(f.file);
            const fk = base_ids[fn_idx];
            const missing_fn = !head_fn_set.contains(fk);
            var missing_edge = false;
            if (i > 0) {
                const ck = try callIdKey(gpa, base_ids[chain.nodes[i - 1]], fk);
                missing_edge = !head_call_set.contains(ck);
            }
            if (missing_fn or missing_edge) has_missing = true;
            nodes[i] = .{
                .id = fk,
                .file = fl,
                .name = f.name,
                .parent = f.parent,
                .line = f.line,
                .is_added_fn = missing_fn,
                .is_added_edge = missing_edge,
            };
        }
        if (!has_missing) continue;
        const root_fn = base_model.fns.items[chain.root];
        try out_stacks.append(gpa, .{
            .root_file = base_model.fileLabel(root_fn.file),
            .root_name = root_fn.name,
            .nodes = nodes,
            .added_fn_count = 0,
            .added_edge_count = 0,
            .is_new_root = false,
        });
    }
}

fn capLabel(gpa: Gpa, f: model.FnInfo, allocator: bool) ![]const u8 {
    const needs = if (allocator) f.needs_allocator else f.needs_io;
    if (!needs) return "";
    const sig = if (allocator) f.sig_allocator else f.sig_io;
    const direct = if (allocator) f.direct_allocator else f.direct_io;
    const inherited = if (allocator) f.inherited_allocator else f.inherited_io;
    const source = if (allocator) f.alloc_source else f.io_source;
    var buf: std.ArrayList(u8) = .empty;
    if (sig) try buf.appendSlice(gpa, "param");
    if (direct) {
        if (buf.items.len > 0) try buf.append(gpa, '+');
        try buf.appendSlice(gpa, "direct");
    }
    if (inherited) {
        if (buf.items.len > 0) try buf.append(gpa, '+');
        try buf.appendSlice(gpa, "inherited");
    }
    if (buf.items.len == 0) {
        try buf.appendSlice(gpa, switch (source) {
            .field => "field",
            .local => "local",
            .global => "global",
            .param => "param",
            .inherited => "inherited",
            .none => "required",
        });
    }
    return buf.toOwnedSlice(gpa);
}

fn capDelta(before_needs: bool, after_needs: bool, before_label: []const u8, after_label: []const u8) CapDelta {
    if (!before_needs and !after_needs) return .unchanged;
    if (!before_needs) return .added;
    if (!after_needs) return .removed;
    if (!mem.eql(u8, before_label, after_label)) return .changed;
    return .unchanged;
}

fn computeCapabilityChanges(
    gpa: Gpa,
    base_model: *const Model,
    base_ids: []const []const u8,
    head_model: *const Model,
    head_ids: []const []const u8,
    out: *DiffReport,
) !void {
    var base_caps: std.StringHashMapUnmanaged(u32) = .empty;
    for (base_model.fns.items, 0..) |bf, idx| {
        if (isTestOnlyFn(base_model, bf)) continue;
        try base_caps.put(gpa, base_ids[idx], @intCast(idx));
    }

    var changes: std.ArrayList(CapabilityChange) = .empty;
    for (head_model.fns.items, 0..) |hf, idx| {
        if (isTestOnlyFn(head_model, hf)) continue;
        const fl = head_model.fileLabel(hf.file);
        const k = head_ids[idx];
        const base_idx = base_caps.get(k) orelse continue;
        const bf = base_model.fns.items[base_idx];

        const alloc_before = try capLabel(gpa, bf, true);
        const alloc_after = try capLabel(gpa, hf, true);
        const io_before = try capLabel(gpa, bf, false);
        const io_after = try capLabel(gpa, hf, false);
        const alloc_delta = capDelta(bf.needs_allocator, hf.needs_allocator, alloc_before, alloc_after);
        const io_delta = capDelta(bf.needs_io, hf.needs_io, io_before, io_after);
        if (alloc_delta == .unchanged and io_delta == .unchanged) continue;

        try changes.append(gpa, .{
            .id = k,
            .file = fl,
            .name = hf.name,
            .parent = hf.parent,
            .line = hf.line,
            .alloc = alloc_delta,
            .io = io_delta,
            .alloc_before = alloc_before,
            .alloc_after = alloc_after,
            .io_before = io_before,
            .io_after = io_after,
        });
        try out.cap_changed_keys.put(gpa, k, {});
    }
    mem.sort(CapabilityChange, changes.items, {}, struct {
        fn less(_: void, a: CapabilityChange, b: CapabilityChange) bool {
            const c = mem.order(u8, a.file, b.file);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    out.capability_changes = try changes.toOwnedSlice(gpa);
}

fn fieldLabel(gpa: Gpa, f: model.FieldInfo) ![]const u8 {
    if (mem.eql(u8, f.type_text, f.name)) return f.name;
    if (f.default_text) |d| return gpa.print("{s}: {s} = {s}", .{ f.name, f.type_text, d });
    return gpa.print("{s}: {s}", .{ f.name, f.type_text });
}

fn typeKey(gpa: Gpa, file_label: []const u8, name: []const u8) ![]const u8 {
    return gpa.print("{s}::{s}", .{ file_label, name });
}

fn findField(m: *const Model, t: model.TypeInfo, name: []const u8) ?model.FieldInfo {
    for (t.fields.items) |field_id| {
        const f = m.fields.items[field_id];
        if (mem.eql(u8, f.name, name)) return f;
    }
    return null;
}

fn methodSig(f: model.FnInfo) []const u8 {
    return f.sig_text orelse f.name;
}

fn methodBelongs(f: model.FnInfo, t: model.TypeInfo) bool {
    const parent = f.parent orelse return false;
    if (f.file != t.file or !mem.eql(u8, parent, t.name)) return false;
    if (t.end > t.start and (f.start < t.start or f.end > t.end)) return false;
    return true;
}

fn findMember(items: []const MemberChange, name: []const u8) ?MemberChange {
    for (items) |m| {
        if (mem.eql(u8, m.member, name)) return m;
    }
    return null;
}

fn collectTypeMethods(
    gpa: Gpa,
    m: *const Model,
    t: model.TypeInfo,
    out_names: *std.StringHashMapUnmanaged(void),
    out_sigs: *std.StringHashMapUnmanaged([]const u8),
) !void {
    for (m.fns.items) |f| {
        if (isTestOnlyFn(m, f)) continue;
        if (!methodBelongs(f, t)) continue;
        try out_names.put(gpa, f.name, {});
        try out_sigs.put(gpa, f.name, methodSig(f));
    }
}

fn fieldOverlap(
    head_model: *const Model,
    ht: model.TypeInfo,
    base_model: *const Model,
    bt: model.TypeInfo,
) u32 {
    var n: u32 = 0;
    for (ht.fields.items) |hid| {
        const hf = head_model.fields.items[hid];
        for (bt.fields.items) |bid| {
            if (mem.eql(u8, base_model.fields.items[bid].name, hf.name)) {
                n += 1;
                break;
            }
        }
    }
    return n;
}

const TypeMatches = struct {
    head: []?u32,
    base: []bool,
};

/// Pair same-named containers by field-name overlap so duplicate names in one
/// file do not get compared against the wrong declaration.
fn matchTypes(gpa: Gpa, base_model: *const Model, head_model: *const Model) !TypeMatches {
    const head_matches = try gpa.alloc(?u32, head_model.types.items.len);
    @memset(head_matches, null);
    const base_matched = try gpa.alloc(bool, base_model.types.items.len);
    @memset(base_matched, false);

    var head_groups: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    var base_groups: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    for (head_model.types.items, 0..) |t, idx| {
        if (isTestOnlyType(head_model, t)) continue;
        const k = try typeKey(gpa, head_model.fileLabel(t.file), t.name);
        const gop = try head_groups.getOrPut(gpa, k);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(gpa, @intCast(idx));
    }
    for (base_model.types.items, 0..) |t, idx| {
        if (isTestOnlyType(base_model, t)) continue;
        const k = try typeKey(gpa, base_model.fileLabel(t.file), t.name);
        const gop = try base_groups.getOrPut(gpa, k);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(gpa, @intCast(idx));
    }

    const Pair = struct { h: u32, b: u32, score: u32 };
    var it = head_groups.iterator();
    while (it.next()) |entry| {
        const hlist = entry.value_ptr.*;
        const blist = base_groups.get(entry.key_ptr.*) orelse continue;
        var pairs: std.ArrayList(Pair) = .empty;
        for (hlist.items) |hi| {
            for (blist.items) |bi| {
                const score = fieldOverlap(head_model, head_model.types.items[hi], base_model, base_model.types.items[bi]);
                if (score > 0) try pairs.append(gpa, .{ .h = hi, .b = bi, .score = score });
            }
        }
        mem.sort(Pair, pairs.items, {}, struct {
            fn less(_: void, a: Pair, b: Pair) bool {
                if (a.score != b.score) return a.score > b.score;
                if (a.h != b.h) return a.h < b.h;
                return a.b < b.b;
            }
        }.less);
        for (pairs.items) |p| {
            if (head_matches[p.h] != null or base_matched[p.b]) continue;
            head_matches[p.h] = p.b;
            base_matched[p.b] = true;
        }
        // Fieldless containers of the same name are matched in declaration order.
        for (hlist.items) |hi| {
            if (head_matches[hi] != null) continue;
            if (head_model.types.items[hi].fields.items.len != 0) continue;
            for (blist.items) |bi| {
                if (base_matched[bi]) continue;
                if (base_model.types.items[bi].fields.items.len != 0) continue;
                head_matches[hi] = bi;
                base_matched[bi] = true;
                break;
            }
        }
    }

    return .{ .head = head_matches, .base = base_matched };
}

fn computeStructChanges(
    gpa: Gpa,
    base_model: *const Model,
    head_model: *const Model,
    out: *DiffReport,
) !void {
    const type_matches = try matchTypes(gpa, base_model, head_model);
    const head_matches = type_matches.head;
    const base_matched = type_matches.base;

    var changes: std.ArrayList(StructChange) = .empty;

    for (head_model.types.items, 0..) |ht, head_idx| {
        if (isTestOnlyType(head_model, ht)) continue;
        const fl = head_model.fileLabel(ht.file);
        const base_idx = head_matches[head_idx];

        var sc = StructChange{
            .name = ht.name,
            .file = fl,
            .line = ht.line,
            .head_type_idx = @intCast(head_idx),
            .kind = if (base_idx == null) .added else .modified,
        };

        var added_fields: std.ArrayList(MemberChange) = .empty;
        var removed_fields: std.ArrayList(MemberChange) = .empty;
        var retyped_fields: std.ArrayList(MemberChange) = .empty;
        var default_changes: std.ArrayList(MemberChange) = .empty;
        var methods_added: std.ArrayList(MemberChange) = .empty;
        var methods_removed: std.ArrayList(MemberChange) = .empty;
        var methods_changed: std.ArrayList(MemberChange) = .empty;

        if (base_idx) |bi| {
            const bt = base_model.types.items[bi];
            sc.base_line = bt.line;
            sc.init_added = ht.has_init and !bt.has_init;
            sc.init_removed = !ht.has_init and bt.has_init;
            sc.deinit_added = ht.has_deinit and !bt.has_deinit;
            sc.deinit_removed = !ht.has_deinit and bt.has_deinit;

            for (ht.fields.items) |field_id| {
                const hf = head_model.fields.items[field_id];
                if (findField(base_model, bt, hf.name)) |bf| {
                    if (!mem.eql(u8, bf.type_text, hf.type_text)) {
                        try retyped_fields.append(gpa, .{ .member = hf.name, .before = bf.type_text, .after = hf.type_text });
                    }
                    const bd = bf.default_text orelse "";
                    const hd = hf.default_text orelse "";
                    if (!mem.eql(u8, bd, hd)) {
                        try default_changes.append(gpa, .{
                            .member = hf.name,
                            .before = if (bf.default_text) |x| x else null,
                            .after = if (hf.default_text) |x| x else null,
                        });
                    }
                } else {
                    try added_fields.append(gpa, .{ .member = hf.name, .after = try fieldLabel(gpa, hf) });
                }
            }
            for (bt.fields.items) |field_id| {
                const bf = base_model.fields.items[field_id];
                if (findField(head_model, ht, bf.name) == null) {
                    try removed_fields.append(gpa, .{ .member = bf.name, .before = try fieldLabel(gpa, bf) });
                }
            }

            var base_names: std.StringHashMapUnmanaged(void) = .empty;
            var base_sigs: std.StringHashMapUnmanaged([]const u8) = .empty;
            var head_names: std.StringHashMapUnmanaged(void) = .empty;
            var head_sigs: std.StringHashMapUnmanaged([]const u8) = .empty;
            try collectTypeMethods(gpa, base_model, bt, &base_names, &base_sigs);
            try collectTypeMethods(gpa, head_model, ht, &head_names, &head_sigs);

            var it_head_names = head_names.iterator();
            while (it_head_names.next()) |entry| {
                const nm = entry.key_ptr.*;
                if (!base_names.contains(nm)) {
                    try methods_added.append(gpa, .{ .member = nm, .after = head_sigs.get(nm).? });
                } else if (!mem.eql(u8, base_sigs.get(nm).?, head_sigs.get(nm).?)) {
                    try methods_changed.append(gpa, .{ .member = nm, .before = base_sigs.get(nm).?, .after = head_sigs.get(nm).? });
                }
            }
            var it_base_names = base_names.iterator();
            while (it_base_names.next()) |entry| {
                if (!head_names.contains(entry.key_ptr.*)) {
                    try methods_removed.append(gpa, .{ .member = entry.key_ptr.*, .before = base_sigs.get(entry.key_ptr.*).? });
                }
            }
        } else {
            for (ht.fields.items) |field_id| {
                const hf = head_model.fields.items[field_id];
                try added_fields.append(gpa, .{ .member = hf.name, .after = try fieldLabel(gpa, hf) });
            }
            var head_names: std.StringHashMapUnmanaged(void) = .empty;
            var head_sigs: std.StringHashMapUnmanaged([]const u8) = .empty;
            try collectTypeMethods(gpa, head_model, ht, &head_names, &head_sigs);
            var it_head_names = head_names.iterator();
            while (it_head_names.next()) |entry| {
                try methods_added.append(gpa, .{ .member = entry.key_ptr.*, .after = head_sigs.get(entry.key_ptr.*).? });
            }
        }

        var members: std.ArrayList(ContractMember) = .empty;
        var method_members: std.ArrayList(ContractMember) = .empty;
        if (base_idx != null) {
            for (ht.fields.items) |field_id| {
                const hf = head_model.fields.items[field_id];
                var cm = ContractMember{ .member = hf.name, .after = try fieldLabel(gpa, hf) };
                if (findMember(added_fields.items, hf.name) != null) {
                    cm.change = .added;
                } else if (findMember(retyped_fields.items, hf.name)) |rc| {
                    cm.change = .retyped;
                    cm.before = rc.before;
                    cm.after = rc.after;
                } else if (findMember(default_changes.items, hf.name)) |dc| {
                    cm.change = .default_changed;
                    cm.before = dc.before;
                    cm.after = dc.after;
                }
                try members.append(gpa, cm);
            }
            for (removed_fields.items) |rc| {
                try members.append(gpa, .{ .member = rc.member, .before = rc.before, .change = .removed });
            }
            for (head_model.fns.items) |mf| {
                if (!methodBelongs(mf, ht)) continue;
                var cm = ContractMember{ .member = mf.name, .after = methodSig(mf) };
                if (findMember(methods_added.items, mf.name) != null) {
                    cm.change = .method_added;
                } else if (findMember(methods_changed.items, mf.name)) |mc| {
                    cm.change = .signature_changed;
                    cm.before = mc.before;
                    cm.after = mc.after;
                }
                try method_members.append(gpa, cm);
            }
            for (methods_removed.items) |mc| {
                try method_members.append(gpa, .{ .member = mc.member, .before = mc.before, .change = .method_removed });
            }
        } else {
            for (ht.fields.items) |field_id| {
                const hf = head_model.fields.items[field_id];
                try members.append(gpa, .{ .member = hf.name, .after = try fieldLabel(gpa, hf), .change = .added });
            }
            for (head_model.fns.items) |mf| {
                if (!methodBelongs(mf, ht)) continue;
                try method_members.append(gpa, .{ .member = mf.name, .after = methodSig(mf), .change = .method_added });
            }
        }
        sc.members = try members.toOwnedSlice(gpa);
        sc.method_members = try method_members.toOwnedSlice(gpa);

        sc.added_fields = try added_fields.toOwnedSlice(gpa);
        sc.removed_fields = try removed_fields.toOwnedSlice(gpa);
        sc.retyped_fields = try retyped_fields.toOwnedSlice(gpa);
        sc.default_changes = try default_changes.toOwnedSlice(gpa);
        sc.methods_added = try methods_added.toOwnedSlice(gpa);
        sc.methods_removed = try methods_removed.toOwnedSlice(gpa);
        sc.methods_changed = try methods_changed.toOwnedSlice(gpa);

        if (sc.hasChanges()) try changes.append(gpa, sc);
    }

    for (base_model.types.items, 0..) |bt, base_idx| {
        if (isTestOnlyType(base_model, bt)) continue;
        if (base_matched[base_idx]) continue;
        const fl = base_model.fileLabel(bt.file);

        var removed_fields: std.ArrayList(MemberChange) = .empty;
        for (bt.fields.items) |field_id| {
            const bf = base_model.fields.items[field_id];
            try removed_fields.append(gpa, .{ .member = bf.name, .before = try fieldLabel(gpa, bf) });
        }
        var base_names: std.StringHashMapUnmanaged(void) = .empty;
        var base_sigs: std.StringHashMapUnmanaged([]const u8) = .empty;
        try collectTypeMethods(gpa, base_model, bt, &base_names, &base_sigs);
        var methods_removed: std.ArrayList(MemberChange) = .empty;
        var it_base_names = base_names.iterator();
        while (it_base_names.next()) |entry| {
            try methods_removed.append(gpa, .{ .member = entry.key_ptr.*, .before = base_sigs.get(entry.key_ptr.*).? });
        }
        const removed_fields_slice = try removed_fields.toOwnedSlice(gpa);
        const methods_removed_slice = try methods_removed.toOwnedSlice(gpa);
        var members: std.ArrayList(ContractMember) = .empty;
        for (removed_fields_slice) |rc| {
            try members.append(gpa, .{ .member = rc.member, .before = rc.before, .change = .removed });
        }
        var method_members: std.ArrayList(ContractMember) = .empty;
        for (methods_removed_slice) |mc| {
            try method_members.append(gpa, .{ .member = mc.member, .before = mc.before, .change = .method_removed });
        }
        try changes.append(gpa, .{
            .name = bt.name,
            .file = fl,
            .base_line = bt.line,
            .kind = .removed,
            .removed_fields = removed_fields_slice,
            .methods_removed = methods_removed_slice,
            .members = try members.toOwnedSlice(gpa),
            .method_members = try method_members.toOwnedSlice(gpa),
        });
    }

    mem.sort(StructChange, changes.items, {}, struct {
        fn less(_: void, a: StructChange, b: StructChange) bool {
            const c = mem.order(u8, a.file, b.file);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);

    out.struct_changes = try changes.toOwnedSlice(gpa);
    for (out.struct_changes, 0..) |sc, idx| {
        if (sc.head_type_idx) |ti| try out.struct_change_by_type.put(gpa, ti, @intCast(idx));
    }
}

fn buildNeighbor(
    gpa: Gpa,
    m: *const Model,
    fn_id: []const u8,
    f: model.FnInfo,
    edge: EdgeMark,
    is_added_fn: bool,
    cap_changed_keys: *const std.StringHashMapUnmanaged(void),
) !Neighbor {
    return .{
        .id = fn_id,
        .file = m.fileLabel(f.file),
        .name = f.name,
        .line = f.line,
        .is_added_fn = is_added_fn,
        .edge = edge,
        .alloc = try capLabel(gpa, f, true),
        .io = try capLabel(gpa, f, false),
        .cap_changed = cap_changed_keys.contains(fn_id),
    };
}

fn fillStackCaps(
    gpa: Gpa,
    m: *const Model,
    fn_ids: []const []const u8,
    cap_changed_keys: *const std.StringHashMapUnmanaged(void),
    stacks: []CallStackDiff,
) !void {
    var cap_map: std.StringHashMapUnmanaged(u32) = .empty;
    for (m.fns.items, 0..) |_, idx| {
        try cap_map.put(gpa, fn_ids[idx], @intCast(idx));
    }
    for (stacks) |*stack| {
        for (stack.nodes) |*n| {
            const k = if (n.id.len > 0) n.id else try fnCapKey(gpa, n.file, n.parent, n.name);
            const idx = cap_map.get(k) orelse continue;
            const f = m.fns.items[idx];
            n.id = fn_ids[idx];
            n.alloc = try capLabel(gpa, f, true);
            n.io = try capLabel(gpa, f, false);
            n.cap_changed = cap_changed_keys.contains(n.id);
        }
    }
}

const NeighborMode = enum { head, base };

fn computeNeighborhoodFor(
    gpa: Gpa,
    m: *const Model,
    fn_ids: []const []const u8,
    fn_idx: u32,
    mode: NeighborMode,
    other_fn_set: *const std.StringHashMapUnmanaged(u32),
    added_call_set: *const std.StringHashMapUnmanaged(void),
    head_call_set: *const std.StringHashMapUnmanaged(void),
    cap_changed_keys: *const std.StringHashMapUnmanaged(void),
) !FnNeighborhood {
    const max_neighbors: usize = 10;
    const f = m.fns.items[fn_idx];
    const self_id = fn_ids[fn_idx];
    var callers: std.ArrayList(Neighbor) = .empty;
    var seen_callers: std.StringHashMapUnmanaged(void) = .empty;
    var caller_total: u32 = 0;
    for (f.callers.items) |caller_idx| {
        const cf = m.fns.items[caller_idx];
        if (isTestOnlyFn(m, cf)) continue;
        const nk = fn_ids[caller_idx];
        if ((try seen_callers.getOrPut(gpa, nk)).found_existing) continue;
        const ck = try callIdKey(gpa, nk, self_id);
        const edge: EdgeMark = switch (mode) {
            .head => if (added_call_set.contains(ck)) .added else .unchanged,
            .base => if (head_call_set.contains(ck)) .unchanged else .removed,
        };
        const is_added = !other_fn_set.contains(nk);
        const cap_changed = cap_changed_keys.contains(nk);
        if (edge == .unchanged and !is_added and !cap_changed) continue;
        caller_total += 1;
        if (callers.items.len >= max_neighbors) continue;
        try callers.append(gpa, try buildNeighbor(gpa, m, nk, cf, edge, is_added, cap_changed_keys));
    }

    var callees: std.ArrayList(Neighbor) = .empty;
    var seen_callees: std.StringHashMapUnmanaged(void) = .empty;
    var callee_total: u32 = 0;
    for (f.call_sites.items) |call_idx| {
        const callee_idx = m.calls.items[call_idx].resolved orelse continue;
        const tf = m.fns.items[callee_idx];
        if (isTestOnlyFn(m, tf)) continue;
        const nk = fn_ids[callee_idx];
        if ((try seen_callees.getOrPut(gpa, nk)).found_existing) continue;
        const ck = try callIdKey(gpa, self_id, nk);
        const edge: EdgeMark = switch (mode) {
            .head => if (added_call_set.contains(ck)) .added else .unchanged,
            .base => if (head_call_set.contains(ck)) .unchanged else .removed,
        };
        const is_added = !other_fn_set.contains(nk);
        const cap_changed = cap_changed_keys.contains(nk);
        if (edge == .unchanged and !is_added and !cap_changed) continue;
        callee_total += 1;
        if (callees.items.len >= max_neighbors) continue;
        try callees.append(gpa, try buildNeighbor(gpa, m, nk, tf, edge, is_added, cap_changed_keys));
    }

    return .{
        .callers = try callers.toOwnedSlice(gpa),
        .callees = try callees.toOwnedSlice(gpa),
        .caller_total = caller_total,
        .callee_total = callee_total,
    };
}

fn computeNeighborhoods(
    gpa: Gpa,
    m: *const Model,
    fn_ids: []const []const u8,
    mode: NeighborMode,
    fn_set: *const std.StringHashMapUnmanaged(u32),
    other_fn_set: *const std.StringHashMapUnmanaged(u32),
    added_call_set: *const std.StringHashMapUnmanaged(void),
    head_call_set: *const std.StringHashMapUnmanaged(void),
    cap_changed_keys: *const std.StringHashMapUnmanaged(void),
    stacks: []const CallStackDiff,
    call_edges: []const CallEdgeDiff,
    out: *std.StringHashMapUnmanaged(FnNeighborhood),
) !void {
    for (stacks) |stack| {
        for (stack.nodes) |n| {
            const k = if (n.id.len > 0) n.id else try fnCapKey(gpa, n.file, n.parent, n.name);
            if (out.contains(k)) continue;
            const fn_idx = fn_set.get(k) orelse continue;
            const nb = try computeNeighborhoodFor(gpa, m, fn_ids, fn_idx, mode, other_fn_set, added_call_set, head_call_set, cap_changed_keys);
            try out.put(gpa, k, nb);
        }
    }
    for (call_edges) |c| {
        const endpoints = [_][]const u8{ c.caller_id, c.callee_id };
        for (endpoints) |k| {
            if (k.len == 0 or out.contains(k)) continue;
            const fn_idx = fn_set.get(k) orelse continue;
            const nb = try computeNeighborhoodFor(gpa, m, fn_ids, fn_idx, mode, other_fn_set, added_call_set, head_call_set, cap_changed_keys);
            try out.put(gpa, k, nb);
        }
    }
}

fn addCatalogEntry(
    gpa: Gpa,
    base_model: *const Model,
    base_fn_set: *const std.StringHashMapUnmanaged(u32),
    head_model: *const Model,
    head_fn_set: *const std.StringHashMapUnmanaged(u32),
    cap_changed_keys: *const std.StringHashMapUnmanaged(void),
    catalog: *std.StringHashMapUnmanaged(FnCatalogEntry),
    id: []const u8,
    status: FnDiffStatus,
    sig_changed: bool,
    body_changed: bool,
    cap_changed: bool,
) !void {
    if (catalog.contains(id)) return;
    const head_idx = head_fn_set.get(id);
    const base_idx = base_fn_set.get(id);
    if (head_idx == null and base_idx == null) return;

    var entry = FnCatalogEntry{
        .id = id,
        .file = "",
        .name = "",
        .status = status,
        .sig_changed = sig_changed,
        .body_changed = body_changed,
        .cap_changed = cap_changed or cap_changed_keys.contains(id),
    };
    if (head_idx) |hi| {
        const hf = head_model.fns.items[hi];
        entry.file = head_model.fileLabel(hf.file);
        entry.name = hf.name;
        entry.parent = hf.parent;
        entry.line = hf.line;
        entry.is_pub = hf.is_pub;
        entry.display_sig = hf.display_sig orelse hf.sig_text orelse hf.name;
        entry.params = hf.param_list;
        entry.return_text = hf.return_text orelse "";
        entry.alloc = try capLabel(gpa, hf, true);
        entry.io = try capLabel(gpa, hf, false);
        var caller_count: u32 = 0;
        for (hf.callers.items) |ci| {
            if (!isTestOnlyFn(head_model, head_model.fns.items[ci])) caller_count += 1;
        }
        entry.caller_count = caller_count;
        entry.head_span = fnSourceSpan(head_model, hf);
    }
    if (base_idx) |bi| {
        const bf = base_model.fns.items[bi];
        if (entry.file.len == 0) entry.file = base_model.fileLabel(bf.file);
        if (entry.name.len == 0) entry.name = bf.name;
        if (entry.parent == null) entry.parent = bf.parent;
        if (head_idx == null) entry.is_pub = bf.is_pub;
        entry.base_line = bf.line;
        entry.base_display_sig = bf.display_sig orelse bf.sig_text orelse bf.name;
        entry.base_params = bf.param_list;
        entry.base_return_text = bf.return_text orelse "";
        entry.base_alloc = try capLabel(gpa, bf, true);
        entry.base_io = try capLabel(gpa, bf, false);
        entry.base_span = fnSourceSpan(base_model, bf);
    }
    const base_src = if (entry.base_span) |s| s.source else "";
    const head_src = if (entry.head_span) |s| s.source else "";
    entry.change_hash = computeChangeHash(base_src, head_src, entry.base_display_sig, entry.display_sig);
    try catalog.put(gpa, id, entry);
}

fn populateCatalogAndCallSites(
    gpa: Gpa,
    base_model: *const Model,
    base_ids: []const []const u8,
    base_fn_set: *const std.StringHashMapUnmanaged(u32),
    head_model: *const Model,
    head_ids: []const []const u8,
    head_fn_set: *const std.StringHashMapUnmanaged(u32),
    added_call_set: *const std.StringHashMapUnmanaged(void),
    head_call_set: *const std.StringHashMapUnmanaged(void),
    out: *DiffReport,
) !void {
    for (out.added_fns.items) |f| {
        try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, f.id, .added, false, false, false);
        try out.changed_fn_ids.append(gpa, f.id);
    }
    for (out.modified_fns.items) |f| {
        try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, f.id, .modified, f.sig_changed, f.body_changed, f.cap_changed);
        try out.changed_fn_ids.append(gpa, f.id);
    }
    for (out.removed_fns.items) |f| {
        try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, f.id, .removed, false, false, false);
        try out.changed_fn_ids.append(gpa, f.id);
    }

    // Sort changed_fn_ids by file, then name for deterministic grouping.
    mem.sort([]const u8, out.changed_fn_ids.items, &out.fn_catalog, struct {
        fn less(cat: *const std.StringHashMapUnmanaged(FnCatalogEntry), a_id: []const u8, b_id: []const u8) bool {
            const a = cat.get(a_id) orelse return mem.order(u8, a_id, b_id) == .lt;
            const b = cat.get(b_id) orelse return mem.order(u8, a_id, b_id) == .lt;
            const fc = mem.order(u8, a.file, b.file);
            if (fc != .eq) return fc == .lt;
            return mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);

    // Add context functions referenced by call stacks and call edges.
    for (out.added_stacks.items) |stack| {
        for (stack.nodes) |n| {
            if (n.id.len > 0) try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, n.id, .unchanged, false, false, n.cap_changed);
        }
    }
    for (out.removed_stacks.items) |stack| {
        for (stack.nodes) |n| {
            if (n.id.len > 0) try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, n.id, .unchanged, false, false, n.cap_changed);
        }
    }
    for (out.added_calls.items) |c| {
        if (c.caller_id.len > 0) try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, c.caller_id, .unchanged, false, false, false);
        if (c.callee_id.len > 0) try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, c.callee_id, .unchanged, false, false, false);
    }
    for (out.removed_calls.items) |c| {
        if (c.caller_id.len > 0) try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, c.caller_id, .unchanged, false, false, false);
        if (c.callee_id.len > 0) try addCatalogEntry(gpa, base_model, base_fn_set, head_model, head_fn_set, &out.cap_changed_keys, &out.fn_catalog, c.callee_id, .unchanged, false, false, false);
    }

    // Collect call sites touching changed functions or diff stack edges.
    var stack_edge_set: std.StringHashMapUnmanaged(void) = .empty;
    for (out.added_stacks.items) |stack| {
        if (stack.nodes.len < 2) continue;
        for (0..stack.nodes.len - 1) |i| {
            try stack_edge_set.put(gpa, try callIdKey(gpa, stack.nodes[i].id, stack.nodes[i + 1].id), {});
        }
    }
    for (out.removed_stacks.items) |stack| {
        if (stack.nodes.len < 2) continue;
        for (0..stack.nodes.len - 1) |i| {
            try stack_edge_set.put(gpa, try callIdKey(gpa, stack.nodes[i].id, stack.nodes[i + 1].id), {});
        }
    }
    var changed_set: std.StringHashMapUnmanaged(void) = .empty;
    for (out.changed_fn_ids.items) |cid| try changed_set.put(gpa, cid, {});

    var seen_sites: std.StringHashMapUnmanaged(void) = .empty;
    for (head_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        if (isTestOnlyFn(head_model, head_model.fns.items[caller_idx]) or
            isTestOnlyFn(head_model, head_model.fns.items[callee_idx])) continue;
        const caller_id = head_ids[caller_idx];
        const callee_id = head_ids[callee_idx];
        const ck = try callIdKey(gpa, caller_id, callee_id);
        const is_added_edge = added_call_set.contains(ck);
        if (!is_added_edge and !stack_edge_set.contains(ck) and !changed_set.contains(caller_id) and !changed_set.contains(callee_id)) continue;
        const sk = try gpa.print("h:{s}->{s}:{d}", .{ caller_id, callee_id, call.line });
        if ((try seen_sites.getOrPut(gpa, sk)).found_existing) continue;
        try out.call_sites.append(gpa, .{
            .caller_id = caller_id,
            .callee_id = callee_id,
            .line = call.line,
            .edge = if (is_added_edge) .added else .unchanged,
            .receiver = call.receiver,
            .args = call.args,
            .call_line_text = call.call_line_text,
            .result_usage = call.result_usage,
        });
    }
    for (base_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        if (isTestOnlyFn(base_model, base_model.fns.items[caller_idx]) or
            isTestOnlyFn(base_model, base_model.fns.items[callee_idx])) continue;
        const caller_id = base_ids[caller_idx];
        const callee_id = base_ids[callee_idx];
        const ck = try callIdKey(gpa, caller_id, callee_id);
        if (head_call_set.contains(ck)) continue;
        if (!stack_edge_set.contains(ck) and !changed_set.contains(caller_id) and !changed_set.contains(callee_id)) continue;
        const sk = try gpa.print("b:{s}->{s}:{d}", .{ caller_id, callee_id, call.line });
        if ((try seen_sites.getOrPut(gpa, sk)).found_existing) continue;
        try out.call_sites.append(gpa, .{
            .caller_id = caller_id,
            .callee_id = callee_id,
            .line = call.line,
            .edge = .removed,
            .receiver = call.receiver,
            .args = call.args,
            .call_line_text = call.call_line_text,
            .result_usage = call.result_usage,
        });
    }
}

fn typeTextMentionsWord(text: []const u8, word: []const u8) bool {
    if (word.len == 0 or text.len < word.len) return false;
    var i: usize = 0;
    while (mem.findPos(u8, text, i, word)) |pos| {
        const before_ok = pos == 0 or (!std.ascii.isAlphanumeric(text[pos - 1]) and text[pos - 1] != '_');
        const end = pos + word.len;
        const after_ok = end == text.len or (!std.ascii.isAlphanumeric(text[end]) and text[end] != '_');
        if (before_ok and after_ok) return true;
        i = pos + 1;
    }
    return false;
}

fn populateStructCatalog(gpa: Gpa, head_model: *const Model, out: *DiffReport) !void {
    // Only include structs that are referenced in a catalog function's signature
    // (inputs/output) or that changed in struct_changes — keeps the inline
    // inspector payload small.
    var referenced_types: std.StringHashMapUnmanaged(void) = .empty;
    for (head_model.types.items) |ht| {
        if (isTestOnlyType(head_model, ht)) continue;
        var fit = out.fn_catalog.valueIterator();
        var used = false;
        while (fit.next()) |fn_entry| {
            if (typeTextMentionsWord(fn_entry.return_text, ht.name) or
                typeTextMentionsWord(fn_entry.base_return_text, ht.name))
            {
                used = true;
                break;
            }
            for (fn_entry.params) |p| {
                if (typeTextMentionsWord(p.type_text, ht.name)) {
                    used = true;
                    break;
                }
            }
            if (used) break;
            for (fn_entry.base_params) |p| {
                if (typeTextMentionsWord(p.type_text, ht.name)) {
                    used = true;
                    break;
                }
            }
            if (used) break;
        }
        if (used) try referenced_types.put(gpa, ht.name, {});
    }

    for (out.struct_changes) |sc| {
        if (!referenced_types.contains(sc.name)) continue;
        if (!out.struct_catalog.contains(sc.name)) {
            try out.struct_catalog.put(gpa, sc.name, .{
                .name = sc.name,
                .file = sc.file,
                .line = sc.line,
                .kind = sc.kind,
                .members = sc.members,
            });
        }
    }
    for (head_model.types.items) |ht| {
        if (isTestOnlyType(head_model, ht)) continue;
        if (!referenced_types.contains(ht.name)) continue;
        if (out.struct_catalog.contains(ht.name)) continue;
        var members: std.ArrayList(ContractMember) = .empty;
        for (ht.fields.items) |fid| {
            const hf = head_model.fields.items[fid];
            try members.append(gpa, .{
                .member = hf.name,
                .after = try fieldLabel(gpa, hf),
                .change = .unchanged,
            });
        }
        try out.struct_catalog.put(gpa, ht.name, .{
            .name = ht.name,
            .file = head_model.fileLabel(ht.file),
            .line = ht.line,
            .kind = null,
            .members = try members.toOwnedSlice(gpa),
        });
    }
}

fn splitSourceLines(gpa: Gpa, src: []const u8) ![]const []const u8 {
    if (src.len == 0) return &.{};
    const trimmed = if (src[src.len - 1] == '\n') src[0 .. src.len - 1] else src;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        try lines.append(gpa, line);
    }
    return try lines.toOwnedSlice(gpa);
}

const LineDiffCounts = struct {
    added: u32,
    removed: u32,
};

fn countLineDiff(gpa: Gpa, base_src: []const u8, head_src: []const u8) !LineDiffCounts {
    const base_lines = try splitSourceLines(gpa, base_src);
    defer gpa.free(base_lines);
    const head_lines = try splitSourceLines(gpa, head_src);
    defer gpa.free(head_lines);

    var prefix: usize = 0;
    while (prefix < base_lines.len and prefix < head_lines.len and
        mem.eql(u8, base_lines[prefix], head_lines[prefix])) : (prefix += 1)
    {}

    var base_end = base_lines.len;
    var head_end = head_lines.len;
    while (base_end > prefix and head_end > prefix and
        mem.eql(u8, base_lines[base_end - 1], head_lines[head_end - 1]))
    {
        base_end -= 1;
        head_end -= 1;
    }

    const a = base_lines[prefix..base_end];
    const b = head_lines[prefix..head_end];
    const m = a.len;
    const n = b.len;
    if (m == 0) return .{ .added = @intCast(n), .removed = 0 };
    if (n == 0) return .{ .added = 0, .removed = @intCast(m) };

    const max_d: usize = @min(m + n, 2000);
    const v_len = 2 * max_d + 3;
    const v = try gpa.alloc(isize, v_len);
    defer gpa.free(v);
    @memset(v, 0);
    const offset: isize = @intCast(max_d + 1);

    var d: usize = 0;
    while (d <= max_d) : (d += 1) {
        const di: isize = @intCast(d);
        var k: isize = -di;
        while (k <= di) : (k += 2) {
            var x: isize = if (k == -di or (k != di and v[@intCast(offset + k - 1)] < v[@intCast(offset + k + 1)]))
                v[@intCast(offset + k + 1)]
            else
                v[@intCast(offset + k - 1)] + 1;
            var y: isize = x - k;
            while (x < @as(isize, @intCast(m)) and y < @as(isize, @intCast(n)) and
                mem.eql(u8, a[@intCast(x)], b[@intCast(y)]))
            {
                x += 1;
                y += 1;
            }
            v[@intCast(offset + k)] = x;
            if (x >= @as(isize, @intCast(m)) and y >= @as(isize, @intCast(n))) {
                const added = (n + d - m) / 2;
                const removed = (m + d - n) / 2;
                return .{ .added = @intCast(added), .removed = @intCast(removed) };
            }
        }
    }

    return .{ .added = @intCast(n), .removed = @intCast(m) };
}

fn computeFileHash(status: FileDiffKind, base_src: ?[]const u8, head_src: ?[]const u8) u64 {
    var h = std.hash.Wyhash.init(0x66696c6564696666);
    h.update(@tagName(status));
    h.update("\x00");
    if (base_src) |b| h.update(b);
    h.update("\x00");
    if (head_src) |hd| h.update(hd);
    return h.final();
}

fn populateFileDiffs(
    gpa: Gpa,
    base_model: *const Model,
    base_files: *const std.StringHashMapUnmanaged(u32),
    head_model: *const Model,
    head_files: *const std.StringHashMapUnmanaged(u32),
    out: *DiffReport,
) !void {
    for (out.added_files.items) |path| {
        const head_src: ?[]const u8 = if (head_files.get(path)) |hi| head_model.files.items[hi].source else null;
        const lines = if (head_src) |s| try splitSourceLines(gpa, s) else &.{};
        defer if (head_src != null) gpa.free(lines);
        try out.file_diffs.append(gpa, .{
            .path = path,
            .status = .added,
            .base_source = null,
            .head_source = head_src,
            .added_lines = @intCast(lines.len),
            .removed_lines = 0,
            .content_hash = computeFileHash(.added, null, head_src),
        });
    }
    for (out.modified_files.items) |path| {
        const base_src: ?[]const u8 = if (base_files.get(path)) |bi| base_model.files.items[bi].source else null;
        const head_src: ?[]const u8 = if (head_files.get(path)) |hi| head_model.files.items[hi].source else null;
        const counts = try countLineDiff(gpa, base_src orelse "", head_src orelse "");
        try out.file_diffs.append(gpa, .{
            .path = path,
            .status = .modified,
            .base_source = base_src,
            .head_source = head_src,
            .added_lines = counts.added,
            .removed_lines = counts.removed,
            .content_hash = computeFileHash(.modified, base_src, head_src),
        });
    }
    for (out.removed_files.items) |path| {
        const base_src: ?[]const u8 = if (base_files.get(path)) |bi| base_model.files.items[bi].source else null;
        const lines = if (base_src) |s| try splitSourceLines(gpa, s) else &.{};
        defer if (base_src != null) gpa.free(lines);
        try out.file_diffs.append(gpa, .{
            .path = path,
            .status = .removed,
            .base_source = base_src,
            .head_source = null,
            .added_lines = 0,
            .removed_lines = @intCast(lines.len),
            .content_hash = computeFileHash(.removed, base_src, null),
        });
    }
    mem.sort(FileDiffEntry, out.file_diffs.items, {}, struct {
        fn less(_: void, a: FileDiffEntry, b: FileDiffEntry) bool {
            return mem.order(u8, a.path, b.path) == .lt;
        }
    }.less);
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return mem.order(u8, a, b) == .lt;
}

fn sortFnRefs(items: []FnRef) void {
    mem.sort(FnRef, items, {}, struct {
        fn less(_: void, a: FnRef, b: FnRef) bool {
            const c = mem.order(u8, a.file, b.file);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
}

fn sortFileEdges(items: []FileEdgeDiff) void {
    mem.sort(FileEdgeDiff, items, {}, struct {
        fn less(_: void, a: FileEdgeDiff, b: FileEdgeDiff) bool {
            const c = mem.order(u8, a.from, b.from);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.to, b.to) == .lt;
        }
    }.less);
}

fn sortModEdges(items: []ModuleEdgeDiff) void {
    mem.sort(ModuleEdgeDiff, items, {}, struct {
        fn less(_: void, a: ModuleEdgeDiff, b: ModuleEdgeDiff) bool {
            const c = mem.order(u8, a.from, b.from);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.to, b.to) == .lt;
        }
    }.less);
}

test "diff detects added function, call edge, call stack, and file import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    try base.files.append(alloc, .{ .path = "src/main.zig", .dir = "src", .source = "" });
    try base.fns.append(alloc, .{
        .name = "main",
        .file = 0,
        .line = 1,
        .end_line = 5,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 5,
        .is_pub = true,
        .has_doc = false,
    });
    const base_h = try graph.build(&base);

    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    try head.files.append(alloc, .{ .path = "src/main.zig", .dir = "src", .source = "" });
    try head.files.append(alloc, .{ .path = "src/mod/helper.zig", .dir = "src/mod", .source = "" });
    try head.files.items[0].imports.append(alloc, .{
        .raw = "mod/helper.zig",
        .resolved = 1,
        .line = 1,
    });
    try head.fns.append(alloc, .{
        .name = "main",
        .file = 0,
        .line = 1,
        .end_line = 6,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 6,
        .is_pub = true,
        .has_doc = false,
    });
    try head.fns.append(alloc, .{
        .name = "runHelper",
        .file = 1,
        .line = 10,
        .end_line = 20,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 10,
        .is_pub = true,
        .has_doc = false,
    });
    try head.calls.append(alloc, .{ .name = "runHelper", .receiver = null, .caller = 0, .resolved = 1, .line = 3 });
    try head.fns.items[0].call_sites.append(alloc, 0);
    try head.fns.items[1].callers.append(alloc, 0);
    const head_h = try graph.build(&head);

    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});
    try std.testing.expectEqual(@as(usize, 1), d.added_files.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_fns.items.len);
    try std.testing.expectEqualStrings("runHelper", d.added_fns.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), d.added_calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_file_edges.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_stacks.items.len);
    try std.testing.expectEqual(@as(usize, 2), d.added_stacks.items[0].nodes.len);
    try std.testing.expect(d.added_stacks.items[0].nodes[1].is_added_fn);
    try std.testing.expect(d.added_stacks.items[0].nodes[1].is_added_edge);
}

test "diff detects struct contract and capability changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    for ([_]*Model{ &base, &head }) |m| {
        try m.files.append(alloc, .{ .path = "src/thing.zig", .dir = "src", .source = "" });
    }

    // Base Widget: count: u16.
    try base.types.append(alloc, .{ .name = "Widget", .file = 0, .line = 1, .start = 0, .end = 100, .has_init = true });
    try base.fields.append(alloc, .{ .name = "count", .type_text = "u16", .container = "Widget", .file = 0, .line = 2 });
    try base.types.items[0].fields.append(alloc, 0);
    try base.fns.append(alloc, .{
        .name = "init",
        .parent = "Widget",
        .file = 0,
        .line = 4,
        .end_line = 6,
        .start = 10,
        .end = 40,
        .params = 1,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
    });
    try base.fns.append(alloc, .{
        .name = "top",
        .file = 0,
        .line = 10,
        .end_line = 12,
        .start = 50,
        .end = 80,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
    });

    // Head Widget: count: u32 = 3, label added; init gains an allocator; top gains an inherited one.
    try head.types.append(alloc, .{ .name = "Widget", .file = 0, .line = 1, .start = 0, .end = 100, .has_init = true });
    try head.fields.append(alloc, .{ .name = "count", .type_text = "u32", .container = "Widget", .file = 0, .line = 2, .default_text = "3" });
    try head.fields.append(alloc, .{ .name = "label", .type_text = "[]const u8", .container = "Widget", .file = 0, .line = 3, .default_text = "\"\"" });
    try head.types.items[0].fields.append(alloc, 0);
    try head.types.items[0].fields.append(alloc, 1);
    try head.fns.append(alloc, .{
        .name = "init",
        .parent = "Widget",
        .file = 0,
        .line = 4,
        .end_line = 6,
        .start = 10,
        .end = 40,
        .params = 2,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
        .sig_text = "init(Widget, Allocator) void",
        .sig_allocator = true,
        .direct_allocator = true,
        .needs_allocator = true,
        .alloc_source = .param,
    });
    try head.fns.append(alloc, .{
        .name = "top",
        .file = 0,
        .line = 10,
        .end_line = 12,
        .start = 50,
        .end = 80,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
        .inherited_allocator = true,
        .needs_allocator = true,
        .alloc_source = .inherited,
    });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 1), d.struct_changes.len);
    const sc = d.struct_changes[0];
    try std.testing.expectEqualStrings("Widget", sc.name);
    try std.testing.expectEqual(@as(usize, 1), sc.added_fields.len);
    try std.testing.expectEqualStrings("label", sc.added_fields[0].member);
    try std.testing.expectEqual(@as(usize, 1), sc.retyped_fields.len);
    try std.testing.expectEqualStrings("u16", sc.retyped_fields[0].before.?);
    try std.testing.expectEqualStrings("u32", sc.retyped_fields[0].after.?);
    try std.testing.expectEqual(@as(usize, 1), sc.default_changes.len);
    try std.testing.expectEqualStrings("3", sc.default_changes[0].after.?);
    try std.testing.expectEqual(@as(usize, 1), sc.methods_changed.len);

    try std.testing.expectEqual(@as(usize, 2), d.capability_changes.len);
    try std.testing.expectEqual(diffCapFor(&d, "init").?, .added);
    try std.testing.expectEqual(diffCapFor(&d, "top").?, .added);
}

test "diff ignores test-only type changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    for ([_]*Model{ &base, &head }) |m| {
        try m.files.append(alloc, .{ .path = "src/thing.zig", .dir = "src", .source = "" });
    }
    // Test-only fake whose field shape changes between base and head.
    try base.types.append(alloc, .{ .name = "FakeTransport", .file = 0, .line = 1, .start = 0, .end = 100, .test_refs = 1 });
    try base.fields.append(alloc, .{ .name = "count", .type_text = "u16", .container = "FakeTransport", .file = 0, .line = 2 });
    try base.types.items[0].fields.append(alloc, 0);
    try head.types.append(alloc, .{ .name = "FakeTransport", .file = 0, .line = 1, .start = 0, .end = 100, .test_refs = 1 });
    try head.fields.append(alloc, .{ .name = "count", .type_text = "u32", .container = "FakeTransport", .file = 0, .line = 2 });
    try head.fields.append(alloc, .{ .name = "extra", .type_text = "u32", .container = "FakeTransport", .file = 0, .line = 3 });
    try head.types.items[0].fields.append(alloc, 0);
    try head.types.items[0].fields.append(alloc, 1);

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});
    try std.testing.expectEqual(@as(usize, 0), d.struct_changes.len);
}

fn diffCapFor(d: *const DiffReport, name: []const u8) ?CapDelta {
    for (d.capability_changes) |c| {
        if (mem.eql(u8, c.name, name)) return c.alloc;
    }
    return null;
}

test "diff focus BFS keeps 2-hop forward imports and hides deeper or unrelated files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const files = [_][]const u8{ "src/a.zig", "src/b.zig", "src/c.zig", "src/d.zig", "src/e.zig" };
    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    for (files) |p| {
        try base.files.append(alloc, .{ .path = p, .dir = "src", .source = "" });
        try head.files.append(alloc, .{ .path = p, .dir = "src", .source = "" });
    }
    // Chain a -> b -> c -> d in both base and head; e is unrelated.
    try base.files.items[0].imports.append(alloc, .{ .raw = "b.zig", .resolved = 1, .line = 1 });
    try base.files.items[1].imports.append(alloc, .{ .raw = "c.zig", .resolved = 2, .line = 1 });
    try base.files.items[2].imports.append(alloc, .{ .raw = "d.zig", .resolved = 3, .line = 1 });
    try head.files.items[0].imports.append(alloc, .{ .raw = "b.zig", .resolved = 1, .line = 1 });
    try head.files.items[1].imports.append(alloc, .{ .raw = "c.zig", .resolved = 2, .line = 1 });
    try head.files.items[2].imports.append(alloc, .{ .raw = "d.zig", .resolved = 3, .line = 1 });

    // Change a.zig by adding a function in head.
    try head.fns.append(alloc, .{
        .name = "changedFn",
        .file = 0,
        .line = 1,
        .end_line = 3,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
    });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{ .focus_depth = 2 });

    try std.testing.expect(d.inFocus("src/a.zig"));
    try std.testing.expect(d.inFocus("src/b.zig"));
    try std.testing.expect(d.inFocus("src/c.zig"));
    try std.testing.expect(!d.inFocus("src/d.zig"));
    try std.testing.expect(!d.inFocus("src/e.zig"));
}

test "diff distinguishes same-named methods on different structs and detects body/signature changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const base_src = "pub fn init() Reader { return .{}; }\npub fn init() Writer { return .{}; }\n";
    const head_src = "pub fn init() Reader { return .{}; }\npub fn init(buf: []u8) !Writer { _ = buf; return .{}; }\n";

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    try base.files.append(alloc, .{ .path = "src/io.zig", .dir = "src", .source = base_src });
    try head.files.append(alloc, .{ .path = "src/io.zig", .dir = "src", .source = head_src });

    try base.fns.append(alloc, .{
        .name = "init",
        .parent = "Reader",
        .file = 0,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 36,
        .params = 0,
        .display_sig = "pub fn init() Reader",
        .return_text = "Reader",
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });
    try base.fns.append(alloc, .{
        .name = "init",
        .parent = "Writer",
        .file = 0,
        .line = 2,
        .end_line = 2,
        .start = 37,
        .end = 73,
        .params = 0,
        .display_sig = "pub fn init() Writer",
        .return_text = "Writer",
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });

    try head.fns.append(alloc, .{
        .name = "init",
        .parent = "Reader",
        .file = 0,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 36,
        .params = 0,
        .display_sig = "pub fn init() Reader",
        .return_text = "Reader",
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });
    try head.fns.append(alloc, .{
        .name = "init",
        .parent = "Writer",
        .file = 0,
        .line = 2,
        .end_line = 2,
        .start = 37,
        .end = 92,
        .params = 1,
        .display_sig = "pub fn init(buf: []u8) !Writer",
        .return_text = "!Writer",
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 0), d.added_fns.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.removed_fns.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.modified_fns.items.len);
    try std.testing.expectEqualStrings("src/io.zig::Writer.init", d.modified_fns.items[0].id);
    try std.testing.expect(d.modified_fns.items[0].sig_changed);
    try std.testing.expect(d.modified_fns.items[0].body_changed);
    const cat = d.fn_catalog.get("src/io.zig::Writer.init").?;
    try std.testing.expect(cat.head_span != null);
    try std.testing.expect(cat.base_span != null);
    try std.testing.expect(cat.change_hash != 0);
}

test "diff ignores test-only functions, test-root functions, and their calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    _ = try base.addFile("src/a.zig", "pub fn prod() void {}\n");
    _ = try base.addFile("src/unit_tests.zig", "");
    _ = try head.addFile("src/a.zig", "pub fn prod() void {}\nfn testHelper() void {}\n");
    _ = try head.addFile("src/unit_tests.zig", "pub fn suiteHelper() void {}\n");

    try base.fns.append(alloc, .{
        .name = "prod",
        .file = 0,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 21,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });
    try base.fns.append(alloc, .{
        .name = "oldTestHelper",
        .file = 0,
        .line = 2,
        .end_line = 2,
        .start = 0,
        .end = 0,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = false,
        .has_doc = false,
        .test_only = true,
    });

    try head.fns.append(alloc, .{
        .name = "prod",
        .file = 0,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 21,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });
    try head.fns.append(alloc, .{
        .name = "testHelper",
        .file = 0,
        .line = 2,
        .end_line = 2,
        .start = 22,
        .end = 45,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = false,
        .has_doc = false,
        .test_only = true,
    });
    try head.fns.append(alloc, .{
        .name = "inlineTestFn",
        .file = 0,
        .line = 3,
        .end_line = 3,
        .start = 0,
        .end = 0,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
        .in_test = true,
    });
    try head.fns.append(alloc, .{
        .name = "suiteHelper",
        .file = 1,
        .line = 1,
        .end_line = 1,
        .start = 0,
        .end = 28,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 1,
        .is_pub = true,
        .has_doc = false,
    });
    try head.calls.append(alloc, .{
        .name = "prod",
        .receiver = null,
        .line = 2,
        .caller = 1,
        .resolved = 0,
    });
    try head.fns.items[1].call_sites.append(alloc, 0);
    try head.fns.items[0].callers.append(alloc, 1);

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 0), d.added_fns.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.removed_fns.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.modified_fns.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.added_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.changed_fn_ids.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.call_sites.items.len);
}

test "diff focus includes files whose only change is a struct field default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    for ([_]*Model{ &base, &head }) |m| {
        try m.files.append(alloc, .{ .path = "src/thing.zig", .dir = "src", .source = "" });
        try m.files.append(alloc, .{ .path = "src/other.zig", .dir = "src", .source = "" });
        try m.types.append(alloc, .{ .name = "Widget", .file = 0, .line = 1, .start = 0, .end = 100 });
        try m.types.items[0].fields.append(alloc, 0);
    }
    try base.fields.append(alloc, .{ .name = "count", .type_text = "u32", .container = "Widget", .file = 0, .line = 2, .default_text = "1" });
    try head.fields.append(alloc, .{ .name = "count", .type_text = "u32", .container = "Widget", .file = 0, .line = 2, .default_text = "2" });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 1), d.struct_changes.len);
    try std.testing.expectEqual(@as(usize, 0), d.added_fns.items.len);
    try std.testing.expectEqual(@as(usize, 0), d.modified_fns.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.modified_files.items.len);
    try std.testing.expectEqual(FileDiffStatus.modified, d.fileStatus("src/thing.zig"));
    try std.testing.expect(d.inFocus("src/thing.zig"));
    try std.testing.expect(!d.inFocus("src/other.zig"));
    try std.testing.expectEqual(@as(u32, 1), d.focus.count());
}

test "diff focus includes files whose only change is a function body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    try base.files.append(alloc, .{ .path = "src/a.zig", .dir = "src", .source = "fn f() void { one(); }" });
    try head.files.append(alloc, .{ .path = "src/a.zig", .dir = "src", .source = "fn f() void { two(); }" });
    for ([_]*Model{ &base, &head }) |m| {
        try m.fns.append(alloc, .{
            .name = "f",
            .file = 0,
            .line = 1,
            .end_line = 1,
            .start = 0,
            .end = 22,
            .params = 0,
            .complexity = 1,
            .nesting = 0,
            .loc = 1,
            .is_pub = false,
            .has_doc = false,
        });
    }

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 1), d.modified_fns.items.len);
    try std.testing.expect(d.inFocus("src/a.zig"));
}

test "diff reports removing A.init while B.init remains and keeps their call edges apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    for ([_]*Model{ &base, &head }) |m| {
        try m.files.append(alloc, .{ .path = "src/a.zig", .dir = "src", .source = "" });
    }
    // Base: main, A.init, B.init; main calls both. Head: A.init removed.
    const names = [_]struct { name: []const u8, parent: ?[]const u8 }{
        .{ .name = "main", .parent = null },
        .{ .name = "init", .parent = "A" },
        .{ .name = "init", .parent = "B" },
    };
    for (names, 0..) |n, i| {
        const f = model.FnInfo{
            .name = n.name,
            .parent = n.parent,
            .file = 0,
            .line = @intCast(i + 1),
            .end_line = @intCast(i + 1),
            .start = 0,
            .end = 0,
            .params = 0,
            .complexity = 1,
            .nesting = 0,
            .loc = 1,
            .is_pub = true,
            .has_doc = false,
        };
        try base.fns.append(alloc, f);
        if (i != 1) try head.fns.append(alloc, f);
    }
    try base.calls.append(alloc, .{ .name = "init", .receiver = "A", .caller = 0, .resolved = 1, .line = 1 });
    try base.calls.append(alloc, .{ .name = "init", .receiver = "B", .caller = 0, .resolved = 2, .line = 1 });
    try head.calls.append(alloc, .{ .name = "init", .receiver = "B", .caller = 0, .resolved = 1, .line = 1 });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 0), d.added_fns.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.removed_fns.items.len);
    try std.testing.expectEqualStrings("A", d.removed_fns.items[0].parent.?);
    try std.testing.expectEqual(@as(usize, 1), d.removed_calls.items.len);
    try std.testing.expectEqualStrings("src/a.zig::main", d.removed_calls.items[0].caller_id);
    try std.testing.expectEqualStrings("src/a.zig::A.init", d.removed_calls.items[0].callee_id);
    try std.testing.expectEqual(@as(usize, 0), d.added_calls.items.len);
}

test "diff populates file_diffs for added, modified, and removed files with exact line counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };

    try base.files.append(alloc, .{ .path = "src/keep.zig", .dir = "src", .source = "const a = 1;\n" });
    try base.files.append(alloc, .{ .path = "src/mod.zig", .dir = "src", .source = "const a = 1;\nconst b = 2;\nconst c = 3;\n" });
    try base.files.append(alloc, .{ .path = "src/old.zig", .dir = "src", .source = "const old1 = 1;\nconst old2 = 2;\n" });

    try head.files.append(alloc, .{ .path = "src/add.zig", .dir = "src", .source = "const n1 = 1;\nconst n2 = 2;\nconst n3 = 3;\n" });
    try head.files.append(alloc, .{ .path = "src/keep.zig", .dir = "src", .source = "const a = 1;\n" });
    try head.files.append(alloc, .{ .path = "src/mod.zig", .dir = "src", .source = "const a = 1;\nconst b = 20;\nconst b2 = 21;\nconst c = 3;\n" });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});

    try std.testing.expectEqual(@as(usize, 3), d.file_diffs.items.len);

    // Sorted alphabetically by path: add.zig, mod.zig, old.zig (keep.zig is unchanged).
    try std.testing.expectEqualStrings("src/add.zig", d.file_diffs.items[0].path);
    try std.testing.expectEqual(FileDiffKind.added, d.file_diffs.items[0].status);
    try std.testing.expectEqual(@as(u32, 3), d.file_diffs.items[0].added_lines);
    try std.testing.expectEqual(@as(u32, 0), d.file_diffs.items[0].removed_lines);
    try std.testing.expect(d.file_diffs.items[0].base_source == null);
    try std.testing.expectEqualStrings("const n1 = 1;\nconst n2 = 2;\nconst n3 = 3;\n", d.file_diffs.items[0].head_source.?);

    try std.testing.expectEqualStrings("src/mod.zig", d.file_diffs.items[1].path);
    try std.testing.expectEqual(FileDiffKind.modified, d.file_diffs.items[1].status);
    try std.testing.expectEqual(@as(u32, 2), d.file_diffs.items[1].added_lines);
    try std.testing.expectEqual(@as(u32, 1), d.file_diffs.items[1].removed_lines);

    try std.testing.expectEqualStrings("src/old.zig", d.file_diffs.items[2].path);
    try std.testing.expectEqual(FileDiffKind.removed, d.file_diffs.items[2].status);
    try std.testing.expectEqual(@as(u32, 0), d.file_diffs.items[2].added_lines);
    try std.testing.expectEqual(@as(u32, 2), d.file_diffs.items[2].removed_lines);
    try std.testing.expect(d.file_diffs.items[2].head_source == null);
}
