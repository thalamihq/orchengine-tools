//! Per-source polling memory, kept in the history database (`provider_state`):
//! when a provider was last asked, its rate-limit cooldown and its last good
//! rows. The binary is stateless otherwise, so this is what stops a frequent
//! poller (several processes, a timer, a manual refresh) from hammering a
//! provider, whatever happened to the earlier requests.
//!
//! A source is one fetch unit, named by a key that holds no secret:
//! `<provider_id>.<sanitized credential id | account key>`.
//!
//! - Before any request, `claim` decides in one `BEGIN IMMEDIATE` transaction
//!   whether the unit may be polled and, if so, stores `last_attempt_ms`. So
//!   two processes never both poll, and a crash, timeout or failed request
//!   still counts: the minimum spacing runs from the last attempt, not from
//!   the last success.
//! - A 429 (or 503 with `Retry-After`) sets `retry_after_ms`: the server's
//!   delay when it gave one, else 5, 10, 20, 40, then 60 minutes (cap) for
//!   each consecutive rate limit; never less than the provider's spacing.
//!   `strikes` counts them.
//! - While `retry_after_ms` is in the future, or the spacing has not passed,
//!   the unit makes no request and shows the stored rows, marked `stale`.
//! - `commit` stores the answers merged with the row as it is then, so a slower,
//!   older request never erases a newer cooldown or newer rows.
//!
//! Every function opens and closes the database inside one call and never
//! keeps it open during a network request (`sqlite.zig`). A file SQLite reports
//! as corrupt is moved aside and rebuilt (`history.repair`); any other failure
//! is returned, and the caller must not poll without stored state.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const history = @import("history.zig");
const rows_mod = @import("rows.zig");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const min_backoff_ms: i64 = 5 * std.time.ms_per_min;
pub const max_backoff_ms: i64 = 60 * std.time.ms_per_min;
/// A server `Retry-After` is trusted within these bounds.
const min_server_delay_ms: i64 = std.time.ms_per_s;
const max_server_delay_ms: i64 = 24 * std.time.ms_per_hour;

pub const Error = history.Error;

/// What is stored for one source.
pub const State = struct {
    /// Do not call the provider before this time; null when not rate limited.
    retry_after_ms: ?i64 = null,
    /// Consecutive rate limits since the last success.
    strikes: u32 = 0,
    last_ok_ms: ?i64 = null,
    /// `[]types.Row` of the last success, as JSON.
    last_rows_json: ?[]const u8 = null,
    /// When the provider was last asked (saved before the request is sent).
    last_attempt_ms: ?i64 = null,

    /// Whether the cooldown is still running at `now_ms`.
    pub fn cooling(state: State, now_ms: i64) bool {
        return if (state.retry_after_ms) |until| until > now_ms else false;
    }

    /// The latest time the provider was asked or answered. A file from before
    /// `last_attempt_ms` existed only has `last_ok_ms`.
    pub fn lastContactMs(state: State) ?i64 {
        const attempt = state.last_attempt_ms orelse return state.last_ok_ms;
        return @max(attempt, state.last_ok_ms orelse attempt);
    }
};

pub const Update = struct {
    key: []const u8,
    state: State,
};

/// What `claim` decided for one source.
pub const Decision = enum {
    /// Ask the provider; the attempt is stored.
    poll,
    /// In a rate-limit cooldown: no request.
    cooling,
    /// Asked less than the minimum spacing ago: no request.
    spaced,
};

pub fn decide(state: State, spacing_ms: i64, now_ms: i64) Decision {
    if (state.cooling(now_ms)) return .cooling;
    const last = state.lastContactMs() orelse return .poll;
    return if (now_ms - last < spacing_ms) .spaced else .poll;
}

/// The state after the clock moved backwards (a stored time is later than
/// `now_ms`), or null when nothing needs changing. The whole timeline moves
/// back by the same amount, so the waits that were left stay as long as they
/// were: no free poll, and no lock-out until the old clock time comes round
/// again. A cooldown is also never trusted beyond the longest server delay.
pub fn rebase(state: State, now_ms: i64) ?State {
    var next = state;
    if (state.lastContactMs()) |last| {
        if (last > now_ms) {
            const shift = last -| now_ms;
            if (next.last_attempt_ms) |at| next.last_attempt_ms = at -| shift;
            if (next.last_ok_ms) |at| next.last_ok_ms = at -| shift;
            if (next.retry_after_ms) |at| next.retry_after_ms = at -| shift;
        }
    }
    if (next.retry_after_ms) |at| next.retry_after_ms = @min(at, now_ms +| max_server_delay_ms);
    const same = next.last_attempt_ms == state.last_attempt_ms and
        next.last_ok_ms == state.last_ok_ms and
        next.retry_after_ms == state.retry_after_ms;
    return if (same) null else next;
}

/// How long to wait after the `strikes`-th consecutive rate limit
/// without a server hint: 5, 10, 20, 40, 60, 60, ... minutes.
pub fn backoffMs(strikes: u32) i64 {
    if (strikes <= 1) return min_backoff_ms;
    const shift: u6 = @intCast(@min(strikes - 1, 20));
    return @min(min_backoff_ms << shift, max_backoff_ms);
}

