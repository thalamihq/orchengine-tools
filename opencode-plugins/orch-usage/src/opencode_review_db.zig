//! Read-only loader of the sessions, messages and tool calls the usage review
//! reports on (`orch-usage review`). Opens `opencode.db` read-only and never
//! writes; see `opencode_db.zig` for the credential and quota-side reads.
//!
//! Schema facts relied on (OpenCode 2):
//! - `session_v2(id, title, directory, parent_id, fork_session_id,
//!   fork_boundary, agent, idle_outcome, ...)`; `fork_boundary` is JSON
//!   `{"type":"before"|"through","messageID":...}` and a fork repeats its
//!   parent's messages up to that boundary (by `seq`), which the review skips.
//! - `session_message(id, session_id, type, seq, time_created, data)`; types
//!   `assistant`, `user`, `compaction` carry the review's numbers, any other
//!   type only counts as activity.
//! - Tool calls are `session_part` rows with `type = 'tool'` (`data` has
//!   `name` and `state{status,input,content,metadata{exit,truncated}}`), and,
//!   in older databases and fixtures, objects inside the assistant message's
//!   `data.content` array with the same shape.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const opencode_db = @import("opencode_db.zig");
const review_data = @import("review_data.zig");
const sqlite = @import("sqlite.zig");

pub const Error = error{UnsupportedOpenCodeSchema} || opencode_db.Error;

const Boundary = struct { before: bool, seq: i64 };

const SessionRow = struct {
    id: []const u8,
    title: []const u8,
    directory: []const u8,
    parent_id: ?[]const u8,
    fork_session_id: ?[]const u8,
    agent: ?[]const u8,
    idle_outcome: ?[]const u8,
    boundary: ?Boundary = null,

    fn isSubagent(self: SessionRow) bool {
        return self.parent_id != null and self.fork_session_id == null;
    }

    fn inherits(self: SessionRow, seq: i64) bool {
        const boundary = self.boundary orelse return false;
        return if (boundary.before) seq < boundary.seq else seq <= boundary.seq;
    }
};

/// Sessions with at least one message created in `[from_ms, to_ms)`, in the
/// database's row order, each with those messages (fork copies excluded).
pub fn load(arena: Allocator, io: Io, db_path: []const u8, from_ms: i64, to_ms: i64) Error!review_data.Loaded {
    var db = try opencode_db.openReadOnly(arena, io, db_path);
    defer db.deinit();
    try requireTables(&db);
    const rows = try readSessionRows(arena, &db);
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    for (rows, 0..) |row, i| try index.put(arena, row.id, @intCast(i));

    const lists = try arena.alloc(std.ArrayList(review_data.Message), rows.len);
    for (lists) |*list| list.* = .empty;
    var where: std.StringHashMapUnmanaged(Position) = .empty;
    try readMessages(arena, &db, rows, &index, lists, &where, from_ms, to_ms);
    try readTools(arena, &db, lists, &where, from_ms, to_ms);

    var sessions: std.ArrayList(review_data.Session) = .empty;
    for (rows, lists) |row, list| {
        if (list.items.len == 0) continue;
        try sessions.append(arena, .{
            .id = row.id,
            .title = row.title,
            .directory = row.directory,
            .agent = row.agent,
            .idle_outcome = row.idle_outcome,
            .is_subagent = row.isSubagent(),
            .inherited = try countInherited(&db, row),
            .messages = list.items,
        });
    }
    return .{ .sessions = try sessions.toOwnedSlice(arena) };
}

fn requireTables(db: *sqlite.Db) Error!void {
    var stmt = try db.prepare(
        "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('session_v2', 'session_message', 'session_part')",
    );
    defer stmt.deinit();
    if (!try stmt.step() or stmt.columnInt(0) != 3) return error.UnsupportedOpenCodeSchema;
}

fn dupText(arena: Allocator, stmt: *sqlite.Stmt, column: c_int) Allocator.Error!?[]const u8 {
    const value = stmt.columnText(column) orelse return null;
    if (value.len == 0) return null;
    return try arena.dupe(u8, value);
}

