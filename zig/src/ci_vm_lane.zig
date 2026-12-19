//! The cache lane of `ci-run vm`: one long-lived ext4 image per lane name.
//!
//! A job never writes the lane itself. It gets a copy-on-write clone, and the
//! clone replaces the lane only when the guest shut down cleanly, so a crash,
//! a hang or a cancelled run cannot leave a half-written cache behind.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const exec = @import("ci_vm_exec.zig");
const ext4 = @import("ci_vm_ext4.zig");
const sys = @import("ci_vm_sys.zig");

pub const Error = error{
    LaneBusy,
    ReflinkUnsupported,
    LaneFailed,
    Interrupted,
    /// The lane was replaced, but the directory flush that makes the rename
    /// durable failed: after a power loss the old image may come back.
    ReplacedNotDurable,
} || Allocator.Error;

/// Apparent size of a fresh cache. The file is sparse and cloned by reference.
pub const lane_size_bytes: u64 = 48 << 30;

pub const Shutdown = struct {
    /// The guest sent `done` (a failed check still ends with `done`).
    guest_done: bool,
    /// QEMU exited with status 0, which is what a guest power-off gives.
    qemu_exit_zero: bool,
    /// The host killed QEMU: timeout, interrupt, or protocol violation.
    killed_by_host: bool,
};

pub fn mayPromote(s: Shutdown) bool {
    return s.guest_done and s.qemu_exit_zero and !s.killed_by_host;
}

pub const Lane = struct {
    name: []const u8,
    image: []const u8,
    /// `<state>/jobs/<lane>`: only this lane's jobs live below it.
    jobs_dir: []const u8,
    lock_fd: sys.Fd,

    /// Takes the lane lock without waiting, and removes job directories a
    /// crashed earlier run of this lane left behind (the lock proves none is live).
    pub fn acquire(io: std.Io, arena: Allocator, state: []const u8, name: []const u8) Error!Lane {
        const cwd = std.Io.Dir.cwd();
        const lanes = try arena.print("{s}/lanes", .{state});
        const jobs = try arena.print("{s}/jobs/{s}", .{ state, name });
        const lane_dir = try arena.print("{s}/{s}", .{ lanes, name });
        cwd.createDirPath(io, lane_dir) catch return error.LaneFailed;
        cwd.createDirPath(io, jobs) catch return error.LaneFailed;

        const lock_path = try arena.print("{s}/{s}.lock", .{ lanes, name });
        const fd = sys.lockFile(lock_path) catch |err| switch (err) {
            error.LockBusy => return error.LaneBusy,
            else => return error.LaneFailed,
        };
        errdefer sys.close(fd);

        sweepStale(io, jobs);
        return .{
            .name = name,
            .image = try arena.print("{s}/cache.ext4", .{lane_dir}),
            .jobs_dir = jobs,
            .lock_fd = fd,
        };
    }

    /// A fresh directory path for one job of this lane (not yet created).
    pub fn jobDir(self: *const Lane, arena: Allocator, run_id: []const u8) Allocator.Error![]const u8 {
        return arena.print("{s}/{s}", .{ self.jobs_dir, run_id });
    }

    pub fn release(self: *Lane) void {
        sys.close(self.lock_fd);
    }

    /// Creates the job's private cache disk inside `job_dir` and returns its
    /// path. `cold` formats an empty one instead of cloning the lane.
    pub fn cloneFor(
        self: *const Lane,
        tool: exec.Tool,
        job_dir: []const u8,
        cold: bool,
    ) Error![]const u8 {
        const clone = try tool.arena.print("{s}/cache.ext4", .{job_dir});
        const have_lane = blk: {
            std.Io.Dir.cwd().access(tool.io, self.image, .{}) catch break :blk false;
            break :blk true;
        };
        if (cold or !have_lane) {
            try formatEmpty(tool, clone);
            return clone;
        }
        sys.reflink(self.image, clone) catch |err| switch (err) {
            error.ReflinkUnsupported => return error.ReflinkUnsupported,
            else => return error.LaneFailed,
        };
        return clone;
    }

    /// Replaces the lane with a job's cache disk. Atomic: readers of the lane
    /// path see the old or the new image, never a mix. The clone is flushed
    /// before the rename and the directory after it, so a power loss leaves
    /// either the old lane or the complete new one.
    pub fn promote(self: *const Lane, clone: []const u8) Error!void {
        return self.promoteWith(clone, sys.syncPath);
    }

    fn promoteWith(self: *const Lane, clone: []const u8, sync: *const fn ([]const u8) sys.Error!void) Error!void {
        sync(clone) catch return error.LaneFailed;
        sys.renameOver(clone, self.image) catch return error.LaneFailed;
        const dir = std.Io.Dir.path.dirname(self.image) orelse return error.ReplacedNotDurable;
        sync(dir) catch return error.ReplacedNotDurable;
    }

    /// Promotes `clone` when the shutdown allows it and the image is clean. QEMU
    /// can exit with status 0 after a guest panic or reset, so the superblock
    /// is read to see that the guest really unmounted the cache.
    pub fn settle(self: *const Lane, io: std.Io, clone: []const u8, shutdown: Shutdown) Settled {
        if (!mayPromote(shutdown)) return .kept;
        ext4.checkClean(io, clone) catch |problem| {
            std.log.warn("the cache of lane {s} is not kept: {s}", .{ self.name, ext4.problemText(problem) });
            return if (problem == error.Unreadable) .failed else .unclean;
        };
        self.promote(clone) catch |err| return switch (err) {
            error.ReplacedNotDurable => .replaced_not_durable,
            else => .failed,
        };
        return .promoted;
    }
};

