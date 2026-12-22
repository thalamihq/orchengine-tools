//! Health worker (Pulse · Health Intern): posts service-health status to
//! the private `#infra-updates` Zulip stream.
//!
//! Runs on the PC (systemd user timer, every 5 minutes) and maintains exactly one
//! message in the single `Pulse` topic: it finds Pulse's previous message
//! (state file id first, then topic discovery) and edits it in place, or
//! posts a new one when none exists. All checks (services, Zulip API,
//! credential expiry facts) live in that one bullet list. Process crashes
//! also get incident messages in a separate PR worker crashes topic, and
//! so does every change of orchengine's `main` that Buildkite did not make.
//!
//! Checks are deterministic `systemctl --user show` queries; no LLM step.
//! Configuration comes from the environment:
//!   ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//!   GITHUB_TOKEN: reads the contents of thalamihq/orchengine
//! Flags: --check-only (print reports, post/edit nothing)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");

const stream_name = "infra-updates";

const Check = struct {
    topic: []const u8,
    unit: []const u8,
};

const checks = [_]Check{
    .{ .topic = "pr-worker", .unit = "orchengine-worker.service" },
    .{ .topic = "report-worker", .unit = "report-worker.service" },
    .{ .topic = "patch-worker", .unit = "patch-worker.timer" },
    .{ .topic = "benchmark-worker", .unit = "benchmark-worker.timer" },
};

const Result = struct {
    topic: []const u8,
    unit: []const u8,
    state: []const u8,
    restarts: []const u8,
    since: []const u8,
};

const Config = struct {
    zulip: zulip.Config,
    github_token: []const u8,
    state_path: []const u8,
    check_only: bool = false,
};

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    try run(arena.allocator(), init);
}

fn run(allocator: Allocator, init: std.process.Init) !void {
    const io = init.io;
    const config = try parseConfig(allocator, init);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = config.zulip };

    const zulip_ok = blk: {
        zclient.me() catch break :blk false;
        break :blk true;
    };

    var results: std.ArrayList(Result) = .empty;
    for (checks) |check| {
        const result = checkUnit(allocator, io, check) catch Result{
            .topic = check.topic,
            .unit = check.unit,
            .state = "unknown",
            .restarts = "?",
            .since = "",
        };
        try results.append(allocator, result);
    }

    const content = try formatCombinedReport(allocator, zulip_ok, results.items);
    if (config.check_only) {
        std.debug.print("{s}\n", .{content});
        return;
    }
    var state = try loadState(allocator, io, config.state_path);
    const crash_report = reportPrWorkerCrashes(allocator, io, config.state_path, zclient, &state);
    const pulse_report = updatePulse(allocator, io, config.state_path, zclient, content, &state);
    // One failure must not hide another, and only one error can be returned.
    crash_report catch |err| std.log.err("could not report the PR worker's crashes: {t}", .{err});
    pulse_report catch |err| std.log.err("could not update the health report: {t}", .{err});
    // Last, so that a GitHub request that hangs cannot hold back the reports and errors above.
    const main_report = reportMainChanges(allocator, io, config, zclient, &state);
    main_report catch |err| std.log.err("could not check the changes of main: {t}", .{err});
    try crash_report;
    try pulse_report;
    try main_report;
}

fn updatePulse(
    allocator: Allocator,
    io: std.Io,
    state_path: []const u8,
    zclient: zulip.Client,
    content: []const u8,
    state: *std.StringHashMap(i64),
) !void {
    const id = try upsertTopicMessage(allocator, zclient, "Pulse", content, state);
    try state.put("Pulse", id);
    try saveState(allocator, io, state_path, state);
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .github_token = env.get("GITHUB_TOKEN") orelse "",
        .state_path = try allocator.print("{s}/.local/state/health-worker/state.json", .{home}),
    };
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--check-only")) {
            config.check_only = true;
        } else if (mem.eql(u8, arg, "--state")) {
            config.state_path = args.next() orelse return error.MissingFlagValue;
        } else {
            return error.UnknownArgument;
        }
    }
    return config;
}