fn readSessionRows(arena: Allocator, db: *sqlite.Db) Error![]SessionRow {
    var stmt = try db.prepare(
        "SELECT id, title, directory, parent_id, fork_session_id," ++
            " CASE WHEN json_valid(fork_boundary) THEN json_extract(fork_boundary, '$.type') END," ++
            " CASE WHEN json_valid(fork_boundary) THEN json_extract(fork_boundary, '$.messageID') END," ++
            " agent, idle_outcome FROM session_v2 ORDER BY rowid",
    );
    defer stmt.deinit();
    var list: std.ArrayList(SessionRow) = .empty;
    while (try stmt.step()) {
        var row: SessionRow = .{
            .id = try arena.dupe(u8, stmt.columnText(0) orelse continue),
            .title = try arena.dupe(u8, stmt.columnText(1) orelse ""),
            .directory = try arena.dupe(u8, stmt.columnText(2) orelse ""),
            .parent_id = try dupText(arena, &stmt, 3),
            .fork_session_id = try dupText(arena, &stmt, 4),
            .agent = try dupText(arena, &stmt, 7),
            .idle_outcome = try dupText(arena, &stmt, 8),
        };
        if (row.fork_session_id != null) row.boundary = try resolveBoundary(db, stmt.columnText(5), stmt.columnText(6));
        try list.append(arena, row);
    }
    return list.toOwnedSlice(arena);
}