/// What happened to the lane: replaced, deliberately left alone, a promotion
/// that was due but did not work (the lane is unchanged), or one that replaced
/// the lane without being able to make that durable, or an image the guest
/// left mid-write, which is discarded.
pub const Settled = enum { promoted, kept, failed, replaced_not_durable, unclean };

fn formatEmpty(tool: exec.Tool, path: []const u8) Error!void {
    const file = std.Io.Dir.cwd().createFile(tool.io, path, .{}) catch return error.LaneFailed;
    defer file.close(tool.io);
    file.setLength(tool.io, lane_size_bytes) catch return error.LaneFailed;
    tool.run(&.{
        "mke2fs", "-q",                                               "-F", "-t", "ext4", "-m", "0", "-L", "cache",
        "-E",     "lazy_itable_init=1,lazy_journal_init=1,nodiscard", path,
    }, null) catch |err| return if (err == error.Interrupted) error.Interrupted else error.LaneFailed;
}

/// Removes what a crashed run of this lane left in its own jobs directory. The
/// lane lock proves none of it is live; other lanes have other directories.
fn sweepStale(io: std.Io, jobs: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, jobs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        std.log.warn("removing leftover job directory {s}/{s}", .{ jobs, entry.name });
        dir.deleteTree(io, entry.name) catch |err| std.log.warn("cannot remove {s}: {t}", .{ entry.name, err });
    }
}

// ---- tests -------------------------------------------------------------

test "only a clean shutdown after done promotes the clone" {
    const t = true;
    const f = false;
    try std.testing.expect(mayPromote(.{ .guest_done = t, .qemu_exit_zero = t, .killed_by_host = f }));
    // done without a clean QEMU exit: the guest may have crashed while powering off.
    try std.testing.expect(!mayPromote(.{ .guest_done = t, .qemu_exit_zero = f, .killed_by_host = f }));
    // QEMU exited cleanly but the guest never finished.
    try std.testing.expect(!mayPromote(.{ .guest_done = f, .qemu_exit_zero = t, .killed_by_host = f }));
    // Anything the host had to kill is discarded, even after done.
    try std.testing.expect(!mayPromote(.{ .guest_done = t, .qemu_exit_zero = t, .killed_by_host = t }));
    try std.testing.expect(!mayPromote(.{ .guest_done = f, .qemu_exit_zero = f, .killed_by_host = t }));
}

fn tmpState(tmp: *std.testing.TmpDir, arena: Allocator) ![]const u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
}

