//! The sampled quota history: orch-usage's own SQLite database (WAL mode).
//!
//! The `provider_state` table (see `provider_state.zig`) lives in the same file.
//!
//! One table, `readings`, holds one row per sampled percent. A series is a
//! `(row_id, credential_id)` pair. `credential_id`, `pool` and `plan` are stored as `''`
//! when absent (NOT NULL), because SQLite treats NULLs as distinct in a unique
//! index and would not dedupe them; `load` maps `''` back to null / "".
//! `(row_id, credential_id, t_ms)` is unique, so re-recording or re-importing
//! the same reading is a no-op. Schema version lives in `PRAGMA user_version`.
//!
//! Recording takes the write lock up front (`BEGIN IMMEDIATE`) with a busy
//! timeout, so two processes recording at once serialize and neither loses or
//! duplicates a reading.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const history_file = @import("history_file.zig");
const rows_mod = @import("rows.zig");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const schema_version: i64 = 1;

pub const Error = error{
    /// The database was written by a newer orch-usage.
    UnsupportedSchemaVersion,
} || sqlite.Error || Allocator.Error || history_file.Error;

const schema_sql =
    \\CREATE TABLE IF NOT EXISTS readings (
    \\  id INTEGER PRIMARY KEY,
    \\  t_ms INTEGER NOT NULL,
    \\  row_id TEXT NOT NULL,
    \\  provider_id TEXT NOT NULL,
    \\  credential_id TEXT NOT NULL DEFAULT '',
    \\  pool TEXT NOT NULL DEFAULT '',
    \\  plan TEXT NOT NULL DEFAULT '',
    \\  account TEXT NOT NULL DEFAULT '',
    \\  window TEXT,
    \\  percent_remaining REAL NOT NULL,
    \\  resets_at_ms INTEGER
    \\);
    \\CREATE UNIQUE INDEX IF NOT EXISTS readings_series_time ON readings(row_id, credential_id, t_ms);
    \\CREATE INDEX IF NOT EXISTS readings_time ON readings(t_ms);
    \\CREATE TABLE IF NOT EXISTS provider_state (
    \\  source_key TEXT PRIMARY KEY,
    \\  retry_after_ms INTEGER,
    \\  strikes INTEGER NOT NULL DEFAULT 0,
    \\  last_ok_ms INTEGER,
    \\  last_rows_json TEXT,
    \\  last_attempt_ms INTEGER
    \\);
    \\CREATE TABLE IF NOT EXISTS allowance_meta (
    \\  key TEXT PRIMARY KEY,
    \\  value TEXT NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS allowance_intervals (
    \\  id INTEGER PRIMARY KEY,
    \\  provider_id TEXT NOT NULL,
    \\  pool TEXT NOT NULL DEFAULT '',
    \\  credential_id TEXT NOT NULL DEFAULT '',
    \\  window TEXT NOT NULL,
    \\  from_ms INTEGER NOT NULL,
    \\  to_ms INTEGER NOT NULL,
    \\  delta REAL NOT NULL,
    \\  precise INTEGER NOT NULL DEFAULT 0,
    \\  foreign_api_usd REAL NOT NULL DEFAULT 0,
    \\  foreign_tokens INTEGER NOT NULL DEFAULT 0,
    \\  foreign_count INTEGER NOT NULL DEFAULT 0,
    \\  UNIQUE(provider_id, pool, credential_id, window, from_ms, to_ms)
    \\);
    \\CREATE INDEX IF NOT EXISTS allowance_intervals_series ON allowance_intervals(provider_id, pool, credential_id, window, to_ms);
    \\CREATE TABLE IF NOT EXISTS allowance_interval_models (
    \\  interval_id INTEGER NOT NULL,
    \\  provider_id TEXT NOT NULL,
    \\  model_id TEXT NOT NULL,
    \\  api_usd REAL,
    \\  tokens INTEGER NOT NULL DEFAULT 0,
    \\  PRIMARY KEY(interval_id, provider_id, model_id)
    \\);
    \\CREATE TABLE IF NOT EXISTS allowance_seen (
    \\  msg_key TEXT PRIMARY KEY,
    \\  time_ms INTEGER NOT NULL,
    \\  month TEXT NOT NULL,
    \\  quota_provider TEXT NOT NULL,
    \\  pool TEXT NOT NULL DEFAULT '',
    \\  credential_id TEXT NOT NULL DEFAULT '',
    \\  msg_provider_id TEXT NOT NULL,
    \\  model_id TEXT NOT NULL,
    \\  api_usd REAL,
    \\  tokens INTEGER NOT NULL DEFAULT 0,
    \\  free INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE INDEX IF NOT EXISTS allowance_seen_time ON allowance_seen(time_ms);
    \\CREATE TABLE IF NOT EXISTS allowance_month_spend (
    \\  month TEXT NOT NULL,
    \\  provider_id TEXT NOT NULL,
    \\  pool TEXT NOT NULL DEFAULT '',
    \\  credential_id TEXT NOT NULL DEFAULT '',
    \\  api_usd REAL NOT NULL DEFAULT 0,
    \\  PRIMARY KEY(month, provider_id, pool, credential_id)
    \\);
;

/// One reading per row that has a percent (carrying the row's `pool` and `plan`), stamped
/// with the snapshot's `generated_at_ms`. A provider with `ok = false` still
/// contributes the rows it has (a multi-login provider fails when one login
/// does, yet the other logins' rows are good); stale (cached) rows contribute nothing.
pub fn readingsFromSnapshot(arena: Allocator, snapshot: types.Snapshot) Allocator.Error![]types.Reading {
    var list: std.ArrayList(types.Reading) = .empty;
    for (snapshot.providers) |provider| {
        for (provider.rows) |row| {
            // A cached row is not a new sample: recording it would make a fake flat interval.
            if (row.stale) continue;
            const percent = row.percent_remaining orelse continue;
            if (!std.math.isFinite(percent)) continue;
            try list.append(arena, .{
                .t_ms = snapshot.generated_at_ms,
                .row_id = row.id,
                .provider_id = row.provider_id,
                .credential_id = row.credential_id,
                .pool = row.pool,
                .plan = row.plan,
                .account = rows_mod.safeAccount(row.account) orelse "",
                .window = row.window,
                .percent_remaining = percent,
                .resets_at_ms = row.resets_at_ms,
            });
        }
    }
    return list.toOwnedSlice(arena);
}

/// Append readings, skipping a reading equal (percent and reset time) to the
/// series' latest stored reading at or before it. Creates the file, its
/// directory and the schema on first use. Safe to call from two processes at
/// once. Does nothing (and creates nothing) for an empty slice.
pub fn record(arena: Allocator, io: Io, db_path: []const u8, readings: []const types.Reading) Error!void {
    if (readings.len == 0) return;
    recordOnce(arena, io, db_path, readings) catch |err| switch (err) {
        error.Corrupt => {
            try repair(arena, io, db_path);
            try recordOnce(arena, io, db_path, readings);
        },
        else => return err,
    };
}

fn recordOnce(arena: Allocator, io: Io, db_path: []const u8, readings: []const types.Reading) Error!void {
    var db = try openForWrite(arena, io, db_path);
    defer db.deinit();
    _ = try insertAll(&db, readings);
}

/// Call after an operation failed with `error.Corrupt`: when the database is
/// still corrupt, move it (and its WAL companions) aside, so the next open
/// makes a fresh one, and warn on stderr. Nothing is moved when the file now
/// opens and passes `PRAGMA quick_check` (another process rebuilt it first).
/// Never deletes. Other failures (locked, permissions, disk full) propagate
/// and move nothing.
pub fn repair(arena: Allocator, io: Io, db_path: []const u8) Error!void {
    if (try stillCorrupt(arena, io, db_path)) {
        const backup = try history_file.quarantine(arena, io, db_path, Io.Clock.real.now(io).toMilliseconds());
        std.log.warn("history database was corrupt; moved it to {s} and started a new one", .{backup});
    }
}

fn stillCorrupt(arena: Allocator, io: Io, db_path: []const u8) Error!bool {
    var db = openForWrite(arena, io, db_path) catch |err| switch (err) {
        error.Corrupt => return true,
        else => return err,
    };
    defer db.deinit();
    var check = try db.prepare("PRAGMA quick_check(1)");
    defer check.deinit();
    const has_row = check.step() catch |err| switch (err) {
        error.Corrupt => return true,
        else => return err,
    };
    return !has_row or !mem.eql(u8, check.columnText(0) orelse "", "ok");
}

/// Readings with `t_ms >= since_ms`, ordered by row, then login, then time.
/// A missing history file is an empty history, not an error.
pub fn load(arena: Allocator, io: Io, db_path: []const u8, since_ms: i64) Error![]types.Reading {
    Io.Dir.cwd().access(io, db_path, .{}) catch return &.{};
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_only);
    defer db.deinit();
    var version = try db.prepare("PRAGMA user_version");
    defer version.deinit();
    if (!try version.step() or version.columnInt(0) == 0) return &.{};
    if (version.columnInt(0) > schema_version) return error.UnsupportedSchemaVersion;

    // A file made before the account column existed reads as having no account names.
    var stmt = try db.prepare(if (try hasAccountColumn(&db))
        "SELECT t_ms, row_id, provider_id, credential_id, pool, plan, window, percent_remaining, resets_at_ms, account" ++
            " FROM readings WHERE t_ms >= ?1 ORDER BY row_id, credential_id, t_ms"
    else
        "SELECT t_ms, row_id, provider_id, credential_id, pool, plan, window, percent_remaining, resets_at_ms, '' AS account" ++
            " FROM readings WHERE t_ms >= ?1 ORDER BY row_id, credential_id, t_ms");
    defer stmt.deinit();
    try stmt.bindInt(1, since_ms);
    var list: std.ArrayList(types.Reading) = .empty;
    while (try stmt.step()) {
        const credential = stmt.columnText(3) orelse "";
        try list.append(arena, .{
            .t_ms = stmt.columnInt(0),
            .row_id = try arena.dupe(u8, stmt.columnText(1) orelse continue),
            .provider_id = try arena.dupe(u8, stmt.columnText(2) orelse ""),
            .credential_id = if (credential.len == 0) null else try arena.dupe(u8, credential),
            .pool = try arena.dupe(u8, stmt.columnText(4) orelse ""),
            .plan = try arena.dupe(u8, stmt.columnText(5) orelse ""),
            // A file not yet purged (read-only here) may still hold an email from an older version.
            .account = try arena.dupe(u8, rows_mod.safeAccount(stmt.columnText(9)) orelse ""),
            .window = if (stmt.columnText(6)) |name| std.meta.stringToEnum(types.Window, name) else null,
            .percent_remaining = stmt.columnDouble(7),
            .resets_at_ms = stmt.columnOptionalInt(8),
        });
    }
    return list.toOwnedSlice(arena);
}

// --- legacy JSONL import ---------------------------------------------------

/// One line of the PR #145 `allowance-history.jsonl`.
const LegacyLine = struct {
    t: i64,
    providerId: []const u8,
    account: ?[]const u8 = null,
    family: ?[]const u8 = null,
    rowId: ?[]const u8 = null,
    window: []const u8,
    percentRemaining: f64,
    resetsAt: ?[]const u8 = null,
};

/// Import the legacy PR #145 file into the history database; returns the number
/// of readings added. Unparseable lines are skipped. Importing twice adds nothing.
///
/// Mapping from a legacy line to a `Reading`:
/// - `t` → `t_ms`; `providerId` → `provider_id`; `percentRemaining` → `percent_remaining`.
/// - `rowId` → `row_id` as stored (`google-agy.gemini.weekly`, `openai.monthly`).
///   Older lines have none; it is rebuilt as `<providerId>[.<family>].<window key>`
///   with window keys `five_hour`, `daily`, `weekly`, `monthly`. Legacy ids do not
///   carry the credential segment the current providers add, so they never match
///   a live row id; the estimator groups by provider, pool, credential and window.
/// - `pool`: the line's `family` (`gemini`, `claude_gpt`, `weekly_fable`, or ""),
///   or, when the line has no `family`, the same rule applied to `rowId`
///   (`google-agy.gemini.weekly` → `gemini`, `anthropic.weekly_fable` → `weekly_fable`,
///   `opencode-go.weekly` → "").
/// - `plan`: the lower-cased text in the last parentheses of `account`
///   (`"Plus (Plus)"` → `plus`, `"Nubank (go)"` → `go`), else "".
/// - `window`: `five_hour`→`five_hour`, `day`→`daily`, `week`→`weekly`,
///   `month`→`monthly`, anything else (`hour`, `year`, ...) → `other`.
/// - `resetsAt` (ISO 8601) → `resets_at_ms`; unparseable → null.
/// - `credential_id` is null: the legacy file stores only the display `account`
///   ("Plus (Plus)", an email address), never a credential id, and an account name
///   is not guessed into a login. Two logins of one provider that share a window
///   therefore merge into one series. The exception is an email, which is never
///   kept (see `LegacyEmails`): when one provider has several email accounts, each
///   gets the credential id `legacy-account-<n>` so its series stays its own.
pub fn importJsonl(arena: Allocator, io: Io, db_path: []const u8, jsonl_path: []const u8) (Error || Io.Dir.ReadFileAllocError)!usize {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, jsonl_path, arena, .limited(256 * 1024 * 1024));
    var parsed_lines: std.ArrayList(LegacyLine) = .empty;
    var emails: LegacyEmails = .{};
    var lines = mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSliceLeaky(LegacyLine, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (!std.math.isFinite(parsed.percentRemaining)) continue;
        try emails.note(arena, parsed.providerId, parsed.account orelse "");
        try parsed_lines.append(arena, parsed);
    }
    var readings: std.ArrayList(types.Reading) = .empty;
    for (parsed_lines.items) |parsed| try readings.append(arena, try fromLegacy(arena, parsed, emails));
    if (readings.items.len == 0) return 0;
    mem.sortUnstable(types.Reading, readings.items, {}, lessByTime);

    var db = try openForWrite(arena, io, db_path);
    defer db.deinit();
    return insertAll(&db, readings.items);
}

