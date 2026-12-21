//! Builds the `ReviewReport` of a range from loaded and priced sessions:
//! per-session metrics, totals, model mix, activities, exploration, labels,
//! experiments and the display strings a UI shows as they are.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_activity = @import("review_activity.zig");
const review_data = @import("review_data.zig");
const review_experiments = @import("review_experiments.zig");
const review_exploration = @import("review_exploration.zig");
const review_headlines = @import("review_headlines.zig");
const review_metrics = @import("review_metrics.zig");
const review_render_cost = @import("review_render_cost.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const day_ms: i64 = 24 * 60 * 60 * 1000;

pub const Inputs = struct {
    sessions: []const review_data.Session,
    range: review_time.Range,
    now_ms: i64,
    timezone: []const u8,
    quota: []const review_types.QuotaLine = &.{},
    labels: []const review_types.SessionLabel = &.{},
    done: []const review_types.DoneItem = &.{},
    notes: []const []const u8 = &.{},
};

fn byListUsd(_: void, left: review_types.SessionMetrics, right: review_types.SessionMetrics) bool {
    return left.list_usd > right.list_usd;
}

fn sessionFlags(arena: Allocator, session: review_types.SessionMetrics) Allocator.Error![]const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    const counted = [_]struct { count: u32, text: []const u8 }{
        .{ .count = session.redundant_reads, .text = "redundant reads" },
        .{ .count = session.repeated_commands, .text = "repeated commands" },
        .{ .count = session.failed_command_retries, .text = "failed retries" },
        .{ .count = session.failed_tool_calls, .text = "failed tools" },
        .{ .count = session.failed_commands, .text = "failed commands" },
        .{ .count = session.compactions, .text = "compactions" },
    };
    for (counted) |item| {
        if (item.count > 0) try flags.append(arena, try arena.print("{d} {s}", .{ item.count, item.text }));
    }
    if (session.span_ms >= day_ms) try flags.append(arena, "multi-day");
    if (session.inherited_messages > 0) try flags.append(arena, try arena.print("{d} inherited", .{session.inherited_messages}));
    if (session.unpriced_steps > 0) try flags.append(arena, try arena.print("{d} unpriced", .{session.unpriced_steps}));
    return flags.toOwnedSlice(arena);
}

fn withText(arena: Allocator, metrics: review_types.SessionMetrics) Allocator.Error!review_types.SessionMetrics {
    var session = metrics;
    session.active_text = try review_time.formatDuration(arena, session.active_ms);
    session.list_text = try review_time.formatMoney(arena, session.list_usd);
    session.flags = try sessionFlags(arena, session);
    return session;
}

fn sessionList(arena: Allocator, sessions: []const review_data.Session) Allocator.Error![]review_types.SessionMetrics {
    var list: std.ArrayList(review_types.SessionMetrics) = .empty;
    for (sessions) |session| {
        const metrics = try review_metrics.sessionMetrics(arena, session) orelse continue;
        try list.append(arena, try withText(arena, metrics));
    }
    mem.sort(review_types.SessionMetrics, list.items, {}, byListUsd);
    return list.toOwnedSlice(arena);
}

fn globalTiming(arena: Allocator, sessions: []const review_data.Session) Allocator.Error!review_metrics.Timing {
    var intervals: std.ArrayList(review_metrics.Interval) = .empty;
    for (sessions) |session| {
        if (!session.is_subagent) try review_metrics.collectIntervals(arena, &intervals, session.messages);
    }
    return review_metrics.timingOf(arena, intervals.items);
}

fn addTokens(target: *@import("types.zig").Tokens, source: @import("types.zig").Tokens) void {
    target.input += source.input;
    target.output += source.output;
    target.reasoning += source.reasoning;
    target.cache_read += source.cache_read;
    target.cache_write += source.cache_write;
}

fn totalsOf(arena: Allocator, sessions: []const review_types.SessionMetrics, timing: review_metrics.Timing) Allocator.Error!review_types.Totals {
    var totals: review_types.Totals = .{ .active_ms = timing.active_ms, .idle_ms = timing.idle_ms };
    for (sessions) |session| {
        if (session.is_subagent) totals.subagent_sessions += 1 else totals.sessions += 1;
        totals.user_turns += session.user_turns;
        totals.steps += session.steps;
        totals.free_model_calls += session.free_model_calls;
        totals.tool_calls += session.tool_calls;
        totals.failed_tool_calls += session.failed_tool_calls;
        totals.failed_commands += session.failed_commands;
        totals.compactions += session.compactions;
        totals.list_usd += session.list_usd;
        totals.unpriced_steps += session.unpriced_steps;
        if (session.has_edit) {
            totals.sessions_with_edit += 1;
            totals.pre_edit_usd += session.pre_edit_usd;
            totals.pre_edit_steps += session.pre_edit_steps;
        }
        addTokens(&totals.tokens, session.tokens);
    }
    totals.active_text = try review_time.formatDuration(arena, totals.active_ms);
    totals.idle_text = try review_time.formatDuration(arena, totals.idle_ms);
    totals.list_text = try review_time.formatMoney(arena, totals.list_usd);
    totals.tokens_text = try review_headlines.tokensText(arena, totals.tokens);
    totals.rates_text = try review_headlines.ratesText(arena, totals);
    return totals;
}

