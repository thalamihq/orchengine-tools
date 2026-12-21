//! Per-model subscription multipliers from quota history.
//!
//! A multiplier is plan dollars consumed per real-API dollar: 1% of a quota window costs
//! `plan_usd_month × window_share / 100`, compared with the API price of the messages sent in
//! the interval between two readings. Intervals where one model dominates the pool's messages
//! are attributed to it; mixed intervals are not. See `DESIGN.md` for the fixes over the
//! TypeScript estimator and `allowance_*.zig` for the pieces.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const format = @import("allowance_format.zig");
const joint = @import("allowance_joint.zig");
const models = @import("allowance_models.zig");
const observe = @import("allowance_observe.zig");
const plans_mod = @import("allowance_plans.zig");
const route = @import("allowance_route.zig");
const series = @import("allowance_series.zig");
const pricing = @import("pricing.zig");
const review_time = @import("review_time.zig");
const types = @import("types.zig");

pub const PricedMessage = route.PricedMessage;
pub const Plans = plans_mod.Plans;
pub const poolOfModel = route.poolOfModel;
pub const IntervalSample = observe.IntervalSample;

/// Month-to-date spend bucket accumulated by `allowance_store`.
pub const SpendBucket = struct {
    provider_id: []const u8,
    pool: []const u8,
    credential_id: []const u8,
    api_usd: f64,
};

/// Pre-aggregated pool inputs loaded from `history.sqlite`.
pub const StoredPool = struct {
    key: series.PoolKey,
    window: types.Window,
    samples: []const IntervalSample,
};

/// Pre-aggregated inputs for `estimateFromSamples`.
pub const StoredState = struct {
    month: []const u8 = "",
    month_spend_usd: f64 = 0,
    spend_buckets: []const SpendBucket = &.{},
    pool_samples: []const StoredPool = &.{},
    /// Optional log source names/caveats are ignored in UI text; kept for diagnostics only.
    notes_by_provider: []const ProviderNote = &.{},
};

pub const ProviderNote = struct {
    provider_id: []const u8,
    note: []const u8,
};

/// Prices every message through `pricing.zig`, then runs the estimate.
pub fn estimate(
    arena: Allocator,
    readings: []const types.Reading,
    messages: []const types.Message,
    table: *const pricing.PriceTable,
    plans: Plans,
    now_ms: i64,
    only: ?[]const u8,
) !types.AllowanceReport {
    const priced = try arena.alloc(PricedMessage, messages.len);
    for (messages, priced) |message, *slot| slot.* = priceMessage(table, message);
    return estimateCore(arena, readings, priced, plans, now_ms, only);
}

/// The only place that touches `pricing.zig`.
fn priceMessage(table: *const pricing.PriceTable, message: types.Message) PricedMessage {
    return .{
        .message = message,
        .api_usd = pricing.apiCostUsd(table, message.provider_id, message.model_id, message.tokens, message.time_ms),
        .free = pricing.isFree(message.provider_id, message.model_id),
    };
}

/// The pure estimate: no I/O, no price table. `only` limits the report to one provider.
/// Everything returned lives in `arena`; the readings' and messages' strings must outlive it.
pub fn estimateCore(
    arena: Allocator,
    readings: []const types.Reading,
    messages: []const PricedMessage,
    plans: Plans,
    now_ms: i64,
    only: ?[]const u8,
) !types.AllowanceReport {
    const pools = try series.buildPools(arena, readings, only);
    const out = try arena.alloc(types.AllowancePool, pools.len);
    for (pools, out) |pool, *slot| {
        slot.* = try buildPool(arena, .{ .readings = readings, .messages = messages, .plans = plans }, pool);
    }
    return .{
        .generated_at_ms = now_ms,
        .month = try review_time.localMonthKey(arena, now_ms),
        .month_label = try review_time.localMonthLabel(arena, now_ms),
        .pools = out,
    };
}

/// Estimates an `AllowanceReport` from stored closed-interval samples and month-to-date spend
/// buckets, without scanning raw message logs. `readings` provide the calibration `tracked`
/// spans and latest plan/account metadata.
pub fn estimateFromSamples(
    arena: Allocator,
    readings: []const types.Reading,
    stored: StoredState,
    plans: Plans,
    now_ms: i64,
    only: ?[]const u8,
) !types.AllowanceReport {
    const pools = try series.buildPools(arena, readings, only);
    const out = try arena.alloc(types.AllowancePool, pools.len);
    var total_samples: u32 = 0;
    for (pools, out) |pool, *slot| {
        slot.* = try buildPoolFromSamples(arena, plans, stored, pool, &total_samples);
    }
    const month = if (stored.month.len > 0) stored.month else try review_time.localMonthKey(arena, now_ms);
    return .{
        .generated_at_ms = now_ms,
        .month = month,
        .month_label = try review_time.localMonthLabel(arena, now_ms),
        .month_spend_usd = stored.month_spend_usd,
        .month_spend_text = try format.usdSpend(arena, stored.month_spend_usd),
        .sample_count = total_samples,
        .pools = out,
    };
}