/// The state after a rate limit at `now_ms`: one more strike, a new
/// `retry_after_ms`, and the last good rows kept. The wait is the server's
/// delay (bounded) or the backoff, and never less than `min_wait_ms` (the
/// provider's minimum spacing), so a short `Retry-After` cannot shorten it.
/// An existing, longer cooldown is kept.
pub fn rateLimited(previous: State, server_delay_ms: ?i64, min_wait_ms: i64, now_ms: i64) State {
    const strikes = previous.strikes +| 1;
    const hinted = if (server_delay_ms) |delay|
        std.math.clamp(delay, min_server_delay_ms, max_server_delay_ms)
    else
        backoffMs(strikes);
    const until = now_ms +| @max(hinted, min_wait_ms);
    var next = previous;
    next.strikes = strikes;
    next.retry_after_ms = @max(previous.retry_after_ms orelse until, until);
    return next;
}

/// The state after a good answer: no cooldown, `rows_json` kept for later.
pub fn succeeded(rows_json: []const u8, now_ms: i64) State {
    return .{ .last_ok_ms = now_ms, .last_rows_json = rows_json };
}

/// What to store when the attempt made at `attempt_ms` got a good answer at
/// `now_ms`, given the row as it is now. A newer attempt (another process
/// asked after this one) keeps its cooldown and strikes; rows and `last_ok_ms`
/// only ever move forward.
pub fn mergeSuccess(current: State, attempt_ms: i64, rows_json: []const u8, now_ms: i64) State {
    var next = current;
    const superseded = if (current.last_attempt_ms) |latest| latest > attempt_ms else false;
    if (!superseded) {
        next.retry_after_ms = null;
        next.strikes = 0;
    }
    if (current.last_ok_ms == null or current.last_ok_ms.? <= now_ms) {
        next.last_ok_ms = now_ms;
        next.last_rows_json = rows_json;
    }
    next.last_attempt_ms = @max(current.last_attempt_ms orelse attempt_ms, attempt_ms);
    return next;
}

/// What to store when the attempt made at `attempt_ms` was rate limited: the
/// cooldown is added to the row as it is now, whatever the row says (a 429 is
/// always respected), and the row's rows stay.
pub fn mergeRateLimited(current: State, attempt_ms: i64, server_delay_ms: ?i64, min_wait_ms: i64, now_ms: i64) State {
    var next = rateLimited(current, server_delay_ms, min_wait_ms, now_ms);
    next.last_attempt_ms = @max(current.last_attempt_ms orelse attempt_ms, attempt_ms);
    return next;
}

pub fn rowsToJson(arena: Allocator, rows: []const types.Row) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, rows, .{});
}

