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
//! The `CI image` topic reports whether the nightly CI image build passes with
//! the newest orchengine-tools. The image builder records that in orchengine: an
//! issue labelled `tooling` whose body starts with the line
//! `<!-- ci-image-tools state=failed tools=<40 hex> -->`, and later comments
//! whose first line says `state=failed` or `state=recovered`. Only issues
//! written by a GitHub App bot count, and only comments by that same bot. The
//! newest such issue, open or closed, gives the state. One message is posted
//! when the tools start to fail, one when they pass again, and one for a new
//! failure issue.
//!
//! With CI_ZULIP_EMAIL and CI_ZULIP_API_KEY, everything about CI goes to the
//! `ci` stream as that bot: the changes of `main` and the CI image above, and
//! two more topics. `Slow tests` gets a message for each ticket `ci-slow-tests`
//! opened in orchengine: an issue labelled `quality`, by a bot, whose first line
//! is `<!-- ci-slow-test <64 hex> -->`. `Failed merges` gets one for each merge
//! build that failed. Without those settings the first two stay in
//! `#infra-updates` and the other two are off.
//!
//! Checks are deterministic `systemctl --user show` queries; no LLM step.
//! Configuration comes from the environment:
//!   ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//!   GITHUB_TOKEN: a token for thalamihq/orchengine with Contents: read and
//!   Issues: read
//!   CI_ZULIP_EMAIL, CI_ZULIP_API_KEY: optional, the bot of the `ci` stream
//!   BUILDKITE_TOKEN: optional, an API token with read_builds, for `Failed merges`
//! Flags: --check-only (print reports, post/edit nothing)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");

const stream_name = "infra-updates";
const ci_stream_name = "ci";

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
    /// The bot of the `ci` stream, or null to keep CI news in `infra-updates`.
    ci_zulip: ?zulip.Config = null,
    github_token: []const u8,
    buildkite_token: []const u8 = "",
    state_path: []const u8,
    check_only: bool = false,
};

/// A stream and the bot that posts there.
const Channel = struct {
    zclient: zulip.Client,
    stream: []const u8,

    fn post(self: Channel, topic: []const u8, content: []const u8) !void {
        _ = try self.zclient.postMessage(self.stream, topic, content);
    }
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
    const ci = ciChannel(zclient, config);
    const main_report = reportMainChanges(allocator, io, config, ci, &state);
    main_report catch |err| std.log.err("could not check the changes of main: {t}", .{err});
    const image_report = reportCiImage(allocator, io, config, ci, &state, github_api);
    image_report catch |err| std.log.err("could not report the CI image: {t}", .{err});
    const has_ci = config.ci_zulip != null;
    const slow_report = if (has_ci) reportSlowTests(allocator, io, config, ci, &state, github_api) else {};
    slow_report catch |err| std.log.err("could not report the tickets for slow tests: {t}", .{err});
    const merge_report = if (has_ci and config.buildkite_token.len > 0) reportFailedMerges(allocator, io, config, ci, &state, buildkite_api) else {};
    merge_report catch |err| std.log.err("could not report the failed merges: {t}", .{err});
    try crash_report;
    try pulse_report;
    try main_report;
    try image_report;
    try slow_report;
    try merge_report;
}

