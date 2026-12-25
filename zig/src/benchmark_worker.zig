//! Runs on the PC (systemd user timer, every 15 minutes). The secrets that
//! write the results and the dashboard live here, not in CI. Each tick:
//!
//! 1. Comparisons. Records and posts each new build of the daily comparison of
//!    orchengine's `main` with a fixed reference commit
//!    (`benchmark_comparison.zig`).
//! 2. Dashboard. Uploads each file of `dashboard_files` that changed in
//!    `orchengine-benchmarks` to the report store, served at `dashboard_url`. The
//!    page renders the data as HTML, so data that breaks the injection rules of
//!    `validateTree` is not uploaded. `data/history.json` is the record of the
//!    GitHub benchmark that the comparison replaced; nothing adds to it.
//! 3. Missing result. Posts one message when the newest comparison is older than
//!    `missing_report_after_sec`.
//!
//! An error in one step does not stop the next. The first failure of an episode
//! is posted once to Zulip (`publishing_topic`), the tick exits non-zero, and the
//! next tick retries.
//!
//! State: see `State`. Fields of older versions are ignored.
//!
//! Config from environment: ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY,
//! GITHUB_TOKEN (contents of orchengine-benchmarks, read and write),
//! BUILDKITE_TOKEN (read_builds), and REPORT_STORE_URL, REPORT_STORE_KEY_ID,
//! REPORT_STORE_KEY_SECRET (not needed by --check-only)
//! Flags: --state FILE (default ~/.local/state/benchmark-worker/state.json),
//! --check-only (print, write nothing)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");
const comparison = @import("benchmark_comparison.zig");

const benchmarks_contents_url = "https://api.github.com/repos/thalamihq/orchengine-benchmarks/contents/";

/// Raw contents media type: returns the file bytes directly instead of the
/// base64 `content` field, which the contents API only supports up to 1 MB.
const history_accept = "application/vnd.github.raw+json";

/// Object media type: the file's metadata (its blob `sha`) for files up to
/// 100 MB; the default media type refuses files over 1 MB.
const object_accept = "application/vnd.github.object+json";

const github_json_accept = "application/vnd.github+json";

const dashboard_url = "https://reports.thalamihq.com/benchmarks/";

/// Report-store key prefix that `dashboard_url` serves.
const dashboard_key_prefix = "benchmarks/";

/// What the dashboard at `dashboard_url` is made of. The data goes first, so a new
/// page never reads data that is older than it needs. `name` is the field of
/// `State.uploaded`.
const dashboard_files = [_]struct { name: []const u8, path: []const u8, content_type: []const u8 }{
    .{ .name = "comparisons", .path = comparison.comparisons_path, .content_type = json_type },
    .{ .name = "history", .path = "data/history.json", .content_type = json_type },
    .{ .name = "index", .path = "index.html", .content_type = "text/html; charset=utf-8" },
};
const json_type = "application/json";

const results_string_len_max = 300;

const results_depth_max = 6;

/// Sent as the request's own User-Agent: added as an extra header it would
/// follow the client's default one.
const worker_user_agent = "benchmark-worker";

/// Zulip topic of failure notices.
const publishing_topic = "Benchmark publishing";

/// The comparison runs daily. 48 hours leave room for a late build and one repeat.
const missing_report_after_sec: i64 = 48 * 60 * 60;

