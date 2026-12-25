//! Benchmark worker (Pickle · Benchmark Intern): records nightly benchmark
//! runs, publishes the dashboard, and posts summaries to the `#benchmarks`
//! Zulip stream.
//!
//! Runs on the PC (systemd user timer, every 15 minutes). The secrets that
//! write the history and the dashboard live here, not in CI. Each tick:
//!
//! 1. Publish. The `benchmark.yml` workflow hands its merged results over in
//!    the log of its `Hand over the benchmark results` job, as one line
//!    `benchmark-results-base64: <base64>`. For each completed scheduled or
//!    manual run on `main` of thalamihq/orchengine, oldest first, that the
//!    history lacks (or has without `postgres`, which a re-run can add), the
//!    worker downloads that job's log, decodes the results and validates them
//!    strictly (`validateResults`: the dashboard renders them as HTML). A
//!    refused attempt, or a log that is gone (404/410), is remembered, posted
//!    once to Zulip (`publishing_topic`: run link and reason only) and not
//!    tried again until a re-run; a run without the job (older runs) is
//!    skipped. Accepted results become a history entry with `run_id` and
//!    `workflow_run_url` from the API (`recordRun`: insert in time order, or replace in
//!    place when only the new one has `postgres`), written as Python
//!    `json.dumps(indent=2)` would, and committed to `orchengine-benchmarks`
//!    `data/history.json` with one contents-API commit per run. When every
//!    history entry passes the injection rules and the history or
//!    `index.html` blob differs from the pair last published, both are
//!    uploaded to the report store under `benchmarks/`, served at
//!    `dashboard_url`.
//!
//!    Failures: an error on one run is logged and the next run is tried; a
//!    failed or conflicting commit skips the rest of publishing and the
//!    summaries use the history fetched again. Either way the summaries still
//!    run, the first failure of an episode is posted once to Zulip, and the
//!    tick exits non-zero; the next tick retries.
//! 2. Comparisons. Records, posts and uploads each new build of the daily comparison with
//!    a fixed reference commit (`benchmark_comparison.zig`), when BUILDKITE_TOKEN
//!    is set. Its errors count as publish failures.
//! 3. Summaries. Posts each new history entry as the first message of its
//!    own per-run topic (`formatTopic`), then the failure and stale reports.
//!
//! The log download follows GitHub's redirect to its storage host without
//! the Authorization header, so the token never leaves api.github.com.
//!
//! State (`{"last_timestamp", "last_missing_report_for", "last_failed_run_id",
//! "checked_attempts", "dashboard_history_sha", "dashboard_index_sha",
//! "publish_failing", "dashboard_comparisons_sha", "last_comparison_build"}`; the markers are null (false) until checkpointed, and
//! older files without them parse that way):
//!   * No cursor: bootstrap at the latest entry, post no summaries. The
//!     failed-run and stale checks below still apply.
//!   * Otherwise replay entries after the cursor in order, checkpointing
//!     after each successful post; stop at the first failure.
//!   * Corrupt state is an error, never a silent reset to "new".
//!   * Failed `benchmark.yml` runs on `main` created after the latest
//!     published entry and newer than `last_failed_run_id`: post one
//!     failure report per run with its run link and conclusion,
//!     checkpointing `last_failed_run_id` after each post.
//!   * Nothing pending + latest entry older than
//!     `missing_report_after_sec` (48h): post one missing-benchmark
//!     report and checkpoint the marker, so a disabled or stalled nightly
//!     reports once per stale episode instead of staying silent.
//!   * Unknown fields are ignored, so an older binary still reads the file.
//!
//! State writes are atomic (tmp file + rename) under an exclusive
//! `<state>.lock`; a tick that cannot take the lock skips. Posting is
//! at-least-once: death between Zulip accepting a message and the
//! checkpoint rename reposts that one entry next run — the webhook
//! offers no server-side idempotency key, so checkpointing immediately
//! after each post bounds the window to one entry.
//!
//! Config (env): GITHUB_TOKEN (thalamihq/orchengine Actions read,
//! thalamihq/orchengine-benchmarks Contents read and write), ZULIP_SERVER,
//! ZULIP_EMAIL, ZULIP_API_KEY, REPORT_STORE_URL (https://HOST/BUCKET),
//! REPORT_STORE_KEY_ID, REPORT_STORE_KEY_SECRET (not needed by --check-only);
//! optional: BUILDKITE_TOKEN (read_builds)
//! Flags: --state FILE, --check-only (reads only: no commit, upload, post or
//! state write; prints what it would do)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");
const comparison = @import("benchmark_comparison.zig");

const orchengine_api_url = "https://api.github.com/repos/thalamihq/orchengine";
const benchmarks_contents_url = "https://api.github.com/repos/thalamihq/orchengine-benchmarks/contents/";
const history_path = "data/history.json";
const index_path = "index.html";
/// Raw contents media type: returns the file bytes directly instead of the
/// base64 `content` field, which the contents API only supports up to 1 MB.
const history_accept = "application/vnd.github.raw+json";
/// Object media type: the file's metadata (its blob `sha`) for files up to
/// 100 MB; the default media type refuses files over 1 MB.
const object_accept = "application/vnd.github.object+json";
const workflow_runs_api_url = orchengine_api_url ++ "/actions/workflows/benchmark.yml/runs?branch=main&per_page=20";
const github_json_accept = "application/vnd.github+json";
const dashboard_url = "https://reports.thalamihq.com/benchmarks/";
/// Report-store key prefix that `dashboard_url` serves.
const dashboard_key_prefix = "benchmarks/";
/// The workflow job whose log carries the results, and the line it prints.
const handover_job_name = "Hand over the benchmark results";
const results_marker = "benchmark-results-base64: ";
const log_bytes_max = 4 * 1024 * 1024;
const results_bytes_max = 1024 * 1024;
const benchmarks_max = 1000;
const results_string_len_max = 300;
const results_depth_max = 6;
/// Settled attempts remembered; the run listing only reaches 20 runs back.
const attempts_kept = 50;
/// Sent as the request's own User-Agent: added as an extra header it would
/// follow the client's default one, which the job log storage refuses.
const worker_user_agent = "benchmark-worker";
/// Results must be timestamped within the run's lifetime, give or take this.
const run_timestamp_slack_sec: i64 = 5 * 60;
/// Zulip topic of refusal and publish-failure notices.
const publishing_topic = "Benchmark publishing";
/// Honest fallback link for historical entries that carry no source-run
/// provenance: the workflow's run listing, not some specific run.
const workflow_runs_url = "https://github.com/thalamihq/orchengine/actions/workflows/benchmark.yml";
/// Latest entry older than this means a full daily cycle published
/// nothing (workflow failing/disabled/publish broken): report it. 48h
/// tolerates schedule delays and publish lag.
const missing_report_after_sec: i64 = 48 * 60 * 60;

const Config = struct {
    zulip: zulip.Config,
    github_token: []const u8,
    /// Buildkite API token with read_builds. Empty: no comparisons are read.
    buildkite_token: []const u8 = "",
    state_path: []const u8,
    check_only: bool = false,
    /// Report store base URL, https://HOST/BUCKET without a trailing slash.
    store_url: []const u8 = "",
    /// The process environment; curl reads the store keys from it by name,
    /// so they are never in an argument list.
    env: ?*const std.process.Environ.Map = null,
};

/// What every publish step needs.
const Ctx = struct {
    allocator: Allocator,
    io: std.Io,
    client: *std.http.Client,
    config: Config,
};

const Bench = struct {
    name: []const u8,
    unit: []const u8,
    value: f64,
};

const HistoryEntry = struct {
    timestamp: []const u8,
    commit: []const u8,
    /// Empty when the results named no runner; `formatTopic` omits it.
    runner: []const u8 = "",
    zig_version: []const u8 = "",
    /// Recorded by the publisher; null on historical entries, which fall
    /// back to the workflow listing in `formatSummary`.
    workflow_run_url: ?[]const u8 = null,
    /// Stamped by the publish job; `formatSummary` links the run from it
    /// when no explicit URL was recorded.
    run_id: ?[]const u8 = null,
    benchmarks: []const Bench,
};

const WorkflowRun = struct {
    id: i64,
    status: []const u8 = "",
    conclusion: ?[]const u8 = null,
    head_sha: []const u8 = "",
    created_at: []const u8 = "",
    updated_at: []const u8 = "",
    html_url: []const u8 = "",
    /// 1 for the first attempt; a re-run raises it.
    run_attempt: i64 = 1,
    event: []const u8 = "",
    head_branch: ?[]const u8 = null,
    head_repository: ?struct { full_name: []const u8 = "" } = null,
};

const WorkflowRunsResponse = struct {
    workflow_runs: []const WorkflowRun = &.{},
};

/// A file of `orchengine-benchmarks` main: its blob sha and its bytes.
pub const Blob = struct {
    sha: []const u8,
    bytes: []const u8,
};

const CheckedAttempt = struct {
    run_id: i64,
    run_attempt: i64,
};

pub const State = struct {
    last_timestamp: []const u8,
    /// Latest entry a missing-benchmark report was already posted for
    /// (null in legacy state files).
    last_missing_report_for: ?[]const u8 = null,
    /// Newest failed workflow run id already reported (null in legacy
    /// state files).
    last_failed_run_id: ?i64 = null,
    /// Settled run attempts, newest last, at most `attempts_kept`: results
    /// refused, or a recorded run's hand-over that added nothing. Such a run
    /// is checked again only after a re-run raises its `run_attempt`.
    checked_attempts: ?[]const CheckedAttempt = null,
    /// Blob shas of the history and `index.html` last uploaded to the
    /// report store; null until the first upload.
    dashboard_history_sha: ?[]const u8 = null,
    dashboard_index_sha: ?[]const u8 = null,
    /// Set when a publish failure was announced on Zulip, cleared by the next
    /// tick that publishes without one: one message per failure episode.
    publish_failing: bool = false,
    /// Blob sha of `data/comparisons.json` last uploaded; null until the first upload.
    dashboard_comparisons_sha: ?[]const u8 = null,
    /// Newest comparison build that was posted or passed over; 0 before the first.
    last_comparison_build: i64 = 0,
};

pub fn main(init: std.process.Init) !void {
    // One-shot worker: arena over the process allocator so every allocation
    // is freed at exit and the debug allocator stays silent.
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    try run(arena.allocator(), init);
}

fn run(allocator: Allocator, init: std.process.Init) !void {
    const io = init.io;
    const config = try parseConfig(allocator, init);

    // Hold the lock across fetch -> post -> checkpoint so overlapping
    // ticks cannot double-post. Non-blocking; --check-only needs no lock.
    var lock_file: ?std.Io.File = null;
    if (!config.check_only) {
        lock_file = try tryAcquireStateLock(allocator, io, config.state_path);
        if (lock_file == null) {
            std.log.warn("another benchmark-worker instance holds the state lock for {s}; skipping this run", .{config.state_path});
            return;
        }
    }
    defer if (lock_file) |*file| {
        file.unlock(io);
        file.close(io);
    };

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = config.zulip };
    const ctx: Ctx = .{ .allocator = allocator, .io = io, .client = &client, .config = config };

    // A corrupt state file is a hard error here, before anything is
    // committed or posted, so no marker is silently reset and overwritten.
    var state: State = try loadState(allocator, io, config.state_path) orelse .{ .last_timestamp = "" };

    var backend: GithubBackend = .{ .allocator = allocator, .ctx = ctx, .zclient = zclient };
    try tick(&backend, &state);
}

/// One tick: publish, announce publishing trouble, then the summaries. A
/// publish failure never skips the summaries; it is returned at the end so
/// the unit fails. `backend` does the I/O (`GithubBackend`; a fake in tests).
fn tick(backend: anytype, state: *State) !void {
    var failure: ?anyerror = null;
    const workflow_runs: []const WorkflowRun = backend.listRuns() catch |err| blk: {
        noteFailure(&failure, "listing the benchmark runs", err);
        break :blk &.{};
    };
    var history = try backend.fetchHistory();
    // Publish first, so a run recorded now gets its summary in this tick.
    publish(backend, workflow_runs, &history, state, &failure) catch |err| {
        // A conflict or a failed commit: what GitHub holds is not `history`.
        noteFailure(&failure, "recording the benchmark history", err);
        history = try backend.fetchHistory();
    };
    comparison.publish(backend, state) catch |err| noteFailure(&failure, "publishing the comparison with the reference commit", err);
    try announcePublishing(backend, state, failure);
    try backend.summarize(history.bytes, workflow_runs, state);
    if (failure) |err| return err;
}

/// Logs a publish failure and keeps the first for the exit status. Warn
/// level: the tick goes on, and `announcePublishing` posts the episode.
fn noteFailure(failure: *?anyerror, what: []const u8, err: anyerror) void {
    std.log.warn("{s} failed: {t}", .{ what, err });
    if (failure.* == null) failure.* = err;
}

/// Posts one message per publish-failure episode, and ends the episode on the
/// first tick without a failure. The message names the error only.
fn announcePublishing(backend: anytype, state: *State, failure: ?anyerror) !void {
    const err = failure orelse {
        if (!state.publish_failing) return;
        state.publish_failing = false;
        return backend.save(state.*);
    };
    if (state.publish_failing) return;
    const text = try backend.allocator.print("**Benchmark publishing failed** · `{t}` · see the benchmark-worker log; the next tick retries", .{err});
    backend.notify(publishing_topic, text) catch |notify_err| {
        std.log.warn("posting the publish failure failed: {t}", .{notify_err});
        return;
    };
    state.publish_failing = true;
    try backend.save(state.*);
}

/// The real I/O of a tick: GitHub, the report store and Zulip. Honours
/// `--check-only`: nothing is committed, uploaded, posted or saved.
const GithubBackend = struct {
    allocator: Allocator,
    ctx: Ctx,
    zclient: zulip.Client,

    fn listRuns(self: *GithubBackend) ![]const WorkflowRun {
        return fetchWorkflowRuns(self.allocator, self.ctx.client, self.ctx.config.github_token);
    }

    fn fetchHistory(self: *GithubBackend) !Blob {
        return fetchBlob(self.ctx, history_path);
    }

    fn downloadResults(self: *GithubBackend, workflow_run: WorkflowRun) !?std.json.Value {
        return fetchResults(self.ctx, workflow_run);
    }

    fn commit(self: *GithubBackend, bytes: []const u8, sha: []const u8, run_id: i64) ![]const u8 {
        if (self.ctx.config.check_only) {
            std.debug.print("would record benchmark run {d} in {s}\n", .{ run_id, history_path });
            return sha;
        }
        const new_sha = try commitFile(self.ctx, history_path, try self.allocator.print("Record benchmark run {d}", .{run_id}), bytes, sha);
        std.log.info("recorded benchmark run {d}", .{run_id});
        return new_sha;
    }

    /// Null without a token.
    pub fn listBuilds(self: *GithubBackend) !?[]const comparison.Build {
        const token = self.ctx.config.buildkite_token;
        if (token.len == 0) return null;
        const authorization = try mem.concat(self.allocator, u8, &.{ "Bearer ", token });
        const headers = [_]std.http.Header{.{ .name = "Authorization", .value = authorization }};
        const reply = try httpRequest(self.allocator, self.ctx.client, .GET, comparison.builds_url, &headers, null, 8 * 1024 * 1024);
        if (reply.status != 200) {
            std.log.warn("Buildkite answered HTTP {d}; 401 and 403 mean that BUILDKITE_TOKEN is wrong or lacks read_builds", .{reply.status});
            return error.BuildkiteHttpStatus;
        }
        return try comparison.parseBuilds(self.allocator, reply.body);
    }

    pub fn fetchComparisons(self: *GithubBackend) !Blob {
        return fetchBlob(self.ctx, comparison.comparisons_path);
    }

    pub fn commitComparisons(self: *GithubBackend, bytes: []const u8, sha: []const u8, number: i64) !void {
        if (self.ctx.config.check_only) {
            std.debug.print("would record comparison build {d} in {s}\n", .{ number, comparison.comparisons_path });
            return;
        }
        _ = try commitFile(self.ctx, comparison.comparisons_path, try self.allocator.print("Record comparison build {d}", .{number}), bytes, sha);
        std.log.info("recorded comparison build {d}", .{number});
    }

    pub fn uploadComparisons(self: *GithubBackend, bytes: []const u8) !void {
        if (self.ctx.config.check_only) {
            std.debug.print("would upload {s} to {s}\n", .{ comparison.comparisons_path, dashboard_url });
            return;
        }
        try uploadObject(self.ctx, comparison.comparisons_path, bytes, "application/json");
        std.log.info("published {s}", .{comparison.comparisons_path});
    }

    fn uploadDashboard(self: *GithubBackend, history: Blob, state: *State) !void {
        return publishDashboard(self.ctx, history, state);
    }

    pub fn notify(self: *GithubBackend, topic: []const u8, text: []const u8) !void {
        if (self.ctx.config.check_only) {
            std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
            return;
        }
        try self.zclient.slackIncoming("benchmarks", topic, text);
    }

    pub fn save(self: *GithubBackend, state: State) !void {
        if (self.ctx.config.check_only) return;
        try saveState(self.allocator, self.ctx.io, self.ctx.config.state_path, state);
    }

    fn summarize(self: *GithubBackend, history_bytes: []const u8, workflow_runs: []const WorkflowRun, state: *State) !void {
        return postSummaries(self.ctx, self.zclient, history_bytes, workflow_runs, state);
    }
};

