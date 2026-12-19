//! Result channel of `ci-run vm`: a strict state machine over the JSON lines the
//! guest agent writes to its `org.orchengine.result` port.
//!
//! The guest is untrusted, so every line is checked against what was asked for:
//! only requested checks, only in the requested order, only legal event
//! sequences, only known fields. Anything else is a protocol violation, which
//! the caller reports as an infrastructure failure, never as a failed check.

const std = @import("std");
const mem = std.mem;

/// Longest accepted result line. The legitimate lines are under 200 bytes.
pub const max_line = 4096;

pub const Status = enum { pending, running, passed, failed, timed_out, skipped };

pub const CheckResult = struct {
    name: []const u8,
    status: Status = .pending,
    exit_code: i32 = 0,
    duration_ms: u64 = 0,
    max_rss_kb: u64 = 0,
};

pub const Phase = enum { awaiting_ready, idle, running, done, failed };

pub const FeedError = error{
    /// The line is not a legal next message.
    Violation,
    /// The guest agent reported an internal error.
    GuestError,
};

/// How long the host should wait for the next message, from the last one.
pub const Limit = struct {
    what: []const u8,
    ms: u64,
};

pub const Timing = struct {
    boot_limit_ms: u64 = 180_000,
    /// Time between the end of one check and the start of the next.
    idle_limit_ms: u64 = 60_000,
    /// Added to a check's own timeout, which the guest enforces first.
    check_grace_ms: u64 = 90_000,
    shutdown_limit_ms: u64 = 120_000,
};

const Wire = struct {
    event: []const u8,
    image: ?[]const u8 = null,
    boot_ms: ?u64 = null,
    check: ?[]const u8 = null,
    exit_code: ?i32 = null,
    timed_out: ?bool = null,
    duration_ms: ?u64 = null,
    max_rss_kb: ?u64 = null,
    passed: ?bool = null,
    message: ?[]const u8 = null,
};

const Field = enum(u16) {
    image = 1,
    boot_ms = 2,
    check = 4,
    exit_code = 8,
    timed_out = 16,
    duration_ms = 32,
    max_rss_kb = 64,
    passed = 128,
    message = 256,
};

const Event = enum { ready, start, end, skipped, done, @"error" };

fn expectedFields(event: Event) u16 {
    return switch (event) {
        .ready => @backingInt(Field.image) | @backingInt(Field.boot_ms),
        .start, .skipped => @backingInt(Field.check),
        .end => @backingInt(Field.check) | @backingInt(Field.exit_code) | @backingInt(Field.timed_out) |
            @backingInt(Field.duration_ms) | @backingInt(Field.max_rss_kb),
        .done => @backingInt(Field.passed),
        .@"error" => @backingInt(Field.message),
    };
}

fn presentFields(w: Wire) u16 {
    var m: u16 = 0;
    if (w.image != null) m |= @backingInt(Field.image);
    if (w.boot_ms != null) m |= @backingInt(Field.boot_ms);
    if (w.check != null) m |= @backingInt(Field.check);
    if (w.exit_code != null) m |= @backingInt(Field.exit_code);
    if (w.timed_out != null) m |= @backingInt(Field.timed_out);
    if (w.duration_ms != null) m |= @backingInt(Field.duration_ms);
    if (w.max_rss_kb != null) m |= @backingInt(Field.max_rss_kb);
    if (w.passed != null) m |= @backingInt(Field.passed);
    if (w.message != null) m |= @backingInt(Field.message);
    return m;
}

