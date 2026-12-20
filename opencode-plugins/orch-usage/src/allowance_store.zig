//! Incremental allowance store inside `history.sqlite`:
//! - `allowance_meta`: sync watermark (`last_sync_ms`), backfill flag, and tool-log start times.
//! - `allowance_intervals` + `allowance_interval_models`: closed burn intervals with pre-aggregated
//!   per-model tallies, capped to the newest `max_intervals_per_series` per series.
//! - `allowance_seen`: deduplicated messages from the last `seen_retention_ms` (48 h) so
//!   incremental syncs avoid double counting, fold in streamed token updates, and tally newly
//!   closed intervals across sync boundaries.
//! - `allowance_month_spend`: running calendar month-to-date API list-price spend per canonical
//!   `(month, provider_id, pool, credential_id)` bucket.
//!
//! `orch-usage allowance` reads only `history.sqlite` once backfilled; `quota --record` (or
//! `allowance --sync`) advances the watermark by scanning only newly modified logs and DB rows.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

const allowance = @import("allowance.zig");
const observe = @import("allowance_observe.zig");
const route = @import("allowance_route.zig");
const series = @import("allowance_series.zig");
const sources = @import("allowance_sources.zig");
const history = @import("history.zig");
const opencode_db = @import("opencode_db.zig");
const paths = @import("paths.zig");
const pricing = @import("pricing.zig");
const review_time = @import("review_time.zig");
const source_agy = @import("source_agy.zig");
const source_claude_code = @import("source_claude_code.zig");
const logs = @import("source_logs.zig");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

/// Maximum closed burn intervals kept per `(provider_id, pool, credential_id, window)` series.
pub const max_intervals_per_series: usize = 500;
/// Lookback overlap when running an incremental sync (catches recently finished / updated msgs).
pub const overlap_slack_ms: i64 = 10 * 60_000;
/// How long deduplicated message metadata stays in `allowance_seen` for interval tallying.
pub const seen_retention_ms: i64 = 48 * 3_600_000;
/// Backfill window (in addition to current local calendar month if longer).
const backfill_days: i64 = 30;

const meta_backfilled = "backfilled";
const meta_last_sync_ms = "last_sync_ms";
const meta_claude_from_ms = "claude_log_from_ms";
const meta_agy_from_ms = "agy_log_from_ms";

const SourceKind = enum {
    db,
    claude,
    agy,

    fn prefix(self: SourceKind) []const u8 {
        return switch (self) {
            .db => "db:",
            .claude => "claude:",
            .agy => "agy:",
        };
    }
};

const KeyedMessage = struct {
    msg_key: []const u8,
    message: types.Message,
    api_usd: ?f64,
    tokens_total: u64,
    month: []const u8,
    quota_provider: []const u8,
    pool: []const u8,
    credential_id: []const u8,
};

const Meta = struct {
    backfilled: bool = false,
    last_sync_ms: ?i64 = null,
    claude_log_from_ms: ?i64 = null,
    agy_log_from_ms: ?i64 = null,
};

/// Returns whether the initial backfill has already completed in `db_path`.
pub fn isBackfilled(arena: Allocator, io: Io, db_path: []const u8) bool {
    Io.Dir.cwd().access(io, db_path, .{}) catch return false;
    var db = sqlite.Db.open(arena.dupeSentinel(u8, db_path, 0) catch return false, .read_only) catch return false;
    defer db.deinit();
    var stmt = db.prepare("SELECT value FROM allowance_meta WHERE key = ?1") catch return false;
    defer stmt.deinit();
    stmt.bindText(1, meta_backfilled) catch return false;
    const has_row = stmt.step() catch return false;
    return has_row and mem.eql(u8, stmt.columnText(0) orelse "", "1");
}

