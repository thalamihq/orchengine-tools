//! Read-only access to OpenCode's `opencode.db`. This module never writes: the
//! database is opened with `SQLITE_OPEN_READONLY`, which is safe while OpenCode
//! has it open in WAL mode.
//!
//! Schema facts relied on (OpenCode 2):
//! - `credential(id, integration_id, label, value, active, time_created, ...)`;
//!   `value` is a JSON text with the secret payload, `active` is 0/1/NULL.
//! - `session_message(id, session_id, type, time_created, data, ...)` holds one
//!   row per message; assistant rows have `type = 'assistant'` and a JSON
//!   `data` with `model.providerID`, `model.id`, `credentialID`, `tokens`
//!   (`input`, `output`, `reasoning`, `cache.read`, `cache.write`), `cost` and
//!   `time.completed`. `credentialID` equals `credential.id`; rows from older
//!   versions and some providers carry none.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const Error = error{
    /// `opencode.db` does not exist at the resolved path.
    OpenCodeDbNotFound,
    /// `OPENCODE_DB=:memory:` points at a database no other process can read.
    OpenCodeDbInMemory,
} || sqlite.Error || Allocator.Error;

/// A message that finished more than this long after it was created is not
/// found by the time-index pushdown; real model calls finish in minutes.
const max_completion_lag_ms: i64 = 24 * 60 * 60 * 1000;

/// Every stored login (no refresh; an expired token is reported by the provider).
/// Rows without an integration id are skipped. `Credential.value` is parsed from
/// the stored JSON and is `null` when it does not parse.
pub fn readCredentials(arena: Allocator, io: Io, db_path: []const u8) Error![]types.Credential {
    var db = try openReadOnly(arena, io, db_path);
    defer db.deinit();
    var stmt = try db.prepare(
        "SELECT id, integration_id, label, active, value FROM credential ORDER BY time_created, id",
    );
    defer stmt.deinit();

    var list: std.ArrayList(types.Credential) = .empty;
    while (try stmt.step()) {
        const id = stmt.columnText(0) orelse continue;
        const integration_id = stmt.columnText(1) orelse continue;
        try list.append(arena, .{
            .id = try arena.dupe(u8, id),
            .integration_id = try arena.dupe(u8, integration_id),
            .label = try arena.dupe(u8, stmt.columnText(2) orelse ""),
            .active = stmt.columnInt(3) != 0,
            .value = parseValue(arena, stmt.columnText(4) orelse ""),
        });
    }
    return list.toOwnedSlice(arena);
}

fn parseValue(arena: Allocator, text: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch .null;
}

/// The CTE validates each row's JSON once (rows with malformed `data` are
/// dropped) so the outer query can use plain `json_extract`; validating per
/// column made the query four times slower. `MATERIALIZED` keeps SQLite from
/// folding the CTE away, which could evaluate `json_extract` on a bad row.
const messages_sql =
    "WITH valid AS MATERIALIZED (SELECT id, session_id, time_created, data FROM session_message" ++
    " WHERE type = 'assistant' AND time_created >= ?3 AND time_created < ?2 AND json_valid(data))" ++
    " SELECT id, session_id, at_ms, provider_id, model_id, credential_id," ++
    " tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write," ++
    " cost, created_ms, completed_ms FROM (" ++
    "SELECT id, session_id, time_created AS created_ms," ++
    " CAST(json_extract(data, '$.time.completed') AS INTEGER) AS completed_ms," ++
    " COALESCE(NULLIF(CAST(json_extract(data, '$.time.completed') AS INTEGER), 0), time_created) AS at_ms," ++
    " json_extract(data, '$.model.providerID') AS provider_id," ++
    " json_extract(data, '$.model.id') AS model_id," ++
    " json_extract(data, '$.credentialID') AS credential_id," ++
    " json_extract(data, '$.tokens.input') AS tokens_input," ++
    " json_extract(data, '$.tokens.output') AS tokens_output," ++
    " json_extract(data, '$.tokens.reasoning') AS tokens_reasoning," ++
    " json_extract(data, '$.tokens.cache.read') AS tokens_cache_read," ++
    " json_extract(data, '$.tokens.cache.write') AS tokens_cache_write," ++
    " json_extract(data, '$.cost') AS cost," ++
    " json_type(data, '$.tokens') AS tokens_type FROM valid)" ++
    " WHERE at_ms >= ?1 AND at_ms < ?2 AND provider_id IS NOT NULL AND model_id IS NOT NULL" ++
    " AND tokens_type = 'object' ORDER BY at_ms, id";