/// Rows from `rowsToJson`; null when the stored text does not parse (an older
/// or damaged cache is no cache). Every row comes back `stale`.
pub fn rowsFromJson(arena: Allocator, json: []const u8) Allocator.Error!?[]types.Row {
    const rows = std.json.parseFromSliceLeaky([]types.Row, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (rows) |*row| row.stale = true;
    return rows;
}

/// What a rate-limited source shows at `now_ms`: its last good rows, `stale`,
/// keeping their reset countdown (`resets in ...`) when they have one plus the
/// retry hint, or, with no cache, a failure "Claude is rate limiting quota checks, retry in 8m".
pub fn cooldownOutcome(arena: Allocator, name: []const u8, state: State, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    const retry = try rows_mod.durationText(arena, (state.retry_after_ms orelse now_ms) - now_ms);
    if (state.last_rows_json) |json| {
        if (try rowsFromJson(arena, json)) |cached| {
            const age = try rows_mod.durationText(arena, now_ms - (state.last_ok_ms orelse now_ms));
            const fallback = try arena.print("cached {s} ago · rate limited, retry in {s}", .{ age, retry });
            for (cached) |*row| {
                const reset = try rows_mod.resetsInText(arena, row.resets_at_ms, now_ms);
                row.detail_text = if (reset.len > 0)
                    try arena.print("{s} · rate limited, retry in {s}", .{ reset, retry })
                else
                    fallback;
            }
            return .{ .rows = cached };
        }
    }
    return .{ .failure = try arena.print("{s} is rate limiting quota checks, retry in {s}", .{ name, retry }) };
}

/// What a source shows when it was asked less than the minimum spacing ago:
/// its last good rows, `stale`, showing how long until reset (`resets in ...`)
/// when the row has a reset time (else "cached 3m ago"), or, with no usable
/// cache, a failure "Claude checked 2m ago, next check in 3m". Never a request.
pub fn spacedOutcome(arena: Allocator, name: []const u8, state: State, spacing_ms: i64, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    if (state.last_rows_json) |json| {
        if (try rowsFromJson(arena, json)) |cached| {
            const age = try rows_mod.durationText(arena, now_ms - (state.last_ok_ms orelse now_ms));
            const fallback = try arena.print("cached {s} ago", .{age});
            for (cached) |*row| {
                const reset = try rows_mod.resetsInText(arena, row.resets_at_ms, now_ms);
                row.detail_text = if (reset.len > 0) reset else fallback;
            }
            return .{ .rows = cached };
        }
    }
    const last = state.lastContactMs() orelse now_ms;
    const checked = try rows_mod.durationText(arena, now_ms - last);
    const next = try rows_mod.durationText(arena, last + spacing_ms - now_ms);
    return .{ .failure = try arena.print("{s} checked {s} ago, next check in {s}", .{ name, checked, next }) };
}

// --- database --------------------------------------------------------------

const select_sql =
    "SELECT retry_after_ms, strikes, last_ok_ms, last_rows_json, last_attempt_ms FROM provider_state WHERE source_key = ?1";
const upsert_sql =
    "INSERT OR REPLACE INTO provider_state(source_key, retry_after_ms, strikes, last_ok_ms, last_rows_json, last_attempt_ms)" ++
    " VALUES (?1, ?2, ?3, ?4, ?5, ?6)";

/// The stored state of `key`; the default when it has none.
fn readState(arena: Allocator, stmt: *sqlite.Stmt, key: []const u8) Error!State {
    try stmt.bindText(1, key);
    var state: State = .{};
    if (try stmt.step()) {
        state = .{
            .retry_after_ms = stmt.columnOptionalInt(0),
            .strikes = std.math.cast(u32, stmt.columnInt(1)) orelse 0,
            .last_ok_ms = stmt.columnOptionalInt(2),
            .last_rows_json = if (stmt.columnText(3)) |json| try arena.dupe(u8, json) else null,
            .last_attempt_ms = stmt.columnOptionalInt(4),
        };
    }
    try stmt.reset();
    return state;
}

fn writeState(stmt: *sqlite.Stmt, key: []const u8, state: State) Error!void {
    try stmt.bindText(1, key);
    try stmt.bindOptionalInt(2, state.retry_after_ms);
    try stmt.bindInt(3, state.strikes);
    try stmt.bindOptionalInt(4, state.last_ok_ms);
    try stmt.bindOptionalText(5, state.last_rows_json);
    try stmt.bindOptionalInt(6, state.last_attempt_ms);
    _ = try stmt.step();
    try stmt.reset();
}

/// The state of each key, in order; a key with no stored state, and every key
/// when the file does not exist yet, gets the default. Never creates the file.
/// Read-only bookkeeping for tests and diagnostics: polling goes through `claim`.
pub fn load(arena: Allocator, io: Io, db_path: []const u8, keys: []const []const u8) Error![]State {
    const states = try arena.alloc(State, keys.len);
    @memset(states, .{});
    Io.Dir.cwd().access(io, db_path, .{}) catch return states;

    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    var stmt = try db.prepare(select_sql);
    defer stmt.deinit();
    for (keys, states) |key, *state| state.* = try readState(arena, &stmt, key);
    return states;
}

/// Store each update in one write transaction (replacing the key's state).
/// Creates the file and its directory on first use. A plain overwrite, for
/// setting state up; answers from providers go through `commit`.
pub fn save(arena: Allocator, io: Io, db_path: []const u8, updates: []const Update) Error!void {
    if (updates.len == 0) return;
    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    try db.beginImmediate();
    errdefer db.rollback();
    var stmt = try db.prepare(upsert_sql);
    defer stmt.deinit();
    for (updates) |update| try writeState(&stmt, update.key, update.state);
    try db.commit();
}

/// One source to claim: its key and the provider's minimum spacing.
pub const ClaimRequest = struct {
    key: []const u8,
    spacing_ms: i64,
};

pub const Claim = struct {
    /// The stored state as the decision saw it (after `rebase`); for `.poll`
    /// it carries the new `last_attempt_ms`.
    state: State,
    decision: Decision,
};

/// Decide for every request whether its provider may be asked at `now_ms`,
/// and store `last_attempt_ms = now_ms` for each that may, all in one
/// `BEGIN IMMEDIATE` transaction: a second process runs this only after the
/// first has committed, and so sees the attempt. Creates the file on first
/// use. The caller polls only the `.poll` sources, and only if this returned;
/// on any error it must not poll at all.
pub fn claim(arena: Allocator, io: Io, db_path: []const u8, requests: []const ClaimRequest, now_ms: i64) Error![]Claim {
    return claimOnce(arena, io, db_path, requests, now_ms) catch |err| switch (err) {
        error.Corrupt => {
            try history.repair(arena, io, db_path);
            return claimOnce(arena, io, db_path, requests, now_ms);
        },
        else => return err,
    };
}

fn claimOnce(arena: Allocator, io: Io, db_path: []const u8, requests: []const ClaimRequest, now_ms: i64) Error![]Claim {
    const claims = try arena.alloc(Claim, requests.len);
    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    try db.beginImmediate();
    errdefer db.rollback();
    var select = try db.prepare(select_sql);
    defer select.deinit();
    var upsert = try db.prepare(upsert_sql);
    defer upsert.deinit();
    for (requests, claims) |request, *claimed| {
        const stored = try readState(arena, &select, request.key);
        const fixed = rebase(stored, now_ms);
        var state = fixed orelse stored;
        const decision = decide(state, request.spacing_ms, now_ms);
        if (decision == .poll) state.last_attempt_ms = now_ms;
        if (decision == .poll or fixed != null) try writeState(&upsert, request.key, state);
        claimed.* = .{ .state = state, .decision = decision };
    }
    try db.commit();
    return claims;
}

/// What came back from one polled source.
pub const Answer = union(enum) {
    /// Good rows, as `rowsToJson`.
    rows_json: []const u8,
    rate_limited: RateLimit,

    pub const RateLimit = struct {
        server_delay_ms: ?i64,
        /// The provider's minimum spacing: the cooldown is at least this long.
        min_wait_ms: i64,
    };
};

pub const Settlement = struct {
    key: []const u8,
    /// The `now_ms` the attempt was claimed with.
    attempt_ms: i64,
    answer: Answer,
};

/// Store each answer in one write transaction, merged with the row as it is
/// when the transaction starts (`mergeSuccess`, `mergeRateLimited`), and
/// return the merged states in order. The request is long over by now, so
/// another process may have claimed, answered or been rate limited meanwhile.
pub fn commit(arena: Allocator, io: Io, db_path: []const u8, now_ms: i64, settlements: []const Settlement) Error![]State {
    return commitOnce(arena, io, db_path, now_ms, settlements) catch |err| switch (err) {
        error.Corrupt => {
            try history.repair(arena, io, db_path);
            return commitOnce(arena, io, db_path, now_ms, settlements);
        },
        else => return err,
    };
}

fn commitOnce(arena: Allocator, io: Io, db_path: []const u8, now_ms: i64, settlements: []const Settlement) Error![]State {
    const merged = try arena.alloc(State, settlements.len);
    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    try db.beginImmediate();
    errdefer db.rollback();
    var select = try db.prepare(select_sql);
    defer select.deinit();
    var upsert = try db.prepare(upsert_sql);
    defer upsert.deinit();
    for (settlements, merged) |settlement, *state| {
        const current = try readState(arena, &select, settlement.key);
        state.* = switch (settlement.answer) {
            .rows_json => |json| mergeSuccess(current, settlement.attempt_ms, json, now_ms),
            .rate_limited => |limit| mergeRateLimited(current, settlement.attempt_ms, limit.server_delay_ms, limit.min_wait_ms, now_ms),
        };
        try writeState(&upsert, settlement.key, state.*);
    }
    try db.commit();
    return merged;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "backoff doubles from 5 minutes and caps at 60" {
    try testing.expectEqual(5 * minute, backoffMs(1));
    try testing.expectEqual(10 * minute, backoffMs(2));
    try testing.expectEqual(20 * minute, backoffMs(3));
    try testing.expectEqual(40 * minute, backoffMs(4));
    try testing.expectEqual(60 * minute, backoffMs(5));
    try testing.expectEqual(60 * minute, backoffMs(6));
    try testing.expectEqual(60 * minute, backoffMs(4_000_000_000));
}

test "consecutive rate limits escalate and a success resets" {
    const now: i64 = 1_000_000;
    var state: State = .{};
    var waits: [4]i64 = undefined;
    for (&waits) |*wait| {
        state = rateLimited(state, null, 0, now);
        wait.* = state.retry_after_ms.? - now;
    }
    try testing.expectEqualSlices(i64, &.{ 5 * minute, 10 * minute, 20 * minute, 40 * minute }, &waits);
    try testing.expectEqual(@as(u32, 4), state.strikes);
    try testing.expect(state.cooling(now + 39 * minute));
    try testing.expect(!state.cooling(now + 40 * minute));

    state = succeeded("[]", now);
    try testing.expectEqual(@as(?i64, null), state.retry_after_ms);
    try testing.expectEqual(@as(u32, 0), state.strikes);
    try testing.expectEqual(5 * minute, rateLimited(state, null, 0, now).retry_after_ms.? - now);
}

test "a server delay beats the backoff but is bounded; the cache survives" {
    const now: i64 = 5_000;
    const previous = succeeded("[]", 1_000);
    const hinted = rateLimited(previous, 90_000, 0, now);
    try testing.expectEqual(now + 90_000, hinted.retry_after_ms.?);
    try testing.expectEqualStrings("[]", hinted.last_rows_json.?);
    try testing.expectEqual(@as(?i64, 1_000), hinted.last_ok_ms);
    try testing.expectEqual(now + max_server_delay_ms, rateLimited(.{}, 30 * std.time.ms_per_day, 0, now).retry_after_ms.?);
}

fn sampleRows() [2]types.Row {
    return .{
        .{ .id = "anthropic.c1.five_hour", .provider_id = "anthropic", .account = "Max", .credential_id = "c1", .plan = "max", .label = "5h", .window = .five_hour, .percent_remaining = 88.5, .resets_at_ms = 72 * minute, .value_text = "89% left", .detail_text = "resets in 1h 0m" },
        .{ .id = "anthropic.c1.weekly_fable", .provider_id = "anthropic", .pool = "weekly_fable", .label = "Fable", .window = .weekly, .value_text = "70% left" },
    };
}

test "cooldown serves the cached rows, stale and annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = sampleRows();
    const stored = rateLimited(succeeded(try rowsToJson(arena, &rows), 0), null, 0, 12 * minute);
    const outcome = try cooldownOutcome(arena, "Claude", stored, 12 * minute + 1000);
    const cached = outcome.rows;
    try testing.expectEqual(@as(usize, 2), cached.len);
    for (cached) |row| try testing.expect(row.stale);
    try testing.expectEqualStrings("resets in 1h 0m · rate limited, retry in 5m", cached[0].detail_text);
    try testing.expectEqualStrings("cached 13m ago · rate limited, retry in 5m", cached[1].detail_text);
    try testing.expectEqualStrings("anthropic.c1.five_hour", cached[0].id);
    try testing.expectEqualStrings("c1", cached[0].credential_id.?);
    try testing.expectEqual(types.Window.five_hour, cached[0].window.?);
    try testing.expectEqual(@as(f64, 88.5), cached[0].percent_remaining.?);
    try testing.expectEqualStrings("weekly_fable", cached[1].pool);
}

test "cooldown without a usable cache is a failure that says when to retry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const none = rateLimited(.{}, null, 0, 0);
    const outcome = try cooldownOutcome(arena, "Claude", none, 60_000);
    try testing.expectEqualStrings("Claude is rate limiting quota checks, retry in 4m", outcome.failure);

    var damaged = none;
    damaged.last_rows_json = "{not json";
    const again = try cooldownOutcome(arena, "Claude", damaged, 60_000);
    try testing.expect(again == .failure);
}

