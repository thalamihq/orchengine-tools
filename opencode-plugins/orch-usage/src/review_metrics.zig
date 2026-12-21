//! Per-session numbers of the usage review: tokens, list value, active time,
//! failures and rework. Everything here works on already loaded and priced
//! messages (`review_data`), all inside the report range.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const pricing = @import("pricing.zig");
const review_activity = @import("review_activity.zig");
const review_data = @import("review_data.zig");
const review_rework = @import("review_rework.zig");
const review_types = @import("review_types.zig");
const types = @import("types.zig");

/// Two events further apart than this are not one stretch of activity.
pub const active_gap_ms: i64 = 10 * 60 * 1000;

/// Fill each assistant message's list value (null = unpriced) and free flag.
pub fn priceSessions(table: *const pricing.PriceTable, sessions: []review_data.Session) void {
    for (sessions) |session| {
        for (session.messages) |*message| {
            if (message.kind != .assistant) continue;
            message.free = pricing.isFree(message.provider_id, message.model_id);
            message.list_usd = if (message.free) 0 else pricing.apiCostUsd(table, message.provider_id, message.model_id, message.tokens, message.time_ms);
        }
    }
}

pub const Interval = struct { start: i64, end: i64 };

fn byStart(_: void, left: Interval, right: Interval) bool {
    return left.start < right.start;
}

pub const Timing = struct { active_ms: i64 = 0, idle_ms: i64 = 0, span_ms: i64 = 0 };

/// Merge intervals closer than `active_gap_ms`; active time is the merged
/// length, idle time the gaps between merged stretches.
pub fn timingOf(arena: Allocator, intervals: []Interval) Allocator.Error!Timing {
    if (intervals.len == 0) return .{};
    mem.sort(Interval, intervals, {}, byStart);
    var merged: std.ArrayList(Interval) = .empty;
    for (intervals) |interval| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            if (interval.start <= last.end + active_gap_ms) {
                last.end = @max(last.end, interval.end);
                continue;
            }
        }
        try merged.append(arena, interval);
    }
    var timing: Timing = .{};
    for (merged.items, 0..) |interval, i| {
        timing.active_ms += @max(0, interval.end - interval.start);
        if (i > 0) timing.idle_ms += @max(0, interval.start - merged.items[i - 1].end);
    }
    timing.span_ms = @max(0, merged.items[merged.items.len - 1].end - merged.items[0].start);
    return timing;
}

/// Intervals of assistant, user and compaction messages.
pub fn collectIntervals(arena: Allocator, list: *std.ArrayList(Interval), messages: []const review_data.Message) Allocator.Error!void {
    for (messages) |message| {
        switch (message.kind) {
            .assistant => try list.append(arena, .{ .start = message.time_ms, .end = @max(message.time_ms, message.completed_ms) }),
            .user, .compaction => try list.append(arena, .{ .start = message.time_ms, .end = message.time_ms }),
            .other => {},
        }
    }
}

fn percentile(arena: Allocator, values: []const u64, ratio: f64) Allocator.Error!u64 {
    if (values.len == 0) return 0;
    const sorted = try arena.dupe(u64, values);
    mem.sort(u64, sorted, {}, std.sort.asc(u64));
    const rank: usize = @intFromFloat(@ceil(@as(f64, @floatFromInt(sorted.len)) * ratio));
    return sorted[@min(sorted.len - 1, rank -| 1)];
}

fn addTokens(target: *types.Tokens, source: types.Tokens) void {
    target.input += source.input;
    target.output += source.output;
    target.reasoning += source.reasoning;
    target.cache_read += source.cache_read;
    target.cache_write += source.cache_write;
}

fn isEdit(tool: review_data.ToolCall) bool {
    return mem.eql(u8, tool.name, "edit") or mem.eql(u8, tool.name, "write");
}

fn hasEditTool(message: review_data.Message) bool {
    for (message.tools) |tool| {
        if (isEdit(tool)) return true;
    }
    return false;
}

const Counts = struct {
    user_turns: u32 = 0,
    compactions: u32 = 0,
    steps: u32 = 0,
    free_calls: u32 = 0,
    unpriced: u32 = 0,
    error_finishes: u32 = 0,
    list_usd: f64 = 0,
    last_ms: i64 = 0,
    tokens: types.Tokens = .{},
    reasoning_share: f64 = 0,
};

fn countMessages(messages: []const review_data.Message) Counts {
    var counts: Counts = .{};
    for (messages) |message| {
        counts.last_ms = @max(counts.last_ms, message.time_ms);
        switch (message.kind) {
            .user => counts.user_turns += 1,
            .compaction => counts.compactions += 1,
            .other => {},
            .assistant => {
                counts.steps += 1;
                if (message.free) counts.free_calls += 1;
                if (mem.eql(u8, message.finish, "error")) counts.error_finishes += 1;
                addTokens(&counts.tokens, message.tokens);
                if (message.list_usd) |usd| counts.list_usd += usd else counts.unpriced += 1;
            },
        }
    }
    const completion = counts.tokens.output + counts.tokens.reasoning;
    if (completion > 0) counts.reasoning_share = @as(f64, @floatFromInt(counts.tokens.reasoning)) / @as(f64, @floatFromInt(completion));
    return counts;
}

