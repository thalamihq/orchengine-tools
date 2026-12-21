//! Compact plain-text rendering of a `ReviewReport` (`review report --text`),
//! meant for a TUI dialog.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const review_experiments = @import("review_experiments.zig");
const review_format = @import("review_format.zig");
const review_render_cost = @import("review_render_cost.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const Error = Allocator.Error || Io.Writer.Error;
const Report = review_types.ReviewReport;
const multi_day_ms: i64 = 26 * 60 * 60 * 1000;

fn ratio(numerator: anytype, denominator: anytype) f64 {
    if (denominator == 0) return 0;
    return @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator));
}

fn pct(arena: Allocator, value: f64) Allocator.Error![]const u8 {
    return review_time.formatPercent(arena, value);
}

pub fn text(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    try w.print("AI usage — {s} ({s})\n\n", .{ report.day, report.timezone });
    for (report.notes) |item| try w.print("⚠ {s}\n", .{item});
    if (report.notes.len > 0) try w.writeByte('\n');
    try quota(w, report);
    try summary(arena, w, report);
    try tokens(arena, w, report);
    try topSessions(arena, w, report);
    try models(w, report);
    try leaks(arena, w, report);
    try w.writeAll("Experiments\n");
    for (report.experiments) |item| try w.print("  {s}\n", .{item});
}

fn quota(w: *Io.Writer, report: Report) Error!void {
    try w.writeAll("Quota\n");
    if (report.quota.len == 0) try w.writeAll("  unavailable (run orch-usage quota --record)\n");
    for (report.quota) |line| {
        try w.print("  {s}{s}{s}: {s}", .{ line.label, if (line.account.len > 0) " · " else "", line.account, line.value_text });
        if (line.detail_text.len > 0) try w.print("  {s}", .{line.detail_text});
        try w.writeAll(if (line.low) "  ⚠\n" else "\n");
    }
    try w.writeByte('\n');
}

fn summary(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const totals = report.totals;
    const elapsed = @max(1, @min(report.to_ms, report.generated_at_ms) - report.from_ms);
    try w.writeAll(if (report.to_ms - report.from_ms > multi_day_ms) "Range\n" else "Day\n");
    try w.print("  {d} sessions", .{totals.sessions});
    if (totals.subagent_sessions > 0) try w.print(" (+{d} subagents)", .{totals.subagent_sessions});
    try w.print(" · {d} prompts · {d} steps · {d} tool calls\n", .{ totals.user_turns, totals.steps, totals.tool_calls });
    try w.print("  Free-model calls: {d}", .{totals.free_model_calls});
    if (totals.steps > 0) try w.print(" ({s} of steps)", .{try pct(arena, ratio(totals.free_model_calls, totals.steps))});
    try w.writeByte('\n');
    try w.print("  Active {s} of {s} ({s}) · inactive {s}\n", .{
        totals.active_text,
        try review_time.formatDuration(arena, elapsed),
        try pct(arena, ratio(totals.active_ms, elapsed)),
        totals.idle_text,
    });
    try w.print("  Failures: {d} tool errors · {d} command failures\n", .{ totals.failed_tool_calls, totals.failed_commands });
    if (report.done.len > 0) try w.print("  Done: {d} item(s) in this range\n", .{report.done.len});
    try w.print("  List value {s} · input {d:.2}M · cache read {d:.1}M\n", .{
        totals.list_text,
        @as(f64, @floatFromInt(totals.tokens.input)) / 1e6,
        @as(f64, @floatFromInt(totals.tokens.cache_read)) / 1e6,
    });
    try w.print("  {d:.1} steps/prompt · {d:.1} tool calls/step · {s} reasoning\n", .{
        ratio(totals.steps, totals.user_turns),
        ratio(totals.tool_calls, totals.steps),
        try pct(arena, review_experiments.reasoningShare(totals)),
    });
    if (totals.unpriced_steps > 0) try w.print("  ⚠ {d} unpriced steps\n", .{totals.unpriced_steps});
    try w.writeByte('\n');
}

const short_names = [_][]const u8{ "Read", "Analyze", "Write", "Fix", "Verify", "Plan", "Ask", "Other" };