fn findStoredSamples(stored: StoredState, key: series.PoolKey, window: types.Window) []const IntervalSample {
    const cred = key.credential_id orelse "";
    for (stored.pool_samples) |entry| {
        const entry_cred = entry.key.credential_id orelse "";
        if (entry.window == window and
            mem.eql(u8, entry.key.provider_id, key.provider_id) and
            mem.eql(u8, entry.key.pool, key.pool) and
            mem.eql(u8, entry_cred, cred))
        {
            return entry.samples;
        }
    }
    return &.{};
}

fn poolSpendUsd(stored: StoredState, key: series.PoolKey, accounts: usize) f64 {
    const pool_login = key.credential_id orelse "";
    var total: f64 = 0;
    for (stored.spend_buckets) |bucket| {
        if (!mem.eql(u8, bucket.provider_id, key.provider_id)) continue;
        // A general pool ("") sees every model pool of the provider; a named pool sees only itself.
        if (key.pool.len > 0 and !mem.eql(u8, bucket.pool, key.pool)) continue;
        if (pool_login.len > 0) {
            if (bucket.credential_id.len > 0) {
                if (!mem.eql(u8, bucket.credential_id, pool_login)) continue;
            } else if (accounts > 1) {
                // Unassigned message in a multi-login provider: counted in overall total only.
                continue;
            }
        }
        total += bucket.api_usd;
    }
    return total;
}

fn buildPoolFromSamples(
    arena: Allocator,
    plans: Plans,
    stored: StoredState,
    pool: series.Pool,
    total_samples: *u32,
) !types.AllowancePool {
    const key = pool.key;
    const login = if (pool.accounts > 1) key.credential_id else null;
    const base = try baseId(arena, key);
    const price = plans.lookup(.{ .provider_id = key.provider_id, .pool_base = base, .credential_id = key.credential_id, .plan = pool.plan });
    const calibration = calibrate.calibrate(pool.windows);
    const samples = if (calibration) |c| findStoredSamples(stored, key, c.observe) else &[_]IntervalSample{};
    const share = if (calibration) |c| c.share else 0;
    const stats = try models.buildStats(arena, try observe.collectSamples(arena, samples, share));
    if (try joint.fitSamples(arena, samples, share)) |fitted| models.applyJoint(stats, fitted);
    const residual = models.residualSamples(samples, share, stats);
    const cap_usd = if (models.blendedRate(stats)) |rate| 1 / rate else null;
    const cap_multiplier = capMultiplier(cap_usd, price);
    const spend = poolSpendUsd(stored, key, pool.accounts);
    total_samples.* += @intCast(samples.len);
    return .{
        .id = try poolId(arena, key, login),
        .label = try format.poolLabel(arena, key.provider_id, key.pool, pool.account, pool.plan),
        .plan_usd_month = if (price) |p| p.usd else null,
        .baseline_model = if (models.baseline(stats)) |b| b.model_id else null,
        .models = try modelRows(arena, stats, if (price) |p| p.usd else null),
        .unattributed_share = if (residual) |r| r.unattributed else 0,
        .unattributed_text = try format.unattributedText(arena, if (residual) |r| r.unattributed else 0),
        .cap_usd_month = cap_usd,
        .cap_multiplier = cap_multiplier,
        .cap_text = try format.poolCapText(arena, cap_usd, cap_multiplier),
        .spend_month_usd = spend,
        .spend_month_text = try format.usdSpend(arena, spend),
        .summary_text = try format.summaryText(arena, price, pool.plan, cap_multiplier, if (models.baseline(stats)) |b| b.model_id else null, calibration),
        .note = "",
    };
}

const Context = struct {
    readings: []const types.Reading,
    messages: []const PricedMessage,
    plans: Plans,
};

fn poolId(arena: Allocator, key: series.PoolKey, login: ?[]const u8) ![]u8 {
    const base = try baseId(arena, key);
    const id = login orelse return base;
    return arena.print("{s}:{s}", .{ base, id });
}

fn baseId(arena: Allocator, key: series.PoolKey) ![]u8 {
    if (key.pool.len == 0) return arena.dupe(u8, key.provider_id);
    return arena.print("{s}.{s}", .{ key.provider_id, key.pool });
}