const PreEdit = struct { usd: f64 = 0, steps: u32 = 0, has_edit: bool = false };

fn preEdit(messages: []const review_data.Message) PreEdit {
    var result: PreEdit = .{};
    var steps: u32 = 0;
    var usd: f64 = 0;
    for (messages) |message| {
        if (message.kind != .assistant) continue;
        if (hasEditTool(message)) {
            result.has_edit = true;
            if (steps > 0) result = .{ .usd = usd, .steps = steps, .has_edit = true };
            return result;
        }
        steps += 1;
        usd += message.list_usd orelse 0;
    }
    return result;
}

fn sortedModels(arena: Allocator, messages: []const review_data.Message) Allocator.Error![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    outer: for (messages) |message| {
        if (message.kind != .assistant) continue;
        for (ids.items) |id| {
            if (mem.eql(u8, id, message.model_id)) continue :outer;
        }
        try ids.append(arena, message.model_id);
    }
    mem.sort([]const u8, ids.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return mem.order(u8, left, right) == .lt;
        }
    }.less);
    return ids.toOwnedSlice(arena);
}

fn contexts(arena: Allocator, messages: []const review_data.Message) Allocator.Error![]u64 {
    var list: std.ArrayList(u64) = .empty;
    for (messages) |message| {
        if (message.kind == .assistant) try list.append(arena, message.tokens.input + message.tokens.cache_read);
    }
    return list.toOwnedSlice(arena);
}

fn byTime(_: void, left: review_data.ToolCall, right: review_data.ToolCall) bool {
    return left.time_ms < right.time_ms;
}

/// All tool calls of the session in time order (stable).
fn toolTimeline(arena: Allocator, messages: []const review_data.Message) Allocator.Error![]review_data.ToolCall {
    var list: std.ArrayList(review_data.ToolCall) = .empty;
    for (messages) |message| try list.appendSlice(arena, message.tools);
    mem.sort(review_data.ToolCall, list.items, {}, byTime);
    return list.toOwnedSlice(arena);
}

fn countToolFailures(tools: []const review_data.ToolCall) struct { errors: u32, commands: u32 } {
    var errors: u32 = 0;
    var commands: u32 = 0;
    for (tools) |tool| {
        if (mem.eql(u8, tool.status, "error")) errors += 1;
        if (tool.isShell() and tool.failed()) commands += 1;
    }
    return .{ .errors = errors, .commands = commands };
}

/// Metrics of one session; null when it has no message in the range.
pub fn sessionMetrics(arena: Allocator, session: review_data.Session) Allocator.Error!?review_types.SessionMetrics {
    const messages = session.messages;
    if (messages.len == 0) return null;
    const counts = countMessages(messages);
    const tools = try toolTimeline(arena, messages);
    const failures = countToolFailures(tools);
    const rework = try review_rework.count(arena, tools);
    const largest = review_rework.largestOutput(tools);
    const ctx = try contexts(arena, messages);
    var intervals: std.ArrayList(Interval) = .empty;
    try collectIntervals(arena, &intervals, messages);
    const timing = try timingOf(arena, intervals.items);
    const breakdown = try review_activity.compute(arena, messages);
    const edit = preEdit(messages);
    var context_max: u64 = 0;
    for (ctx) |value| context_max = @max(context_max, value);

    return .{
        .session_id = session.id,
        .title = if (session.title.len > 0) session.title else "(untitled session)",
        .directory = session.directory,
        .is_subagent = session.is_subagent,
        .agent = session.agent,
        .models = try sortedModels(arena, messages),
        .active_ms = if (session.is_subagent) 0 else timing.active_ms,
        .idle_ms = if (session.is_subagent) 0 else timing.idle_ms,
        .span_ms = timing.span_ms,
        .user_turns = counts.user_turns,
        .steps = counts.steps,
        .free_model_calls = counts.free_calls,
        .tool_calls = @intCast(tools.len),
        .failed_tool_calls = failures.errors + counts.error_finishes,
        .failed_commands = failures.commands,
        .compactions = counts.compactions,
        .tokens = counts.tokens,
        .list_usd = counts.list_usd,
        .unpriced_steps = counts.unpriced,
        .context_p50 = try percentile(arena, ctx, 0.5),
        .context_p90 = try percentile(arena, ctx, 0.9),
        .context_max = context_max,
        .reasoning_share = counts.reasoning_share,
        .redundant_reads = rework.redundant_reads,
        .repeated_commands = rework.repeated_commands,
        .failed_command_retries = rework.failed_command_retries,
        .edited_files = rework.edited_files,
        .most_edited_file = rework.most_edited_file,
        .most_edited_file_count = rework.most_edited_file_count,
        .largest_tool_output_bytes = largest.bytes,
        .largest_tool_output_name = largest.name,
        .inherited_messages = session.inherited,
        .last_activity_ms = if (counts.last_ms > 0) counts.last_ms else null,
        .outcome = session.idle_outcome,
        .activities = breakdown.activities,
        .tools = breakdown.tools,
        .pre_edit_usd = edit.usd,
        .pre_edit_steps = edit.steps,
        .has_edit = edit.has_edit,
    };
}