/// Where CI news goes: the CI bot's stream, or without that bot the health bot's.
fn ciChannel(zclient: zulip.Client, config: Config) Channel {
    const ci_zulip = config.ci_zulip orelse return .{ .zclient = zclient, .stream = stream_name };
    var ci_client = zclient;
    ci_client.config = ci_zulip;
    return .{ .zclient = ci_client, .stream = ci_stream_name };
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
    const zulip_config = try zulip.Config.fromEnv(env);
    var config = Config{
        .zulip = zulip_config,
        .ci_zulip = try parseCiZulip(zulip_config, env.get("CI_ZULIP_EMAIL") orelse "", env.get("CI_ZULIP_API_KEY") orelse ""),
        .github_token = env.get("GITHUB_TOKEN") orelse "",
        .buildkite_token = env.get("BUILDKITE_TOKEN") orelse "",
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

/// Null without both settings. Only one of them is a mistake that must not go unnoticed.
fn parseCiZulip(base: zulip.Config, email: []const u8, api_key: []const u8) !?zulip.Config {
    if (email.len == 0 and api_key.len == 0) return null;
    if (email.len == 0) return error.MissingCiZulipEmail;
    if (api_key.len == 0) return error.MissingCiZulipApiKey;
    var config = base;
    config.email = email;
    config.api_key = api_key;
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
    channel: Channel,
    state: *std.StringHashMap(i64),
) !void {
    // Newest first, and only the last 100 changes: about two busy days.
    const body = try githubGet(allocator, channel.zclient.http, config.github_token, "https://api.github.com/repos/" ++ main_repo ++ "/activity?ref=refs/heads/main&per_page=" ++ std.fmt.comptimePrint("{d}", .{activity_page_size}));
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
        try channel.post(main_topic, ":warning: `main` changed more often than one check can read. Older changes may be missing here: [all changes](" ++ main_activity_url ++ ")");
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
            try channel.post(main_topic, content);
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

const github_api = "https://api.github.com";
const image_topic = "CI image";
const image_issue_key = "ci_image_issue";
/// 1 after a failure message, 0 after a recovery message.
const image_failed_key = "ci_image_failed";
const image_page_size = 100;
const image_max_pages = 10;
/// Bytes of the excerpt kept from the start and, mostly the log, from the end.
/// With the longest fence they can need, the message stays under Zulip's 10000.
const excerpt_head = 800;
const excerpt_tail = 2200;

const Author = struct { id: i64, type: []const u8 };

const Issue = struct {
    number: i64,
    title: []const u8 = "",
    body: ?[]const u8 = null,
    user: ?Author = null,
    /// The issues list also returns pull requests, which have this field.
    pull_request: ?std.json.Value = null,
};

const Comment = struct { body: ?[]const u8 = null, user: ?Author = null };

const ImageMarker = struct { failed: bool, tools: []const u8 };

/// The newest state the image builder recorded, and the text that recorded it.
const ImageState = struct { issue: i64, marker: ImageMarker, body: []const u8 };

/// The marker on the first line of `body`, or null.
fn parseImageMarker(body: []const u8) ?ImageMarker {
    var lines = mem.splitScalar(u8, body, '\n');
    const line = mem.trimEnd(u8, lines.first(), " \r");
    const rest = mem.cutPrefix(u8, line, "<!-- ci-image-tools state=") orelse return null;
    const fields = mem.cutSuffix(u8, rest, " -->") orelse return null;
    const state, const tools = mem.cut(u8, fields, " tools=") orelse return null;
    const failed = mem.eql(u8, state, "failed");
    if (!failed and !mem.eql(u8, state, "recovered")) return null;
    if (tools.len != 40 or !allHex(tools)) return null;
    return .{ .failed = failed, .tools = tools };
}

/// Null when the image builder has never recorded a failure.
fn readImageState(allocator: Allocator, client: *std.http.Client, token: []const u8, api: []const u8) !?ImageState {
    for (1..image_max_pages + 1) |page| {
        const url = try allocator.print(
            "{s}/repos/" ++ main_repo ++ "/issues?labels=tooling&state=all&sort=created&direction=desc&per_page={d}&page={d}",
            .{ api, image_page_size, page },
        );
        const body = try githubGet(allocator, client, token, url);
        const issues = try std.json.parseFromSliceLeaky([]const Issue, allocator, body, .{ .ignore_unknown_fields = true });
        for (issues) |issue| {
            if (issue.pull_request != null) continue;
            const author = issue.user orelse continue;
            if (!mem.eql(u8, author.type, "Bot")) continue;
            const text = issue.body orelse continue;
            const marker = parseImageMarker(text) orelse continue;
            if (!marker.failed) continue;
            const opened: ImageState = .{ .issue = issue.number, .marker = marker, .body = text };
            return try applyComments(allocator, client, token, api, author.id, opened);
        }
        if (issues.len < image_page_size) return null;
    }
    std.log.warn("no CI image issue in the newest {d} pages of `tooling` issues", .{image_max_pages});
    return null;
}

/// Comments come oldest first, so the last marker of the issue's author wins.
fn applyComments(
    allocator: Allocator,
    client: *std.http.Client,
    token: []const u8,
    api: []const u8,
    author_id: i64,
    opened: ImageState,
) !ImageState {
    var latest = opened;
    var page: usize = 1;
    while (true) : (page += 1) {
        const url = try allocator.print(
            "{s}/repos/" ++ main_repo ++ "/issues/{d}/comments?per_page={d}&page={d}",
            .{ api, opened.issue, image_page_size, page },
        );
        const body = try githubGet(allocator, client, token, url);
        const comments = try std.json.parseFromSliceLeaky([]const Comment, allocator, body, .{ .ignore_unknown_fields = true });
        for (comments) |comment| {
            const author = comment.user orelse continue;
            if (author.id != author_id) continue;
            const text = comment.body orelse continue;
            const marker = parseImageMarker(text) orelse continue;
            latest.marker = marker;
            latest.body = text;
        }
        if (comments.len < image_page_size) return latest;
    }
}

/// Posts when the tools start to fail or pass again, and for a new failure issue.
fn reportCiImage(
    allocator: Allocator,
    io: std.Io,
    config: Config,
    channel: Channel,
    state: *std.StringHashMap(i64),
    api: []const u8,
) !void {
    const latest = try readImageState(allocator, channel.zclient.http, config.github_token, api) orelse return;
    // Issue numbers only grow. An older one is found only when the posted one was
    // deleted or lost its label, and says nothing about the build now.
    if (state.get(image_issue_key)) |posted_issue| {
        if (latest.issue < posted_issue) return;
    }
    const failure_posted = state.get(image_failed_key) == 1;
    if (latest.marker.failed) {
        if (failure_posted and state.get(image_issue_key) == latest.issue) return;
    } else if (!failure_posted) {
        return;
    }
    // A state file that cannot be written must stop this before it posts, or every run would post again.
    try saveState(allocator, io, config.state_path, state);
    try channel.post(image_topic, try formatImageMessage(allocator, latest));
    // Recorded only after Zulip accepts the message, so a failed post is retried.
    try state.put(image_issue_key, latest.issue);
    try state.put(image_failed_key, @intFromBool(latest.marker.failed));
    try saveState(allocator, io, config.state_path, state);
}

fn formatImageMessage(allocator: Allocator, latest: ImageState) ![]const u8 {
    const link = try allocator.print("[#{d}](https://github.com/" ++ main_repo ++ "/issues/{d})", .{ latest.issue, latest.issue });
    if (!latest.marker.failed) {
        return allocator.print(
            ":check: The CI image build passes again with `orchengine-tools` `{s}`: {s}",
            .{ latest.marker.tools, link },
        );
    }
    const headline = try allocator.print(
        ":warning: The CI image build failed with `orchengine-tools` `{s}`: {s}",
        .{ latest.marker.tools, link },
    );
    const excerpt = try formatExcerpt(allocator, latest.body);
    if (excerpt.len == 0) return headline;
    return mem.concat(allocator, u8, &.{ headline, "\n", try codeBlock(allocator, excerpt) });
}

/// Zulip reads nothing inside a code block, so the text cannot mention anyone.
/// A fence longer than every run of backticks in the text cannot be closed by it.
fn codeBlock(allocator: Allocator, text: []const u8) ![]const u8 {
    const fence = try allocator.alloc(u8, @max(3, longestRun(text, '`') + 1));
    @memset(fence, '`');
    return allocator.print("{s}text\n{s}\n{s}", .{ fence, text, fence });
}

/// The text after the marker line, without its middle when it is long.
fn formatExcerpt(allocator: Allocator, body: []const u8) ![]const u8 {
    const marker_end = mem.findScalar(u8, body, '\n') orelse return "";
    const text = mem.trim(u8, body[marker_end + 1 ..], " \t\r\n");
    if (text.len <= excerpt_head + excerpt_tail) return text;
    var head_end: usize = excerpt_head;
    while (head_end > 0 and isUtf8Continuation(text[head_end])) head_end -= 1;
    var tail_start = text.len - excerpt_tail;
    while (tail_start < text.len and isUtf8Continuation(text[tail_start])) tail_start += 1;
    return mem.concat(allocator, u8, &.{ text[0..head_end], "\n[...]\n", text[tail_start..] });
}

fn isUtf8Continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn longestRun(text: []const u8, wanted: u8) usize {
    var longest: usize = 0;
    var current: usize = 0;
    for (text) |byte| {
        current = if (byte == wanted) current + 1 else 0;
        longest = @max(longest, current);
    }
    return longest;
}

const slow_topic = "Slow tests";
const slow_issue_key = "slow_test_issue";

/// Whether the first line of `body` is the marker of a ticket for a slow test.
fn isSlowTestTicket(body: []const u8) bool {
    var lines = mem.splitScalar(u8, body, '\n');
    const line = mem.trimEnd(u8, lines.first(), " \r");
    const rest = mem.cutPrefix(u8, line, "<!-- ci-slow-test ") orelse return false;
    const hash = mem.cutSuffix(u8, rest, " -->") orelse return false;
    return hash.len == 64 and allHex(hash);
}

/// Posts one message for each new ticket, oldest first.
fn reportSlowTests(
    allocator: Allocator,
    io: std.Io,
    config: Config,
    channel: Channel,
    state: *std.StringHashMap(i64),
    api: []const u8,
) !void {
    var tickets: std.ArrayList(Issue) = .empty;
    for (1..image_max_pages + 1) |page| {
        const url = try allocator.print(
            "{s}/repos/" ++ main_repo ++ "/issues?labels=quality&state=all&sort=created&direction=desc&per_page={d}&page={d}",
            .{ api, image_page_size, page },
        );
        const body = try githubGet(allocator, channel.zclient.http, config.github_token, url);
        const issues = try std.json.parseFromSliceLeaky([]const Issue, allocator, body, .{ .ignore_unknown_fields = true });
        const previous = state.get(slow_issue_key) orelse {
            // Numbers only grow, so this skips every ticket from before setup.
            try state.put(slow_issue_key, if (issues.len > 0) issues[0].number else 0);
            return saveState(allocator, io, config.state_path, state);
        };
        for (issues) |issue| {
            if (issue.number <= previous or issue.pull_request != null) continue;
            const author = issue.user orelse continue;
            if (!mem.eql(u8, author.type, "Bot") or !isSlowTestTicket(issue.body orelse continue)) continue;
            // An issue opened between two requests moves the last one of a page to the next page.
            if (tickets.last()) |last| if (issue.number >= last.number) continue;
            try tickets.append(allocator, issue);
        }
        if (issues.len < image_page_size or issues[issues.len - 1].number <= previous) break;
    } else std.log.warn("only the newest {d} pages of `quality` issues were read for slow tests", .{image_max_pages});
    // A state file that cannot be written must stop this before it posts, or every run would post again.
    try saveState(allocator, io, config.state_path, state);
    while (tickets.pop()) |ticket| {
        try channel.post(slow_topic, try allocator.print(
            ":warning: A unit test keeps going over the CPU time limit: [#{d}](https://github.com/" ++ main_repo ++ "/issues/{d})\n{s}",
            .{ ticket.number, ticket.number, try codeBlock(allocator, ticket.title) },
        ));
        try state.put(slow_issue_key, ticket.number);
        try saveState(allocator, io, config.state_path, state);
    }
}

const buildkite_api = "https://api.buildkite.com";
const merge_pipeline = "orchengine/pipelines/orchengine-merge";
const merge_topic = "Failed merges";
const merge_build_key = "failed_merge_build";
const merge_page_size = 100;

const Build = struct {
    number: i64,
    branch: []const u8,
    message: ?[]const u8 = null,
    jobs: []const struct {
        /// Only jobs that run a command have both.
        name: ?[]const u8 = null,
        state: ?[]const u8 = null,
        soft_failed: ?bool = null,
    },
};

/// Posts one message for each merge build that failed, oldest first. Merges run
/// one at a time, but a build with a failed step can still have others running
/// when the next one starts and fails. So it counts as failed at its first failed step.
fn reportFailedMerges(
    allocator: Allocator,
    io: std.Io,
    config: Config,
    channel: Channel,
    state: *std.StringHashMap(i64),
    api: []const u8,
) !void {
    // Canceled builds have a state of their own.
    const url = try allocator.print(
        "{s}/v2/organizations/" ++ merge_pipeline ++ "/builds?state%5B%5D=failed&state%5B%5D=failing&per_page={d}",
        .{ api, merge_page_size },
    );
    const reply = try getWithToken(allocator, channel.zclient.http, config.buildkite_token, url, &.{});
    if (reply.status != .ok) {
        std.log.warn("Buildkite answered HTTP {d}; 401 and 403 mean that BUILDKITE_TOKEN is wrong or lacks read_builds", .{@backingInt(reply.status)});
        return error.BuildkiteHttpStatus;
    }
    // Newest first.
    const builds = try std.json.parseFromSliceLeaky([]const Build, allocator, reply.body, .{ .ignore_unknown_fields = true });
    const previous = state.get(merge_build_key) orelse {
        // Establish a baseline without posting failures from before setup.
        try state.put(merge_build_key, if (builds.len > 0) builds[0].number else 0);
        return saveState(allocator, io, config.state_path, state);
    };
    if (builds.len == merge_page_size and builds[builds.len - 1].number > previous) {
        std.log.warn("more than {d} merges failed since the last check; the oldest are not reported", .{merge_page_size});
    }
    // A state file that cannot be written must stop this before it posts, or every run would post again.
    try saveState(allocator, io, config.state_path, state);
    var index = builds.len;
    while (index > 0) {
        index -= 1;
        const build = builds[index];
        if (build.number <= previous) continue;
        try channel.post(merge_topic, try formatFailedMerge(allocator, build));
        try state.put(merge_build_key, build.number);
        try saveState(allocator, io, config.state_path, state);
    }
}

fn formatFailedMerge(allocator: Allocator, build: Build) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    try text.writer.print("Branch: {s}\n", .{build.branch});
    var lines = mem.splitScalar(u8, build.message orelse "", '\n');
    const subject = mem.trim(u8, lines.first(), " \t\r");
    if (subject.len > 0) try text.writer.print("Commit: {s}\n", .{subject});
    try text.writer.writeAll("Failed:");
    var separator: []const u8 = " ";
    for (build.jobs) |job| {
        const job_state = job.state orelse continue;
        if (job.soft_failed orelse false) continue;
        if (!mem.eql(u8, job_state, "failed") and !mem.eql(u8, job_state, "timed_out")) continue;
        try text.writer.print("{s}{s}", .{ separator, job.name orelse "a step without a name" });
        separator = ", ";
    }
    if (separator.len == 1) try text.writer.writeAll(" no step; see the build");
    return allocator.print(
        ":cross_mark: A merge failed: [build {d}](https://buildkite.com/orchengine/orchengine-merge/builds/{d})\n{s}",
        .{ build.number, build.number, try codeBlock(allocator, text.written()) },
    );
}

const HttpReply = struct { status: std.http.Status, body: []const u8 };

fn getWithToken(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8, headers: []const std.http.Header) !HttpReply {
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", token });
    var out: std.Io.Writer.Allocating = .init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        // Zig replays extra headers across a redirect, which would send the token to another host.
        .redirect_behavior = .not_allowed,
        .extra_headers = try mem.concat(allocator, std.http.Header, &.{
            &.{
                .{ .name = "Authorization", .value = authorization },
                .{ .name = "User-Agent", .value = "orchengine-tools" },
            },
            headers,
        }),
        .response_writer = &out.writer,
    });
    return .{ .status = result.status, .body = out.written() };
}