/// Topic -> message id map persisted between runs. The state file is the
/// primary idempotency mechanism (edit by id); topic discovery via the
/// messages API is only a fallback for a missing/corrupt-free state.
/// Corrupt state is an error, never a silent reset (which would repost).
fn loadState(allocator: Allocator, io: std.Io, path: []const u8) !std.StringHashMap(i64) {
    var map = std.StringHashMap(i64).init(allocator);
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return map;
        return err;
    };
    defer allocator.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch
        return error.CorruptState;
    defer parsed.deinit();
    if (parsed.value != .object) return error.CorruptState;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .integer) return error.CorruptState;
        try map.put(try allocator.dupe(u8, entry.key_ptr.*), entry.value_ptr.integer);
    }
    return map;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: *std.StringHashMap(i64)) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{");
    var it = state.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.writer.writeAll(",");
        first = false;
        try out.writer.print("\"{s}\":{d}", .{ entry.key_ptr.*, entry.value_ptr.* });
    }
    try out.writer.writeAll("}\n");
    const tmp_path = try mem.concat(allocator, u8, &.{ path, ".tmp" });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, out.written());
        try file.sync(io);
    }
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io);
}

const crash_topic = "PR worker crashes";
const crash_cursor_key = "pr_worker_crash_timestamp_us";

const Crash = struct {
    __REALTIME_TIMESTAMP: []const u8,
    EXIT_CODE: []const u8,
    EXIT_STATUS: []const u8,
    USER_INVOCATION_ID: ?[]const u8 = null,
};

fn reportPrWorkerCrashes(
    allocator: Allocator,
    io: std.Io,
    state_path: []const u8,
    zclient: zulip.Client,
    state: *std.StringHashMap(i64),
) !void {
    const previous = state.get(crash_cursor_key) orelse {
        // Establish a baseline without posting crashes from before setup.
        try state.put(crash_cursor_key, std.Io.Clock.real.now(io).toMicroseconds());
        return saveState(allocator, io, state_path, state);
    };
    const since = try allocator.print("--since=@{d}.{d:0>6}", .{
        @divFloor(previous, std.time.us_per_s), @as(u32, @intCast(@mod(previous, std.time.us_per_s))),
    });
    const result = try std.process.run(allocator, io, .{
        .argv = &.{
            "journalctl",                                               "--user",           "--no-pager",                          "--output=json",
            "--output-fields=EXIT_CODE,EXIT_STATUS,USER_INVOCATION_ID", since,              "USER_UNIT=orchengine-worker.service", "MESSAGE_ID=98e322203f7a4ed290d09fe03c09fe15",
            "EXIT_CODE=dumped",                                         "EXIT_CODE=killed",
        },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        std.log.err("PR worker journal query ({s}) failed: {s}", .{ since, mem.trimEnd(u8, result.stderr, "\n") });
        return error.CrashJournalReadFailed;
    }

    var lines = mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Crash, allocator, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const crash = parsed.value;
        const timestamp = try std.fmt.parseInt(i64, crash.__REALTIME_TIMESTAMP, 10);
        if (timestamp <= previous) continue;
        const signal = try std.fmt.parseInt(u8, crash.EXIT_STATUS, 10);
        if (signal != 1 and signal != 2 and signal != 15) {
            const summary = try formatCrash(allocator, crash, timestamp, signal);
            const known_panic = sawNullValuePanic(allocator, io, crash) catch false;
            const diagnostics = try formatDiagnostics(allocator, crash, timestamp, signal, known_panic);
            const attachment = try zclient.uploadText(diagnostics);
            const content = try allocator.print("{s}\n- [Debug report]({s})", .{ summary, attachment });
            _ = try zclient.postMessage(stream_name, crash_topic, content);
        }
        // Checkpoint only after Zulip accepts the message. A crash between
        // the post and the checkpoint can replay the last alert.
        try state.put(crash_cursor_key, timestamp);
        try saveState(allocator, io, state_path, state);
    }
}

