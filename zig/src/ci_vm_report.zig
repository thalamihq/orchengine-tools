//! The summary `ci-run vm` prints and stores: per-check results and host phases.

const std = @import("std");
const mem = std.mem;
const proto = @import("ci_vm_protocol.zig");
const session = @import("ci_vm_session.zig");

pub const Outcome = enum { passed, failed, infrastructure };

pub const exit_passed: u8 = 0;
pub const exit_failed: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_infrastructure: u8 = 75;

pub const Report = struct {
    commit: []const u8,
    tier: []const u8,
    lane: []const u8,
    cold: bool,
    image_digest: []const u8,
    outcome: Outcome,
    /// For an infrastructure failure: what happened and the details.
    infra_kind: []const u8 = "",
    infra_detail: []const u8 = "",
    cache_promoted: bool = false,
    /// Why the cache lane is as it is, when that is worth saying.
    cache_detail: []const u8 = "",
    /// Writes to the log file that failed; when above 0 the log is incomplete.
    log_write_errors: u64 = 0,
    checks: []const proto.CheckResult,
    prepare_ms: u64,
    boot_ms: u64,
    run_ms: u64,
    shutdown_ms: u64,
    total_ms: u64,

    pub fn exitCode(self: Report) u8 {
        return switch (self.outcome) {
            .passed => exit_passed,
            .failed => exit_failed,
            .infrastructure => exit_infrastructure,
        };
    }
};

/// A VM that ended abnormally is an infrastructure failure whatever the checks
/// had reported so far; only a run that reached `done` can pass or fail.
pub fn classify(kind: session.Kind, protocol: *const proto.Protocol) Outcome {
    if (kind != .finished) return .infrastructure;
    return if (protocol.passed) .passed else .failed;
}

/// Failure kinds of runs that were refused before any VM started. A scheduler
/// that retries infrastructure failures should not retry these: the same
/// commit and image will be refused again.
pub const kind_refused_commit = "refused commit";
pub const kind_tools_mismatch = "tools ref mismatch";

pub fn kindName(kind: session.Kind) []const u8 {
    return switch (kind) {
        .finished => "",
        .hung => "hang",
        .interrupted => "interrupted",
        .crashed => "crash",
        .violation => "protocol violation",
        .guest_error => "guest agent error",
        .low_disk => "low disk space",
        .spawn_failed => "cannot start VM",
    };
}

fn statusText(s: proto.Status) []const u8 {
    return switch (s) {
        .pending, .running => "not finished",
        .passed => "passed",
        .failed => "failed",
        .timed_out => "timed out",
        .skipped => "skipped",
    };
}

pub fn writeDuration(w: *std.Io.Writer, ms: u64) !void {
    if (ms < 1000) return w.print("{d}ms", .{ms});
    const total_s = ms / 1000;
    if (total_s < 60) return w.print("{d}.{d}s", .{ total_s, (ms % 1000) / 100 });
    if (total_s < 3600) return w.print("{d}m{d:0>2}s", .{ total_s / 60, total_s % 60 });
    return w.print("{d}h{d:0>2}m{d:0>2}s", .{ total_s / 3600, (total_s / 60) % 60, total_s % 60 });
}

fn writeMemory(w: *std.Io.Writer, kb: u64) !void {
    if (kb == 0) return w.writeAll("-");
    if (kb < 1024) return w.print("{d} KiB", .{kb});
    return w.print("{d} MiB", .{kb / 1024});
}

fn pad(w: *std.Io.Writer, used: usize, width: usize) !void {
    var i = used;
    while (i < width) : (i += 1) try w.writeByte(' ');
    try w.writeByte(' ');
}

fn cell(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    try w.writeAll(text);
    try pad(w, text.len, width);
}