/// Assistant messages with `since_ms <= time < until_ms`, oldest first.
///
/// `Message.time_ms` is the completion time when the message has one, else its
/// creation time, so a long request counts in the span it finished in. Messages
/// without a model or without usage (still running, or aborted before usage was
/// recorded) are skipped. OpenCode copies a parent's finished messages into each
/// fork with new ids but identical times, model, tokens and cost; those copies
/// are dropped (a fingerprint counts as many times as the session holding it most
/// often), as `opencode-storage.ts` does.
pub fn readMessages(arena: Allocator, io: Io, db_path: []const u8, since_ms: i64, until_ms: i64) Error![]types.Message {
    var db = try openReadOnly(arena, io, db_path);
    defer db.deinit();
    var stmt = try db.prepare(messages_sql);
    defer stmt.deinit();
    try stmt.bindInt(1, since_ms);
    try stmt.bindInt(2, until_ms);
    try stmt.bindInt(3, since_ms -| max_completion_lag_ms);

    // The fork maps live in the arena too: they grow with the message count, like `list`.
    var forks: ForkCopies = .{};
    var list: std.ArrayList(types.Message) = .empty;
    while (try stmt.step()) {
        const message: types.Message = .{
            .id = try arena.dupe(u8, stmt.columnText(0) orelse continue),
            .session_id = try arena.dupe(u8, stmt.columnText(1) orelse ""),
            .time_ms = stmt.columnInt(2),
            .provider_id = try arena.dupe(u8, stmt.columnText(3) orelse continue),
            .model_id = try arena.dupe(u8, stmt.columnText(4) orelse continue),
            .credential_id = if (stmt.columnText(5)) |id| try arena.dupe(u8, id) else null,
            .tokens = .{
                .input = tokenCount(&stmt, 6),
                .output = tokenCount(&stmt, 7),
                .reasoning = tokenCount(&stmt, 8),
                .cache_read = tokenCount(&stmt, 9),
                .cache_write = tokenCount(&stmt, 10),
            },
            .cost_usd = if (stmt.isNull(11)) 0 else stmt.columnDouble(11),
        };
        if (stmt.columnOptionalInt(13)) |completed_ms| {
            if (completed_ms > 0 and try forks.isCopy(arena, message, stmt.columnInt(12), completed_ms)) continue;
        }
        try list.append(arena, message);
    }
    return list.toOwnedSlice(arena);
}

fn tokenCount(stmt: *sqlite.Stmt, index: c_int) u64 {
    const value = stmt.columnInt(index);
    return if (value > 0) @intCast(value) else 0;
}

const FingerprintKey = struct { fingerprint: u64, session: u64 };

/// Arena-backed view (no `deinit`): tracks how many finished messages with each fingerprint each session has, and
/// how many were kept, to drop the copies a fork makes of its parent's messages.
const ForkCopies = struct {
    per_session: std.AutoHashMapUnmanaged(FingerprintKey, u32) = .empty,
    kept: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    /// True when `message` is a copy of one already kept from another session.
    fn isCopy(self: *ForkCopies, arena: Allocator, message: types.Message, created_ms: i64, completed_ms: i64) Allocator.Error!bool {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(mem.asBytes(&created_ms));
        hasher.update(mem.asBytes(&completed_ms));
        hasher.update(message.provider_id);
        hasher.update(&.{0});
        hasher.update(message.model_id);
        hasher.update(&.{0});
        hasher.update(mem.asBytes(&message.tokens));
        hasher.update(mem.asBytes(&message.cost_usd));
        const fingerprint = hasher.final();
        const key: FingerprintKey = .{ .fingerprint = fingerprint, .session = std.hash.Wyhash.hash(0, message.session_id) };

        const session_entry = try self.per_session.getOrPutValue(arena, key, 0);
        session_entry.value_ptr.* += 1;
        const session_count = session_entry.value_ptr.*;
        const kept_entry = try self.kept.getOrPutValue(arena, fingerprint, 0);
        if (session_count <= kept_entry.value_ptr.*) return true;
        kept_entry.value_ptr.* = session_count;
        return false;
    }
};

