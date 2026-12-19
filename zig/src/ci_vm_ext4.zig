//! Reads the one thing `ci-run vm` needs from an ext4 image: whether the guest
//! left it cleanly unmounted. A guest that panics, resets or is signalled
//! after `done` can still make QEMU exit with status 0, and the cache it was
//! writing then holds a journal that was never replayed.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Problem = error{
    /// The image is missing or too short to hold a superblock.
    Unreadable,
    /// No ext2/3/4 magic where the superblock should be.
    BadMagic,
    /// The journal holds transactions that were never replayed.
    NeedsRecovery,
    /// The filesystem recorded an error.
    HasErrors,
    /// The state is anything but "cleanly unmounted" (including a mounted
    /// or orphan-carrying filesystem).
    NotClean,
};

const superblock_offset = 1024;
const magic_at = 0x38;
const state_at = 0x3a;
const incompat_at = 0x60;
const magic: u16 = 0xef53;
const state_valid: u16 = 0x1;
const state_error: u16 = 0x2;
const incompat_recover: u32 = 0x4;

pub fn problemText(p: Problem) []const u8 {
    return switch (p) {
        error.Unreadable => "the image cannot be read",
        error.BadMagic => "it is not an ext4 image",
        error.NeedsRecovery => "its journal needs recovery (the guest did not unmount it)",
        error.HasErrors => "the filesystem recorded errors",
        error.NotClean => "it was not cleanly unmounted",
    };
}

/// Succeeds only for an ext4 image whose superblock says: magic right, no
/// journal recovery pending, no errors, state exactly "valid".
pub fn checkClean(io: std.Io, path: []const u8) Problem!void {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.Unreadable;
    defer file.close(io);
    var sb: [0x64]u8 = undefined;
    const n = file.readPositionalAll(io, &sb, superblock_offset) catch return error.Unreadable;
    if (n != sb.len) return error.Unreadable;
    if (mem.readInt(u16, sb[magic_at..][0..2], .little) != magic) return error.BadMagic;
    if (mem.readInt(u32, sb[incompat_at..][0..4], .little) & incompat_recover != 0) return error.NeedsRecovery;
    const state = mem.readInt(u16, sb[state_at..][0..2], .little);
    if (state & state_error != 0) return error.HasErrors;
    if (state != state_valid) return error.NotClean;
}

// ---- tests -------------------------------------------------------------

fn format(arena: Allocator, tmp: *std.testing.TmpDir, name: []const u8) !?[]const u8 {
    const io = std.testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try arena.print("{s}/{s}", .{ base, name });
    const file = try tmp.dir.createFile(io, name, .{});
    try file.setLength(io, 16 << 20);
    file.close(io);
    const r = std.process.run(arena, io, .{ .argv = &.{ "mke2fs", "-q", "-F", "-t", "ext4", "-m", "0", path } }) catch return null;
    if (!r.term.success()) return null;
    return path;
}

fn patch(tmp: *std.testing.TmpDir, name: []const u8, offset: u64, bytes: []const u8) !void {
    const io = std.testing.io;
    const file = try tmp.dir.openFile(io, name, .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, bytes, offset);
}

test "a freshly formatted image is clean and each damaged superblock is refused for its own reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = (try format(arena.allocator(), &tmp, "ok.ext4")) orelse return error.SkipZigTest;
    try checkClean(io, path);

    // needs_recovery set: what an unreplayed journal looks like.
    try patch(&tmp, "ok.ext4", superblock_offset + incompat_at, &.{ 0x04 | 0x40 | 0x2, 0, 0, 0 });
    try std.testing.expectError(error.NeedsRecovery, checkClean(io, path));

    const wrong = (try format(arena.allocator(), &tmp, "state.ext4")).?;
    // Not valid: mounted, or never unmounted.
    try patch(&tmp, "state.ext4", superblock_offset + state_at, &.{ 0, 0 });
    try std.testing.expectError(error.NotClean, checkClean(io, wrong));
    // Valid together with the error flag.
    try patch(&tmp, "state.ext4", superblock_offset + state_at, &.{ 3, 0 });
    try std.testing.expectError(error.HasErrors, checkClean(io, wrong));
    // Valid with an orphan list still pending.
    try patch(&tmp, "state.ext4", superblock_offset + state_at, &.{ 5, 0 });
    try std.testing.expectError(error.NotClean, checkClean(io, wrong));

    const bad = (try format(arena.allocator(), &tmp, "magic.ext4")).?;
    try patch(&tmp, "magic.ext4", superblock_offset + magic_at, &.{ 0x00, 0x00 });
    try std.testing.expectError(error.BadMagic, checkClean(io, bad));
}

test "a missing or truncated image is unreadable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try std.testing.expectError(error.Unreadable, checkClean(io, "/nonexistent/cache.ext4"));
    try tmp.dir.writeFile(io, .{ .sub_path = "short", .data = "tiny" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(io, "short", &buf);
    try std.testing.expectError(error.Unreadable, checkClean(io, buf[0..n]));
}
