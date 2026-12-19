//! Filesystem steps the CI guest agent takes as root on paths that a check
//! could have shaped: the cache disk (earlier jobs wrote it as `ci`) and the
//! copied source tree (the commit under test controls its entries).
//!
//! Nothing here resolves a path by name more than one component at a time, and
//! no step follows a symbolic link: every directory is opened with
//! `O_DIRECTORY|O_NOFOLLOW` relative to the descriptor of its parent, created
//! with `mkdirat`, handed to `ci` with `fchown`, and mounted over through
//! `/proc/self/fd/N`. A symbolic link or a non-directory anywhere on the way
//! refuses the whole step, with a message that names the path, before anything
//! is chowned or mounted.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const linux = std.os.linux;

pub const Error = error{
    /// A system call failed; `Diag` has the details.
    Syscall,
    /// A path component is a symbolic link, a non-directory, or `..`.
    Unsafe,
    /// Nothing exists at the path (only reported when the caller did not ask to create it).
    Missing,
};

/// Human-readable reason for the last error, for the guest's `error` event.
pub const Diag = struct {
    buf: [320]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = mem.print(&self.buf, fmt, args) catch self.buf[0..self.buf.len];
        self.len = written.len;
    }

    pub fn text(self: *const Diag) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Owner = struct { uid: u32, gid: u32 };

const max_component = 255;

const dir_flags: linux.O = .{
    .ACCMODE = .RDONLY,
    .DIRECTORY = true,
    .NOFOLLOW = true,
    .CLOEXEC = true,
};

pub fn close(fd: i32) void {
    _ = linux.close(fd);
}

/// Opens a directory the agent trusts by absolute name (a mount point inside
/// the image, such as `/cache` or `/work/src`). The last component is still
/// not followed.
pub fn openRoot(path: [*:0]const u8, diag: *Diag) Error!i32 {
    const rc = linux.open(path, dir_flags, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        .LOOP, .NOTDIR => {
            diag.set("{s} is not a plain directory", .{mem.span(path)});
            return error.Unsafe;
        },
        else => |e| {
            diag.set("open {s}: {s}", .{ mem.span(path), @tagName(e) });
            return error.Syscall;
        },
    }
}

/// Opens `rel` below `root`, one component at a time. With `create`, missing
/// directories are made (mode 0755, owned by the caller). `label` names the
/// tree in messages. Returns a descriptor the caller closes. `root` stays open.
pub fn openBelow(root: i32, rel: []const u8, create: bool, label: []const u8, diag: *Diag) Error!i32 {
    var cur = root;
    var owned = false;
    errdefer if (owned) close(cur);

    var consumed: usize = 0;
    var parts = mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        const part_end = consumed + part.len;
        defer consumed = part_end + 1;
        if (part.len == 0 or mem.eql(u8, part, ".")) continue;
        if (mem.eql(u8, part, "..") or part.len > max_component) {
            diag.set("refusing {s}/{s}: unsafe path component", .{ label, rel[0..part_end] });
            return error.Unsafe;
        }
        var name_buf: [max_component + 1]u8 = undefined;
        @memcpy(name_buf[0..part.len], part);
        name_buf[part.len] = 0;
        const name: [*:0]const u8 = @ptrCast(&name_buf);

        var rc = linux.openat(cur, name, dir_flags, 0);
        if (linux.errno(rc) == .NOENT and create) {
            const made = linux.mkdirat(cur, name, 0o755);
            if (linux.errno(made) != .SUCCESS) {
                diag.set("mkdir {s}/{s}: {s}", .{ label, rel[0..part_end], @tagName(linux.errno(made)) });
                return error.Syscall;
            }
            rc = linux.openat(cur, name, dir_flags, 0);
        }
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT => {
                diag.set("{s}/{s} does not exist", .{ label, rel[0..part_end] });
                return error.Missing;
            },
            .LOOP, .NOTDIR => {
                diag.set("refusing {s}/{s}: it is a symbolic link or not a directory", .{ label, rel[0..part_end] });
                return error.Unsafe;
            },
            else => |e| {
                diag.set("open {s}/{s}: {s}", .{ label, rel[0..part_end], @tagName(e) });
                return error.Syscall;
            },
        }
        const next: i32 = @intCast(rc);
        if (owned) close(cur);
        cur = next;
        owned = true;
    }
    if (!owned) {
        // `rel` named the root itself; hand out an independent descriptor.
        const dup = linux.openat(root, ".", dir_flags, 0);
        if (linux.errno(dup) != .SUCCESS) {
            diag.set("open {s}: {s}", .{ label, @tagName(linux.errno(dup)) });
            return error.Syscall;
        }
        return @intCast(dup);
    }
    return cur;
}

