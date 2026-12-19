//! One VM run: spawn QEMU, read its three channels, enforce deadlines, and decide
//! how it ended. The process is started through `spawn` in `Spec`, so tests can
//! substitute a script for QEMU.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const lane_mod = @import("ci_vm_lane.zig");
const log = @import("ci_vm_log.zig");
const proto = @import("ci_vm_protocol.zig");
const qemu = @import("ci_vm_qemu.zig");
const sys = @import("ci_vm_sys.zig");

pub const Kind = enum {
    /// The guest sent `done` and QEMU exited with status 0.
    finished,
    /// A deadline passed and the host killed QEMU.
    hung,
    /// The user interrupted the run.
    interrupted,
    /// QEMU died, or exited without the guest finishing.
    crashed,
    /// The guest broke the result protocol.
    violation,
    /// The guest agent reported an internal error.
    guest_error,
    /// The disk under the state directory ran low while the guest was running.
    low_disk,
    spawn_failed,
};

pub const Result = struct {
    kind: Kind,
    detail: []const u8 = "",
    qemu_exit_zero: bool = false,
    killed_by_host: bool = false,
    /// Milliseconds since spawn at which `ready`, `done` and the exit happened.
    ready_ms: ?u64 = null,
    done_ms: ?u64 = null,
    exit_ms: u64 = 0,
    qemu_stderr: []const u8 = "",
    console: []const u8 = "",
    /// Times the event loop woke up, for spotting a busy loop.
    polls: u32 = 0,

    pub fn guestDone(self: Result) bool {
        return self.done_ms != null;
    }
};

/// Free space under `path` is looked at every `interval_ms`; when it is below
/// `min_free_bytes` the VM is killed. The guest writes the cache disk, which is
/// far larger than the free space of a typical machine.
pub const DiskWatch = struct {
    path: []const u8,
    min_free_bytes: u64,
    interval_ms: u64 = 1000,
    /// Replaceable so a test does not have to fill a disk.
    free_fn: *const fn ([]const u8) sys.Error!u64 = sys.freeBytes,

    /// The free space when it is below the floor; null when it is enough or
    /// cannot be told (then the run is not stopped for it).
    fn shortfall(self: DiskWatch) ?u64 {
        const free = self.free_fn(self.path) catch return null;
        return if (free < self.min_free_bytes) free else null;
    }
};

pub const Spec = struct {
    argv: []const []const u8,
    run_dir: []const u8,
    environ: *const std.process.Environ.Map,
    protocol: *proto.Protocol,
    log: *log.LogSink,
    /// Hard cap for the whole run, from spawn.
    overall_timeout_ms: u64,
    /// The image digest the guest must report in `ready`; a different one ends
    /// the run at once.
    expected_image: ?[]const u8 = null,
    /// Readable when the user asked to stop (self-pipe from the signal handler).
    interrupt_fd: ?sys.Fd = null,
    disk: ?DiskWatch = null,
    /// How long a guest that reported an error may take to power off. It logs a
    /// failed unmount on the console after the report, so killing it at once
    /// would lose that. The run has failed either way.
    error_linger_ms: u64 = 15_000,
};

const Channels = struct {
    log_fd: sys.Fd,
    result_fd: sys.Fd,
    console_fd: sys.Fd,

    fn open(arena: Allocator, run_dir: []const u8) !Channels {
        var fds: [3]sys.Fd = undefined;
        const all = [_]qemu.Channel{ .log, .result, .console };
        var opened: usize = 0;
        errdefer for (fds[0..opened]) |fd| sys.close(fd);
        for (all, 0..) |ch, i| {
            const in = try qemu.fifoIn(arena, run_dir, ch);
            const out = try qemu.fifoOut(arena, run_dir, ch);
            try sys.mkfifo(in);
            try sys.mkfifo(out);
            fds[i] = try sys.openFifo(out);
            opened += 1;
        }
        return .{ .log_fd = fds[0], .result_fd = fds[1], .console_fd = fds[2] };
    }

    fn close(self: Channels) void {
        sys.close(self.log_fd);
        sys.close(self.result_fd);
        sys.close(self.console_fd);
    }
};

const LogSplitter = proto.LineSplitter(8192);
const ResultSplitter = proto.LineSplitter(proto.max_line);