fn githubGet(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8) ![]const u8 {
    if (token.len == 0) return error.MissingGithubToken;
    const reply = try getWithToken(allocator, client, token, url, &.{
        .{ .name = "Accept", .value = "application/vnd.github+json" },
        .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
    });
    if (reply.status == .forbidden) {
        std.log.warn("GitHub answered HTTP 403 for {s}: GITHUB_TOKEN needs Contents: read and Issues: read on " ++ main_repo ++ ", or it is rate limited", .{url});
        return error.GithubForbidden;
    }
    if (reply.status != .ok) {
        std.log.warn("GitHub answered HTTP {d} for {s}", .{ @backingInt(reply.status), url });
        return error.GithubHttpStatus;
    }
    return reply.body;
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

const tools_a: [40]u8 = @splat('a');
const tools_b: [40]u8 = @splat('b');
const failed_marker = "<!-- ci-image-tools state=failed tools=" ++ tools_a ++ " -->";
const recovered_marker = "<!-- ci-image-tools state=recovered tools=" ++ tools_b ++ " -->";

/// Answers one scripted response per connection, for GitHub and Zulip alike.
const FakeHttp = struct {
    const Reply = struct { status: []const u8 = "200 OK", body: []const u8 };

    allocator: Allocator,
    server: std.Io.net.Server,
    replies: []const Reply,
    requests: std.ArrayList([]const u8) = .empty,
    done: std.atomic.Value(bool) = .init(false),

    fn serve(self: *FakeHttp) void {
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 20) catch return;
            if (ready == 0) {
                if (self.done.load(.acquire)) return;
                continue;
            }
            self.answer(io) catch return;
        }
    }

    fn answer(self: *FakeHttp, io: std.Io) !void {
        var stream = try self.server.accept(io);
        defer stream.close(io);
        var buf: [32 * 1024]u8 = undefined;
        var total: usize = 0;
        while (total < buf.len) {
            var data = [_][]u8{buf[total..]};
            const n = try stream.read(io, data[0..]);
            if (n == 0) break;
            total += n;
            const end = mem.find(u8, buf[0..total], "\r\n\r\n") orelse continue;
            var length: usize = 0;
            var headers = mem.splitSequence(u8, buf[0..end], "\r\n");
            while (headers.next()) |header| {
                const name, const value = mem.cut(u8, header, ": ") orelse continue;
                if (std.ascii.eqlIgnoreCase(name, "content-length")) length = try std.fmt.parseInt(usize, value, 10);
            }
            if (total >= end + 4 + length) break;
        }
        const index = self.requests.items.len;
        try self.requests.append(self.allocator, try self.allocator.dupe(u8, buf[0..total]));
        const reply: Reply = if (index < self.replies.len) self.replies[index] else .{ .status = "500 Unscripted", .body = "{}" };
        var writer = stream.writer(io, &.{});
        try writer.interface.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ reply.status, reply.body.len, reply.body });
        try writer.interface.flush();
        try stream.shutdown(io, .send);
    }
};