fn byModelValue(_: void, left: review_types.ModelMetrics, right: review_types.ModelMetrics) bool {
    if (left.list_usd != right.list_usd) return left.list_usd > right.list_usd;
    return left.steps > right.steps;
}

fn modelMix(arena: Allocator, sessions: []const review_data.Session) Allocator.Error![]review_types.ModelMetrics {
    var index: std.array_hash_map.String(usize) = .empty;
    var list: std.ArrayList(review_types.ModelMetrics) = .empty;
    for (sessions) |session| {
        for (session.messages) |message| {
            if (message.kind != .assistant) continue;
            const key = try review_data.modelKey(arena, message);
            const found = try index.getOrPut(arena, key);
            if (!found.found_existing) {
                found.value_ptr.* = list.items.len;
                try list.append(arena, .{ .key = key, .provider_id = message.provider_id, .model_id = message.model_id, .variant = message.variant });
            }
            const entry = &list.items[found.value_ptr.*];
            entry.steps += 1;
            addTokens(&entry.tokens, message.tokens);
            if (message.list_usd) |usd| entry.list_usd += usd else entry.unpriced_steps += 1;
        }
    }
    mem.sort(review_types.ModelMetrics, list.items, {}, byModelValue);
    for (list.items) |*entry| entry.list_text = try review_time.formatMoney(arena, entry.list_usd);
    return list.toOwnedSlice(arena);
}

const outcome_order = [_]review_types.LabelOutcome{ .abandoned, .explore, .rework, .useful };

fn findLabel(labels: []const review_types.SessionLabel, session_id: []const u8) ?review_types.SessionLabel {
    for (labels) |label| {
        if (mem.eql(u8, label.session_id, session_id)) return label;
    }
    return null;
}

const LabelRollup = struct { summary: []review_types.LabelSummary, unlabeled: u32 };

fn rollupLabels(arena: Allocator, sessions: []const review_types.SessionMetrics, labels: []const review_types.SessionLabel) Allocator.Error!LabelRollup {
    var summary: std.ArrayList(review_types.LabelSummary) = .empty;
    for (outcome_order) |outcome| {
        var entry: review_types.LabelSummary = .{ .outcome = outcome, .sessions = 0, .list_usd = 0 };
        for (sessions) |session| {
            const label = findLabel(labels, session.session_id) orelse continue;
            if (label.outcome != outcome) continue;
            entry.sessions += 1;
            entry.list_usd += session.list_usd;
        }
        if (entry.sessions == 0) continue;
        entry.list_text = try review_time.formatMoney(arena, entry.list_usd);
        try summary.append(arena, entry);
    }
    var unlabeled: u32 = 0;
    for (sessions) |session| {
        if (session.list_usd > 0 and findLabel(labels, session.session_id) == null) unlabeled += 1;
    }
    return .{ .summary = try summary.toOwnedSlice(arena), .unlabeled = unlabeled };
}

/// Compute the whole report. `inputs.sessions` must be priced.
pub fn build(arena: Allocator, inputs: Inputs) Allocator.Error!review_types.ReviewReport {
    const sessions = try sessionList(arena, inputs.sessions);
    const lists = try arena.alloc([]const review_types.ActivityMetrics, sessions.len);
    const tool_lists = try arena.alloc([]const review_types.ToolExpenditure, sessions.len);
    for (sessions, lists, tool_lists) |session, *activities, *tools| {
        activities.* = session.activities;
        tools.* = session.tools;
    }
    const rollup = try rollupLabels(arena, sessions, inputs.labels);
    var report: review_types.ReviewReport = .{
        .day = inputs.range.label,
        .timezone = inputs.timezone,
        .from_ms = inputs.range.from,
        .to_ms = inputs.range.to,
        .generated_at_ms = inputs.now_ms,
        .quota = inputs.quota,
        .totals = try totalsOf(arena, sessions, try globalTiming(arena, inputs.sessions)),
        .sessions = sessions,
        .models = try modelMix(arena, inputs.sessions),
        .activities = try review_activity.mergeActivities(arena, lists),
        .tools = try review_activity.mergeTools(arena, tool_lists),
        .exploration = try review_exploration.compute(arena, inputs.sessions),
        .labels = inputs.labels,
        .label_summary = rollup.summary,
        .unlabeled_sessions = rollup.unlabeled,
        .done = inputs.done,
        .notes = inputs.notes,
    };
    report.categories_text = try review_render_cost.categoriesText(arena, report);
    report.experiments = try review_experiments.suggest(arena, report);
    return report;
}