const State = struct {
    spec: *const Spec,
    log_lines: LogSplitter = .{},
    result_lines: ResultSplitter = .{},
    console_tail: log.Tail(16 * 1024) = .{},
    stderr_tail: log.Tail(8 * 1024) = .{},
    start_ms: u64,
    last_event_ms: u64,
    ready_ms: ?u64 = null,
    done_ms: ?u64 = null,
    /// Set when the stream must be abandoned: the protocol failed.
    ended: ?Kind = null,
    polls: u32 = 0,

    fn now(self: *const State) u64 {
        return sys.monotonicMs() - self.start_ms;
    }

    fn onResultBytes(self: *State, bytes: []const u8) void {
        var it = self.result_lines.feed(bytes);
        while (it.next()) |item| {
            if (self.ended != null) return;
            switch (item) {
                .too_long => {
                    self.spec.protocol.setViolation("result line too long");
                    self.ended = .violation;
                },
                .line => |l| self.feedProtocol(l),
            }
        }
    }

    fn feedProtocol(self: *State, line: []const u8) void {
        const p = self.spec.protocol;
        const before = p.phase;
        p.feed(line) catch |err| {
            self.ended = switch (err) {
                error.GuestError => .guest_error,
                error.Violation => .violation,
            };
            return;
        };
        const t = self.now();
        self.last_event_ms = t;
        if (before == .awaiting_ready and p.phase != .awaiting_ready) {
            self.ready_ms = t;
            if (self.spec.expected_image) |want| {
                if (!mem.eql(u8, want, p.image())) {
                    p.setViolation("the guest runs a different image than the manifest names");
                    self.ended = .violation;
                }
            }
        }
        if (p.isDone()) self.done_ms = t;
    }

    fn onLogBytes(self: *State, bytes: []const u8) void {
        var it = self.log_lines.feed(bytes);
        while (it.next()) |item| switch (item) {
            .line => |l| self.spec.log.line(l),
            .too_long => self.spec.log.tooLong(),
        };
        self.spec.log.flush();
    }

    fn flushPartials(self: *State) void {
        if (self.log_lines.len > 0) self.spec.log.line(self.log_lines.buf[0..self.log_lines.len]);
        self.log_lines.len = 0;
    }
};

const chunk_size = 16 * 1024;