pub const Protocol = struct {
    names: []const []const u8,
    stop_on_failure: bool,
    /// One slot per requested check, in order. Owned by the caller.
    results: []CheckResult,
    timing: Timing = .{},
    /// Per-check timeouts in milliseconds, parallel to `names`, for `limit`.
    timeouts_ms: []const u64 = &.{},

    phase: Phase = .awaiting_ready,
    /// Index of the check the next start/skipped event must name.
    next: usize = 0,
    failure_seen: bool = false,
    boot_ms: u64 = 0,
    passed: bool = false,

    image_buf: [128]u8 = @splat(0),
    image_len: usize = 0,
    detail_buf: [256]u8 = @splat(0),
    detail_len: usize = 0,

    pub fn init(names: []const []const u8, results: []CheckResult, stop_on_failure: bool) Protocol {
        std.debug.assert(names.len == results.len);
        for (names, results) |n, *r| r.* = .{ .name = n };
        return .{ .names = names, .stop_on_failure = stop_on_failure, .results = results };
    }

    pub fn image(self: *const Protocol) []const u8 {
        return self.image_buf[0..self.image_len];
    }

    /// Why the last `feed` failed, or the guest's own error message.
    pub fn detail(self: *const Protocol) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }

    pub fn isDone(self: *const Protocol) bool {
        return self.phase == .done;
    }

    pub fn limit(self: *const Protocol) Limit {
        const t = self.timing;
        return switch (self.phase) {
            .awaiting_ready => .{ .what = "boot", .ms = t.boot_limit_ms },
            // After the last check the guest flushes and unmounts the cache
            // before it sends `done`.
            .idle => if (self.next == self.names.len)
                .{ .what = "shutdown", .ms = t.shutdown_limit_ms }
            else
                .{ .what = "the next check", .ms = t.idle_limit_ms },
            .running => .{ .what = "the running check", .ms = t.check_grace_ms + self.runningTimeoutMs() },
            .done, .failed => .{ .what = "shutdown", .ms = t.shutdown_limit_ms },
        };
    }

    fn runningTimeoutMs(self: *const Protocol) u64 {
        if (self.next == 0 or self.next > self.timeouts_ms.len) return 0;
        return self.timeouts_ms[self.next - 1];
    }

    /// Records a violation found outside `feed`, such as an oversized line.
    pub fn setViolation(self: *Protocol, text: []const u8) void {
        const n = @min(text.len, self.detail_buf.len);
        @memcpy(self.detail_buf[0..n], text[0..n]);
        self.detail_len = n;
        self.phase = .failed;
    }

    fn fail(self: *Protocol, comptime fmt: []const u8, args: anytype) FeedError {
        const text = mem.print(&self.detail_buf, fmt, args) catch self.detail_buf[0..0];
        self.detail_len = text.len;
        self.phase = .failed;
        return error.Violation;
    }

    /// Consumes one result line.
    pub fn feed(self: *Protocol, line: []const u8) FeedError!void {
        if (self.phase == .failed) return error.Violation;
        if (line.len == 0) return self.fail("empty result line", .{});
        if (line.len > max_line) return self.fail("result line longer than {d} bytes", .{max_line});

        var scratch: [16 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const wire = std.json.parseFromSliceLeaky(Wire, fba.allocator(), line, .{
            .ignore_unknown_fields = false,
        }) catch return self.fail("malformed result line", .{});

        const event = std.meta.stringToEnum(Event, wire.event) orelse
            return self.fail("unknown event", .{});
        if (presentFields(wire) != expectedFields(event)) {
            return self.fail("event '{s}' has the wrong fields", .{@tagName(event)});
        }
        if (self.phase == .done) return self.fail("event '{s}' after done", .{@tagName(event)});

        switch (event) {
            .@"error" => {
                self.setSanitized(&self.detail_buf, &self.detail_len, wire.message.?);
                self.phase = .failed;
                return error.GuestError;
            },
            .ready => {
                if (self.phase != .awaiting_ready) return self.fail("ready sent twice", .{});
                self.setSanitized(&self.image_buf, &self.image_len, wire.image.?);
                self.boot_ms = wire.boot_ms.?;
                self.phase = .idle;
            },
            else => if (self.phase == .awaiting_ready) return self.fail("'{s}' before ready", .{@tagName(event)}),
        }
        switch (event) {
            .start => try self.onStart(wire.check.?),
            .end => try self.onEnd(wire),
            .skipped => try self.onSkipped(wire.check.?),
            .done => try self.onDone(wire.passed.?),
            .ready, .@"error" => {},
        }
    }

    fn skipping(self: *const Protocol) bool {
        return self.failure_seen and self.stop_on_failure;
    }

    fn onStart(self: *Protocol, name: []const u8) FeedError!void {
        if (self.phase != .idle) return self.fail("start while a check is running", .{});
        if (self.next >= self.names.len) return self.fail("start after the last check", .{});
        if (self.skipping()) return self.fail("start after a failure, expected skipped", .{});
        if (!mem.eql(u8, name, self.names[self.next])) return self.fail("unexpected check started", .{});
        self.results[self.next].status = .running;
        self.next += 1;
        self.phase = .running;
    }

    fn onEnd(self: *Protocol, w: Wire) FeedError!void {
        if (self.phase != .running) return self.fail("end without start", .{});
        const idx = self.next - 1;
        if (!mem.eql(u8, w.check.?, self.names[idx])) return self.fail("end names a different check", .{});
        const r = &self.results[idx];
        r.exit_code = w.exit_code.?;
        r.duration_ms = w.duration_ms.?;
        r.max_rss_kb = w.max_rss_kb.?;
        r.status = if (w.timed_out.?) .timed_out else if (r.exit_code == 0) .passed else .failed;
        if (r.status != .passed) self.failure_seen = true;
        self.phase = .idle;
    }

    fn onSkipped(self: *Protocol, name: []const u8) FeedError!void {
        if (self.phase != .idle) return self.fail("skipped while a check is running", .{});
        if (self.next >= self.names.len) return self.fail("skipped after the last check", .{});
        if (!self.skipping()) return self.fail("skipped without an earlier failure", .{});
        if (!mem.eql(u8, name, self.names[self.next])) return self.fail("unexpected check skipped", .{});
        self.results[self.next].status = .skipped;
        self.next += 1;
    }

    fn onDone(self: *Protocol, passed: bool) FeedError!void {
        if (self.phase != .idle) return self.fail("done while a check is running", .{});
        if (self.next != self.names.len) return self.fail("done before every check ran or was skipped", .{});
        if (passed != !self.failure_seen) return self.fail("done disagrees with the check results", .{});
        self.passed = passed;
        self.phase = .done;
    }

    fn setSanitized(self: *Protocol, buf: []u8, len: *usize, text: []const u8) void {
        _ = self;
        const n = @min(buf.len, text.len);
        for (text[0..n], buf[0..n]) |c, *o| o.* = if (c >= 0x20 and c < 0x7f) c else '?';
        len.* = n;
    }
};

