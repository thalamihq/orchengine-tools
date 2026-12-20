//! Benchmark worker (Pickle · Benchmark Intern): posts nightly benchmark
//! summaries to the `#benchmarks` Zulip stream.
//!
//! Runs on the PC (systemd user timer), polls `orchengine-benchmarks`
//! `data/history.json` via the GitHub contents API, and posts each new
//! entry as the first message of its own per-run topic (`formatTopic`).
//!
//! State (`{"last_timestamp", "last_missing_report_for", "last_failed_run_id"}`;
//! the markers are null until checkpointed, and legacy files without them
//! parse as null):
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
//!   * Rollback: pre-change binaries reject the extra field
//!     (`InvalidState` every tick) until it is stripped by hand.
//!
//! State writes are atomic (tmp file + rename) under an exclusive
//! `<state>.lock`; a tick that cannot take the lock skips. Posting is
//! at-least-once: death between Zulip accepting a message and the
//! checkpoint rename reposts that one entry next run — the webhook
//! offers no server-side idempotency key, so checkpointing immediately
//! after each post bounds the window to one entry.
//!
//! Config (env): GITHUB_TOKEN, ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//! Flags: --state FILE, --check-only

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");

const history_url = "https://api.github.com/repos/thalamihq/orchengine-benchmarks/contents/data/history.json";
/// Raw contents media type: returns the file bytes directly instead of the
/// base64 `content` field, which the contents API only supports up to 1 MB.
const history_accept = "application/vnd.github.raw+json";
const workflow_runs_api_url = "https://api.github.com/repos/thalamihq/orchengine/actions/workflows/benchmark.yml/runs?branch=main&per_page=20";
const github_json_accept = "application/vnd.github+json";
const dashboard_url = "https://orchengine-benchmarks.pages.dev/";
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
    state_path: []const u8,
    check_only: bool = false,
};

const Bench = struct {
    name: []const u8,
    unit: []const u8,
    value: f64,
};

const HistoryEntry = struct {
    timestamp: []const u8,
    commit: []const u8,
    runner: []const u8,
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
    html_url: []const u8 = "",
};

const WorkflowRunsResponse = struct {
    workflow_runs: []const WorkflowRun = &.{},
};

const State = struct {
    last_timestamp: []const u8,
    /// Latest entry a missing-benchmark report was already posted for
    /// (null in legacy state files).
    last_missing_report_for: ?[]const u8 = null,
    /// Newest failed workflow run id already reported (null in legacy
    /// state files).
    last_failed_run_id: ?i64 = null,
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

    const entries = try fetchHistory(allocator, &client, config.github_token);
    const latest = entries[entries.len - 1];
    std.log.info("latest entry: {s} commit={s} runner={s} benchmarks={d}", .{ latest.timestamp, latest.commit, latest.runner, latest.benchmarks.len });

    // A corrupt state file is a hard error here, before anything is
    // posted, so the cursor is never silently reset and overwritten.
    const loaded_state = try loadState(allocator, io, config.state_path);
    var current_state = State{
        .last_timestamp = latest.timestamp,
        .last_missing_report_for = if (loaded_state) |s| s.last_missing_report_for else null,
        .last_failed_run_id = if (loaded_state) |s| s.last_failed_run_id else null,
    };
    var needs_bootstrap = true;
    if (loaded_state) |loaded| {
        if (loaded.last_timestamp.len != 0) {
            needs_bootstrap = false;
            current_state.last_timestamp = loaded.last_timestamp;
        }
    }

    if (needs_bootstrap) {
        std.log.info("no state cursor; bootstrapping at latest entry {s} without posting the retained backlog", .{latest.timestamp});
        if (!config.check_only) {
            try saveState(allocator, io, config.state_path, current_state);
        }
    }

    const pending = pendingEntries(entries, current_state.last_timestamp);
    if (pending.len == 0) {
        std.log.info("no new benchmark entry (last={s})", .{current_state.last_timestamp});
    } else if (config.check_only) {
        for (pending) |entry| {
            const topic = try formatTopic(allocator, entry);
            const text = try formatSummary(allocator, entry);
            std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
        }
        current_state.last_timestamp = latest.timestamp;
    } else {
        // Checkpoint after each post; a failure stops the loop and the next
        // run resumes after the last checkpoint. See header.
        for (pending) |entry| {
            const topic = try formatTopic(allocator, entry);
            const text = try formatSummary(allocator, entry);
            try zclient.slackIncoming("benchmarks", topic, text);
            std.log.info("posted benchmark summary for {s} to topic {s}", .{ entry.timestamp, topic });
            current_state.last_timestamp = entry.timestamp;
            try saveState(allocator, io, config.state_path, current_state);
        }
    }

    const workflow_runs = try fetchWorkflowRuns(allocator, &client, config.github_token);
    try reportFailedRuns(allocator, io, zclient, config, workflow_runs, latest.timestamp, &current_state);

    // Report if publishing has been silent past the stale threshold.
    try reportMissingBenchmark(allocator, io, zclient, config, latest, &current_state);
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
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
        .extra_headers = &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Accept", .value = accept },
            .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
            .{ .name = "User-Agent", .value = "benchmark-worker" },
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

fn fetchHistory(allocator: Allocator, client: *std.http.Client, token: []const u8) ![]HistoryEntry {
    const body = try githubGet(allocator, client, token, history_url, history_accept);
    return parseHistory(allocator, body);
}

fn parseHistory(allocator: Allocator, body: []const u8) ![]HistoryEntry {
    // Tolerate fields added by newer publishers (e.g. run_id) instead of
    // failing closed on the whole history.
    const entries = std.json.parseFromSlice([]HistoryEntry, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.GithubInvalidJson;
    if (entries.value.len == 0) return error.EmptyHistory;
    return entries.value;
}

/// Entries after `cursor`, in history order (history is chronological).
/// A cursor that aged out of retained history still selects by
/// timestamp; a cursor newer than every entry selects nothing.
fn pendingEntries(entries: []const HistoryEntry, cursor: []const u8) []const HistoryEntry {
    var start: usize = 0;
    for (entries, 0..) |entry, index| {
        if (mem.order(u8, entry.timestamp, cursor) != .gt) start = index + 1;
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
    // Insertion sort ascending by run id so multiple failures replay in order.
    var i: usize = 1;
    while (i < selected.items.len) : (i += 1) {
        var j = i;
        while (j > 0 and selected.items[j - 1].id > selected.items[j].id) : (j -= 1) {
            const tmp = selected.items[j - 1];
            selected.items[j - 1] = selected.items[j];
            selected.items[j] = tmp;
        }
    }
    return selected.toOwnedSlice(allocator);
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
    const expected = "**Nightly benchmark** · 2026-12-08 · `078255d5` · [dashboard](https://orchengine-benchmarks.pages.dev/2026-12-08)";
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
    try std.testing.expectEqualStrings("**Nightly benchmark missing** · no new run published since 2026-12-09 · latest entry `96b1035e` (2 days ago) · [dashboard](https://orchengine-benchmarks.pages.dev/2026-12-09) · [workflow runs](https://github.com/thalamihq/orchengine/actions/workflows/benchmark.yml)", text);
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

    // The on-disk shape is the cursor plus the missing-report and
    // failed-run markers (null until checkpointed).
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024));
    try std.testing.expectEqualStrings("{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\",\"last_missing_report_for\":null,\"last_failed_run_id\":null}", raw);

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
    writer2.interface.writeAll(mock.response) catch return;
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