fn lessByTime(_: void, a: types.Reading, b: types.Reading) bool {
    return a.t_ms < b.t_ms;
}

/// The email accounts of a legacy file. An email is personal, so none is stored: each
/// is replaced by "Account <n>", where n counts the provider's distinct addresses in
/// the order they first appear in the file. The ordinal is the same every time the
/// same file is read, so a second import finds the same series and adds nothing;
/// unlike a hash of the address it cannot be guessed back into one. The addresses
/// live in memory for the duration of the import only.
const LegacyEmails = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { provider_id: []const u8, address: []const u8 };
    /// Where an address stands among its provider's, and how many the provider has.
    const Place = struct { ordinal: usize, of: usize };

    fn lowerAddress(arena: Allocator, account: []const u8, span: rows_mod.EmailSpan) Allocator.Error![]const u8 {
        return std.ascii.allocLowerString(arena, account[span.start..span.end]);
    }

    fn note(self: *LegacyEmails, arena: Allocator, provider_id: []const u8, account: []const u8) Allocator.Error!void {
        const span = rows_mod.findEmail(account, 0) orelse return;
        const address = try lowerAddress(arena, account, span);
        if (self.place(provider_id, address) == null) try self.entries.append(arena, .{ .provider_id = provider_id, .address = address });
    }

    fn place(self: LegacyEmails, provider_id: []const u8, address: []const u8) ?Place {
        var found: ?usize = null;
        var count: usize = 0;
        for (self.entries.items) |entry| {
            if (!mem.eql(u8, entry.provider_id, provider_id)) continue;
            count += 1;
            if (mem.eql(u8, entry.address, address)) found = count;
        }
        return if (found) |ordinal| .{ .ordinal = ordinal, .of = count } else null;
    }
};