/// The Zulip half of a tick: new entries, failed runs, stale history.
fn postSummaries(ctx: Ctx, zclient: zulip.Client, history_bytes: []const u8, workflow_runs: []const WorkflowRun, state: *State) !void {
    const allocator = ctx.allocator;
    const config = ctx.config;
    const entries = try parseHistory(allocator, history_bytes);
    const latest = latestEntry(entries);
    std.log.info("latest entry: {s} commit={s} runner={s} benchmarks={d}", .{ latest.timestamp, latest.commit, latest.runner, latest.benchmarks.len });

    if (state.last_timestamp.len == 0) {
        std.log.info("no state cursor; bootstrapping at latest entry {s} without posting the retained backlog", .{latest.timestamp});
        state.last_timestamp = latest.timestamp;
        if (!config.check_only) {
            try saveState(allocator, ctx.io, config.state_path, state.*);
        }
    }

    const pending = pendingEntries(entries, state.last_timestamp);
    if (pending.len == 0) {
        std.log.info("no new benchmark entry (last={s})", .{state.last_timestamp});
    } else if (config.check_only) {
        for (pending) |entry| {
            const topic = try formatTopic(allocator, entry);
            const text = try formatSummary(allocator, entry);
            std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
        }
        state.last_timestamp = latest.timestamp;
    } else {
        // Checkpoint after each post; a failure stops the loop and the next
        // run resumes after the last checkpoint. See header.
        for (pending) |entry| {
            const topic = try formatTopic(allocator, entry);
            const text = try formatSummary(allocator, entry);
            try zclient.slackIncoming("benchmarks", topic, text);
            std.log.info("posted benchmark summary for {s} to topic {s}", .{ entry.timestamp, topic });
            state.last_timestamp = entry.timestamp;
            try saveState(allocator, ctx.io, config.state_path, state.*);
        }
    }

    try reportFailedRuns(allocator, ctx.io, zclient, config, workflow_runs, latest.timestamp, state);

    // Report if publishing has been silent past the stale threshold.
    try reportMissingBenchmark(allocator, ctx.io, zclient, config, latest, state);
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
        .buildkite_token = env.get("BUILDKITE_TOKEN") orelse "",
        .state_path = try allocator.print("{s}/.local/state/benchmark-worker/state.json", .{home}),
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
    config.env = env;
    // --check-only uploads nothing, so it runs without the store keys.
    if (!config.check_only) {
        for ([_][]const u8{ "REPORT_STORE_URL", "REPORT_STORE_KEY_ID", "REPORT_STORE_KEY_SECRET" }) |name| {
            const value = env.get(name) orelse "";
            if (value.len == 0) {
                std.log.err("{s} is not set", .{name});
                return error.MissingEnvironmentVariable;
            }
        }
        config.store_url = mem.trimEnd(u8, env.get("REPORT_STORE_URL") orelse "", "/");
        if (!mem.startsWith(u8, config.store_url, "https://")) return error.ReportStoreUrlMustBeHttps;
    }
    return config;
}

/// Non-blocking exclusive lock on `<state_path>.lock`; null if another
/// instance holds it. Keep the file open for the whole run.
fn tryAcquireStateLock(allocator: Allocator, io: std.Io, state_path: []const u8) !?std.Io.File {
    if (std.Io.Dir.path.dirname(state_path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const lock_path = try mem.concat(allocator, u8, &.{ state_path, ".lock" });
    var file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false });
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) {
        file.close(io);
        return null;
    }
    return file;
}

fn parseState(allocator: Allocator, bytes: []const u8) !std.json.Parsed(State) {
    // Tolerate fields added by newer writers so a downgraded binary
    // still reads the cursor instead of failing closed on the whole file.
    return std.json.parseFromSlice(State, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidState;
}

/// Returns null only when no state file exists yet (bootstrap). Any other
/// read error, and any parse failure, is propagated: treating a corrupt
/// file as "no state" would silently reset the cursor and repost.
fn loadState(allocator: Allocator, io: std.Io, path: []const u8) !?State {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const parsed = try parseState(allocator, bytes);
    return parsed.value;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: State) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(state, .{}, &out.writer);
    // Write to a sibling temp file and rename it over the cursor, so a
    // crash mid-write can never leave a truncated state file behind: the
    // previous cursor stays intact until the new one is complete on disk.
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

fn githubGet(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8, accept: []const u8) ![]const u8 {
    if (token.len == 0) return error.MissingGithubToken;
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", token });
    var out: std.Io.Writer.Allocating = .init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        // Never follow redirects (no Authorization replay); the raw
        // endpoint answers 200 inline. Authorization goes in
        // extra_headers: privileged_headers are never serialized by the
        // pinned client and would send the request unauthenticated.
        .redirect_behavior = .not_allowed,
        .headers = .{ .user_agent = .{ .override = worker_user_agent } },
        .extra_headers = &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Accept", .value = accept },
            .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
        },
        .response_writer = &out.writer,
    });
    const status = @backingInt(result.status);
    if (status < 200 or status >= 300) {
        // Numeric status only: never log headers or the token.
        std.log.warn("GitHub GET failed with HTTP status {d}", .{status});
        return error.GithubHttpStatus;
    }
    return out.written();
}

fn parseHistory(allocator: Allocator, body: []const u8) ![]HistoryEntry {
    // Tolerate fields added by newer publishers (e.g. run_id) instead of
    // failing closed on the whole history.
    const entries = std.json.parseFromSlice([]HistoryEntry, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.GithubInvalidJson;
    if (entries.value.len == 0) return error.EmptyHistory;
    return entries.value;
}

/// The entry with the newest timestamp (the last of equals), wherever it
/// sits in the history. `entries` is not empty (`parseHistory`).
fn latestEntry(entries: []const HistoryEntry) HistoryEntry {
    var latest = entries[0];
    for (entries[1..]) |entry| {
        if (timestampOrder(entry.timestamp, latest.timestamp) != .lt) latest = entry;
    }
    return latest;
}

/// Orders ISO-8601 UTC timestamps by time: by second, then by the fraction
/// as a decimal (`.5Z` is after `Z`, `.50Z` equals `.5Z`). A malformed
/// timestamp sorts before every valid one.
fn timestampOrder(a: []const u8, b: []const u8) std.math.Order {
    const a_sec = parseTimestampSec(a) orelse std.math.minInt(i64);
    const b_sec = parseTimestampSec(b) orelse std.math.minInt(i64);
    const by_second = std.math.order(a_sec, b_sec);
    if (by_second != .eq) return by_second;
    const a_fraction = fractionDigits(a);
    const b_fraction = fractionDigits(b);
    for (0..@max(a_fraction.len, b_fraction.len)) |index| {
        const a_digit = if (index < a_fraction.len) a_fraction[index] else '0';
        const b_digit = if (index < b_fraction.len) b_fraction[index] else '0';
        if (a_digit != b_digit) return std.math.order(a_digit, b_digit);
    }
    return .eq;
}

/// The digits after the seconds' `.`, empty when there are none.
fn fractionDigits(timestamp: []const u8) []const u8 {
    if (timestamp.len < 20 or timestamp[19] != '.') return "";
    var end: usize = 20;
    while (end < timestamp.len and std.ascii.isDigit(timestamp[end])) end += 1;
    return timestamp[20..end];
}

/// Entries after `cursor`, in history order (history is chronological).
/// A cursor that aged out of retained history still selects by
/// timestamp; a cursor newer than every entry selects nothing.
fn pendingEntries(entries: []const HistoryEntry, cursor: []const u8) []const HistoryEntry {
    var start: usize = 0;
    for (entries, 0..) |entry, index| {
        if (timestampOrder(entry.timestamp, cursor) != .gt) start = index + 1;
    }
    return entries[start..];
}

fn provenanceUrl(entry: HistoryEntry) ?[]const u8 {
    const url = entry.workflow_run_url orelse return null;
    if (url.len == 0) return null;
    return url;
}

/// One topic per run: `Nightly benchmark · <date> · <commit> · <runner>`.
/// Same-day/same-commit/same-runner re-runs share it; runner is omitted
/// when empty. Capped at Zulip's 60-codepoint maximum by truncating the
/// runner tail (date and commit always fit).
fn formatTopic(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    const full: []u8 = if (entry.runner.len == 0)
        try allocator.print("Nightly benchmark · {s} · {s}", .{ date, entry.commit })
    else
        try allocator.print("Nightly benchmark · {s} · {s} · {s}", .{ date, entry.commit, entry.runner });
    // Count codepoints (a leading byte is not a UTF-8 continuation
    // byte) and slice at the start of the 61st one, if any.
    var codepoints: usize = 0;
    for (full, 0..) |byte, index| {
        if (byte & 0xc0 == 0x80) continue;
        codepoints += 1;
        if (codepoints > 60) {
            defer allocator.free(full);
            return allocator.dupe(u8, full[0..index]);
        }
    }
    return full;
}

fn formatSummary(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    var owned_url: ?[]u8 = null;
    defer if (owned_url) |url| allocator.free(url);
    const run_url = provenanceUrl(entry) orelse blk: {
        const rid = entry.run_id orelse break :blk null;
        if (rid.len == 0) break :blk null;
        if (allocator.print("https://github.com/thalamihq/orchengine/actions/runs/{s}", .{rid})) |url| {
            owned_url = url;
            break :blk url;
        } else |_| {
            break :blk null;
        }
    };
    const label: []const u8 = if (run_url != null) "run" else "runs";
    const day_url = try allocator.print("{s}{s}", .{ dashboard_url, date });
    defer allocator.free(day_url);
    return allocator.print("**Nightly benchmark** · {s} · `{s}` · [dashboard]({s}) · [{s}]({s})", .{
        date, entry.commit, day_url, label, run_url orelse workflow_runs_url,
    });
}

fn fetchWorkflowRuns(allocator: Allocator, client: *std.http.Client, token: []const u8) ![]const WorkflowRun {
    const body = try githubGet(allocator, client, token, workflow_runs_api_url, github_json_accept);
    return parseWorkflowRuns(allocator, body);
}

fn parseWorkflowRuns(allocator: Allocator, body: []const u8) ![]const WorkflowRun {
    const parsed = std.json.parseFromSlice(WorkflowRunsResponse, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.GithubInvalidJson;
    return parsed.value.workflow_runs;
}

fn isFailedConclusion(conclusion: ?[]const u8) bool {
    const value = conclusion orelse return false;
    return mem.eql(u8, value, "failure") or
        mem.eql(u8, value, "timed_out") or
        mem.eql(u8, value, "startup_failure");
}

/// Completed failed runs created after `since_timestamp` and newer than
/// `last_failed_run_id`, sorted ascending by run id. Runs at or before
/// `since_timestamp` are already superseded by the latest published
/// benchmark entry, so bootstrapping or upgrading never spams old
/// failures.
fn pendingFailedRuns(
    allocator: Allocator,
    runs: []const WorkflowRun,
    since_timestamp: []const u8,
    last_failed_run_id: ?i64,
) ![]WorkflowRun {
    const since_sec = parseTimestampSec(since_timestamp) orelse return &.{};
    const min_id: i64 = last_failed_run_id orelse 0;
    var selected: std.ArrayList(WorkflowRun) = .empty;
    errdefer selected.deinit(allocator);
    for (runs) |workflow_run| {
        if (!mem.eql(u8, workflow_run.status, "completed")) continue;
        if (!isFailedConclusion(workflow_run.conclusion)) continue;
        if (workflow_run.id <= min_id) continue;
        const created_sec = parseTimestampSec(workflow_run.created_at) orelse continue;
        if (created_sec <= since_sec) continue;
        try selected.append(allocator, workflow_run);
    }
    // Ascending by run id so multiple failures replay in order.
    sortRunsById(selected.items);
    return selected.toOwnedSlice(allocator);
}

fn sortRunsById(runs: []WorkflowRun) void {
    mem.sort(WorkflowRun, runs, {}, struct {
        fn lessThan(_: void, a: WorkflowRun, b: WorkflowRun) bool {
            return a.id < b.id;
        }
    }.lessThan);
}

fn shortSha(sha: []const u8) []const u8 {
    return if (sha.len > 8) sha[0..8] else sha;
}

/// `Nightly benchmark failed · <date> · <short_sha>` (fits Zulip's
/// 60-codepoint topic cap).
fn formatFailedTopic(allocator: Allocator, workflow_run: WorkflowRun) ![]const u8 {
    const date = if (workflow_run.created_at.len >= 10) workflow_run.created_at[0..10] else workflow_run.created_at;
    const sha = shortSha(workflow_run.head_sha);
    if (sha.len == 0) return allocator.print("Nightly benchmark failed · {s}", .{date});
    return allocator.print("Nightly benchmark failed · {s} · {s}", .{ date, sha });
}

fn formatFailedSummary(allocator: Allocator, workflow_run: WorkflowRun) ![]const u8 {
    const date = if (workflow_run.created_at.len >= 10) workflow_run.created_at[0..10] else workflow_run.created_at;
    const sha = shortSha(workflow_run.head_sha);
    const conclusion = workflow_run.conclusion orelse "failure";
    var owned_url: ?[]u8 = null;
    defer if (owned_url) |url| allocator.free(url);
    const run_url = if (workflow_run.html_url.len > 0) workflow_run.html_url else blk: {
        const url = try allocator.print("https://github.com/thalamihq/orchengine/actions/runs/{d}", .{workflow_run.id});
        owned_url = url;
        break :blk url;
    };
    if (sha.len == 0) {
        return allocator.print("**Nightly benchmark failed** · {s} · `{s}` · [run {d}]({s}) · [workflow runs]({s})", .{
            date, conclusion, workflow_run.id, run_url, workflow_runs_url,
        });
    }
    return allocator.print("**Nightly benchmark failed** · {s} · `{s}` · `{s}` · [run {d}]({s}) · [workflow runs]({s})", .{
        date, sha, conclusion, workflow_run.id, run_url, workflow_runs_url,
    });
}

fn reportFailedRuns(
    allocator: Allocator,
    io: std.Io,
    zclient: zulip.Client,
    config: Config,
    runs: []const WorkflowRun,
    since_timestamp: []const u8,
    state: *State,
) !void {
    const failed = try pendingFailedRuns(allocator, runs, since_timestamp, state.last_failed_run_id);
    defer allocator.free(failed);
    if (failed.len == 0) return;

    for (failed) |workflow_run| {
        const topic = try formatFailedTopic(allocator, workflow_run);
        const text = try formatFailedSummary(allocator, workflow_run);
        if (config.check_only) {
            std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
            continue;
        }
        try zclient.slackIncoming("benchmarks", topic, text);
        std.log.warn("posted failed-benchmark report for run {d} to topic {s}", .{ workflow_run.id, topic });
        state.last_failed_run_id = workflow_run.id;
        try saveState(allocator, io, config.state_path, state.*);
    }
}

/// Post the missing-benchmark report if due (see `missingReportDue`)
/// and checkpoint the marker. `--check-only` prints instead of posting
/// or writing.
fn reportMissingBenchmark(allocator: Allocator, io: std.Io, zclient: zulip.Client, config: Config, latest: HistoryEntry, state: *State) !void {
    const now_sec: i64 = @divTrunc(std.Io.Clock.real.now(io).toMicroseconds(), 1_000_000);
    if (!missingReportDue(latest.timestamp, state.last_missing_report_for, now_sec)) return;
    const topic = try formatMissingTopic(allocator, latest);
    const text = try formatMissingSummary(allocator, latest, now_sec);
    if (config.check_only) {
        std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
        return;
    }
    try zclient.slackIncoming("benchmarks", topic, text);
    std.log.warn("posted missing-benchmark report for stale latest entry {s} to topic {s}", .{ latest.timestamp, topic });
    state.last_missing_report_for = latest.timestamp;
    try saveState(allocator, io, config.state_path, state.*);
}

/// Due when the latest entry is older than `missing_report_after_sec`
/// and unreported. Malformed or future timestamps are never due.
fn missingReportDue(latest_timestamp: []const u8, reported_for: ?[]const u8, now_sec: i64) bool {
    if (reported_for) |reported| {
        if (mem.eql(u8, reported, latest_timestamp)) return false;
    }
    const latest_sec = parseTimestampSec(latest_timestamp) orelse return false;
    return now_sec - latest_sec > missing_report_after_sec;
}

/// `Nightly benchmark missing · <date of last published entry>`.
fn formatMissingTopic(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    return allocator.print("Nightly benchmark missing · {s}", .{date});
}

/// One-line report: when publishing stopped, last good commit, and
/// links to the dashboard day page and the workflow run listing.
fn formatMissingSummary(allocator: Allocator, entry: HistoryEntry, now_sec: i64) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    const age_days: i64 = blk: {
        const latest_sec = parseTimestampSec(entry.timestamp) orelse break :blk 0;
        break :blk @max(@divTrunc(now_sec - latest_sec, 86_400), 0);
    };
    return allocator.print("**Nightly benchmark missing** · no new run published since {s} · latest entry `{s}` ({d} days ago) · [dashboard]({s}{s}) · [workflow runs]({s})", .{ date, entry.commit, age_days, dashboard_url, date, workflow_runs_url });
}

/// Epoch seconds for ISO-8601 UTC timestamps: parses the
/// `YYYY-MM-DDTHH:MM:SS` prefix only; null if malformed/out of range.
fn parseTimestampSec(timestamp: []const u8) ?i64 {
    if (timestamp.len < 19) return null;
    if (timestamp[4] != '-' or timestamp[7] != '-' or timestamp[10] != 'T' or timestamp[13] != ':' or timestamp[16] != ':') return null;
    const year = parseFixedDigits(timestamp[0..4]) orelse return null;
    const month = parseFixedDigits(timestamp[5..7]) orelse return null;
    const day = parseFixedDigits(timestamp[8..10]) orelse return null;
    const hour = parseFixedDigits(timestamp[11..13]) orelse return null;
    const minute = parseFixedDigits(timestamp[14..16]) orelse return null;
    const second = parseFixedDigits(timestamp[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return null;
    return daysFromCivil(year, month, day) * 86_400 + hour * 3_600 + minute * 60 + second;
}

fn parseFixedDigits(text: []const u8) ?i64 {
    var value: i64 = 0;
    for (text) |char| {
        if (char < '0' or char > '9') return null;
        value = value * 10 + @as(i64, char - '0');
    }
    return value;
}

/// Days from 1970-01-01 to `year`-`month`-`day` in the proleptic
/// Gregorian calendar (Howard Hinnant's `days_from_civil`).
fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400; // [0, 399]
    const month_prime = @rem(month + 9, 12); // March = 0, February = 11
    const day_of_year = @divFloor(month_prime * 153 + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

// ---------------------------------------------------------------------------
// Publish: record handed-over results, then upload the dashboard

/// Records the results of each new run (one commit per run), then uploads
/// the dashboard when it changed. An error on one run is noted in `failure`
/// and the next run is tried, so one bad run blocks nothing; a run that
/// failed that way is retried next tick and may then land after later runs.
/// Returns an error, and skips the rest, only when a commit failed (a
/// conflict included): the history on GitHub is then not `history`.
fn publish(backend: anytype, runs: []const WorkflowRun, history: *Blob, state: *State, failure: *?anyerror) !void {
    const allocator = backend.allocator;
    var document = try parseHistoryDocument(allocator, history.bytes);
    for (try publishCandidates(allocator, runs)) |workflow_run| {
        try publishRun(backend, workflow_run, &document, history, state, failure);
    }
    validateHistoryEntries(allocator, document.items) catch |err| {
        if (err == error.OutOfMemory) return err;
        return noteFailure(failure, "checking the history before the dashboard upload", err);
    };
    backend.uploadDashboard(history.*, state) catch |err| noteFailure(failure, "uploading the dashboard", err);
}

fn publishRun(backend: anytype, workflow_run: WorkflowRun, document: *std.json.Array, history: *Blob, state: *State, failure: *?anyerror) !void {
    const allocator = backend.allocator;
    const run_id = try allocator.print("{d}", .{workflow_run.id});
    if (!shouldCheckRun(document.items, state.*, workflow_run, run_id)) return;
    // Recorded without postgres: only a re-run can add it, so remember this
    // attempt when it adds nothing.
    const recorded = findRun(document.items, run_id) != null;
    const maybe_results = backend.downloadResults(workflow_run) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (isRefusal(err)) return refuseAttempt(backend, state, workflow_run, err, failure);
        std.log.warn("benchmark run {d} attempt {d} is retried next tick", .{ workflow_run.id, workflow_run.run_attempt });
        return noteFailure(failure, "fetching the handed-over results", err);
    };
    // No hand-over job: a run from before the hand-over, already recorded.
    const changed = if (maybe_results) |results|
        try recordRun(document, try buildEntry(allocator, results, workflow_run, run_id), run_id)
    else
        false;
    if (!changed) {
        if (recorded) {
            std.log.info("benchmark run {d} attempt {d} adds nothing to its entry", .{ workflow_run.id, workflow_run.run_attempt });
            try settleAttempt(backend, state, workflow_run);
        }
        return;
    }
    const bytes = try pythonJsonAlloc(allocator, .{ .array = document.* });
    history.sha = try backend.commit(bytes, history.sha, workflow_run.id);
    history.bytes = bytes;
}

/// Remembers the refused attempt, then says so once on Zulip: the run link
/// and the reason, nothing from the results.
fn refuseAttempt(backend: anytype, state: *State, workflow_run: WorkflowRun, reason: anyerror, failure: *?anyerror) !void {
    std.log.warn("refusing the results of benchmark run {d} attempt {d}: {t}", .{ workflow_run.id, workflow_run.run_attempt, reason });
    try settleAttempt(backend, state, workflow_run);
    const text = try backend.allocator.print("**Benchmark results refused** · [run {d}]({s}) attempt {d} · `{t}`", .{
        workflow_run.id, try runUrl(backend.allocator, workflow_run), workflow_run.run_attempt, reason,
    });
    backend.notify(publishing_topic, text) catch |err| noteFailure(failure, "posting a refusal", err);
}

fn runUrl(allocator: Allocator, workflow_run: WorkflowRun) ![]const u8 {
    if (workflow_run.html_url.len > 0) return workflow_run.html_url;
    return allocator.print("https://github.com/thalamihq/orchengine/actions/runs/{d}", .{workflow_run.id});
}

/// Completed scheduled or manual runs of thalamihq/orchengine `main`,
/// oldest first. The conclusion does not matter: a failed Postgres job
/// fails the run but still hands the other results over.
fn publishCandidates(allocator: Allocator, runs: []const WorkflowRun) ![]WorkflowRun {
    var selected: std.ArrayList(WorkflowRun) = .empty;
    errdefer selected.deinit(allocator);
    for (runs) |workflow_run| {
        if (isPublishCandidate(workflow_run)) try selected.append(allocator, workflow_run);
    }
    sortRunsById(selected.items);
    return selected.toOwnedSlice(allocator);
}

fn isPublishCandidate(workflow_run: WorkflowRun) bool {
    if (!mem.eql(u8, workflow_run.status, "completed")) return false;
    if (!mem.eql(u8, workflow_run.event, "schedule") and !mem.eql(u8, workflow_run.event, "workflow_dispatch")) return false;
    const branch = workflow_run.head_branch orelse return false;
    const repository = workflow_run.head_repository orelse return false;
    return mem.eql(u8, branch, "main") and mem.eql(u8, repository.full_name, "thalamihq/orchengine");
}

/// Whether the run's hand-over is worth downloading: not if its entry has
/// `postgres` already, nor if this attempt is settled (refused, or found to
/// add nothing). A run not in the history is checked until it is recorded
/// or refused.
fn shouldCheckRun(history: []const std.json.Value, state: State, workflow_run: WorkflowRun, run_id: []const u8) bool {
    if (findRun(history, run_id)) |index| {
        if (history[index].object.get("postgres") != null) return false;
    }
    for (state.checked_attempts orelse &.{}) |checked| {
        if (checked.run_id == workflow_run.id) return workflow_run.run_attempt > checked.run_attempt;
    }
    return true;
}

/// Remembers this attempt as settled, replacing an older one of the run.
fn settleAttempt(backend: anytype, state: *State, workflow_run: WorkflowRun) !void {
    state.checked_attempts = try appendAttempt(backend.allocator, state.checked_attempts orelse &.{}, .{
        .run_id = workflow_run.id,
        .run_attempt = workflow_run.run_attempt,
    });
    try backend.save(state.*);
}

/// `attempts` without `checked.run_id`, plus `checked`, keeping the newest
/// `attempts_kept`.
fn appendAttempt(allocator: Allocator, attempts: []const CheckedAttempt, checked: CheckedAttempt) ![]const CheckedAttempt {
    var kept: std.ArrayList(CheckedAttempt) = .empty;
    errdefer kept.deinit(allocator);
    for (attempts) |attempt| {
        if (attempt.run_id != checked.run_id) try kept.append(allocator, attempt);
    }
    try kept.append(allocator, checked);
    const items = kept.items;
    return items[items.len -| attempts_kept..];
}

/// Errors that mean the run's results are bad, not that fetching failed.
fn isRefusal(err: anyerror) bool {
    return switch (err) {
        error.ResultsLogTooLarge,
        error.ResultsLogGone,
        error.ResultsTimestampOutsideRun,
        error.ResultsMissing,
        error.ResultsAmbiguous,
        error.ResultsBadBase64,
        error.ResultsTooLarge,
        error.ResultsInvalidJson,
        error.ResultsNotObject,
        error.ResultsTooDeep,
        error.ResultsUnsafeString,
        error.ResultsBadBenchmarks,
        error.ResultsTooManyBenchmarks,
        error.ResultsBadTimestamp,
        error.ResultsBadCommit,
        error.ResultsCommitNotInRun,
        error.ResultsBadField,
        => true,
        else => false,
    };
}

/// The validated results the run handed over; null when it has no
/// successful hand-over job.
fn fetchResults(ctx: Ctx, workflow_run: WorkflowRun) !?std.json.Value {
    const allocator = ctx.allocator;
    const token = ctx.config.github_token;
    const jobs_url = try allocator.print(orchengine_api_url ++ "/actions/runs/{d}/jobs?filter=latest&per_page=100", .{workflow_run.id});
    const jobs = try githubGet(allocator, ctx.client, token, jobs_url, github_json_accept);
    const job_id = try findHandoverJob(allocator, jobs) orelse {
        std.log.debug("benchmark run {d} has no successful hand-over job", .{workflow_run.id});
        return null;
    };
    const log_url = try allocator.print(orchengine_api_url ++ "/actions/jobs/{d}/logs", .{job_id});
    const log = githubDownload(allocator, ctx.client, token, log_url, log_bytes_max) catch |err| switch (err) {
        error.ResponseTooLarge => return error.ResultsLogTooLarge,
        // Expired or deleted: final for this attempt.
        error.DownloadGone => return error.ResultsLogGone,
        else => return err,
    };
    const bytes = try extractResults(allocator, log);
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.ResultsInvalidJson,
    };
    try validateResults(allocator, value, workflow_run);
    return value;
}

fn findHandoverJob(allocator: Allocator, body: []const u8) !?i64 {
    const Jobs = struct {
        jobs: []const struct { id: i64, name: []const u8 = "", conclusion: ?[]const u8 = null } = &.{},
    };
    const parsed = std.json.parseFromSliceLeaky(Jobs, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.GithubInvalidJson,
    };
    for (parsed.jobs) |job| {
        const conclusion = job.conclusion orelse continue;
        if (mem.eql(u8, job.name, handover_job_name) and mem.eql(u8, conclusion, "success")) return job.id;
    }
    return null;
}

/// The bytes the hand-over job printed: its log must have exactly one line
/// `<timestamp> benchmark-results-base64: <base64>`. A line where the marker
/// is not right after the timestamp (the echoed command, say) does not count.
fn extractResults(allocator: Allocator, log: []const u8) ![]u8 {
    const bom = "\xef\xbb\xbf";
    const text = if (mem.startsWith(u8, log, bom)) log[bom.len..] else log;
    var found: ?[]const u8 = null;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trimEnd(u8, raw_line, "\r");
        const space = mem.findScalar(u8, line, ' ') orelse continue;
        if (!isIsoUtcTimestamp(line[0..space])) continue;
        const message = line[space + 1 ..];
        if (!mem.startsWith(u8, message, results_marker)) continue;
        if (found != null) return error.ResultsAmbiguous;
        found = message[results_marker.len..];
    }
    const encoded = found orelse return error.ResultsMissing;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.ResultsBadBase64;
    if (size > results_bytes_max) return error.ResultsTooLarge;
    const decoded = try allocator.alloc(u8, size);
    errdefer allocator.free(decoded);
    decoder.decode(decoded, encoded) catch return error.ResultsBadBase64;
    return decoded;
}

/// `YYYY-MM-DDTHH:MM:SS`, optionally `.` and 1-9 digits, then `Z`.
pub fn isIsoUtcTimestamp(text: []const u8) bool {
    if (parseTimestampSec(text) == null) return false;
    var rest = text[19..];
    if (rest.len > 0 and rest[0] == '.') {
        var end: usize = 1;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end == 1 or end > 10) return false;
        rest = rest[end..];
    }
    return mem.eql(u8, rest, "Z");
}