fn formatCrash(allocator: Allocator, crash: Crash, timestamp: i64, signal: u8) ![]u8 {
    const seconds = @divFloor(timestamp, std.time.us_per_s);
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const day = epoch.getEpochDay().calculateYearDay().calculateMonthDay();
    const time = epoch.getDaySeconds();
    return allocator.print(
        "- PR worker terminated by signal {d} ({s}) at {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC.\n" ++
            "- See the [crash investigation](https://github.com/thalamihq/orchengine-tools/issues/123) and the local journal for details.",
        .{
            signal,                                      if (mem.eql(u8, crash.EXIT_CODE, "dumped")) "core-dump exit" else "signal exit",
            epoch.getEpochDay().calculateYearDay().year, day.month.numeric(),
            day.day_index + 1,                           time.getHoursIntoDay(),
            time.getMinutesIntoHour(),                   time.getSecondsIntoMinute(),
        },
    );
}

const main_topic = "main changed outside Buildkite";
const main_cursor_key = "orchengine_main_activity_id";
const main_repo = "thalamihq/orchengine";
const main_activity_url = "https://github.com/" ++ main_repo ++ "/activity?ref=main";
const activity_page_size = 100;
/// The GitHub App that merges for the Buildkite pipeline.
const publisher_login = "orchengine-ci[bot]";

/// One entry of GitHub's activity log. Ids grow with time.
const Activity = struct {
    id: i64,
    before: []const u8,
    after: []const u8,
    timestamp: []const u8,
    activity_type: []const u8,
    actor: ?struct { login: []const u8 } = null,
};

/// Posts one message for each change of `main` that the publisher did not make.
fn reportMainChanges(
    allocator: Allocator,
    io: std.Io,
    config: Config,
    zclient: zulip.Client,
    state: *std.StringHashMap(i64),
) !void {
    // Newest first, and only the last 100 changes: about two busy days.
    const body = try githubGet(allocator, zclient.http, config.github_token, "https://api.github.com/repos/" ++ main_repo ++ "/activity?ref=refs/heads/main&per_page=" ++ std.fmt.comptimePrint("{d}", .{activity_page_size}));
    const activities = try std.json.parseFromSliceLeaky([]const Activity, allocator, body, .{ .ignore_unknown_fields = true });
    if (activities.len == 0) return;
    const previous = state.get(main_cursor_key) orelse {
        // Establish a baseline without posting changes from before setup.
        try state.put(main_cursor_key, activities[0].id);
        return saveState(allocator, io, config.state_path, state);
    };
    // A state file that cannot be written must stop this before it posts, or every run would post again.
    try saveState(allocator, io, config.state_path, state);
    if (missesOlderChanges(activities, previous)) {
        _ = try zclient.postMessage(stream_name, main_topic, ":warning: `main` changed more often than one check can read. Older changes may be missing here: [all changes](" ++ main_activity_url ++ ")");
        // The gap is reported, so the next run must not report it again.
        try state.put(main_cursor_key, activities[activities.len - 1].id - 1);
        try saveState(allocator, io, config.state_path, state);
    }
    var index = activities.len;
    while (index > 0) {
        index -= 1;
        const activity = activities[index];
        if (activity.id <= state.get(main_cursor_key).?) continue;
        if (try formatMainChange(allocator, activity)) |content| {
            _ = try zclient.postMessage(stream_name, main_topic, content);
        }
        // Checkpoint only after Zulip accepts the message, so a failure repeats an alert instead of losing one.
        try state.put(main_cursor_key, activity.id);
        try saveState(allocator, io, config.state_path, state);
    }
}

/// A full page that does not reach back to the last reported change.
fn missesOlderChanges(activities: []const Activity, previous: i64) bool {
    return activities.len >= activity_page_size and activities[activities.len - 1].id > previous;
}