fn buildPool(arena: Allocator, context: Context, pool: series.Pool) !types.AllowancePool {
    const key = pool.key;
    const accounts = pool.accounts;
    const login = if (accounts > 1) key.credential_id else null;
    const scope: route.Scope = .{
        .provider_id = key.provider_id,
        .pool = key.pool,
        .credential_id = key.credential_id,
        .accounts_in_provider = accounts,
    };
    const messages = try route.poolMessages(arena, scope, context.messages);
    const base = try baseId(arena, key);
    const price = context.plans.lookup(.{ .provider_id = key.provider_id, .pool_base = base, .credential_id = key.credential_id, .plan = pool.plan });
    const calibration = calibrate.calibrate(pool.windows);
    const intervals = if (calibration) |c| calibrate.intervalsOf(pool.windows, c.observe) else &[_]calibrate.Interval{};
    const share = if (calibration) |c| c.share else 0;
    const stats = try models.buildStats(arena, try observe.collect(arena, messages, intervals, share));
    if (try joint.fit(arena, messages, intervals, share)) |fitted| models.applyJoint(stats, fitted);
    const residual = try models.residual(arena, messages, intervals, share, stats);
    const cap_usd = if (models.blendedRate(stats)) |rate| 1 / rate else null;
    const cap_multiplier = capMultiplier(cap_usd, price);
    return .{
        .id = try poolId(arena, key, login),
        .label = try format.poolLabel(arena, key.provider_id, key.pool, pool.account, pool.plan),
        .plan_usd_month = if (price) |p| p.usd else null,
        .baseline_model = if (models.baseline(stats)) |b| b.model_id else null,
        .models = try modelRows(arena, stats, if (price) |p| p.usd else null),
        .unattributed_share = if (residual) |r| r.unattributed else 0,
        .unattributed_text = try format.unattributedText(arena, if (residual) |r| r.unattributed else 0),
        .cap_usd_month = cap_usd,
        .cap_multiplier = cap_multiplier,
        .cap_text = try format.poolCapText(arena, cap_usd, cap_multiplier),
        .summary_text = try format.summaryText(arena, price, pool.plan, cap_multiplier, if (models.baseline(stats)) |b| b.model_id else null, calibration),
        .note = try format.poolNote(arena, .{
            .calibration = calibration,
            .price = price,
            .login = key.credential_id,
            .provider_id = key.provider_id,
            .plan = pool.plan,
            .unattributed = if (residual) |r| r.unattributed else null,
            .unassigned_messages = countUnassigned(messages),
            .unassigned_burn = if (residual) |r| r.unassigned else 0,
            .stats = stats,
        }),
    };
}

fn capMultiplier(cap_usd: ?f64, price: ?plans_mod.Price) ?f64 {
    const usd = cap_usd orelse return null;
    const plan = price orelse return null;
    if (plan.usd <= 0) return null;
    return usd / plan.usd;
}

fn countUnassigned(messages: []const route.PoolMessage) usize {
    var count: usize = 0;
    for (messages) |message| {
        if (!message.own) count += 1;
    }
    return count;
}

fn modelRows(arena: Allocator, stats: []const models.ModelStat, plan_usd: ?f64) ![]types.ModelMultiplier {
    const base_rate = if (models.baseline(stats)) |b| b.rate else null;
    const rows = try arena.alloc(types.ModelMultiplier, stats.len);
    for (stats, rows) |stat, *row| {
        row.* = .{
            .provider_id = stat.provider_id,
            .model_id = stat.model_id,
            .multiplier = multiplierOf(stat.rate, plan_usd),
            .cap_multiplier = capOf(multiplierOf(stat.rate, plan_usd)),
            .cap_usd_month = capOf(stat.rate),
            .range = format.rangeOf(stat),
            .clean_multiplier = multiplierOf(stat.clean_rate orelse if (stat.low == null) stat.rate else null, plan_usd),
            .relative = relativeTo(stat.rate, base_rate),
            .samples = stat.samples,
            .confidence = format.confidenceOf(stat),
            .api_usd = stat.api_usd,
            .value_text = try format.modelValue(arena, stat, plan_usd),
        };
    }
    return rows;
}

fn multiplierOf(rate: ?f64, plan_usd: ?f64) ?f64 {
    const value = rate orelse return null;
    const usd = plan_usd orelse return null;
    return usd * value;
}

/// The reciprocal of a positive value: a cap from a rate or a cap multiplier from a multiplier.
fn capOf(value: ?f64) ?f64 {
    const positive = value orelse return null;
    if (positive <= 0) return null;
    return 1 / positive;
}

fn relativeTo(rate: ?f64, base: ?f64) ?f64 {
    const value = rate orelse return null;
    const baseline = base orelse return null;
    if (baseline <= 0) return null;
    return value / baseline;
}