/// The injection guard: the dashboard renders these values with innerHTML,
/// so anything outside these rules is refused, not cleaned.
///   * a JSON object, nested at most `results_depth_max` deep;
///   * every string, keys included, at most `results_string_len_max`
///     printable ASCII characters with none of < > " ' ` & \;
///   * `benchmarks`: at most `benchmarks_max` objects, each with string
///     `name` and `unit` and a finite number `value`;
///   * `timestamp`: ISO-8601 UTC (`isIsoUtcTimestamp`), within the run's
///     `created_at` and `updated_at`, give or take `run_timestamp_slack_sec`:
///     it becomes the summaries' cursor, so a future one would silence them;
///   * `commit`: 7-40 lowercase hex characters starting the run's head sha;
///   * `runner` and `zig_version`, which the summaries read: strings.
fn validateResults(allocator: Allocator, root: std.json.Value, workflow_run: WorkflowRun) !void {
    if (root != .object) return error.ResultsNotObject;
    try validateTree(allocator, root);
    const object = root.object;

    const benchmarks = object.get("benchmarks") orelse return error.ResultsBadBenchmarks;
    if (benchmarks != .array) return error.ResultsBadBenchmarks;
    if (benchmarks.array.items.len > benchmarks_max) return error.ResultsTooManyBenchmarks;
    for (benchmarks.array.items) |bench| {
        if (bench != .object) return error.ResultsBadBenchmarks;
        if (stringField(bench.object, "name") == null or stringField(bench.object, "unit") == null) return error.ResultsBadBenchmarks;
        if (!isFiniteNumber(bench.object.get("value") orelse return error.ResultsBadBenchmarks)) return error.ResultsBadBenchmarks;
    }

    const timestamp = stringField(object, "timestamp") orelse return error.ResultsBadTimestamp;
    if (!isIsoUtcTimestamp(timestamp)) return error.ResultsBadTimestamp;
    const timestamp_sec = parseTimestampSec(timestamp) orelse return error.ResultsBadTimestamp;
    const created_sec = parseTimestampSec(workflow_run.created_at) orelse return error.ResultsTimestampOutsideRun;
    const updated_sec = parseTimestampSec(workflow_run.updated_at) orelse return error.ResultsTimestampOutsideRun;
    if (timestamp_sec < created_sec - run_timestamp_slack_sec or timestamp_sec > updated_sec + run_timestamp_slack_sec)
        return error.ResultsTimestampOutsideRun;

    const commit = stringField(object, "commit") orelse return error.ResultsBadCommit;
    if (commit.len < 7 or commit.len > 40) return error.ResultsBadCommit;
    for (commit) |char| {
        if (!std.ascii.isDigit(char) and (char < 'a' or char > 'f')) return error.ResultsBadCommit;
    }
    if (!mem.startsWith(u8, workflow_run.head_sha, commit)) return error.ResultsCommitNotInRun;

    for ([_][]const u8{ "runner", "zig_version" }) |name| {
        const value = object.get(name) orelse continue;
        if (value != .string) return error.ResultsBadField;
    }
}

/// The injection rules of `validateResults` that every history entry must
/// pass before the dashboard is uploaded: depth and strings. Older entries
/// may lack the fields new results need, so those are not required here.
pub fn validateHistoryEntries(allocator: Allocator, entries: []const std.json.Value) !void {
    for (entries, 0..) |entry, index| {
        validateTree(allocator, entry) catch |err| {
            if (err == error.OutOfMemory) return err;
            std.log.warn("history entry {d} fails the dashboard rules: {t}", .{ index, err });
            return error.HistoryUnsafe;
        };
    }
}

/// Depth and string rules over the whole document, iteratively.
pub fn validateTree(allocator: Allocator, root: std.json.Value) !void {
    const Item = struct { value: std.json.Value, depth: usize };
    var pending: std.ArrayList(Item) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, .{ .value = root, .depth = 1 });
    while (pending.pop()) |item| {
        switch (item.value) {
            .string => |text| if (!isSafeResultsString(text)) return error.ResultsUnsafeString,
            .array => |array| {
                if (item.depth > results_depth_max) return error.ResultsTooDeep;
                for (array.items) |child| try pending.append(allocator, .{ .value = child, .depth = item.depth + 1 });
            },
            .object => |object| {
                if (item.depth > results_depth_max) return error.ResultsTooDeep;
                for (object.keys(), object.values()) |key, child| {
                    if (!isSafeResultsString(key)) return error.ResultsUnsafeString;
                    try pending.append(allocator, .{ .value = child, .depth = item.depth + 1 });
                }
            },
            else => {},
        }
    }
}

fn isSafeResultsString(text: []const u8) bool {
    if (text.len > results_string_len_max) return false;
    for (text) |char| {
        if (char < 0x20 or char > 0x7e) return false;
        switch (char) {
            '<', '>', '"', '\'', '`', '&', '\\' => return false,
            else => {},
        }
    }
    return true;
}

pub fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

pub fn isFiniteNumber(value: std.json.Value) bool {
    return switch (value) {
        .integer => true,
        .float => |number| std.math.isFinite(number),
        .number_string => |text| std.math.isFinite(std.fmt.parseFloat(f64, text) catch return false),
        else => false,
    };
}

/// The history file as JSON values, numbers kept as their text so writing
/// it back changes no byte. Must be an array of objects.
pub fn parseHistoryDocument(allocator: Allocator, bytes: []const u8) !std.json.Array {
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidHistory,
    };
    if (value != .array) return error.InvalidHistory;
    for (value.array.items) |item| {
        if (item != .object) return error.InvalidHistory;
    }
    return value.array;
}

/// Index of the entry whose `run_id` (string or number) is `run_id`.
fn findRun(history: []const std.json.Value, run_id: []const u8) ?usize {
    for (history, 0..) |item, index| {
        if (item != .object) continue;
        const text = switch (item.object.get("run_id") orelse continue) {
            .string, .number_string => |text| text,
            else => continue,
        };
        if (mem.eql(u8, text, run_id)) return index;
    }
    return null;
}

/// The results plus `run_id` and `workflow_run_url`, both from the API.
fn buildEntry(allocator: Allocator, results: std.json.Value, workflow_run: WorkflowRun, run_id: []const u8) !std.json.Value {
    if (results != .object) return error.ResultsNotObject;
    var object = results.object;
    try object.put(allocator, "run_id", .{ .string = run_id });
    try object.put(allocator, "workflow_run_url", .{ .string = try runUrl(allocator, workflow_run) });
    return .{ .object = object };
}

/// Inserts a run that is not in the history before the first entry with a
/// later timestamp (appends when there is none), so a run recorded late, by a
/// retry, keeps the history in time order. Replaces, in place, a run that
/// is there without `postgres` when the new entry has it (a re-run that
/// added the Postgres results). Leaves any other recorded run alone.
/// Returns whether the history changed.
fn recordRun(history: *std.json.Array, entry: std.json.Value, run_id: []const u8) !bool {
    if (entry != .object) return error.ResultsNotObject;
    const index = findRun(history.items, run_id) orelse {
        try history.insert(insertionIndex(history.items, entry), entry);
        return true;
    };
    if (history.items[index].object.get("postgres") == null and entry.object.get("postgres") != null) {
        history.items[index] = entry;
        return true;
    }
    return false;
}

/// Index of the first entry whose timestamp is later than `entry`'s; the
/// end when none is. Entries without a string timestamp are never later.
fn insertionIndex(history: []const std.json.Value, entry: std.json.Value) usize {
    const timestamp = stringField(entry.object, "timestamp") orelse return history.len;
    for (history, 0..) |item, index| {
        if (item != .object) continue;
        const other = stringField(item.object, "timestamp") orelse continue;
        if (timestampOrder(other, timestamp) == .gt) return index;
    }
    return history.len;
}