test "state round trips through the history database" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "state", "history.sqlite" });

    // No file yet: defaults, and nothing is created.
    const keys = [_][]const u8{ "anthropic.c1", "openai.c2" };
    const empty = try load(arena, testing.io, db_path, &keys);
    try testing.expectEqual(@as(?i64, null), empty[0].retry_after_ms);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, db_path, .{}));

    const rows = sampleRows();
    const limited = rateLimited(succeeded(try rowsToJson(arena, &rows), 100), 60_000, 0, 1_000);
    try save(arena, testing.io, db_path, &.{
        .{ .key = "anthropic.c1", .state = limited },
        .{ .key = "openai.c2", .state = succeeded("[]", 200) },
    });

    const loaded = try load(arena, testing.io, db_path, &keys);
    try testing.expectEqual(@as(?i64, 61_000), loaded[0].retry_after_ms);
    try testing.expectEqual(@as(u32, 1), loaded[0].strikes);
    try testing.expectEqual(@as(?i64, 100), loaded[0].last_ok_ms);
    try testing.expectEqualStrings(limited.last_rows_json.?, loaded[0].last_rows_json.?);
    try testing.expectEqual(@as(?i64, null), loaded[1].retry_after_ms);
    try testing.expectEqual(@as(?i64, 200), loaded[1].last_ok_ms);

    // A later success replaces the cooldown.
    try save(arena, testing.io, db_path, &.{.{ .key = "anthropic.c1", .state = succeeded("[]", 300) }});
    const reset = try load(arena, testing.io, db_path, &keys);
    try testing.expectEqual(@as(?i64, null), reset[0].retry_after_ms);
    try testing.expectEqual(@as(u32, 0), reset[0].strikes);
}