const Config = struct {
    zulip: zulip.Config,
    github_token: []const u8,
    /// Buildkite API token with read_builds.
    buildkite_token: []const u8,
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

pub const State = struct {
    /// Timestamp of the newest comparison when a missing result was last posted.
    last_missing_report_for: ?[]const u8 = null,
    /// Blob shas last uploaded; null before the first upload.
    uploaded: struct {
        comparisons: ?[]const u8 = null,
        history: ?[]const u8 = null,
        index: ?[]const u8 = null,
    } = .{},
    /// Set when a failure was announced on Zulip, cleared by the next tick
    /// without one: one message per episode.
    publish_failing: bool = false,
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
    var state: State = try loadState(allocator, io, config.state_path) orelse .{};

    var backend: GithubBackend = .{ .allocator = allocator, .ctx = ctx, .zclient = zclient };
    try tick(&backend, &state);
}

/// `backend` does the I/O (`GithubBackend`; a fake in tests).
fn tick(backend: anytype, state: *State) !void {
    var failure: ?anyerror = null;
    comparison.publish(backend, state) catch |err| noteFailure(&failure, "publishing a comparison", err);
    uploadDashboard(backend, state) catch |err| noteFailure(&failure, "uploading the dashboard", err);
    reportMissing(backend, state) catch |err| noteFailure(&failure, "looking for a missing result", err);
    try announcePublishing(backend, state, failure);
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

/// Uploads the files whose blob is not the one last uploaded. A file that fails
/// does not keep back the others; the first error is returned.
fn uploadDashboard(backend: anytype, state: *State) !void {
    var first: ?anyerror = null;
    inline for (dashboard_files) |file| {
        uploadIfChanged(backend, state, file.path, file.content_type, &@field(state.uploaded, file.name)) catch |err| {
            std.log.warn("{s} was not uploaded: {t}", .{ file.path, err });
            if (first == null) first = err;
        };
    }
    if (first) |err| return err;
}

fn uploadIfChanged(backend: anytype, state: *const State, path: []const u8, content_type: []const u8, uploaded: *?[]const u8) !void {
    const sha: []const u8 = try backend.fetchSha(path);
    if (uploaded.*) |last| {
        if (mem.eql(u8, last, sha)) return;
    }
    // The sha was read first: a commit in between is uploaded again next tick.
    const bytes: []const u8 = try backend.fetchBytes(path);
    if (mem.eql(u8, content_type, json_type)) {
        const document = try parseHistoryDocument(backend.allocator, bytes);
        for (document.items, 0..) |entry, index| validateTree(backend.allocator, entry) catch |err| {
            std.log.warn("{s}: entry {d} is refused", .{ path, index });
            return err;
        };
    }
    try backend.upload(path, bytes, content_type);
    uploaded.* = sha;
    try backend.save(state.*);
}

fn reportMissing(backend: anytype, state: *State) !void {
    const document = try parseHistoryDocument(backend.allocator, try backend.fetchBytes(comparison.comparisons_path));
    const latest = document.getLastOrNull() orelse return;
    const timestamp = stringField(latest.object, "timestamp") orelse return error.InvalidHistory;
    if (!missingReportDue(timestamp, state.last_missing_report_for, backend.nowSec())) return;
    try backend.notify(comparison.topic, try backend.allocator.print(
        ":cross_mark: **No new benchmark comparison** since {s} · [builds]({s}) · [dashboard]({s})",
        .{ timestamp[0..10], comparison.pipeline_url, dashboard_url },
    ));
    state.last_missing_report_for = timestamp;
    try backend.save(state.*);
}

/// The real I/O of a tick: GitHub, Buildkite, the report store and Zulip. With
/// `--check-only` nothing is committed, uploaded, posted or saved.
const GithubBackend = struct {
    allocator: Allocator,
    ctx: Ctx,
    zclient: zulip.Client,

    pub fn listBuilds(self: *GithubBackend) ![]const comparison.Build {
        const authorization = try mem.concat(self.allocator, u8, &.{ "Bearer ", self.ctx.config.buildkite_token });
        const headers = [_]std.http.Header{.{ .name = "Authorization", .value = authorization }};
        const reply = try httpRequest(self.allocator, self.ctx.client, .GET, comparison.builds_url, &headers, null, 8 * 1024 * 1024);
        if (reply.status != 200) {
            std.log.warn("Buildkite answered HTTP {d}; 401 and 403 mean that BUILDKITE_TOKEN is wrong or lacks read_builds", .{reply.status});
            return error.BuildkiteHttpStatus;
        }
        return comparison.parseBuilds(self.allocator, reply.body);
    }

    pub fn fetchSha(self: *GithubBackend, path: []const u8) ![]const u8 {
        return fetchBlobSha(self.ctx, path);
    }

    pub fn fetchBytes(self: *GithubBackend, path: []const u8) ![]const u8 {
        return githubGet(self.allocator, self.ctx.client, self.ctx.config.github_token, try contentsUrl(self.allocator, path), history_accept);
    }

    pub fn commitComparisons(self: *GithubBackend, bytes: []const u8, sha: []const u8, number: i64) !void {
        if (self.ctx.config.check_only) {
            std.debug.print("would record comparison build {d} in {s}\n", .{ number, comparison.comparisons_path });
            return;
        }
        try commitFile(self.ctx, comparison.comparisons_path, try self.allocator.print("Record comparison build {d}", .{number}), bytes, sha);
        std.log.info("recorded comparison build {d}", .{number});
    }

    pub fn upload(self: *GithubBackend, path: []const u8, bytes: []const u8, content_type: []const u8) !void {
        if (self.ctx.config.check_only) {
            std.debug.print("would upload {s} to {s}\n", .{ path, dashboard_url });
            return;
        }
        try uploadObject(self.ctx, path, bytes, content_type);
        std.log.info("uploaded {s} to {s}", .{ path, dashboard_url });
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

    pub fn nowSec(self: *GithubBackend) i64 {
        return @divTrunc(std.Io.Clock.real.now(self.ctx.io).toMicroseconds(), 1_000_000);
    }
};

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
        .buildkite_token = env.get("BUILDKITE_TOKEN") orelse "",
        .state_path = try allocator.print("{s}/.local/state/benchmark-worker/state.json", .{home}),
    };
    // The template in the README has the name without a value.
    if (config.buildkite_token.len == 0) return error.MissingBuildkiteToken;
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

/// Due when the latest entry is older than `missing_report_after_sec`
/// and unreported. Malformed or future timestamps are never due.
fn missingReportDue(latest_timestamp: []const u8, reported_for: ?[]const u8, now_sec: i64) bool {
    if (reported_for) |reported| {
        if (mem.eql(u8, reported, latest_timestamp)) return false;
    }
    const latest_sec = parseTimestampSec(latest_timestamp) orelse return false;
    return now_sec - latest_sec > missing_report_after_sec;
}

/// Epoch seconds for ISO-8601 UTC timestamps: parses the
/// `YYYY-MM-DDTHH:MM:SS` prefix only; null if malformed/out of range.
pub fn parseTimestampSec(timestamp: []const u8) ?i64 {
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

/// The injection guard: the dashboard renders these values with innerHTML, so
/// anything outside these rules is refused, not cleaned. Nested at most
/// `results_depth_max` deep; every string, keys included, is at most
/// `results_string_len_max` printable ASCII characters with none of < > " ' ` & \.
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

fn contentsUrl(allocator: Allocator, path: []const u8) ![]const u8 {
    return mem.concat(allocator, u8, &.{ benchmarks_contents_url, path, "?ref=main" });
}

fn fetchBlobSha(ctx: Ctx, path: []const u8) ![]const u8 {
    const body = try githubGet(ctx.allocator, ctx.client, ctx.config.github_token, try contentsUrl(ctx.allocator, path), object_accept);
    const Meta = struct { sha: []const u8 };
    const meta = std.json.parseFromSliceLeaky(Meta, ctx.allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.GithubInvalidJson,
    };
    return meta.sha;
}

/// Commits `bytes` as the file `path` on top of its blob `sha`.
/// `error.HistoryConflict` when the file moved on meanwhile.
fn commitFile(ctx: Ctx, path: []const u8, message: []const u8, bytes: []const u8, sha: []const u8) !void {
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
    const reply = try httpRequest(allocator, ctx.client, .PUT, try mem.concat(allocator, u8, &.{ benchmarks_contents_url, path }), &headers, payload, 4 * 1024 * 1024);
    if (reply.status == 409 or reply.status == 422) return error.HistoryConflict;
    if (reply.status < 200 or reply.status >= 300) {
        std.log.warn("GitHub PUT failed with HTTP status {d}", .{reply.status});
        return error.GithubHttpStatus;
    }
}

/// Uploads `bytes` to `<store>/benchmarks/<name>` with curl, which signs the
/// request and reads the keys from the environment by name, so they are never
/// in an argument list. `--disable` first, so that no `.curlrc` applies.
fn uploadObject(ctx: Ctx, name: []const u8, bytes: []const u8, content_type: []const u8) !void {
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

const Reply = struct {
    status: u16,
    body: []const u8 = "",
};

/// One request. A redirect is not followed: it comes back as its status. A body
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
        // A redirect body is tiny; a broken one only costs the connection.
        _ = response.reader(&.{}).discardRemaining() catch |err|
            std.log.debug("discarding a redirect body failed: {t}", .{err});
        return .{ .status = status };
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

const testing = std.testing;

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

test "parseState accepts older files, ignoring what they no longer mean, and rejects corrupt ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const old = try parseState(alloc, "{\"last_timestamp\":\"2026-12-24T12:09:02.915Z\",\"last_failed_run_id\":49154435962,\"dashboard_index_sha\":\"i\",\"last_comparison_build\":7}");
    try testing.expectEqual(@as(i64, 7), old.value.last_comparison_build);
    // Uploaded once more, which does no harm.
    try testing.expect(old.value.uploaded.comparisons == null);
    for ([_][]const u8{ "{", "", "[]", "{\"last_comparison_build\":\"x\"}" }) |bytes|
        try testing.expectError(error.InvalidState, parseState(alloc, bytes));
}

test "state is saved whole and a corrupt file fails closed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});
    try testing.expect((try loadState(alloc, io, path)) == null);

    try saveState(alloc, io, path, .{ .last_missing_report_for = "t", .uploaded = .{ .comparisons = "c", .index = "i" }, .publish_failing = true, .last_comparison_build = 3 });
    const loaded = (try loadState(alloc, io, path)).?;
    try testing.expectEqualStrings("t", loaded.last_missing_report_for.?);
    try testing.expectEqualStrings("c", loaded.uploaded.comparisons.?);
    try testing.expect(loaded.uploaded.history == null);
    try testing.expect(loaded.publish_failing);
    try testing.expectEqual(@as(i64, 3), loaded.last_comparison_build);
    // The temp file was renamed into place, not left behind.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, try alloc.print("{s}.tmp", .{path}), .{}));

    // An error, never a silent reset to "new".
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"publish_failing\":" });
    try testing.expectError(error.InvalidState, loadState(alloc, io, path));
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

/// Makes the request under test and returns the body.
const MockCall = fn (Allocator, *std.http.Client, []const u8) anyerror![]const u8;

fn mockGithubGet(allocator: Allocator, client: *std.http.Client, url: []const u8) ![]const u8 {
    return githubGet(allocator, client, "mock-token-123", url, history_accept);
}

fn mockHttpRequest(allocator: Allocator, client: *std.http.Client, url: []const u8) ![]const u8 {
    const headers = [_]std.http.Header{.{ .name = "Authorization", .value = "Bearer mock-token-123" }};
    const reply = try httpRequest(allocator, client, .GET, url, &headers, null, 9);
    return allocator.print("{d} {s}", .{ reply.status, reply.body });
}

fn runAgainstMock(allocator: Allocator, response_template: []const u8, call: *const MockCall) !MockGithubOutcome {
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
    outcome.body = call(allocator, &client, url) catch |err| blk: {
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
    const outcome = try runAgainstMock(arena.allocator(), "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]", mockGithubGet);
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
    const outcome = try runAgainstMock(arena.allocator(), "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", mockGithubGet);
    try std.testing.expect(outcome.err.? == error.GithubHttpStatus);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    try std.testing.expect(mem.find(u8, outcome.request, "Authorization: Bearer mock-token-123") != null);
}

test "githubGet does not follow redirects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runAgainstMock(arena.allocator(), "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{port}/other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", mockGithubGet);
    // .not_allowed turns the redirect into an error before any replay;
    // the mock must have seen exactly one request (no second fetch
    // carrying the Authorization header to the redirect target).
    try std.testing.expect(outcome.err != null);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    try std.testing.expectEqual(@as(usize, 0), outcome.second_request_len);
}

test "httpRequest returns a redirect as its status and does not follow it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outcome = try runAgainstMock(arena.allocator(), "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{port}/other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", mockHttpRequest);
    try testing.expectEqualStrings("302 ", outcome.body.?);
    try testing.expectEqual(@as(usize, 1), outcome.count);
    try testing.expect(mem.find(u8, outcome.request, "Authorization: Bearer mock-token-123") != null);
    // One header with our name, not a second beside the client's own.
    try testing.expectEqual(@as(usize, 1), mem.count(u8, outcome.request, "ser-agent: ") + mem.count(u8, outcome.request, "ser-Agent: "));
    try testing.expect(mem.find(u8, outcome.request, ": " ++ worker_user_agent ++ "\r\n") != null);
}

