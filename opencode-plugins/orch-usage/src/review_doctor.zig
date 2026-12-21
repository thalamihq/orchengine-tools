//! `orch-usage review doctor`: a quick health check of the OpenCode database
//! the review reads (schema, sessions, models, pricing coverage, forks).
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const opencode_db = @import("opencode_db.zig");
const pricing = @import("pricing.zig");
const sqlite = @import("sqlite.zig");

fn scalar(db: *sqlite.Db, sql: [:0]const u8) opencode_db.Error!i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    return if (try stmt.step()) stmt.columnInt(0) else 0;
}

fn lastMigration(arena: Allocator, db: *sqlite.Db) opencode_db.Error![]const u8 {
    var stmt = db.prepare("SELECT id FROM migration ORDER BY id DESC LIMIT 1") catch return "none";
    defer stmt.deinit();
    if (!try stmt.step()) return "none";
    return arena.dupe(u8, stmt.columnText(0) orelse "none");
}

fn unresolvedForks(db: *sqlite.Db) opencode_db.Error!i64 {
    return scalar(db,
        \\SELECT count(*) FROM session_v2 s WHERE s.fork_session_id IS NOT NULL AND json_valid(s.fork_boundary)
        \\ AND json_extract(s.fork_boundary, '$.messageID') IS NOT NULL
        \\ AND NOT EXISTS (SELECT 1 FROM session_message m WHERE m.id = json_extract(s.fork_boundary, '$.messageID'))
        \\ AND json_extract(s.fork_boundary, '$.messageID') NOT GLOB '*_[0-9]*'
    );
}

const model_counts_sql =
    "SELECT json_extract(data, '$.model.providerID'), json_extract(data, '$.model.id'), count(*) FROM session_message" ++
    " WHERE type = 'assistant' AND json_valid(data) GROUP BY 1, 2 ORDER BY 3 DESC";

pub fn run(arena: Allocator, io: Io, w: *Io.Writer, db_path: []const u8, labels_path: []const u8, quota_rows: usize, now_ms: i64) !void {
    var db = try opencode_db.openReadOnly(arena, io, db_path);
    defer db.deinit();
    const table = try pricing.PriceTable.loadLeaky(arena);
    try w.print("Database: {s}\n", .{db_path});
    const has_tables = try scalar(&db, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('session_v2', 'session_message', 'session_part')") == 3;
    try w.print("Schema: {s}\n", .{if (has_tables) "supported" else "unsupported"});
    try w.print("Migrations: {s}\n", .{try lastMigration(arena, &db)});
    if (!has_tables) return;
    try w.print("Sessions: {d}\n", .{try scalar(&db, "SELECT count(*) FROM session_v2")});
    try w.print("Assistant messages: {d}\n", .{try scalar(&db, "SELECT count(*) FROM session_message WHERE type = 'assistant'")});

    var stmt = try db.prepare(model_counts_sql);
    defer stmt.deinit();
    var unpriced: i64 = 0;
    try w.writeAll("Models: ");
    var first = true;
    while (try stmt.step()) {
        const provider = stmt.columnText(0) orelse "unknown";
        const model = stmt.columnText(1) orelse "unknown";
        try w.print("{s}{s} ({d})", .{ if (first) "" else ", ", model, stmt.columnInt(2) });
        first = false;
        if (!pricing.isFree(provider, model) and pricing.apiCostUsd(&table, provider, model, .{}, now_ms) == null) unpriced += stmt.columnInt(2);
    }
    try w.writeAll(if (first) "none\n" else "\n");
    if (unpriced == 0) try w.writeAll("Pricing: all messages priced\n") else try w.print("Pricing: {d} unpriced messages\n", .{unpriced});
    const forks = try unresolvedForks(&db);
    if (forks == 0) try w.writeAll("Fork boundaries: resolved\n") else try w.print("Fork boundaries: {d} unresolved\n", .{forks});
    try w.print("Labels: {s}\n", .{labels_path});
    try w.print("Quota: {d} stored rows in the last 7 days\n", .{quota_rows});
}