pub fn run(io: std.Io, arena: Allocator, spec: Spec) Result {
    const channels = Channels.open(arena, spec.run_dir) catch |err| {
        return .{ .kind = .spawn_failed, .detail = arena.print("cannot create channels: {t}", .{err}) catch "cannot create channels" };
    };
    defer channels.close();

    var child = std.process.spawn(io, .{
        .argv = spec.argv,
        .environ_map = spec.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |err| {
        const text = arena.print("cannot start {s}: {t}", .{ spec.argv[0], err }) catch "cannot start the VM process";
        return .{ .kind = .spawn_failed, .detail = text };
    };
    // Ends and reaps the process on every path out of here, with SIGKILL: QEMU
    // or a script in its place may ignore SIGTERM.
    defer if (child.id != null) sys.killAndReap(io, &child);

    const stderr_fd: sys.Fd = child.stderr.?.handle;
    sys.setNonblock(stderr_fd) catch |err| std.log.warn("cannot make the VM's stderr non-blocking: {t}", .{err});
    const pidfd = sys.pidfdOpen(child.id.?) catch {
        sys.killAndReap(io, &child);
        return .{ .kind = .spawn_failed, .detail = "cannot watch the VM process", .killed_by_host = true };
    };
    defer sys.close(pidfd);

    const t0 = sys.monotonicMs();
    var st: State = .{ .spec = &spec, .start_ms = t0, .last_event_ms = 0 };
    const intr_fd: sys.Fd = spec.interrupt_fd orelse -1;
    var watched = [_]sys.Fd{ pidfd, intr_fd, channels.result_fd, channels.log_fd, channels.console_fd, stderr_fd };
    var ready: [watched.len]sys.Ready = undefined;
    var buf: [chunk_size]u8 = undefined;

    var verdict: ?Kind = null;
    var verdict_detail: []const u8 = "";
    var last_disk_ms: u64 = 0;
    var linger_end: ?u64 = null;

    loop: while (true) {
        const now = st.now();
        if (st.ended) |k| {
            if (linger_end == null) linger_end = now + spec.error_linger_ms;
            if (k != .guest_error or now >= linger_end.?) {
                verdict = k;
                break :loop;
            }
        }
        const lim = spec.protocol.limit();
        const phase_deadline = st.last_event_ms + lim.ms;
        const deadline = linger_end orelse @min(spec.overall_timeout_ms, phase_deadline);
        if (now >= deadline) {
            verdict = .hung;
            verdict_detail = if (spec.overall_timeout_ms <= phase_deadline)
                arena.print("the run exceeded its overall limit of {d}s", .{spec.overall_timeout_ms / 1000}) catch "overall timeout"
            else
                arena.print("no progress from the guest within {d}s of {s}", .{ lim.ms / 1000, lim.what }) catch "no progress";
            break :loop;
        }
        var until = deadline - now;
        if (spec.disk) |d| {
            if (now - last_disk_ms >= d.interval_ms) {
                last_disk_ms = now;
                if (d.shortfall()) |free| {
                    verdict = .low_disk;
                    verdict_detail = arena.print(
                        "free space where {s} lives fell to {d} MiB, below the {d} MiB a run must leave (half of --min-free-gib); the guest was probably filling its cache disk",
                        .{ d.path, free >> 20, d.min_free_bytes >> 20 },
                    ) catch "free disk space fell too low";
                    break :loop;
                }
            }
            until = @min(until, d.interval_ms - (now - last_disk_ms));
        }
        const wait: i32 = @intCast(@min(until, std.math.maxInt(i31)));
        const fired = sys.pollRead(&watched, &ready, wait) catch {
            verdict = .crashed;
            verdict_detail = "poll failed";
            break :loop;
        };
        st.polls +|= 1;
        if (!fired) continue;

        if (ready[1].readable) {
            verdict = .interrupted;
            verdict_detail = "interrupted";
            break :loop;
        }
        // The result channel first, so a final `done` is never lost to a hang-up.
        if (ready[2].readable) readInto(&st, channels.result_fd, &buf, .result);
        if (ready[3].readable) readInto(&st, channels.log_fd, &buf, .log);
        if (ready[4].readable) readInto(&st, channels.console_fd, &buf, .console);
        if (ready[5].readable) {
            readInto(&st, stderr_fd, &buf, .stderr);
        } else if (ready[5].hangup) {
            // QEMU closed its stderr; poll would report the hang-up forever.
            watched[5] = -1;
        }
        if (ready[0].readable) break :loop; // the process exited
    }

    if (verdict) |k| {
        sys.killAndReap(io, &child);
        st.flushPartials();
        const detail = switch (k) {
            .violation, .guest_error => arena.dupe(u8, spec.protocol.detail()) catch "",
            else => verdict_detail,
        };
        return finish(arena, &st, .{ .kind = k, .detail = detail, .killed_by_host = true });
    }

    // QEMU exited on its own: take what is left in the channels, then reap it.
    drain(&st, channels, stderr_fd, &buf);
    st.flushPartials();
    const term = child.wait(io) catch |err| {
        return finish(arena, &st, .{ .kind = .crashed, .detail = arena.print("cannot reap QEMU: {t}", .{err}) catch "cannot reap QEMU" });
    };
    if (st.ended) |k| {
        return finish(arena, &st, .{
            .kind = k,
            .detail = arena.dupe(u8, spec.protocol.detail()) catch "",
        });
    }
    const exit_zero = term == .exited and term.exited == 0;
    if (exit_zero and spec.protocol.isDone()) {
        return finish(arena, &st, .{ .kind = .finished, .qemu_exit_zero = true });
    }
    const why = if (spec.protocol.isDone())
        arena.print("QEMU ended abnormally after done ({f})", .{term})
    else if (spec.protocol.phase == .awaiting_ready)
        arena.print("QEMU ended before the guest agent reported ready ({f})", .{term})
    else
        arena.print("QEMU ended before the guest sent done ({f})", .{term});
    return finish(arena, &st, .{
        .kind = .crashed,
        .detail = why catch "QEMU ended early",
        .qemu_exit_zero = exit_zero,
    });
}

fn finish(arena: Allocator, st: *State, partial: Result) Result {
    var r = partial;
    r.ready_ms = st.ready_ms;
    r.done_ms = st.done_ms;
    r.exit_ms = st.now();
    r.polls = st.polls;
    r.console = arena.dupe(u8, st.console_tail.slice()) catch "";
    r.qemu_stderr = arena.dupe(u8, st.stderr_tail.slice()) catch "";
    st.spec.log.flush();
    return r;
}

const Source = enum { result, log, console, stderr };

fn readInto(st: *State, fd: sys.Fd, buf: []u8, source: Source) void {
    const n = sys.readAvailable(fd, buf) catch return;
    if (n == 0) return;
    handle(st, buf[0..n], source);
}

fn handle(st: *State, bytes: []const u8, source: Source) void {
    switch (source) {
        .result => st.onResultBytes(bytes),
        .log => st.onLogBytes(bytes),
        .console => st.console_tail.push(bytes),
        .stderr => st.stderr_tail.push(bytes),
    }
}

fn drain(st: *State, channels: Channels, stderr_fd: sys.Fd, buf: []u8) void {
    const order = [_]struct { fd: sys.Fd, source: Source }{
        .{ .fd = channels.result_fd, .source = .result },
        .{ .fd = channels.log_fd, .source = .log },
        .{ .fd = channels.console_fd, .source = .console },
        .{ .fd = stderr_fd, .source = .stderr },
    };
    for (order) |o| {
        // Bounded: a process that is gone cannot refill what we read here.
        var budget: usize = 4096;
        while (budget > 0) : (budget -= 1) {
            const n = sys.readAvailable(o.fd, buf) catch break;
            if (n == 0) break;
            handle(st, buf[0..n], o.source);
        }
    }
}

// ---- tests -------------------------------------------------------------

const names = [_][]const u8{ "alpha", "beta" };
const timeouts = [_]u64{ 1000, 1000 };

/// Limits long enough that a loaded machine cannot trip them; only tests whose
/// expected result is a timeout use short ones.
const patient: proto.Timing = .{ .boot_limit_ms = 120_000, .idle_limit_ms = 120_000, .check_grace_ms = 120_000, .shutdown_limit_ms = 120_000 };

const Options = struct {
    stop: bool = true,
    timing: proto.Timing = patient,
    timeouts_ms: []const u64 = &timeouts,
    expected_image: ?[]const u8 = null,
    overall_ms: u64 = 600_000,
    /// A FIFO the fake raises the interrupt through, as "$1/interrupt".
    with_interrupt: bool = false,
    disk: ?DiskWatch = null,
    error_linger_ms: u64 = 120_000,
};

const prelude =
    \\r="$1/result.out"; l="$1/log.out"; echo $$ > "$1/../pid"
    \\ready() { echo '{"event":"ready","image":"sha256:fake","boot_ms":5}' >> "$r"; }
    \\start() { echo "{\"event\":\"start\",\"check\":\"$1\"}" >> "$r"; }
    \\end() { echo "{\"event\":\"end\",\"check\":\"$1\",\"exit_code\":$2,\"timed_out\":false,\"duration_ms\":3,\"max_rss_kb\":4}" >> "$r"; }
    \\
;

const Outcome = struct { result: Result, results: [2]proto.CheckResult, log_text: []const u8, detail: []const u8 };

fn runFake(alloc: Allocator, script_body: []const u8, opts: Options) !*Outcome {
    return (try runFakeKeeping(alloc, script_body, opts)).outcome;
}

const Kept = struct { outcome: *Outcome, survived: bool };

/// Whether a process with this id exists; a reaped one has no /proc entry.
fn processExists(pid: []const u8) bool {
    var buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("/proc/{s}", .{pid}) catch return false;
    const path = w.buffered();
    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
    return true;
}

/// Like `runFake`, and also says whether the fake outlived `run`: it is still a
/// process, or it lived to write `../survivor`.
fn runFakeKeeping(alloc: Allocator, script_body: []const u8, opts: Options) !Kept {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "run");
    const script = try alloc.print("{s}{s}", .{ prelude, script_body });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake.sh", .data = script });
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const script_path = try alloc.print("{s}/fake.sh", .{base});
    const run_dir = try alloc.print("{s}/run", .{base});

    var env = std.process.Environ.Map.init(alloc);
    try env.put("PATH", "/usr/bin:/bin");

    const out = try alloc.create(Outcome);
    var protocol = proto.Protocol.init(&names, &out.results, opts.stop);
    protocol.timeouts_ms = opts.timeouts_ms;
    protocol.timing = opts.timing;

    var log_buf: [4096]u8 = undefined;
    var log_w = std.Io.Writer.fixed(&log_buf);
    var sink: log.LogSink = .{ .file = &log_w };

    var interrupt_fd: ?sys.Fd = null;
    if (opts.with_interrupt) {
        const fifo = try alloc.print("{s}/interrupt", .{run_dir});
        try sys.mkfifo(fifo);
        interrupt_fd = try sys.openFifo(fifo);
    }
    defer if (interrupt_fd) |fd| sys.close(fd);

    out.result = run(io, alloc, .{
        .argv = &.{ "bash", script_path, run_dir },
        .run_dir = run_dir,
        .environ = &env,
        .protocol = &protocol,
        .log = &sink,
        .overall_timeout_ms = opts.overall_ms,
        .expected_image = opts.expected_image,
        .interrupt_fd = interrupt_fd,
        .disk = opts.disk,
        .error_linger_ms = opts.error_linger_ms,
    });
    out.detail = try alloc.dupe(u8, protocol.detail());
    out.log_text = try alloc.dupe(u8, log_w.buffered());
    // `run` only returns once the process is gone. A fake that was waited out
    // instead of killed has written its marker by then; a killed one never can.
    const marker = if (tmp.dir.statFile(io, "survivor", .{})) |_| true else |_| false;
    var pid_buf: [32]u8 = undefined;
    const pid_text = tmp.dir.readFile(io, "pid", &pid_buf) catch "";
    const alive = pid_text.len > 0 and processExists(mem.trim(u8, pid_text, " \n"));
    return .{ .outcome = out, .survived = marker or alive };
}

test "a passing run finishes and its log is captured" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\start alpha; echo 'line one' >> "$l"; end alpha 0
        \\start beta; end beta 0
        \\echo '{"event":"done","passed":true}' >> "$r"
        \\
    , .{});
    try std.testing.expectEqual(Kind.finished, o.result.kind);
    try std.testing.expect(o.result.qemu_exit_zero and !o.result.killed_by_host);
    try std.testing.expect(o.result.ready_ms != null and o.result.done_ms != null);
    try std.testing.expectEqual(proto.Status.passed, o.results[1].status);
    try std.testing.expectEqualStrings("line one\n", o.log_text);
}

