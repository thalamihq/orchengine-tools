//! Thin Linux syscall wrappers for `ci-run vm`: FIFOs, poll, locks, reflinks.
//!
//! `ci-run` is Linux-only (KVM), so these call the kernel directly instead of
//! going through `std.Io`, which has no poll over mixed pipes and pidfds.

const std = @import("std");
const mem = std.mem;
const linux = std.os.linux;

pub const Fd = linux.fd_t;

pub const Error = error{
    SysFailed,
    WouldBlock,
    ReflinkUnsupported,
    LockBusy,
    NameTooLong,
};

fn cstr(buf: *[std.Io.Dir.max_path_bytes:0]u8, path: []const u8) error{NameTooLong}![*:0]const u8 {
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf;
}

fn check(rc: usize, comptime what: []const u8) Error!usize {
    switch (linux.errno(rc)) {
        .SUCCESS => return rc,
        .AGAIN => return error.WouldBlock,
        else => |e| {
            std.log.warn("{s} failed: {t}", .{ what, e });
            return error.SysFailed;
        },
    }
}

pub fn mkfifo(path: []const u8) Error!void {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    _ = try check(linux.mknod(p, linux.S.IFIFO | 0o600, 0), "mkfifo");
}

/// Opens read-write and non-blocking. For a FIFO the reader then also counts as
/// a writer, so the descriptor never reports end-of-file or hang-up while the
/// other side comes and goes.
pub fn openFifo(path: []const u8) Error!Fd {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    const rc = try check(linux.open(p, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0), "open fifo");
    return @intCast(rc);
}

pub fn openRead(path: []const u8) Error!Fd {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    const rc = try check(linux.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0), "open");
    return @intCast(rc);
}

pub fn setNonblock(fd: Fd) Error!void {
    const flags = try check(linux.fcntl(fd, linux.F.GETFL, 0), "fcntl get");
    var o: linux.O = @bitCast(@as(u32, @intCast(flags)));
    o.NONBLOCK = true;
    _ = try check(linux.fcntl(fd, linux.F.SETFL, @as(u32, @bitCast(o))), "fcntl set");
}

/// Opens /dev/null on each of descriptors 0 to 2 that the caller closed.
/// Otherwise the next pipe or file would get that number, and terminal output
/// would be written into it.
pub fn fillClosedStdio() void {
    while (true) {
        const rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(rc) != .SUCCESS) return;
        if (rc > 2) return close(@intCast(rc));
    }
}

/// Whether `fd` is a regular file. A write to one never blocks for long, and a
/// second open description of it would have its own offset.
pub fn isRegularFile(fd: Fd) bool {
    // SAFETY: statx fills it before the mode is read.
    var st: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return false;
    return st.mode & linux.S.IFMT == linux.S.IFREG;
}

/// A new, non-blocking write-only description of what `fd` refers to. Its
/// status flags are its own, not shared with whoever else holds `fd`'s
/// description (the user's shell, the other standard streams). Fails for what
/// cannot be reopened through /proc, such as a socket.
pub fn reopenNonblockWrite(fd: Fd) Error!Fd {
    var path_buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&path_buf);
    w.print("/proc/self/fd/{d}", .{fd}) catch return error.SysFailed;
    const path = w.buffered();
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    const rc = linux.open(p, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SysFailed;
    return @intCast(rc);
}

/// The status flags (`F_GETFL`) of the description behind `fd`.
pub fn statusFlags(fd: Fd) Error!u32 {
    return @intCast(try check(linux.fcntl(fd, linux.F.GETFL, 0), "fcntl get"));
}

/// Whether a write to `fd` would be accepted now, without waiting.
pub fn pollWritable(fd: Fd) bool {
    var set = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&set, 1, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc == 1 and set[0].revents & linux.POLL.OUT != 0,
            .INTR => continue,
            else => return false,
        }
    }
}

/// One write attempt that never waits. Returns 0 when the descriptor is full.
pub fn writeNoBlock(fd: Fd, bytes: []const u8) Error!usize {
    while (true) {
        const rc = linux.write(fd, bytes.ptr, bytes.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .AGAIN => return 0,
            .INTR => continue,
            else => return error.SysFailed,
        }
    }
}

pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}

/// Reads what is available. Returns 0 when nothing is pending (or on end of file).
pub fn readAvailable(fd: Fd, buf: []u8) Error!usize {
    const rc = linux.read(fd, buf.ptr, buf.len);
    switch (linux.errno(rc)) {
        .SUCCESS => return rc,
        .AGAIN => return 0,
        .INTR => return 0,
        else => |e| {
            std.log.err("read failed: {t}", .{e});
            return error.SysFailed;
        },
    }
}

pub fn writeAll(fd: Fd, bytes: []const u8) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => |e| {
                std.log.err("write failed: {t}", .{e});
                return error.SysFailed;
            },
        }
    }
}

pub const Pipe = struct { read: Fd, write: Fd };

pub fn pipe() Error!Pipe {
    var fds: [2]Fd = undefined;
    _ = try check(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true }), "pipe2");
    return .{ .read = fds[0], .write = fds[1] };
}

/// Opens (creating) `path` and takes an exclusive, non-blocking lock. Release
/// by closing the returned descriptor; the kernel also releases it on exit.
pub fn lockFile(path: []const u8) Error!Fd {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    const fd: Fd = @intCast(try check(linux.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600), "open lock"));
    errdefer close(fd);
    const rc = linux.flock(fd, lock_ex | lock_nb);
    switch (linux.errno(rc)) {
        .SUCCESS => return fd,
        .AGAIN => return error.LockBusy,
        else => |e| {
            std.log.err("flock failed: {t}", .{e});
            return error.SysFailed;
        },
    }
}

const FICLONE: u32 = 0x40049409;
const lock_ex = 2;
const lock_nb = 4;

/// Makes `dst` a copy-on-write clone of `src`. Fails with `ReflinkUnsupported`
/// when the filesystem cannot share extents, instead of copying gigabytes.
pub fn reflink(src_path: []const u8, dst_path: []const u8) Error!void {
    const src = try openRead(src_path);
    defer close(src);
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, dst_path);
    const dst: Fd = @intCast(try check(linux.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600), "create clone"));
    defer close(dst);
    switch (linux.errno(linux.ioctl(dst, FICLONE, @intCast(src)))) {
        .SUCCESS => {},
        .OPNOTSUPP, .XDEV, .INVAL, .NOTTY => return error.ReflinkUnsupported,
        else => |e| {
            std.log.err("FICLONE failed: {t}", .{e});
            return error.SysFailed;
        },
    }
}

pub const max_name = 255;

fn nameZ(buf: *[max_name:0]u8, name: []const u8) error{NameTooLong}![*:0]const u8 {
    if (name.len == 0 or name.len > max_name) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf;
}

/// Opens an existing directory as a descriptor to build a tree below.
pub fn openRoot(path: []const u8) Error!Fd {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    return @intCast(try check(linux.open(p, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0), "open directory"));
}

/// Opens directory `name` inside `parent`, creating it first when asked. A
/// symlink at `name` is an error, never followed.
pub fn openDirAt(parent: Fd, name: []const u8, create: bool) Error!Fd {
    var buf: [max_name:0]u8 = undefined;
    const n = try nameZ(&buf, name);
    if (create) {
        switch (linux.errno(linux.mkdirat(parent, n, 0o755))) {
            .SUCCESS, .EXIST => {},
            else => |e| {
                std.log.warn("mkdirat failed: {t}", .{e});
                return error.SysFailed;
            },
        }
    }
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    return @intCast(try check(linux.openat(parent, n, flags, 0), "open directory below the stage"));
}

/// The directory that holds `rel` below `root`, reached one component at a
/// time without following any symlink. `fd` is `root` itself for a path with a
/// single component and is otherwise owned by the caller.
pub const Parent = struct {
    fd: Fd,
    base: []const u8,
    owned: bool,

    pub fn close(self: Parent) void {
        if (self.owned) closeFd(self.fd);
    }
};

fn closeFd(fd: Fd) void {
    close(fd);
}