/// Like `openBelow` with creation, then gives the directory to `owner`. The
/// ownership change is made on the descriptor, so it cannot land elsewhere.
pub fn ensureOwnedDir(root: i32, rel: []const u8, owner: Owner, label: []const u8, diag: *Diag) Error!i32 {
    const fd = try openBelow(root, rel, true, label, diag);
    errdefer close(fd);
    try chownFd(fd, owner, label, rel, diag);
    return fd;
}

pub fn chownFd(fd: i32, owner: Owner, label: []const u8, rel: []const u8, diag: *Diag) Error!void {
    const rc = linux.fchown(fd, owner.uid, owner.gid);
    if (linux.errno(rc) == .SUCCESS) return;
    diag.set("chown {s}/{s}: {s}", .{ label, rel, @tagName(linux.errno(rc)) });
    return error.Syscall;
}

/// Bind-mounts `source` (a directory of the read-only image, named by the agent
/// and out of the job's reach) over the directory `fd` refers to, then proves
/// the result cannot be written: whatever the directory held before is hidden
/// and nothing can be added. `fd` is not changed; reopen it to see the mount.
pub fn bindReadOnlyOnFd(fd: i32, source: [*:0]const u8, diag: *Diag) Error!void {
    var buf: [40]u8 = undefined;
    const target = mem.printSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch return error.Syscall;
    const rc = linux.mount(source, target, null, linux.MS.BIND, 0);
    if (linux.errno(rc) != .SUCCESS) {
        diag.set("bind mount of {s}: {s}", .{ mem.span(source), @tagName(linux.errno(rc)) });
        return error.Syscall;
    }
}

/// Whether creating an entry in the directory fails because the file system is
/// read-only. Anything else, including success (the probe is removed), is false.
pub fn isReadOnly(dir: i32) bool {
    const probe = ".ci-guest-write-probe";
    const rc = linux.mkdirat(dir, probe, 0o700);
    switch (linux.errno(rc)) {
        .ROFS => return true,
        .SUCCESS => {
            _ = linux.unlinkat(dir, probe, linux.AT.REMOVEDIR);
            return false;
        },
        else => return false,
    }
}

/// Unmounts what `bindReadOnlyOnFd` mounted over `fd`, through the descriptor
/// and not through any name. `fd` must be the one that was open when the mount
/// was made: it refers to the directory the mount covers, in the file system
/// below it. The kernel resolves `/proc/self/fd/N` to that exact directory and
/// then to the mount on top of it, so renaming the directory or any parent of
/// it, as a job can on the cache disk, changes nothing. A descriptor opened
/// after the mount would name the mount's own root and keep it busy; `fd`
/// itself does not, but it keeps the file system below busy, so close it before
/// unmounting that. With `detach` the mount is detached lazily instead, which
/// is for error paths: the mount is read-only and has nothing to write back.
pub fn unmountFd(fd: i32, detach: bool, diag: *Diag) Error!void {
    var buf: [40]u8 = undefined;
    const target = mem.printSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch return error.Syscall;
    const mnt_detach = 2;
    const rc = linux.umount2(target, if (detach) mnt_detach else 0);
    if (linux.errno(rc) == .SUCCESS) return;
    diag.set("unmount of the package mount: {s}", .{@tagName(linux.errno(rc))});
    return error.Syscall;
}