test "httpRequest refuses a body over its limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const at_limit = try runAgainstMock(arena.allocator(), "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\n123456789", mockHttpRequest);
    try testing.expectEqualStrings("200 123456789", at_limit.body.?);
    const over = try runAgainstMock(arena.allocator(), "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n1234567890", mockHttpRequest);
    try testing.expectEqual(error.ResponseTooLarge, over.err.?);
}

test "--check-only commits, uploads, posts and saves nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});
    // It cannot allocate, so a request fails before it connects.
    var client: std.http.Client = .{ .allocator = testing.failing_allocator, .io = testing.io };
    const config: Config = .{ .zulip = .{ .server = "http://127.0.0.1:1", .email = "", .api_key = "" }, .github_token = "", .buildkite_token = "", .state_path = path, .check_only = true };
    var backend: GithubBackend = .{
        .allocator = alloc,
        .ctx = .{ .allocator = alloc, .io = testing.io, .client = &client, .config = config },
        .zclient = .{ .allocator = alloc, .http = &client, .config = config.zulip },
    };
    try backend.commitComparisons("[]", "sha", 1);
    try backend.upload("index.html", "<html>", "text/html");
    try backend.notify("topic", "text");
    try backend.save(.{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, path, .{}));
}

test "isIsoUtcTimestamp takes seconds with an optional fraction, in UTC" {
    for ([_][]const u8{ "2026-12-18", "2026-12-18T05:00:00", "2026-12-18T05:00:00+00:00", "2026-12-18 05:00:00Z", "2026-12-18T05:00:00.Z", "2026-12-18T05:00:00.0000000000Z", "2026-13-18T05:00:00Z" }) |text|
        try testing.expect(!isIsoUtcTimestamp(text));
    for ([_][]const u8{ "2026-12-18T05:00:00Z", "2026-12-18T05:00:00.123456789Z" }) |text|
        try testing.expect(isIsoUtcTimestamp(text));
}

