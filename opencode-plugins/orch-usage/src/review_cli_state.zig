//! The state sub-commands of `orch-usage review`: outcome labels, done items
//! and report history.
const std = @import("std");
const mem = std.mem;
const paths = @import("paths.zig");
const review_args = @import("review_args.zig");
const review_context = @import("review_context.zig");
const review_history = @import("review_history.zig");
const review_render = @import("review_render.zig");
const review_state = @import("review_state.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const Context = review_context.Context;
const Args = review_args.Args;

const labels_usage = "Usage: labels set <session-id> useful|rework|abandoned|explore [--note TEXT] [--task TYPE]";

pub fn labels(ctx: Context, args: Args) !void {
    const sub = args.operand(1) orelse "list";
    const path = try paths.reviewState(ctx.arena, ctx.env, "labels.json");
    if (mem.eql(u8, sub, "list")) return listLabels(ctx, path);
    if (mem.eql(u8, sub, "set")) return setLabel(ctx, args, path);
    if (mem.eql(u8, sub, "remove")) return removeLabel(ctx, args, path);
    return review_context.fail(ctx, "Unknown labels subcommand \"{s}\".", .{sub});
}

/// A writer refused a state file it could not read; say which file and that
/// it was left as it was.
const StateError = review_state.Error || review_context.UsageError;

fn refused(ctx: Context, path: []const u8, err: review_state.Error) StateError {
    const why = switch (err) {
        error.StateUnreadable => "cannot be read",
        error.StateCorrupt => "is not valid JSON of the expected shape",
        error.StateOtherVersion => "has an unsupported version",
        else => return err,
    };
    return review_context.fail(ctx, "{s} {s}; it was left unchanged. Repair or move it aside, then retry.", .{ path, why });
}

fn listLabels(ctx: Context, path: []const u8) !void {
    const loaded = try review_state.loadLabels(ctx.arena, ctx.io, path);
    if (loaded.problem) |problem| try ctx.out.print("{s}\n", .{try review_state.note(ctx.arena, .labels, problem)});
    const all = loaded.items;
    if (all.len == 0) {
        if (loaded.problem == null) try ctx.out.writeAll("No labels yet.\n");
        return;
    }
    for (all) |label| {
        try ctx.out.print("{s}: {s}", .{ label.session_id, @tagName(label.outcome) });
        if (label.task_type) |task| try ctx.out.print(" · {s}", .{task});
        try ctx.out.writeByte('\n');
        if (label.note) |note| try ctx.out.print("  {s}\n", .{note});
    }
}

fn setLabel(ctx: Context, args: Args, path: []const u8) !void {
    const session_id = args.operand(2) orelse return review_context.fail(ctx, labels_usage, .{});
    const outcome_text = args.operand(3) orelse return review_context.fail(ctx, labels_usage, .{});
    const outcome = review_state.parseOutcome(outcome_text) orelse
        return review_context.fail(ctx, "Outcome must be useful, rework, abandoned, or explore.", .{});
    const label: review_types.SessionLabel = .{
        .session_id = session_id,
        .outcome = outcome,
        .note = nonEmpty(args.note),
        .task_type = nonEmpty(args.task),
        .updated_at_ms = ctx.now_ms,
    };
    review_state.setLabel(ctx.arena, ctx.io, path, label) catch |err| return refused(ctx, path, err);
    try ctx.out.print("{s}: {s}", .{ session_id, @tagName(outcome) });
    if (label.note) |note| try ctx.out.print(" · {s}", .{note});
    try ctx.out.writeByte('\n');
}

fn removeLabel(ctx: Context, args: Args, path: []const u8) !void {
    const session_id = args.operand(2) orelse return review_context.fail(ctx, "Usage: labels remove <session-id>", .{});
    const removed = review_state.removeLabel(ctx.arena, ctx.io, path, session_id) catch |err| return refused(ctx, path, err);
    try ctx.out.print("{s}: {s}\n", .{ session_id, if (removed) "removed" else "no label" });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

pub fn done(ctx: Context, args: Args) !void {
    const sub = args.operand(1) orelse "list";
    const path = try paths.reviewState(ctx.arena, ctx.env, "done.json");
    if (mem.eql(u8, sub, "add")) return addDone(ctx, args, path);
    if (mem.eql(u8, sub, "list")) return listDone(ctx, args, path);
    return review_context.fail(ctx, "Unknown done subcommand \"{s}\".", .{sub});
}

fn addDone(ctx: Context, args: Args, path: []const u8) !void {
    const text = mem.trim(u8, try mem.join(ctx.arena, " ", args.positional[@min(2, args.positional.len)..]), " \t\r\n");
    if (text.len == 0) return review_context.fail(ctx, "Usage: done add <text> [--session ID] [--tag TAG]", .{});
    const tags: []const []const u8 = if (nonEmpty(args.tag)) |tag| &.{tag} else &.{};
    const item = review_state.addDone(ctx.arena, ctx.io, path, ctx.now_ms, text, nonEmpty(args.session), tags) catch |err| return refused(ctx, path, err);
    try ctx.out.print("{s}: {s}\n", .{ item.id, item.text });
}

fn listDone(ctx: Context, args: Args, path: []const u8) !void {
    const days = std.fmt.parseInt(i64, args.days orelse "30", 10) catch return review_context.fail(ctx, "--days must be an integer.", .{});
    const range = try review_time.lastDaysRange(ctx.arena, days, ctx.now_ms);
    const loaded = try review_state.listDone(ctx.arena, ctx.io, path, range.from, range.to);
    if (loaded.problem) |problem| try ctx.out.print("{s}\n", .{try review_state.note(ctx.arena, .done, problem)});
    const items = loaded.items;
    if (items.len == 0) {
        if (loaded.problem == null) try ctx.out.writeAll("No done items in this range.\n");
        return;
    }
    for (items) |item| {
        try ctx.out.print("{s}  {s}", .{ try review_time.formatDateTime(ctx.arena, item.created_at_ms), item.text });
        if (item.session_id) |id| try ctx.out.print("  ({s})", .{id});
        try ctx.out.writeByte('\n');
    }
}

pub fn historyCommand(ctx: Context, args: Args) !void {
    const sub = args.operand(1) orelse "list";
    const dir = try paths.reviewState(ctx.arena, ctx.env, "history");
    if (mem.eql(u8, sub, "list")) return review_history.renderList(ctx.arena, ctx.out, try review_history.list(ctx.arena, ctx.io, dir));
    if (mem.eql(u8, sub, "show")) return showSnapshot(ctx, args, dir);
    if (mem.eql(u8, sub, "compare")) return compareSnapshots(ctx, args, dir);
    return review_context.fail(ctx, "Unknown history subcommand \"{s}\".", .{sub});
}

fn showSnapshot(ctx: Context, args: Args, dir: []const u8) !void {
    const key = args.operand(2) orelse return review_context.fail(ctx, "Usage: history show <key>", .{});
    try review_render.markdown(ctx.arena, ctx.out, try review_history.loadReport(ctx.arena, ctx.io, dir, key));
}

fn compareSnapshots(ctx: Context, args: Args, dir: []const u8) !void {
    const entries = try review_history.list(ctx.arena, ctx.io, dir);
    const pair = try review_history.resolvePair(entries, args.operand(2), args.operand(3));
    const current = try review_history.loadDigest(ctx.arena, ctx.io, dir, pair.current);
    const previous = try review_history.loadDigest(ctx.arena, ctx.io, dir, pair.previous);
    try review_history.renderComparison(ctx.arena, ctx.out, current, previous);
}