fn tokens(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    var active = false;
    for (report.activities) |item| active = active or item.steps > 0;
    if (!active) return;
    const cost = review_render_cost;
    try w.writeAll("Where tokens went\n");
    try w.print("  Understanding {s} · Writing {s} · Repair {s} · Planning {s} · Other {s}\n", .{
        try pct(arena, cost.share(report, .exploration) + cost.share(report, .analysis)),
        try pct(arena, cost.share(report, .writing)),
        try pct(arena, cost.share(report, .fixing) + cost.share(report, .verification)),
        try pct(arena, cost.share(report, .planning)),
        try pct(arena, cost.share(report, .interaction) + cost.share(report, .other)),
    });
    try w.writeAll("  ");
    var first = true;
    for (report.activities) |item| {
        if (item.steps <= 0) continue;
        try w.print("{s}{s} {s}", .{ if (first) "" else " · ", short_names[@backingInt(item.key)], try pct(arena, item.share) });
        first = false;
    }
    try w.writeByte('\n');
    try repairLine(arena, w, report);
    try tokensTail(arena, w, report);
}

fn repairLine(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const cost = review_render_cost;
    try w.print("  Fix+verify {s}", .{try pct(arena, cost.share(report, .fixing) + cost.share(report, .verification))});
    for (report.tools[0..@min(3, report.tools.len)], 0..) |tool, i| {
        try w.print("{s}{s} {s}", .{ if (i == 0) " · top tools: " else " · ", tool.name, try pct(arena, tool.share) });
    }
    try w.writeByte('\n');
}

fn tokensTail(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const cost = review_render_cost;
    const writing = cost.activityUsd(report, .writing);
    const reading = cost.activityUsd(report, .exploration) + cost.activityUsd(report, .analysis);
    const read_per = if (writing > 0) try review_time.formatMoney(arena, reading / writing) else "n/a";
    const verify_per = if (writing > 0) try review_time.formatMoney(arena, cost.activityUsd(report, .verification) / writing) else "n/a";
    try w.print("  Read+analyze per $1 write {s} · verify per $1 write {s} · pre-edit {s}\n", .{ read_per, verify_per, try pct(arena, cost.preEditShare(report)) });
    const stats = report.exploration;
    if (stats.read_calls > 0) {
        try w.print("  Reads {d}/{d} files ({d:.1}x) · {d} redundant · {d} post-compaction · {s} full-file\n", .{
            stats.read_calls,
            stats.unique_read_paths,
            stats.read_amplification,
            stats.redundant_repeats,
            stats.post_compaction_repeats,
            try pct(arena, ratio(stats.full_file_reads, stats.read_calls)),
        });
    }
    const spots = try cost.hotspots(arena, report);
    if (spots.len > 0 and spots[0].total > 0) {
        try w.print("  Fix hotspot: {s} — {s} fix+verify, {d} failed commands\n", .{
            try review_format.shortTitle(arena, spots[0].session.title, 46),
            try review_time.formatMoney(arena, spots[0].total),
            spots[0].session.failed_commands,
        });
    }
    try w.writeByte('\n');
}

fn firstFlags(arena: Allocator, flags: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (flags[0..@min(3, flags.len)], 0..) |flag, i| {
        if (i > 0) try out.appendSlice(arena, "; ");
        try out.appendSlice(arena, flag);
    }
    return out.toOwnedSlice(arena);
}

fn topSessions(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    var shown: usize = 0;
    for (report.sessions) |session| {
        if (session.list_usd <= 0) continue;
        if (shown == 3) break;
        if (shown == 0) try w.writeAll("Top by list value\n");
        shown += 1;
        try w.print("  {d}. {s}{s} — {s} · {s} · {d} prompts · {d} steps\n", .{
            shown,
            if (session.is_subagent) "↳ " else "",
            try review_format.shortTitle(arena, session.title, 44),
            session.active_text,
            session.list_text,
            session.user_turns,
            session.steps,
        });
        const flags = try firstFlags(arena, session.flags);
        if (flags.len > 0) try w.print("     {s}\n", .{flags});
    }
    if (shown > 0) try w.writeByte('\n');
}

fn models(w: *Io.Writer, report: Report) Error!void {
    if (report.models.len == 0) return;
    try w.writeAll("Models\n");
    for (report.models[0..@min(4, report.models.len)]) |model| {
        try w.print("  {s} — {d} steps · {s}\n", .{ model.key, model.steps, model.list_text });
    }
    try w.writeByte('\n');
}

fn leaks(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    var shown: usize = 0;
    for (report.sessions) |session| {
        const leaky = session.redundant_reads > 0 or session.repeated_commands > 0 or session.compactions > 0 or
            session.failed_tool_calls > 0 or session.failed_commands > 0;
        if (!leaky) continue;
        if (shown == 4) break;
        if (shown == 0) try w.writeAll("Leaks\n");
        shown += 1;
        try w.print("  {s}: {s}\n", .{ try review_format.shortTitle(arena, session.title, 44), try firstFlags(arena, session.flags) });
    }
    if (shown > 0) try w.writeByte('\n');
}