const ImageRun = struct { requests: []const []const u8, err: ?anyerror };

fn runImageReport(allocator: Allocator, state: *std.StringHashMap(i64), state_path: []const u8, replies: []const FakeHttp.Reply) !ImageRun {
    return runReport(reportCiImage, stream_name, allocator, state, state_path, replies);
}

fn runReport(
    comptime report: anytype,
    stream: []const u8,
    allocator: Allocator,
    state: *std.StringHashMap(i64),
    state_path: []const u8,
    replies: []const FakeHttp.Reply,
) !ImageRun {
    const io = std.testing.io;
    var address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var fake: FakeHttp = .{ .allocator = allocator, .server = try address.listen(io, .{}), .replies = replies };
    defer fake.server.deinit(io);
    const url = try allocator.print("http://127.0.0.1:{d}", .{fake.server.socket.address.getPort()});
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const config: Config = .{
        .zulip = .{ .server = url, .email = "mock@example.invalid", .api_key = "mock-key" },
        .github_token = "mock-token",
        .buildkite_token = "mock-buildkite",
        .state_path = state_path,
    };
    const thread = try std.Thread.spawn(.{}, FakeHttp.serve, .{&fake});
    var err: ?anyerror = null;
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = config.zulip };
    report(allocator, io, config, .{ .zclient = zclient, .stream = stream }, state, url) catch |e| {
        err = e;
    };
    fake.done.store(true, .release);
    thread.join();
    return .{ .requests = fake.requests.items, .err = err };
}