/// Reads a regular file below `root`. No component may be a symbolic link and
/// the file itself must be a regular file; anything else is `Unsafe`, an absent
/// file is `Missing`, and neither is mistaken for the other.
pub fn readFileBelow(
    gpa: Allocator,
    root: i32,
    rel: []const u8,
    max: usize,
    label: []const u8,
    diag: *Diag,
) (Error || error{ FileTooBig, OutOfMemory })![]u8 {
    const slash = mem.findScalarLast(u8, rel, '/');
    const dir_rel = if (slash) |i| rel[0..i] else "";
    const base = if (slash) |i| rel[i + 1 ..] else rel;
    if (base.len == 0 or base.len > max_component or mem.eql(u8, base, "..") or mem.eql(u8, base, ".")) {
        diag.set("refusing {s}/{s}: unsafe path component", .{ label, rel });
        return error.Unsafe;
    }
    const dir = try openBelow(root, dir_rel, false, label, diag);
    defer close(dir);
    var name_buf: [max_component + 1]u8 = undefined;
    @memcpy(name_buf[0..base.len], base);
    name_buf[base.len] = 0;
    const name: [*:0]const u8 = @ptrCast(&name_buf);
    // O_NONBLOCK so that a FIFO in the tree cannot hang the agent; regular files ignore it.
    const rc = linux.openat(dir, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT => {
            diag.set("{s}/{s} does not exist", .{ label, rel });
            return error.Missing;
        },
        .LOOP => {
            diag.set("refusing {s}/{s}: it is a symbolic link", .{ label, rel });
            return error.Unsafe;
        },
        else => |e| {
            diag.set("open {s}/{s}: {s}", .{ label, rel, @tagName(e) });
            return error.Syscall;
        },
    }
    const fd: i32 = @intCast(rc);
    defer close(fd);
    var st: linux.Statx = undefined;
    const st_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    if (linux.errno(st_rc) != .SUCCESS or !linux.S.ISREG(st.mode)) {
        diag.set("refusing {s}/{s}: not a regular file", .{ label, rel });
        return error.Unsafe;
    }
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| {
                diag.set("read {s}/{s}: {s}", .{ label, rel, @tagName(e) });
                return error.Syscall;
            },
        }
        if (n == 0) break;
        if (buf.items.len + n > max) {
            diag.set("{s}/{s} is larger than {d} bytes", .{ label, rel, max });
            return error.FileTooBig;
        }
        try buf.appendSlice(gpa, chunk[0..n]);
    }
    return buf.toOwnedSlice(gpa);
}

/// Mounts over the directory `fd` refers to, not over whatever its name
/// resolves to later.
pub fn mountOnFd(
    fd: i32,
    source: [*:0]const u8,
    fstype: [*:0]const u8,
    flags: u32,
    data: ?[*:0]const u8,
    diag: *Diag,
) Error!void {
    var buf: [40]u8 = undefined;
    const target = mem.printSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch return error.Syscall;
    const rc = linux.mount(source, target, fstype, flags, if (data) |d| @intFromPtr(d) else 0);
    if (linux.errno(rc) == .SUCCESS) return;
    diag.set("mount {s}: {s}", .{ mem.span(fstype), @tagName(linux.errno(rc)) });
    return error.Syscall;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn mkdirT(fd: i32, name: [*:0]const u8) !void {
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(fd, name, 0o755)));
}

fn symlinkT(target: [*:0]const u8, fd: i32, name: [*:0]const u8) !void {
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat(target, fd, name)));
}

fn touchT(fd: i32, name: [*:0]const u8) !void {
    const rc = linux.openat(fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    close(@intCast(rc));
}

fn existsT(fd: i32, name: [*:0]const u8) bool {
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS;
}

fn expectRefused(root: i32, rel: []const u8, create: bool, want_in_message: []const u8) !void {
    var diag: Diag = .{};
    try testing.expectError(error.Unsafe, openBelow(root, rel, create, "cache", &diag));
    try testing.expect(mem.find(u8, diag.text(), want_in_message) != null);
}

test "openBelow creates a chain of directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var diag: Diag = .{};
    const fd = try openBelow(tmp.dir.handle, "frontend/node_modules", true, "src", &diag);
    defer close(fd);
    try testing.expect(existsT(tmp.dir.handle, "frontend"));
    try testing.expect(existsT(tmp.dir.handle, "frontend/node_modules"));
    // An existing chain opens again, and an empty path opens the root itself.
    close(try openBelow(tmp.dir.handle, "frontend/node_modules", false, "src", &diag));
    close(try openBelow(tmp.dir.handle, "", false, "src", &diag));
}

test "openBelow refuses a symlink at the last component and touches nothing behind it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    try mkdirT(root, "victim");
    try symlinkT("victim", root, "home");
    try expectRefused(root, "home", true, "cache/home");
    try expectRefused(root, "home", false, "cache/home");
    try testing.expect(!existsT(root, "victim/x"));
}