pub fn openParent(root: Fd, rel: []const u8, create: bool) Error!Parent {
    var cur = root;
    var owned = false;
    var rest = rel;
    while (mem.findScalar(u8, rest, '/')) |slash| {
        const next = openDirAt(cur, rest[0..slash], create) catch |err| {
            if (owned) close(cur);
            return err;
        };
        if (owned) close(cur);
        cur = next;
        owned = true;
        rest = rest[slash + 1 ..];
    }
    return .{ .fd = cur, .base = rest, .owned = owned };
}

/// Creates a new regular file `rel` below `root` and returns it open for
/// writing. Fails if anything exists there, and never follows a symlink on the
/// way. The caller closes it.
pub fn createFileBeneathFd(root: Fd, rel: []const u8, mode: u32) Error!Fd {
    const parent = try openParent(root, rel, true);
    defer parent.close();
    var buf: [max_name:0]u8 = undefined;
    const n = try nameZ(&buf, parent.base);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    return @intCast(try check(linux.openat(parent.fd, n, flags, mode), "create file below the stage"));
}

pub fn makeDirBeneath(root: Fd, rel: []const u8) Error!void {
    const parent = try openParent(root, rel, true);
    defer parent.close();
    const d = try openDirAt(parent.fd, parent.base, true);
    close(d);
}

pub fn symlinkBeneath(root: Fd, rel: []const u8, target: []const u8) Error!void {
    const parent = try openParent(root, rel, true);
    defer parent.close();
    var t: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    var buf: [max_name:0]u8 = undefined;
    _ = try check(linux.symlinkat(try cstr(&t, target), parent.fd, try nameZ(&buf, parent.base)), "symlink below the stage");
}

/// Sets the modification time of the file or symlink `rel` itself.
pub fn setMtimeBeneath(root: Fd, rel: []const u8, sec: i64, nsec: i64) Error!void {
    const parent = try openParent(root, rel, false);
    defer parent.close();
    var buf: [max_name:0]u8 = undefined;
    const times = [2]linux.timespec{ .{ .sec = sec, .nsec = nsec }, .{ .sec = sec, .nsec = nsec } };
    _ = try check(linux.utimensat(parent.fd, try nameZ(&buf, parent.base), &times, linux.AT.SYMLINK_NOFOLLOW), "utimensat");
}

/// Flushes a file or directory to stable storage.
pub fn syncPath(path: []const u8) Error!void {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    const fd: Fd = @intCast(try check(linux.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0), "open for sync"));
    defer close(fd);
    _ = try check(linux.fsync(fd), "fsync");
}

pub fn renameOver(from: []const u8, to: []const u8) Error!void {
    var a: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    var b: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const pa = try cstr(&a, from);
    const pb = try cstr(&b, to);
    _ = try check(linux.rename(pa, pb), "rename");
}

/// `struct statfs` of 64-bit Linux, the part used here.
const StatFs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// Bytes a non-root user can still write on the filesystem holding `path`.
pub fn freeBytes(path: []const u8) Error!u64 {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const p = try cstr(&buf, path);
    // SAFETY: the statfs call fills it before any field is read.
    var st: StatFs = undefined;
    _ = try check(linux.syscall2(.statfs, @intFromPtr(p), @intFromPtr(&st)), "statfs");
    const block: u64 = @intCast(if (st.f_frsize > 0) st.f_frsize else st.f_bsize);
    return st.f_bavail * block;
}

/// Whether a process with this id exists (one we may not signal still does).
pub fn pidAlive(pid: linux.pid_t) bool {
    return switch (linux.errno(linux.kill(pid, @fromBackingInt(@intCast(0))))) {
        .SUCCESS, .PERM => true,
        else => false,
    };
}

pub fn pidfdOpen(pid: linux.pid_t) Error!Fd {
    return @intCast(try check(linux.pidfd_open(pid, 0), "pidfd_open"));
}

/// Ends a child with SIGKILL and reaps it. SIGTERM would not do: a process can
/// ignore it, and waiting for such a process has no bound.
pub fn killAndReap(io: std.Io, child: *std.process.Child) void {
    const pid = child.id orelse return;
    _ = linux.kill(pid, .KILL);
    _ = child.wait(io) catch |err| std.log.warn("cannot reap process {d}: {t}", .{ pid, err });
}