/// Splits a byte stream into lines without ever holding more than `max` bytes.
/// A line that is too long is dropped whole and reported once, so one hostile
/// writer cannot grow memory.
pub fn LineSplitter(comptime max: usize) type {
    return struct {
        const Self = @This();
        buf: [max]u8 = @splat(0),
        len: usize = 0,
        overflow: bool = false,

        pub const Item = union(enum) {
            line: []const u8,
            too_long,
        };

        /// Feeds `chunk`; call `next` until it returns null before feeding more.
        pub const Iterator = struct {
            owner: *Self,
            rest: []const u8,

            pub fn next(it: *Iterator) ?Item {
                const s = it.owner;
                while (it.rest.len > 0) {
                    const nl = mem.findScalar(u8, it.rest, '\n');
                    const piece = if (nl) |i| it.rest[0..i] else it.rest;
                    it.rest = if (nl) |i| it.rest[i + 1 ..] else it.rest[it.rest.len..];
                    if (s.len + piece.len > max) {
                        s.overflow = true;
                        s.len = 0;
                    } else if (!s.overflow) {
                        @memcpy(s.buf[s.len..][0..piece.len], piece);
                        s.len += piece.len;
                    }
                    if (nl == null) return null;
                    if (s.overflow) {
                        s.overflow = false;
                        s.len = 0;
                        return .too_long;
                    }
                    const out = s.buf[0..s.len];
                    s.len = 0;
                    return .{ .line = if (out.len > 0 and out[out.len - 1] == '\r') out[0 .. out.len - 1] else out };
                }
                return null;
            }
        };

        pub fn feed(self: *Self, chunk: []const u8) Iterator {
            return .{ .owner = self, .rest = chunk };
        }
    };
}

// ---- tests -------------------------------------------------------------

const names2 = [_][]const u8{ "alpha", "beta" };

fn newProto(results: []CheckResult, stop: bool) Protocol {
    return Protocol.init(&names2, results, stop);
}

const ready_line =
    \\{"event":"ready","image":"sha256:abc","boot_ms":1200}