test "a failed check is a finished run, not an infrastructure failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\start alpha; end alpha 2
        \\echo '{"event":"skipped","check":"beta"}' >> "$r"
        \\echo '{"event":"done","passed":false}' >> "$r"
        \\
    , .{});
    try std.testing.expectEqual(Kind.finished, o.result.kind);
    try std.testing.expectEqual(proto.Status.failed, o.results[0].status);
    try std.testing.expectEqual(proto.Status.skipped, o.results[1].status);
}

test "a crash after ready is reported as a crash with its console output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\start alpha
        \\echo 'kernel panic' >> "$1/console.out"
        \\echo 'qemu: fatal' >&2
        \\exit 3
        \\
    , .{});
    try std.testing.expectEqual(Kind.crashed, o.result.kind);
    try std.testing.expect(!o.result.qemu_exit_zero and !o.result.killed_by_host);
    try std.testing.expect(mem.find(u8, o.result.console, "kernel panic") != null);
    try std.testing.expect(mem.find(u8, o.result.qemu_stderr, "fatal") != null);
}

test "QEMU exiting cleanly before done is a crash, never a pass" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\start alpha
        \\printf '{"event":"end","check":"alpha","exit_co' >> "$r"
        \\exit 0
        \\
    , .{});
    try std.testing.expectEqual(Kind.crashed, o.result.kind);
    try std.testing.expect(o.result.qemu_exit_zero);
    try std.testing.expect(!o.result.guestDone());
}