pub fn monotonicMs() u64 {
    // SAFETY: clock_gettime fills it before it is read.
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub const Ready = struct { fd: Fd, readable: bool, hangup: bool };

/// Waits up to `timeout_ms` for any descriptor to become readable. Fills
/// `ready` with one entry per descriptor and returns whether anything fired.
pub fn pollRead(fds: []const Fd, ready: []Ready, timeout_ms: i32) Error!bool {
    std.debug.assert(fds.len == ready.len and fds.len <= 16);
    var set: [16]linux.pollfd = undefined;
    for (fds, 0..) |fd, i| set[i] = .{ .fd = fd, .events = linux.POLL.IN };
    const rc = linux.poll(&set, fds.len, timeout_ms);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => {
            for (fds, 0..) |fd, i| ready[i] = .{ .fd = fd, .readable = false, .hangup = false };
            return false;
        },
        else => |e| {
            std.log.err("poll failed: {t}", .{e});
            return error.SysFailed;
        },
    }
    for (fds, 0..) |fd, i| {
        const ev = set[i].revents;
        ready[i] = .{
            .fd = fd,
            .readable = ev & linux.POLL.IN != 0,
            .hangup = ev & (linux.POLL.HUP | linux.POLL.ERR) != 0,
        };
    }
    return rc > 0;
}

test "monotonicMs does not go backwards" {
    const a = monotonicMs();
    const b = monotonicMs();
    try std.testing.expect(b >= a);
}

fn tmpPath(tmp: *std.testing.TmpDir, sub: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(std.testing.io, ".", &buf);
    return std.testing.allocator.print("{s}/{s}", .{ buf[0..n], sub });
}

fn createFileBeneath(root: Fd, rel: []const u8, bytes: []const u8, mode: u32) Error!void {
    const fd = try createFileBeneathFd(root, rel, mode);
    defer close(fd);
    try writeAll(fd, bytes);
}

test "files are created below the root and a symlinked directory is never followed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "stage");
    try tmp.dir.createDirPath(io, "outside");
    const stage = try tmpPath(&tmp, "stage");
    defer std.testing.allocator.free(stage);
    const outside = try tmpPath(&tmp, "outside");
    defer std.testing.allocator.free(outside);
    const root = try openRoot(stage);
    defer close(root);

    try createFileBeneath(root, "d/e/f.txt", "ok", 0o644);
    const got = try tmp.dir.readFileAlloc(io, "stage/d/e/f.txt", std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("ok", got);

    // A symlink planted at "a" must stop every operation that passes through it.
    try symlinkBeneath(root, "a", outside);
    try std.testing.expectError(error.SysFailed, createFileBeneath(root, "a/planted.txt", "x", 0o644));
    try std.testing.expectError(error.SysFailed, createFileBeneath(root, "a/b/planted.txt", "x", 0o644));
    try std.testing.expectError(error.SysFailed, makeDirBeneath(root, "a/sub"));
    try std.testing.expectError(error.SysFailed, symlinkBeneath(root, "a/l", "x"));
    try std.testing.expectError(error.SysFailed, setMtimeBeneath(root, "a/f", 1, 0));
    try std.testing.expectError(error.SysFailed, createFileBeneath(root, "a", "x", 0o644));

    var dir = try tmp.dir.openDir(io, "outside", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    try std.testing.expect((try it.next(io)) == null);
}

test "the mtime of a symlink itself is set, not its target's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "stage");
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "t" });
    const stage = try tmpPath(&tmp, "stage");
    defer std.testing.allocator.free(stage);
    const target = try tmpPath(&tmp, "target.txt");
    defer std.testing.allocator.free(target);
    const root = try openRoot(stage);
    defer close(root);
    try symlinkBeneath(root, "link", target);
    try setMtimeBeneath(root, "link", 946_684_800, 0);
    const link = try tmp.dir.statFile(io, "stage/link", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(i96, 946_684_800), @divFloor(link.mtime.toNanoseconds(), std.time.ns_per_s));
    const pointed_at = try tmp.dir.statFile(io, "target.txt", .{});
    try std.testing.expect(@divFloor(pointed_at.mtime.toNanoseconds(), std.time.ns_per_s) != 946_684_800);
}
