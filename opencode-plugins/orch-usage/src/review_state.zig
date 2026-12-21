//! The review's own files: outcome labels (`labels.json`) and done items
//! (`done.json`). The formats are the TypeScript review's (camelCase keys,
//! `version: 1`), pretty-printed with two spaces, written atomically with mode
//! 0600 in a 0700 directory, so files written by either program load in both.
//!
//! Only a missing file counts as empty. A file that cannot be read, is not
//! valid, or has another `version` is a `Problem`: readers report it (the
//! reports show a note) and writers refuse with an error, leaving the file
//! byte-for-byte as it was. Writers hold an exclusive `flock` on
//! `<file>.lock` for their whole read-modify-write, so two processes do not
//! lose each other's updates.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const review_types = @import("review_types.zig");

pub const Error = error{ InvalidOutcome, EmptyText, StateUnreadable, StateCorrupt, StateOtherVersion } || Allocator.Error ||
    Io.File.Atomic.ReplaceError || Io.Dir.CreateFileAtomicError || Io.Dir.CreateDirPathError || Io.File.Writer.Error ||
    Io.File.OpenError || Io.File.LockError;

/// Why a state file could not be used.
pub const Problem = enum { unreadable, corrupt, other_version };

/// Which of the two state files.
pub const Subject = enum { labels, done };

fn problemError(problem: Problem) Error {
    return switch (problem) {
        .unreadable => error.StateUnreadable,
        .corrupt => error.StateCorrupt,
        .other_version => error.StateOtherVersion,
    };
}

/// One line for a report: what is missing from it and why.
pub fn note(arena: Allocator, subject: Subject, problem: Problem) Allocator.Error![]const u8 {
    const what = switch (subject) {
        .labels => "Labels",
        .done => "Done items",
    };
    const file = switch (subject) {
        .labels => "labels.json",
        .done => "done.json",
    };
    const why = switch (problem) {
        .unreadable => "cannot be read",
        .corrupt => "is not valid JSON of the expected shape",
        .other_version => "has an unsupported version",
    };
    return arena.print("{s} could not be read: {s} {s}. They are left out of this report and the file was not changed.", .{ what, file, why });
}

/// A state file's content, or why there is none to use.
fn Loaded(comptime T: type) type {
    return struct { value: T = .{}, problem: ?Problem = null };
}

const file_mode = Io.File.Permissions.fromMode(0o600);
const dir_mode = Io.File.Permissions.fromMode(0o700);
const max_file_bytes = 8 * 1024 * 1024;

/// `<path>` parsed as `T` (which has a `version`). A missing file is an empty
/// `T`; anything else that goes wrong is a `Problem`, never an empty `T`.
fn readState(comptime T: type, arena: Allocator, io: Io, path: []const u8) Allocator.Error!Loaded(T) {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .problem = .unreadable },
    };
    const parsed = std.json.parseFromSliceLeaky(T, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .problem = .corrupt },
    };
    if (parsed.version != 1) return .{ .problem = .other_version };
    return .{ .value = parsed };
}

/// The state a writer may change: a problem with the file is an error.
fn readForWrite(comptime T: type, arena: Allocator, io: Io, path: []const u8) Error!T {
    const loaded = try readState(T, arena, io, path);
    if (loaded.problem) |problem| return problemError(problem);
    return loaded.value;
}

/// An exclusive advisory lock on `<state file>.lock`, released by `release`
/// or when the process ends.
const Lock = struct {
    file: Io.File,

    fn acquire(arena: Allocator, io: Io, path: []const u8) Error!Lock {
        const dir_path = Io.Dir.path.dirname(path) orelse ".";
        _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, dir_mode);
        const lock_path = try arena.print("{s}.lock", .{path});
        const file = try Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .permissions = file_mode });
        errdefer file.close(io);
        try file.lock(io, .exclusive);
        return .{ .file = file };
    }

    fn release(self: Lock, io: Io) void {
        self.file.unlock(io);
        self.file.close(io);
    }
};

/// Replace `path` with `bytes` (temporary file + rename), creating the
/// parent directory with mode 0700.
pub fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) Error!void {
    const dir_path = Io.Dir.path.dirname(path) orelse ".";
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, dir_mode);
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = file_mode, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

