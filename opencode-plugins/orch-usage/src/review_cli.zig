//! `orch-usage review`: the daily AI usage review, ported from the TypeScript
//! `opencode-usage-review`. This file is the command boundary: it owns the
//! capabilities (allocator, `Io`, environment, output) for one invocation and
//! passes them down; the sub-commands for labels, done items and history are
//! in `review_cli_state.zig`.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const history = @import("history.zig");
const opencode_review_db = @import("opencode_review_db.zig");
const paths = @import("paths.zig");
const pricing = @import("pricing.zig");
const review_args = @import("review_args.zig");
const review_cli_state = @import("review_cli_state.zig");
const review_context = @import("review_context.zig");
const review_doctor = @import("review_doctor.zig");
const review_history = @import("review_history.zig");
const review_metrics = @import("review_metrics.zig");
const review_quota = @import("review_quota.zig");
const review_render = @import("review_render.zig");
const review_render_text = @import("review_render_text.zig");
const review_report = @import("review_report.zig");
const review_state = @import("review_state.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const Context = review_context.Context;
const warn = review_context.warn;

pub const usage =
    \\usage: orch-usage review [command] [options]
    \\
    \\commands:
    \\  report [--day today|yesterday|YYYY-MM-DD | --days N | --week DAY]   (default command)
    \\  week                                       same as report --days 7
    \\  labels list | set <session-id> useful|rework|abandoned|explore [--note TEXT] [--task TYPE]
    \\         | remove <session-id>
    \\  done add <text> [--session ID] [--tag TAG] | list [--days N]
    \\  history list | show <key> | compare [current-key] [previous-key]
    \\  doctor
    \\
    \\options:
    \\  --week DAY    the ISO week (Monday to Sunday) containing DAY, as for `report`
    \\  --db PATH     OpenCode database (default: the OpenCode data directory)
    \\  --json        structured JSON (the ReviewReport) instead of Markdown
    \\  --text        compact plain-text summary
    \\  --out FILE    also write the report to FILE
    \\  --no-save     do not write a history snapshot
    \\  --no-quota    leave out the quota section
    \\
    \\State lives in $XDG_STATE_HOME/opencode-usage-review (labels.json, done.json,
    \\history/). Quota comes from orch-usage's own history (`orch-usage quota --record`).
    \\The OpenCode database is opened read-only.
    \\
;

/// Run `orch-usage review <argv...>`; exits with status 1 after printing the problem.
pub fn run(ctx: Context, argv: []const []const u8) !void {
    execute(ctx, argv) catch |err| {
        if (err != error.UsageShown) warn(ctx, "error: {s}\n", .{describe(err)});
        ctx.out.flush() catch |flush_err| warn(ctx, "error: {s}\n", .{@errorName(flush_err)});
        std.process.exit(1);
    };
    // A closed pipe (`... | head`) is the reader's choice, not an error.
    ctx.out.flush() catch std.process.exit(0);
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidDay => "--day must be today, yesterday or YYYY-MM-DD",
        error.InvalidDays => "--days must be an integer from 1 to 366",
        error.DayAndDays => "use either --day or --days, not both",
        error.WeekAndRange => "--week cannot be combined with --day or --days",
        error.DaysNotInteger => "--days must be an integer",
        error.UnknownFlag => "unknown option; run `orch-usage review --help`",
        error.MissingFlagValue => "an option is missing its value",
        error.UnknownCommand => "unknown command; run `orch-usage review --help`",
        error.OpenCodeDbNotFound => "OpenCode database not found; pass --db PATH or set OPENCODE_DB",
        error.UnsupportedOpenCodeSchema => "unsupported OpenCode database: expected session_v2, session_message and session_part tables",
        error.SnapshotNotFound => "no such history snapshot; run `review history list`",
        error.LegacySnapshot => "this snapshot was written by the TypeScript review; it can be listed and compared but not shown",
        error.UnsupportedSnapshot => "the snapshot file has an unsupported format",
        error.NoSnapshots => "no history snapshots to compare",
        error.NoEarlierSnapshot => "no earlier snapshot of the same kind to compare against",
        error.MissingHome => "HOME is not set",
        else => @errorName(err),
    };
}

/// `run` without the process exit: the errors are returned (tests use this).
pub fn execute(ctx: Context, argv: []const []const u8) !void {
    const args = try review_args.parse(ctx.arena, argv);
    if (args.help) return ctx.out.writeAll(usage);
    const command = args.command();
    if (mem.eql(u8, command, "report")) return report(ctx, args, null);
    if (mem.eql(u8, command, "week")) return report(ctx, args, "7");
    if (mem.eql(u8, command, "labels")) return review_cli_state.labels(ctx, args);
    if (mem.eql(u8, command, "done")) return review_cli_state.done(ctx, args);
    if (mem.eql(u8, command, "history")) return review_cli_state.historyCommand(ctx, args);
    if (mem.eql(u8, command, "doctor")) return doctor(ctx, args);
    return error.UnknownCommand;
}

