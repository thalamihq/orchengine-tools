//! The daily comparison of orchengine's `main` with a fixed reference commit.
//!
//! The Buildkite pipeline `orchengine-benchmark` measures both commits and keeps
//! the result as the build's meta-data `benchmark-comparison`. For each new
//! finished build, oldest first, `publish` records a valid result in
//! `data/comparisons.json` of `orchengine-benchmarks` and posts one message: the
//! benchmarks that are worse than their limit, or that there are none. A failed
//! build, and a result that breaks the rules of `readResult`, gets a message too.
//!
//! The cursor `State.last_comparison_build` moves after each message, so an error
//! leaves the build for the next tick. A build recorded before such an error is
//! not recorded twice. Then the file is uploaded for the dashboard if it differs
//! from the one last uploaded.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const worker = @import("benchmark_worker.zig");

pub const builds_url = "https://api.buildkite.com/v2/organizations/orchengine/pipelines/orchengine-benchmark/builds?branch=main&per_page=20";
pub const comparisons_path = "data/comparisons.json";
pub const topic = "Benchmark comparison";
const build_page_url = "https://buildkite.com/orchengine/orchengine-benchmark/builds/";
const result_key = "benchmark-comparison";
/// Benchmarks named in one message; the build page has all of them.
const listed_max = 20;

pub const Build = struct {
    number: i64,
    state: []const u8,
    commit: []const u8 = "",
    meta_data: std.json.Value = .null,
};

const Phase = enum { waiting, passed, failed, ignored };

/// A state this does not know counts as not finished: the build is looked at again.
fn phase(build: Build) Phase {
    const known = std.StaticStringMap(Phase).initComptime(.{
        .{ "passed", .passed },
        .{ "failed", .failed },
        .{ "canceled", .ignored },
        .{ "skipped", .ignored },
        .{ "not_run", .ignored },
    });
    return known.get(build.state) orelse .waiting;
}

pub fn parseBuilds(allocator: Allocator, body: []const u8) ![]const Build {
    return std.json.parseFromSliceLeaky([]const Build, allocator, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.BuildkiteInvalidJson,
    };
}

/// Handles the new builds, then uploads the record if it changed. Does nothing when
/// the backend has no access to Buildkite.
pub fn publish(backend: anytype, state: *worker.State) !void {
    const builds: []const Build = try backend.listBuilds() orelse return;
    try publishBuilds(backend, builds, state);
    const file: worker.Blob = try backend.fetchComparisons();
    if (state.dashboard_comparisons_sha) |uploaded| {
        if (mem.eql(u8, uploaded, file.sha)) return;
    }
    // The dashboard renders the entries as HTML.
    const document = try worker.parseHistoryDocument(backend.allocator, file.bytes);
    try worker.validateHistoryEntries(backend.allocator, document.items);
    try backend.uploadComparisons(file.bytes);
    state.dashboard_comparisons_sha = file.sha;
    try backend.save(state.*);
}

/// Handles the finished builds after the cursor. `builds` is newest first, as
/// Buildkite lists them. `backend` does the I/O.
fn publishBuilds(backend: anytype, builds: []const Build, state: *worker.State) !void {
    var index = builds.len;
    while (index > 0) {
        index -= 1;
        const build = builds[index];
        if (build.number <= state.last_comparison_build) continue;
        switch (phase(build)) {
            // Later builds wait for this one, because the cursor is one number.
            .waiting => return,
            .ignored => {},
            .failed => try backend.notify(topic, try formatFailure(backend.allocator, build, "the build failed")),
            .passed => try publishResult(backend, build),
        }
        state.last_comparison_build = build.number;
        try backend.save(state.*);
    }
}

fn publishResult(backend: anytype, build: Build) !void {
    const allocator = backend.allocator;
    const result = readResult(allocator, build) catch |err| {
        if (err == error.OutOfMemory) return err;
        std.log.warn("refusing the result of comparison build {d}: {t}", .{ build.number, err });
        return backend.notify(topic, try formatFailure(allocator, build, try allocator.print("its result was refused: `{t}`", .{err})));
    };
    const file: worker.Blob = try backend.fetchComparisons();
    var document = try worker.parseHistoryDocument(allocator, file.bytes);
    if (!isRecorded(document.items, build.number)) {
        try document.append(try withBuild(allocator, result, build.number));
        try backend.commitComparisons(try worker.pythonJsonAlloc(allocator, .{ .array = document }), file.sha, build.number);
    }
    try backend.notify(topic, try formatResult(allocator, result, build));
}

