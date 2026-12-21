//! orch-usage: quota, allowance and usage-review backend for OpenCode.
//!
//! Every command prints display-ready JSON with `--json` (the contract the JS
//! server plugin and the Rune plugin read) or plain text otherwise. The process
//! is stateless apart from the history database; the server plugin calls it
//! per request. See `DESIGN.md`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

const allowance = @import("allowance.zig");
const allowance_plans = @import("allowance_plans.zig");
const allowance_store = @import("allowance_store.zig");
const history = @import("history.zig");
const opencode_db = @import("opencode_db.zig");
const paths = @import("paths.zig");
const pricing = @import("pricing.zig");
const providers = @import("providers.zig");
const review_cli = @import("review_cli.zig");
const review_time = @import("review_time.zig");
const text = @import("text.zig");
const types = @import("types.zig");

const usage =
    \\usage: orch-usage <command> [options]
    \\
    \\commands:
    \\  quota       check provider quotas
    \\              --json  --provider ID  --record (append readings to history)
    \\              --credentials-stdin (read {"credentials":[...]} from stdin
    \\              instead of opencode.db; how the server plugin passes logins)
    \\  allowance   per-model subscription multipliers and month spend from stored samples
    \\              --json  --provider ID  --days N (default 30)  --sync (update samples first)
    \\  integrations  OpenCode integration ids the providers read
    \\              --json ({"integration_ids":[...]}); else one id per line
    \\  review      daily usage review: report, week, labels, done, history, doctor
    \\              (`orch-usage review --help` lists its options)
    \\  import-history [PATH]
    \\              import the PR #145 allowance-history.jsonl into history.sqlite
    \\              (default PATH: $XDG_STATE_HOME/opencode/opencode-quota/allowance-history.jsonl)
    \\
;

pub const Options = struct {
    command: Command,
    json: bool = false,
    record: bool = false,
    sync: bool = false,
    credentials_stdin: bool = false,
    provider: ?[]const u8 = null,
    days: u32 = 30,
    /// Positional argument of `import-history`.
    path: ?[]const u8 = null,
    /// Everything after `review`, parsed by `review_cli`.
    rest: []const []const u8 = &.{},
};

pub const Command = enum { quota, allowance, integrations, review, import_history, help };

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = init.io;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    defer args.deinit();
    _ = args.next();
    const options = parseOptions(arena, &args) catch |err| {
        std.log.err("{t}\n{s}", .{ err, usage });
        std.process.exit(2);
    };

    var out_buf: [16 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;

    switch (options.command) {
        .help => try out.writeAll(usage),
        .quota => try runQuota(init.gpa, arena, io, init.environ_map, options, out),
        .allowance => try runAllowance(init.gpa, arena, io, init.environ_map, options, out),
        .import_history => try runImportHistory(arena, io, init.environ_map, options, out),
        .integrations => try runIntegrations(options, out),
        .review => try review_cli.run(.{
            .arena = arena,
            .io = io,
            .env = init.environ_map,
            .now_ms = nowMs(io),
            .out = out,
        }, options.rest),
    }
    try out.flush();
}

fn parseOptions(arena: Allocator, args: *std.process.Args.Iterator) !Options {
    const name = args.next() orelse return .{ .command = .help };
    if (mem.eql(u8, name, "--help") or mem.eql(u8, name, "-h")) return .{ .command = .help };
    var options: Options = .{
        .command = if (mem.eql(u8, name, "import-history"))
            .import_history
        else
            std.meta.stringToEnum(Command, name) orelse return error.UnknownCommand,
    };
    if (options.command == .review) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        options.rest = try rest.toOwnedSlice(arena);
        return options;
    }
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--help") or mem.eql(u8, arg, "-h")) {
            options.command = .help;
        } else if (options.command == .import_history and options.path == null and !mem.startsWith(u8, arg, "-")) {
            options.path = arg;
        } else if (mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (mem.eql(u8, arg, "--record")) {
            options.record = true;
        } else if (mem.eql(u8, arg, "--sync")) {
            options.sync = true;
        } else if (mem.eql(u8, arg, "--credentials-stdin")) {
            options.credentials_stdin = true;
        } else if (mem.eql(u8, arg, "--provider")) {
            options.provider = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--days")) {
            const value = args.next() orelse return error.MissingFlagValue;
            options.days = try std.fmt.parseInt(u32, value, 10);
        } else {
            return error.UnknownFlag;
        }
    }
    return options;
}

fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.real.now(io).toMicroseconds(), 1000));
}

fn runQuota(scratch: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options, out: *Io.Writer) !void {
    const now_ms = nowMs(io);
    const creds = if (options.credentials_stdin)
        try readStdinCredentials(arena, io)
    else
        try opencode_db.readCredentials(arena, io, try paths.opencodeDb(arena, env));

    // The same file keeps the polling state (attempts, cooldowns, last good rows).
    // Without a usable one no provider is asked: each reports why in the snapshot.
    const history_path: ?[]const u8 = paths.historyDb(arena, env) catch |err| blk: {
        std.log.warn("history database path unavailable: {t}", .{err});
        break :blk null;
    };
    const snapshot = try providers.fetchAll(arena, io, env, creds, now_ms, options.provider, history_path);
    if (options.record) {
        recordSnapshot(arena, io, history_path, snapshot);
        syncAllowance(scratch, arena, io, env, history_path, now_ms);
    }
    if (options.json) {
        try std.json.Stringify.value(snapshot, .{}, out);
        try out.writeByte('\n');
    } else {
        try text.snapshot(out, snapshot);
    }
}

