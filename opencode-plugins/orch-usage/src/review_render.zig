//! Markdown rendering of a `ReviewReport` (the default `review report` output).
//! The cost-attribution sections live in `review_render_cost.zig`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const review_format = @import("review_format.zig");
const review_headlines = @import("review_headlines.zig");
const review_render_cost = @import("review_render_cost.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

pub const Error = Allocator.Error || Io.Writer.Error;

const Metrics = review_types.SessionMetrics;
const hour_ms: i64 = 60 * 60 * 1000;

pub fn markdown(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    try w.print("# AI usage review — {s} ({s})\n\n", .{ report.day, report.timezone });
    try w.print("_Generated {s} · list value is an estimate for comparison, not the weighted Go allowance or your invoice._\n\n", .{
        try review_time.formatStamp(arena, report.generated_at_ms),
    });
    for (report.notes) |item| try w.print("> ⚠ {s}\n\n", .{item});
    try quotaSection(w, report);
    try totalsSection(arena, w, report);
    try review_render_cost.activity(arena, w, report);
    try review_render_cost.economics(arena, w, report);
    try review_render_cost.exploration(arena, w, report);
    try review_render_cost.sessionActivity(arena, w, report);
    try review_render_cost.reworkHotspots(arena, w, report);
    try topSections(arena, w, report);
    try modelSection(arena, w, report);
    try leakSections(arena, w, report);
    try labelSection(w, report);
    try doneSection(arena, w, report);
    try experimentSection(w, report);
    try appendix(arena, w, report);
}

fn quotaSection(w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    try w.writeAll("## Quota (current)\n\n");
    if (report.quota.len == 0) {
        try w.writeAll("Quota unavailable. Run `orch-usage quota --record` to collect readings.\n\n");
        return;
    }
    var provider: []const u8 = "";
    for (report.quota) |line| {
        if (!mem.eql(u8, provider, line.provider_id)) {
            if (provider.len > 0) try w.writeByte('\n');
            try w.print("**{s}**\n", .{line.provider_id});
            provider = line.provider_id;
        }
        try w.print("- {s}{s}{s}: {s}", .{ line.label, if (line.account.len > 0) " · " else "", line.account, line.value_text });
        if (line.detail_text.len > 0) try w.print(" · {s}", .{line.detail_text});
        try w.writeAll(if (line.low) " ⚠\n" else "\n");
    }
    try w.writeByte('\n');
}

fn ratio(numerator: anytype, denominator: anytype) f64 {
    if (denominator == 0) return 0;
    return @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator));
}

fn totalsSection(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    const totals = report.totals;
    const elapsed = @max(1, @min(report.to_ms, report.generated_at_ms) - report.from_ms);
    try w.writeAll("## At a glance\n\n");
    try w.print("- **{d}** sessions", .{totals.sessions});
    if (totals.subagent_sessions > 0) try w.print(" (+{d} subagents)", .{totals.subagent_sessions});
    try w.print(" · **{d}** prompts · **{d}** steps · **{d}** tool calls\n", .{ totals.user_turns, totals.steps, totals.tool_calls });
    try w.print("- Free-model calls: **{d}**", .{totals.free_model_calls});
    if (totals.steps > 0) try w.print(" ({s} of steps)", .{try review_time.formatPercent(arena, ratio(totals.free_model_calls, totals.steps))});
    try w.writeByte('\n');
    try w.print("- Active time: **{s}** of {s} elapsed ({s}) · inactive (incl. breaks/nights): **{s}**\n", .{
        totals.active_text,
        try review_time.formatDuration(arena, elapsed),
        try review_time.formatPercent(arena, ratio(totals.active_ms, elapsed)),
        totals.idle_text,
    });
    try w.print("- Failures: **{d}** tool errors · **{d}** command failures\n", .{ totals.failed_tool_calls, totals.failed_commands });
    try w.print("- List-price value: **{s}** (subscription billed separately)\n", .{totals.list_text});
    // Snapshots saved before these texts existed have them empty.
    try w.print("- {s}\n", .{if (totals.rates_text.len > 0) totals.rates_text else try review_headlines.ratesText(arena, totals)});
    try w.print("- Tokens: {s}\n", .{if (totals.tokens_text.len > 0) totals.tokens_text else try review_headlines.tokensText(arena, totals.tokens)});
    if (totals.unpriced_steps > 0) try w.print("- ⚠ {d} steps used models without pricing; their cost is excluded.\n", .{totals.unpriced_steps});
    try w.writeByte('\n');
}

fn joinFlags(arena: Allocator, flags: []const []const u8, limit: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (flags[0..@min(limit, flags.len)], 0..) |flag, i| {
        if (i > 0) try out.appendSlice(arena, "; ");
        try out.appendSlice(arena, flag);
    }
    return out.toOwnedSlice(arena);
}