/// `value` as Python's `json.dumps(value, indent=2)` writes it, plus "\n".
/// Numbers are written as their original text.
pub fn pythonJsonAlloc(allocator: Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try writePythonJson(allocator, &out.writer, value);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn writePythonJson(allocator: Allocator, writer: *std.Io.Writer, root: std.json.Value) !void {
    const Frame = struct { value: std.json.Value, next: usize };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    if (try writeValueStart(writer, root)) try stack.append(allocator, .{ .value = root, .next = 0 });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const count = switch (top.value) {
            .array => |array| array.items.len,
            .object => |object| object.count(),
            else => return error.NotAContainer,
        };
        if (top.next == count) {
            const closing: u8 = if (top.value == .array) ']' else '}';
            _ = stack.pop();
            try writeIndent(writer, stack.items.len);
            try writer.writeByte(closing);
            continue;
        }
        if (top.next > 0) try writer.writeByte(',');
        try writeIndent(writer, stack.items.len);
        const child = switch (top.value) {
            .array => |array| array.items[top.next],
            .object => |object| blk: {
                try writePythonString(writer, object.keys()[top.next]);
                try writer.writeAll(": ");
                break :blk object.values()[top.next];
            },
            else => return error.NotAContainer,
        };
        top.next += 1;
        if (try writeValueStart(writer, child)) try stack.append(allocator, .{ .value = child, .next = 0 });
    }
}

fn writeIndent(writer: *std.Io.Writer, depth: usize) !void {
    try writer.writeByte('\n');
    try writer.splatByteAll(' ', depth * 2);
}

/// Writes a scalar or an empty container whole, or opens a non-empty
/// container and returns true.
fn writeValueStart(writer: *std.Io.Writer, value: std.json.Value) !bool {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .integer => |number| try writer.print("{d}", .{number}),
        // Parsed with `parse_numbers = false`, so this never happens; a
        // float would not keep the original text.
        .float => return error.UnsupportedFloat,
        .number_string => |text| try writer.writeAll(text),
        .string => |text| try writePythonString(writer, text),
        .array => |array| {
            if (array.items.len == 0) {
                try writer.writeAll("[]");
                return false;
            }
            try writer.writeByte('[');
            return true;
        },
        .object => |object| {
            if (object.count() == 0) {
                try writer.writeAll("{}");
                return false;
            }
            try writer.writeByte('{');
            return true;
        },
    }
    return false;
}

/// Python's `ensure_ascii` string form: printable ASCII as is, `"` `\` and
/// the usual controls as short escapes, anything else as `\uXXXX`
/// (lowercase hex, a surrogate pair above U+FFFF).
fn writePythonString(writer: *std.Io.Writer, text: []const u8) !void {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    var codepoints = view.iterator();
    try writer.writeByte('"');
    var start: usize = 0;
    while (codepoints.nextCodepoint()) |codepoint| : (start = codepoints.i) {
        const bytes = text[start..codepoints.i];
        switch (codepoint) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try writer.writeAll(bytes),
            0x10000...0x10ffff => {
                const offset = codepoint - 0x10000;
                try writer.print("\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (offset >> 10), 0xdc00 + (offset & 0x3ff) });
            },
            else => try writer.print("\\u{x:0>4}", .{codepoint}),
        }
    }
    try writer.writeByte('"');
}

/// Whether the dashboard in the store is older than this history and
/// `index.html`. True before the first upload.
fn dashboardNeedsUpload(state: State, history_sha: []const u8, index_sha: []const u8) bool {
    const published_history = state.dashboard_history_sha orelse return true;
    const published_index = state.dashboard_index_sha orelse return true;
    return !mem.eql(u8, published_history, history_sha) or !mem.eql(u8, published_index, index_sha);
}

fn publishDashboard(ctx: Ctx, history: Blob, state: *State) !void {
    const index_sha = try fetchBlobSha(ctx, index_path);
    if (!dashboardNeedsUpload(state.*, history.sha, index_sha)) return;
    if (ctx.config.check_only) {
        std.debug.print("would upload the dashboard (history {s}, index.html {s}) to {s}\n", .{ history.sha, index_sha, dashboard_url });
        return;
    }
    // The sha was read first: if index.html changes in between, the next
    // tick sees a new sha and uploads again.
    const index_html = try githubGet(ctx.allocator, ctx.client, ctx.config.github_token, contentsUrl(index_path), history_accept);
    try uploadObject(ctx, index_path, index_html, "text/html; charset=utf-8");
    try uploadObject(ctx, history_path, history.bytes, "application/json");
    state.dashboard_history_sha = history.sha;
    state.dashboard_index_sha = index_sha;
    try saveState(ctx.allocator, ctx.io, ctx.config.state_path, state.*);
    std.log.info("published the dashboard to {s}", .{dashboard_url});
}

// ---------------------------------------------------------------------------
// GitHub contents and the report store

fn contentsUrl(comptime path: []const u8) []const u8 {
    return benchmarks_contents_url ++ path ++ "?ref=main";
}

/// The file's blob sha, then its bytes: read in this order, a commit in
/// between leaves an older sha, so the next tick sees a change, never a
/// newer sha with older bytes.
fn fetchBlob(ctx: Ctx, comptime path: []const u8) !Blob {
    const sha = try fetchBlobSha(ctx, path);
    const bytes = try githubGet(ctx.allocator, ctx.client, ctx.config.github_token, contentsUrl(path), history_accept);
    return .{ .sha = sha, .bytes = bytes };
}

fn fetchBlobSha(ctx: Ctx, comptime path: []const u8) ![]const u8 {
    const body = try githubGet(ctx.allocator, ctx.client, ctx.config.github_token, contentsUrl(path), object_accept);
    const Meta = struct { sha: []const u8 };
    const meta = std.json.parseFromSliceLeaky(Meta, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.GithubInvalidJson,
    };
    return meta.sha;
}

/// Commits `bytes` as the file `path` on top of its blob `sha`; returns the new
/// blob sha. `error.HistoryConflict` when the file moved on meanwhile.
fn commitFile(ctx: Ctx, comptime path: []const u8, message: []const u8, bytes: []const u8, sha: []const u8) ![]const u8 {
    const allocator = ctx.allocator;
    const encoder = std.base64.standard.Encoder;
    const encoded = try allocator.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(encoded, bytes);
    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .message = message,
        .content = encoded,
        .sha = sha,
        .branch = "main",
    }, .{});
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", ctx.config.github_token });
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Accept", .value = github_json_accept },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
    };
    const reply = try httpRequest(allocator, ctx.client, .PUT, benchmarks_contents_url ++ path, &headers, payload, 4 * 1024 * 1024);
    if (reply.status == 409 or reply.status == 422) return error.HistoryConflict;
    if (reply.status < 200 or reply.status >= 300) {
        std.log.warn("GitHub PUT failed with HTTP status {d}", .{reply.status});
        return error.GithubHttpStatus;
    }
    const Response = struct { content: struct { sha: []const u8 } };
    const parsed = std.json.parseFromSliceLeaky(Response, allocator, reply.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.GithubInvalidJson,
    };
    return parsed.content.sha;
}

/// Uploads `bytes` to `<store>/benchmarks/<name>` with curl, which signs the
/// request and reads the keys from the environment by name, so they are never
/// in an argument list. `--disable` first, so that no `.curlrc` applies.
fn uploadObject(ctx: Ctx, comptime name: []const u8, bytes: []const u8, content_type: []const u8) !void {
    const allocator = ctx.allocator;
    const env = ctx.config.env orelse return error.MissingEnvironmentVariable;
    const file = try mem.concat(allocator, u8, &.{ ctx.config.state_path, ".upload" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = file, .data = bytes });
    defer std.Io.Dir.cwd().deleteFile(ctx.io, file) catch |err|
        std.log.warn("deleting {s} failed: {t}", .{ file, err });
    const url = try mem.concat(allocator, u8, &.{ ctx.config.store_url, "/", dashboard_key_prefix, name });
    const argv = [_][]const u8{
        "curl",                     "--disable",     "--silent",                                                          "--show-error",
        "--fail-with-body",         "--proto",       "=https",                                                            "--max-time",
        "120",                      "--variable",    "%REPORT_STORE_KEY_ID",                                              "--variable",
        "%REPORT_STORE_KEY_SECRET", "--expand-user", "{{REPORT_STORE_KEY_ID}}:{{REPORT_STORE_KEY_SECRET}}",               "--aws-sigv4",
        "aws:amz:auto:s3",          "--header",      try mem.concat(allocator, u8, &.{ "Content-Type: ", content_type }), "--header",
        "Cache-Control: no-cache",  "--upload-file", file,                                                                "--url",
        url,
    };
    const result = try std.process.run(allocator, ctx.io, .{
        .argv = &argv,
        .environ_map = env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    if (result.term.success()) return;
    std.log.err("uploading {s} failed: {s} {s}", .{
        url,
        mem.trimEnd(u8, result.stderr, "\n"),
        result.stdout[0..@min(result.stdout.len, 500)],
    });
    return error.UploadFailed;
}

// ---------------------------------------------------------------------------
// HTTP

const Reply = struct {
    status: u16,
    /// The target of a 3xx reply, which is never followed here.
    location: ?[]const u8 = null,
    body: []const u8 = "",
};

/// One request; a redirect comes back as a reply with its `location`. A body
/// longer than `body_max` is `error.ResponseTooLarge`. Reads the body itself:
/// `http.Client.fetch` unwraps `bodyErr().?`, which can be null.
fn httpRequest(
    allocator: Allocator,
    client: *std.http.Client,
    method: std.http.Method,
    url: []const u8,
    headers: []const std.http.Header,
    payload: ?[]const u8,
    body_max: usize,
) !Reply {
    var req = try client.request(method, try std.Uri.parse(url), .{
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .{ .override = worker_user_agent } },
        .extra_headers = headers,
    });
    defer req.deinit();
    if (payload) |bytes| {
        req.transfer_encoding = .{ .content_length = bytes.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(bytes);
        try body.end();
        const connection = req.connection orelse return error.HttpNoConnection;
        try connection.flush();
    } else {
        try req.sendBodiless();
    }
    var response = try req.receiveHead(&.{});
    const status = @backingInt(response.head.status);
    if (status >= 300 and status < 400) {
        // Copy before the body is read: that invalidates `head`.
        const location = try allocator.dupe(u8, response.head.location orelse return error.RedirectWithoutLocation);
        // A redirect body is tiny; a broken one only costs the connection.
        _ = response.reader(&.{}).discardRemaining() catch |err|
            std.log.debug("discarding a redirect body failed: {t}", .{err});
        return .{ .status = status, .location = location };
    }
    const decompress_buffer = try allocator.alloc(u8, switch (response.head.content_encoding) {
        .zstd => std.compress.zstd.default_window_len,
        .deflate, .gzip => std.compress.flate.max_window_len,
        .compress => return error.UnsupportedCompressionMethod,
        .identity => 0,
    });
    defer allocator.free(decompress_buffer);
    // SAFETY: readerDecompressing fully initializes this storage before any read.
    var decompress: std.http.Decompress = undefined;
    var transfer_buffer: [64]u8 = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    const body = reader.allocRemaining(allocator, .limited(body_max)) catch |err| switch (err) {
        error.StreamTooLong => return error.ResponseTooLarge,
        error.ReadFailed => return response.bodyErr() orelse error.HttpBodyReadFailed,
        error.OutOfMemory => return err,
    };
    return .{ .status = status, .body = body };
}

/// GETs a GitHub API URL that answers with a redirect to a storage host
/// (job logs), then fetches that location without the Authorization header:
/// the token is never sent anywhere but the API. The location must keep the
/// API URL's scheme. Each body is capped at `body_max`. A 404 or 410 from
/// either is `error.DownloadGone`.
fn githubDownload(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8, body_max: usize) ![]const u8 {
    if (token.len == 0) return error.MissingGithubToken;
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", token });
    const api_headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Accept", .value = github_json_accept },
        .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
    };
    const first = try httpRequest(allocator, client, .GET, url, &api_headers, null, body_max);
    if (first.status == 404 or first.status == 410) return error.DownloadGone;
    const location = first.location orelse {
        if (first.status >= 200 and first.status < 300) return first.body;
        std.log.warn("GitHub GET failed with HTTP status {d}", .{first.status});
        return error.GithubHttpStatus;
    };
    const from = try std.Uri.parse(url);
    const to = std.Uri.parse(location) catch return error.UnsafeRedirect;
    if (to.host == null or !std.ascii.eqlIgnoreCase(from.scheme, to.scheme)) return error.UnsafeRedirect;
    const second = try httpRequest(allocator, client, .GET, location, &.{}, null, body_max);
    if (second.status == 404 or second.status == 410) return error.DownloadGone;
    if (second.status < 200 or second.status >= 300) {
        std.log.warn("download from the redirect target failed with HTTP status {d}", .{second.status});
        return error.DownloadHttpStatus;
    }
    return second.body;
}

test "history entry parses" {
    const entries = std.json.parseFromSlice([]HistoryEntry, std.testing.allocator, "[{\"timestamp\":\"2026-12-08T16:41:27.664Z\",\"commit\":\"078255d5\",\"runner\":\"linux-x64\",\"zig_version\":\"0.17.1\",\"benchmarks\":[{\"name\":\"frontend_build_ms\",\"unit\":\"ms\",\"value\":3436}]}]", .{}) catch unreachable;
    defer entries.deinit();
    try std.testing.expectEqualStrings("078255d5", entries.value[0].commit);
    try std.testing.expectEqual(@as(f64, 3436), entries.value[0].benchmarks[0].value);
    // Historical entries omit source-run provenance.
    try std.testing.expect(entries.value[0].workflow_run_url == null);
}

test "parseHistory keeps every entry and its provenance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entries = try parseHistory(arena.allocator(),
        \\[{"timestamp":"2026-12-06T05:00:00.000Z","commit":"aaaa1111","runner":"linux-x64","run_id":"48200000001","future_field":true,"benchmarks":[]},
        \\ {"timestamp":"2026-12-07T05:00:00.000Z","commit":"bbbb2222","runner":"linux-x64","workflow_run_url":"https://example.invalid/runs/7","benchmarks":[]}]
    );
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("48200000001", entries[0].run_id.?);
    try std.testing.expectEqualStrings("https://example.invalid/runs/7", entries[1].workflow_run_url.?);
}

test "parseHistory rejects empty history and the base64 envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.EmptyHistory, parseHistory(arena.allocator(), "[]"));
    // The default contents-API object (base64 `content`) is not a history;
    // the raw media type must be used instead of decoding it.
    try std.testing.expectError(error.GithubInvalidJson, parseHistory(arena.allocator(), "{\"content\":\"W10=\"}"));
}