/// The build's result, checked: strings and depth as in `worker.validateTree`,
/// the commit is the build's, and each benchmark has what the message and the
/// dashboard read.
/// Numbers keep their text.
fn readResult(allocator: Allocator, build: Build) !std.json.ObjectMap {
    if (build.meta_data != .object) return error.ResultMissing;
    const text = worker.stringField(build.meta_data.object, result_key) orelse return error.ResultMissing;
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.ResultInvalidJson,
    };
    if (value != .object) return error.ResultNotObject;
    try worker.validateTree(allocator, value);
    const commit = worker.stringField(value.object, "commit") orelse return error.ResultBadCommit;
    if (!isCommit(commit) or !mem.eql(u8, commit, build.commit)) return error.ResultBadCommit;
    if (!isCommit(worker.stringField(value.object, "reference") orelse "")) return error.ResultBadCommit;
    const timestamp = worker.stringField(value.object, "timestamp") orelse return error.ResultBadTimestamp;
    if (!worker.isIsoUtcTimestamp(timestamp)) return error.ResultBadTimestamp;
    const benchmarks = value.object.get("benchmarks") orelse return error.ResultBadBenchmarks;
    if (benchmarks != .array or benchmarks.array.items.len == 0) return error.ResultBadBenchmarks;
    for (benchmarks.array.items) |item| {
        if (item != .object) return error.ResultBadBenchmarks;
        for ([_][]const u8{ "name", "unit" }) |field| {
            if (worker.stringField(item.object, field) == null) return error.ResultBadBenchmarks;
        }
        for ([_][]const u8{ "reference", "value", "change_pct" }) |field| {
            if (!worker.isFiniteNumber(item.object.get(field) orelse .null)) return error.ResultBadBenchmarks;
        }
        const worse = item.object.get("worse") orelse return error.ResultBadBenchmarks;
        if (worse != .bool) return error.ResultBadBenchmarks;
        // Only a benchmark without a limit has null here, and it is never worse.
        if (worse.bool and !worker.isFiniteNumber(item.object.get("limit_pct") orelse .null)) return error.ResultBadBenchmarks;
    }
    return value.object;
}

fn isCommit(text: []const u8) bool {
    if (text.len != 40) return false;
    for (text) |char| {
        if (!std.ascii.isDigit(char) and (char < 'a' or char > 'f')) return false;
    }
    return true;
}

fn isRecorded(entries: []const std.json.Value, number: i64) bool {
    for (entries) |entry| {
        const recorded = entry.object.get("build") orelse continue;
        if (recorded != .number_string) continue;
        const value = std.fmt.parseInt(i64, recorded.number_string, 10) catch continue;
        if (value == number) return true;
    }
    return false;
}

fn withBuild(allocator: Allocator, result: std.json.ObjectMap, number: i64) !std.json.Value {
    var entry = try result.clone(allocator);
    try entry.put(allocator, "build", .{ .integer = number });
    return .{ .object = entry };
}

fn formatResult(allocator: Allocator, result: std.json.ObjectMap, build: Build) ![]const u8 {
    const benchmarks = result.get("benchmarks").?.array.items;
    var worse_count: usize = 0;
    var list: std.Io.Writer.Allocating = .init(allocator);
    for (benchmarks) |item| {
        if (!item.object.get("worse").?.bool) continue;
        worse_count += 1;
        if (worse_count > listed_max) continue;
        const change = item.object.get("change_pct").?.number_string;
        try list.writer.print("\n- `{s}` {s}{s}% (limit {s}%)", .{
            worker.stringField(item.object, "name").?,
            if (mem.startsWith(u8, change, "-")) "" else "+",
            change,
            item.object.get("limit_pct").?.number_string,
        });
    }
    if (worse_count > listed_max) try list.writer.print("\n- and {d} more", .{worse_count - listed_max});
    const verdict = if (worse_count == 0)
        ":check: **No benchmark is worse than its limit**"
    else
        try allocator.print(":warning: **{d} of {d} benchmarks are worse than their limit**", .{ worse_count, benchmarks.len });
    return allocator.print("{s} · `{s}` against the reference `{s}` · [build {d}]({s}{d}){s}", .{
        verdict,
        worker.stringField(result, "commit").?[0..8],
        worker.stringField(result, "reference").?[0..8],
        build.number,
        build_page_url,
        build.number,
        list.written(),
    });
}

fn formatFailure(allocator: Allocator, build: Build, reason: []const u8) ![]const u8 {
    return allocator.print(":cross_mark: **No benchmark comparison** · {s} · [build {d}]({s}{d})", .{ reason, build.number, build_page_url, build.number });
}

const testing = std.testing;

const test_commit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const test_reference = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

