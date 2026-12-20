//! Runs the helper programs `ci-run vm` needs on the host (git, mke2fs).
//!
//! Every helper is bounded: it has a deadline, its output is capped while it
//! runs (not after), the user's interrupt ends it, and it dies with `ci-run`
//! even when `ci-run` is killed. Its standard error is untrusted text, since
//! git echoes names from the commit, so it is sanitized line by line before it
//! is shown.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = @import("ci_vm_log.zig");
const sys = @import("ci_vm_sys.zig");

pub const Error = error{ ToolFailed, TimedOut, TooMuchOutput, Interrupted, OutOfMemory };

/// Debian and Ubuntu keep `mke2fs` in /usr/sbin and leave it out of an ordinary
/// user's PATH, so these are searched after the caller's own directories.
pub const admin_dirs = ":/usr/local/sbin:/usr/sbin:/sbin";

/// Environment for helper programs: the parent's PATH plus `admin_dirs`, and
/// nothing else that could change their behavior, with git's user and system
/// configuration off.
pub fn toolEnviron(arena: Allocator, parent: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(arena);
    if (parent.get("PATH")) |path| try env.put("PATH", try arena.print("{s}{s}", .{ path, admin_dirs }));
    try env.put("LC_ALL", "C");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_SYSTEM", "/dev/null");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    // Replacement refs in the repository must not change what a commit contains.
    try env.put("GIT_NO_REPLACE_OBJECTS", "1");
    return env;
}

/// Kernel-delivered SIGKILL when `ci-run` dies, in front of every helper.
/// Accepted gap: setpriv arms the signal with prctl after the fork and, as far
/// as util-linux's setpriv.c (upstream master) shows, does not check getppid()
/// afterwards, so a `ci-run` that dies in those microseconds leaves its helper
/// running; the installed setpriv's own version was not checked.
const guard = [_][]const u8{ "setpriv", "--pdeathsig", "SIGKILL", "--" };

const stderr_keep = 16 * 1024;
const chunk_size = 64 * 1024;

/// What to say when `argv` cannot be started: it is the wrapper (`setpriv`)
/// that is missing or not executable, not the tool it was to run.
fn spawnFailure(arena: Allocator, argv: []const []const u8, err: anyerror) []const u8 {
    const wrapped = argv[guard.len..];
    return arena.print("cannot start {s} (needed to run {s}): {t}", .{ argv[0], if (wrapped.len > 0) wrapped[0] else "a helper", err }) catch "cannot start a helper";
}