const bot: Author = .{ .id = 7, .type = "Bot" };
const other_bot: Author = .{ .id = 8, .type = "Bot" };
const person: Author = .{ .id = 9, .type = "User" };
const posted: FakeHttp.Reply = .{ .body = "{\"result\":\"success\",\"msg\":\"\",\"id\":1}" };

fn jsonReply(allocator: Allocator, value: anytype) !FakeHttp.Reply {
    return .{ .body = try std.json.Stringify.valueAlloc(allocator, value, .{}) };
}

test "parseImageMarker reads only an exact first line" {
    try std.testing.expect(parseImageMarker(failed_marker ++ "\r\nlog").?.failed);
    try std.testing.expect(!parseImageMarker(recovered_marker).?.failed);
    try std.testing.expectEqualStrings(&tools_b, parseImageMarker(recovered_marker).?.tools);
    try std.testing.expect(parseImageMarker("text\n" ++ failed_marker) == null);
    try std.testing.expect(parseImageMarker("> " ++ failed_marker) == null);
    try std.testing.expect(parseImageMarker("<!-- ci-image-tools state=failed tools=abc -->") == null);
    try std.testing.expect(parseImageMarker("<!-- ci-image-tools state=other tools=" ++ tools_a ++ " -->") == null);
}

test "the CI image is reported once per change of state, from the bot's own posts only" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try allocator.print(".zig-cache/tmp/{s}/state.json", .{tmp.sub_path});
    var state = std.StringHashMap(i64).init(allocator);

    const body = failed_marker ++ "\nkept " ++ tools_b ++ "\n@**all** broke";
    const issue: Issue = .{ .number = 20, .body = body, .user = bot };
    const issues = try jsonReply(allocator, &[_]Issue{
        .{ .number = 23, .body = body, .user = person },
        .{ .number = 22, .body = body, .user = bot, .pull_request = .{ .bool = true } },
        .{ .number = 21, .body = "no marker", .user = bot },
        issue,
    });
    const spoofed = try jsonReply(allocator, &[_]Comment{
        .{ .body = recovered_marker, .user = person },
        .{ .body = recovered_marker, .user = other_bot },
        .{ .body = "a note", .user = bot },
    });

    // A failed post records nothing, so the next run posts it.
    const refused = try runImageReport(allocator, &state, path, &.{ issues, spoofed, .{ .status = "500 Internal Server Error", .body = "{}" } });
    try std.testing.expectEqual(error.ZulipHttpStatus, refused.err.?);
    try std.testing.expectEqual(null, state.get(image_failed_key));

    const first = try runImageReport(allocator, &state, path, &.{ issues, spoofed, posted });
    try std.testing.expectEqual(null, first.err);
    try std.testing.expectEqual(@as(usize, 3), first.requests.len);
    try std.testing.expect(mem.startsWith(u8, first.requests[0], "GET /repos/thalamihq/orchengine/issues?labels=tooling&state=all&"));
    try std.testing.expect(mem.startsWith(u8, first.requests[1], "GET /repos/thalamihq/orchengine/issues/20/comments?"));
    const message = first.requests[2];
    try std.testing.expect(mem.find(u8, message, "to=infra-updates&topic=CI+image&") != null);
    try std.testing.expect(mem.find(u8, message, &tools_a) != null);
    try std.testing.expect(mem.find(u8, message, "issues%2F20%29") != null);
    // The mention is between the fences.
    try std.testing.expect(mem.find(u8, message, "%60%60%60text%0Akept") != null);
    try std.testing.expect(mem.find(u8, message, "broke%0A%60%60%60") != null);
    try std.testing.expectEqual(@as(?i64, 1), state.get(image_failed_key));
    var saved = try loadState(allocator, std.testing.io, path);
    try std.testing.expectEqual(@as(?i64, 20), saved.get(image_issue_key));

    // Another failing night.
    const again = try jsonReply(allocator, &[_]Comment{.{ .body = failed_marker, .user = bot }});
    const repeated = try runImageReport(allocator, &state, path, &.{ issues, again });
    try std.testing.expectEqual(@as(usize, 2), repeated.requests.len);

    const recovered = try jsonReply(allocator, &[_]Comment{.{ .body = recovered_marker, .user = bot }});
    const recovery = try runImageReport(allocator, &state, path, &.{ issues, recovered, posted });
    try std.testing.expectEqual(@as(usize, 3), recovery.requests.len);
    try std.testing.expect(mem.find(u8, recovery.requests[2], "passes+again") != null);
    try std.testing.expect(mem.find(u8, recovery.requests[2], &tools_b) != null);
    try std.testing.expectEqual(@as(?i64, 0), state.get(image_failed_key));
    const quiet = try runImageReport(allocator, &state, path, &.{ issues, recovered });
    try std.testing.expectEqual(@as(usize, 2), quiet.requests.len);

    // The same issue fails again, with the text of that comment.
    const relapse = try jsonReply(allocator, &[_]Comment{
        .{ .body = recovered_marker, .user = bot },
        .{ .body = failed_marker ++ "\nsecond log", .user = bot },
    });
    const relapsed = try runImageReport(allocator, &state, path, &.{ issues, relapse, posted });
    try std.testing.expectEqual(@as(usize, 3), relapsed.requests.len);
    try std.testing.expect(mem.find(u8, relapsed.requests[2], "second+log") != null);

    // A new issue posts again, even while a failure is already posted.
    const newer = try jsonReply(allocator, &[_]Issue{ .{ .number = 30, .body = body, .user = bot }, issue });
    const reopened = try runImageReport(allocator, &state, path, &.{ newer, .{ .body = "[]" }, posted });
    try std.testing.expectEqual(@as(usize, 3), reopened.requests.len);
    try std.testing.expectEqual(@as(?i64, 30), state.get(image_issue_key));

    // Without that issue in the list, an older one says nothing.
    const unlabelled = try runImageReport(allocator, &state, path, &.{ issues, recovered });
    try std.testing.expectEqual(@as(usize, 2), unlabelled.requests.len);
    try std.testing.expectEqual(@as(?i64, 1), state.get(image_failed_key));
}