fn checkTree(text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    return validateTree(arena.allocator(), try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}));
}

test "validateTree: every string, keys included, is short printable ASCII without HTML or quote characters" {
    for ([_][]const u8{ "<", ">", "\\\"", "'", "`", "&", "\\\\", "\\u00e9", "\\t", "\\u007f" }) |bad| {
        const value = try testing.allocator.print("{{\"a\":[\"x{s}y\"]}}", .{bad});
        defer testing.allocator.free(value);
        try testing.expectError(error.ResultsUnsafeString, checkTree(value));
        const key = try testing.allocator.print("[{{\"x{s}y\":1}}]", .{bad});
        defer testing.allocator.free(key);
        try testing.expectError(error.ResultsUnsafeString, checkTree(key));
    }
    const at_limit: [results_string_len_max]u8 = @splat('a');
    try checkTree("\"" ++ at_limit ++ "\"");
    try testing.expectError(error.ResultsUnsafeString, checkTree("\"" ++ at_limit ++ "a\""));
}

test "validateTree: nesting is at most 6 deep" {
    try checkTree("{\"x\":[[[[[]]]]]}");
    try testing.expectError(error.ResultsTooDeep, checkTree("{\"x\":[[[[[[]]]]]]}"));
    try testing.expectError(error.ResultsTooDeep, checkTree("{\"x\":{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{}}}}}}}"));
}

