//! Exploration efficiency: how often files are read, how much of that is the
//! same range again (redundant, after an edit, after a compaction), repeated
//! searches, and which files were read then edited.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_data = @import("review_data.zig");
const review_rework = @import("review_rework.zig");
const review_types = @import("review_types.zig");

const Counter = std.array_hash_map.String(u32);

const Totals = struct {
    stats: review_types.ExplorationStats = .{},
    read_counts: Counter = .empty,
    exact_repeat_counts: Counter = .empty,
    grep_counts: Counter = .empty,
    edited_paths: Counter = .empty,
    grep_calls: u32 = 0,
};

/// Per-session state: reads are only "repeated" inside one session.
const SessionState = struct {
    last_read: std.StringHashMapUnmanaged(i64) = .empty,
    last_edit: std.StringHashMapUnmanaged(i64) = .empty,
    last_compaction: i64 = 0,
};

fn bump(arena: Allocator, counter: *Counter, key: []const u8) Allocator.Error!void {
    const entry = try counter.getOrPut(arena, key);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* += 1;
}

pub fn compute(arena: Allocator, sessions: []const review_data.Session) Allocator.Error!review_types.ExplorationStats {
    var totals: Totals = .{};
    for (sessions) |session| {
        var state: SessionState = .{};
        for (session.messages) |message| {
            switch (message.kind) {
                .compaction => state.last_compaction = message.time_ms,
                .assistant => for (message.tools) |tool| try noteTool(arena, &totals, &state, tool),
                else => {},
            }
        }
    }
    return finish(arena, &totals);
}

fn noteTool(arena: Allocator, totals: *Totals, state: *SessionState, tool: review_data.ToolCall) Allocator.Error!void {
    if (mem.eql(u8, tool.name, "read")) {
        if (tool.path.len > 0) try noteRead(arena, totals, state, tool);
    } else if (mem.eql(u8, tool.name, "grep")) {
        totals.grep_calls += 1;
        if (tool.pattern.len > 0) try bump(arena, &totals.grep_counts, tool.pattern);
    } else if (mem.eql(u8, tool.name, "edit") or mem.eql(u8, tool.name, "write")) {
        if (tool.path.len == 0) return;
        totals.stats.edit_calls += 1;
        try bump(arena, &totals.edited_paths, tool.path);
        try state.last_edit.put(arena, tool.path, tool.time_ms);
    }
}

fn noteRead(arena: Allocator, totals: *Totals, state: *SessionState, tool: review_data.ToolCall) Allocator.Error!void {
    const stats = &totals.stats;
    stats.read_calls += 1;
    try bump(arena, &totals.read_counts, tool.path);
    if (tool.offset == null and tool.limit == null) stats.full_file_reads += 1 else stats.range_reads += 1;
    if (tool.truncated) stats.truncated_reads += 1;
    stats.read_output_bytes += tool.output_bytes;

    const key = try review_rework.readKey(arena, tool);
    if (state.last_read.get(key)) |previous| {
        stats.exact_repeats += 1;
        try bump(arena, &totals.exact_repeat_counts, tool.path);
        if (state.last_compaction > previous) {
            stats.post_compaction_repeats += 1;
        } else if ((state.last_edit.get(tool.path) orelse 0) > previous) {
            stats.edited_repeats += 1;
        } else {
            stats.redundant_repeats += 1;
        }
    }
    try state.last_read.put(arena, key, tool.time_ms);
}

fn readOrder(_: void, left: review_types.RepeatedRead, right: review_types.RepeatedRead) bool {
    if (left.reads != right.reads) return left.reads > right.reads;
    return left.exact_repeats > right.exact_repeats;
}

fn grepOrder(_: void, left: review_types.GrepRepeat, right: review_types.GrepRepeat) bool {
    return left.calls > right.calls;
}

const top_limit = 10;

fn finish(arena: Allocator, totals: *Totals) Allocator.Error!review_types.ExplorationStats {
    var stats = totals.stats;
    stats.unique_read_paths = @intCast(totals.read_counts.count());
    stats.read_amplification = if (stats.unique_read_paths > 0)
        @as(f64, @floatFromInt(stats.read_calls)) / @as(f64, @floatFromInt(stats.unique_read_paths))
    else
        0;
    stats.grep_calls = totals.grep_calls;
    stats.unique_grep_patterns = @intCast(totals.grep_counts.count());
    stats.repeated_grep_patterns = totals.grep_calls -| stats.unique_grep_patterns;
    stats.unique_edited_files = @intCast(totals.edited_paths.count());
    for (totals.read_counts.keys()) |path| {
        if (totals.edited_paths.contains(path)) stats.files_read_then_edited += 1;
    }
    stats.files_read_never_edited = stats.unique_read_paths -| stats.files_read_then_edited;

    var reads: std.ArrayList(review_types.RepeatedRead) = .empty;
    for (totals.read_counts.keys(), totals.read_counts.values()) |path, count| {
        if (count > 1) try reads.append(arena, .{ .path = path, .reads = count, .exact_repeats = totals.exact_repeat_counts.get(path) orelse 0 });
    }
    mem.sort(review_types.RepeatedRead, reads.items, {}, readOrder);
    stats.top_repeated_reads = reads.items[0..@min(top_limit, reads.items.len)];

    var greps: std.ArrayList(review_types.GrepRepeat) = .empty;
    for (totals.grep_counts.keys(), totals.grep_counts.values()) |pattern, calls| {
        if (calls > 1) try greps.append(arena, .{ .pattern = pattern, .calls = calls });
    }
    mem.sort(review_types.GrepRepeat, greps.items, {}, grepOrder);
    stats.top_grep_patterns = greps.items[0..@min(top_limit, greps.items.len)];
    return stats;
}