pub fn writeTable(w: *std.Io.Writer, r: Report) !void {
    var name_w: usize = "check".len;
    for (r.checks) |c| name_w = @max(name_w, c.name.len);
    name_w = @max(name_w, "shutdown".len);

    try cell(w, "check", name_w);
    try cell(w, "result", 12);
    try cell(w, "time", 9);
    try w.writeAll("peak memory\n");
    for (r.checks) |c| {
        try cell(w, c.name, name_w);
        try cell(w, statusText(c.status), 12);
        var buf: [32]u8 = undefined;
        var tw = std.Io.Writer.fixed(&buf);
        const ran = c.status == .passed or c.status == .failed or c.status == .timed_out;
        if (ran) try writeDuration(&tw, c.duration_ms) else try tw.writeAll("-");
        try cell(w, tw.buffered(), 9);
        if (ran) try writeMemory(w, c.max_rss_kb) else try w.writeAll("-");
        try w.writeByte('\n');
    }

    try w.writeByte('\n');
    const phases = [_]struct { name: []const u8, ms: u64 }{
        .{ .name = "prepare", .ms = r.prepare_ms },
        .{ .name = "boot", .ms = r.boot_ms },
        .{ .name = "checks", .ms = r.run_ms },
        .{ .name = "shutdown", .ms = r.shutdown_ms },
        .{ .name = "total", .ms = r.total_ms },
    };
    for (phases) |p| {
        try cell(w, p.name, name_w);
        try writeDuration(w, p.ms);
        try w.writeByte('\n');
    }
    try w.writeByte('\n');
    switch (r.outcome) {
        .passed => try w.writeAll("result: passed\n"),
        .failed => try w.writeAll("result: a check failed\n"),
        .infrastructure => {
            try w.print("result: infrastructure failure ({s}): {s}\n", .{ r.infra_kind, r.infra_detail });
        },
    }
    if (r.cache_promoted) {
        try w.print("cache lane {s}: updated{s}{s}\n", .{ r.lane, if (r.cache_detail.len > 0) " - " else "", r.cache_detail });
    } else {
        const why = if (r.cache_detail.len > 0) r.cache_detail else "the VM did not shut down cleanly";
        try w.print("cache lane {s}: unchanged ({s})\n", .{ r.lane, why });
    }
}

pub fn writeJson(w: *std.Io.Writer, r: Report) !void {
    const Check = struct {
        name: []const u8,
        result: []const u8,
        exit_code: i32,
        duration_ms: u64,
        max_rss_kb: u64,
    };
    var out: std.ArrayList(Check) = .empty;
    var arena_buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    for (r.checks) |c| {
        try out.append(fba.allocator(), .{
            .name = c.name,
            .result = statusText(c.status),
            .exit_code = c.exit_code,
            .duration_ms = c.duration_ms,
            .max_rss_kb = c.max_rss_kb,
        });
    }
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try s.write(.{
        .version = 1,
        .commit = r.commit,
        .tier = r.tier,
        .cache_lane = r.lane,
        .cold = r.cold,
        .image_digest = r.image_digest,
        .outcome = @tagName(r.outcome),
        .exit_code = r.exitCode(),
        .infrastructure_failure = r.infra_kind,
        .infrastructure_detail = r.infra_detail,
        .cache_updated = r.cache_promoted,
        .cache_detail = r.cache_detail,
        .log_write_errors = r.log_write_errors,
        .phases_ms = .{
            .prepare = r.prepare_ms,
            .boot = r.boot_ms,
            .checks = r.run_ms,
            .shutdown = r.shutdown_ms,
            .total = r.total_ms,
        },
        .checks = out.items,
    });
    try w.writeByte('\n');
}

// ---- tests -------------------------------------------------------------

fn sample(outcome: Outcome) Report {
    const checks = [_]proto.CheckResult{
        .{ .name = "orche-check", .status = .passed, .duration_ms = 12_345, .max_rss_kb = 524_288 },
        .{ .name = "zig-test", .status = .failed, .exit_code = 1, .duration_ms = 125_000, .max_rss_kb = 800 },
        .{ .name = "ui", .status = .skipped },
    };
    return .{
        .commit = "0123456789abcdef0123456789abcdef01234567",
        .tier = "push",
        .lane = "default",
        .cold = false,
        .image_digest = "sha256:abc",
        .outcome = outcome,
        .infra_kind = if (outcome == .infrastructure) "hang" else "",
        .infra_detail = if (outcome == .infrastructure) "no progress" else "",
        .cache_promoted = outcome != .infrastructure,
        .checks = &checks,
        .prepare_ms = 4_000,
        .boot_ms = 2_500,
        .run_ms = 140_000,
        .shutdown_ms = 900,
        .total_ms = 147_400,
    };
}