const fixture_baseline = @embedFile("testdata/benchmark-history/baseline.json");
const fixture_python_sample = @embedFile("testdata/benchmark-history/python-sample.json");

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
    for ([_][]const u8{ fixture_python_sample, fixture_baseline }) |bytes| {
        const document = try parseHistoryDocument(alloc, bytes);
        try testing.expectEqualStrings(bytes, try pythonJsonAlloc(alloc, .{ .array = document }));
    }
}

test "a history that is not an array of objects is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "{}", "[1]", "[null]", "{\"not\": \"an array\"}\n", "[" }) |bytes|
        try testing.expectError(error.InvalidHistory, parseHistoryDocument(arena.allocator(), bytes));
}

/// `tick` I/O without a network.
const FakeBackend = struct {
    allocator: Allocator,
    /// Null when Buildkite does not answer.
    builds: ?[]const comparison.Build = &.{},
    comparisons: []const u8 = "[]",
    history: []const u8 = "[]",
    /// Part of every sha, so a new value changes them all.
    version: u8 = 1,
    upload_error: ?anyerror = null,
    now_sec: i64 = 0,
    uploads: std.ArrayList([]const u8) = .empty,
    notices: std.ArrayList([]const u8) = .empty,

    pub fn listBuilds(self: *FakeBackend) ![]const comparison.Build {
        return self.builds orelse error.BuildkiteHttpStatus;
    }
    pub fn fetchSha(self: *FakeBackend, path: []const u8) ![]const u8 {
        return self.allocator.print("{s}-{d}", .{ path, self.version });
    }
    pub fn fetchBytes(self: *FakeBackend, path: []const u8) ![]const u8 {
        if (mem.eql(u8, path, comparison.comparisons_path)) return self.comparisons;
        return if (mem.eql(u8, path, "index.html")) "<html>" else self.history;
    }
    pub fn commitComparisons(_: *FakeBackend, _: []const u8, _: []const u8, _: i64) !void {}
    pub fn upload(self: *FakeBackend, path: []const u8, _: []const u8, _: []const u8) !void {
        if (self.upload_error) |err| return err;
        try self.uploads.append(self.allocator, path);
    }
    pub fn notify(self: *FakeBackend, _: []const u8, text: []const u8) !void {
        try self.notices.append(self.allocator, text);
    }
    pub fn save(_: *FakeBackend, _: State) !void {}
    pub fn nowSec(self: *FakeBackend) i64 {
        return self.now_sec;
    }
};