/// Null when the publisher made the change.
fn formatMainChange(allocator: Allocator, activity: Activity) !?[]const u8 {
    const login = if (activity.actor) |actor| actor.login else "someone unknown";
    if (mem.eql(u8, login, publisher_login)) return null;
    const how = if (mem.eql(u8, activity.activity_type, "pr_merge"))
        "merged a pull request on GitHub"
    else if (mem.eql(u8, activity.activity_type, "push"))
        "pushed to `main`"
    else if (mem.eql(u8, activity.activity_type, "force_push"))
        "force-pushed `main`"
    else
        try allocator.print("changed `main` ({s})", .{activity.activity_type});
    // A comparison is empty or broken after a force push and for a created or deleted branch.
    const is_forward = mem.eql(u8, activity.activity_type, "pr_merge") or mem.eql(u8, activity.activity_type, "push");
    const link = if (is_forward)
        try allocator.print("https://github.com/" ++ main_repo ++ "/compare/{s}...{s}", .{ activity.before, activity.after })
    else
        main_activity_url;
    return try allocator.print(
        ":warning: **{s}** {s} at {s}: [changes]({s})\n" ++
            "- This skipped the full Buildkite checks that run before a merge.\n" ++
            "- If a Buildkite merge was running, it is refused and needs a new build.\n" ++
            "- Next time, use the Merge button on the pull request's Buildkite build.",
        .{ login, how, activity.timestamp, link },
    );
}

fn githubGet(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8) ![]const u8 {
    if (token.len == 0) return error.MissingGithubToken;
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", token });
    var out: std.Io.Writer.Allocating = .init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        // Zig replays extra headers across a redirect, which would send the token to another host.
        .redirect_behavior = .not_allowed,
        .extra_headers = &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
            .{ .name = "User-Agent", .value = "orchengine-tools" },
        },
        .response_writer = &out.writer,
    });
    if (result.status != .ok) {
        std.log.err("GitHub answered HTTP {d}", .{@backingInt(result.status)});
        return error.GithubHttpStatus;
    }
    return out.written();
}