/// A line's account label and credential id with any email replaced (see `LegacyEmails`).
const LegacyOwner = struct { account: []const u8, credential_id: ?[]const u8 };

fn legacyOwner(arena: Allocator, line: LegacyLine, emails: LegacyEmails) Allocator.Error!LegacyOwner {
    const account = line.account orelse "";
    const span = rows_mod.findEmail(account, 0) orelse return .{ .account = account, .credential_id = null };
    const place = emails.place(line.providerId, try LegacyEmails.lowerAddress(arena, account, span)) orelse
        return .{ .account = "", .credential_id = null };
    return .{
        .account = try arena.print("{s}Account {d}{s}", .{ account[0..span.start], place.ordinal, account[span.end..] }),
        // One address of its provider keeps no login, like every other legacy line, so it
        // can still join the provider's only live login; several would merge into one series.
        .credential_id = if (place.of > 1) try arena.print("legacy-account-{d}", .{place.ordinal}) else null,
    };
}

fn fromLegacy(arena: Allocator, line: LegacyLine, emails: LegacyEmails) Allocator.Error!types.Reading {
    const window = legacyWindow(line.window);
    const row_id = if (line.rowId) |id|
        id
    else
        try rebuildRowId(arena, line.providerId, line.family orelse "", window, line.window);
    const owner = try legacyOwner(arena, line, emails);
    return .{
        .t_ms = line.t,
        .row_id = row_id,
        .provider_id = line.providerId,
        .credential_id = owner.credential_id,
        .pool = line.family orelse legacyPool(line.providerId, row_id, window),
        .plan = try legacyPlan(arena, line.account orelse ""),
        .account = try legacyAccount(arena, owner.account),
        .window = window,
        .percent_remaining = line.percentRemaining,
        .resets_at_ms = if (line.resetsAt) |text| parseIso8601Ms(text) else null,
    };
}

/// The lower-cased text inside the last parentheses of a trailing `(...)` in the
/// account name, or "" (`"Plus (Plus)"` → `plus`, `"me@example.com"` → ""). Text
/// holding an email is no plan.
fn legacyPlan(arena: Allocator, account: []const u8) Allocator.Error![]const u8 {
    const trimmed = mem.trim(u8, account, " ");
    if (trimmed.len < 3 or trimmed[trimmed.len - 1] != ')') return "";
    const open = mem.findLast(u8, trimmed, "(") orelse return "";
    const plan = mem.trim(u8, trimmed[open + 1 .. trimmed.len - 1], " ");
    if (rows_mod.containsEmail(plan)) return "";
    return std.ascii.allocLowerString(arena, plan);
}

/// The display name without a trailing `(plan)` that only repeats it: `"Plus (Plus)"` →
/// `Plus`, `"Nubank (go)"` stays.
fn legacyAccount(arena: Allocator, account: []const u8) Allocator.Error![]const u8 {
    const trimmed = mem.trim(u8, account, " ");
    const open = mem.findLast(u8, trimmed, "(") orelse return arena.dupe(u8, trimmed);
    if (trimmed.len < 3 or trimmed[trimmed.len - 1] != ')') return arena.dupe(u8, trimmed);
    const name = mem.trim(u8, trimmed[0..open], " ");
    const plan = mem.trim(u8, trimmed[open + 1 .. trimmed.len - 1], " ");
    if (name.len > 0 and std.ascii.eqlIgnoreCase(name, plan)) return arena.dupe(u8, name);
    return arena.dupe(u8, trimmed);
}

/// Row-id segments that name a window rather than a pool (`opencode-go.five_hour`).
const window_words = [_][]const u8{
    "five_hour", "hour",    "hourly", "day",    "daily",   "week",    "weekly",
    "month",     "monthly", "year",   "yearly", "rolling", "session", "rpm",
};

/// The pool segment of a legacy row id: `google-agy.gemini.weekly` → `gemini`,
/// `anthropic.weekly_fable` → `weekly_fable`, `opencode-go.weekly` → "".
fn legacyPool(provider_id: []const u8, row_id: []const u8, window: types.Window) []const u8 {
    var rest = row_id;
    if (rest.len > provider_id.len and mem.startsWith(u8, rest, provider_id) and rest[provider_id.len] == '.') {
        rest = rest[provider_id.len + 1 ..];
    }
    if (mem.findLast(u8, rest, ".")) |dot| return rest[0..dot];
    if (rest.len == 0 or mem.eql(u8, rest, @tagName(window))) return "";
    for (window_words) |word| {
        if (mem.eql(u8, rest, word)) return "";
    }
    return rest;
}

fn legacyWindow(name: []const u8) types.Window {
    if (mem.eql(u8, name, "five_hour")) return .five_hour;
    if (mem.eql(u8, name, "day")) return .daily;
    if (mem.eql(u8, name, "week")) return .weekly;
    if (mem.eql(u8, name, "month")) return .monthly;
    return .other;
}

fn rebuildRowId(arena: Allocator, provider_id: []const u8, family: []const u8, window: types.Window, legacy_window: []const u8) Allocator.Error![]const u8 {
    const key = if (window == .other) legacy_window else @tagName(window);
    if (family.len == 0) return arena.print("{s}.{s}", .{ provider_id, key });
    return arena.print("{s}.{s}.{s}", .{ provider_id, family, key });
}