test "pendingEntries replays retained entries after the cursor in order" {
    const entries = [_]HistoryEntry{
        .{ .timestamp = "2026-12-05T05:00:00.000Z", .commit = "a", .runner = "linux-x64", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-06T05:00:00.000Z", .commit = "b", .runner = "linux-x64", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-07T05:00:00.000Z", .commit = "c", .runner = "linux-x64", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-08T05:00:00.000Z", .commit = "d", .runner = "linux-x64", .benchmarks = &.{} },
    };
    const after_b = pendingEntries(&entries, "2026-12-06T05:00:00.000Z");
    try std.testing.expectEqual(@as(usize, 2), after_b.len);
    try std.testing.expectEqualStrings("c", after_b[0].commit);
    try std.testing.expectEqualStrings("d", after_b[1].commit);
    // Cursor at the latest entry: nothing pending.
    try std.testing.expectEqual(@as(usize, 0), pendingEntries(&entries, "2026-12-08T05:00:00.000Z").len);
    // Cursor aged out of the retained history: replay what is retained
    // after it (everything here), without needing an exact match.
    try std.testing.expectEqual(@as(usize, 4), pendingEntries(&entries, "2026-12-01T05:00:00.000Z").len);
    // Cursor newer than every entry: nothing pending, never go backwards.
    try std.testing.expectEqual(@as(usize, 0), pendingEntries(&entries, "2027-01-01T05:00:00.000Z").len);
}

test "formatSummary is a single line linking the dashboard and the run or listing" {
    const with_run = HistoryEntry{
        .timestamp = "2026-12-08T05:00:00.000Z",
        .commit = "078255d5",
        .runner = "linux-x64",
        .workflow_run_url = "https://github.com/thalamihq/orchengine/actions/runs/123",
        .benchmarks = &.{.{ .name = "frontend_build_ms", .unit = "ms", .value = 3436 }},
    };
    const text = try formatSummary(std.testing.allocator, with_run);
    defer std.testing.allocator.free(text);
    const expected = "**Nightly benchmark** · 2026-12-08 · `078255d5` · [dashboard](https://reports.thalamihq.com/benchmarks/2026-12-08)";
    try std.testing.expectEqualStrings(expected ++ " · [run](https://github.com/thalamihq/orchengine/actions/runs/123)", text);

    var historical = with_run;
    historical.workflow_run_url = null;
    const fallback = try formatSummary(std.testing.allocator, historical);
    defer std.testing.allocator.free(fallback);
    try std.testing.expectEqualStrings(expected ++ " · [runs](https://github.com/thalamihq/orchengine/actions/workflows/benchmark.yml)", fallback);

    var by_run_id = with_run;
    by_run_id.workflow_run_url = null;
    by_run_id.run_id = "48201276296";
    const linked = try formatSummary(std.testing.allocator, by_run_id);
    defer std.testing.allocator.free(linked);
    try std.testing.expectEqualStrings(expected ++ " · [run](https://github.com/thalamihq/orchengine/actions/runs/48201276296)", linked);
}

test "formatTopic names one topic per run from date, commit and runner" {
    const entry = HistoryEntry{
        .timestamp = "2026-12-09T01:10:08.070Z",
        .commit = "96b1035e",
        .runner = "linux-x64",
        .benchmarks = &.{},
    };
    const topic = try formatTopic(std.testing.allocator, entry);
    defer std.testing.allocator.free(topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e · linux-x64", topic);

    // A different runner on the same day and commit gets its own topic.
    var macos = entry;
    macos.runner = "macos-arm64";
    const macos_topic = try formatTopic(std.testing.allocator, macos);
    defer std.testing.allocator.free(macos_topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e · macos-arm64", macos_topic);
    try std.testing.expect(!mem.eql(u8, topic, macos_topic));

    // Entries without a runner omit the trailing segment instead of
    // leaving a dangling separator.
    var no_runner = entry;
    no_runner.runner = "";
    const bare_topic = try formatTopic(std.testing.allocator, no_runner);
    defer std.testing.allocator.free(bare_topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e", bare_topic);

    // Same-day/same-commit/same-runner re-runs share the topic: it is
    // per (date, commit, runner), not per entry.
    var rerun = entry;
    rerun.timestamp = "2026-12-09T15:04:05.000Z";
    rerun.run_id = "48299999999";
    const rerun_topic = try formatTopic(std.testing.allocator, rerun);
    defer std.testing.allocator.free(rerun_topic);
    try std.testing.expectEqualStrings(topic, rerun_topic);

    // Zulip caps topic names at 60 codepoints: an over-long runner
    // label is truncated at the tail, keeping date and commit intact.
    var long_runner = entry;
    long_runner.runner = "a-very-long-runner-label-x64";
    const long_topic = try formatTopic(std.testing.allocator, long_runner);
    defer std.testing.allocator.free(long_topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e · a-very-long-runn", long_topic);
    try std.testing.expectEqual(@as(usize, 60), std.unicode.utf8CountCodepoints(long_topic) catch unreachable);
}

test "parseTimestampSec parses ISO-8601 UTC prefixes and rejects malformed ones" {
    try std.testing.expectEqual(@as(i64, 0), parseTimestampSec("1970-01-01T00:00:00Z").?);
    try std.testing.expectEqual(@as(i64, 1796778608), parseTimestampSec("2026-12-09T01:10:08.070Z").?);
    try std.testing.expectEqual(@as(i64, 1796951408), parseTimestampSec("2026-12-11T01:10:08Z").?);
    // Only the prefix matters: a fractional part or zone suffix beyond
    // the seconds field does not change the result.
    try std.testing.expectEqual(parseTimestampSec("2026-12-09T01:10:08Z"), parseTimestampSec("2026-12-09T01:10:08.070+00:00"));
    try std.testing.expect(parseTimestampSec("") == null);
    try std.testing.expect(parseTimestampSec("2026-12-09") == null);
    try std.testing.expect(parseTimestampSec("2026-13-09T01:10:08Z") == null);
    try std.testing.expect(parseTimestampSec("2026-12-09 01:10:08Z") == null);
    try std.testing.expect(parseTimestampSec("abcd-12-09T01:10:08Z") == null);
    try std.testing.expect(parseTimestampSec("2026-12-09T25:10:08Z") == null);
}

test "missingReportDue fires only past the threshold and once per stale latest entry" {
    const latest = "2026-12-09T01:10:08.070Z";
    const latest_sec: i64 = 1796778608;
    // Fresh: same-day publish lag and the threshold boundary itself are
    // not an outage.
    try std.testing.expect(!missingReportDue(latest, null, latest_sec + 24 * 3_600));
    try std.testing.expect(!missingReportDue(latest, null, latest_sec + missing_report_after_sec));
    // Past the threshold with no report yet for this latest entry: due.
    try std.testing.expect(missingReportDue(latest, null, latest_sec + missing_report_after_sec + 1));
    // Already reported for this latest entry: not due again tomorrow.
    try std.testing.expect(!missingReportDue(latest, latest, latest_sec + 7 * 86_400));
    // A report for an older latest entry does not suppress the next
    // stale episode.
    try std.testing.expect(missingReportDue(latest, "2026-12-08T01:10:08.070Z", latest_sec + missing_report_after_sec + 1));
    // Malformed or future timestamps never fire.
    try std.testing.expect(!missingReportDue("garbage", null, latest_sec + 7 * 86_400));
    try std.testing.expect(!missingReportDue(latest, null, latest_sec - 3_600));
}

test "missing-benchmark report names the last good entry and links the failure" {
    const entry = HistoryEntry{
        .timestamp = "2026-12-09T01:10:08.070Z",
        .commit = "96b1035e",
        .runner = "linux-x64",
        .benchmarks = &.{},
    };
    const topic = try formatMissingTopic(std.testing.allocator, entry);
    defer std.testing.allocator.free(topic);
    try std.testing.expectEqualStrings("Nightly benchmark missing · 2026-12-09", topic);
    try std.testing.expectEqual(@as(usize, 38), std.unicode.utf8CountCodepoints(topic) catch unreachable);

    const text = try formatMissingSummary(std.testing.allocator, entry, 1796778608 + 2 * 86_400 + 3_600);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("**Nightly benchmark missing** · no new run published since 2026-12-09 · latest entry `96b1035e` (2 days ago) · [dashboard](https://reports.thalamihq.com/benchmarks/2026-12-09) · [workflow runs](https://github.com/thalamihq/orchengine/actions/workflows/benchmark.yml)", text);
}

test "parseState accepts the existing cursor shape and rejects corrupt state" {
    const parsed = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\"}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", parsed.value.last_timestamp);
    try std.testing.expect(parsed.value.last_missing_report_for == null);

    const with_marker = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-09T05:00:00.000Z\",\"last_missing_report_for\":\"2026-12-08T05:00:00.000Z\"}");
    defer with_marker.deinit();
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", with_marker.value.last_timestamp);
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", with_marker.value.last_missing_report_for.?);

    // Fields written by a newer worker are tolerated, not corrupt.
    const future_field = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\",\"future_field\":true}");
    defer future_field.deinit();
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", future_field.value.last_timestamp);

    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, "{"));
    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, "{}"));
    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, ""));
    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, "{\"last_timestamp\":123}"));
}

test "state is missing-null, atomically saved, and corrupt state fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});

    // No state file yet: bootstrap signal, distinct from corrupt state.
    try std.testing.expect((try loadState(alloc, io, path)) == null);

    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-08T05:00:00.000Z" });
    const loaded = (try loadState(alloc, io, path)).?;
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", loaded.last_timestamp);

    // The on-disk shape is the cursor plus the missing-report, failed-run,
    // refused-run and dashboard markers (null until checkpointed).
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024));
    try std.testing.expectEqualStrings("{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\",\"last_missing_report_for\":null,\"last_failed_run_id\":null,\"checked_attempts\":null,\"dashboard_history_sha\":null,\"dashboard_index_sha\":null,\"publish_failing\":false,\"dashboard_comparisons_sha\":null,\"last_comparison_build\":0}", raw);

    // The temp file was renamed into place, not left behind.
    const tmp_path = try alloc.print("{s}.tmp", .{path});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_path, .{}));

    // A second save replaces the cursor in place.
    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-09T05:00:00.000Z" });
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", (try loadState(alloc, io, path)).?.last_timestamp);

    // A checkpointed missing-report marker and failed-run cursor
    // round-trip alongside the cursor.
    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-09T05:00:00.000Z", .last_missing_report_for = "2026-12-08T05:00:00.000Z", .last_failed_run_id = 49154435962 });
    const after_marker = (try loadState(alloc, io, path)).?;
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", after_marker.last_timestamp);
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", after_marker.last_missing_report_for.?);
    try std.testing.expectEqual(@as(i64, 49154435962), after_marker.last_failed_run_id.?);

    // Corrupt state is an error, never a silent reset to "new".
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"last_timestamp\":" });
    try std.testing.expectError(error.InvalidState, loadState(alloc, io, path));
}

test "state lock refuses a second concurrent holder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});

    var held = (try tryAcquireStateLock(alloc, io, path)).?;
    const second = try tryAcquireStateLock(alloc, io, path);
    try std.testing.expect(second == null);

    held.unlock(io);
    held.close(io);
    var again = (try tryAcquireStateLock(alloc, io, path)).?;
    again.unlock(io);
    again.close(io);
}

// Loopback mock for githubGet: proves Authorization reaches the wire,
// redirects are not followed, and non-2xx maps to GithubHttpStatus. The
// server thread records raw request bytes; the test thread joins it first.

const MockGithubServer = struct {
    server: std.Io.net.Server,
    response: []const u8,
    /// Answer to a second connection; `response` again when null.
    second_response: ?[]const u8 = null,
    request_buf: [8192]u8 = undefined,
    request_len: usize = 0,
    second_buf: [8192]u8 = undefined,
    second_len: usize = 0,
    count: usize = 0,
};

fn mockGithubServe(mock: *MockGithubServer) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var stream = mock.server.accept(io) catch return;
    defer stream.close(io);
    mock.count = 1;
    var total: usize = 0;
    while (total < mock.request_buf.len) {
        var data = [_][]u8{mock.request_buf[total..]};
        const n = stream.read(io, data[0..]) catch break;
        if (n == 0) break;
        total += n;
        if (mem.find(u8, mock.request_buf[0..total], "\r\n\r\n") != null) break;
    }
    mock.request_len = total;
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(mock.response) catch return;
    writer.interface.flush() catch return;
    stream.shutdown(io, .send) catch {};
    // Brief window for a buggy redirect-following client to reconnect:
    // a second request here means the redirect was followed.
    var fds = [_]std.posix.pollfd{.{ .fd = mock.server.socket.handle, .events = 1, .revents = 0 }}; // 1 = POLLIN
    const ready = std.posix.poll(&fds, 250) catch 0;
    if (ready == 0 or fds[0].revents & 1 == 0) return;
    var stream2 = mock.server.accept(io) catch return;
    defer stream2.close(io);
    mock.count = 2;
    var total2: usize = 0;
    while (total2 < mock.second_buf.len) {
        var data = [_][]u8{mock.second_buf[total2..]};
        const n = stream2.read(io, data[0..]) catch break;
        if (n == 0) break;
        total2 += n;
        if (mem.find(u8, mock.second_buf[0..total2], "\r\n\r\n") != null) break;
    }
    mock.second_len = total2;
    var writer2 = stream2.writer(io, &.{});
    writer2.interface.writeAll(mock.second_response orelse mock.response) catch return;
    writer2.interface.flush() catch return;
}

const MockGithubOutcome = struct {
    body: ?[]const u8 = null,
    err: ?anyerror = null,
    request: []const u8 = "",
    second_request_len: usize = 0,
    count: usize = 0,
};

fn runGithubGetAgainstMock(allocator: Allocator, response_template: []const u8) !MockGithubOutcome {
    const io = std.testing.io;
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    const port = server.socket.address.getPort();
    const port_text = try allocator.print("{d}", .{port});
    const response = try mem.replaceOwned(u8, allocator, response_template, "{port}", port_text);

    var mock: MockGithubServer = .{ .server = server, .response = response };
    defer mock.server.deinit(io);

    var thread = try std.Thread.spawn(.{}, mockGithubServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const url = try allocator.print("http://127.0.0.1:{d}/history.json", .{port});

    var outcome: MockGithubOutcome = .{};
    outcome.body = githubGet(allocator, &client, "mock-token-123", url, history_accept) catch |err| blk: {
        outcome.err = err;
        break :blk null;
    };

    thread.join();
    joined = true;

    outcome.request = try allocator.dupe(u8, mock.request_buf[0..mock.request_len]);
    outcome.second_request_len = mock.second_len;
    outcome.count = mock.count;
    return outcome;
}

test "githubGet sends Authorization on the wire and returns the raw body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runGithubGetAgainstMock(arena.allocator(), "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]");
    try std.testing.expect(outcome.err == null);
    try std.testing.expectEqualStrings("[]", outcome.body.?);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    // Regression guard: Authorization in privileged_headers is never
    // serialized by the pinned client, so the header must be on the wire.
    try std.testing.expect(mem.find(u8, outcome.request, "Authorization: Bearer mock-token-123") != null);
    try std.testing.expect(mem.find(u8, outcome.request, "Accept: application/vnd.github.raw+json") != null);
}

test "githubGet maps a non-2xx status to GithubHttpStatus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runGithubGetAgainstMock(arena.allocator(), "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    try std.testing.expect(outcome.err.? == error.GithubHttpStatus);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    try std.testing.expect(mem.find(u8, outcome.request, "Authorization: Bearer mock-token-123") != null);
}

test "githubGet does not follow redirects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runGithubGetAgainstMock(arena.allocator(), "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{port}/other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    // .not_allowed turns the redirect into an error before any replay;
    // the mock must have seen exactly one request (no second fetch
    // carrying the Authorization header to the redirect target).
    try std.testing.expect(outcome.err != null);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    try std.testing.expectEqual(@as(usize, 0), outcome.second_request_len);
}

// Loopback mock for the Zulip Slack-incoming endpoint; reads the POST
// body via Content-Length so the posted text can be asserted.

const MockSlackServer = struct {
    server: std.Io.net.Server,
    response: []const u8,
    request_buf: [8192]u8 = undefined,
    request_len: usize = 0,
    count: usize = 0,
};

fn mockSlackServe(mock: *MockSlackServer) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var stream = mock.server.accept(io) catch return;
    defer stream.close(io);
    mock.count = 1;
    var total: usize = 0;
    var body_start: ?usize = null;
    var content_length: usize = 0;
    while (total < mock.request_buf.len) {
        var data = [_][]u8{mock.request_buf[total..]};
        const n = stream.read(io, data[0..]) catch break;
        if (n == 0) break;
        total += n;
        if (body_start == null) {
            if (mem.find(u8, mock.request_buf[0..total], "\r\n\r\n")) |idx| {
                body_start = idx + 4;
                const headers = mock.request_buf[0..idx];
                const cl_idx = mem.find(u8, headers, "Content-Length: ") orelse mem.find(u8, headers, "content-length: ");
                if (cl_idx) |cl| {
                    var i = cl + "Content-Length: ".len;
                    while (i < headers.len and headers[i] >= '0' and headers[i] <= '9') : (i += 1) {
                        content_length = content_length * 10 + (headers[i] - '0');
                    }
                }
            }
        }
        if (body_start) |bs| {
            if (total >= bs + content_length) break;
        }
    }
    mock.request_len = total;
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(mock.response) catch return;
    writer.interface.flush() catch return;
    stream.shutdown(io, .send) catch {};
}

const MockSlackOutcome = struct {
    err: ?anyerror = null,
    request: []const u8 = "",
    count: usize = 0,
};

fn runReportAgainstMock(allocator: Allocator, io: std.Io, status: []const u8, body: []const u8, state_path: []const u8, reported_for: ?[]const u8, check_only: bool) !MockSlackOutcome {
    const latest = HistoryEntry{ .timestamp = "2020-01-01T00:00:00.000Z", .commit = "abc12345", .runner = "linux-x64", .benchmarks = &.{} };
    var state = State{ .last_timestamp = latest.timestamp, .last_missing_report_for = reported_for };
    if (check_only) {
        // Nothing may connect or be written in check-only mode.
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();
        const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = .{ .server = "http://127.0.0.1:1", .email = "mock@example.invalid", .api_key = "mock-key" } };
        const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = state_path, .check_only = true };
        reportMissingBenchmark(allocator, io, zclient, config, latest, &state) catch |err| {
            return .{ .err = err, .request = "", .count = 0 };
        };
        return .{ .request = "", .count = 0 };
    }
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    const port = server.socket.address.getPort();
    const response = try allocator.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body });
    var mock: MockSlackServer = .{ .server = server, .response = response };
    defer mock.server.deinit(io);
    var thread = try std.Thread.spawn(.{}, mockSlackServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const server_url = try allocator.print("http://127.0.0.1:{d}", .{port});
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = .{ .server = server_url, .email = "mock@example.invalid", .api_key = "mock-key" } };
    const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = state_path, .check_only = false };
    var outcome: MockSlackOutcome = .{};
    reportMissingBenchmark(allocator, io, zclient, config, latest, &state) catch |err| {
        outcome.err = err;
    };
    thread.join();
    joined = true;
    outcome.request = try allocator.dupe(u8, mock.request_buf[0..mock.request_len]);
    outcome.count = mock.count;
    return outcome;
}

test "reportMissingBenchmark posts and checkpoints, respects check-only, and leaves state untouched on post failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const latest_ts = "2020-01-01T00:00:00.000Z";

    // Success: posts once to the Slack-incoming endpoint and checkpoints
    // cursor + marker together.
    const ok_path = try alloc.print(".zig-cache/tmp/{s}/ok-state.json", .{&tmp.sub_path});
    try saveState(alloc, io, ok_path, .{ .last_timestamp = latest_ts });
    const ok = try runReportAgainstMock(alloc, io, "200 OK", "{\"result\":\"success\",\"msg\":\"\",\"ok\":true}", ok_path, null, false);
    try std.testing.expect(ok.err == null);
    try std.testing.expectEqual(@as(usize, 1), ok.count);
    try std.testing.expect(mem.find(u8, ok.request, "/api/v1/external/slack_incoming") != null);
    try std.testing.expect(mem.find(u8, ok.request, "stream=benchmarks") != null);
    try std.testing.expect(mem.find(u8, ok.request, "Nightly benchmark missing") != null);
    const ok_state = (try loadState(alloc, io, ok_path)).?;
    try std.testing.expectEqualStrings(latest_ts, ok_state.last_timestamp);
    try std.testing.expectEqualStrings(latest_ts, ok_state.last_missing_report_for.?);

    // Check-only: prints instead of posting and writes no state file.
    const check_path = try alloc.print(".zig-cache/tmp/{s}/check-state.json", .{&tmp.sub_path});
    const check = try runReportAgainstMock(alloc, io, "200 OK", "{}", check_path, null, true);
    try std.testing.expect(check.err == null);
    try std.testing.expectEqual(@as(usize, 0), check.count);
    try std.testing.expect((try loadState(alloc, io, check_path)) == null);

    // Post failure: the error propagates and the marker is not checkpointed.
    const fail_path = try alloc.print(".zig-cache/tmp/{s}/fail-state.json", .{&tmp.sub_path});
    try saveState(alloc, io, fail_path, .{ .last_timestamp = latest_ts });
    const fail = try runReportAgainstMock(alloc, io, "500 Internal Server Error", "{}", fail_path, null, false);
    try std.testing.expect(fail.err != null);
    const fail_state = (try loadState(alloc, io, fail_path)).?;
    try std.testing.expect(fail_state.last_missing_report_for == null);
}