/// `--db PATH` (with a leading `~/` expanded), else OpenCode's database.
pub fn dbPath(ctx: Context, args: review_args.Args) ![]const u8 {
    const explicit = args.db orelse return paths.opencodeDb(ctx.arena, ctx.env);
    if (mem.startsWith(u8, explicit, "~/")) {
        const home = ctx.env.get("HOME") orelse return error.MissingHome;
        return Io.Dir.path.join(ctx.arena, &.{ home, explicit[2..] });
    }
    return explicit;
}

fn rangeFor(ctx: Context, args: review_args.Args, days_override: ?[]const u8) !review_time.Range {
    const days_text = days_override orelse args.days;
    if (days_text != null and args.day != null) return error.DayAndDays;
    if (args.week) |day| {
        if (days_text != null or args.day != null) return error.WeekAndRange;
        return review_time.isoWeekRange(ctx.arena, day, ctx.now_ms);
    }
    if (days_text) |text| {
        const days = std.fmt.parseInt(i64, text, 10) catch return error.DaysNotInteger;
        return review_time.lastDaysRange(ctx.arena, days, ctx.now_ms);
    }
    return review_time.localDayRange(ctx.arena, args.day orelse "today", ctx.now_ms);
}

fn quotaLines(ctx: Context, args: review_args.Args) ![]const review_types.QuotaLine {
    if (args.no_quota) return &.{};
    const readings = history.load(ctx.arena, ctx.io, try paths.historyDb(ctx.arena, ctx.env), ctx.now_ms - review_quota.lookback_ms) catch return &.{};
    return review_quota.lines(ctx.arena, readings, ctx.now_ms);
}

/// Load, price and build the report of `range` (no output, no snapshot).
pub fn buildReport(ctx: Context, args: review_args.Args, range: review_time.Range) !review_types.ReviewReport {
    const loaded = try opencode_review_db.load(ctx.arena, ctx.io, try dbPath(ctx, args), range.from, range.to);
    const table = try pricing.PriceTable.loadLeaky(ctx.arena);
    review_metrics.priceSessions(&table, loaded.sessions);
    const labels = try review_state.loadLabels(ctx.arena, ctx.io, try paths.reviewState(ctx.arena, ctx.env, "labels.json"));
    const done = try review_state.listDone(ctx.arena, ctx.io, try paths.reviewState(ctx.arena, ctx.env, "done.json"), range.from, range.to);
    var notes: std.ArrayList([]const u8) = .empty;
    if (labels.problem) |problem| try notes.append(ctx.arena, try review_state.note(ctx.arena, .labels, problem));
    if (done.problem) |problem| try notes.append(ctx.arena, try review_state.note(ctx.arena, .done, problem));
    return review_report.build(ctx.arena, .{
        .sessions = loaded.sessions,
        .range = range,
        .now_ms = ctx.now_ms,
        .timezone = try review_time.timezoneName(ctx.arena, ctx.env, ctx.now_ms),
        .quota = try quotaLines(ctx, args),
        .labels = labels.items,
        .done = done.items,
        .notes = notes.items,
    });
}

fn render(ctx: Context, args: review_args.Args, report_value: review_types.ReviewReport) ![]const u8 {
    var buffer: Io.Writer.Allocating = .init(ctx.arena);
    if (args.json) {
        try std.json.Stringify.value(report_value, .{ .whitespace = .indent_2 }, &buffer.writer);
        try buffer.writer.writeByte('\n');
    } else if (args.text) {
        try review_render_text.text(ctx.arena, &buffer.writer, report_value);
    } else {
        try review_render.markdown(ctx.arena, &buffer.writer, report_value);
    }
    return buffer.written();
}

fn report(ctx: Context, args: review_args.Args, days_override: ?[]const u8) !void {
    const range = try rangeFor(ctx, args, days_override);
    const built = try buildReport(ctx, args, range);
    if (!args.no_save) {
        const dir = try paths.reviewState(ctx.arena, ctx.env, "history");
        const saved = try review_history.save(ctx.arena, ctx.io, dir, built);
        warn(ctx, "saved {s} -> {s}\n", .{ saved.key, saved.path });
    }
    const output = try render(ctx, args, built);
    if (args.out) |path| try review_state.writeAtomic(ctx.io, path, output);
    try ctx.out.writeAll(output);
}

fn doctor(ctx: Context, args: review_args.Args) !void {
    const readings = history.load(ctx.arena, ctx.io, try paths.historyDb(ctx.arena, ctx.env), ctx.now_ms - review_quota.lookback_ms) catch &.{};
    try review_doctor.run(
        ctx.arena,
        ctx.io,
        ctx.out,
        try dbPath(ctx, args),
        try paths.reviewState(ctx.arena, ctx.env, "labels.json"),
        readings.len,
        ctx.now_ms,
    );
}