test "an issue that recovered before it was seen is not reported" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = std.StringHashMap(i64).init(allocator);
    const issues = try jsonReply(allocator, &[_]Issue{.{ .number = 20, .body = failed_marker, .user = bot }});
    // The recovery is on the second page of comments.
    const full_page = try jsonReply(allocator, &@as([image_page_size]Comment, @splat(.{ .body = failed_marker, .user = bot })));
    const last_page = try jsonReply(allocator, &[_]Comment{.{ .body = recovered_marker, .user = bot }});
    const run_result = try runImageReport(allocator, &state, "unused", &.{ issues, full_page, last_page });
    try std.testing.expectEqual(null, run_result.err);
    try std.testing.expectEqual(@as(usize, 3), run_result.requests.len);
    try std.testing.expect(mem.find(u8, run_result.requests[2], "&page=2 ") != null);
    try std.testing.expectEqual(@as(u32, 0), state.count());
}

test "a token without Issues: read posts nothing" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = std.StringHashMap(i64).init(allocator);
    const run_result = try runImageReport(allocator, &state, "unused", &.{.{ .status = "403 Forbidden", .body = "{}" }});
    try std.testing.expectEqual(error.GithubForbidden, run_result.err.?);
    try std.testing.expectEqual(@as(usize, 1), run_result.requests.len);
}