const minute = std.time.ms_per_min;

fn tempDbPath(arena: Allocator, tmp: *testing.TmpDir) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return Io.Dir.path.join(arena, &.{ dir, "state", "history.sqlite" });
}

fn claimOne(arena: Allocator, db_path: []const u8, key: []const u8, spacing_ms: i64, now_ms: i64) !Claim {
    return (try claim(arena, testing.io, db_path, &.{.{ .key = key, .spacing_ms = spacing_ms }}, now_ms))[0];
}

fn loadOne(arena: Allocator, db_path: []const u8, key: []const u8) !State {
    return (try load(arena, testing.io, db_path, &.{key}))[0];
}

test "spacing runs from the last attempt, whatever its answer" {
    const spacing = 5 * minute;
    const now = 100 * minute;
    try testing.expectEqual(Decision.poll, decide(.{}, spacing, now));
    // A failed or timed-out poll has an attempt and no success: still spaced.
    try testing.expectEqual(Decision.spaced, decide(.{ .last_attempt_ms = now - minute }, spacing, now));
    try testing.expectEqual(Decision.poll, decide(.{ .last_attempt_ms = now - spacing }, spacing, now));
    // A failed attempt after an old success: the attempt counts.
    try testing.expectEqual(Decision.spaced, decide(.{ .last_ok_ms = now - 30 * minute, .last_attempt_ms = now - minute }, spacing, now));
    // A file from before attempts were stored only has `last_ok_ms`.
    try testing.expectEqual(Decision.spaced, decide(.{ .last_ok_ms = now - 2 * minute }, spacing, now));
    try testing.expectEqual(Decision.poll, decide(.{ .last_ok_ms = now - 6 * minute }, spacing, now));
    // A cooldown comes first.
    try testing.expectEqual(Decision.cooling, decide(.{ .retry_after_ms = now + minute, .last_attempt_ms = now - 10 * minute }, spacing, now));
}