/// Advance the incremental allowance store after recording readings. Like `recordSnapshot`,
/// a failure only warns on stderr so the quota snapshot is still printed and exits 0.
fn syncAllowance(scratch: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, history_path: ?[]const u8, now_ms: i64) void {
    const db_path = history_path orelse return;
    const table = pricing.PriceTable.loadLeaky(arena) catch |err| {
        std.log.warn("allowance samples not synced: {t}", .{err});
        return;
    };
    allowance_store.sync(scratch, arena, io, env, db_path, &table, now_ms) catch |err| {
        std.log.warn("allowance samples not synced: {t}", .{err});
    };
}

/// Append the snapshot's readings to the history. A failure only warns on
/// stderr: the snapshot is still printed and the command still exits 0, because
/// the JS plugin (`plugin/binary.js`) rejects any non-zero exit and drops stdout,
/// which would lose quota rows that were already fetched (and that the polling
/// limits already counted). A broken history shows up as the providers' own
/// "history database unavailable" failures.
fn recordSnapshot(arena: Allocator, io: Io, history_path: ?[]const u8, snapshot: types.Snapshot) void {
    const db_path = history_path orelse {
        std.log.warn("quota readings not recorded: history database path unavailable", .{});
        return;
    };
    const readings = history.readingsFromSnapshot(arena, snapshot) catch |err| {
        std.log.warn("quota readings not recorded: {t}", .{err});
        return;
    };
    history.record(arena, io, db_path, readings) catch |err| {
        std.log.warn("quota readings not recorded: {t}", .{err});
    };
}

fn runIntegrations(options: Options, out: *Io.Writer) !void {
    if (options.json) {
        try std.json.Stringify.value(.{ .integration_ids = providers.integration_ids }, .{}, out);
        try out.writeByte('\n');
    } else {
        for (providers.integration_ids) |id| try out.print("{s}\n", .{id});
    }
}

fn runAllowance(scratch: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options, out: *Io.Writer) !void {
    const now_ms = nowMs(io);
    const db_path = try paths.historyDb(arena, env);
    if (options.sync or !allowance_store.isBackfilled(arena, io, db_path)) {
        const table = try pricing.PriceTable.loadLeaky(arena);
        try allowance_store.sync(scratch, arena, io, env, db_path, &table, now_ms);
    }
    const since_ms = now_ms - @as(i64, options.days) * std.time.ms_per_day;
    const month = try review_time.localMonthKey(arena, now_ms);
    const readings = try history.load(arena, io, db_path, since_ms);
    const stored = try allowance_store.load(arena, io, db_path, month, since_ms, options.provider);
    const plans = try allowance_plans.load(arena, io, env);
    const report = try allowance.estimateFromSamples(arena, readings, stored, plans, now_ms, options.provider);
    if (options.json) {
        try std.json.Stringify.value(report, .{}, out);
        try out.writeByte('\n');
    } else {
        try text.allowance(out, report);
    }
}

fn runImportHistory(arena: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options, out: *Io.Writer) !void {
    const jsonl_path = options.path orelse try paths.legacyHistoryJsonl(arena, env);
    const history_path = try paths.historyDb(arena, env);
    const added = try history.importJsonl(arena, io, history_path, jsonl_path);
    try out.print("imported {d} readings from {s} into {s}\n", .{ added, jsonl_path, history_path });
}

const StdinCredentials = struct { credentials: []types.Credential };

fn readStdinCredentials(arena: Allocator, io: Io) ![]types.Credential {
    var in_buf: [16 * 1024]u8 = undefined;
    var stdin = Io.File.stdin().reader(io, &in_buf);
    const data = try stdin.interface.allocRemaining(arena, .limited(8 * 1024 * 1024));
    const parsed = try std.json.parseFromSliceLeaky(StdinCredentials, arena, data, .{ .ignore_unknown_fields = true });
    return parsed.credentials;
}

test "parse quota options" {
    _ = Options{ .command = .quota, .json = true };
}

const sample_snapshot: types.Snapshot = .{ .generated_at_ms = 5, .providers = &.{.{
    .id = "anthropic",
    .name = "Claude",
    .ok = true,
    .rows = &.{.{ .id = "anthropic.c.weekly", .provider_id = "anthropic", .credential_id = "c", .label = "Weekly", .percent_remaining = 40, .value_text = "40% left" }},
}} };

test "a history that cannot be written does not stop the snapshot being printed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);

    // A directory where the database should be, and no path at all: warn, return.
    recordSnapshot(arena, std.testing.io, dir, sample_snapshot);
    recordSnapshot(arena, std.testing.io, null, sample_snapshot);

    // A working path records.
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });
    recordSnapshot(arena, std.testing.io, db_path, sample_snapshot);
    try std.testing.expectEqual(@as(usize, 1), (try history.load(arena, std.testing.io, db_path, 0)).len);
}
