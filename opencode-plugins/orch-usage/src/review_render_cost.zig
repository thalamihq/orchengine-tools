//! Markdown sections about where the money went: activity attribution, agent
//! economics, exploration efficiency and rework hotspots.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const review_format = @import("review_format.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const Error = Allocator.Error || Io.Writer.Error;
const Key = review_types.ActivityKey;
const Report = review_types.ReviewReport;

/// List value of one activity in `activities` (a report's or a session's).
pub fn usdOf(activities: []const review_types.ActivityMetrics, key: Key) f64 {
    for (activities) |item| {
        if (item.key == key) return item.list_usd;
    }
    return 0;
}

pub fn activityUsd(report: Report, key: Key) f64 {
    return usdOf(report.activities, key);
}

pub fn share(report: Report, key: Key) f64 {
    return if (report.totals.list_usd > 0) activityUsd(report, key) / report.totals.list_usd else 0;
}

fn percent(arena: Allocator, value: f64) Allocator.Error![]const u8 {
    return review_time.formatPercent(arena, value);
}

/// `Understanding 66% · Writing 2% · Fix+verify 2% · Planning 12% · Other 18%`
/// (share of list value), or "" when no activity was attributed.
pub fn categoriesText(arena: Allocator, report: Report) Allocator.Error![]const u8 {
    var active = false;
    for (report.activities) |item| active = active or item.steps > 0;
    if (!active) return "";
    const understanding = share(report, .exploration) + share(report, .analysis);
    const other = share(report, .interaction) + share(report, .other);
    return arena.print("Understanding {s} · Writing {s} · Fix+verify {s} · Planning {s} · Other {s}", .{
        try percent(arena, understanding),
        try percent(arena, share(report, .writing)),
        try percent(arena, share(report, .fixing) + share(report, .verification)),
        try percent(arena, share(report, .planning)),
        try percent(arena, other),
    });
}

pub fn activity(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    try w.writeAll("## Where the tokens went\n\n");
    // Snapshots saved before `categories_text` existed have it empty.
    const categories = if (report.categories_text.len > 0) report.categories_text else try categoriesText(arena, report);
    try w.print("**{s}**\n\n", .{categories});
    try w.writeAll("| Activity | Steps | Tool calls | List $ | Share | Input | Cache read | Output |\n| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (report.activities) |item| {
        try w.print("| {s} | {s} | {d} | {s} | {s} | {s} | {s} | {s} |\n", .{
            item.label,
            try review_format.formatSteps(arena, item.steps),
            item.tool_calls,
            try review_time.formatMoney(arena, item.list_usd),
            try percent(arena, item.share),
            try review_format.formatTokenCount(arena, item.tokens.input),
            try review_format.formatTokenCount(arena, item.tokens.cache_read),
            try review_format.formatTokenCount(arena, item.tokens.output + item.tokens.reasoning),
        });
    }
    const repair = share(report, .fixing) + share(report, .verification);
    try w.print("\n**Fixing + verification**: **{s}** of list value.\n\n", .{try percent(arena, repair)});
    try w.writeAll("_A step's tokens are split equally across its tool calls; a step with no tools is planning. This is an attribution, not a per-tool invoice._\n\n");
    try topTools(arena, w, report);
}

fn topTools(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    if (report.tools.len == 0) return;
    try w.writeAll("### Top tools by list value\n\n| Tool | Calls | List $ | Share |\n| --- | ---: | ---: | ---: |\n");
    for (report.tools[0..@min(10, report.tools.len)]) |tool| {
        try w.print("| {s} | {d} | {s} | {s} |\n", .{
            try review_format.escapeCell(arena, tool.name),
            tool.calls,
            try review_time.formatMoney(arena, tool.list_usd),
            try percent(arena, tool.share),
        });
    }
    try w.writeByte('\n');
}

fn perWrite(arena: Allocator, writing: f64, value: f64) Allocator.Error![]const u8 {
    return if (writing > 0) review_time.formatMoney(arena, value / writing) else "n/a";
}

/// Share of the editing sessions' list value spent before their first edit.
pub fn preEditShare(report: Report) f64 {
    var editing: f64 = 0;
    for (report.sessions) |session| {
        if (session.has_edit) editing += session.list_usd;
    }
    return if (editing > 0) report.totals.pre_edit_usd / editing else 0;
}