pub const Tool = struct {
    io: std.Io,
    arena: Allocator,
    env: *const std.process.Environ.Map,
    /// Readable when the user asked to stop; see `ci_run.zig`.
    interrupt_fd: ?sys.Fd = null,
    /// Longest a single helper may run.
    timeout_ms: u64 = 10 * 60_000,

    pub fn withEnv(self: Tool, env: *const std.process.Environ.Map) Tool {
        var t = self;
        t.env = env;
        return t;
    }

    /// Whether the user has asked to stop.
    pub fn interrupted(self: Tool) bool {
        const fd = self.interrupt_fd orelse return false;
        var ready: [1]sys.Ready = undefined;
        const fired = sys.pollRead(&.{fd}, &ready, 0) catch return false;
        return fired and ready[0].readable;
    }

    /// Runs `argv` to completion. Its output is only shown on failure.
    pub fn run(self: Tool, argv: []const []const u8, cwd: ?[]const u8) Error!void {
        _ = try self.execute(.{ .argv = argv, .cwd = cwd, .stdout = .{ .collect = 1 << 20 } });
    }

    /// Like `run`, but returns standard output, which may not exceed `limit`.
    pub fn capture(self: Tool, argv: []const []const u8, limit: usize) Error![]u8 {
        return self.execute(.{ .argv = argv, .stdout = .{ .collect = limit } });
    }

    /// Runs `argv` with standard input read from `input_path` and standard output
    /// written to `output_path`, which may not grow past `out_limit` bytes.
    pub fn pipeFiles(
        self: Tool,
        argv: []const []const u8,
        input_path: []const u8,
        output_path: []const u8,
        out_limit: u64,
    ) Error!void {
        const cwd = std.Io.Dir.cwd();
        const in = cwd.openFile(self.io, input_path, .{}) catch return error.ToolFailed;
        defer in.close(self.io);
        const out = cwd.createFile(self.io, output_path, .{}) catch return error.ToolFailed;
        defer out.close(self.io);
        _ = try self.execute(.{ .argv = argv, .stdin = in, .stdout = .{ .file = .{ .file = out, .limit = out_limit } } });
    }

    const Job = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        stdin: ?std.Io.File = null,
        stdout: union(enum) {
            collect: usize,
            file: struct { file: std.Io.File, limit: u64 },
        },
    };

    fn execute(self: Tool, job: Job) Error![]u8 {
        if (self.interrupted()) return error.Interrupted;
        const argv = try self.arena.alloc([]const u8, guard.len + job.argv.len);
        @memcpy(argv[0..guard.len], &guard);
        @memcpy(argv[guard.len..], job.argv);

        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = self.env,
            .cwd = if (job.cwd) |c| .{ .path = c } else .inherit,
            .stdin = if (job.stdin) |f| .{ .file = f } else .ignore,
            .stdout = switch (job.stdout) {
                .collect => .pipe,
                .file => |f| .{ .file = f.file },
            },
            .stderr = .pipe,
        }) catch |err| {
            std.log.warn("{s}", .{spawnFailure(self.arena, argv, err)});
            return error.ToolFailed;
        };
        defer if (child.id != null) sys.killAndReap(self.io, &child);

        const pidfd = sys.pidfdOpen(child.id.?) catch return error.ToolFailed;
        defer sys.close(pidfd);
        const err_fd: sys.Fd = child.stderr.?.handle;
        sys.setNonblock(err_fd) catch return error.ToolFailed;
        var out_fd: sys.Fd = -1;
        if (job.stdout == .collect) {
            out_fd = child.stdout.?.handle;
            sys.setNonblock(out_fd) catch return error.ToolFailed;
        }

        var stdout: std.ArrayList(u8) = .empty;
        var stderr: log.Tail(stderr_keep) = .{};
        var buf: [chunk_size]u8 = undefined;
        var watched = [_]sys.Fd{ pidfd, self.interrupt_fd orelse -1, out_fd, err_fd };
        var ready: [watched.len]sys.Ready = undefined;
        const started = sys.monotonicMs();

        while (true) {
            const used = sys.monotonicMs() - started;
            if (used >= self.timeout_ms) {
                std.log.warn("{s} did not finish within {d}s", .{ job.argv[0], self.timeout_ms / 1000 });
                return error.TimedOut;
            }
            if (job.stdout == .file and try outputTooBig(self.io, job.stdout.file.file, job.stdout.file.limit)) {
                std.log.warn("{s} wrote more than {d} bytes", .{ job.argv[0], job.stdout.file.limit });
                return error.TooMuchOutput;
            }
            // A file has no descriptor to wake on, so its size is looked at regularly.
            const slice: u64 = if (job.stdout == .file) 200 else std.math.maxInt(i31);
            const wait: i32 = @intCast(@min(self.timeout_ms - used, slice));
            const fired = sys.pollRead(&watched, &ready, wait) catch return error.ToolFailed;
            if (!fired) continue;
            if (ready[1].readable) return error.Interrupted;
            if (job.stdout == .collect) try collect(&stdout, self.arena, out_fd, &buf, job.stdout.collect, job.argv[0]);
            readTail(&stderr, err_fd, &buf);
            if (ready[2].hangup and !ready[2].readable) watched[2] = -1;
            if (ready[3].hangup and !ready[3].readable) watched[3] = -1;
            if (ready[0].readable) break;
        }

        // The process is gone; take what it left in the pipes.
        if (job.stdout == .collect) try collect(&stdout, self.arena, out_fd, &buf, job.stdout.collect, job.argv[0]);
        readTail(&stderr, err_fd, &buf);
        const term = child.wait(self.io) catch return error.ToolFailed;
        if (term.success()) return stdout.items;
        std.log.warn("{s}", .{try failureText(self.arena, job.argv[0], term, stderr.slice())});
        return error.ToolFailed;
    }
};

fn outputTooBig(io: std.Io, file: std.Io.File, limit: u64) Error!bool {
    const st = file.stat(io) catch return error.ToolFailed;
    return st.size > limit;
}

fn collect(into: *std.ArrayList(u8), arena: Allocator, fd: sys.Fd, buf: []u8, limit: usize, name: []const u8) Error!void {
    while (true) {
        const n = sys.readAvailable(fd, buf) catch return error.ToolFailed;
        if (n == 0) return;
        if (into.items.len + n > limit) {
            std.log.warn("{s} wrote more than {d} bytes", .{ name, limit });
            return error.TooMuchOutput;
        }
        try into.appendSlice(arena, buf[0..n]);
    }
}