fn sawNullValuePanic(allocator: Allocator, io: std.Io, crash: Crash) !bool {
    const id = crash.USER_INVOCATION_ID orelse return false;
    if (id.len != 32 or !allHex(id)) return false;
    const invocation = try allocator.print("_SYSTEMD_INVOCATION_ID={s}", .{id});
    const result = try std.process.run(allocator, io, .{
        .argv = &.{
            "journalctl",                               "--user",   "--no-pager", "--quiet", "--lines=1", "--output=cat",
            "--grep=panic: attempt to use null value$", invocation,
        },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success() and result.stdout.len > 0;
}

fn formatDiagnostics(allocator: Allocator, crash: Crash, timestamp: i64, signal: u8, known_panic: bool) ![]u8 {
    const seconds = @divFloor(timestamp, std.time.us_per_s);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    try writer.print(
        "OrchEngine PR worker crash\nUnit: orchengine-worker.service (user)\n" ++
            "Unix timestamp (microseconds): {d}\nExit: {s}; signal {d}\n\n" ++
            "Journal around the crash (on the worker PC):\n" ++
            "journalctl --user -u orchengine-worker.service --since=@{d} --until=@{d} --no-pager\n",
        .{ timestamp, if (mem.eql(u8, crash.EXIT_CODE, "dumped")) "core-dump exit" else "signal exit", signal, seconds - 120, seconds + 15 },
    );
    if (known_panic) try writer.writeAll("\nRecognized Zig panic: attempt to use null value\n");
    if (crash.USER_INVOCATION_ID) |id| {
        if (id.len == 32 and allHex(id)) {
            try writer.print(
                "\nSystemd invocation: {s}\n" ++
                    "journalctl --user _SYSTEMD_INVOCATION_ID={s} --no-pager\n",
                .{ id, id },
            );
        }
    }
    try writer.print(
        "\nCore metadata/backtrace, if retained (on the worker PC):\n" ++
            "coredumpctl --since=@{d} --until=@{d} info pr-worker\n" ++
            "\nIssue: https://github.com/thalamihq/orchengine-tools/issues/123\n",
        .{ seconds - 5, seconds + 15 },
    );
    return out.toOwnedSlice();
}

fn allHex(value: []const u8) bool {
    for (value) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

fn checkUnit(allocator: Allocator, io: std.Io, check: Check) !Result {
    const argv = [_][]const u8{
        "systemctl", "--user",               "show", check.unit,
        "-p",        "ActiveState",          "-p",   "NRestarts",
        "-p",        "ActiveEnterTimestamp",
    };
    const result = try std.process.run(allocator, io, .{
        .argv = &argv,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return error.SystemctlFailed;
    return parseShowOutput(allocator, check, result.stdout);
}

fn parseShowOutput(allocator: Allocator, check: Check, output: []const u8) !Result {
    var result = Result{ .topic = check.topic, .unit = check.unit, .state = "unknown", .restarts = "?", .since = "" };
    var lines = mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "ActiveState=")) {
            result.state = try allocator.dupe(u8, line["ActiveState=".len..]);
        } else if (mem.startsWith(u8, line, "NRestarts=")) {
            result.restarts = try allocator.dupe(u8, line["NRestarts=".len..]);
        } else if (mem.startsWith(u8, line, "ActiveEnterTimestamp=")) {
            result.since = try allocator.dupe(u8, line["ActiveEnterTimestamp=".len..]);
        }
    }
    return result;
}

/// Known credential facts that do not change between runs. Expiry dates
/// are constants of the issued credentials; updating them is a code
/// change made when the credential is rotated/replaced.
const credential_facts = [_][]const u8{
    "Worker GitHub token: dedicated read-only token pending (human gh copy in use)",
    "Cloudflare setup token: revoke pending (dashboard)",
    "Benchmark history PAT: expires 2027-01-07 (replace with GitHub App)",
};

fn formatCombinedReport(allocator: Allocator, zulip_ok: bool, results: []const Result) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("<!-- health:Pulse -->\n");
    try out.writer.print("- Zulip API: {s}\n", .{if (zulip_ok) "reachable" else "unreachable"});
    for (results) |result| {
        if (mem.eql(u8, result.restarts, "?")) {
            try out.writer.print("- {s} ({s}): {s}\n", .{ result.topic, result.unit, result.state });
        } else {
            try out.writer.print("- {s} ({s}): {s}, restarts {s}\n", .{ result.topic, result.unit, result.state, result.restarts });
        }
        if (result.since.len > 0) {
            try out.writer.print("  - Since: {s}\n", .{result.since});
        }
    }
    for (credential_facts) |fact| {
        try out.writer.print("- Credentials: {s}\n", .{fact});
    }
    return out.toOwnedSlice();
}

/// Maintains the single bot message in a topic. Primary path: edit the
/// message id recorded in the state file. Fallback: discover Pulse's
/// message in the topic (marker match first, then any bot-authored
/// message, e.g. manually seeded status cards) and adopt it. Only when
/// neither exists is a new message posted.
fn upsertTopicMessage(allocator: Allocator, zclient: zulip.Client, topic: []const u8, content: []const u8, state: *std.StringHashMap(i64)) !i64 {
    if (state.get(topic)) |id| {
        if (zclient.editMessage(id, content)) |_| {
            return id;
        } else |_| {}
    }
    const marker = try allocator.print("<!-- health:{s} -->", .{topic});
    const messages = try zclient.streamTopicMessages(stream_name, topic);
    var fallback_id: ?i64 = null;
    for (messages) |message| {
        if (!mem.eql(u8, message.sender_email, zclient.config.email)) continue;
        if (mem.find(u8, message.content, marker) != null) {
            try zclient.editMessage(message.id, content);
            return message.id;
        }
        if (fallback_id == null) fallback_id = message.id;
    }
    if (fallback_id) |id| {
        try zclient.editMessage(id, content);
        return id;
    }
    return zclient.postMessage(stream_name, topic, content);
}

test "parseShowOutput reads systemctl fields" {
    const allocator = std.testing.allocator;
    const check = Check{ .topic = "pr-worker", .unit = "orchengine-worker.service" };
    const output =
        \\ActiveState=active
        \\NRestarts=3
        \\ActiveEnterTimestamp=Wed 2026-12-09 16:17:47 -03
        \\
    ;
    const result = try parseShowOutput(allocator, check, output);
    defer allocator.free(result.state);
    defer allocator.free(result.restarts);
    defer allocator.free(result.since);
    try std.testing.expectEqualStrings("active", result.state);
    try std.testing.expectEqualStrings("3", result.restarts);
    try std.testing.expectEqualStrings("Wed 2026-12-09 16:17:47 -03", result.since);
}

test "formatCombinedReport emits marker and bullets" {
    const allocator = std.testing.allocator;
    const content = try formatCombinedReport(allocator, true, &.{
        .{
            .topic = "pr-worker",
            .unit = "orchengine-worker.service",
            .state = "active",
            .restarts = "0",
            .since = "Wed 2026-12-09 16:17:47 -03",
        },
    });
    defer allocator.free(content);
    try std.testing.expect(mem.startsWith(u8, content, "<!-- health:Pulse -->"));
    try std.testing.expect(mem.find(u8, content, "- pr-worker (orchengine-worker.service): active, restarts 0") != null);
    try std.testing.expect(mem.find(u8, content, "- Credentials:") != null);
}

test "crash diagnostics identify the invocation and keep the core local" {
    const allocator = std.testing.allocator;
    const text = try formatDiagnostics(allocator, .{
        .__REALTIME_TIMESTAMP = "1796852257000000",
        .EXIT_CODE = "dumped",
        .EXIT_STATUS = "6",
        .USER_INVOCATION_ID = "00112233445566778899aabbccddeeff",
    }, 1796852257000000, 6, true);
    defer allocator.free(text);
    try std.testing.expect(mem.find(u8, text, "core-dump exit; signal 6") != null);
    try std.testing.expect(mem.find(u8, text, "Recognized Zig panic: attempt to use null value") != null);
    try std.testing.expect(mem.find(u8, text, "_SYSTEMD_INVOCATION_ID=00112233445566778899aabbccddeeff") != null);
    try std.testing.expect(mem.find(u8, text, "coredumpctl --since=@1796852252") != null);
}

test "a change of main is reported unless the publisher made it" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const body =
        \\[{"id":3,"before":"b","after":"c","timestamp":"2026-12-22T03:17:56Z","activity_type":"pr_merge","actor":{"login":"someone","id":1},"ref":"refs/heads/main"},
        \\ {"id":2,"before":"a","after":"b","timestamp":"2026-12-22T03:00:00Z","activity_type":"push","actor":{"login":"orchengine-ci[bot]"}},
        \\ {"id":1,"before":"0","after":"a","timestamp":"2026-12-22T02:00:00Z","activity_type":"force_push","actor":null}]
    ;
    const activities = try std.json.parseFromSliceLeaky([]const Activity, allocator, body, .{ .ignore_unknown_fields = true });
    const merged = (try formatMainChange(allocator, activities[0])).?;
    try std.testing.expect(mem.find(u8, merged, "**someone** merged a pull request on GitHub at 2026-12-22T03:17:56Z") != null);
    try std.testing.expect(mem.find(u8, merged, "/compare/b...c)") != null);
    try std.testing.expect(try formatMainChange(allocator, activities[1]) == null);
    try std.testing.expect(mem.find(u8, (try formatMainChange(allocator, activities[2])).?, "**someone unknown** force-pushed `main` at 2026-12-22T02:00:00Z: [changes](" ++ main_activity_url ++ ")") != null);
}

test "a full page that starts after the last reported change misses some" {
    var page: [activity_page_size]Activity = undefined;
    for (&page, 0..) |*entry, index| {
        const age: i64 = @intCast(index);
        entry.* = .{ .id = 1000 - age, .before = "", .after = "", .timestamp = "", .activity_type = "push" };
    }
    try std.testing.expect(missesOlderChanges(&page, 900));
    try std.testing.expect(!missesOlderChanges(&page, 901));
    try std.testing.expect(!missesOlderChanges(page[0..50], 900));
}