test "a short Retry-After cannot undercut the provider's minimum spacing" {
    const now: i64 = 10_000;
    try testing.expectEqual(now + 5 * minute, rateLimited(.{}, 30_000, 5 * minute, now).retry_after_ms.?);
    // A longer server delay wins; a shorter backoff than the spacing does not.
    try testing.expectEqual(now + 20 * minute, rateLimited(.{}, 20 * minute, 5 * minute, now).retry_after_ms.?);
    try testing.expectEqual(now + 5 * minute, rateLimited(.{}, null, 5 * minute, now).retry_after_ms.?);
    // An existing longer cooldown is not shortened.
    const longer = rateLimited(.{ .retry_after_ms = now + 50 * minute }, 30_000, 5 * minute, now);
    try testing.expectEqual(now + 50 * minute, longer.retry_after_ms.?);
}

test "a clock that moved backwards keeps the waits, without free polls or a lock-out" {
    const now = 100 * minute;
    try testing.expect(rebase(.{ .last_attempt_ms = now - minute }, now) == null);
    // Three hours back: the attempt (and cooldown) are re-anchored at `now`.
    const stored: State = .{ .last_attempt_ms = now + 3 * 60 * minute, .last_ok_ms = now + 3 * 60 * minute - 8 * minute, .retry_after_ms = now + 3 * 60 * minute + 5 * minute, .strikes = 1 };
    const fixed = rebase(stored, now).?;
    try testing.expectEqual(@as(?i64, now), fixed.last_attempt_ms);
    try testing.expectEqual(@as(?i64, now - 8 * minute), fixed.last_ok_ms);
    try testing.expectEqual(@as(?i64, now + 5 * minute), fixed.retry_after_ms);
    try testing.expectEqual(Decision.cooling, decide(fixed, 5 * minute, now));
    try testing.expectEqual(Decision.poll, decide(fixed, 5 * minute, now + 5 * minute));
    // Only attempted (no cooldown): spaced now, free again after the spacing.
    const attempted = rebase(.{ .last_attempt_ms = now + 3 * 60 * minute }, now).?;
    try testing.expectEqual(Decision.spaced, decide(attempted, 5 * minute, now));
    try testing.expectEqual(Decision.poll, decide(attempted, 5 * minute, now + 5 * minute));
    // A cooldown further away than any server delay is cut back.
    const absurd = rebase(.{ .retry_after_ms = now + 30 * std.time.ms_per_day }, now).?;
    try testing.expectEqual(@as(?i64, now + max_server_delay_ms), absurd.retry_after_ms);
}

test "the attempt is stored before the request, so a crash, a failure or a timeout still spaces the next poll" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try tempDbPath(arena, &tmp);
    const now: i64 = 1_766_000_000_000;

    const first = try claimOne(arena, db_path, "anthropic.c1", 5 * minute, now);
    try testing.expectEqual(Decision.poll, first.decision);
    // The process now crashes, gets a 401, a 5xx or times out: nothing else is stored.
    const stored = try loadOne(arena, db_path, "anthropic.c1");
    try testing.expectEqual(@as(?i64, now), stored.last_attempt_ms);
    try testing.expectEqual(@as(?i64, null), stored.last_ok_ms);

    const again = try claimOne(arena, db_path, "anthropic.c1", 5 * minute, now + 4 * minute);
    try testing.expectEqual(Decision.spaced, again.decision);
    // A spaced claim is not an attempt: the spacing does not slide.
    try testing.expectEqual(@as(?i64, now), (try loadOne(arena, db_path, "anthropic.c1")).last_attempt_ms);
    try testing.expectEqual(Decision.poll, (try claimOne(arena, db_path, "anthropic.c1", 5 * minute, now + 5 * minute)).decision);
    // Other providers' keys are independent, and spacing is per request.
    try testing.expectEqual(Decision.poll, (try claimOne(arena, db_path, "openai.c2", 5 * minute, now + minute)).decision);
    try testing.expectEqual(Decision.spaced, (try claimOne(arena, db_path, "openai.c2", minute, now + minute + 1000)).decision);
}

test "without usable cached rows a spaced source says when it was checked and when it will be again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const none = try spacedOutcome(arena, "Claude", .{ .last_attempt_ms = 0 }, 5 * minute, 2 * minute);
    try testing.expectEqualStrings("Claude checked 2m ago, next check in 3m", none.failure);
    const damaged = try spacedOutcome(arena, "Claude", .{ .last_attempt_ms = 0, .last_ok_ms = -9 * minute, .last_rows_json = "{bad" }, 5 * minute, 2 * minute);
    try testing.expectEqualStrings("Claude checked 2m ago, next check in 3m", damaged.failure);

    const rows = sampleRows();
    const cached = try spacedOutcome(arena, "Claude", .{ .last_attempt_ms = 8 * minute, .last_ok_ms = 2 * minute, .last_rows_json = try rowsToJson(arena, &rows) }, 5 * minute, 10 * minute);
    try testing.expectEqual(@as(usize, 2), cached.rows.len);
    for (cached.rows) |row| try testing.expect(row.stale);
    try testing.expectEqualStrings("resets in 1h 2m", cached.rows[0].detail_text);
    try testing.expectEqualStrings("cached 8m ago", cached.rows[1].detail_text);
}