pub fn openReadOnly(arena: Allocator, io: Io, db_path: []const u8) Error!sqlite.Db {
    if (mem.eql(u8, db_path, ":memory:")) return error.OpenCodeDbInMemory;
    Io.Dir.cwd().access(io, db_path, .{}) catch return error.OpenCodeDbNotFound;
    return sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_only);
}

// --- tests -----------------------------------------------------------------

const test_schema =
    \\CREATE TABLE credential (id text PRIMARY KEY, integration_id text, label text NOT NULL,
    \\  value text NOT NULL, connector_id text, method_id text, active integer,
    \\  time_created integer NOT NULL, time_updated integer NOT NULL);
    \\CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL,
    \\  seq integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
;

fn testDbPath(arena: Allocator, io: Io, tmp: *std.testing.TmpDir, name: []const u8) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return arena.print("{s}/{s}", .{ dir, name });
}

fn insertMessage(db: *sqlite.Db, id: []const u8, session: []const u8, kind: []const u8, created: i64, data: []const u8) !void {
    var stmt = try db.prepare("INSERT INTO session_message(id, session_id, type, seq, time_created, time_updated, data) VALUES (?1, ?2, ?3, 0, ?4, ?4, ?5)");
    defer stmt.deinit();
    try stmt.bindText(1, id);
    try stmt.bindText(2, session);
    try stmt.bindText(3, kind);
    try stmt.bindInt(4, created);
    try stmt.bindText(5, data);
    _ = try stmt.step();
}

fn buildFixture(arena: Allocator, io: Io, tmp: *std.testing.TmpDir) ![]const u8 {
    const path = try testDbPath(arena, io, tmp, "opencode.db");
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
    defer db.deinit();
    try db.exec(test_schema);
    try db.exec(
        \\INSERT INTO credential VALUES
        \\ ('cred_1', 'openai', 'Plus', '{"type":"oauth","access":"x"}', NULL, NULL, 1, 10, 10),
        \\ ('cred_2', 'openai', 'Nubank', 'not json', NULL, NULL, 0, 20, 20),
        \\ ('cred_3', NULL, 'Orphan', '{}', NULL, NULL, NULL, 30, 30)
    );
    // In range, completed later than created, with a credential.
    try insertMessage(&db, "m1", "s1", "assistant", 1000,
        \\{"model":{"id":"gpt-6","providerID":"openai"},"credentialID":"cred_1","cost":0.5,
        \\ "tokens":{"input":10,"output":20,"reasoning":3,"cache":{"read":40,"write":5}},"time":{"created":1000,"completed":1500}}
    );
    // Old row without credential id or completion time, integer cost.
    try insertMessage(&db, "m2", "s1", "assistant", 2000,
        \\{"model":{"id":"deepseek","providerID":"opencode-go"},"cost":0,"tokens":{"input":1,"output":2,"reasoning":0,"cache":{"read":0,"write":0}}}
    );
    // Not an assistant message.
    try insertMessage(&db, "m3", "s1", "user", 2100, "{\"content\":[]}");
    // Assistant message without usage (aborted).
    try insertMessage(&db, "m4", "s1", "assistant", 2200,
        \\{"model":{"id":"gpt-6","providerID":"openai"}}
    );
    // Malformed JSON must not break the query.
    try insertMessage(&db, "m5", "s1", "assistant", 2300, "{broken");
    // Outside the range.
    try insertMessage(&db, "m6", "s1", "assistant", 99_000,
        \\{"model":{"id":"gpt-6","providerID":"openai"},"tokens":{"input":1,"output":1,"cache":{"read":0,"write":0}}}
    );
    // Created before the range but completed inside it.
    try insertMessage(&db, "m7", "s2", "assistant", 400,
        \\{"model":{"id":"gpt-6","providerID":"openai"},"credentialID":"cred_2","tokens":{"input":7,"output":7,"cache":{"read":0,"write":0}},"time":{"created":400,"completed":900}}
    );
    return path;
}

