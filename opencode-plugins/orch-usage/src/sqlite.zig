//! A small wrapper over the system SQLite C API (translated by the build
//! system, see `build.zig`). It does no allocation: text read from a row is
//! borrowed until the statement steps or resets, so callers copy it into their
//! arena. SQLite does its own file I/O, which is why no `std.Io` is needed here.
//!
//! `Db` and `Stmt` own C handles, so each has one `deinit` that cannot fail.
//! Open a `Db` at the boundary of one operation and `deinit` it before the
//! operation returns; never keep one in a data type.
const std = @import("std");
const mem = std.mem;
const c = @import("c");

pub const Error = error{
    /// The database file could not be opened (missing, or not readable).
    CannotOpen,
    /// Another connection held a lock longer than the busy timeout.
    Busy,
    /// A unique or not-null constraint failed.
    Constraint,
    /// The SQL did not compile (wrong table, column or syntax).
    Prepare,
    /// SQLite positively reports the file as not a database or as damaged
    /// (`SQLITE_NOTADB`, `SQLITE_CORRUPT`). Not a lock, permission or disk problem.
    Corrupt,
    /// Any other SQLite failure; `Db.message` has the text.
    Sqlite,
    OutOfMemory,
};

pub const OpenMode = enum {
    /// `SQLITE_OPEN_READONLY`: works while OpenCode writes the database in WAL mode.
    read_only,
    /// Read, write and create the file.
    read_write_create,
};

/// How long a statement waits for another connection's lock.
pub const default_busy_timeout_ms: c_int = 5000;

pub const Db = struct {
    handle: *c.sqlite3,

    /// `path` may be `:memory:`.
    pub fn open(path: [:0]const u8, mode: OpenMode) Error!Db {
        var handle: ?*c.sqlite3 = null;
        const flags: c_int = switch (mode) {
            .read_only => c.SQLITE_OPEN_READONLY,
            .read_write_create => c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE,
        };
        const rc = c.sqlite3_open_v2(path.ptr, &handle, flags, null);
        if (rc != c.SQLITE_OK) {
            // A handle is returned even on failure and must be closed.
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            return fromCode(rc);
        }
        const db: Db = .{ .handle = handle.? };
        _ = c.sqlite3_busy_timeout(db.handle, default_busy_timeout_ms);
        return db;
    }

    pub fn deinit(self: *Db) void {
        _ = c.sqlite3_close_v2(self.handle);
        self.* = undefined;
    }

    /// Run one or more statements that return no rows.
    pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
        const rc = c.sqlite3_exec(self.handle, sql.ptr, null, null, null);
        if (rc != c.SQLITE_OK) return fromCode(rc);
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) Error!Stmt {
        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(self.handle, sql.ptr, -1, &stmt, null);
        if (rc != c.SQLITE_OK) {
            return switch (fromCode(rc)) {
                error.Sqlite => error.Prepare,
                else => |err| err,
            };
        }
        return .{ .handle = stmt orelse return error.Prepare };
    }

    /// SQLite's text for the last failure on this connection.
    pub fn message(self: *Db) []const u8 {
        return mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// Rows changed by the last insert, update or delete.
    pub fn changes(self: *Db) usize {
        return @intCast(c.sqlite3_changes(self.handle));
    }

    /// `BEGIN IMMEDIATE`: take the write lock now so two recorders serialize
    /// instead of failing halfway.
    pub fn beginImmediate(self: *Db) Error!void {
        try self.exec("BEGIN IMMEDIATE");
    }

    pub fn commit(self: *Db) Error!void {
        try self.exec("COMMIT");
    }

    /// Undo the open transaction. Failure is ignored because the caller is
    /// already unwinding from an error.
    pub fn rollback(self: *Db) void {
        _ = c.sqlite3_exec(self.handle, "ROLLBACK", null, null, null);
    }
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
        self.* = undefined;
    }

    /// Clear bindings and rewind so the statement can run again.
    pub fn reset(self: *Stmt) Error!void {
        _ = c.sqlite3_clear_bindings(self.handle);
        const rc = c.sqlite3_reset(self.handle);
        if (rc != c.SQLITE_OK) return fromCode(rc);
    }

    /// Parameter indexes start at 1, as in SQLite.
    pub fn bindInt(self: *Stmt, index: c_int, value: i64) Error!void {
        try check(c.sqlite3_bind_int64(self.handle, index, value));
    }

    pub fn bindDouble(self: *Stmt, index: c_int, value: f64) Error!void {
        try check(c.sqlite3_bind_double(self.handle, index, value));
    }

    /// SQLite copies the text, so `value` need not outlive the call.
    pub fn bindText(self: *Stmt, index: c_int, value: []const u8) Error!void {
        const transient: c.sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));
        try check(c.sqlite3_bind_text(self.handle, index, value.ptr, @intCast(value.len), transient));
    }

    pub fn bindNull(self: *Stmt, index: c_int) Error!void {
        try check(c.sqlite3_bind_null(self.handle, index));
    }

    pub fn bindOptionalInt(self: *Stmt, index: c_int, value: ?i64) Error!void {
        if (value) |v| try self.bindInt(index, v) else try self.bindNull(index);
    }

    pub fn bindOptionalText(self: *Stmt, index: c_int, value: ?[]const u8) Error!void {
        if (value) |v| try self.bindText(index, v) else try self.bindNull(index);
    }

    /// True when a row is ready, false when the statement is done.
    pub fn step(self: *Stmt) Error!bool {
        const rc = c.sqlite3_step(self.handle);
        return switch (rc) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => fromCode(rc),
        };
    }

    /// Column indexes start at 0.
    pub fn isNull(self: *Stmt, index: c_int) bool {
        return c.sqlite3_column_type(self.handle, index) == c.SQLITE_NULL;
    }

    /// NULL reads as 0.
    pub fn columnInt(self: *Stmt, index: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, index);
    }

    /// NULL reads as 0.
    pub fn columnDouble(self: *Stmt, index: c_int) f64 {
        return c.sqlite3_column_double(self.handle, index);
    }

    pub fn columnOptionalInt(self: *Stmt, index: c_int) ?i64 {
        return if (self.isNull(index)) null else self.columnInt(index);
    }

    /// Borrowed until the next `step`, `reset` or `deinit`; null for SQL NULL.
    pub fn columnText(self: *Stmt, index: c_int) ?[]const u8 {
        if (self.isNull(index)) return null;
        const ptr = c.sqlite3_column_text(self.handle, index) orelse return null;
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, index));
        return ptr[0..len];
    }
};