test "parseWorkflowRuns parses GitHub Actions payload and rejects invalid JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const runs = try parseWorkflowRuns(arena.allocator(),
        \\{"total_count":1,"workflow_runs":[{"id":49154435962,"status":"completed","conclusion":"failure","head_sha":"f4a54faa4c47d896f831a2355e5acc3d55e99f70","created_at":"2026-12-13T19:38:00Z","html_url":"https://github.com/thalamihq/orchengine/actions/runs/49154435962","extra":true}]}
    );
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    try std.testing.expectEqual(@as(i64, 49154435962), runs[0].id);
    try std.testing.expectEqualStrings("failure", runs[0].conclusion.?);
    try std.testing.expectError(error.GithubInvalidJson, parseWorkflowRuns(arena.allocator(), "{"));
}

test "pendingFailedRuns selects completed failures after latest published entry in ascending id order" {
    const runs = [_]WorkflowRun{
        // Newer in-progress run: ignored.
        .{ .id = 500, .status = "in_progress", .conclusion = null, .head_sha = "55555555", .created_at = "2026-12-12T05:00:00Z" },
        // Newer failed run (out of order relative to 400).
        .{ .id = 450, .status = "completed", .conclusion = "timed_out", .head_sha = "44444444", .created_at = "2026-12-11T05:00:00Z" },
        // Cancelled run: ignored.
        .{ .id = 425, .status = "completed", .conclusion = "cancelled", .head_sha = "33333333", .created_at = "2026-12-10T12:00:00Z" },
        // Earlier failed run after latest published timestamp.
        .{ .id = 400, .status = "completed", .conclusion = "failure", .head_sha = "22222222", .created_at = "2026-12-10T05:00:00Z" },
        // Successful run: ignored.
        .{ .id = 350, .status = "completed", .conclusion = "success", .head_sha = "11111111", .created_at = "2026-12-10T01:00:00Z" },
        // Failed run at/before latest published entry: superseded, ignored.
        .{ .id = 300, .status = "completed", .conclusion = "failure", .head_sha = "00000000", .created_at = "2026-12-09T01:10:08Z" },
    };

    const all_new = try pendingFailedRuns(std.testing.allocator, &runs, "2026-12-09T01:10:08.070Z", null);
    defer std.testing.allocator.free(all_new);
    try std.testing.expectEqual(@as(usize, 2), all_new.len);
    try std.testing.expectEqual(@as(i64, 400), all_new[0].id);
    try std.testing.expectEqual(@as(i64, 450), all_new[1].id);

    // Already reported up through 400: only 450 remains.
    const after_400 = try pendingFailedRuns(std.testing.allocator, &runs, "2026-12-09T01:10:08.070Z", 400);
    defer std.testing.allocator.free(after_400);
    try std.testing.expectEqual(@as(usize, 1), after_400.len);
    try std.testing.expectEqual(@as(i64, 450), after_400[0].id);

    // Already reported up through 450: nothing left.
    const after_450 = try pendingFailedRuns(std.testing.allocator, &runs, "2026-12-09T01:10:08.070Z", 450);
    defer std.testing.allocator.free(after_450);
    try std.testing.expectEqual(@as(usize, 0), after_450.len);
}

test "formatFailedTopic and formatFailedSummary link the exact failed run" {
    const failed = WorkflowRun{
        .id = 49154435962,
        .status = "completed",
        .conclusion = "failure",
        .head_sha = "f4a54faa4c47d896f831a2355e5acc3d55e99f70",
        .created_at = "2026-12-13T19:38:00Z",
        .html_url = "https://github.com/thalamihq/orchengine/actions/runs/49154435962",
    };
    const topic = try formatFailedTopic(std.testing.allocator, failed);
    defer std.testing.allocator.free(topic);
    try std.testing.expectEqualStrings("Nightly benchmark failed · 2026-12-13 · f4a54faa", topic);
    try std.testing.expect((std.unicode.utf8CountCodepoints(topic) catch unreachable) <= 60);

    const text = try formatFailedSummary(std.testing.allocator, failed);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "**Nightly benchmark failed** · 2026-12-13 · `f4a54faa` · `failure` · [run 49154435962](https://github.com/thalamihq/orchengine/actions/runs/49154435962) · [workflow runs](https://github.com/thalamihq/orchengine/actions/workflows/benchmark.yml)",
        text,
    );
}

test "reportFailedRuns posts and checkpoints, respects check-only, and leaves state untouched on post failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const since_ts = "2026-12-09T01:10:08.070Z";
    const runs = [_]WorkflowRun{.{
        .id = 49154435962,
        .status = "completed",
        .conclusion = "failure",
        .head_sha = "f4a54faa4c47d896f831a2355e5acc3d55e99f70",
        .created_at = "2026-12-13T19:38:00Z",
        .html_url = "https://github.com/thalamihq/orchengine/actions/runs/49154435962",
    }};

    // Check-only: prints and writes nothing.
    const check_path = try alloc.print(".zig-cache/tmp/{s}/failed-check.json", .{&tmp.sub_path});
    {
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const zclient: zulip.Client = .{ .allocator = alloc, .http = &client, .config = .{ .server = "http://127.0.0.1:1", .email = "mock@example.invalid", .api_key = "mock-key" } };
        const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = check_path, .check_only = true };
        var state = State{ .last_timestamp = since_ts };
        try reportFailedRuns(alloc, io, zclient, config, &runs, since_ts, &state);
        try std.testing.expect((try loadState(alloc, io, check_path)) == null);
    }

    // Success: posts to #benchmarks and checkpoints last_failed_run_id while preserving last_timestamp.
    const ok_path = try alloc.print(".zig-cache/tmp/{s}/failed-ok.json", .{&tmp.sub_path});
    try saveState(alloc, io, ok_path, .{ .last_timestamp = since_ts, .last_missing_report_for = since_ts });
    {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try addr.listen(io, .{});
        const port = server.socket.address.getPort();
        const body = "{\"result\":\"success\",\"msg\":\"\",\"ok\":true}";
        const response = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        var mock: MockSlackServer = .{ .server = server, .response = response };
        defer mock.server.deinit(io);
        var thread = try std.Thread.spawn(.{}, mockSlackServe, .{&mock});
        var joined = false;
        defer if (!joined) thread.join();
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const server_url = try alloc.print("http://127.0.0.1:{d}", .{port});
        const zclient: zulip.Client = .{ .allocator = alloc, .http = &client, .config = .{ .server = server_url, .email = "mock@example.invalid", .api_key = "mock-key" } };
        const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = ok_path, .check_only = false };
        var state = (try loadState(alloc, io, ok_path)).?;
        try reportFailedRuns(alloc, io, zclient, config, &runs, since_ts, &state);
        thread.join();
        joined = true;
        try std.testing.expectEqual(@as(usize, 1), mock.count);
        try std.testing.expect(mem.find(u8, mock.request_buf[0..mock.request_len], "Nightly benchmark failed") != null);
        const saved = (try loadState(alloc, io, ok_path)).?;
        try std.testing.expectEqualStrings(since_ts, saved.last_timestamp);
        try std.testing.expectEqualStrings(since_ts, saved.last_missing_report_for.?);
        try std.testing.expectEqual(@as(i64, 49154435962), saved.last_failed_run_id.?);
    }

    // Post failure: propagates error and leaves last_failed_run_id untouched.
    const fail_path = try alloc.print(".zig-cache/tmp/{s}/failed-err.json", .{&tmp.sub_path});
    try saveState(alloc, io, fail_path, .{ .last_timestamp = since_ts });
    {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try addr.listen(io, .{});
        const port = server.socket.address.getPort();
        const response = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
        var mock: MockSlackServer = .{ .server = server, .response = response };
        defer mock.server.deinit(io);
        var thread = try std.Thread.spawn(.{}, mockSlackServe, .{&mock});
        var joined = false;
        defer if (!joined) thread.join();
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const server_url = try alloc.print("http://127.0.0.1:{d}", .{port});
        const zclient: zulip.Client = .{ .allocator = alloc, .http = &client, .config = .{ .server = server_url, .email = "mock@example.invalid", .api_key = "mock-key" } };
        const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = fail_path, .check_only = false };
        var state = (try loadState(alloc, io, fail_path)).?;
        try std.testing.expectError(error.ZulipHttpStatus, reportFailedRuns(alloc, io, zclient, config, &runs, since_ts, &state));
        thread.join();
        joined = true;
        const saved = (try loadState(alloc, io, fail_path)).?;
        try std.testing.expect(saved.last_failed_run_id == null);
    }
}

// ---------------------------------------------------------------------------
// Publish tests

const testing = std.testing;

/// A run that passes every candidate filter.
const candidate_run = WorkflowRun{
    .id = 100,
    .status = "completed",
    .conclusion = "success",
    .head_sha = "c5c65f46aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    .created_at = "2026-12-18T04:30:00Z",
    .updated_at = "2026-12-18T05:20:00Z",
    .html_url = "https://github.com/thalamihq/orchengine/actions/runs/100",
    .event = "schedule",
    .head_branch = "main",
    .head_repository = .{ .full_name = "thalamihq/orchengine" },
};

test "publishCandidates keeps completed scheduled or manual main runs of the repository, oldest first" {
    var manual = candidate_run;
    manual.id = 90;
    manual.event = "workflow_dispatch";
    // A failed Postgres job fails the run; its other results still count.
    manual.conclusion = "failure";
    var in_progress = candidate_run;
    in_progress.id = 101;
    in_progress.status = "in_progress";
    var pushed = candidate_run;
    pushed.id = 102;
    pushed.event = "push";
    var other_branch = candidate_run;
    other_branch.id = 103;
    other_branch.head_branch = "feature";
    var fork = candidate_run;
    fork.id = 104;
    fork.head_repository = .{ .full_name = "someone/orchengine" };
    var no_repository = candidate_run;
    no_repository.id = 105;
    no_repository.head_repository = null;
    const runs = [_]WorkflowRun{ candidate_run, in_progress, pushed, other_branch, fork, no_repository, manual };

    const selected = try publishCandidates(testing.allocator, &runs);
    defer testing.allocator.free(selected);
    try testing.expectEqual(@as(usize, 2), selected.len);
    try testing.expectEqual(@as(i64, 90), selected[0].id);
    try testing.expectEqual(@as(i64, 100), selected[1].id);
}

test "parseWorkflowRuns reads the fields the candidate filter needs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const runs = try parseWorkflowRuns(arena.allocator(),
        \\{"workflow_runs":[{"id":7,"status":"completed","conclusion":"failure","event":"schedule","head_branch":"main","head_repository":{"full_name":"thalamihq/orchengine","id":1},"head_sha":"abc"}]}
    );
    try testing.expect(isPublishCandidate(runs[0]));
}

fn parseResultsForTest(allocator: Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{ .parse_numbers = false });
}

const valid_results =
    \\{"timestamp":"2026-12-18T05:00:00.000Z","commit":"c5c65f46","runner":"linux-x64","zig_version":"0.17.1",
    \\ "benchmarks":[{"name":"host_release_build_ms","unit":"ms","value":1190},{"name":"rss","unit":"MB","value":223.865}],
    \\ "postgres":{"cpu":"Intel Core i7","rates":[{"rate":20,"pass":false,"p50_ms":14074.501}]}}
;

fn expectResults(expected: anyerror!void, text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const value = try parseResultsForTest(arena.allocator(), text);
    try testing.expectEqual(expected, validateResults(arena.allocator(), value, candidate_run));
}

test "validateResults accepts well-formed results" {
    try expectResults({}, valid_results);
}

test "validateResults: the document is an object" {
    try expectResults(error.ResultsNotObject, "[]");
    try expectResults(error.ResultsNotObject, "\"x\"");
}