;

fn feedAll(p: *Protocol, lines: []const []const u8) FeedError!void {
    for (lines) |l| try p.feed(l);
}

test "a full passing run is accepted and recorded" {
    var results: [2]CheckResult = undefined;
    var p = newProto(&results, true);
    try feedAll(&p, &.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":0,"timed_out":false,"duration_ms":10,"max_rss_kb":99}
        ,
        \\{"event":"start","check":"beta"}
        ,
        \\{"event":"end","check":"beta","exit_code":0,"timed_out":false,"duration_ms":20,"max_rss_kb":77}
        ,
        \\{"event":"done","passed":true}
        ,
    });
    try std.testing.expect(p.isDone() and p.passed);
    try std.testing.expectEqual(Status.passed, results[0].status);
    try std.testing.expectEqual(@as(u64, 77), results[1].max_rss_kb);
    try std.testing.expectEqualStrings("sha256:abc", p.image());
    try std.testing.expectEqual(@as(u64, 1200), p.boot_ms);
}

test "a failed check makes the rest skipped when stopping on failure" {
    var results: [2]CheckResult = undefined;
    var p = newProto(&results, true);
    try feedAll(&p, &.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":3,"timed_out":false,"duration_ms":10,"max_rss_kb":1}
        ,
        \\{"event":"skipped","check":"beta"}
        ,
        \\{"event":"done","passed":false}
        ,
    });
    try std.testing.expectEqual(Status.failed, results[0].status);
    try std.testing.expectEqual(@as(i32, 3), results[0].exit_code);
    try std.testing.expectEqual(Status.skipped, results[1].status);
}

test "keep going runs every check after a failure and a timeout is its own status" {
    var results: [2]CheckResult = undefined;
    var p = newProto(&results, false);
    try feedAll(&p, &.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":137,"timed_out":true,"duration_ms":10,"max_rss_kb":1}
        ,
        \\{"event":"start","check":"beta"}
        ,
        \\{"event":"end","check":"beta","exit_code":0,"timed_out":false,"duration_ms":2,"max_rss_kb":1}
        ,
        \\{"event":"done","passed":false}
        ,
    });
    try std.testing.expectEqual(Status.timed_out, results[0].status);
    try std.testing.expectEqual(Status.passed, results[1].status);
}

fn expectViolation(lines: []const []const u8, stop: bool) !void {
    var results: [2]CheckResult = undefined;
    var p = newProto(&results, stop);
    try std.testing.expectError(error.Violation, feedAll(&p, lines));
    try std.testing.expect(p.detail().len > 0);
    // A failed machine accepts nothing more.
    try std.testing.expectError(error.Violation, p.feed(ready_line));
}

test "events before ready, a second ready and unknown events are violations" {
    try expectViolation(&.{
        \\{"event":"start","check":"alpha"}
    }, true);
    try expectViolation(&.{ ready_line, ready_line }, true);
    try expectViolation(&.{
        \\{"event":"reboot"}
    }, true);
}

test "out-of-order, unrequested and repeated checks are violations" {
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"beta"}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"evil"}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"start","check":"beta"}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"end","check":"alpha","exit_code":0,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"beta","exit_code":0,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
    }, true);
}

test "skipping needs an earlier failure and a start after one is refused" {
    try expectViolation(&.{
        ready_line,
        \\{"event":"skipped","check":"alpha"}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":1,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
        ,
        \\{"event":"start","check":"beta"}
    }, true);
    // Without stop-on-failure the guest has no reason to skip.
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":1,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
        ,
        \\{"event":"skipped","check":"beta"}
    }, false);
}