pub fn economics(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const totals = report.totals;
    const writing = activityUsd(report, .writing);
    const reading = activityUsd(report, .exploration) + activityUsd(report, .analysis);
    const planning_per_prompt = if (totals.user_turns > 0) activityUsd(report, .planning) / @as(f64, @floatFromInt(totals.user_turns)) else 0;
    const average_steps = if (totals.sessions_with_edit > 0)
        @as(f64, @floatFromInt(totals.pre_edit_steps)) / @as(f64, @floatFromInt(totals.sessions_with_edit))
    else
        0;
    try w.writeAll("## Agent economics\n\n");
    try w.print("- Reading + analysis per **$1 of writing**: **{s}**\n", .{try perWrite(arena, writing, reading)});
    try w.print("- Verification per **$1 of writing**: **{s}**\n", .{try perWrite(arena, writing, activityUsd(report, .verification))});
    try w.print("- Fixing per **$1 of writing**: **{s}**\n", .{try perWrite(arena, writing, activityUsd(report, .fixing))});
    try w.print("- Planning per prompt: **{s}**\n", .{try review_time.formatMoney(arena, planning_per_prompt)});
    try w.print("- Fixing + verification: **{s}** of list value\n", .{try percent(arena, share(report, .fixing) + share(report, .verification))});
    try w.print("- Before the first edit: **{s}** of editing sessions' list value across **{d}** sessions (avg {s} steps)\n\n", .{
        try percent(arena, preEditShare(report)),
        totals.sessions_with_edit,
        try review_format.formatSteps(arena, average_steps),
    });
    try w.writeAll("_This separates the cost of understanding the code from the cost of changing it. A high read/write ratio is not automatically waste; it becomes waste when the same reading repeats or the session never reaches an edit._\n\n");
}

pub fn exploration(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const stats = report.exploration;
    if (stats.read_calls == 0) return;
    const reads: f64 = @floatFromInt(stats.read_calls);
    try w.writeAll("## Exploration efficiency\n\n");
    try w.print("- **{d} reads across {d} files** ({d:.1}x amplification)\n", .{ stats.read_calls, stats.unique_read_paths, stats.read_amplification });
    try w.print("- Full-file reads: **{d} ({s})** · range reads: {d} · truncated: {d} · {d:.1}MB returned\n", .{
        stats.full_file_reads,
        try percent(arena, @as(f64, @floatFromInt(stats.full_file_reads)) / reads),
        stats.range_reads,
        stats.truncated_reads,
        @as(f64, @floatFromInt(stats.read_output_bytes)) / (1024 * 1024),
    });
    try w.print("- Exact range repeats: **{d}** within sessions — **{d} redundant**, **{d} after compaction**, {d} after edits\n", .{
        stats.exact_repeats, stats.redundant_repeats, stats.post_compaction_repeats, stats.edited_repeats,
    });
    try w.print("- Grep: **{d}** calls, {d} unique patterns ({d} repeats)\n", .{ stats.grep_calls, stats.unique_grep_patterns, stats.repeated_grep_patterns });
    try w.print("- Files read then edited: **{d}** · read but never edited: {d}\n\n", .{ stats.files_read_then_edited, stats.files_read_never_edited });
    try w.writeAll("_Redundant = same path/offset/limit with no edit and no compaction between reads. Post-compaction re-reads are legitimate, but they show where context was lost. Read-but-never-edited includes docs and tests, so it is not automatically waste._\n\n");
    try repeatedReads(arena, w, stats);
    try repeatedSearches(arena, w, stats);
}

fn repeatedReads(arena: Allocator, w: *Io.Writer, stats: review_types.ExplorationStats) Error!void {
    if (stats.top_repeated_reads.len == 0) return;
    try w.writeAll("### Most repeated reads\n\n| File | Reads | Exact repeats |\n| --- | ---: | ---: |\n");
    for (stats.top_repeated_reads) |item| {
        try w.print("| `{s}` | {d} | {d} |\n", .{ try review_format.escapeCell(arena, review_format.lastComponents(item.path, 3)), item.reads, item.exact_repeats });
    }
    try w.writeByte('\n');
}