fn check(rc: c_int) Error!void {
    if (rc != c.SQLITE_OK) return fromCode(rc);
}

fn fromCode(rc: c_int) Error {
    // The low byte is the primary result code; the rest is the extended code.
    return switch (rc & 0xff) {
        c.SQLITE_BUSY, c.SQLITE_LOCKED => error.Busy,
        c.SQLITE_CANTOPEN => error.CannotOpen,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_CORRUPT, c.SQLITE_NOTADB => error.Corrupt,
        c.SQLITE_NOMEM => error.OutOfMemory,
        else => error.Sqlite,
    };
}

test "in-memory round trip with every column type" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.deinit();
    try db.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, score REAL, note TEXT)");

    var insert = try db.prepare("INSERT INTO t(name, score, note) VALUES (?1, ?2, ?3)");
    defer insert.deinit();
    try insert.bindText(1, "alpha");
    try insert.bindDouble(2, 1.5);
    try insert.bindNull(3);
    try std.testing.expect(!try insert.step());
    try std.testing.expectEqual(@as(usize, 1), db.changes());

    var select = try db.prepare("SELECT id, name, score, note FROM t");
    defer select.deinit();
    try std.testing.expect(try select.step());
    try std.testing.expectEqual(@as(i64, 1), select.columnInt(0));
    try std.testing.expectEqualStrings("alpha", select.columnText(1).?);
    try std.testing.expectEqual(@as(f64, 1.5), select.columnDouble(2));
    try std.testing.expect(select.isNull(3));
    try std.testing.expectEqual(@as(?[]const u8, null), select.columnText(3));
    try std.testing.expect(!try select.step());
}

test "reset reruns a statement with new bindings" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.deinit();
    try db.exec("CREATE TABLE t(v INTEGER)");
    var insert = try db.prepare("INSERT INTO t(v) VALUES (?1)");
    defer insert.deinit();
    for ([_]i64{ 3, 4, 5 }) |v| {
        try insert.bindInt(1, v);
        _ = try insert.step();
        try insert.reset();
    }
    var sum = try db.prepare("SELECT sum(v) FROM t");
    defer sum.deinit();
    try std.testing.expect(try sum.step());
    try std.testing.expectEqual(@as(i64, 12), sum.columnInt(0));
}

test "errors map to the error set" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.deinit();
    try std.testing.expectError(error.Prepare, db.prepare("SELECT * FROM missing_table"));
    try db.exec("CREATE TABLE t(id INTEGER PRIMARY KEY)");
    try db.exec("INSERT INTO t(id) VALUES (1)");
    try std.testing.expectError(error.Constraint, db.exec("INSERT INTO t(id) VALUES (1)"));
    try std.testing.expectError(error.CannotOpen, Db.open("/nonexistent-dir-for-orch-usage/x.db", .read_only));
}

test "rollback discards an open transaction" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.deinit();
    try db.exec("CREATE TABLE t(v INTEGER)");
    try db.beginImmediate();
    try db.exec("INSERT INTO t(v) VALUES (1)");
    db.rollback();
    var count = try db.prepare("SELECT count(*) FROM t");
    defer count.deinit();
    try std.testing.expect(try count.step());
    try std.testing.expectEqual(@as(i64, 0), count.columnInt(0));
}