/// `2026-12-17T17:45:45.000Z` (UTC, optional fraction) to epoch milliseconds.
fn parseIso8601Ms(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    const year = std.fmt.parseInt(i64, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, text[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, text[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, text[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, text[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    var rest = text[19..];
    var millis: i64 = 0;
    if (rest.len > 0 and rest[0] == '.') {
        var digits: usize = 0;
        var scale: i64 = 100;
        while (digits + 1 < rest.len and std.ascii.isDigit(rest[digits + 1])) : (digits += 1) {
            if (scale > 0) millis += @as(i64, rest[digits + 1] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
        rest = rest[digits + 1 ..];
    }
    if (!mem.eql(u8, rest, "Z")) return null;
    const days = daysFromCivil(year, month, day);
    return ((days * 24 + hour) * 60 + minute) * 60_000 + second * 1000 + millis;
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const month_shifted: i64 = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_shifted + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

// --- database --------------------------------------------------------------

pub fn openForWrite(arena: Allocator, io: Io, db_path: []const u8) Error!sqlite.Db {
    try history_file.prepare(arena, io, db_path);
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_write_create);
    errdefer db.deinit();
    try db.exec("PRAGMA journal_mode=WAL");
    try ensureSchema(&db);
    return db;
}

fn ensureSchema(db: *sqlite.Db) Error!void {
    // The transaction makes two first-time processes agree on who creates the schema.
    try db.beginImmediate();
    errdefer db.rollback();
    const current = blk: {
        var stmt = try db.prepare("PRAGMA user_version");
        defer stmt.deinit();
        _ = try stmt.step();
        break :blk stmt.columnInt(0);
    };
    if (current > schema_version) return error.UnsupportedSchemaVersion;
    // Every statement is IF NOT EXISTS, so a version-1 file made before
    // `provider_state` existed gains the table without a version bump.
    try db.exec(schema_sql);
    // Version-1 files made before account names were stored gain the column in place.
    if (!try hasAccountColumn(db)) try db.exec("ALTER TABLE readings ADD COLUMN account TEXT NOT NULL DEFAULT ''");
    // Likewise a `provider_state` made before polls were counted gains `last_attempt_ms`.
    if (!try hasColumn(db, "PRAGMA table_info(provider_state)", "last_attempt_ms")) {
        try db.exec("ALTER TABLE provider_state ADD COLUMN last_attempt_ms INTEGER");
    }
    if (current < schema_version) try db.exec("PRAGMA user_version = 1");
    try db.commit();
    try purgeStoredEmails(db);
}

/// Migration: no email address stays in the file. Older versions stored the
/// account name a provider gave, which for Antigravity and the legacy import was
/// an email. Account names of readings that hold one are cleared; a cached
/// provider answer (`provider_state.last_rows_json`) that holds one is dropped,
/// keeping the cooldown, the strike count and `last_ok_ms`.
///
/// Idempotent and version-free: it looks for the text each time (a table scan of
/// the account column, cheap next to the history it guards) and does the rest only
/// when it finds some, so a stale binary writing an email again is healed too.
///
/// SQLite keeps deleted text in free pages and, in WAL mode, in older page images
/// of the log. `secure_delete` zeroes what the updates overwrite, `VACUUM` rewrites
/// the file without free pages, and a TRUNCATE checkpoint empties the log. Readers
/// are never blocked: all of it works beside them in WAL mode. The last two steps
/// are best effort (a reader that holds its snapshot makes the checkpoint wait for
/// the busy timeout, then give up).
fn purgeStoredEmails(db: *sqlite.Db) Error!void {
    {
        // Nothing to clean is the usual case: look first, without taking the write lock.
        var probe = try db.prepare(
            "SELECT EXISTS(SELECT 1 FROM readings WHERE account LIKE '%@%')" ++
                " OR EXISTS(SELECT 1 FROM provider_state WHERE last_rows_json LIKE '%@%')",
        );
        defer probe.deinit();
        if (!try probe.step() or probe.columnInt(0) == 0) return;
    }
    try db.exec("PRAGMA secure_delete = ON");
    try db.beginImmediate();
    errdefer db.rollback();
    var cleared: usize = 0;
    try db.exec("UPDATE readings SET account = '' WHERE account LIKE '%@%'");
    cleared += db.changes();
    try db.exec("UPDATE provider_state SET last_rows_json = NULL WHERE last_rows_json LIKE '%@%'");
    cleared += db.changes();
    try db.commit();
    if (cleared == 0) return;
    db.exec("VACUUM") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

fn hasAccountColumn(db: *sqlite.Db) Error!bool {
    return hasColumn(db, "PRAGMA table_info(readings)", "account");
}

/// Whether a `PRAGMA table_info(...)` listing has a column called `name`.
fn hasColumn(db: *sqlite.Db, table_info_sql: [:0]const u8, name: []const u8) Error!bool {
    var stmt = try db.prepare(table_info_sql);
    defer stmt.deinit();
    while (try stmt.step()) {
        if (mem.eql(u8, stmt.columnText(1) orelse "", name)) return true;
    }
    return false;
}

/// Insert in one write transaction; returns how many readings were added.
fn insertAll(db: *sqlite.Db, readings: []const types.Reading) Error!usize {
    try db.beginImmediate();
    errdefer db.rollback();

    var latest = try db.prepare(
        "SELECT percent_remaining, resets_at_ms FROM readings" ++
            " WHERE row_id = ?1 AND credential_id = ?2 AND t_ms <= ?3 ORDER BY t_ms DESC LIMIT 1",
    );
    defer latest.deinit();
    var insert = try db.prepare(
        "INSERT OR IGNORE INTO readings(t_ms, row_id, provider_id, credential_id, pool, plan, window, percent_remaining, resets_at_ms, account)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
    );
    defer insert.deinit();

    var added: usize = 0;
    for (readings) |reading| {
        const credential = reading.credential_id orelse "";
        try latest.bindText(1, reading.row_id);
        try latest.bindText(2, credential);
        try latest.bindInt(3, reading.t_ms);
        const same = try latest.step() and
            latest.columnDouble(0) == reading.percent_remaining and
            latest.columnOptionalInt(1) == reading.resets_at_ms;
        try latest.reset();
        if (same) continue;

        try insert.bindInt(1, reading.t_ms);
        try insert.bindText(2, reading.row_id);
        try insert.bindText(3, reading.provider_id);
        try insert.bindText(4, credential);
        try insert.bindText(5, reading.pool);
        try insert.bindText(6, reading.plan);
        try insert.bindOptionalText(7, if (reading.window) |window| @tagName(window) else null);
        try insert.bindDouble(8, reading.percent_remaining);
        try insert.bindOptionalInt(9, reading.resets_at_ms);
        // The one place every reading is written: no account name with an email is ever stored.
        try insert.bindText(10, rows_mod.safeAccount(reading.account) orelse "");
        _ = try insert.step();
        try insert.reset();
        added += db.changes();
    }
    try db.commit();
    return added;
}

// --- tests -----------------------------------------------------------------

fn testPath(arena: Allocator, io: Io, tmp: *std.testing.TmpDir, name: []const u8) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return arena.print("{s}/{s}", .{ dir, name });
}

test "readingsFromSnapshot keeps percent rows of every provider" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot: types.Snapshot = .{
        .generated_at_ms = 5000,
        .providers = &.{
            .{ .id = "openai", .name = "OpenAI", .ok = true, .rows = &.{
                .{ .id = "openai.weekly", .provider_id = "openai", .credential_id = "cred_plus", .pool = "gemini", .plan = "plus", .label = "Weekly", .window = .weekly, .percent_remaining = 40, .resets_at_ms = 9000, .value_text = "40% left" },
                .{ .id = "openai.balance", .provider_id = "openai", .label = "Balance", .value_text = "$3 left" },
            } },
            .{ .id = "anthropic", .name = "Anthropic", .ok = false, .error_text = "expired", .rows = &.{
                .{ .id = "anthropic.weekly", .provider_id = "anthropic", .label = "Weekly", .percent_remaining = 1, .value_text = "1% left" },
            } },
        },
    };
    const readings = try readingsFromSnapshot(arena, snapshot);
    // The failed provider's good row counts too (B2): a multi-login provider
    // is `ok = false` as soon as one login fails.
    try std.testing.expectEqual(@as(usize, 2), readings.len);
    try std.testing.expectEqualStrings("anthropic.weekly", readings[1].row_id);
    try std.testing.expectEqual(@as(i64, 5000), readings[0].t_ms);
    try std.testing.expectEqualStrings("openai.weekly", readings[0].row_id);
    try std.testing.expectEqualStrings("cred_plus", readings[0].credential_id.?);
    try std.testing.expectEqualStrings("gemini", readings[0].pool);
    try std.testing.expectEqualStrings("plus", readings[0].plan);
    try std.testing.expectEqual(types.Window.weekly, readings[0].window.?);
    try std.testing.expectEqual(@as(?i64, 9000), readings[0].resets_at_ms);
}

test "record, dedupe and load round trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "state/orch-usage/history.sqlite");

    // A missing file is an empty history and is not created by `load`.
    try std.testing.expectEqual(@as(usize, 0), (try load(arena, io, path, 0)).len);
    try record(arena, io, path, &.{});
    try std.testing.expectEqual(@as(usize, 0), (try load(arena, io, path, 0)).len);

    const first = [_]types.Reading{
        .{ .t_ms = 1000, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "cred_plus", .window = .weekly, .percent_remaining = 80, .resets_at_ms = 9000 },
        .{ .t_ms = 1000, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "cred_nubank", .window = .weekly, .percent_remaining = 50, .resets_at_ms = 9000 },
        .{ .t_ms = 1000, .row_id = "anthropic.five_hour", .provider_id = "anthropic", .window = .five_hour, .percent_remaining = 100 },
    };
    try record(arena, io, path, &first);

    // Same percent and reset: skipped. Changed percent or reset: appended.
    const second = [_]types.Reading{
        .{ .t_ms = 2000, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "cred_plus", .window = .weekly, .percent_remaining = 80, .resets_at_ms = 9000 },
        .{ .t_ms = 2000, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "cred_nubank", .window = .weekly, .percent_remaining = 45, .resets_at_ms = 9000 },
        .{ .t_ms = 2000, .row_id = "anthropic.five_hour", .provider_id = "anthropic", .window = .five_hour, .percent_remaining = 100, .resets_at_ms = 12_000 },
    };
    try record(arena, io, path, &second);

    const all = try load(arena, io, path, 0);
    try std.testing.expectEqual(@as(usize, 5), all.len);
    // Ordered by row, then login, then time.
    try std.testing.expectEqualStrings("anthropic.five_hour", all[0].row_id);
    try std.testing.expectEqual(@as(?[]const u8, null), all[0].credential_id);
    try std.testing.expectEqual(@as(?i64, null), all[0].resets_at_ms);
    try std.testing.expectEqual(@as(i64, 1000), all[0].t_ms);
    try std.testing.expectEqual(@as(i64, 2000), all[1].t_ms);
    try std.testing.expectEqual(@as(?i64, 12_000), all[1].resets_at_ms);
    try std.testing.expectEqualStrings("cred_nubank", all[2].credential_id.?);
    try std.testing.expectEqual(@as(f64, 50), all[2].percent_remaining);
    try std.testing.expectEqual(@as(f64, 45), all[3].percent_remaining);
    try std.testing.expectEqualStrings("cred_plus", all[4].credential_id.?);
    try std.testing.expectEqual(types.Window.weekly, all[4].window.?);

    // `since` filters.
    try std.testing.expectEqual(@as(usize, 2), (try load(arena, io, path, 1500)).len);
}

test "equal means same percent and same reset time; null logins dedupe too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");

    // No credential, no reset time: the NULL-free storage makes a repeat a duplicate.
    const base: types.Reading = .{ .t_ms = 1000, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .window = .weekly, .percent_remaining = 70 };
    try record(arena, io, path, &.{base});
    try record(arena, io, path, &.{.{ .t_ms = 2000, .row_id = base.row_id, .provider_id = base.provider_id, .window = .weekly, .percent_remaining = 70 }});
    try std.testing.expectEqual(@as(usize, 1), (try load(arena, io, path, 0)).len);

    // The same percent with a new reset epoch (a new window) is stored.
    try record(arena, io, path, &.{.{ .t_ms = 3000, .row_id = base.row_id, .provider_id = base.provider_id, .window = .weekly, .percent_remaining = 70, .resets_at_ms = 90_000 }});
    // ...and repeats of that are skipped, while a different reset epoch is stored again.
    try record(arena, io, path, &.{.{ .t_ms = 4000, .row_id = base.row_id, .provider_id = base.provider_id, .window = .weekly, .percent_remaining = 70, .resets_at_ms = 90_000 }});
    try record(arena, io, path, &.{.{ .t_ms = 5000, .row_id = base.row_id, .provider_id = base.provider_id, .window = .weekly, .percent_remaining = 70, .resets_at_ms = 99_000 }});
    const all = try load(arena, io, path, 0);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqual(@as(?i64, null), all[0].resets_at_ms);
    try std.testing.expectEqual(@as(?i64, 90_000), all[1].resets_at_ms);
    try std.testing.expectEqual(@as(?i64, 99_000), all[2].resets_at_ms);
    try std.testing.expectEqual(@as(?[]const u8, null), all[0].credential_id);

    // Two logins of one row id are separate series, and a login-less row is its own.
    try record(arena, io, path, &.{
        .{ .t_ms = 6000, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "a", .percent_remaining = 10 },
        .{ .t_ms = 6000, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "b", .percent_remaining = 10 },
        .{ .t_ms = 6000, .row_id = "openai.weekly", .provider_id = "openai", .percent_remaining = 10 },
    });
    try std.testing.expectEqual(@as(usize, 6), (try load(arena, io, path, 0)).len);
}

test "pool is stored and loaded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");
    try record(arena, io, path, &.{
        .{ .t_ms = 1, .row_id = "google-agy.gemini.weekly", .provider_id = "google-agy", .pool = "gemini", .percent_remaining = 5 },
        .{ .t_ms = 1, .row_id = "google-agy.claude_gpt.weekly", .provider_id = "google-agy", .pool = "claude_gpt", .percent_remaining = 6 },
        .{ .t_ms = 1, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .plan = "go", .percent_remaining = 7 },
    });
    const all = try load(arena, io, path, 0);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("claude_gpt", all[0].pool);
    try std.testing.expectEqualStrings("gemini", all[1].pool);
    try std.testing.expectEqualStrings("", all[2].pool);
    try std.testing.expectEqualStrings("", all[0].plan);
    try std.testing.expectEqualStrings("go", all[2].plan);
}

test "account names are stored and loaded; snapshot rows carry theirs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");
    const snapshot: types.Snapshot = .{ .generated_at_ms = 5, .providers = &.{.{
        .id = "anthropic",
        .name = "Anthropic",
        .ok = true,
        .rows = &.{.{ .id = "anthropic.c.weekly", .provider_id = "anthropic", .account = "Max 5x", .credential_id = "c", .label = "Weekly", .percent_remaining = 40, .value_text = "40% left" }},
    }} };
    const readings = try readingsFromSnapshot(arena, snapshot);
    try std.testing.expectEqualStrings("Max 5x", readings[0].account);
    try record(arena, io, path, readings);
    const all = try load(arena, io, path, 0);
    try std.testing.expectEqualStrings("Max 5x", all[0].account);
}