fn claimInThread(path: []const u8, key: []const u8, polls: *std.atomic.Value(u32), failures: *std.atomic.Value(u32)) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const claims = claim(arena_state.allocator(), testing.io, path, &.{.{ .key = key, .spacing_ms = 5 * minute }}, 1_000_000) catch {
        _ = failures.fetchAdd(1, .monotonic);
        return;
    };
    if (claims[0].decision == .poll) _ = polls.fetchAdd(1, .monotonic);
}

test "concurrent processes: exactly one claim polls" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try tempDbPath(arena, &tmp);
    // Create the schema first so the threads race for the attempt, not the setup.
    _ = try claimOne(arena, db_path, "other", 5 * minute, 1);

    var polls: std.atomic.Value(u32) = .init(0);
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [6]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, claimInThread, .{ db_path, "anthropic.c1", &polls, &failures });
    for (threads) |thread| thread.join();
    try testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), polls.load(.monotonic));
}

test "a slower, older success never erases a newer cooldown, and keeps newer rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try tempDbPath(arena, &tmp);
    const key = "anthropic.c1";
    const t0: i64 = 1_000_000;

    // Process A claims at t0 and is slow. Process B claims 6 minutes later and gets a 429.
    _ = try claimOne(arena, db_path, key, 5 * minute, t0);
    _ = try claimOne(arena, db_path, key, 5 * minute, t0 + 6 * minute);
    const limited = (try commit(arena, testing.io, db_path, t0 + 6 * minute, &.{.{
        .key = key,
        .attempt_ms = t0 + 6 * minute,
        .answer = .{ .rate_limited = .{ .server_delay_ms = 30 * minute, .min_wait_ms = 5 * minute } },
    }}))[0];
    try testing.expectEqual(@as(?i64, t0 + 36 * minute), limited.retry_after_ms);

    // A's success arrives now. Its rows are stored; B's cooldown stays.
    const merged = (try commit(arena, testing.io, db_path, t0 + 7 * minute, &.{.{
        .key = key,
        .attempt_ms = t0,
        .answer = .{ .rows_json = "[]" },
    }}))[0];
    try testing.expectEqual(@as(?i64, t0 + 36 * minute), merged.retry_after_ms);
    try testing.expectEqual(@as(u32, 1), merged.strikes);
    try testing.expectEqualStrings("[]", merged.last_rows_json.?);
    try testing.expectEqual(@as(?i64, t0 + 6 * minute), merged.last_attempt_ms);
    const stored = try loadOne(arena, db_path, key);
    try testing.expectEqual(merged.retry_after_ms, stored.retry_after_ms);

    // The newest attempt's own success does clear it.
    const cleared = (try commit(arena, testing.io, db_path, t0 + 40 * minute, &.{.{
        .key = key,
        .attempt_ms = t0 + 40 * minute,
        .answer = .{ .rows_json = "[1]" },
    }}))[0];
    try testing.expectEqual(@as(?i64, null), cleared.retry_after_ms);
    try testing.expectEqual(@as(u32, 0), cleared.strikes);
}

test "an older success does not replace newer rows, and an older 429 keeps them" {
    const t0: i64 = 1_000_000;
    const newest: State = .{ .last_ok_ms = t0 + 9 * minute, .last_rows_json = "[\"newest\"]", .last_attempt_ms = t0 + 9 * minute };
    const old_success = mergeSuccess(newest, t0, "[\"old\"]", t0 + 10 * minute - 5 * minute);
    try testing.expectEqualStrings("[\"newest\"]", old_success.last_rows_json.?);
    try testing.expectEqual(@as(?i64, t0 + 9 * minute), old_success.last_ok_ms);

    const old_limit = mergeRateLimited(newest, t0, null, 5 * minute, t0 + 10 * minute);
    try testing.expectEqualStrings("[\"newest\"]", old_limit.last_rows_json.?);
    try testing.expectEqual(@as(?i64, t0 + 15 * minute), old_limit.retry_after_ms);
    try testing.expectEqual(@as(?i64, t0 + 9 * minute), old_limit.last_attempt_ms);
}

const legacy_schema =
    \\CREATE TABLE readings (id INTEGER PRIMARY KEY, t_ms INTEGER NOT NULL, row_id TEXT NOT NULL, provider_id TEXT NOT NULL,
    \\  credential_id TEXT NOT NULL DEFAULT '', pool TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT '',
    \\  account TEXT NOT NULL DEFAULT '', window TEXT, percent_remaining REAL NOT NULL, resets_at_ms INTEGER);
    \\CREATE UNIQUE INDEX readings_series_time ON readings(row_id, credential_id, t_ms);
    \\CREATE INDEX readings_time ON readings(t_ms);
    \\CREATE TABLE provider_state (source_key TEXT PRIMARY KEY, retry_after_ms INTEGER,
    \\  strikes INTEGER NOT NULL DEFAULT 0, last_ok_ms INTEGER, last_rows_json TEXT);
    \\INSERT INTO readings(t_ms, row_id, provider_id, percent_remaining) VALUES (7, 'anthropic.c1.weekly', 'anthropic', 61);
    \\INSERT INTO provider_state VALUES ('anthropic.c1', 5000, 2, 4000, '[]');
    \\INSERT INTO provider_state VALUES ('openai.c2', NULL, 0, 90000, '[]');
    \\PRAGMA user_version = 1;