/// Ensures the store is initialized and up to date: performs a one-time backfill if not yet
/// initialized, otherwise advances incrementally from `last_sync_ms - overlap_slack_ms`.
pub fn sync(
    scratch: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    db_path: []const u8,
    table: *const pricing.PriceTable,
    now_ms: i64,
) !void {
    const meta = readMeta(arena, io, db_path) catch Meta{};
    const is_backfill = !meta.backfilled or meta.last_sync_ms == null;
    const month_start = review_time.startOfLocalMonth(now_ms);
    const backfill_since = @min(now_ms - backfill_days * std.time.ms_per_day, month_start);
    const since_ms = if (is_backfill) backfill_since else @max(backfill_since, meta.last_sync_ms.? - overlap_slack_ms);
    const until_ms = now_ms + 1;

    const opencode_path = try paths.opencodeDb(arena, env);
    const db_messages = opencode_db.readMessages(arena, io, opencode_path, since_ms, until_ms) catch |err| switch (err) {
        error.OpenCodeDbNotFound, error.OpenCodeDbInMemory => &[_]types.Message{},
        else => return err,
    };
    const range: logs.Range = .{ .since_ms = since_ms, .until_ms = until_ms };
    const claude_msgs = try source_claude_code.read(scratch, arena, io, env, range);
    const agy_msgs = try source_agy.read(scratch, arena, io, env, range);

    const claude_from = minOptional(meta.claude_log_from_ms, if (claude_msgs.len > 0) claude_msgs[0].time_ms else null);
    const agy_from = minOptional(meta.agy_log_from_ms, if (agy_msgs.len > 0) agy_msgs[0].time_ms else null);

    var incoming: std.ArrayList(KeyedMessage) = .empty;
    for (db_messages) |msg| {
        if (isCoveredByLog(msg, &sources.claude_providers, claude_from)) continue;
        if (isCoveredByLog(msg, &sources.agy_providers, agy_from)) continue;
        if (try buildKeyed(arena, .db, msg, table)) |km| try incoming.append(arena, km);
    }
    for (claude_msgs) |msg| {
        if (try buildKeyed(arena, .claude, msg, table)) |km| try incoming.append(arena, km);
    }
    for (agy_msgs) |msg| {
        if (try buildKeyed(arena, .agy, msg, table)) |km| try incoming.append(arena, km);
    }

    const readings_since = if (is_backfill) backfill_since else now_ms - backfill_days * std.time.ms_per_day;
    const readings = try history.load(arena, io, db_path, readings_since);
    const pools = try series.buildPools(arena, readings, null);

    var db = try history.openForWrite(arena, io, db_path);
    defer db.deinit();
    try db.beginImmediate();
    errdefer db.rollback();

    if (is_backfill) {
        try db.exec("DELETE FROM allowance_month_spend");
        try db.exec("DELETE FROM allowance_seen");
        try db.exec("DELETE FROM allowance_interval_models");
        try db.exec("DELETE FROM allowance_intervals");
    }

    const seen_floor = now_ms - seen_retention_ms;
    try upsertMessages(&db, incoming.items, is_backfill, seen_floor);

    const tally_priced: []const route.PricedMessage = if (is_backfill)
        try toPricedSlice(arena, incoming.items)
    else
        try loadSeenAsPriced(arena, &db);

    const refresh_after_ms: i64 = if (is_backfill) std.math.minInt(i64) else meta.last_sync_ms.? - overlap_slack_ms;
    const interval_floor_ms: i64 = if (is_backfill) backfill_since else seen_floor;
    try syncIntervals(arena, &db, pools, tally_priced, refresh_after_ms, interval_floor_ms);
    try pruneIntervals(&db, pools);
    try pruneSeen(&db, seen_floor);

    try setMeta(&db, meta_backfilled, "1");
    try setMetaInt(arena, &db, meta_last_sync_ms, now_ms);
    if (claude_from) |t| try setMetaInt(arena, &db, meta_claude_from_ms, t);
    if (agy_from) |t| try setMetaInt(arena, &db, meta_agy_from_ms, t);
    try db.commit();
}

/// Loads stored closed-interval samples and month-to-date spend buckets from `history.sqlite`.
/// Never touches `opencode.db` or JSONL logs.
pub fn load(
    arena: Allocator,
    io: Io,
    db_path: []const u8,
    month: []const u8,
    since_ms: i64,
    only: ?[]const u8,
) !allowance.StoredState {
    Io.Dir.cwd().access(io, db_path, .{}) catch return .{ .month = month };
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_only);
    defer db.deinit();

    const spend = try loadMonthSpend(arena, &db, month);
    const pool_samples = try loadPoolSamples(arena, &db, since_ms, only);
    return .{
        .month = month,
        .month_spend_usd = spend.total_usd,
        .spend_buckets = spend.buckets,
        .pool_samples = pool_samples,
    };
}

