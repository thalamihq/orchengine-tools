//! The history database as a file: who may read it, and what to do with one
//! SQLite reports as damaged. `history.zig` calls these around opening it.
//!
//! The history holds account names and usage, so the file is private to the
//! user: this tool creates the file with mode 0600 and a directory it has to
//! create with 0700. A directory that already exists is never changed.
//!
//! A file SQLite positively reports as corrupt is never deleted: it is moved
//! aside, with its `-wal` and `-shm` companions, under a name no earlier backup
//! has, so a fresh database can take its place.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

pub const Error = Io.Dir.CreateDirPathError || Io.File.OpenError || Io.Dir.RenamePreserveError || Allocator.Error;

const file_mode = 0o600;
const dir_mode = 0o700;
/// The files SQLite keeps next to the database in WAL mode.
const companions = [_][]const u8{ "-wal", "-shm" };

/// Make the database path ready to open: create its directory (0700) and the
/// file (0600) when missing, and tighten an existing file and its WAL
/// companions to 0600 (so SQLite creates the companions with that mode too).
/// Tightening is best effort: a file we do not own cannot be changed, and the
/// database stays usable.
pub fn prepare(arena: Allocator, io: Io, db_path: []const u8) Error!void {
    if (Io.Dir.path.dirname(db_path)) |dir| {
        _ = try Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(dir_mode));
    }
    const created = Io.Dir.cwd().createFile(io, db_path, .{
        .truncate = false,
        .exclusive = true,
        .permissions = .fromMode(file_mode),
    });
    if (created) |file| file.close(io) else |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    }
    for ([_][]const u8{""} ++ companions) |suffix| {
        const path = try arena.print("{s}{s}", .{ db_path, suffix });
        // Only plain files: a directory (or anything else) in the way is not ours to chmod.
        const stat = Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        Io.Dir.cwd().setFilePermissions(io, path, .fromMode(file_mode), .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("history database permissions not tightened: {t}", .{err}),
        };
    }
}

/// Move the database and its WAL companions aside as `<path>.corrupt-<stamp_ms>`
/// (or `-<n>` more when that name is taken) and return the new name of the
/// database. Never overwrites a file. The companions go first: a stale WAL
/// next to a fresh database could be replayed into it. A file that is already
/// gone (another process moved it) is not an error.
pub fn quarantine(arena: Allocator, io: Io, db_path: []const u8, stamp_ms: i64) Error![]const u8 {
    var attempt: u32 = 0;
    const base = while (true) : (attempt += 1) {
        const name = if (attempt == 0)
            try arena.print("{s}.corrupt-{d}", .{ db_path, stamp_ms })
        else
            try arena.print("{s}.corrupt-{d}-{d}", .{ db_path, stamp_ms, attempt });
        if (!try anyExists(arena, io, name)) break name;
    };
    for (companions ++ [_][]const u8{""}) |suffix| {
        const from = try arena.print("{s}{s}", .{ db_path, suffix });
        const to = try arena.print("{s}{s}", .{ base, suffix });
        Io.Dir.cwd().renamePreserve(from, Io.Dir.cwd(), to, io) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    return base;
}

/// Whether the backup name, or a companion of it, is already taken.
fn anyExists(arena: Allocator, io: Io, base: []const u8) Allocator.Error!bool {
    for ([_][]const u8{""} ++ companions) |suffix| {
        const path = try arena.print("{s}{s}", .{ base, suffix });
        Io.Dir.cwd().access(io, path, .{}) catch continue;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn modeOf(io: Io, path: []const u8) !std.posix.mode_t {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    return stat.permissions.toMode() & 0o777;
}

test "a new database is 0600 in a new 0700 directory; an existing directory is left alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const fresh = try Io.Dir.path.join(arena, &.{ root, "state", "orch-usage", "history.sqlite" });
    try prepare(arena, testing.io, fresh);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(testing.io, try Io.Dir.path.join(arena, &.{ root, "state", "orch-usage" })));
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(testing.io, fresh));

    // A directory somebody else made keeps its mode; a loose file is tightened.
    try Io.Dir.cwd().createDirPath(testing.io, try Io.Dir.path.join(arena, &.{ root, "shared" }));
    const shared = try Io.Dir.path.join(arena, &.{ root, "shared" });
    try Io.Dir.cwd().setFilePermissions(testing.io, shared, .fromMode(0o755), .{});
    const loose = try Io.Dir.path.join(arena, &.{ shared, "history.sqlite" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shared/history.sqlite", .data = "", .flags = .{ .permissions = .fromMode(0o644) } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shared/history.sqlite-wal", .data = "", .flags = .{ .permissions = .fromMode(0o644) } });
    try Io.Dir.cwd().setFilePermissions(testing.io, loose, .fromMode(0o644), .{});
    try prepare(arena, testing.io, loose);
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), try modeOf(testing.io, shared));
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(testing.io, loose));
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(testing.io, try arena.print("{s}-wal", .{loose})));
}

test "quarantine moves the database and companions aside and never overwrites a backup" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try Io.Dir.path.join(arena, &.{ root, "history.sqlite" });

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history.sqlite", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history.sqlite-wal", .data = "first wal" });
    const one = try quarantine(arena, testing.io, path, 1000);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, try arena.print("{s}-wal", .{path}), .{}));
    const kept = try Io.Dir.cwd().readFileAlloc(testing.io, one, arena, .limited(64));
    try testing.expectEqualStrings("first", kept);
    const kept_wal = try Io.Dir.cwd().readFileAlloc(testing.io, try arena.print("{s}-wal", .{one}), arena, .limited(64));
    try testing.expectEqualStrings("first wal", kept_wal);

    // The same stamp again: the second corrupt file gets its own name.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "history.sqlite", .data = "second" });
    const two = try quarantine(arena, testing.io, path, 1000);
    try testing.expect(!mem.eql(u8, one, two));
    try testing.expectEqualStrings("first", try Io.Dir.cwd().readFileAlloc(testing.io, one, arena, .limited(64)));
    try testing.expectEqualStrings("second", try Io.Dir.cwd().readFileAlloc(testing.io, two, arena, .limited(64)));

    // Nothing to move is not an error.
    _ = try quarantine(arena, testing.io, path, 1000);
}