/// Buildkite and GitHub in memory. An error in `notify_error` is given once.
const FakeBackend = struct {
    allocator: Allocator,
    builds: ?[]const Build,
    comparisons: []const u8 = "[]\n",
    uploaded: std.ArrayList([]const u8) = .empty,
    commits: usize = 0,
    messages: std.ArrayList([]const u8) = .empty,
    saves: usize = 0,
    notify_error: ?anyerror = null,

    fn listBuilds(self: *FakeBackend) !?[]const Build {
        return self.builds;
    }
    fn fetchComparisons(self: *FakeBackend) !worker.Blob {
        return .{ .sha = try self.allocator.print("sha-{d}", .{self.commits}), .bytes = self.comparisons };
    }
    fn commitComparisons(self: *FakeBackend, bytes: []const u8, sha: []const u8, number: i64) !void {
        _ = .{ sha, number };
        self.comparisons = bytes;
        self.commits += 1;
    }
    fn uploadComparisons(self: *FakeBackend, bytes: []const u8) !void {
        try self.uploaded.append(self.allocator, bytes);
    }
    fn notify(self: *FakeBackend, to: []const u8, text: []const u8) !void {
        try testing.expectEqualStrings(topic, to);
        if (self.notify_error) |err| {
            self.notify_error = null;
            return err;
        }
        try self.messages.append(self.allocator, text);
    }
    fn save(self: *FakeBackend, state: worker.State) !void {
        _ = state;
        self.saves += 1;
    }
};

fn testBuild(allocator: Allocator, number: i64, build_state: []const u8, benchmarks: []const u8) !Build {
    var meta: std.json.ObjectMap = .empty;
    try meta.put(allocator, result_key, .{ .string = try allocator.print(
        "{{\"timestamp\":\"2026-12-25T05:30:00.000Z\",\"reference\":\"{s}\",\"commit\":\"{s}\",\"cpu\":\"AMD EPYC\",\"benchmarks\":{s},\"unmatched\":[]}}",
        .{ test_reference, test_commit, benchmarks },
    ) });
    return .{ .number = number, .state = build_state, .commit = test_commit, .meta_data = .{ .object = meta } };
}

const good_benchmarks = "[{\"name\":\"core_instructions\",\"unit\":\"instructions\",\"reference\":100,\"value\":100.04,\"change_pct\":0.04,\"limit_pct\":0.1,\"worse\":false}]";
const worse_benchmarks =
    "[{\"name\":\"core_instructions\",\"unit\":\"u\",\"reference\":1,\"value\":1,\"change_pct\":3.2,\"limit_pct\":0.1,\"worse\":true}," ++
    "{\"name\":\"sqlite_run_p99_ms\",\"unit\":\"u\",\"reference\":1,\"value\":1,\"change_pct\":40,\"limit_pct\":null,\"worse\":false}," ++
    "{\"name\":\"sqlite_highest_rate\",\"unit\":\"u\",\"reference\":1,\"value\":1,\"change_pct\":-7.5,\"limit_pct\":5,\"worse\":true}]";

test "each finished build is recorded and posted once, oldest first, up to one that still runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var builds = [_]Build{
        try testBuild(alloc, 6, "passed", good_benchmarks),
        .{ .number = 5, .state = "running" },
        .{ .number = 4, .state = "failed" },
        .{ .number = 3, .state = "canceled" },
        try testBuild(alloc, 2, "passed", worse_benchmarks),
        try testBuild(alloc, 1, "passed", good_benchmarks),
    };
    var fake: FakeBackend = .{ .allocator = alloc, .builds = &builds };
    var state: worker.State = .{ .last_timestamp = "" };
    try publish(&fake, &state);
    try testing.expectEqual(@as(i64, 4), state.last_comparison_build);
    try testing.expectEqual(@as(usize, 2), fake.commits);
    try testing.expectEqual(@as(usize, 3), fake.messages.items.len);
    try testing.expectEqualStrings(":check: **No benchmark is worse than its limit** · `bbbbbbbb` against the reference `aaaaaaaa` · [build 1](https://buildkite.com/orchengine/orchengine-benchmark/builds/1)", fake.messages.items[0]);
    try testing.expectEqualStrings(
        ":warning: **2 of 3 benchmarks are worse than their limit** · `bbbbbbbb` against the reference `aaaaaaaa` · [build 2](https://buildkite.com/orchengine/orchengine-benchmark/builds/2)" ++
            "\n- `core_instructions` +3.2% (limit 0.1%)\n- `sqlite_highest_rate` -7.5% (limit 5%)",
        fake.messages.items[1],
    );
    try testing.expect(mem.find(u8, fake.messages.items[2], "the build failed · [build 4]") != null);

    try publish(&fake, &state);
    try testing.expectEqual(@as(usize, 3), fake.messages.items.len);

    builds[1].state = "canceled";
    try publish(&fake, &state);
    try testing.expectEqual(@as(i64, 6), state.last_comparison_build);
    const entries = try worker.parseHistoryDocument(alloc, fake.comparisons);
    try testing.expectEqual(@as(usize, 3), entries.items.len);
    // The numbers keep the text the build wrote.
    try testing.expect(mem.find(u8, fake.comparisons, "\"value\": 100.04,") != null);
}