test "durations read naturally" {
    var buf: [32]u8 = undefined;
    const cases = [_]struct { ms: u64, text: []const u8 }{
        .{ .ms = 850, .text = "850ms" },
        .{ .ms = 12_345, .text = "12.3s" },
        .{ .ms = 125_000, .text = "2m05s" },
        .{ .ms = 3_725_000, .text = "1h02m05s" },
    };
    for (cases) |c| {
        var w = std.Io.Writer.fixed(&buf);
        try writeDuration(&w, c.ms);
        try std.testing.expectEqualStrings(c.text, w.buffered());
    }
}

test "the table lists checks, phases and the result" {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeTable(&w, sample(.failed));
    const text = w.buffered();
    try std.testing.expect(mem.find(u8, text, "orche-check") != null);
    try std.testing.expect(mem.find(u8, text, "12.3s") != null);
    try std.testing.expect(mem.find(u8, text, "512 MiB") != null);
    try std.testing.expect(mem.find(u8, text, "skipped") != null);
    try std.testing.expect(mem.find(u8, text, "prepare") != null);
    try std.testing.expect(mem.find(u8, text, "2m27s") != null);
    try std.testing.expect(mem.find(u8, text, "result: a check failed") != null);
    try std.testing.expect(mem.find(u8, text, "cache lane default: updated") != null);
}

test "a refused run says why in the table and the JSON, with its own kind" {
    var rep = sample(.infrastructure);
    rep.infra_kind = kind_refused_commit;
    rep.infra_detail = "a/b: duplicate path";
    rep.cache_detail = "no VM was started";
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeTable(&w, rep);
    try std.testing.expect(mem.find(u8, w.buffered(), "infrastructure failure (refused commit): a/b: duplicate path") != null);
    try std.testing.expect(mem.find(u8, w.buffered(), "unchanged (no VM was started)") != null);
    var jbuf: [4096]u8 = undefined;
    var jw = std.Io.Writer.fixed(&jbuf);
    try writeJson(&jw, rep);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, jw.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("refused commit", parsed.value.object.get("infrastructure_failure").?.string);
    try std.testing.expectEqual(@as(i64, 75), parsed.value.object.get("exit_code").?.integer);
}

test "failed log writes are in the JSON report" {
    var rep = sample(.passed);
    rep.log_write_errors = 3;
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(&w, rep);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("log_write_errors").?.integer);
    var clean: [4096]u8 = undefined;
    var cw = std.Io.Writer.fixed(&clean);
    try writeJson(&cw, sample(.passed));
    const parsed_clean = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cw.buffered(), .{});
    defer parsed_clean.deinit();
    try std.testing.expectEqual(@as(i64, 0), parsed_clean.value.object.get("log_write_errors").?.integer);
}

test "an infrastructure failure is named and leaves the cache alone" {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeTable(&w, sample(.infrastructure));
    const text = w.buffered();
    try std.testing.expect(mem.find(u8, text, "infrastructure failure (hang): no progress") != null);
    try std.testing.expect(mem.find(u8, text, "unchanged") != null);
}

test "the JSON report parses back and carries the exit code" {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(&w, sample(.infrastructure));
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 75), root.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("infrastructure", root.get("outcome").?.string);
    try std.testing.expectEqual(@as(usize, 3), root.get("checks").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 147_400), root.get("phases_ms").?.object.get("total").?.integer);
}

test "only a finished run can pass or fail" {
    var results: [1]proto.CheckResult = undefined;
    const names = [_][]const u8{"a"};
    var p = proto.Protocol.init(&names, &results, true);
    p.passed = true;
    try std.testing.expectEqual(Outcome.passed, classify(.finished, &p));
    p.passed = false;
    try std.testing.expectEqual(Outcome.failed, classify(.finished, &p));
    for ([_]session.Kind{ .hung, .interrupted, .crashed, .violation, .guest_error, .low_disk, .spawn_failed }) |k| {
        try std.testing.expectEqual(Outcome.infrastructure, classify(k, &p));
    }
}