fn pretty(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(value, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

// --- labels ------------------------------------------------------------------

const LabelEntry = struct {
    outcome: []const u8,
    note: ?[]const u8 = null,
    taskType: ?[]const u8 = null,
    updatedAt: i64 = 0,
};

const LabelFile = struct {
    version: u32 = 1,
    sessions: std.json.ArrayHashMap(LabelEntry) = .{},
};

pub fn parseOutcome(text: []const u8) ?review_types.LabelOutcome {
    return std.meta.stringToEnum(review_types.LabelOutcome, text);
}

/// The stored labels in file order, and the problem that kept the file from
/// being read (then there are no labels).
pub const Labels = struct {
    items: []review_types.SessionLabel,
    problem: ?Problem = null,
};

/// A missing file is no labels; any other failure is `problem`.
pub fn loadLabels(arena: Allocator, io: Io, path: []const u8) Allocator.Error!Labels {
    const loaded = try readState(LabelFile, arena, io, path);
    var list: std.ArrayList(review_types.SessionLabel) = .empty;
    for (loaded.value.sessions.map.keys(), loaded.value.sessions.map.values()) |id, entry| {
        const outcome = parseOutcome(entry.outcome) orelse continue;
        try list.append(arena, .{ .session_id = id, .outcome = outcome, .note = entry.note, .task_type = entry.taskType, .updated_at_ms = entry.updatedAt });
    }
    return .{ .items = try list.toOwnedSlice(arena), .problem = loaded.problem };
}

fn saveLabelFile(arena: Allocator, io: Io, path: []const u8, file: LabelFile) Error!void {
    try writeAtomic(io, path, try pretty(arena, file));
}

pub fn setLabel(
    arena: Allocator,
    io: Io,
    path: []const u8,
    label: review_types.SessionLabel,
) Error!void {
    const lock = try Lock.acquire(arena, io, path);
    defer lock.release(io);
    var file = try readForWrite(LabelFile, arena, io, path);
    try file.sessions.map.put(arena, label.session_id, .{
        .outcome = @tagName(label.outcome),
        .note = label.note,
        .taskType = label.task_type,
        .updatedAt = label.updated_at_ms,
    });
    try saveLabelFile(arena, io, path, file);
}

/// True when a label existed and was removed.
pub fn removeLabel(arena: Allocator, io: Io, path: []const u8, session_id: []const u8) Error!bool {
    const lock = try Lock.acquire(arena, io, path);
    defer lock.release(io);
    var file = try readForWrite(LabelFile, arena, io, path);
    if (!file.sessions.map.orderedRemove(session_id)) return false;
    try saveLabelFile(arena, io, path, file);
    return true;
}

// --- done items --------------------------------------------------------------

const DoneEntry = struct {
    id: []const u8,
    createdAt: i64,
    text: []const u8,
    sessionID: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
};

const DoneFile = struct {
    version: u32 = 1,
    items: []const DoneEntry = &.{},
};

fn toItem(entry: DoneEntry) review_types.DoneItem {
    return .{ .id = entry.id, .created_at_ms = entry.createdAt, .text = entry.text, .session_id = entry.sessionID, .tags = entry.tags };
}

/// Done items and the problem that kept the file from being read.
pub const DoneList = struct {
    items: []review_types.DoneItem,
    problem: ?Problem = null,
};

/// Done items created in `[from_ms, to_ms)`, oldest first.
pub fn listDone(arena: Allocator, io: Io, path: []const u8, from_ms: i64, to_ms: i64) Allocator.Error!DoneList {
    const loaded = try readState(DoneFile, arena, io, path);
    var list: std.ArrayList(review_types.DoneItem) = .empty;
    for (loaded.value.items) |entry| {
        if (entry.createdAt >= from_ms and entry.createdAt < to_ms) try list.append(arena, toItem(entry));
    }
    return .{ .items = try list.toOwnedSlice(arena), .problem = loaded.problem };
}

fn base36(arena: Allocator, value: u64) Allocator.Error![]const u8 {
    if (value == 0) return "0";
    var buffer: [13]u8 = undefined;
    var index: usize = buffer.len;
    var rest = value;
    while (rest > 0) : (rest /= 36) {
        index -= 1;
        buffer[index] = "0123456789abcdefghijklmnopqrstuvwxyz"[@intCast(rest % 36)];
    }
    return arena.dupe(u8, buffer[index..]);
}

/// `done_<time in base 36>_<6 random base-36 characters>`.
fn newId(arena: Allocator, io: Io, now_ms: i64) Allocator.Error![]const u8 {
    var random: [6]u8 = undefined;
    io.random(&random);
    for (&random) |*byte| byte.* = "0123456789abcdefghijklmnopqrstuvwxyz"[byte.* % 36];
    return arena.print("done_{s}_{s}", .{ try base36(arena, @intCast(now_ms)), random });
}

fn byCreated(_: void, left: DoneEntry, right: DoneEntry) bool {
    return left.createdAt < right.createdAt;
}

pub fn addDone(
    arena: Allocator,
    io: Io,
    path: []const u8,
    now_ms: i64,
    text: []const u8,
    session_id: ?[]const u8,
    tags: []const []const u8,
) Error!review_types.DoneItem {
    if (text.len == 0) return error.EmptyText;
    const entry: DoneEntry = .{ .id = try newId(arena, io, now_ms), .createdAt = now_ms, .text = text, .sessionID = session_id, .tags = tags };
    const lock = try Lock.acquire(arena, io, path);
    defer lock.release(io);
    const existing = (try readForWrite(DoneFile, arena, io, path)).items;
    const items = try arena.alloc(DoneEntry, existing.len + 1);
    @memcpy(items[0..existing.len], existing);
    items[existing.len] = entry;
    mem.sort(DoneEntry, items, {}, byCreated);
    try writeAtomic(io, path, try pretty(arena, DoneFile{ .items = items }));
    return toItem(entry);
}

// --- tests -------------------------------------------------------------------

fn tempPath(arena: Allocator, io: Io, tmp: *std.testing.TmpDir, name: []const u8) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return arena.print("{s}/state/{s}", .{ dir, name });
}

test "labels round-trip through the state directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "labels.json");

    try std.testing.expectEqual(@as(usize, 0), (try loadLabels(arena, io, path)).items.len);
    try std.testing.expect(parseOutcome("useful") != null);
    try std.testing.expect(parseOutcome("nonsense") == null);
    try setLabel(arena, io, path, .{ .session_id = "ses_test", .outcome = .rework, .note = "repeated reads", .task_type = "debug", .updated_at_ms = 42 });
    const labels = (try loadLabels(arena, io, path)).items;
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqual(review_types.LabelOutcome.rework, labels[0].outcome);
    try std.testing.expectEqualStrings("repeated reads", labels[0].note.?);
    try std.testing.expectEqualStrings("debug", labels[0].task_type.?);
    try std.testing.expect(try removeLabel(arena, io, path, "ses_test"));
    try std.testing.expect(!try removeLabel(arena, io, path, "ses_test"));
    try std.testing.expectEqual(@as(usize, 0), (try loadLabels(arena, io, path)).items.len);
}