test "tick: each dashboard file is uploaded once per version, and again after a failed upload" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeBackend = .{ .allocator = arena.allocator(), .upload_error = error.UploadFailed };
    var state: State = .{};
    try testing.expectError(error.UploadFailed, tick(&fake, &state));
    fake.upload_error = null;
    try tick(&fake, &state);
    try tick(&fake, &state);
    try testing.expectEqual(dashboard_files.len, fake.uploads.items.len);
    for (dashboard_files, fake.uploads.items) |file, path| try testing.expectEqualStrings(file.path, path);
    fake.version = 2;
    try tick(&fake, &state);
    try testing.expectEqual(2 * dashboard_files.len, fake.uploads.items.len);
}

test "tick: data that could inject HTML is not uploaded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "comparisons", "history" }) |which| {
        var fake: FakeBackend = .{ .allocator = arena.allocator() };
        const bad = "[{\"timestamp\":\"2026-12-25T05:30:00Z\"},{\"cpu\":\"<script>\",\"timestamp\":\"2026-12-25T05:30:00Z\"}]";
        if (mem.eql(u8, which, "history")) fake.history = bad else fake.comparisons = bad;
        var state: State = .{};
        try testing.expectError(error.ResultsUnsafeString, tick(&fake, &state));
        // The other files are, so a repaired page is not kept back.
        try testing.expectEqual(dashboard_files.len - 1, fake.uploads.items.len);
        for (fake.uploads.items) |path| try testing.expect(mem.find(u8, path, which) == null);
    }
}

test "tick: a failure is announced once per episode and does not stop the other steps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeBackend = .{ .allocator = arena.allocator(), .builds = null };
    var state: State = .{};
    try testing.expectError(error.BuildkiteHttpStatus, tick(&fake, &state));
    try testing.expectError(error.BuildkiteHttpStatus, tick(&fake, &state));
    try testing.expectEqual(dashboard_files.len, fake.uploads.items.len);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);
    fake.builds = &.{};
    try tick(&fake, &state);
    fake.builds = null;
    try testing.expectError(error.BuildkiteHttpStatus, tick(&fake, &state));
    try testing.expectEqual(@as(usize, 2), fake.notices.items.len);
}

test "tick: a result that is two days late is posted once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fake: FakeBackend = .{ .allocator = arena.allocator(), .now_sec = 1796778608 + missing_report_after_sec + 1 };
    var state: State = .{};
    try tick(&fake, &state); // no comparison yet
    try testing.expectEqual(@as(usize, 0), fake.notices.items.len);
    fake.comparisons = "[{\"timestamp\":\"2026-12-09T01:10:08.070Z\"}]";
    try tick(&fake, &state);
    try tick(&fake, &state);
    try testing.expectEqual(@as(usize, 1), fake.notices.items.len);
    try testing.expectEqualStrings(":cross_mark: **No new benchmark comparison** since 2026-12-09 · [builds](https://buildkite.com/orchengine/orchengine-benchmark) · [dashboard](https://reports.thalamihq.com/benchmarks/)", fake.notices.items[0]);
}