fn minOptional(a: ?i64, b: ?i64) ?i64 {
    if (a == null) return b;
    if (b == null) return a;
    return @min(a.?, b.?);
}

fn isCoveredByLog(msg: types.Message, covered_providers: []const []const u8, log_from: ?i64) bool {
    const from = log_from orelse return false;
    if (msg.time_ms < from - sources.overlap_slack_ms_pub) return false;
    for (covered_providers) |provider| {
        if (mem.eql(u8, provider, msg.provider_id)) return true;
    }
    return false;
}

fn tokenTotal(tokens: types.Tokens) u64 {
    return tokens.input + tokens.output + tokens.reasoning + tokens.cache_read + tokens.cache_write;
}

fn buildKeyed(arena: Allocator, kind: SourceKind, msg: types.Message, table: *const pricing.PriceTable) !?KeyedMessage {
    if (pricing.isFree(msg.provider_id, msg.model_id)) return null;
    const routed = route.poolOfModel(msg.provider_id, msg.model_id);
    return .{
        .msg_key = try arena.print("{s}{s}", .{ kind.prefix(), msg.id }),
        .message = msg,
        .api_usd = pricing.apiCostUsd(table, msg.provider_id, msg.model_id, msg.tokens, msg.time_ms),
        .tokens_total = tokenTotal(msg.tokens),
        .month = try review_time.localMonthKey(arena, msg.time_ms),
        .quota_provider = routed.provider_id,
        .pool = routed.pool,
        .credential_id = msg.credential_id orelse "",
    };
}

fn readMeta(arena: Allocator, io: Io, db_path: []const u8) !Meta {
    Io.Dir.cwd().access(io, db_path, .{}) catch return .{};
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_only);
    defer db.deinit();
    var stmt = db.prepare("SELECT key, value FROM allowance_meta") catch return .{};
    defer stmt.deinit();
    var meta: Meta = .{};
    while (try stmt.step()) {
        const key = stmt.columnText(0) orelse continue;
        const val = stmt.columnText(1) orelse continue;
        if (mem.eql(u8, key, meta_backfilled)) meta.backfilled = mem.eql(u8, val, "1");
        if (mem.eql(u8, key, meta_last_sync_ms)) meta.last_sync_ms = std.fmt.parseInt(i64, val, 10) catch null;
        if (mem.eql(u8, key, meta_claude_from_ms)) meta.claude_log_from_ms = std.fmt.parseInt(i64, val, 10) catch null;
        if (mem.eql(u8, key, meta_agy_from_ms)) meta.agy_log_from_ms = std.fmt.parseInt(i64, val, 10) catch null;
    }
    return meta;
}

fn setMeta(db: *sqlite.Db, key: []const u8, value: []const u8) !void {
    var stmt = try db.prepare("INSERT OR REPLACE INTO allowance_meta(key, value) VALUES (?1, ?2)");
    defer stmt.deinit();
    try stmt.bindText(1, key);
    try stmt.bindText(2, value);
    _ = try stmt.step();
}

fn setMetaInt(arena: Allocator, db: *sqlite.Db, key: []const u8, value: i64) !void {
    try setMeta(db, key, try arena.print("{d}", .{value}));
}

fn bindOptionalDouble(stmt: *sqlite.Stmt, index: c_int, value: ?f64) !void {
    if (value) |v| try stmt.bindDouble(index, v) else try stmt.bindNull(index);
}