fn repeatedSearches(arena: Allocator, w: *Io.Writer, stats: review_types.ExplorationStats) Error!void {
    if (stats.top_grep_patterns.len == 0) return;
    try w.writeAll("### Repeated searches\n\n| Pattern | Calls |\n| --- | ---: |\n");
    for (stats.top_grep_patterns) |item| {
        try w.print("| `{s}` | {d} |\n", .{ try review_format.escapeCell(arena, review_format.firstChars(item.pattern, 60)), item.calls });
    }
    try w.writeByte('\n');
}

fn topCostSessions(arena: Allocator, report: Report) Allocator.Error![]const review_types.SessionMetrics {
    var list: std.ArrayList(review_types.SessionMetrics) = .empty;
    for (report.sessions) |session| {
        if (session.list_usd > 0) try list.append(arena, session);
    }
    return list.items[0..@min(5, list.items.len)];
}

fn sessionShare(session: review_types.SessionMetrics, key: Key) f64 {
    return if (session.list_usd > 0) usdOf(session.activities, key) / session.list_usd else 0;
}

pub fn sessionActivity(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const sessions = try topCostSessions(arena, report);
    if (sessions.len == 0) return;
    try w.writeAll("## Where each top session went\n\n| Session | Read | Analyze | Write | Fix | Verify | Plan | Other |\n| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (sessions) |session| {
        try w.print("| {s} | {s} | {s} | {s} | {s} | {s} | {s} | {s} |\n", .{
            try review_format.escapeCell(arena, try review_format.shortTitle(arena, session.title, 46)),
            try percent(arena, sessionShare(session, .exploration)),
            try percent(arena, sessionShare(session, .analysis)),
            try percent(arena, sessionShare(session, .writing)),
            try percent(arena, sessionShare(session, .fixing)),
            try percent(arena, sessionShare(session, .verification)),
            try percent(arena, sessionShare(session, .planning)),
            try percent(arena, sessionShare(session, .interaction) + sessionShare(session, .other)),
        });
    }
    try w.writeAll("\n_Read = reading/searching, Analyze = ad-hoc scripts and git inspection, Write = edits before a failure, Fix = failed tools/commands and edits after a failure, Verify = tests/lint/build, Plan = reasoning without tools._\n\n");
}

pub const Hotspot = struct { session: review_types.SessionMetrics, fixing: f64, verification: f64, total: f64 };

fn byRepair(_: void, left: Hotspot, right: Hotspot) bool {
    return left.total > right.total;
}

/// Sessions with list value, sorted by fix+verify value (stable).
pub fn hotspots(arena: Allocator, report: Report) Allocator.Error![]Hotspot {
    var list: std.ArrayList(Hotspot) = .empty;
    for (report.sessions) |session| {
        if (session.list_usd <= 0) continue;
        const fixing = usdOf(session.activities, .fixing);
        const verification = usdOf(session.activities, .verification);
        try list.append(arena, .{ .session = session, .fixing = fixing, .verification = verification, .total = fixing + verification });
    }
    mem.sort(Hotspot, list.items, {}, byRepair);
    return list.toOwnedSlice(arena);
}

pub fn reworkHotspots(arena: Allocator, w: *Io.Writer, report: Report) Error!void {
    const all = try hotspots(arena, report);
    var shown: usize = 0;
    for (all) |row| {
        if (row.total <= 0 and row.session.failed_commands == 0) continue;
        if (shown == 5) break;
        if (shown == 0) {
            try w.writeAll("## Rework hotspots\n\n| Session | Fix $ | Verify $ | Fix+verify % | Failed commands | Command retries | Redundant reads |\n| --- | ---: | ---: | ---: | ---: | ---: | ---: |\n");
        }
        shown += 1;
        try w.print("| {s} | {s} | {s} | {s} | {d} | {d} | {d} |\n", .{
            try review_format.escapeCell(arena, try review_format.shortTitle(arena, row.session.title, 46)),
            try review_time.formatMoney(arena, row.fixing),
            try review_time.formatMoney(arena, row.verification),
            try percent(arena, row.total / row.session.list_usd),
            row.session.failed_commands,
            row.session.failed_command_retries,
            row.session.redundant_reads,
        });
    }
    if (shown > 0) try w.writeByte('\n');
}