test "a guest that never says ready is killed at the boot limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(), "exec sleep 600\n", .{ .timing = .{ .boot_limit_ms = 700 } });
    try std.testing.expectEqual(Kind.hung, o.result.kind);
    try std.testing.expect(o.result.killed_by_host);
    try std.testing.expect(mem.find(u8, o.result.detail, "boot") != null);
}

test "a check that outlives its timeout plus grace is a hang" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\start alpha
        \\exec sleep 600
        \\
    , .{
        .timing = .{ .boot_limit_ms = 120_000, .check_grace_ms = 300 },
        .timeouts_ms = &.{ 100, 100 },
    });
    try std.testing.expectEqual(Kind.hung, o.result.kind);
    try std.testing.expect(o.result.killed_by_host);
    try std.testing.expect(mem.find(u8, o.result.detail, "running check") != null);
}

test "a protocol violation kills the VM at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\start beta
        \\exec sleep 600
        \\
    , .{});
    try std.testing.expectEqual(Kind.violation, o.result.kind);
    try std.testing.expect(o.result.killed_by_host);
    try std.testing.expect(o.result.exit_ms < 10_000);
    try std.testing.expect(o.detail.len > 0);
}

test "an oversized result line is a violation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\head -c 20000 /dev/zero | tr '\0' 'a' >> "$r"; echo >> "$r"
        \\exec sleep 600
        \\
    , .{});
    try std.testing.expectEqual(Kind.violation, o.result.kind);
    try std.testing.expect(mem.find(u8, o.detail, "too long") != null);
}