fn sessionTable(arena: Allocator, w: *Io.Writer, sessions: []const Metrics) Error!void {
    if (sessions.len == 0) return w.writeAll("_No sessions in this range._\n\n");
    try w.writeAll("| Session | Active | List $ | Prompts | Steps | Flags |\n| --- | ---: | ---: | ---: | ---: | --- |\n");
    for (sessions) |session| {
        const flags = try joinFlags(arena, session.flags, 3);
        try w.print("| {s}{s} | {s} | {s} | {d} | {d} | {s} |\n", .{
            if (session.is_subagent) "↳ " else "",
            try review_format.escapeCell(arena, try review_format.shortTitle(arena, session.title, 52)),
            session.active_text,
            session.list_text,
            session.user_turns,
            session.steps,
            if (flags.len == 0) "—" else try review_format.escapeCell(arena, flags),
        });
    }
    try w.writeByte('\n');
}

fn byActive(_: void, left: Metrics, right: Metrics) bool {
    return left.active_ms > right.active_ms;
}

fn topSections(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    var by_cost: std.ArrayList(Metrics) = .empty;
    var by_active: std.ArrayList(Metrics) = .empty;
    for (report.sessions) |session| {
        if (session.list_usd > 0) try by_cost.append(arena, session);
        if (!session.is_subagent and session.active_ms > 0) try by_active.append(arena, session);
    }
    mem.sort(Metrics, by_active.items, {}, byActive);
    try w.writeAll("## Top sessions by list value\n\n");
    try sessionTable(arena, w, by_cost.items[0..@min(5, by_cost.items.len)]);
    try w.writeAll("## Top sessions by active time\n\n");
    try sessionTable(arena, w, by_active.items[0..@min(5, by_active.items.len)]);
}

fn modelSection(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    if (report.models.len == 0) return;
    try w.writeAll("## Model mix\n\n| Model | Steps | List $ | Share | $/step | Output |\n| --- | ---: | ---: | ---: | ---: | ---: |\n");
    var unpriced: u32 = 0;
    for (report.models) |model| {
        const output: i64 = @intFromFloat(review_time.jsRound(@as(f64, @floatFromInt(model.tokens.output + model.tokens.reasoning)) / 1_000));
        const share = if (report.totals.list_usd > 0) model.list_usd / report.totals.list_usd else 0;
        const per_step = if (model.steps > 0) model.list_usd / @as(f64, @floatFromInt(model.steps)) else 0;
        try w.print("| {s} | {d} | {s} | {s} | {s} | {d}K |\n", .{
            try review_format.escapeCell(arena, model.key),
            model.steps,
            model.list_text,
            try review_time.formatPercent(arena, share),
            try review_time.formatMoney(arena, per_step),
            output,
        });
        unpriced += model.unpriced_steps;
    }
    if (unpriced > 0) try w.print("\n⚠ {d} steps used models without pricing.\n", .{unpriced});
    try w.writeByte('\n');
}

fn hasRework(session: Metrics) bool {
    return session.redundant_reads > 0 or session.repeated_commands > 0 or session.failed_command_retries > 0 or
        session.failed_tool_calls > 0 or session.failed_commands > 0;
}

fn byBytes(_: void, left: Metrics, right: Metrics) bool {
    return left.largest_tool_output_bytes > right.largest_tool_output_bytes;
}

fn bySpan(_: void, left: Metrics, right: Metrics) bool {
    return left.span_ms > right.span_ms;
}

fn leakSections(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    try w.writeAll("## Leaks and evidence\n\n");
    var any = false;
    any = try reworkLeaks(arena, w, report) or any;
    any = try contextLeaks(arena, w, report) or any;
    any = try longLivedLeaks(arena, w, report) or any;
    any = try outputLeaks(arena, w, report) or any;
    if (!any) try w.writeAll("_No rework, context, or output flags in this range._\n\n");
}