test "a message that fails is posted by the next tick, without a second record" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const builds = [_]Build{try testBuild(alloc, 1, "passed", good_benchmarks)};
    var fake: FakeBackend = .{ .allocator = alloc, .builds = &builds, .notify_error = error.ZulipDown };
    var state: worker.State = .{ .last_timestamp = "" };
    try testing.expectError(error.ZulipDown, publish(&fake, &state));
    try testing.expectEqual(@as(i64, 0), state.last_comparison_build);
    try publish(&fake, &state);
    try testing.expectEqual(@as(usize, 1), fake.commits);
    try testing.expectEqual(@as(usize, 1), fake.messages.items.len);
}

test "a result that breaks a rule is refused with a message and not recorded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var other_commit = try testBuild(alloc, 1, "passed", good_benchmarks);
    other_commit.commit = test_reference;
    const cases = [_]struct { build: Build, reason: []const u8 }{
        .{ .build = other_commit, .reason = "ResultBadCommit" },
        .{ .build = .{ .number = 1, .state = "passed", .commit = test_commit }, .reason = "ResultMissing" },
        .{ .build = try testBuild(alloc, 1, "passed", "[]"), .reason = "ResultBadBenchmarks" },
        .{ .build = try testBuild(alloc, 1, "passed", "[{\"name\":\"a\",\"unit\":\"u\",\"reference\":1,\"value\":1,\"change_pct\":1,\"limit_pct\":null,\"worse\":true}]"), .reason = "ResultBadBenchmarks" },
        .{ .build = try testBuild(alloc, 1, "passed", "[{\"name\":\"a\",\"unit\":\"u\",\"value\":1,\"change_pct\":1,\"limit_pct\":1,\"worse\":false}]"), .reason = "ResultBadBenchmarks" },
        .{ .build = try testBuild(alloc, 1, "passed", "[{\"name\":\"`[x](y)\",\"change_pct\":1,\"limit_pct\":1,\"worse\":true}]"), .reason = "ResultsUnsafeString" },
        .{ .build = try testBuild(alloc, 1, "passed", "[{"), .reason = "ResultInvalidJson" },
    };
    for (cases) |case| {
        var fake: FakeBackend = .{ .allocator = alloc, .builds = &.{case.build} };
        var state: worker.State = .{ .last_timestamp = "" };
        try publish(&fake, &state);
        try testing.expectEqual(@as(usize, 0), fake.commits);
        try testing.expectEqual(@as(i64, 1), state.last_comparison_build);
        try testing.expect(mem.find(u8, fake.messages.items[0], case.reason) != null);
    }
}

test "the record is uploaded when it changed, and only when it is safe to show" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const builds = [_]Build{try testBuild(alloc, 1, "passed", good_benchmarks)};
    var fake: FakeBackend = .{ .allocator = alloc, .builds = null };
    var state: worker.State = .{ .last_timestamp = "" };
    try publish(&fake, &state); // without Buildkite
    try testing.expectEqual(@as(usize, 0), fake.uploaded.items.len);
    fake.builds = &builds;
    try publish(&fake, &state);
    try publish(&fake, &state);
    try testing.expectEqual(@as(usize, 1), fake.uploaded.items.len);
    try testing.expectEqualStrings(fake.comparisons, fake.uploaded.items[0]);

    fake.comparisons = "[{\"name\":\"<b>\"}]";
    fake.commits += 1;
    try testing.expectError(error.HistoryUnsafe, publish(&fake, &state));
    try testing.expectEqual(@as(usize, 1), fake.uploaded.items.len);
}

test "parseBuilds reads Buildkite's build list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const builds = try parseBuilds(arena.allocator(),
        \\[{"id":"x","number":7,"state":"passed","commit":"abc","meta_data":{"benchmark-comparison":"{}"},"jobs":[]}]
    );
    try testing.expectEqual(@as(i64, 7), builds[0].number);
    try testing.expectEqualStrings("{}", worker.stringField(builds[0].meta_data.object, result_key).?);
    try testing.expectError(error.BuildkiteInvalidJson, parseBuilds(arena.allocator(), "{\"message\":\"No\"}"));
}