fn readTail(tail: *log.Tail(stderr_keep), fd: sys.Fd, buf: []u8) void {
    var budget: usize = 64;
    while (budget > 0) : (budget -= 1) {
        const n = sys.readAvailable(fd, buf) catch return;
        if (n == 0) return;
        tail.push(buf[0..n]);
    }
}

/// The message for a helper that failed: its name and status, then what it
/// said on standard error with terminal control sequences removed.
pub fn failureText(arena: Allocator, name: []const u8, term: std.process.Child.Term, stderr: []const u8) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    aw.writer.print("{s} failed ({f})", .{ name, term }) catch return error.OutOfMemory;
    if (mem.trim(u8, stderr, " \r\n").len > 0) {
        aw.writer.writeAll(":\n") catch return error.OutOfMemory;
        log.writeSanitizedLines(&aw.writer, stderr) catch return error.OutOfMemory;
    }
    return mem.trimEnd(u8, aw.written(), "\n");
}

// ---- tests -------------------------------------------------------------

fn testTool(arena: Allocator, env: *std.process.Environ.Map) !Tool {
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    return .{ .io = std.testing.io, .arena = arena, .env = env };
}

test "helpers are searched for in the caller's PATH first, then in the admin directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parent = std.process.Environ.Map.init(arena.allocator());
    try parent.put("PATH", "/home/u/bin:/usr/bin");
    const env = try toolEnviron(arena.allocator(), &parent);
    try std.testing.expectEqualStrings("/home/u/bin:/usr/bin:/usr/local/sbin:/usr/sbin:/sbin", env.get("PATH").?);
}

test "a helper that succeeds returns its output, and one that fails is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    const t = try testTool(arena.allocator(), &env);
    try std.testing.expectEqualStrings("hi\n", try t.capture(&.{ "echo", "hi" }, 64));
    try t.run(&.{"true"}, null);
    try std.testing.expectError(error.ToolFailed, t.run(&.{ "sh", "-c", "echo boom >&2; exit 3" }, null));
    try std.testing.expectError(error.ToolFailed, t.capture(&.{"/nonexistent/helper"}, 64));
}

test "a helper that floods its output is stopped when it passes the limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    const t = try testTool(arena.allocator(), &env);
    // `yes` never ends on its own: the limit has to stop it, not its exit.
    try std.testing.expectError(error.TooMuchOutput, t.capture(&.{"yes"}, 100_000));
}

test "a helper that never ends is killed at its deadline, even when it ignores SIGTERM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    var t = try testTool(arena.allocator(), &env);
    t.timeout_ms = 500;
    try std.testing.expectError(error.TimedOut, t.run(&.{ "sh", "-c", "trap '' TERM; while :; do sleep 1; done" }, null));
}

fn interruptFifo(arena: Allocator, tmp: *std.testing.TmpDir) !struct { path: []const u8, fd: sys.Fd } {
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const path = try arena.print("{s}/interrupt", .{base});
    try sys.mkfifo(path);
    return .{ .path = path, .fd = try sys.openFifo(path) };
}

test "an interrupt ends a running helper, and none starts afterwards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    var t = try testTool(a, &env);
    const fifo = try interruptFifo(a, &tmp);
    defer sys.close(fifo.fd);
    t.interrupt_fd = fifo.fd;

    // The helper raises the interrupt itself, so no timing is involved; it
    // would otherwise run for ten minutes.
    const script = try a.print("echo x > '{s}'; trap '' TERM; sleep 600", .{fifo.path});
    try std.testing.expectError(error.Interrupted, t.run(&.{ "sh", "-c", script }, null));
    try std.testing.expect(t.interrupted());
    try std.testing.expectError(error.Interrupted, t.run(&.{"true"}, null));
}

test "a file output that grows past its limit stops the helper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    const t = try testTool(a, &env);
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "in", .data = "" });
    const in = try a.print("{s}/in", .{base});
    const out = try a.print("{s}/out", .{base});
    try std.testing.expectError(error.TooMuchOutput, t.pipeFiles(&.{"yes"}, in, out, 1 << 20));
    try t.pipeFiles(&.{ "echo", "ok" }, in, out, 1 << 20);
}

test "a failure message carries stderr with control sequences and C1 bytes removed, line by line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try failureText(arena.allocator(), "git", .{ .exited = 128 }, "fatal: bad name \x1b]0;pwn\x07x\nsecond \x1b[31\nthird \xc2\x9b");
    try std.testing.expect(mem.find(u8, text, "git failed (exited with code 128):\nfatal: bad name x\nsecond \nthird ") != null);
    try std.testing.expect(mem.find(u8, text, "\x1b") == null);
}