test "a version-1 file without the account column is upgraded in place and still loads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "old.sqlite");
    {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
        defer db.deinit();
        try db.exec("CREATE TABLE readings (id INTEGER PRIMARY KEY, t_ms INTEGER NOT NULL, row_id TEXT NOT NULL, provider_id TEXT NOT NULL," ++
            " credential_id TEXT NOT NULL DEFAULT '', pool TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT ''," ++
            " window TEXT, percent_remaining REAL NOT NULL, resets_at_ms INTEGER)");
        try db.exec("CREATE UNIQUE INDEX readings_series_time ON readings(row_id, credential_id, t_ms)");
        try db.exec("INSERT INTO readings(t_ms, row_id, provider_id, percent_remaining) VALUES (1, 'openai.weekly', 'openai', 50)");
        try db.exec("PRAGMA user_version = 1");
    }
    // A reader that cannot write still sees the old rows, without account names.
    const before = try load(arena, io, path, 0);
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqualStrings("", before[0].account);
    try record(arena, io, path, &.{.{ .t_ms = 2, .row_id = "openai.weekly", .provider_id = "openai", .account = "Plus", .percent_remaining = 40 }});
    const after = try load(arena, io, path, 0);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqualStrings("", after[0].account);
    try std.testing.expectEqualStrings("Plus", after[1].account);
}