;

test "a database from before attempts were stored upgrades in place without losing data" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try tempDbPath(arena, &tmp);
    try Io.Dir.cwd().createDirPath(testing.io, Io.Dir.path.dirname(db_path).?);
    {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_write_create);
        defer db.deinit();
        try db.exec(legacy_schema);
    }

    // The first claim upgrades the file. openai.c2 last succeeded 10 s before: spaced.
    const claims = try claim(arena, testing.io, db_path, &.{
        .{ .key = "openai.c2", .spacing_ms = minute },
        .{ .key = "anthropic.c1", .spacing_ms = 5 * minute },
    }, 100_000);
    try testing.expectEqual(Decision.spaced, claims[0].decision);
    // The old cooldown (until 5000) has passed and 96 s is under 5 minutes since the success: spaced.
    try testing.expectEqual(Decision.spaced, claims[1].decision);

    const old = try loadOne(arena, db_path, "anthropic.c1");
    try testing.expectEqual(@as(?i64, 5000), old.retry_after_ms);
    try testing.expectEqual(@as(u32, 2), old.strikes);
    try testing.expectEqual(@as(?i64, 4000), old.last_ok_ms);
    try testing.expectEqual(@as(?i64, null), old.last_attempt_ms);
    try testing.expectEqualStrings("[]", old.last_rows_json.?);
    // Readings survived and the schema version is unchanged.
    const readings = try history.load(arena, testing.io, db_path, 0);
    try testing.expectEqual(@as(usize, 1), readings.len);
    try testing.expectEqual(@as(f64, 61), readings[0].percent_remaining);
    // And a later claim stores attempts.
    try testing.expectEqual(Decision.poll, (try claimOne(arena, db_path, "openai.c2", minute, 100_000 + 2 * minute)).decision);
    try testing.expectEqual(@as(?i64, 100_000 + 2 * minute), (try loadOne(arena, db_path, "openai.c2")).last_attempt_ms);
}

test "a corrupt database is moved aside, never overwritten, and rebuilt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try tempDbPath(arena, &tmp);
    const dir = Io.Dir.path.dirname(db_path).?;
    try Io.Dir.cwd().createDirPath(testing.io, dir);
    const garbage = "this is not a database, it is plain text that is long enough to look like a file header and then some more text to be safe\n";
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = db_path, .data = garbage });

    // Rebuilt: the claim works on a fresh file and polls (no memory survived).
    try testing.expectEqual(Decision.poll, (try claimOne(arena, db_path, "anthropic.c1", 5 * minute, 1_000)).decision);
    try testing.expectEqual(Decision.spaced, (try claimOne(arena, db_path, "anthropic.c1", 5 * minute, 2_000)).decision);

    var backups: usize = 0;
    var kept_garbage = false;
    var dir_handle = try Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer dir_handle.close(testing.io);
    var entries = dir_handle.iterate();
    while (try entries.next(testing.io)) |entry| {
        if (!mem.containsAtLeast(u8, entry.name, 1, ".corrupt-")) continue;
        const text = try dir_handle.readFileAlloc(testing.io, entry.name, arena, .limited(4096));
        backups += 1;
        kept_garbage = mem.eql(u8, text, garbage);
    }
    try testing.expectEqual(@as(usize, 1), backups);
    try testing.expect(kept_garbage);

    // A second corruption keeps the first backup.
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = db_path, .data = "a second file that is not a database either, long enough to be past any header check, padding padding padding" });
    try testing.expectEqual(Decision.poll, (try claimOne(arena, db_path, "anthropic.c1", 5 * minute, 3_000)).decision);
    var after: usize = 0;
    var again = dir_handle.iterate();
    while (try again.next(testing.io)) |entry| {
        if (mem.containsAtLeast(u8, entry.name, 1, ".corrupt-")) after += 1;
    }
    try testing.expectEqual(@as(usize, 2), after);
}

test "a database that cannot be used for other reasons is reported and nothing is moved" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // A directory where the file should be: SQLite cannot open it, and it is not "corrupt".
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });
    try Io.Dir.cwd().createDirPath(testing.io, db_path);
    try testing.expectError(error.CannotOpen, claim(arena, testing.io, db_path, &.{.{ .key = "k", .spacing_ms = minute }}, 1));
    try Io.Dir.cwd().access(testing.io, db_path, .{});
    var dir_handle = try Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer dir_handle.close(testing.io);
    var entries = dir_handle.iterate();
    var count: usize = 0;
    while (try entries.next(testing.io)) |_| count += 1;
    try testing.expectEqual(@as(usize, 1), count);
}