test "labels and done items read the TypeScript file format" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const labels_path = try tempPath(arena, io, &tmp, "labels.json");
    try writeAtomic(io, labels_path,
        \\{"version":1,"sessions":{"ses_a":{"outcome":"useful","note":"n","updatedAt":5},"ses_b":{"outcome":"bogus","updatedAt":6}}}
    );
    const labels = (try loadLabels(arena, io, labels_path)).items;
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("ses_a", labels[0].session_id);

    const done_path = try tempPath(arena, io, &tmp, "done.json");
    try writeAtomic(io, done_path,
        \\{"version":1,"items":[{"id":"done_x","createdAt":10,"text":"old","tags":["a","b"]}]}
    );
    const items = (try listDone(arena, io, done_path, 0, 100)).items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(usize, 2), items[0].tags.len);
    try std.testing.expect(items[0].session_id == null);
}

test "done items persist and filter by range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "done.json");

    const item = try addDone(arena, io, path, 1_000_000, "ship the outline tool", "ses_done", &.{"tooling"});
    try std.testing.expectEqualStrings("ship the outline tool", item.text);
    try std.testing.expect(mem.startsWith(u8, item.id, "done_"));
    try std.testing.expectError(error.EmptyText, addDone(arena, io, path, 5, "", null, &.{}));
    const all = (try listDone(arena, io, path, 0, std.math.maxInt(i64))).items;
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("ses_done", all[0].session_id.?);
    try std.testing.expectEqual(@as(usize, 1), (try listDone(arena, io, path, 999_999, 1_000_001)).items.len);
    try std.testing.expectEqual(@as(usize, 0), (try listDone(arena, io, path, 990_000, 995_000)).items.len);
}