test "legacy account names drop a repeated plan" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("Plus", try legacyAccount(arena, "Plus (Plus)"));
    try std.testing.expectEqualStrings("Nubank (go)", try legacyAccount(arena, "Nubank (go)"));
    try std.testing.expectEqualStrings("Account 1", try legacyAccount(arena, "Account 1"));
    try std.testing.expectEqualStrings("", try legacyAccount(arena, ""));
}

/// The bytes of a database file and of its write-ahead log (empty when it has none).
fn fileAndLog(arena: Allocator, io: Io, path: []const u8) ![2][]const u8 {
    const main = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024));
    const log = Io.Dir.cwd().readFileAlloc(io, try arena.print("{s}-wal", .{path}), arena, .limited(64 * 1024 * 1024)) catch "";
    return .{ main, log };
}

test "legacy email accounts get distinct ordinal labels and series, never the email, and re-importing adds nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try testPath(arena, io, &tmp, "h.sqlite");
    const jsonl_path = try testPath(arena, io, &tmp, "legacy.jsonl");
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy.jsonl", .data =
        \\{"t":1000,"providerId":"google-agy","account":"me@example.com (Plus)","family":"gemini","window":"week","percentRemaining":60,"rowId":"google-agy.gemini.weekly"}
        \\{"t":1000,"providerId":"google-agy","account":"Other@Example.com (Plus)","family":"gemini","window":"week","percentRemaining":60,"rowId":"google-agy.gemini.weekly"}
        \\{"t":2000,"providerId":"google-agy","account":"me@example.com (Plus)","family":"gemini","window":"week","percentRemaining":55,"rowId":"google-agy.gemini.weekly"}
        \\{"t":2000,"providerId":"google-agy","account":"other@example.com (Plus)","family":"gemini","window":"week","percentRemaining":58,"rowId":"google-agy.gemini.weekly"}
        \\{"t":1000,"providerId":"openai","account":"solo@example.com (Pro)","window":"week","percentRemaining":70}
        \\{"t":1000,"providerId":"anthropic","account":"Work (team@example.com)","window":"month","percentRemaining":71}
        \\
    });

    // Both addresses at the same instant and row id survive: they are two series.
    try std.testing.expectEqual(@as(usize, 6), try importJsonl(arena, io, db_path, jsonl_path));
    try std.testing.expectEqual(@as(usize, 0), try importJsonl(arena, io, db_path, jsonl_path));

    const all = try load(arena, io, db_path, 0);
    try std.testing.expectEqual(@as(usize, 6), all.len);
    var first: usize = 0;
    var second: usize = 0;
    for (all) |reading| {
        if (mem.eql(u8, reading.provider_id, "google-agy")) {
            try std.testing.expectEqualStrings("plus", reading.plan);
            const id = reading.credential_id.?;
            if (mem.eql(u8, id, "legacy-account-1")) {
                first += 1;
                try std.testing.expectEqualStrings("Account 1 (Plus)", reading.account);
            } else {
                second += 1;
                try std.testing.expectEqualStrings("legacy-account-2", id);
                try std.testing.expectEqualStrings("Account 2 (Plus)", reading.account);
            }
        } else if (mem.eql(u8, reading.row_id, "openai.weekly")) {
            // The provider's only address keeps no login (it may join its live login).
            try std.testing.expectEqual(@as(?[]const u8, null), reading.credential_id);
            try std.testing.expectEqualStrings("Account 1 (Pro)", reading.account);
            try std.testing.expectEqualStrings("pro", reading.plan);
        } else {
            // An address inside the parentheses is neither a plan nor kept.
            try std.testing.expectEqualStrings("", reading.plan);
            try std.testing.expectEqualStrings("Work (Account 1)", reading.account);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), first);
    try std.testing.expectEqual(@as(usize, 2), second);

    for (try fileAndLog(arena, io, db_path)) |bytes| try std.testing.expect(mem.find(u8, bytes, "example.com") == null);
}

test "an email in an account name is not recorded or loaded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");

    const snapshot: types.Snapshot = .{ .generated_at_ms = 5, .providers = &.{.{ .id = "google-agy", .name = "Google AGY", .ok = true, .rows = &.{
        .{ .id = "google-agy.gemini.k.weekly", .provider_id = "google-agy", .account = "me@example.com", .label = "Weekly", .percent_remaining = 40, .value_text = "40% left" },
    } }} };
    const readings = try readingsFromSnapshot(arena, snapshot);
    try std.testing.expectEqualStrings("", readings[0].account);
    // Even a caller that builds the reading itself cannot store one.
    try record(arena, io, path, &.{.{ .t_ms = 1, .row_id = "r", .provider_id = "p", .account = "me@example.com (Pro)", .percent_remaining = 10 }});
    try std.testing.expectEqualStrings("", (try load(arena, io, path, 0))[0].account);
    for (try fileAndLog(arena, io, path)) |bytes| try std.testing.expect(mem.find(u8, bytes, "example.com") == null);
}

