//! "Experiments for tomorrow": rule-based suggestions from a finished report.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_format = @import("review_format.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const max_suggestions = 5;
const day_ms: i64 = 24 * 60 * 60 * 1000;
/// The provider whose weekly allowance the "low allowance" advice is about.
const go_provider_id = "opencode-go";

pub fn reasoningShare(totals: review_types.Totals) f64 {
    const completion = totals.tokens.output + totals.tokens.reasoning;
    if (completion == 0) return 0;
    return @as(f64, @floatFromInt(totals.tokens.reasoning)) / @as(f64, @floatFromInt(completion));
}

const Facts = struct {
    rework: bool,
    long_lived: bool,
    low_weekly: bool,
};

fn facts(report: review_types.ReviewReport) Facts {
    var result: Facts = .{ .rework = false, .long_lived = false, .low_weekly = false };
    for (report.sessions) |session| {
        if (session.redundant_reads > 2 or session.failed_command_retries > 1) result.rework = true;
        if (!session.is_subagent and session.span_ms >= day_ms) result.long_lived = true;
    }
    for (report.quota) |line| {
        if (!mem.eql(u8, line.provider_id, go_provider_id)) continue;
        if (line.window == .weekly and line.percent_remaining <= 20) result.low_weekly = true;
    }
    return result;
}

fn explorationSuggestions(arena: Allocator, list: *std.ArrayList([]const u8), stats: review_types.ExplorationStats) Allocator.Error!void {
    const explore_heavy = stats.read_calls > 0 and
        (stats.read_amplification > 2 or @as(f64, @floatFromInt(stats.full_file_reads)) / @as(f64, @floatFromInt(stats.read_calls)) > 0.5);
    if (stats.top_repeated_reads.len > 0) {
        const worst = stats.top_repeated_reads[0];
        if (worst.reads >= 10 and worst.exact_repeats == 0) {
            const name = try review_format.shortTitle(arena, review_format.lastComponents(worst.path, 2), 40);
            try list.append(arena, try arena.print("Use outline/smart_read for {s} instead of reading it in {d} separate ranges.", .{ name, worst.reads }));
        }
    }
    if (stats.top_grep_patterns.len > 0 and stats.top_grep_patterns[0].calls >= 5) {
        const pattern = review_format.firstChars(stats.top_grep_patterns[0].pattern, 30);
        try list.append(arena, try arena.print("Replace the repeated \"{s}\" grep with go_search or a symbol query.", .{pattern}));
    }
    if (explore_heavy) {
        try list.append(arena, "Use symbol navigation and outline/smart_read before full-file reads: gopls MCP (go_search, go_file_context, go_package_api, go_symbol_references) in Go modules.");
    }
    if (stats.redundant_repeats > 3) {
        try list.append(arena, "Use smart_read instead of read; when it reports unchanged, reuse the earlier content instead of re-reading the same path and range.");
    }
    if (stats.post_compaction_repeats > 5) {
        try list.append(arena, "After compaction, write a short working-set note (files, symbols, decisions) instead of re-reading the same files. smart_read reports compacted:true when the cache is no longer valid.");
    }
}

fn sessionSuggestions(arena: Allocator, list: *std.ArrayList([]const u8), report: review_types.ReviewReport) Allocator.Error!void {
    const found = facts(report);
    if (found.rework) try list.append(arena, "When a read or command repeats without an intervening edit, stop and re-plan instead of retrying.");
    if (found.low_weekly) try list.append(arena, "Weekly Go allowance is low: use free models for exploration and reserve paid models for implementation.");
    const reasoning = reasoningShare(report.totals);
    if (reasoning > 0.5) {
        const share = try review_time.formatPercent(arena, reasoning);
        try list.append(arena, try arena.print("Reasoning is {s} of completion tokens; try a lower reasoning variant for simple edits and exploration.", .{share}));
    }
    if (report.totals.compactions > 0) try list.append(arena, "Start a fresh session after the second compaction, or write a handoff note and continue there.");
    if (found.long_lived) try list.append(arena, "Close multi-day sessions at the end of each work block; leave a short handoff note for tomorrow.");
    if (report.totals.unpriced_steps > 0) try list.append(arena, "Add pricing for the unpriced models so their cost is visible next time.");
}

const fillers = [_][]const u8{
    "Label the top three sessions as useful/rework/abandoned; labels are the only reliable ground truth for waste.",
    "Compare active time per useful session next week, not raw token count.",
    "Try one session where you ask for a plan first, then execute in a fresh context.",
};

/// Up to five suggestions, topped up to three with general advice.
pub fn suggest(arena: Allocator, report: review_types.ReviewReport) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try explorationSuggestions(arena, &list, report.exploration);
    try sessionSuggestions(arena, &list, report);
    for (fillers) |filler| {
        if (list.items.len < 3) try list.append(arena, filler);
    }
    return list.items[0..@min(max_suggestions, list.items.len)];
}

test "suggestions are topped up to three" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report: review_types.ReviewReport = .{ .day = "d", .timezone = "UTC", .from_ms = 0, .to_ms = 1, .generated_at_ms = 1 };
    const items = try suggest(arena, report);
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expect(mem.startsWith(u8, items[0], "Label the top three"));
}

test "only the Go weekly allowance triggers the Go advice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: review_types.ReviewReport = .{ .day = "d", .timezone = "UTC", .from_ms = 0, .to_ms = 1, .generated_at_ms = 1 };
    const other = [_]review_types.QuotaLine{.{ .provider_id = "openai", .row_id = "openai.a.weekly", .label = "Weekly", .window = .weekly, .percent_remaining = 5, .read_at_ms = 1, .value_text = "5% left", .low = true }};
    report.quota = &other;
    for (try suggest(arena, report)) |item| try std.testing.expect(mem.find(u8, item, "Go allowance") == null);

    const go = [_]review_types.QuotaLine{.{ .provider_id = "opencode-go", .row_id = "opencode-go.weekly", .label = "Weekly", .window = .weekly, .percent_remaining = 5, .read_at_ms = 1, .value_text = "5% left", .low = true }};
    report.quota = &go;
    var found = false;
    for (try suggest(arena, report)) |item| found = found or mem.find(u8, item, "Go allowance") != null;
    try std.testing.expect(found);
}