test "validateResults: benchmarks is an array of name, unit and finite value" {
    try expectResults(error.ResultsBadBenchmarks, "{\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":{},\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":[1],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":[{\"unit\":\"ms\",\"value\":1}],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":[{\"name\":\"a\",\"unit\":5,\"value\":1}],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":[{\"name\":\"a\",\"unit\":\"ms\",\"value\":\"fast\"}],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":[{\"name\":\"a\",\"unit\":\"ms\"}],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
    // Not finite: JSON has no NaN, but 1e999 overflows a double.
    try expectResults(error.ResultsBadBenchmarks, "{\"benchmarks\":[{\"name\":\"a\",\"unit\":\"ms\",\"value\":1e999}],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\"}");
}

test "validateResults: at most 1000 benchmarks" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\",\"benchmarks\":[");
    for (0..benchmarks_max) |index| {
        if (index > 0) try text.writer.writeByte(',');
        try text.writer.writeAll("{\"name\":\"a\",\"unit\":\"ms\",\"value\":1}");
    }
    const at_limit = try mem.concat(testing.allocator, u8, &.{ text.written(), "]}" });
    defer testing.allocator.free(at_limit);
    try expectResults({}, at_limit);
    try text.writer.writeAll(",{\"name\":\"a\",\"unit\":\"ms\",\"value\":1}]}");
    try expectResults(error.ResultsTooManyBenchmarks, text.written());
}

test "validateResults: timestamp is ISO-8601 UTC" {
    const cases = [_][]const u8{ "2026-12-18", "2026-12-18T05:00:00", "2026-12-18T05:00:00+00:00", "2026-12-18 05:00:00Z", "2026-12-18T05:00:00.Z", "2026-12-18T05:00:00.0000000000Z", "2026-13-18T05:00:00Z" };
    for (cases) |timestamp| {
        const text = try testing.allocator.print("{{\"benchmarks\":[],\"commit\":\"c5c65f46\",\"timestamp\":\"{s}\"}}", .{timestamp});
        defer testing.allocator.free(text);
        try expectResults(error.ResultsBadTimestamp, text);
    }
    try expectResults(error.ResultsBadTimestamp, "{\"benchmarks\":[],\"commit\":\"c5c65f46\",\"timestamp\":5}");
    try expectResults({}, "{\"benchmarks\":[],\"commit\":\"c5c65f46\",\"timestamp\":\"2026-12-18T05:00:00Z\"}");
    try expectResults({}, "{\"benchmarks\":[],\"commit\":\"c5c65f46\",\"timestamp\":\"2026-12-18T05:00:00.123456789Z\"}");
}

test "validateResults: commit is 7-40 lowercase hex starting the run's head sha" {
    try expectResults(error.ResultsBadCommit, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\"}");
    try expectResults(error.ResultsBadCommit, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f\"}");
    try expectResults(error.ResultsBadCommit, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"C5C65F46\"}");
    try expectResults(error.ResultsBadCommit, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f4g\"}");
    try expectResults(error.ResultsBadCommit, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}");
    try expectResults(error.ResultsCommitNotInRun, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"0123456\"}");
    try expectResults({}, "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}");
}

test "validateResults: every string, keys included, is short printable ASCII without HTML or quote characters" {
    const base = "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\",";
    const bad = [_][]const u8{
        "\"runner\":\"<img src=x>\"}",
        "\"runner\":\"a>b\"}",
        "\"runner\":\"a\\\"b\"}",
        "\"runner\":\"it's\"}",
        "\"runner\":\"a`b\"}",
        "\"runner\":\"a&amp;\"}",
        "\"runner\":\"a\\\\b\"}",
        "\"runner\":\"caf\\u00e9\"}",
        "\"runner\":\"tab\\there\"}",
        "\"runner\":\"del\\u007f\"}",
        "\"x<y\":1}",
        "\"postgres\":{\"rates\":[{\"note\":\"<script>\"}]}}",
    };
    for (bad) |tail| {
        const text = try mem.concat(testing.allocator, u8, &.{ base, tail });
        defer testing.allocator.free(text);
        try expectResults(error.ResultsUnsafeString, text);
    }
    const at_limit: [results_string_len_max]u8 = @splat('a');
    try expectResults({}, base ++ "\"runner\":\"" ++ at_limit ++ "\"}");
    try expectResults(error.ResultsUnsafeString, base ++ "\"runner\":\"" ++ at_limit ++ "a\"}");
}

test "validateResults: nesting is at most 6 deep" {
    const base = "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\",";
    // The document is depth 1; five more containers reach 6.
    try expectResults({}, base ++ "\"x\":[[[[[]]]]]}");
    try expectResults({}, base ++ "\"x\":{\"a\":{\"b\":{\"c\":{\"d\":{}}}}}}");
    try expectResults(error.ResultsTooDeep, base ++ "\"x\":[[[[[[]]]]]]}");
    try expectResults(error.ResultsTooDeep, base ++ "\"x\":{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{}}}}}}}");
}

test "validateResults: runner and zig_version are strings when present" {
    const base = "{\"benchmarks\":[],\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"c5c65f46\",";
    try expectResults(error.ResultsBadField, base ++ "\"runner\":1}");
    try expectResults(error.ResultsBadField, base ++ "\"zig_version\":null}");
}

test "every results error is a refusal, and fetch failures are not" {
    for ([_]anyerror{
        error.ResultsLogTooLarge,  error.ResultsMissing,        error.ResultsAmbiguous,         error.ResultsBadBase64,
        error.ResultsTooLarge,     error.ResultsInvalidJson,    error.ResultsNotObject,         error.ResultsTooDeep,
        error.ResultsUnsafeString, error.ResultsBadBenchmarks,  error.ResultsTooManyBenchmarks, error.ResultsBadTimestamp,
        error.ResultsBadCommit,    error.ResultsCommitNotInRun, error.ResultsBadField,
    }) |err| try testing.expect(isRefusal(err));
    for ([_]anyerror{ error.GithubHttpStatus, error.DownloadHttpStatus, error.UnsafeRedirect, error.ConnectionRefused, error.OutOfMemory }) |err|
        try testing.expect(!isRefusal(err));
}

test "extractResults takes the one marker line right after the log timestamp" {
    const encoded = "eyJhIjoxfQ=="; // {"a":1}
    const log = "\xef\xbb\xbf2026-12-22T12:30:19.0000000Z ##[group]Run printf 'benchmark-results-base64: %s\\n' \"$RESULTS\"\r\n" ++
        "2026-12-22T12:30:19.1000000Z   echo benchmark-results-base64: aGk=\n" ++
        "2026-12-22T12:30:20.1234567Z benchmark-results-base64: " ++ encoded ++ "\r\n" ++
        "2026-12-22T12:30:20.2000000Z ##[endgroup]\n";
    const decoded = try extractResults(testing.allocator, log);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings("{\"a\":1}", decoded);
}

test "extractResults refuses no line, two lines, a mid-line marker, bad base64 and oversized results" {
    const line = "2026-12-22T12:30:20.1234567Z benchmark-results-base64: eyJhIjoxfQ==\n";
    try testing.expectError(error.ResultsMissing, extractResults(testing.allocator, ""));
    try testing.expectError(error.ResultsMissing, extractResults(testing.allocator, "2026-12-22T12:30:20Z hello\n"));
    try testing.expectError(error.ResultsAmbiguous, extractResults(testing.allocator, line ++ line));
    // The marker later in the text, or without a log timestamp before it.
    try testing.expectError(error.ResultsMissing, extractResults(testing.allocator, "2026-12-22T12:30:20Z note benchmark-results-base64: eyJhIjoxfQ==\n"));
    try testing.expectError(error.ResultsMissing, extractResults(testing.allocator, "benchmark-results-base64: eyJhIjoxfQ==\n"));
    try testing.expectError(error.ResultsMissing, extractResults(testing.allocator, "x benchmark-results-base64: eyJhIjoxfQ==\n"));
    try testing.expectError(error.ResultsMissing, extractResults(testing.allocator, "2026-12-22T12:30:20Z  benchmark-results-base64: eyJhIjoxfQ==\n"));
    try testing.expectError(error.ResultsBadBase64, extractResults(testing.allocator, "2026-12-22T12:30:20Z benchmark-results-base64: eyJhIjoxfQ\n"));
    try testing.expectError(error.ResultsBadBase64, extractResults(testing.allocator, "2026-12-22T12:30:20Z benchmark-results-base64: ey!hIjoxfQ==\n"));
    try testing.expectError(error.ResultsBadBase64, extractResults(testing.allocator, "2026-12-22T12:30:20Z benchmark-results-base64: eyJhIjoxfQ== x\n"));

    const encoder = std.base64.standard.Encoder;
    const raw = try testing.allocator.alloc(u8, results_bytes_max + 1);
    defer testing.allocator.free(raw);
    @memset(raw, 'a');
    const prefix = "2026-12-22T12:30:20Z " ++ results_marker;
    const big = try testing.allocator.alloc(u8, prefix.len + encoder.calcSize(raw.len));
    defer testing.allocator.free(big);
    @memcpy(big[0..prefix.len], prefix);
    _ = encoder.encode(big[prefix.len..], raw);
    try testing.expectError(error.ResultsTooLarge, extractResults(testing.allocator, big));
    // Exactly the limit is accepted.
    const at_limit = big[0 .. prefix.len + encoder.calcSize(results_bytes_max)];
    _ = encoder.encode(at_limit[prefix.len..], raw[0..results_bytes_max]);
    const decoded = try extractResults(testing.allocator, at_limit);
    defer testing.allocator.free(decoded);
    try testing.expectEqual(results_bytes_max, decoded.len);
}

test "findHandoverJob picks the successful hand-over job by its exact name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqual(@as(?i64, 3), try findHandoverJob(alloc,
        \\{"total_count":3,"jobs":[{"id":1,"name":"Benchmark","conclusion":"success"},{"id":2,"name":"Hand over the benchmark results (retry)","conclusion":"success"},{"id":3,"name":"Hand over the benchmark results","conclusion":"success","steps":[]}]}
    ));
    try testing.expectEqual(@as(?i64, null), try findHandoverJob(alloc,
        \\{"jobs":[{"id":3,"name":"Hand over the benchmark results","conclusion":"failure"},{"id":4,"name":"Hand over the benchmark results","conclusion":null}]}
    ));
    // Runs from before the hand-over have no such job.
    try testing.expectEqual(@as(?i64, null), try findHandoverJob(alloc, "{\"jobs\":[{\"id\":5,\"name\":\"Publish benchmark dashboard\",\"conclusion\":\"success\"}]}"));
    try testing.expectError(error.GithubInvalidJson, findHandoverJob(alloc, "{"));
}

const fixture_baseline = @embedFile("testdata/benchmark-history/baseline.json");
const fixture_latest = @embedFile("testdata/benchmark-history/latest.json");
const fixture_new_run = @embedFile("testdata/benchmark-history/new-run.json");
const fixture_gained = @embedFile("testdata/benchmark-history/gained.json");
const fixture_python_sample = @embedFile("testdata/benchmark-history/python-sample.json");

/// `shouldCheckRun` for run `id`, first attempt, nothing settled.
fn checksRun(history: []const std.json.Value, id: i64) bool {
    var workflow_run = candidate_run;
    workflow_run.id = id;
    var buffer: [24]u8 = undefined;
    const run_id = mem.print(&buffer, "{d}", .{id}) catch return false;
    return shouldCheckRun(history, .{ .last_timestamp = "" }, workflow_run, run_id);
}

/// `latest` with `run_id`, as the JS `recordRun` built its entry.
fn fixtureEntry(allocator: Allocator, latest: []const u8, run_id: []const u8) !std.json.Value {
    var value = try parseResultsForTest(allocator, latest);
    try value.object.put(allocator, "run_id", .{ .string = run_id });
    return value;
}

test "pythonJson matches Python's json.dumps(indent=2) for non-ASCII and controls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var object: std.json.ObjectMap = .empty;
    try object.put(alloc, "a", .{ .string = "é😀\x7f\n\t\x01\x08\x0c\r/" });
    try testing.expectEqualStrings("{\n  \"a\": \"\\u00e9\\ud83d\\ude00\\u007f\\n\\t\\u0001\\b\\f\\r/\"\n}\n", try pythonJsonAlloc(alloc, .{ .object = object }));
    try testing.expectEqualStrings("[]\n", try pythonJsonAlloc(alloc, .{ .array = .init(alloc) }));
    try testing.expectEqualStrings("{}\n", try pythonJsonAlloc(alloc, .{ .object = .empty }));
}

test "pythonJson reproduces history files that Python wrote, byte for byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Ints, floats such as 223.865, 0.1, -2.5e-07 and 3.0, nested objects and
    // arrays, empty containers, literals and non-ASCII text.
    for ([_][]const u8{ fixture_python_sample, fixture_baseline, fixture_new_run, fixture_gained }) |bytes| {
        const document = try parseHistoryDocument(alloc, bytes);
        try testing.expectEqualStrings(bytes, try pythonJsonAlloc(alloc, .{ .array = document }));
    }
}

test "record: a new run is appended and the earlier bytes do not change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var history = try parseHistoryDocument(alloc, fixture_baseline);
    try testing.expect(checksRun(history.items, 333));
    try testing.expect(try recordRun(&history, try fixtureEntry(alloc, fixture_latest, "333"), "333"));
    try testing.expectEqualStrings(fixture_new_run, try pythonJsonAlloc(alloc, .{ .array = history }));
}

test "record: the same run that already has Postgres numbers is unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var history = try parseHistoryDocument(alloc, fixture_baseline);
    // Run 222 already has postgres; this run's results carry it too.
    try testing.expect(!checksRun(history.items, 222));
    try testing.expect(!try recordRun(&history, try fixtureEntry(alloc, fixture_latest, "222"), "222"));
    try testing.expectEqualStrings(fixture_baseline, try pythonJsonAlloc(alloc, .{ .array = history }));
}

test "record: the same run without Postgres numbers, but with them now, gains them in place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var history = try parseHistoryDocument(alloc, fixture_baseline);
    try testing.expect(checksRun(history.items, 111));
    try testing.expect(try recordRun(&history, try fixtureEntry(alloc, fixture_latest, "111"), "111"));
    try testing.expectEqual(@as(usize, 2), history.items.len);
    try testing.expectEqualStrings("111", history.items[0].object.get("run_id").?.string);
    try testing.expectEqualStrings(fixture_gained, try pythonJsonAlloc(alloc, .{ .array = history }));
}

test "record: the same run with no Postgres numbers on either side is unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var history = try parseHistoryDocument(alloc, fixture_baseline);
    var entry = try fixtureEntry(alloc, fixture_latest, "111");
    _ = entry.object.orderedRemove("postgres");
    try testing.expect(!try recordRun(&history, entry, "111"));
    try testing.expectEqualStrings(fixture_baseline, try pythonJsonAlloc(alloc, .{ .array = history }));
}

test "record: a history that is not an array of objects is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "{}", "[1]", "[null]", "{\"not\": \"an array\"}\n", "[" }) |bytes|
        try testing.expectError(error.InvalidHistory, parseHistoryDocument(arena.allocator(), bytes));
}

test "record: a numeric run_id in the history still matches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const history = try parseHistoryDocument(arena.allocator(), "[{\"run_id\": 444, \"postgres\": {}}]");
    try testing.expectEqual(@as(?usize, 0), findRun(history.items, "444"));
    try testing.expect(!checksRun(history.items, 444));
}

test "buildEntry stamps run_id and workflow_run_url from the API over the results' own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const results = try parseResultsForTest(alloc, "{\"commit\":\"c5c65f46\",\"run_id\":\"1\",\"workflow_run_url\":\"https://evil.invalid/\",\"benchmarks\":[]}");
    const entry = try buildEntry(alloc, results, candidate_run, "100");
    try testing.expectEqualStrings(
        \\{
        \\  "commit": "c5c65f46",
        \\  "run_id": "100",
        \\  "workflow_run_url": "https://github.com/thalamihq/orchengine/actions/runs/100",
        \\  "benchmarks": []
        \\}
        \\
    , try pythonJsonAlloc(alloc, entry));
}

test "dashboardNeedsUpload until the published pair matches the current blobs" {
    // First run after deploy: nothing published yet.
    try testing.expect(dashboardNeedsUpload(.{ .last_timestamp = "" }, "h1", "i1"));
    try testing.expect(dashboardNeedsUpload(.{ .last_timestamp = "", .dashboard_history_sha = "h1" }, "h1", "i1"));
    const published = State{ .last_timestamp = "", .dashboard_history_sha = "h1", .dashboard_index_sha = "i1" };
    try testing.expect(!dashboardNeedsUpload(published, "h1", "i1"));
    try testing.expect(dashboardNeedsUpload(published, "h2", "i1"));
    try testing.expect(dashboardNeedsUpload(published, "h1", "i2"));
}

test "parseState reads older files with the new markers as null and round-trips them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const old = try parseState(alloc, "{\"last_timestamp\":\"2026-12-09T05:00:00.000Z\",\"last_missing_report_for\":null,\"last_failed_run_id\":49154435962}");
    try testing.expect(old.value.checked_attempts == null);
    try testing.expect(!old.value.publish_failing);
    // Plain refused ids from before refusals were per attempt are dropped:
    // such a run is checked once more and refused again if still bad.
    const refused = try parseState(alloc, "{\"last_timestamp\":\"t\",\"refused_run_ids\":[1,2]}");
    try testing.expect(refused.value.checked_attempts == null);
    try testing.expect(old.value.dashboard_history_sha == null);
    try testing.expect(old.value.dashboard_index_sha == null);
    try testing.expectEqual(@as(i64, 49154435962), old.value.last_failed_run_id.?);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});
    try saveState(alloc, testing.io, path, .{ .last_timestamp = "t", .dashboard_history_sha = "h", .dashboard_index_sha = "i", .publish_failing = true });
    const loaded = (try loadState(alloc, testing.io, path)).?;
    try testing.expect(loaded.publish_failing);
    try testing.expectEqualStrings("h", loaded.dashboard_history_sha.?);
    try testing.expectEqualStrings("i", loaded.dashboard_index_sha.?);
}

test "githubDownload follows the redirect once, without the Authorization header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(io, .{});
    const port = server.socket.address.getPort();
    var mock: MockGithubServer = .{
        .server = server,
        .response = try alloc.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/blob/log.txt?sig=abc\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{port}),
        .second_response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
    };
    defer mock.server.deinit(io);
    var thread = try std.Thread.spawn(.{}, mockGithubServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const url = try alloc.print("http://127.0.0.1:{d}/actions/jobs/1/logs", .{port});
    const body = githubDownload(alloc, &client, "mock-token-123", url, 1024);
    thread.join();
    joined = true;
    try testing.expectEqualStrings("hello", try body);
    try testing.expectEqual(@as(usize, 2), mock.count);
    try testing.expect(mem.find(u8, mock.request_buf[0..mock.request_len], "Authorization: Bearer mock-token-123") != null);
    const second = mock.second_buf[0..mock.second_len];
    try testing.expect(mem.startsWith(u8, second, "GET /blob/log.txt?sig=abc "));
    try testing.expect(mem.find(u8, second, "Authorization") == null);
    try testing.expect(mem.find(u8, second, "mock-token-123") == null);
    // The log storage answers 400 to a request with two User-Agent lines.
    for ([_][]const u8{ mock.request_buf[0..mock.request_len], second }) |request| {
        const lowered = try std.ascii.allocLowerString(alloc, request);
        try testing.expectEqual(@as(usize, 1), mem.count(u8, lowered, "\r\nuser-agent:"));
        try testing.expect(std.ascii.findIgnoreCase(request, "\r\nuser-agent: " ++ worker_user_agent ++ "\r\n") != null);
    }
}

test "githubDownload refuses a redirect that changes the scheme and caps the body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;
    {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try addr.listen(io, .{});
        const port = server.socket.address.getPort();
        var mock: MockGithubServer = .{ .server = server, .response = "HTTP/1.1 302 Found\r\nLocation: ftp://example.invalid/log\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" };
        defer mock.server.deinit(io);
        var thread = try std.Thread.spawn(.{}, mockGithubServe, .{&mock});
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const result = githubDownload(alloc, &client, "t", try alloc.print("http://127.0.0.1:{d}/logs", .{port}), 1024);
        thread.join();
        try testing.expectError(error.UnsafeRedirect, result);
        try testing.expectEqual(@as(usize, 1), mock.count);
    }
    {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try addr.listen(io, .{});
        const port = server.socket.address.getPort();
        var mock: MockGithubServer = .{ .server = server, .response = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n0123456789" };
        defer mock.server.deinit(io);
        var thread = try std.Thread.spawn(.{}, mockGithubServe, .{&mock});
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const result = githubDownload(alloc, &client, "t", try alloc.print("http://127.0.0.1:{d}/logs", .{port}), 9);
        thread.join();
        try testing.expectError(error.ResponseTooLarge, result);
    }
}

test "shouldCheckRun re-checks a run recorded without postgres only after a re-run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Run 111 has no postgres, run 222 has it.
    const history = try parseHistoryDocument(alloc, fixture_baseline);
    var workflow_run = candidate_run;
    var state = State{ .last_timestamp = "" };

    // Not in the history: checked until recorded or this attempt refused.
    workflow_run.id = 333;
    try testing.expect(shouldCheckRun(history.items, state, workflow_run, "333"));
    state.checked_attempts = &.{.{ .run_id = 333, .run_attempt = 1 }};
    try testing.expect(!shouldCheckRun(history.items, state, workflow_run, "333"));
    workflow_run.run_attempt = 2;
    try testing.expect(shouldCheckRun(history.items, state, workflow_run, "333"));
    workflow_run.run_attempt = 1;

    // Recorded with postgres: never.
    workflow_run.id = 222;
    try testing.expect(!shouldCheckRun(history.items, state, workflow_run, "222"));

    // Recorded without postgres: until this attempt was checked.
    workflow_run.id = 111;
    workflow_run.run_attempt = 1;
    state.checked_attempts = null;
    try testing.expect(shouldCheckRun(history.items, state, workflow_run, "111"));
    state.checked_attempts = &.{.{ .run_id = 111, .run_attempt = 1 }};
    try testing.expect(!shouldCheckRun(history.items, state, workflow_run, "111"));
    // A re-run raises the attempt.
    workflow_run.run_attempt = 2;
    try testing.expect(shouldCheckRun(history.items, state, workflow_run, "111"));
}

test "appendAttempt replaces the run's older attempt and keeps the newest entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var attempts: []const CheckedAttempt = &.{};
    attempts = try appendAttempt(alloc, attempts, .{ .run_id = 1, .run_attempt = 1 });
    attempts = try appendAttempt(alloc, attempts, .{ .run_id = 2, .run_attempt = 1 });
    attempts = try appendAttempt(alloc, attempts, .{ .run_id = 1, .run_attempt = 2 });
    try testing.expectEqualSlices(CheckedAttempt, &.{ .{ .run_id = 2, .run_attempt = 1 }, .{ .run_id = 1, .run_attempt = 2 } }, attempts);
    for (10..10 + attempts_kept) |id| attempts = try appendAttempt(alloc, attempts, .{ .run_id = @intCast(id), .run_attempt = 1 });
    try testing.expectEqual(@as(usize, attempts_kept), attempts.len);
    try testing.expectEqual(@as(i64, 10), attempts[0].run_id);
}

test "parseWorkflowRuns reads run_attempt, 1 when absent, and state round-trips checked attempts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const runs = try parseWorkflowRuns(alloc, "{\"workflow_runs\":[{\"id\":7,\"run_attempt\":3},{\"id\":8}]}");
    try testing.expectEqual(@as(i64, 3), runs[0].run_attempt);
    try testing.expectEqual(@as(i64, 1), runs[1].run_attempt);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});
    try saveState(alloc, testing.io, path, .{ .last_timestamp = "t", .checked_attempts = &.{.{ .run_id = 7, .run_attempt = 3 }} });
    const loaded = (try loadState(alloc, testing.io, path)).?;
    try testing.expectEqualSlices(CheckedAttempt, &.{.{ .run_id = 7, .run_attempt = 3 }}, loaded.checked_attempts.?);
    // Older files have no such field.
    try testing.expect((try parseState(alloc, "{\"last_timestamp\":\"t\"}")).value.checked_attempts == null);
}