test "a long excerpt keeps both ends and cannot close its code block" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const letters: [4000][2]u8 = @splat("é".*);
    const body = try mem.concat(allocator, u8, &.{ failed_marker ++ "\nstart\n", mem.asBytes(&letters), "\n````\n@**all** end" });
    const message = try formatImageMessage(allocator, .{ .issue = 1, .marker = parseImageMarker(body).?, .body = body });
    try std.testing.expect(mem.find(u8, message, "\n`````text\nstart\n") != null);
    try std.testing.expect(mem.endsWith(u8, message, "@**all** end\n`````"));
    try std.testing.expect(mem.find(u8, message, "\n[...]\n") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(message));
    try std.testing.expect(message.len < 3500);
}

test "each new ticket for a slow test is reported once, oldest first" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try allocator.print(".zig-cache/tmp/{s}/state.json", .{tmp.sub_path});
    var state = std.StringHashMap(i64).init(allocator);
    const marker = "<!-- ci-slow-test " ++ tools_a ++ tools_a[0..24].* ++ " -->";
    const old: Issue = .{ .number = 40, .title = "Slow test: old", .body = marker, .user = bot };

    // Tickets from before setup are not news.
    const before = try jsonReply(allocator, &[_]Issue{old});
    const baseline = try runReport(reportSlowTests, "ci", allocator, &state, path, &.{before});
    try std.testing.expectEqual(null, baseline.err);
    try std.testing.expectEqual(@as(usize, 1), baseline.requests.len);
    try std.testing.expect(mem.startsWith(u8, baseline.requests[0], "GET /repos/thalamihq/orchengine/issues?labels=quality&state=all&"));
    try std.testing.expectEqual(@as(?i64, 40), state.get(slow_issue_key));

    const after = try jsonReply(allocator, &[_]Issue{
        .{ .number = 46, .title = "by a person", .body = marker, .user = person },
        .{ .number = 45, .title = "a pull request", .body = marker, .user = bot, .pull_request = .{ .bool = true } },
        .{ .number = 44, .title = "no marker", .body = "text\n" ++ marker, .user = bot },
        .{ .number = 43, .title = "Slow test: ``` @**all**", .body = marker ++ "\r\ntext", .user = bot },
        .{ .number = 42, .title = "Slow test: first", .body = marker, .user = bot },
        old,
    });
    // The second post fails, so the next run sends only that one.
    const refused = try runReport(reportSlowTests, "ci", allocator, &state, path, &.{ after, posted, .{ .status = "500 Internal Server Error", .body = "{}" } });
    try std.testing.expectEqual(error.ZulipHttpStatus, refused.err.?);
    try std.testing.expect(mem.find(u8, refused.requests[1], "to=ci&topic=Slow+tests&") != null);
    try std.testing.expect(mem.find(u8, refused.requests[1], "issues%2F42%29") != null);
    var saved = try loadState(allocator, std.testing.io, path);
    try std.testing.expectEqual(@as(?i64, 42), saved.get(slow_issue_key));
    const retried = try runReport(reportSlowTests, "ci", allocator, &saved, path, &.{ after, posted });
    try std.testing.expectEqual(null, retried.err);
    try std.testing.expectEqual(@as(usize, 2), retried.requests.len);
    // The title is inside a fence that it cannot close.
    try std.testing.expect(mem.find(u8, retried.requests[1], "%60%60%60%60text%0ASlow+test%3A+%60%60%60+%40%2A%2Aall%2A%2A%0A%60%60%60%60") != null);
    const quiet = try runReport(reportSlowTests, "ci", allocator, &saved, path, &.{after});
    try std.testing.expectEqual(@as(usize, 1), quiet.requests.len);
}

test "slow test tickets on two pages are each reported once" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try allocator.print(".zig-cache/tmp/{s}/state.json", .{tmp.sub_path});
    var state = std.StringHashMap(i64).init(allocator);
    try state.put(slow_issue_key, 1);
    const marker = "<!-- ci-slow-test " ++ tools_a ++ tools_a[0..24].* ++ " -->";
    var page_issues: [image_page_size]Issue = @splat(.{ .number = 9, .user = person });
    const moved: Issue = .{ .number = 8, .title = "t", .body = marker, .user = bot };
    page_issues[page_issues.len - 1] = moved;
    const full_page = try jsonReply(allocator, &page_issues);
    // The first page's last issue comes again when another one was opened in between.
    const last_page = try jsonReply(allocator, &[_]Issue{ moved, .{ .number = 2, .title = "t", .body = marker, .user = bot } });
    const run_result = try runReport(reportSlowTests, "ci", allocator, &state, path, &.{ full_page, last_page, posted, posted });
    try std.testing.expectEqual(null, run_result.err);
    try std.testing.expectEqual(@as(usize, 4), run_result.requests.len);
    try std.testing.expect(mem.find(u8, run_result.requests[1], "&page=2 ") != null);
}