test "openBelow refuses a symlink to a file, a dangling one and a plain file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    try touchT(root, "core_pattern");
    try symlinkT("core_pattern", root, "home");
    try symlinkT("nowhere", root, "dangling");
    try touchT(root, "zig-pkg");
    try expectRefused(root, "home", true, "cache/home");
    try expectRefused(root, "dangling", true, "cache/dangling");
    try expectRefused(root, "zig-pkg", true, "cache/zig-pkg");
    try testing.expect(!existsT(root, "nowhere"));
}

test "openBelow refuses a symlink in the middle and creates nothing behind it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    try mkdirT(root, "elsewhere");
    try symlinkT("elsewhere", root, "frontend");
    try expectRefused(root, "frontend/node_modules", true, "cache/frontend");
    try testing.expect(!existsT(root, "elsewhere/node_modules"));

    // A real directory whose child is a link is refused at the child.
    try mkdirT(root, "real");
    try symlinkT("elsewhere", root, "real/node_modules");
    try expectRefused(root, "real/node_modules", true, "cache/real/node_modules");
}

test "openBelow refuses dot-dot and overlong components" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var diag: Diag = .{};
    try testing.expectError(error.Unsafe, openBelow(tmp.dir.handle, "a/../b", true, "cache", &diag));
    const long: [max_component + 1]u8 = @splat('x');
    try testing.expectError(error.Unsafe, openBelow(tmp.dir.handle, &long, true, "cache", &diag));
}

test "ensureOwnedDir gives an existing or new directory to the owner through its descriptor" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    const me: Owner = .{ .uid = linux.getuid(), .gid = linux.getgid() };
    var diag: Diag = .{};
    close(try ensureOwnedDir(root, "zig-global", me, "cache", &diag));
    close(try ensureOwnedDir(root, "zig-global", me, "cache", &diag));

    try symlinkT("zig-global", root, "home");
    try testing.expectError(error.Unsafe, ensureOwnedDir(root, "home", me, "cache", &diag));
    try testing.expect(mem.find(u8, diag.text(), "cache/home") != null);
}

test "an opened directory is not redirected when its name is replaced by a link" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    var diag: Diag = .{};
    const fd = try openBelow(root, "zig-pkg", true, "src", &diag);
    defer close(fd);
    try mkdirT(root, "other");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.renameat(root, "zig-pkg", root, "moved")));
    try symlinkT("other", root, "zig-pkg");
    // The descriptor still names the original directory.
    try touchT(fd, "marker");
    try testing.expect(existsT(root, "moved/marker"));
    try testing.expect(!existsT(root, "other/marker"));
}

test "isReadOnly is false for a writable directory and removes its probe" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expect(!isReadOnly(tmp.dir.handle));
    try testing.expect(!existsT(tmp.dir.handle, ".ci-guest-write-probe"));
}

test "readFileBelow reads regular files and tells absent from refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    var diag: Diag = .{};
    try mkdirT(root, "frontend");
    const fd = linux.openat(root, "frontend/package.json", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    _ = linux.write(@intCast(fd), "{}", 2);
    close(@intCast(fd));

    const bytes = try readFileBelow(testing.allocator, root, "frontend/package.json", 100, "src", &diag);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{}", bytes);

    try testing.expectError(error.Missing, readFileBelow(testing.allocator, root, "frontend/bun.lock", 100, "src", &diag));
    try testing.expectError(error.Missing, readFileBelow(testing.allocator, root, "nodir/x", 100, "src", &diag));
    try testing.expectError(error.FileTooBig, readFileBelow(testing.allocator, root, "frontend/package.json", 1, "src", &diag));
}

test "readFileBelow refuses links, directories and links in the path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    var diag: Diag = .{};
    try mkdirT(root, "image");
    try touchT(root, "image/secret");
    try mkdirT(root, "frontend");
    try symlinkT("../image/secret", root, "frontend/bun.lock");
    try symlinkT("image", root, "linked");
    try mkdirT(root, "frontend/package.json");

    try testing.expectError(error.Unsafe, readFileBelow(testing.allocator, root, "frontend/bun.lock", 100, "src", &diag));
    try testing.expect(mem.find(u8, diag.text(), "src/frontend/bun.lock") != null);
    try testing.expectError(error.Unsafe, readFileBelow(testing.allocator, root, "linked/secret", 100, "src", &diag));
    try testing.expectError(error.Unsafe, readFileBelow(testing.allocator, root, "frontend/package.json", 100, "src", &diag));
}