test "opening a database that holds emails purges them from the file and the log, once and idempotently" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "old.sqlite");

    // A version-1 database as an earlier orch-usage left it. This connection stays open, so
    // the emails are still in the write-ahead log when the migration runs beside it.
    var other = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
    defer other.deinit();
    try other.exec("PRAGMA journal_mode=WAL");
    try other.exec(schema_sql);
    try other.exec("PRAGMA user_version = 1");
    try other.exec("INSERT INTO readings(t_ms, row_id, provider_id, account, percent_remaining) VALUES" ++
        " (1, 'google-agy.gemini.k.weekly', 'google-agy', 'me@example.com (Pro)', 50), (2, 'google-agy.gemini.k.weekly', 'google-agy', 'Work', 40)");
    try other.exec("INSERT INTO provider_state(source_key, retry_after_ms, strikes, last_ok_ms, last_rows_json) VALUES" ++
        " ('google-agy.k', 999, 2, 123, '[{\"account\":\"me@example.com\"}]'), ('openai.a', NULL, 0, 5, '[{\"account\":\"Plus\"}]')");
    for (try fileAndLog(arena, io, path)) |bytes| {
        if (bytes.len > 0 and mem.find(u8, bytes, "example.com") != null) break;
    } else return error.TestUnexpectedResult; // the setup must have put an email on disk

    for (0..2) |_| {
        var db = try openForWrite(arena, io, path);
        db.deinit();
        for (try fileAndLog(arena, io, path)) |bytes| try std.testing.expect(mem.find(u8, bytes, "example.com") == null);

        var accounts = try other.prepare("SELECT account FROM readings ORDER BY t_ms");
        defer accounts.deinit();
        try std.testing.expect(try accounts.step());
        try std.testing.expectEqualStrings("", accounts.columnText(0).?);
        try std.testing.expect(try accounts.step());
        try std.testing.expectEqualStrings("Work", accounts.columnText(0).?);

        // The cooldown and timestamps stay; only the cached answer with an email is dropped.
        var state = try other.prepare("SELECT source_key, retry_after_ms, strikes, last_ok_ms, last_rows_json FROM provider_state ORDER BY source_key");
        defer state.deinit();
        try std.testing.expect(try state.step());
        try std.testing.expectEqualStrings("google-agy.k", state.columnText(0).?);
        try std.testing.expectEqual(@as(?i64, 999), state.columnOptionalInt(1));
        try std.testing.expectEqual(@as(i64, 2), state.columnInt(2));
        try std.testing.expectEqual(@as(?i64, 123), state.columnOptionalInt(3));
        try std.testing.expect(state.columnText(4) == null);
        try std.testing.expect(try state.step());
        try std.testing.expectEqualStrings("[{\"account\":\"Plus\"}]", state.columnText(4).?);
    }
}

test "identical readings recorded twice at the same time add nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");
    const one = [_]types.Reading{.{ .t_ms = 1, .row_id = "r", .provider_id = "p", .percent_remaining = 10 }};
    try record(arena, io, path, &one);
    try record(arena, io, path, &one);
    try std.testing.expectEqual(@as(usize, 1), (try load(arena, io, path, 0)).len);
}

test "two connections recording the same series serialize" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");

    var a = try openForWrite(arena, io, path);
    defer a.deinit();
    var b = try openForWrite(arena, io, path);
    defer b.deinit();
    const reading = [_]types.Reading{.{ .t_ms = 5, .row_id = "r", .provider_id = "p", .percent_remaining = 10 }};
    const later = [_]types.Reading{.{ .t_ms = 6, .row_id = "r", .provider_id = "p", .percent_remaining = 10 }};
    try std.testing.expectEqual(@as(usize, 1), try insertAll(&a, &reading));
    // The second connection sees the first one's committed row and skips the repeat.
    try std.testing.expectEqual(@as(usize, 0), try insertAll(&b, &later));
    try std.testing.expectEqual(@as(usize, 1), (try load(arena, io, path, 0)).len);
}

test "a newer schema version is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");
    {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
        defer db.deinit();
        try db.exec("PRAGMA user_version = 99");
    }
    const one = [_]types.Reading{.{ .t_ms = 1, .row_id = "r", .provider_id = "p", .percent_remaining = 10 }};
    try std.testing.expectError(error.UnsupportedSchemaVersion, record(arena, io, path, &one));
    try std.testing.expectError(error.UnsupportedSchemaVersion, load(arena, io, path, 0));
}