fn upsertMessages(db: *sqlite.Db, incoming: []const KeyedMessage, is_backfill: bool, seen_floor: i64) !void {
    var find_seen = try db.prepare(
        "SELECT time_ms, month, quota_provider, pool, credential_id, api_usd, tokens FROM allowance_seen WHERE msg_key = ?1",
    );
    defer find_seen.deinit();
    var put_seen = try db.prepare(
        "INSERT OR REPLACE INTO allowance_seen" ++
            "(msg_key, time_ms, month, quota_provider, pool, credential_id, msg_provider_id, model_id, api_usd, tokens, free)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, 0)",
    );
    defer put_seen.deinit();
    var add_spend = try db.prepare(
        "INSERT INTO allowance_month_spend(month, provider_id, pool, credential_id, api_usd)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5)" ++
            " ON CONFLICT(month, provider_id, pool, credential_id) DO UPDATE SET api_usd = MAX(0, api_usd + excluded.api_usd)",
    );
    defer add_spend.deinit();

    for (incoming) |km| {
        if (is_backfill) {
            if (km.api_usd) |usd| {
                if (usd > 0) try bumpSpend(&add_spend, km.month, km.quota_provider, km.pool, km.credential_id, usd);
            }
            if (km.message.time_ms >= seen_floor) try storeSeen(&put_seen, km, km.message.time_ms, km.api_usd, km.tokens_total);
            continue;
        }

        try find_seen.bindText(1, km.msg_key);
        const existed = try find_seen.step();
        if (!existed) {
            try find_seen.reset();
            try storeSeen(&put_seen, km, km.message.time_ms, km.api_usd, km.tokens_total);
            if (km.api_usd) |usd| {
                if (usd > 0) try bumpSpend(&add_spend, km.month, km.quota_provider, km.pool, km.credential_id, usd);
            }
            continue;
        }

        const old_time = find_seen.columnInt(0);
        const old_usd: ?f64 = if (find_seen.isNull(5)) null else find_seen.columnDouble(5);
        const old_tokens: u64 = @intCast(@max(0, find_seen.columnInt(6)));
        const new_time = @max(old_time, km.message.time_ms);
        const new_tokens = @max(old_tokens, km.tokens_total);
        const new_usd: ?f64 = if (old_usd == null) km.api_usd else if (km.api_usd == null) old_usd else @max(old_usd.?, km.api_usd.?);
        const delta_usd = (new_usd orelse 0) - (old_usd orelse 0);
        try find_seen.reset();

        if (new_time != old_time or new_tokens != old_tokens or delta_usd > 0) {
            try storeSeen(&put_seen, km, new_time, new_usd, new_tokens);
            if (delta_usd > 0) try bumpSpend(&add_spend, km.month, km.quota_provider, km.pool, km.credential_id, delta_usd);
        }
    }
}

fn storeSeen(stmt: *sqlite.Stmt, km: KeyedMessage, time_ms: i64, api_usd: ?f64, tokens: u64) !void {
    try stmt.bindText(1, km.msg_key);
    try stmt.bindInt(2, time_ms);
    try stmt.bindText(3, km.month);
    try stmt.bindText(4, km.quota_provider);
    try stmt.bindText(5, km.pool);
    try stmt.bindText(6, km.credential_id);
    try stmt.bindText(7, km.message.provider_id);
    try stmt.bindText(8, km.message.model_id);
    try bindOptionalDouble(stmt, 9, api_usd);
    try stmt.bindInt(10, @intCast(tokens));
    _ = try stmt.step();
    try stmt.reset();
}

fn bumpSpend(stmt: *sqlite.Stmt, month: []const u8, provider: []const u8, pool: []const u8, cred: []const u8, delta: f64) !void {
    try stmt.bindText(1, month);
    try stmt.bindText(2, provider);
    try stmt.bindText(3, pool);
    try stmt.bindText(4, cred);
    try stmt.bindDouble(5, delta);
    _ = try stmt.step();
    try stmt.reset();
}

fn toPricedSlice(arena: Allocator, incoming: []const KeyedMessage) ![]route.PricedMessage {
    const out = try arena.alloc(route.PricedMessage, incoming.len);
    for (incoming, out) |km, *slot| {
        slot.* = .{ .message = km.message, .api_usd = km.api_usd, .free = false };
    }
    return out;
}

fn loadSeenAsPriced(arena: Allocator, db: *sqlite.Db) ![]route.PricedMessage {
    var stmt = try db.prepare(
        "SELECT time_ms, msg_provider_id, model_id, credential_id, api_usd, tokens FROM allowance_seen ORDER BY time_ms",
    );
    defer stmt.deinit();
    var list: std.ArrayList(route.PricedMessage) = .empty;
    while (try stmt.step()) {
        const cred = stmt.columnText(3) orelse "";
        const usd: ?f64 = if (stmt.isNull(4)) null else stmt.columnDouble(4);
        const tokens: u64 = @intCast(@max(0, stmt.columnInt(5)));
        try list.append(arena, .{
            .message = .{
                .id = "",
                .session_id = "",
                .time_ms = stmt.columnInt(0),
                .provider_id = try arena.dupe(u8, stmt.columnText(1) orelse continue),
                .model_id = try arena.dupe(u8, stmt.columnText(2) orelse continue),
                .credential_id = if (cred.len == 0) null else try arena.dupe(u8, cred),
                .tokens = .{ .input = tokens },
            },
            .api_usd = usd,
            .free = false,
        });
    }
    return list.toOwnedSlice(arena);
}