test "a second job on the same lane is refused until the first releases it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try tmpState(&tmp, arena.allocator());
    const io = std.testing.io;

    var first = try Lane.acquire(io, arena.allocator(), state, "main");
    try std.testing.expectError(error.LaneBusy, Lane.acquire(io, arena.allocator(), state, "main"));
    var other = try Lane.acquire(io, arena.allocator(), state, "other");
    other.release();
    first.release();
    var again = try Lane.acquire(io, arena.allocator(), state, "main");
    again.release();
}

test "acquire removes leftovers of its own lane only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try tmpState(&tmp, arena.allocator());
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "jobs/main/123");
    try tmp.dir.createDirPath(io, "jobs/other/9");

    var lane = try Lane.acquire(io, arena.allocator(), state, "main");
    defer lane.release();
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "jobs/main/123", .{}));
    _ = try tmp.dir.statFile(io, "jobs/other/9", .{});
}

test "clone shares the lane's content and promote replaces the lane atomically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const state = try tmpState(&tmp, a);
    const io = std.testing.io;

    var lane = try Lane.acquire(io, a, state, "main");
    defer lane.release();
    try tmp.dir.writeFile(io, .{ .sub_path = "lanes/main/cache.ext4", .data = "old lane" });
    try tmp.dir.createDirPath(io, "jobs/main/1");
    const job_dir = try a.print("{s}/jobs/main/1", .{state});

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const clone = lane.cloneFor(.{ .io = io, .arena = a, .env = &env }, job_dir, false) catch |err| switch (err) {
        error.ReflinkUnsupported => return error.SkipZigTest,
        else => return err,
    };
    const cloned = try tmp.dir.readFileAlloc(io, "jobs/main/1/cache.ext4", a, .limited(1024));
    try std.testing.expectEqualStrings("old lane", cloned);

    // The job writes its clone; the lane stays as it was until promotion.
    try tmp.dir.writeFile(io, .{ .sub_path = "jobs/main/1/cache.ext4", .data = "new content" });
    const before = try tmp.dir.readFileAlloc(io, "lanes/main/cache.ext4", a, .limited(1024));
    try std.testing.expectEqualStrings("old lane", before);

    try lane.promote(clone);
    const after = try tmp.dir.readFileAlloc(io, "lanes/main/cache.ext4", a, .limited(1024));
    try std.testing.expectEqualStrings("new content", after);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "jobs/main/1/cache.ext4", .{}));
}

test "acquiring one lane never touches the jobs of another whose name extends it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try tmpState(&tmp, arena.allocator());
    const io = std.testing.io;

    var busy = try Lane.acquire(io, arena.allocator(), state, "pr-12");
    defer busy.release();
    const live = try busy.jobDir(arena.allocator(), "1700000000000-42");
    try std.Io.Dir.cwd().createDirPath(io, live);

    // The leftover of a crashed run of lane "pr" is swept; "pr-12"'s live job stays.
    const stale = try arena.allocator().print("{s}/jobs/pr/1-2", .{state});
    try std.Io.Dir.cwd().createDirPath(io, stale);
    var pr = try Lane.acquire(io, arena.allocator(), state, "pr");
    defer pr.release();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, stale, .{}));
    _ = try std.Io.Dir.cwd().statFile(io, live, .{});
}

/// Just enough of an ext4 superblock for `ext4.checkClean`: magic and a clean state.
const cleanSuperblock = blk: {
    var b: [1024 + 0x64]u8 = @splat(0);
    b[1024 + 0x38] = 0x53;
    b[1024 + 0x39] = 0xef;
    b[1024 + 0x3a] = 1;
    break :blk b;
};