fn reworkLeaks(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!bool {
    var shown: usize = 0;
    for (report.sessions) |session| {
        if (!hasRework(session)) continue;
        if (shown == 0) try w.writeAll("### Rework\n\n");
        if (shown == 5) break;
        shown += 1;
        try w.print("- **{s}** — {s}\n", .{ try review_format.shortTitle(arena, session.title, 60), try joinFlags(arena, session.flags, session.flags.len) });
    }
    if (shown > 0) try w.writeByte('\n');
    return shown > 0;
}

fn contextLeaks(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!bool {
    var shown: usize = 0;
    for (report.sessions) |session| {
        if (session.compactions == 0 and session.context_p90 < 150_000) continue;
        if (shown == 0) try w.writeAll("### Context pressure\n\n");
        if (shown == 5) break;
        shown += 1;
        try w.print("- **{s}** — p90 context {d}K, max {d}K, {d} compaction(s)\n", .{
            try review_format.shortTitle(arena, session.title, 60),
            @as(i64, @intFromFloat(review_time.jsRound(@as(f64, @floatFromInt(session.context_p90)) / 1000))),
            @as(i64, @intFromFloat(review_time.jsRound(@as(f64, @floatFromInt(session.context_max)) / 1000))),
            session.compactions,
        });
    }
    if (shown > 0) try w.writeByte('\n');
    return shown > 0;
}

fn longLivedLeaks(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!bool {
    var list: std.ArrayList(Metrics) = .empty;
    for (report.sessions) |session| {
        if (!session.is_subagent and session.span_ms >= 12 * hour_ms) try list.append(arena, session);
    }
    if (list.items.len == 0) return false;
    mem.sort(Metrics, list.items, {}, bySpan);
    try w.writeAll("### Long-lived sessions\n\n");
    for (list.items[0..@min(5, list.items.len)]) |session| {
        try w.print("- **{s}** — span {s}, active {s}, {d} prompts\n", .{
            try review_format.shortTitle(arena, session.title, 60),
            try review_time.formatDuration(arena, session.span_ms),
            session.active_text,
            session.user_turns,
        });
    }
    try w.writeByte('\n');
    return true;
}

fn outputLeaks(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!bool {
    var list: std.ArrayList(Metrics) = .empty;
    for (report.sessions) |session| {
        if (session.largest_tool_output_bytes > 50_000) try list.append(arena, session);
    }
    if (list.items.len == 0) return false;
    mem.sort(Metrics, list.items, {}, byBytes);
    try w.writeAll("### Large tool outputs\n\n");
    for (list.items[0..@min(5, list.items.len)]) |session| {
        try w.print("- **{s}** — {d}KB from `{s}`\n", .{
            try review_format.shortTitle(arena, session.title, 60),
            @as(i64, @intFromFloat(review_time.jsRound(@as(f64, @floatFromInt(session.largest_tool_output_bytes)) / 1024))),
            session.largest_tool_output_name orelse "tool",
        });
    }
    try w.writeByte('\n');
    return true;
}

fn labelSection(w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    try w.writeAll("## Outcome labels\n\n");
    if (report.labels.len == 0) {
        try w.writeAll(
            \\No labels yet. Label the top sessions to calibrate next week:
            \\
            \\```bash
            \\orch-usage review labels set <session-id> useful --note "what worked"
            \\orch-usage review labels set <session-id> rework --note "what caused rework"
            \\```
            \\
            \\
        );
        return;
    }
    for (report.label_summary) |entry| {
        try w.print("- **{s}**: {d} session(s), {s} list value\n", .{ @tagName(entry.outcome), entry.sessions, entry.list_text });
    }
    if (report.unlabeled_sessions > 0) try w.print("- **unlabeled**: {d} session(s) with list value > 0\n", .{report.unlabeled_sessions});
    try w.writeByte('\n');
}

fn doneSection(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    if (report.done.len == 0) return;
    try w.writeAll("## Done\n\n");
    for (report.done) |item| {
        try w.print("- [x] {s} — {s}", .{ item.text, try review_time.formatDateTime(arena, item.created_at_ms) });
        if (item.session_id) |id| try w.print(" · `{s}`", .{id});
        for (item.tags, 0..) |tag, i| try w.print("{s}{s}", .{ if (i == 0) " · " else ", ", tag });
        try w.writeByte('\n');
    }
    try w.writeByte('\n');
}

fn experimentSection(w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    try w.writeAll("## Experiments for tomorrow\n\n");
    for (report.experiments) |item| try w.print("- [ ] {s}\n", .{item});
    try w.writeByte('\n');
}

fn labelOf(report: review_types.ReviewReport, session_id: []const u8) []const u8 {
    for (report.labels) |label| {
        if (mem.eql(u8, label.session_id, session_id)) return @tagName(label.outcome);
    }
    return "—";
}

fn appendix(arena: Allocator, w: *Io.Writer, report: review_types.ReviewReport) Error!void {
    try w.writeAll("## Appendix\n\n| Session | ID | List $ | Active | Steps | Outcome |\n| --- | --- | ---: | ---: | ---: | --- |\n");
    for (report.sessions) |session| {
        try w.print("| {s}{s} | `{s}` | {s} | {s} | {d} | {s} |\n", .{
            if (session.is_subagent) "↳ " else "",
            try review_format.escapeCell(arena, try review_format.shortTitle(arena, session.title, 40)),
            try review_format.shortSessionId(arena, session.session_id),
            session.list_text,
            session.active_text,
            session.steps,
            labelOf(report, session.session_id),
        });
    }
    try w.writeAll("\nOpen a session with `opencode -s <full-session-id>`.\n");
}