test "a guest agent error is reported as such" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\echo '{"event":"error","message":"no space left"}' >> "$r"
        \\exec sleep 600
        \\
    , .{});
    try std.testing.expectEqual(Kind.guest_error, o.result.kind);
    try std.testing.expectEqualStrings("no space left", o.detail);
}

test "what a guest logs on the console after an error is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\echo '{"event":"error","message":"no space left"}' >> "$r"
        \\sleep 0.5
        \\echo 'cannot unmount the cache disk' >> "$1/console.out"
        \\
    , .{});
    try std.testing.expectEqual(Kind.guest_error, o.result.kind);
    try std.testing.expectEqualStrings("no space left", o.detail);
    try std.testing.expect(mem.indexOf(u8, o.result.console, "cannot unmount the cache disk") != null);
}

test "a guest that reports an error and stays up is killed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const script = stubborn ++
        \\ready
        \\echo '{"event":"error","message":"no space left"}' >> "$r"
        \\
    ++ survivor_marker;
    const o = try runFakeKeeping(arena.allocator(), script, .{ .error_linger_ms = 200 });
    try std.testing.expectEqual(Kind.guest_error, o.outcome.result.kind);
    try std.testing.expect(o.outcome.result.killed_by_host and !o.survived);
}

test "a process that cannot start is a spawn failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "run");
    const run_dir = try tmp.dir.realPathFileAlloc(io, "run", alloc);
    var env = std.process.Environ.Map.init(alloc);
    try env.put("PATH", "/usr/bin:/bin");
    var results: [2]proto.CheckResult = undefined;
    var protocol = proto.Protocol.init(&names, &results, true);
    var sink: log.LogSink = .{};
    const r = run(io, alloc, .{
        .argv = &.{"/nonexistent/qemu"},
        .run_dir = run_dir,
        .environ = &env,
        .protocol = &protocol,
        .log = &sink,
        .overall_timeout_ms = 1000,
    });
    try std.testing.expectEqual(Kind.spawn_failed, r.kind);
}

test "a guest running another image than the manifest is stopped at ready" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\ready
        \\exec sleep 600
        \\
    , .{ .expected_image = "sha256:manifest" });
    try std.testing.expectEqual(Kind.violation, o.result.kind);
    try std.testing.expect(o.result.killed_by_host);
    try std.testing.expect(mem.find(u8, o.detail, "different image") != null);
    // Whatever a guest of another image wrote to its cache is never kept.
    try std.testing.expect(!lane_mod.mayPromote(.{
        .guest_done = o.result.guestDone(),
        .qemu_exit_zero = o.result.qemu_exit_zero,
        .killed_by_host = o.result.killed_by_host,
    }));

    const ok = try runFake(arena.allocator(),
        \\ready
        \\start alpha; end alpha 0
        \\start beta; end beta 0
        \\echo '{"event":"done","passed":true}' >> "$r"
        \\
    , .{ .expected_image = "sha256:fake" });
    try std.testing.expectEqual(Kind.finished, ok.result.kind);
}