/// The boundary message's `seq`: looked up by id, else the `_<number>` suffix
/// of the id. Null when the boundary is missing, malformed or unresolvable.
fn resolveBoundary(db: *sqlite.Db, kind: ?[]const u8, message_id: ?[]const u8) Error!?Boundary {
    const id = message_id orelse return null;
    const name = kind orelse return null;
    const before = mem.eql(u8, name, "before");
    if (!before and !mem.eql(u8, name, "through")) return null;
    var stmt = try db.prepare("SELECT seq FROM session_message WHERE id = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, id);
    if (try stmt.step()) return .{ .before = before, .seq = stmt.columnInt(0) };
    const underscore = mem.findScalarLast(u8, id, '_') orelse return null;
    const seq = std.fmt.parseInt(i64, id[underscore + 1 ..], 10) catch return null;
    return .{ .before = before, .seq = seq };
}

fn countInherited(db: *sqlite.Db, row: SessionRow) Error!u32 {
    const boundary = row.boundary orelse return 0;
    var stmt = try db.prepare("SELECT count(*) FROM session_message WHERE session_id = ?1 AND seq < ?2");
    defer stmt.deinit();
    try stmt.bindText(1, row.id);
    try stmt.bindInt(2, if (boundary.before) boundary.seq else boundary.seq + 1);
    if (!try stmt.step()) return 0;
    return @intCast(@max(0, stmt.columnInt(0)));
}

const Position = struct { session: u32, index: u32 };

fn count(stmt: *sqlite.Stmt, column: c_int) u64 {
    const value = stmt.columnInt(column);
    return if (value > 0) @intCast(value) else 0;
}

fn kindOf(name: []const u8) review_data.MessageKind {
    return std.meta.stringToEnum(review_data.MessageKind, name) orelse .other;
}

const messages_sql =
    "SELECT id, session_id, type, seq, time_created," ++
    " CAST(json_extract(data, '$.time.completed') AS INTEGER)," ++
    " json_extract(data, '$.model.providerID'), json_extract(data, '$.model.id'), json_extract(data, '$.model.variant')," ++
    " json_extract(data, '$.finish')," ++
    " json_extract(data, '$.tokens.input'), json_extract(data, '$.tokens.output'), json_extract(data, '$.tokens.reasoning')," ++
    " json_extract(data, '$.tokens.cache.read'), json_extract(data, '$.tokens.cache.write')" ++
    " FROM session_message WHERE time_created >= ?1 AND time_created < ?2 AND json_valid(data)" ++
    " ORDER BY session_id, seq";

fn readMessages(
    arena: Allocator,
    db: *sqlite.Db,
    rows: []const SessionRow,
    index: *const std.StringHashMapUnmanaged(u32),
    lists: []std.ArrayList(review_data.Message),
    where: *std.StringHashMapUnmanaged(Position),
    from_ms: i64,
    to_ms: i64,
) Error!void {
    var stmt = try db.prepare(messages_sql);
    defer stmt.deinit();
    try stmt.bindInt(1, from_ms);
    try stmt.bindInt(2, to_ms);
    while (try stmt.step()) {
        const session = index.get(stmt.columnText(1) orelse continue) orelse continue;
        const seq = stmt.columnInt(3);
        if (rows[session].inherits(seq)) continue;
        const message = try readMessage(arena, &stmt, seq);
        const list = &lists[session];
        if (message.kind == .assistant) {
            try where.put(arena, try arena.dupe(u8, stmt.columnText(0) orelse continue), .{ .session = session, .index = @intCast(list.items.len) });
        }
        try list.append(arena, message);
    }
}

fn readMessage(arena: Allocator, stmt: *sqlite.Stmt, seq: i64) Allocator.Error!review_data.Message {
    const kind = kindOf(stmt.columnText(2) orelse "");
    var message: review_data.Message = .{ .kind = kind, .seq = seq, .time_ms = stmt.columnInt(4) };
    if (kind != .assistant) return message;
    const model_id = stmt.columnText(7);
    message.completed_ms = @max(0, stmt.columnInt(5));
    message.model_id = if (model_id) |id| try arena.dupe(u8, id) else "unknown";
    message.provider_id = if (model_id == null) "unknown" else try arena.dupe(u8, stmt.columnText(6) orelse "unknown");
    if (stmt.columnText(8)) |variant| {
        if (variant.len > 0) message.variant = try arena.dupe(u8, variant);
    }
    message.finish = try arena.dupe(u8, stmt.columnText(9) orelse "");
    message.tokens = .{
        .input = count(stmt, 10),
        .output = count(stmt, 11),
        .reasoning = count(stmt, 12),
        .cache_read = count(stmt, 13),
        .cache_write = count(stmt, 14),
    };
    return message;
}

fn jsonText(comptime path: []const u8) []const u8 {
    return "CASE WHEN json_type(d, '" ++ path ++ "') = 'text' THEN json_extract(d, '" ++ path ++ "') END";
}

fn jsonInt(comptime path: []const u8) []const u8 {
    return "CASE WHEN json_type(d, '" ++ path ++ "') IN ('integer', 'real') THEN CAST(json_extract(d, '" ++ path ++ "') AS INTEGER) END";
}

/// The tool's output as one text: array parts joined by newlines, as the
/// TypeScript review did.
const output_sql =
    "CASE json_type(d, '$.state.content')" ++
    " WHEN 'array' THEN COALESCE((SELECT group_concat(CASE e.type WHEN 'text' THEN e.value" ++
    " WHEN 'object' THEN COALESCE(CASE json_type(e.value, '$.text') WHEN 'text' THEN json_extract(e.value, '$.text') END, '')" ++
    " ELSE '' END, char(10)) FROM json_each(d, '$.state.content') e), '')" ++
    " WHEN 'text' THEN json_extract(d, '$.state.content')" ++
    " ELSE '' END";

const tools_sql =
    "WITH msgs AS MATERIALIZED (SELECT id, time_created, data FROM session_message" ++
    " WHERE type = 'assistant' AND time_created >= ?1 AND time_created < ?2 AND json_valid(data))," ++
    " parts AS MATERIALIZED (" ++
    "SELECT p.message_id AS message_id, 0 AS src, p.ordinal AS ord, p.data AS d, m.time_created AS fallback" ++
    " FROM session_part p JOIN msgs m ON m.id = p.message_id WHERE p.type = 'tool' AND json_valid(p.data)" ++
    " UNION ALL SELECT m.id, 1, CAST(c.key AS INTEGER), c.value, m.time_created" ++
    " FROM msgs m, json_each(m.data, '$.content') c WHERE json_type(m.data, '$.content') = 'array'" ++
    " AND CASE WHEN c.type = 'object' THEN json_extract(c.value, '$.type') END = 'tool')," ++
    " named AS (SELECT message_id, src, ord, d, fallback, " ++ jsonText("$.name") ++ " AS name, " ++ output_sql ++ " AS joined FROM parts)" ++
    " SELECT message_id, name, " ++ jsonText("$.state.status") ++ ", " ++ jsonText("$.state.input.path") ++ ", " ++
    jsonText("$.state.input.command") ++ ", " ++ jsonText("$.state.input.pattern") ++ ", " ++
    jsonInt("$.state.input.offset") ++ ", " ++ jsonInt("$.state.input.limit") ++ ", " ++ jsonInt("$.state.metadata.exit") ++ ", " ++
    "json_type(d, '$.state.metadata.truncated') = 'true'," ++
    " COALESCE(NULLIF(" ++ jsonInt("$.state.time.created") ++ ", 0), NULLIF(" ++ jsonInt("$.time.created") ++ ", 0), fallback)," ++
    " length(CAST(joined AS BLOB)), CASE WHEN name IN ('shell', 'bash') THEN joined END" ++
    " FROM named WHERE name IS NOT NULL AND name <> '' ORDER BY message_id, src, ord";

fn readTools(
    arena: Allocator,
    db: *sqlite.Db,
    lists: []std.ArrayList(review_data.Message),
    where: *const std.StringHashMapUnmanaged(Position),
    from_ms: i64,
    to_ms: i64,
) Error!void {
    var stmt = try db.prepare(tools_sql);
    defer stmt.deinit();
    try stmt.bindInt(1, from_ms);
    try stmt.bindInt(2, to_ms);
    var current: ?Position = null;
    var current_id: []const u8 = "";
    var tools: std.ArrayList(review_data.ToolCall) = .empty;
    while (try stmt.step()) {
        const id = stmt.columnText(0) orelse continue;
        if (!mem.eql(u8, id, current_id)) {
            if (current) |position| lists[position.session].items[position.index].tools = try tools.toOwnedSlice(arena);
            tools = .empty;
            current = where.get(id);
            current_id = try arena.dupe(u8, id);
        }
        if (current != null) try tools.append(arena, try readTool(arena, &stmt));
    }
    if (current) |position| lists[position.session].items[position.index].tools = try tools.toOwnedSlice(arena);
}

fn readTool(arena: Allocator, stmt: *sqlite.Stmt) Allocator.Error!review_data.ToolCall {
    const output = stmt.columnText(12) orelse "";
    return .{
        .name = try arena.dupe(u8, stmt.columnText(1) orelse ""),
        .status = try arena.dupe(u8, stmt.columnText(2) orelse ""),
        .path = try arena.dupe(u8, stmt.columnText(3) orelse ""),
        .command = try arena.dupe(u8, stmt.columnText(4) orelse ""),
        .pattern = try arena.dupe(u8, stmt.columnText(5) orelse ""),
        .offset = stmt.columnOptionalInt(6),
        .limit = stmt.columnOptionalInt(7),
        .exit_code = stmt.columnOptionalInt(8),
        .truncated = stmt.columnInt(9) != 0,
        .time_ms = stmt.columnInt(10),
        .output_bytes = @intCast(@max(0, stmt.columnInt(11))),
        .failure_text = hasFailureLine(output),
    };
}

const failure_prefixes = [_][]const u8{ "fail", "--- fail:", "panic:", "not ok", "error:", "error ts", "make: ***" };

/// A line that starts like a failed test or build (`FAIL`, `panic:`,
/// `exit status 1`, ...), case-insensitively.
pub fn hasFailureLine(text: []const u8) bool {
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        for (failure_prefixes) |prefix| {
            if (std.ascii.startsWithIgnoreCase(line, prefix)) return true;
        }
        const exit_prefix = "exit status ";
        if (std.ascii.startsWithIgnoreCase(line, exit_prefix) and line.len > exit_prefix.len) {
            const digit = line[exit_prefix.len];
            if (digit >= '1' and digit <= '9') return true;
        }
    }
    return false;
}

test "failure lines are found at the start of a line only" {
    try std.testing.expect(hasFailureLine("ok\nFAIL pkg 0.1s"));
    try std.testing.expect(hasFailureLine("exit status 2"));
    try std.testing.expect(!hasFailureLine("exit status 0"));
    try std.testing.expect(!hasFailureLine("all tests did not fail here"));
    try std.testing.expect(hasFailureLine("--- FAIL: TestX"));
    try std.testing.expect(!hasFailureLine(""));
}