fn syncIntervals(
    arena: Allocator,
    db: *sqlite.Db,
    pools: []const series.Pool,
    messages: []const route.PricedMessage,
    refresh_after_ms: i64,
    interval_floor_ms: i64,
) !void {
    var find_id = try db.prepare(
        "SELECT id FROM allowance_intervals" ++
            " WHERE provider_id = ?1 AND pool = ?2 AND credential_id = ?3 AND window = ?4 AND from_ms = ?5 AND to_ms = ?6",
    );
    defer find_id.deinit();
    var insert_interval = try db.prepare(
        "INSERT INTO allowance_intervals" ++
            "(provider_id, pool, credential_id, window, from_ms, to_ms, delta, precise, foreign_api_usd, foreign_tokens, foreign_count)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)" ++
            " ON CONFLICT(provider_id, pool, credential_id, window, from_ms, to_ms) DO UPDATE SET" ++
            " delta = excluded.delta, precise = excluded.precise," ++
            " foreign_api_usd = excluded.foreign_api_usd, foreign_tokens = excluded.foreign_tokens, foreign_count = excluded.foreign_count",
    );
    defer insert_interval.deinit();
    var delete_models = try db.prepare("DELETE FROM allowance_interval_models WHERE interval_id = ?1");
    defer delete_models.deinit();
    var insert_model = try db.prepare(
        "INSERT INTO allowance_interval_models(interval_id, provider_id, model_id, api_usd, tokens)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer insert_model.deinit();

    var tally: observe.Tally = .{};
    for (pools) |pool| {
        const key = pool.key;
        const cred = key.credential_id orelse "";
        const scope: route.Scope = .{
            .provider_id = key.provider_id,
            .pool = key.pool,
            .credential_id = key.credential_id,
            .accounts_in_provider = pool.accounts,
        };
        const pool_msgs = try route.poolMessages(arena, scope, messages);
        for (pool.windows) |win| {
            const win_name = @tagName(win.window);
            for (win.intervals) |interval| {
                if (interval.from_ms < interval_floor_ms) continue;
                try find_id.bindText(1, key.provider_id);
                try find_id.bindText(2, key.pool);
                try find_id.bindText(3, cred);
                try find_id.bindText(4, win_name);
                try find_id.bindInt(5, interval.from_ms);
                try find_id.bindInt(6, interval.to_ms);
                const exists = try find_id.step();
                const existing_id: ?i64 = if (exists) find_id.columnInt(0) else null;
                try find_id.reset();
                if (exists and interval.to_ms < refresh_after_ms) continue;

                try observe.tallyInterval(arena, &tally, pool_msgs, interval);
                try insert_interval.bindText(1, key.provider_id);
                try insert_interval.bindText(2, key.pool);
                try insert_interval.bindText(3, cred);
                try insert_interval.bindText(4, win_name);
                try insert_interval.bindInt(5, interval.from_ms);
                try insert_interval.bindInt(6, interval.to_ms);
                try insert_interval.bindDouble(7, interval.delta);
                try insert_interval.bindInt(8, @intFromBool(interval.precise));
                try insert_interval.bindDouble(9, tally.foreign_api_usd);
                try insert_interval.bindInt(10, @intCast(tally.foreign_tokens));
                try insert_interval.bindInt(11, @intCast(tally.foreign_count));
                _ = try insert_interval.step();
                try insert_interval.reset();

                const interval_id = existing_id orelse blk: {
                    try find_id.bindText(1, key.provider_id);
                    try find_id.bindText(2, key.pool);
                    try find_id.bindText(3, cred);
                    try find_id.bindText(4, win_name);
                    try find_id.bindInt(5, interval.from_ms);
                    try find_id.bindInt(6, interval.to_ms);
                    _ = try find_id.step();
                    const id = find_id.columnInt(0);
                    try find_id.reset();
                    break :blk id;
                };

                try delete_models.bindInt(1, interval_id);
                _ = try delete_models.step();
                try delete_models.reset();

                for (tally.models.items) |model| {
                    try insert_model.bindInt(1, interval_id);
                    try insert_model.bindText(2, model.provider_id);
                    try insert_model.bindText(3, model.model_id);
                    try bindOptionalDouble(&insert_model, 4, if (model.priced) model.api_usd else null);
                    try insert_model.bindInt(5, @intCast(model.tokens));
                    _ = try insert_model.step();
                    try insert_model.reset();
                }
            }
        }
    }
}

fn pruneIntervals(db: *sqlite.Db, pools: []const series.Pool) !void {
    var prune_models = try db.prepare(
        "DELETE FROM allowance_interval_models WHERE interval_id IN (" ++
            "SELECT id FROM allowance_intervals WHERE provider_id = ?1 AND pool = ?2 AND credential_id = ?3 AND window = ?4" ++
            " ORDER BY to_ms DESC LIMIT -1 OFFSET ?5)",
    );
    defer prune_models.deinit();
    var prune_rows = try db.prepare(
        "DELETE FROM allowance_intervals WHERE id IN (" ++
            "SELECT id FROM allowance_intervals WHERE provider_id = ?1 AND pool = ?2 AND credential_id = ?3 AND window = ?4" ++
            " ORDER BY to_ms DESC LIMIT -1 OFFSET ?5)",
    );
    defer prune_rows.deinit();
    const limit: i64 = @intCast(max_intervals_per_series);
    for (pools) |pool| {
        const key = pool.key;
        const cred = key.credential_id orelse "";
        for (pool.windows) |win| {
            const win_name = @tagName(win.window);
            try prune_models.bindText(1, key.provider_id);
            try prune_models.bindText(2, key.pool);
            try prune_models.bindText(3, cred);
            try prune_models.bindText(4, win_name);
            try prune_models.bindInt(5, limit);
            _ = try prune_models.step();
            try prune_models.reset();

            try prune_rows.bindText(1, key.provider_id);
            try prune_rows.bindText(2, key.pool);
            try prune_rows.bindText(3, cred);
            try prune_rows.bindText(4, win_name);
            try prune_rows.bindInt(5, limit);
            _ = try prune_rows.step();
            try prune_rows.reset();
        }
    }
}

fn pruneSeen(db: *sqlite.Db, seen_floor: i64) !void {
    var stmt = try db.prepare("DELETE FROM allowance_seen WHERE time_ms < ?1");
    defer stmt.deinit();
    try stmt.bindInt(1, seen_floor);
    _ = try stmt.step();
}

const LoadedSpend = struct {
    total_usd: f64,
    buckets: []const allowance.SpendBucket,
};

fn loadMonthSpend(arena: Allocator, db: *sqlite.Db, month: []const u8) !LoadedSpend {
    var stmt = db.prepare(
        "SELECT provider_id, pool, credential_id, api_usd FROM allowance_month_spend WHERE month = ?1",
    ) catch return .{ .total_usd = 0, .buckets = &.{} };
    defer stmt.deinit();
    try stmt.bindText(1, month);
    var list: std.ArrayList(allowance.SpendBucket) = .empty;
    var total: f64 = 0;
    while (try stmt.step()) {
        const usd = stmt.columnDouble(3);
        total += usd;
        try list.append(arena, .{
            .provider_id = try arena.dupe(u8, stmt.columnText(0) orelse ""),
            .pool = try arena.dupe(u8, stmt.columnText(1) orelse ""),
            .credential_id = try arena.dupe(u8, stmt.columnText(2) orelse ""),
            .api_usd = usd,
        });
    }
    return .{ .total_usd = total, .buckets = list.items };
}

fn loadPoolSamples(arena: Allocator, db: *sqlite.Db, since_ms: i64, only: ?[]const u8) ![]const allowance.StoredPool {
    var stmt = db.prepare(
        "SELECT id, provider_id, pool, credential_id, window, from_ms, to_ms, delta, precise," ++
            " foreign_api_usd, foreign_tokens, foreign_count" ++
            " FROM allowance_intervals WHERE to_ms >= ?1" ++
            " ORDER BY provider_id, pool, credential_id, window, to_ms",
    ) catch return &.{};
    defer stmt.deinit();
    try stmt.bindInt(1, since_ms);

    var model_stmt = db.prepare(
        "SELECT provider_id, model_id, api_usd, tokens FROM allowance_interval_models WHERE interval_id = ?1",
    ) catch return &.{};
    defer model_stmt.deinit();

    var pools: std.ArrayList(allowance.StoredPool) = .empty;
    var cur_samples: std.ArrayList(observe.IntervalSample) = .empty;
    var cur_provider: []const u8 = "";
    var cur_pool: []const u8 = "";
    var cur_cred: []const u8 = "";
    var cur_window: types.Window = .other;
    var have_cur = false;

    while (try stmt.step()) {
        const provider = stmt.columnText(1) orelse continue;
        if (only) |wanted| {
            if (!mem.eql(u8, wanted, provider)) continue;
        }
        const pool = stmt.columnText(2) orelse "";
        const cred = stmt.columnText(3) orelse "";
        const window = std.meta.stringToEnum(types.Window, stmt.columnText(4) orelse continue) orelse continue;

        const same_group = have_cur and
            cur_window == window and
            mem.eql(u8, cur_provider, provider) and
            mem.eql(u8, cur_pool, pool) and
            mem.eql(u8, cur_cred, cred);
        if (!same_group) {
            if (have_cur) {
                try pools.append(arena, .{
                    .key = .{
                        .provider_id = cur_provider,
                        .pool = cur_pool,
                        .credential_id = if (cur_cred.len == 0) null else cur_cred,
                    },
                    .window = cur_window,
                    .samples = try cur_samples.toOwnedSlice(arena),
                });
            }
            cur_provider = try arena.dupe(u8, provider);
            cur_pool = try arena.dupe(u8, pool);
            cur_cred = try arena.dupe(u8, cred);
            cur_window = window;
            have_cur = true;
        }

        const interval_id = stmt.columnInt(0);
        try model_stmt.bindInt(1, interval_id);
        var models_list: std.ArrayList(observe.ModelTotal) = .empty;
        while (try model_stmt.step()) {
            const priced = !model_stmt.isNull(2);
            try models_list.append(arena, .{
                .provider_id = try arena.dupe(u8, model_stmt.columnText(0) orelse ""),
                .model_id = try arena.dupe(u8, model_stmt.columnText(1) orelse ""),
                .api_usd = if (priced) model_stmt.columnDouble(2) else 0,
                .tokens = @intCast(@max(0, model_stmt.columnInt(3))),
                .priced = priced,
            });
        }
        try model_stmt.reset();

        try cur_samples.append(arena, .{
            .interval = .{
                .from_ms = stmt.columnInt(5),
                .to_ms = stmt.columnInt(6),
                .delta = stmt.columnDouble(7),
                .precise = stmt.columnInt(8) != 0,
            },
            .models = try models_list.toOwnedSlice(arena),
            .foreign_api_usd = stmt.columnDouble(9),
            .foreign_tokens = @intCast(@max(0, stmt.columnInt(10))),
            .foreign_count = @intCast(@max(0, stmt.columnInt(11))),
        });
    }
    if (have_cur) {
        try pools.append(arena, .{
            .key = .{
                .provider_id = cur_provider,
                .pool = cur_pool,
                .credential_id = if (cur_cred.len == 0) null else cur_cred,
            },
            .window = cur_window,
            .samples = try cur_samples.toOwnedSlice(arena),
        });
    }
    return pools.items;
}

// --- tests -----------------------------------------------------------------

fn insertTestMessage(db: *sqlite.Db, id: []const u8, created: i64, model: []const u8, provider: []const u8, cred: ?[]const u8, input_tokens: i64) !void {
    var stmt = try db.prepare(
        "INSERT INTO session_message(id, session_id, type, seq, time_created, time_updated, data)" ++
            " VALUES (?1, 's1', 'assistant', 0, ?2, ?2, ?3)",
    );
    defer stmt.deinit();
    var buf: [512]u8 = undefined;
    const data = if (cred) |c|
        try std.fmt.bufPrint(&buf,
            \\{{"model":{{"id":"{s}","providerID":"{s}"}},"credentialID":"{s}","tokens":{{"input":{d},"output":0,"cache":{{"read":0,"write":0}}}},"time":{{"created":{d},"completed":{d}}}}}
        , .{ model, provider, c, input_tokens, created, created })
    else
        try std.fmt.bufPrint(&buf,
            \\{{"model":{{"id":"{s}","providerID":"{s}"}},"tokens":{{"input":{d},"output":0,"cache":{{"read":0,"write":0}}}},"time":{{"created":{d},"completed":{d}}}}}
        , .{ model, provider, input_tokens, created, created });
    try stmt.bindText(1, id);
    try stmt.bindInt(2, created);
    try stmt.bindText(3, data);
    _ = try stmt.step();
}

test "backfill and incremental sync populate samples and month spend without double counting" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });
    const oc_path = try Io.Dir.path.join(arena, &.{ dir, "opencode.db" });

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", dir);
    try env.put("OPENCODE_DB", oc_path);
    try env.put("CLAUDE_CONFIG_DIR", try Io.Dir.path.join(arena, &.{ dir, "no-claude" }));
    try env.put("TZ", "UTC");

    // Build a minimal opencode.db with one OpenAI message.
    const t0: i64 = 1_797_700_000_000;
    {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, oc_path, 0), .read_write_create);
        defer db.deinit();
        try db.exec(
            \\CREATE TABLE session_message (id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL,
            \\  seq integer NOT NULL, time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL);
        );
        try insertTestMessage(&db, "m1", t0 + 60_000, "gpt-5", "openai", "cred_1", 1_000_000);
    }
    const reset_at = t0 + 30 * std.time.ms_per_day;
    try history.record(arena, io, db_path, &.{
        .{ .t_ms = t0, .row_id = "openai.cred_1.monthly", .provider_id = "openai", .credential_id = "cred_1", .plan = "plus", .window = .monthly, .percent_remaining = 100, .resets_at_ms = reset_at },
        .{ .t_ms = t0 + 3_600_000, .row_id = "openai.cred_1.monthly", .provider_id = "openai", .credential_id = "cred_1", .plan = "plus", .window = .monthly, .percent_remaining = 99, .resets_at_ms = reset_at },
    });

    const table = try pricing.PriceTable.loadLeaky(arena);
    try std.testing.expect(!isBackfilled(arena, io, db_path));
    try sync(gpa, arena, io, &env, db_path, &table, t0 + 3_600_000);
    try std.testing.expect(isBackfilled(arena, io, db_path));

    const month = try review_time.localMonthKey(arena, t0 + 3_600_000);
    const first = try load(arena, io, db_path, month, 0, null);
    try std.testing.expect(first.month_spend_usd > 0);
    try std.testing.expectEqual(@as(usize, 1), first.pool_samples.len);
    try std.testing.expectEqual(@as(usize, 1), first.pool_samples[0].samples.len);

    // Syncing again with no new messages must not double count month spend.
    try sync(gpa, arena, io, &env, db_path, &table, t0 + 3_900_000);
    const second = try load(arena, io, db_path, month, 0, null);
    try std.testing.expectApproxEqAbs(first.month_spend_usd, second.month_spend_usd, 1e-9);

    // Adding a second message increases spend and creates a second interval sample.
    {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, oc_path, 0), .read_write_create);
        defer db.deinit();
        try insertTestMessage(&db, "m2", t0 + 4_000_000, "gpt-5", "openai", "cred_1", 1_000_000);
    }
    try history.record(arena, io, db_path, &.{
        .{ .t_ms = t0 + 7_200_000, .row_id = "openai.cred_1.monthly", .provider_id = "openai", .credential_id = "cred_1", .plan = "plus", .window = .monthly, .percent_remaining = 98, .resets_at_ms = reset_at },
    });
    try sync(gpa, arena, io, &env, db_path, &table, t0 + 7_200_000);
    const third = try load(arena, io, db_path, month, 0, null);
    try std.testing.expectApproxEqAbs(first.month_spend_usd * 2, third.month_spend_usd, 1e-9);
    try std.testing.expectEqual(@as(usize, 2), third.pool_samples[0].samples.len);
}