test "validateResults: timestamp lies within the run, give or take 5 minutes" {
    // candidate_run: created 04:30:00, updated 05:20:00.
    const cases = [_]struct { timestamp: []const u8, expected: anyerror!void }{
        .{ .timestamp = "2026-12-18T04:25:00Z", .expected = {} },
        .{ .timestamp = "2026-12-18T04:24:59.999Z", .expected = error.ResultsTimestampOutsideRun },
        .{ .timestamp = "2026-12-18T05:25:00Z", .expected = {} },
        .{ .timestamp = "2026-12-18T05:25:01Z", .expected = error.ResultsTimestampOutsideRun },
        // A CI-chosen future timestamp would become the summaries' cursor.
        .{ .timestamp = "2099-01-01T00:00:00Z", .expected = error.ResultsTimestampOutsideRun },
    };
    for (cases) |case| {
        const text = try testing.allocator.print("{{\"benchmarks\":[],\"commit\":\"c5c65f46\",\"timestamp\":\"{s}\"}}", .{case.timestamp});
        defer testing.allocator.free(text);
        try expectResults(case.expected, text);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const value = try parseResultsForTest(arena.allocator(), valid_results);
    var no_times = candidate_run;
    no_times.updated_at = "";
    try testing.expectError(error.ResultsTimestampOutsideRun, validateResults(arena.allocator(), value, no_times));
}

test "validateHistoryEntries applies the injection rules to every entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Old entries without the fields new results need still pass.
    const old = try parseHistoryDocument(alloc, "[{\"timestamp\":\"2026-12-01T00:00:00Z\"},{\"commit\":\"abc\",\"benchmarks\":[]}]");
    try validateHistoryEntries(alloc, old.items);
    // The fixture has non-ASCII text, which the dashboard rules refuse.
    const baseline = try parseHistoryDocument(alloc, fixture_baseline);
    try testing.expectError(error.HistoryUnsafe, validateHistoryEntries(alloc, baseline.items));
    const markup = try parseHistoryDocument(alloc, "[{\"a\":\"ok\"},{\"runner\":\"<script>\"}]");
    try testing.expectError(error.HistoryUnsafe, validateHistoryEntries(alloc, markup.items));
    const deep = try parseHistoryDocument(alloc, "[{\"x\":[[[[[[]]]]]]}]");
    try testing.expectError(error.HistoryUnsafe, validateHistoryEntries(alloc, deep.items));
}

test "githubDownload reports a gone log (404 or 410) as DownloadGone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;
    for ([_][]const u8{ "404 Not Found", "410 Gone" }) |status| {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try addr.listen(io, .{});
        const port = server.socket.address.getPort();
        var mock: MockGithubServer = .{ .server = server, .response = try alloc.print("HTTP/1.1 {s}\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}", .{status}) };
        defer mock.server.deinit(io);
        var thread = try std.Thread.spawn(.{}, mockGithubServe, .{&mock});
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const result = githubDownload(alloc, &client, "t", try alloc.print("http://127.0.0.1:{d}/logs", .{port}), 1024);
        thread.join();
        try testing.expectError(error.DownloadGone, result);
    }
    try testing.expect(isRefusal(error.ResultsLogGone));
}

/// `tick` I/O without a network: runs, history, results per run id, commits,
/// uploads, notices, saves and summaries are all in memory.
const FakeBackend = struct {
    allocator: Allocator,
    runs: []const WorkflowRun,
    /// What GitHub holds; a successful `commit` replaces both.
    history_bytes: []const u8,
    history_sha: []const u8 = "sha-0",
    upload_error: ?anyerror = null,
    /// What `downloadResults` gives per run id: results JSON or an error.
    outcomes: []const struct { run_id: i64, results: anyerror![]const u8 },
    commit_error: ?anyerror = null,
    downloads: std.ArrayList(i64) = .empty,
    commits: usize = 0,
    uploads: usize = 0,
    history_fetches: usize = 0,
    notices: std.ArrayList([]const u8) = .empty,
    saves: usize = 0,
    summarized: ?[]const u8 = null,
    /// Buildkite's comparison builds; null when it does not answer.
    builds: ?[]const comparison.Build = &.{},

    fn listRuns(self: *FakeBackend) ![]const WorkflowRun {
        return self.runs;
    }

    fn fetchHistory(self: *FakeBackend) !Blob {
        self.history_fetches += 1;
        return .{ .sha = self.history_sha, .bytes = self.history_bytes };
    }

    fn downloadResults(self: *FakeBackend, workflow_run: WorkflowRun) !?std.json.Value {
        try self.downloads.append(self.allocator, workflow_run.id);
        for (self.outcomes) |outcome| {
            if (outcome.run_id != workflow_run.id) continue;
            const value = try parseResultsForTest(self.allocator, try outcome.results);
            try validateResults(self.allocator, value, workflow_run);
            return value;
        }
        return null;
    }

    fn commit(self: *FakeBackend, bytes: []const u8, sha: []const u8, run_id: i64) ![]const u8 {
        _ = .{ sha, run_id };
        self.commits += 1;
        if (self.commit_error) |err| return err;
        self.history_bytes = bytes;
        self.history_sha = try self.allocator.print("sha-{d}", .{self.commits});
        return self.history_sha;
    }

    /// Like `publishDashboard`: uploads when the pair changed, and records
    /// the pair only after the upload succeeded.
    fn uploadDashboard(self: *FakeBackend, history: Blob, state: *State) !void {
        const index_sha = "index-0";
        if (!dashboardNeedsUpload(state.*, history.sha, index_sha)) return;
        self.uploads += 1;
        if (self.upload_error) |err| return err;
        state.dashboard_history_sha = history.sha;
        state.dashboard_index_sha = index_sha;
        try self.save(state.*);
    }

    pub fn listBuilds(self: *FakeBackend) !?[]const comparison.Build {
        return self.builds orelse error.BuildkiteHttpStatus;
    }

    pub fn fetchComparisons(_: *FakeBackend) !Blob {
        return .{ .sha = "comparisons-0", .bytes = "[]" };
    }

    pub fn uploadComparisons(_: *FakeBackend, _: []const u8) !void {}

    pub fn commitComparisons(_: *FakeBackend, _: []const u8, _: []const u8, _: i64) !void {}

    pub fn notify(self: *FakeBackend, _: []const u8, text: []const u8) !void {
        try self.notices.append(self.allocator, try self.allocator.dupe(u8, text));
    }

    pub fn save(self: *FakeBackend, state: State) !void {
        _ = state;
        self.saves += 1;
    }

    fn summarize(self: *FakeBackend, history_bytes: []const u8, workflow_runs: []const WorkflowRun, state: *State) !void {
        _ = .{ workflow_runs, state };
        self.summarized = history_bytes;
    }
};

/// A history that passes the dashboard rules: run 111 without postgres.
const fake_history =
    \\[
    \\  {
    \\    "timestamp": "2026-12-17T05:00:00.000Z",
    \\    "commit": "aaaa1111",
    \\    "benchmarks": [],
    \\    "run_id": "111"
    \\  }
    \\]
    \\
;
const fake_results = "{\"timestamp\":\"2026-12-18T05:00:00.000Z\",\"commit\":\"c5c65f46\",\"runner\":\"linux-x64\",\"benchmarks\":[{\"name\":\"a\",\"unit\":\"ms\",\"value\":1}]}";

fn fakeRun(id: i64, attempt: i64) WorkflowRun {
    var workflow_run = candidate_run;
    workflow_run.id = id;
    workflow_run.run_attempt = attempt;
    return workflow_run;
}

test "tick: a refused attempt is remembered, announced once, and checked again after a re-run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = State{ .last_timestamp = "" };
    // Commit not in the run: refused.
    var runs = [_]WorkflowRun{fakeRun(333, 1)};
    var fake: FakeBackend = .{ .allocator = alloc, .runs = &runs, .history_bytes = fake_history, .outcomes = &.{
        .{ .run_id = 333, .results = "{\"timestamp\":\"2026-12-18T05:00:00Z\",\"commit\":\"0123456\",\"benchmarks\":[]}" },
    } };
    // A refusal is the run's fault, not a publishing failure.
    try tick(&fake, &state);
    try testing.expectEqualSlices(i64, &.{333}, fake.downloads.items);
    try testing.expectEqualSlices(CheckedAttempt, &.{.{ .run_id = 333, .run_attempt = 1 }}, state.checked_attempts.?);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);
    try testing.expectEqualStrings("**Benchmark results refused** · [run 333](https://github.com/thalamihq/orchengine/actions/runs/100) attempt 1 · `ResultsCommitNotInRun`", fake.notices.items[0]);
    try testing.expect(!state.publish_failing);
    try testing.expectEqual(@as(usize, 0), fake.commits);
    try testing.expectEqual(@as(usize, 1), fake.uploads);

    // Next tick: the same attempt is neither downloaded nor announced again.
    try tick(&fake, &state);
    try testing.expectEqual(@as(usize, 1), fake.downloads.items.len);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);

    // A re-run is checked again; a gone log is final for its attempt too.
    runs[0].run_attempt = 2;
    fake.outcomes = &.{.{ .run_id = 333, .results = error.ResultsLogGone }};
    try tick(&fake, &state);
    try testing.expectEqualSlices(i64, &.{ 333, 333 }, fake.downloads.items);
    try testing.expectEqualSlices(CheckedAttempt, &.{.{ .run_id = 333, .run_attempt = 2 }}, state.checked_attempts.?);
    try testing.expectEqual(@as(usize, 2), fake.notices.items.len);
    try testing.expect(mem.endsWith(u8, fake.notices.items[1], "attempt 2 · `ResultsLogGone`"));
}

test "tick: a conflict skips the rest of publishing, still posts the summaries, and fails once per episode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = State{ .last_timestamp = "" };
    const runs = [_]WorkflowRun{ fakeRun(333, 1), fakeRun(334, 1) };
    var fake: FakeBackend = .{ .allocator = alloc, .runs = &runs, .history_bytes = fake_history, .commit_error = error.HistoryConflict, .outcomes = &.{
        .{ .run_id = 333, .results = fake_results },
        .{ .run_id = 334, .results = fake_results },
    } };
    try testing.expectError(error.HistoryConflict, tick(&fake, &state));
    // Run 334 and the dashboard waited; the summaries ran on a fresh history.
    try testing.expectEqualSlices(i64, &.{333}, fake.downloads.items);
    try testing.expectEqual(@as(usize, 0), fake.uploads);
    try testing.expectEqual(@as(usize, 2), fake.history_fetches);
    try testing.expectEqualStrings(fake_history, fake.summarized.?);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);
    try testing.expect(mem.find(u8, fake.notices.items[0], "HistoryConflict") != null);
    try testing.expect(state.publish_failing);

    // Still failing: no second message in the same episode.
    try testing.expectError(error.HistoryConflict, tick(&fake, &state));
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);

    // The next good tick ends the episode.
    fake.commit_error = null;
    try tick(&fake, &state);
    try testing.expect(!state.publish_failing);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);
    try testing.expect(mem.find(u8, fake.summarized.?, "\"run_id\": \"334\"") != null);
}

test "tick: an error on one run blocks neither the next run nor the dashboard" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = State{ .last_timestamp = "" };
    const runs = [_]WorkflowRun{ fakeRun(333, 1), fakeRun(334, 1) };
    var fake: FakeBackend = .{ .allocator = alloc, .runs = &runs, .history_bytes = fake_history, .outcomes = &.{
        .{ .run_id = 333, .results = error.ConnectionResetByPeer },
        .{ .run_id = 334, .results = fake_results },
    } };
    try testing.expectError(error.ConnectionResetByPeer, tick(&fake, &state));
    try testing.expectEqualSlices(i64, &.{ 333, 334 }, fake.downloads.items);
    try testing.expectEqual(@as(usize, 1), fake.commits);
    try testing.expectEqual(@as(usize, 1), fake.uploads);
    try testing.expect(mem.find(u8, fake.summarized.?, "\"run_id\": \"334\"") != null);
    // A transient error settles nothing: run 333 is tried again next tick.
    try testing.expect(state.checked_attempts == null);
    try testing.expect(state.publish_failing);
}

test "tick: a history entry that fails the dashboard rules stops the upload, not the summaries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = State{ .last_timestamp = "" };
    var fake: FakeBackend = .{ .allocator = alloc, .runs = &.{}, .history_bytes = fixture_baseline, .outcomes = &.{} };
    try testing.expectError(error.HistoryUnsafe, tick(&fake, &state));
    try testing.expectEqual(@as(usize, 0), fake.uploads);
    try testing.expectEqualStrings(fixture_baseline, fake.summarized.?);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);
}

test "record: a late run is inserted in time order and the other entries keep their bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const before =
        \\[
        \\  {
        \\    "timestamp": "2026-12-16T05:00:00.000Z",
        \\    "value": 0.1,
        \\    "run_id": "1"
        \\  },
        \\  {
        \\    "timestamp": "2026-12-18T05:00:00.000Z",
        \\    "value": 223.865,
        \\    "run_id": "3"
        \\  }
        \\]
        \\
    ;
    var history = try parseHistoryDocument(alloc, before);
    // Run 2 ran on the 17th but is recorded after run 3, by a retry.
    const late = try parseResultsForTest(alloc, "{\"timestamp\":\"2026-12-17T05:00:00Z\",\"run_id\":\"2\"}");
    try testing.expect(try recordRun(&history, late, "2"));
    try testing.expectEqualStrings(
        \\[
        \\  {
        \\    "timestamp": "2026-12-16T05:00:00.000Z",
        \\    "value": 0.1,
        \\    "run_id": "1"
        \\  },
        \\  {
        \\    "timestamp": "2026-12-17T05:00:00Z",
        \\    "run_id": "2"
        \\  },
        \\  {
        \\    "timestamp": "2026-12-18T05:00:00.000Z",
        \\    "value": 223.865,
        \\    "run_id": "3"
        \\  }
        \\]
        \\
    , try pythonJsonAlloc(alloc, .{ .array = history }));
    // Newest and equal timestamps still append: equals keep record order.
    const same = try parseResultsForTest(alloc, "{\"timestamp\":\"2026-12-18T05:00:00.000Z\",\"run_id\":\"4\"}");
    try testing.expect(try recordRun(&history, same, "4"));
    try testing.expectEqualStrings("4", history.items[3].object.get("run_id").?.string);
}

test "latestEntry is the newest timestamp, not the last element" {
    const entries = [_]HistoryEntry{
        .{ .timestamp = "2026-12-16T05:00:00.000Z", .commit = "a", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-18T05:00:00.000Z", .commit = "c", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-17T05:00:00.000Z", .commit = "b", .benchmarks = &.{} },
    };
    try testing.expectEqualStrings("c", latestEntry(&entries).commit);
    try testing.expectEqualStrings("a", latestEntry(entries[0..1]).commit);
    // Same second: the fraction orders after none; equals take the last.
    const close = [_]HistoryEntry{
        .{ .timestamp = "2026-12-18T05:00:00.500Z", .commit = "x", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-18T05:00:00Z", .commit = "y", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-18T05:00:00.500Z", .commit = "z", .benchmarks = &.{} },
    };
    try testing.expectEqualStrings("z", latestEntry(&close).commit);
    try testing.expectEqual(std.math.Order.gt, timestampOrder("2026-12-18T05:00:00.5Z", "2026-12-18T05:00:00Z"));
    try testing.expectEqual(std.math.Order.eq, timestampOrder("2026-12-18T05:00:00.50Z", "2026-12-18T05:00:00.5Z"));
    try testing.expectEqual(std.math.Order.lt, timestampOrder("2026-12-18T05:00:00.099Z", "2026-12-18T05:00:00.1Z"));
}

test "tick: a failed upload after a commit is retried next tick, the shas recorded only on success" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = State{ .last_timestamp = "" };
    const runs = [_]WorkflowRun{fakeRun(333, 1)};
    var fake: FakeBackend = .{ .allocator = alloc, .runs = &runs, .history_bytes = fake_history, .upload_error = error.UploadFailed, .outcomes = &.{
        .{ .run_id = 333, .results = fake_results },
    } };
    try testing.expectError(error.UploadFailed, tick(&fake, &state));
    try testing.expectEqual(@as(usize, 1), fake.commits);
    try testing.expectEqual(@as(usize, 1), fake.uploads);
    try testing.expect(state.dashboard_history_sha == null);
    try testing.expect(state.dashboard_index_sha == null);
    try testing.expect(state.publish_failing);

    fake.upload_error = null;
    try tick(&fake, &state);
    // Nothing new to commit; the upload of the committed history happens now.
    try testing.expectEqual(@as(usize, 1), fake.commits);
    try testing.expectEqual(@as(usize, 2), fake.uploads);
    try testing.expectEqualStrings("sha-1", state.dashboard_history_sha.?);
    try testing.expectEqualStrings("index-0", state.dashboard_index_sha.?);
    try testing.expect(!state.publish_failing);

    // Unchanged since: no upload.
    try tick(&fake, &state);
    try testing.expectEqual(@as(usize, 2), fake.uploads);
}

test "tick: a comparison that cannot be read fails the tick after everything else ran" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = State{ .last_timestamp = "" };
    const runs = [_]WorkflowRun{fakeRun(333, 1)};
    var fake: FakeBackend = .{ .allocator = alloc, .runs = &runs, .history_bytes = fake_history, .builds = null, .outcomes = &.{
        .{ .run_id = 333, .results = fake_results },
    } };
    try testing.expectError(error.BuildkiteHttpStatus, tick(&fake, &state));
    try testing.expectEqual(@as(usize, 1), fake.commits);
    try testing.expectEqual(@as(usize, 1), fake.uploads);
    try testing.expect(fake.summarized != null);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);

    // The next build that failed is posted, and its number kept.
    fake.builds = &.{.{ .number = 1, .state = "failed" }};
    try tick(&fake, &state);
    try testing.expectEqual(@as(i64, 1), state.last_comparison_build);
    try testing.expectEqual(@as(usize, 2), fake.notices.items.len);
}