test "a failed promotion is reported as not promoted and leaves the lane alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const state = try tmpState(&tmp, a);
    const io = std.testing.io;
    var lane = try Lane.acquire(io, a, state, "main");
    defer lane.release();
    try tmp.dir.writeFile(io, .{ .sub_path = "lanes/main/cache.ext4", .data = "old" });
    const clean: Shutdown = .{ .guest_done = true, .qemu_exit_zero = true, .killed_by_host = false };

    try std.testing.expectEqual(Settled.failed, lane.settle(io, try a.print("{s}/missing.ext4", .{state}), clean));
    const kept = try tmp.dir.readFileAlloc(io, "lanes/main/cache.ext4", a, .limited(16));
    try std.testing.expectEqualStrings("old", kept);

    try tmp.dir.writeFile(io, .{ .sub_path = "new.ext4", .data = &cleanSuperblock });
    const unclean: Shutdown = .{ .guest_done = false, .qemu_exit_zero = true, .killed_by_host = false };
    try std.testing.expectEqual(Settled.kept, lane.settle(io, try a.print("{s}/new.ext4", .{state}), unclean));
    try std.testing.expectEqual(Settled.promoted, lane.settle(io, try a.print("{s}/new.ext4", .{state}), clean));
    const now = try tmp.dir.readFileAlloc(io, "lanes/main/cache.ext4", a, .limited(4096));
    try std.testing.expectEqualSlices(u8, &cleanSuperblock, now);
}

fn failOnDirectories(path: []const u8) sys.Error!void {
    if (!mem.endsWith(u8, path, ".ext4")) return error.SysFailed;
}

test "a failed directory flush after the rename is reported as replaced, not as kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const state = try tmpState(&tmp, a);
    const io = std.testing.io;
    var lane = try Lane.acquire(io, a, state, "main");
    defer lane.release();
    try tmp.dir.writeFile(io, .{ .sub_path = "lanes/main/cache.ext4", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "new.ext4", .data = "new" });
    const clone = try a.print("{s}/new.ext4", .{state});

    try std.testing.expectError(error.ReplacedNotDurable, lane.promoteWith(clone, failOnDirectories));
    const now = try tmp.dir.readFileAlloc(io, "lanes/main/cache.ext4", a, .limited(16));
    try std.testing.expectEqualStrings("new", now);
}

const clean_run: Shutdown = .{ .guest_done = true, .qemu_exit_zero = true, .killed_by_host = false };

fn realImage(arena: Allocator, tmp: *std.testing.TmpDir, name: []const u8) !?[]const u8 {
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try arena.print("{s}/{s}", .{ base, name });
    const file = try tmp.dir.createFile(io, name, .{});
    try file.setLength(io, 16 << 20);
    file.close(io);
    const r = std.process.run(arena, io, .{ .argv = &.{ "mke2fs", "-q", "-F", "-t", "ext4", "-m", "0", path } }) catch return null;
    return if (r.term.success()) path else null;
}

test "a clean exit with a dirty cache image is discarded, a clean one is promoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const state = try tmpState(&tmp, a);
    var lane = try Lane.acquire(io, a, state, "main");
    defer lane.release();
    try tmp.dir.writeFile(io, .{ .sub_path = "lanes/main/cache.ext4", .data = "old lane" });

    // Real images, then the superblocks a panicking or reset guest leaves.
    const dirty = (try realImage(a, &tmp, "dirty.ext4")) orelse return error.SkipZigTest;
    const needs_recovery = (try realImage(a, &tmp, "recovery.ext4")).?;
    const fine = (try realImage(a, &tmp, "fine.ext4")).?;
    for ([_]struct { name: []const u8, offset: u64, bytes: []const u8 }{
        .{ .name = "dirty.ext4", .offset = 1024 + 0x3a, .bytes = &.{ 0, 0 } },
        .{ .name = "recovery.ext4", .offset = 1024 + 0x60, .bytes = &.{ 0x44, 0x02, 0, 0 } },
    }) |p| {
        const f = try tmp.dir.openFile(io, p.name, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, p.bytes, p.offset);
    }

    try std.testing.expectEqual(Settled.unclean, lane.settle(io, dirty, clean_run));
    try std.testing.expectEqual(Settled.unclean, lane.settle(io, needs_recovery, clean_run));
    const kept = try tmp.dir.readFileAlloc(io, "lanes/main/cache.ext4", a, .limited(64));
    try std.testing.expectEqualStrings("old lane", kept);
    // The discarded clones are left for the job directory's removal.
    _ = try tmp.dir.statFile(io, "dirty.ext4", .{});

    try std.testing.expectEqual(Settled.promoted, lane.settle(io, fine, clean_run));
    const now = try tmp.dir.statFile(io, "lanes/main/cache.ext4", .{});
    try std.testing.expectEqual(@as(u64, 16 << 20), now.size);
}