test "base 36 ids match JavaScript's toString(36)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("3zz", try base36(arena_state.allocator(), 5183));
    try std.testing.expectEqualStrings("0", try base36(arena_state.allocator(), 0));
}

const bad_files = [_]struct { bytes: []const u8, problem: Problem }{
    .{ .bytes = "{\"version\":1,\"sessions\":{\"ses_a\":", .problem = .corrupt },
    .{ .bytes = "", .problem = .corrupt },
    .{ .bytes = "[1,2]", .problem = .corrupt },
    .{ .bytes = "{\"version\":2,\"sessions\":{},\"items\":[]}", .problem = .other_version },
};

fn readBytes(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
}

test "a bad labels file is reported, never replaced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "labels.json");
    for (bad_files) |bad| {
        try writeAtomic(io, path, bad.bytes);
        const loaded = try loadLabels(arena, io, path);
        try std.testing.expectEqual(@as(usize, 0), loaded.items.len);
        try std.testing.expectEqual(bad.problem, loaded.problem.?);
        const label: review_types.SessionLabel = .{ .session_id = "ses_new", .outcome = .useful, .updated_at_ms = 1 };
        const expected: Error = if (bad.problem == .corrupt) error.StateCorrupt else error.StateOtherVersion;
        try std.testing.expectError(expected, setLabel(arena, io, path, label));
        try std.testing.expectError(expected, removeLabel(arena, io, path, "ses_a"));
        try std.testing.expectEqualStrings(bad.bytes, try readBytes(arena, io, path));
    }
}

test "a bad done file is reported, never replaced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "done.json");
    for (bad_files) |bad| {
        try writeAtomic(io, path, bad.bytes);
        const loaded = try listDone(arena, io, path, 0, std.math.maxInt(i64));
        try std.testing.expectEqual(@as(usize, 0), loaded.items.len);
        try std.testing.expectEqual(bad.problem, loaded.problem.?);
        const expected: Error = if (bad.problem == .corrupt) error.StateCorrupt else error.StateOtherVersion;
        try std.testing.expectError(expected, addDone(arena, io, path, 5, "lost?", null, &.{}));
        try std.testing.expectEqualStrings(bad.bytes, try readBytes(arena, io, path));
    }
}

test "an unreadable state file is a problem, a missing one is empty" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing = try tempPath(arena, io, &tmp, "labels.json");
    try std.testing.expect((try loadLabels(arena, io, missing)).problem == null);
    // A directory where the file should be cannot be read as one.
    const dir_path = try tempPath(arena, io, &tmp, "done.json");
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, dir_mode);
    try std.testing.expectEqual(Problem.unreadable, (try listDone(arena, io, dir_path, 0, 1)).problem.?);
    try std.testing.expectError(error.StateUnreadable, addDone(arena, io, dir_path, 5, "x", null, &.{}));
}

test "the writers' lock excludes a second holder until released" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "labels.json");

    const held = try Lock.acquire(arena, io, path);
    const other = try Io.Dir.cwd().createFile(io, try arena.print("{s}.lock", .{path}), .{ .truncate = false });
    defer other.close(io);
    try std.testing.expect(!try other.tryLock(io, .exclusive));
    held.release(io);
    try std.testing.expect(try other.tryLock(io, .exclusive));
    other.unlock(io);
}

test "state problems read as one-line notes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try note(arena_state.allocator(), .labels, .corrupt);
    try std.testing.expect(mem.startsWith(u8, text, "Labels could not be read: labels.json"));
}