test "each failed merge is reported once, with the steps that failed" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try allocator.print(".zig-cache/tmp/{s}/state.json", .{tmp.sub_path});
    var state = std.StringHashMap(i64).init(allocator);
    const old =
        \\{"number":58,"branch":"old","message":"old","jobs":[]}
    ;
    const baseline = try runReport(reportFailedMerges, "ci", allocator, &state, path, &.{.{ .body = "[" ++ old ++ "]" }});
    try std.testing.expectEqual(null, baseline.err);
    try std.testing.expectEqual(@as(usize, 1), baseline.requests.len);
    try std.testing.expect(mem.startsWith(u8, baseline.requests[0], "GET /v2/organizations/orchengine/pipelines/orchengine-merge/builds?state%5B%5D=failed&state%5B%5D=failing&"));
    try std.testing.expect(mem.find(u8, baseline.requests[0], "Bearer mock-buildkite") != null);

    const builds: FakeHttp.Reply = .{ .body =
        \\[{"number":62,"branch":"ticket/2","message":null,"jobs":[{"type":"waiter"}]},
        \\ {"number":61,"branch":"ticket/1-a","message":"Fix @**all**\n\nmore","jobs":[
        \\  {"name":"Setup","state":"failed","soft_failed":true},{"name":"Lint","state":"passed","soft_failed":false},
        \\  {"name":"Zig tests","state":"failed","soft_failed":false},{"name":"TSan","state":"timed_out"},
        \\  {"name":"Merge into main","state":"waiting_failed"}]},
    ++ old ++ "]" };
    // The second post fails, so the next run sends only that one.
    const reported = try runReport(reportFailedMerges, "ci", allocator, &state, path, &.{ builds, posted, .{ .status = "500 Internal Server Error", .body = "{}" } });
    try std.testing.expectEqual(error.ZulipHttpStatus, reported.err.?);
    try std.testing.expect(mem.find(u8, reported.requests[1], "to=ci&topic=Failed+merges&") != null);
    try std.testing.expect(mem.find(u8, reported.requests[1], "builds%2F61%29%0A%60%60%60text%0ABranch%3A+ticket%2F1-a%0ACommit%3A+Fix+%40%2A%2Aall%2A%2A%0AFailed%3A+Zig+tests%2C+TSan%0A%60%60%60") != null);
    var saved = try loadState(allocator, std.testing.io, path);
    const retried = try runReport(reportFailedMerges, "ci", allocator, &saved, path, &.{ builds, posted });
    try std.testing.expectEqual(null, retried.err);
    try std.testing.expectEqual(@as(usize, 2), retried.requests.len);
    try std.testing.expect(mem.find(u8, retried.requests[1], "builds%2F62%29") != null);
    try std.testing.expect(mem.find(u8, retried.requests[1], "no+step") != null);
    const quiet = try runReport(reportFailedMerges, "ci", allocator, &saved, path, &.{builds});
    try std.testing.expectEqual(@as(usize, 1), quiet.requests.len);

    const refused = try runReport(reportFailedMerges, "ci", allocator, &state, path, &.{.{ .status = "401 Unauthorized", .body = "{}" }});
    try std.testing.expectEqual(error.BuildkiteHttpStatus, refused.err.?);
}

test "the CI bot needs both of its settings" {
    const base: zulip.Config = .{ .server = "https://z.invalid", .email = "health", .api_key = "k1" };
    try std.testing.expectEqual(null, try parseCiZulip(base, "", ""));
    try std.testing.expectError(error.MissingCiZulipApiKey, parseCiZulip(base, "ci", ""));
    try std.testing.expectError(error.MissingCiZulipEmail, parseCiZulip(base, "", "k2"));
    const ci = (try parseCiZulip(base, "ci", "k2")).?;
    try std.testing.expectEqualStrings("https://z.invalid", ci.server);
    try std.testing.expectEqualStrings("ci", ci.email);
    try std.testing.expectEqualStrings("k2", ci.api_key);
}

test "a state file that cannot be written stops the CI reports before they post" {
    // zlint-disable-next-line no-test-arena -- the worker allocates everything from one arena per run
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory in the place of the file.
    try tmp.dir.createDirPath(std.testing.io, "state.json");
    const path = try allocator.print(".zig-cache/tmp/{s}/state.json", .{tmp.sub_path});
    var state = std.StringHashMap(i64).init(allocator);
    try state.put(slow_issue_key, 1);
    try state.put(merge_build_key, 1);
    const marker = "<!-- ci-slow-test " ++ tools_a ++ tools_a[0..24].* ++ " -->";
    const issues = try jsonReply(allocator, &[_]Issue{.{ .number = 2, .title = "t", .body = marker, .user = bot }});
    const slow = try runReport(reportSlowTests, "ci", allocator, &state, path, &.{ issues, posted });
    try std.testing.expect(slow.err != null);
    try std.testing.expectEqual(@as(usize, 1), slow.requests.len);
    const builds: FakeHttp.Reply = .{ .body = "[{\"number\":2,\"branch\":\"b\",\"jobs\":[]}]" };
    const merges = try runReport(reportFailedMerges, "ci", allocator, &state, path, &.{ builds, posted });
    try std.testing.expect(merges.err != null);
    try std.testing.expectEqual(@as(usize, 1), merges.requests.len);
}

test "CI news stays with the health bot until there is a CI bot" {
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer client.deinit();
    var config: Config = .{
        .zulip = .{ .server = "https://z.invalid", .email = "health", .api_key = "k1" },
        .github_token = "",
        .state_path = "unused",
    };
    const zclient: zulip.Client = .{ .allocator = std.testing.allocator, .http = &client, .config = config.zulip };
    const without = ciChannel(zclient, config);
    try std.testing.expectEqualStrings("infra-updates", without.stream);
    try std.testing.expectEqualStrings("health", without.zclient.config.email);
    config.ci_zulip = .{ .server = "https://z.invalid", .email = "ci", .api_key = "k2" };
    const with = ciChannel(zclient, config);
    try std.testing.expectEqualStrings("ci", with.stream);
    try std.testing.expectEqualStrings("ci", with.zclient.config.email);
    try std.testing.expectEqualStrings("k2", with.zclient.config.api_key);
}