test "ISO 8601 parsing" {
    try std.testing.expectEqual(@as(?i64, 0), parseIso8601Ms("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1_797_529_545_000), parseIso8601Ms("2026-12-17T17:45:45.000Z"));
    try std.testing.expectEqual(@as(?i64, 1_000_250), parseIso8601Ms("1970-01-01T00:16:40.25Z"));
    try std.testing.expectEqual(@as(?i64, null), parseIso8601Ms("not a date"));
    try std.testing.expectEqual(@as(?i64, null), parseIso8601Ms("2026-12-17T17:45:45+02:00"));
}

test "importJsonl maps legacy lines and is idempotent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try testPath(arena, io, &tmp, "h.sqlite");
    const jsonl_path = try testPath(arena, io, &tmp, "legacy.jsonl");
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy.jsonl", .data =
        \\{"t":1000,"providerId":"openai","account":"Plus (Plus)","family":"","window":"five_hour","percentRemaining":100,"resetsAt":"2026-12-17T17:45:45.000Z"}
        \\{"t":1000,"providerId":"openai","account":"Nubank (go)","family":"","window":"month","percentRemaining":95,"resetsAt":"2027-01-16T01:07:29.000Z"}
        \\{"t":1000,"providerId":"google-agy","account":"me@example.com","family":"gemini","window":"week","percentRemaining":0,"rowId":"google-agy.gemini.weekly"}
        \\{"t":1000,"providerId":"google-agy","account":"me@example.com","window":"week","percentRemaining":1,"rowId":"google-agy.claude_gpt.weekly"}
        \\{"t":1000,"providerId":"anthropic","window":"week","percentRemaining":3,"rowId":"anthropic.weekly_fable"}
        \\{"t":1000,"providerId":"anthropic","window":"week","percentRemaining":4,"rowId":"anthropic.weekly"}
        \\{"t":1000,"providerId":"opencode-go","family":"","window":"week","percentRemaining":77}
        \\{"t":1000,"providerId":"anthropic","family":"weekly_fable","window":"year","percentRemaining":5}
        \\{"t":2000,"providerId":"openai","account":"Plus (Plus)","family":"","window":"five_hour","percentRemaining":100,"resetsAt":"2026-12-17T17:45:45.000Z"}
        \\{"t":3000,"providerId":"openai","account":"Plus (Plus)","family":"","window":"five_hour","percentRemaining":90,"resetsAt":"2026-12-17T17:45:45.000Z"}
        \\this line is not json
        \\{"t":1,"providerId":"x"}
        \\
    });

    const added = try importJsonl(arena, io, db_path, jsonl_path);
    // The t=2000 line repeats t=1000 and is skipped.
    try std.testing.expectEqual(@as(usize, 9), added);
    try std.testing.expectEqual(@as(usize, 0), try importJsonl(arena, io, db_path, jsonl_path));

    const all = try load(arena, io, db_path, 0);
    try std.testing.expectEqual(@as(usize, 9), all.len);
    var seen_plus_90 = false;
    var seen_nubank = false;
    var seen_google = false;
    var seen_go = false;
    var seen_other = false;
    for (all) |reading| {
        if (mem.eql(u8, reading.row_id, "openai.five_hour") and reading.t_ms == 3000) {
            seen_plus_90 = true;
            // Legacy lines name an account, never a credential id: no login is guessed.
            try std.testing.expectEqual(@as(?[]const u8, null), reading.credential_id);
            try std.testing.expectEqualStrings("", reading.pool);
            try std.testing.expectEqualStrings("plus", reading.plan);
            try std.testing.expectEqual(@as(f64, 90), reading.percent_remaining);
            try std.testing.expectEqual(@as(?i64, 1_797_529_545_000), reading.resets_at_ms);
            try std.testing.expectEqual(types.Window.five_hour, reading.window.?);
        } else if (mem.eql(u8, reading.row_id, "openai.monthly")) {
            seen_nubank = true;
            try std.testing.expectEqualStrings("go", reading.plan);
            try std.testing.expectEqual(@as(?[]const u8, null), reading.credential_id);
            try std.testing.expectEqual(types.Window.monthly, reading.window.?);
        } else if (mem.eql(u8, reading.row_id, "google-agy.gemini.weekly")) {
            seen_google = true;
            try std.testing.expectEqualStrings("", reading.plan);
            try std.testing.expectEqualStrings("gemini", reading.pool);
            try std.testing.expectEqual(@as(?[]const u8, null), reading.credential_id);
        } else if (mem.eql(u8, reading.row_id, "opencode-go.weekly")) {
            seen_go = true;
            try std.testing.expectEqual(@as(?[]const u8, null), reading.credential_id);
            try std.testing.expectEqual(types.Window.weekly, reading.window.?);
        } else if (mem.eql(u8, reading.row_id, "anthropic.weekly_fable.year")) {
            seen_other = true;
            try std.testing.expectEqualStrings("weekly_fable", reading.pool);
            try std.testing.expectEqual(types.Window.other, reading.window.?);
        } else if (mem.eql(u8, reading.row_id, "google-agy.claude_gpt.weekly")) {
            // No `family` on the line: the pool comes from the row id.
            try std.testing.expectEqualStrings("claude_gpt", reading.pool);
        } else if (mem.eql(u8, reading.row_id, "anthropic.weekly_fable")) {
            try std.testing.expectEqualStrings("weekly_fable", reading.pool);
        } else if (mem.eql(u8, reading.row_id, "anthropic.weekly")) {
            try std.testing.expectEqualStrings("", reading.pool);
        }
    }
    try std.testing.expect(seen_plus_90 and seen_nubank and seen_google and seen_go and seen_other);
}

test "importJsonl on a missing file reports the read error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.FileNotFound, importJsonl(arena, std.testing.io, "/nonexistent/h.sqlite", "/nonexistent/legacy.jsonl"));
}

test "legacy plan comes from the last parenthesised text of the account" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("plus", try legacyPlan(arena, "Plus (Plus)"));
    try std.testing.expectEqualStrings("go", try legacyPlan(arena, "Nubank (go)"));
    try std.testing.expectEqualStrings("pro", try legacyPlan(arena, "Work (team) (PRO) "));
    try std.testing.expectEqualStrings("", try legacyPlan(arena, "me@example.com"));
    try std.testing.expectEqualStrings("", try legacyPlan(arena, "Plus (Plus) extra"));
    try std.testing.expectEqualStrings("", try legacyPlan(arena, ""));
    try std.testing.expectEqualStrings("", try legacyPlan(arena, "()"));
}

test "a provider with one failed login still records its good rows; stale rows are not recorded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot: types.Snapshot = .{
        .generated_at_ms = 7000,
        .providers = &.{
            .{ .id = "openai", .name = "OpenAI", .ok = false, .error_text = "bbbb: login expired", .rows = &.{
                .{ .id = "openai.a.weekly", .provider_id = "openai", .credential_id = "a", .label = "Weekly", .window = .weekly, .percent_remaining = 61, .value_text = "61% left" },
            } },
            .{ .id = "anthropic", .name = "Claude", .ok = true, .rows = &.{
                .{ .id = "anthropic.c.weekly", .provider_id = "anthropic", .credential_id = "c", .label = "Weekly", .window = .weekly, .percent_remaining = 30, .value_text = "30% left", .detail_text = "cached 12m ago · rate limited, retry in 8m", .stale = true },
                .{ .id = "anthropic.c.five_hour", .provider_id = "anthropic", .credential_id = "c", .label = "5h", .window = .five_hour, .percent_remaining = 90, .value_text = "90% left" },
            } },
        },
    };
    const readings = try readingsFromSnapshot(arena, snapshot);
    try std.testing.expectEqual(@as(usize, 2), readings.len);
    try std.testing.expectEqualStrings("openai.a.weekly", readings[0].row_id);
    try std.testing.expectEqualStrings("anthropic.c.five_hour", readings[1].row_id);
}

test "the history database and its WAL files are private to the user" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "state/orch-usage/history.sqlite");
    const one = [_]types.Reading{.{ .t_ms = 1, .row_id = "r", .provider_id = "p", .percent_remaining = 10 }};

    var db = try openForWrite(arena, io, path);
    defer db.deinit();
    _ = try insertAll(&db, &one);
    // While the connection is open the -wal and -shm files exist.
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const stat = try Io.Dir.cwd().statFile(io, try arena.print("{s}{s}", .{ path, suffix }), .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    const dir_stat = try Io.Dir.cwd().statFile(io, Io.Dir.path.dirname(path).?, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_stat.permissions.toMode() & 0o777);
}

test "record on a corrupt database moves it aside and records into a fresh one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(arena, io, &tmp, "h.sqlite");
    const garbage = "definitely not a sqlite database, only text that is longer than a database header would be, padded out";
    try tmp.dir.writeFile(io, .{ .sub_path = "h.sqlite", .data = garbage });

    const one = [_]types.Reading{.{ .t_ms = 1, .row_id = "r", .provider_id = "p", .percent_remaining = 10 }};
    try record(arena, io, path, &one);
    try std.testing.expectEqual(@as(usize, 1), (try load(arena, io, path, 0)).len);

    var found = false;
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!mem.startsWith(u8, entry.name, "h.sqlite.corrupt-")) continue;
        found = mem.eql(u8, try dir.readFileAlloc(io, entry.name, arena, .limited(4096)), garbage);
    }
    try std.testing.expect(found);
}