test "QEMU closing its stderr while it runs does not spin the loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFake(arena.allocator(),
        \\exec 2>&-
        \\ready
        \\sleep 1
        \\start alpha; end alpha 0
        \\start beta; end beta 0
        \\echo '{"event":"done","passed":true}' >> "$r"
        \\
    , .{});
    try std.testing.expectEqual(Kind.finished, o.result.kind);
    // A second of waiting needs a handful of wake-ups; a spinning loop makes thousands.
    try std.testing.expect(o.result.polls < 100);
}

/// A QEMU that ignores SIGTERM and, if it is still alive after a few seconds,
/// leaves a marker. Only SIGKILL stops it before the marker.
const stubborn =
    \\trap '' TERM
    \\
;
const survivor_marker =
    \\for i in 1 2 3 4 5 6 7 8 9 10 11 12; do sleep 0.5; done
    \\echo survived > "$1/../survivor"
    \\
;

test "an interrupt ends a VM that ignores SIGTERM with SIGKILL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const script = stubborn ++
        \\echo x > "$1/interrupt"
        \\
    ++ survivor_marker;
    const o = try runFakeKeeping(arena.allocator(), script, .{ .with_interrupt = true });
    try std.testing.expectEqual(Kind.interrupted, o.outcome.result.kind);
    try std.testing.expect(o.outcome.result.killed_by_host);
    try std.testing.expect(!o.survived);
}

test "the overall deadline ends a VM that ignores SIGTERM with SIGKILL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFakeKeeping(arena.allocator(), stubborn ++ survivor_marker, .{ .overall_ms = 1500 });
    try std.testing.expectEqual(Kind.hung, o.outcome.result.kind);
    try std.testing.expect(mem.find(u8, o.outcome.result.detail, "overall limit") != null);
    try std.testing.expect(!o.survived);
}

test "a protocol violation ends a VM that ignores SIGTERM with SIGKILL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try runFakeKeeping(arena.allocator(), stubborn ++
        \\ready
        \\start beta
        \\
    ++ survivor_marker, .{});
    try std.testing.expectEqual(Kind.violation, o.outcome.result.kind);
    try std.testing.expect(!o.survived);
}

var fake_free_bytes: u64 = 0;

fn fakeFree(_: []const u8) sys.Error!u64 {
    return fake_free_bytes;
}

test "a run is killed with its own kind when the disk runs low, and nothing may be promoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    fake_free_bytes = 100 << 20;
    const o = try runFakeKeeping(arena.allocator(), stubborn ++
        \\ready
        \\
    ++ survivor_marker, .{ .disk = .{ .path = "/state", .min_free_bytes = 1 << 30, .interval_ms = 20, .free_fn = fakeFree } });
    try std.testing.expectEqual(Kind.low_disk, o.outcome.result.kind);
    try std.testing.expect(o.outcome.result.killed_by_host);
    try std.testing.expect(!o.survived);
    try std.testing.expect(mem.find(u8, o.outcome.result.detail, "100 MiB") != null);
    try std.testing.expect(mem.find(u8, o.outcome.result.detail, "/state") != null);
    try std.testing.expect(!lane_mod.mayPromote(.{
        .guest_done = o.outcome.result.guestDone(),
        .qemu_exit_zero = o.outcome.result.qemu_exit_zero,
        .killed_by_host = o.outcome.result.killed_by_host,
    }));
}

test "enough free space, or no watch, leaves the run alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const script =
        \\ready
        \\start alpha; end alpha 0
        \\start beta; end beta 0
        \\sleep 0.3
        \\echo '{"event":"done","passed":true}' >> "$r"
        \\
    ;
    fake_free_bytes = 2 << 30;
    const watched = try runFake(arena.allocator(), script, .{ .disk = .{ .path = "/state", .min_free_bytes = 1 << 30, .interval_ms = 20, .free_fn = fakeFree } });
    try std.testing.expectEqual(Kind.finished, watched.result.kind);
    fake_free_bytes = 0;
    const unwatched = try runFake(arena.allocator(), script, .{});
    try std.testing.expectEqual(Kind.finished, unwatched.result.kind);
}