test "readCredentials returns every row with an integration id and never writes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try buildFixture(arena, io, &tmp);

    const creds = try readCredentials(arena, io, path);
    try std.testing.expectEqual(@as(usize, 2), creds.len);
    try std.testing.expectEqualStrings("cred_1", creds[0].id);
    try std.testing.expectEqualStrings("openai", creds[0].integration_id);
    try std.testing.expectEqualStrings("Plus", creds[0].label);
    try std.testing.expect(creds[0].active);
    try std.testing.expectEqualStrings("oauth", creds[0].value.object.get("type").?.string);
    try std.testing.expect(!creds[1].active);
    try std.testing.expectEqual(std.json.Value.null, creds[1].value);
}

test "readMessages projects tokens, credential and completion time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try buildFixture(arena, io, &tmp);

    const messages = try readMessages(arena, io, path, 500, 10_000);
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    // m7 completed at 900, m1 at 1500, m2 has no completion so it sits at 2000.
    try std.testing.expectEqualStrings("m7", messages[0].id);
    try std.testing.expectEqual(@as(i64, 900), messages[0].time_ms);
    try std.testing.expectEqualStrings("cred_2", messages[0].credential_id.?);

    try std.testing.expectEqualStrings("m1", messages[1].id);
    try std.testing.expectEqual(@as(i64, 1500), messages[1].time_ms);
    try std.testing.expectEqualStrings("s1", messages[1].session_id);
    try std.testing.expectEqualStrings("openai", messages[1].provider_id);
    try std.testing.expectEqualStrings("gpt-6", messages[1].model_id);
    try std.testing.expectEqualStrings("cred_1", messages[1].credential_id.?);
    try std.testing.expectEqual(@as(f64, 0.5), messages[1].cost_usd);
    try std.testing.expectEqual(types.Tokens{ .input = 10, .output = 20, .reasoning = 3, .cache_read = 40, .cache_write = 5 }, messages[1].tokens);

    try std.testing.expectEqualStrings("m2", messages[2].id);
    try std.testing.expectEqual(@as(?[]const u8, null), messages[2].credential_id);
    try std.testing.expectEqual(@as(i64, 2000), messages[2].time_ms);
}

test "readMessages honors a narrower range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try buildFixture(arena, io, &tmp);

    const messages = try readMessages(arena, io, path, 1500, 2000);
    try std.testing.expectEqual(@as(usize, 1), messages.len);
    try std.testing.expectEqualStrings("m1", messages[0].id);
}

test "readMessages drops fork copies but keeps repeats inside one session" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDbPath(arena, io, &tmp, "forks.db");
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
    defer db.deinit();
    try db.exec(test_schema);
    const same =
        \\{"model":{"id":"m","providerID":"p"},"cost":1,"tokens":{"input":5,"output":5,"cache":{"read":0,"write":0}},"time":{"created":100,"completed":200}}
    ;
    try insertMessage(&db, "a1", "parent", "assistant", 100, same);
    try insertMessage(&db, "a2", "parent", "assistant", 100, same);
    try insertMessage(&db, "b1", "fork", "assistant", 100, same);
    try insertMessage(&db, "b2", "fork", "assistant", 100, same);
    try insertMessage(&db, "b3", "fork", "assistant", 100, same);
    // The fork has three copies where the parent has two: the extra one is real.
    const messages = try readMessages(arena, io, path, 0, 1000);
    try std.testing.expectEqual(@as(usize, 3), messages.len);
}

test "a missing database is a named error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    try std.testing.expectError(error.OpenCodeDbNotFound, readCredentials(arena, io, "/nonexistent/orch-usage/opencode.db"));
    try std.testing.expectError(error.OpenCodeDbInMemory, readMessages(arena, io, ":memory:", 0, 1));
}