test "done must match the results and come last" {
    try expectViolation(&.{
        ready_line,
        \\{"event":"done","passed":true}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":1,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
        ,
        \\{"event":"skipped","check":"beta"}
        ,
        \\{"event":"done","passed":true}
    }, true);
    try expectViolation(&.{
        ready_line,
        \\{"event":"start","check":"alpha"}
        ,
        \\{"event":"end","check":"alpha","exit_code":0,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
        ,
        \\{"event":"start","check":"beta"}
        ,
        \\{"event":"end","check":"beta","exit_code":0,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
        ,
        \\{"event":"done","passed":true}
        ,
        \\{"event":"done","passed":true}
    }, true);
}

test "malformed, oversized, extra-field and wrong-type lines are violations" {
    try expectViolation(&.{"not json"}, true);
    try expectViolation(&.{""}, true);
    try expectViolation(&.{"[1,2]"}, true);
    try expectViolation(&.{
        \\{"event":"ready","image":"x","boot_ms":1,"extra":1}
    }, true);
    try expectViolation(&.{
        \\{"event":"ready","image":"x"}
    }, true);
    try expectViolation(&.{
        \\{"event":"ready","image":"x","boot_ms":-5}
    }, true);
    try expectViolation(&.{
        \\{"event":"ready","image":5,"boot_ms":1}
    }, true);
    try expectViolation(&.{
        \\{"event":"ready","event":"ready","image":"x","boot_ms":1}
    }, true);
    const filler: [max_line + 10]u8 = @splat('a');
    const big = "{\"event\":\"ready\",\"image\":\"" ++ filler ++ "\",\"boot_ms\":1}";
    try expectViolation(&.{big}, true);
}

test "a truncated line is malformed" {
    try expectViolation(&.{
        \\{"event":"ready","image":"sha256:abc","boot_
    }, true);
}

test "an error event is reported as a guest error with a sanitized message" {
    var results: [2]CheckResult = undefined;
    var p = newProto(&results, true);
    try p.feed(ready_line);
    try std.testing.expectError(error.GuestError, p.feed(
        \\{"event":"error","message":"disk\u001b[31m full"}
    ));
    try std.testing.expectEqualStrings("disk?[31m full", p.detail());
}

test "limits follow the phase" {
    var results: [2]CheckResult = undefined;
    const timeouts = [_]u64{ 5_000, 6_000 };
    var p = newProto(&results, true);
    p.timeouts_ms = &timeouts;
    try std.testing.expectEqualStrings("boot", p.limit().what);
    try p.feed(ready_line);
    try std.testing.expectEqualStrings("the next check", p.limit().what);
    try p.feed(
        \\{"event":"start","check":"alpha"}
    );
    try std.testing.expectEqual(p.timing.check_grace_ms + 5_000, p.limit().ms);
    try p.feed(
        \\{"event":"end","check":"alpha","exit_code":0,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
    );
    try std.testing.expectEqual(p.timing.idle_limit_ms, p.limit().ms);
    try p.feed(
        \\{"event":"start","check":"beta"}
    );
    try p.feed(
        \\{"event":"end","check":"beta","exit_code":0,"timed_out":false,"duration_ms":1,"max_rss_kb":1}
    );
    // Nothing is left to start: the guest is flushing the cache.
    try std.testing.expectEqualStrings("shutdown", p.limit().what);
    try std.testing.expectEqual(p.timing.shutdown_limit_ms, p.limit().ms);
}

test "line splitter joins chunks, handles CRLF and drops oversized lines once" {
    var s: LineSplitter(8) = .{};
    var seen: [4][]const u8 = undefined;
    var n: usize = 0;
    var too_long: usize = 0;

    var it = s.feed("ab");
    try std.testing.expect(it.next() == null);
    try std.testing.expect((s.len > 0 or s.overflow));
    it = s.feed("c\r\nxy\n");
    while (it.next()) |item| switch (item) {
        .line => |l| {
            seen[n] = std.testing.allocator.dupe(u8, l) catch return error.OutOfMemory;
            n += 1;
        },
        .too_long => too_long += 1,
    };
    defer for (seen[0..n]) |l| std.testing.allocator.free(l);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("abc", seen[0]);
    try std.testing.expectEqualStrings("xy", seen[1]);

    // 12 bytes across chunks, then a good line.
    it = s.feed("123456");
    try std.testing.expect(it.next() == null);
    it = s.feed("789012\nok\n");
    var got_ok = false;
    while (it.next()) |item| switch (item) {
        .line => |l| got_ok = mem.eql(u8, l, "ok"),
        .too_long => too_long += 1,
    };
    try std.testing.expectEqual(@as(usize, 1), too_long);
    try std.testing.expect(got_ok);
    try std.testing.expect(!(s.len > 0 or s.overflow));
}
