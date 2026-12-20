//! Per-model statistics over a pool's observations: weighted median rate, baseline, relative
//! rates, price-change detection and the burn no model explains.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const joint = @import("allowance_joint.zig");
const observe = @import("allowance_observe.zig");
const route = @import("allowance_route.zig");

const Observation = observe.Observation;

const recent_count = 3;
const prior_count = 12;
const change_ratio = 1.25;

/// A recent run of observations whose rate left the earlier range.
pub const Change = struct {
    up: bool,
    /// Plan-month fraction per API dollar before and after.
    from: f64,
    to: f64,
};

pub const ModelStat = struct {
    provider_id: []const u8,
    model_id: []const u8,
    samples: u32 = 0,
    /// Weighted median plan-month fraction burned per API dollar; null before any sample.
    rate: ?f64 = null,
    /// Interquartile range of the samples' rates over their median: how well they agree.
    spread: f64 = 0,
    api_usd: f64 = 0,
    change: ?Change = null,
    /// 16th and 84th percentile of `rate` when it comes from the joint fit.
    low: ?f64 = null,
    high: ?f64 = null,
    /// The clean-interval median, kept beside the joint `rate` as a cross-check.
    clean_rate: ?f64 = null,
};

const Weighted = struct { value: f64, weight: f64 };

fn byValue(_: void, a: Weighted, b: Weighted) bool {
    return a.value < b.value;
}

/// Median where each value counts `weight` times; plain median when all weights are zero.
pub fn weightedMedian(arena: Allocator, values: []const f64, weights: []const f64) !?f64 {
    if (values.len == 0) return null;
    const pairs = try arena.alloc(Weighted, values.len);
    var total: f64 = 0;
    for (values, weights, pairs) |value, weight, *pair| {
        pair.* = .{ .value = value, .weight = weight };
        total += weight;
    }
    mem.sort(Weighted, pairs, {}, byValue);
    if (total <= 0) return plainMedian(pairs);
    var cumulative: f64 = 0;
    for (pairs) |pair| {
        cumulative += pair.weight;
        if (cumulative >= total / 2) return pair.value;
    }
    return pairs[pairs.len - 1].value;
}

fn plainMedian(sorted: []const Weighted) f64 {
    const middle = sorted.len / 2;
    if (sorted.len % 2 == 1) return sorted[middle].value;
    return (sorted[middle - 1].value + sorted[middle].value) / 2;
}

fn sameModel(a: Observation, b: Observation) bool {
    return mem.eql(u8, a.provider_id, b.provider_id) and mem.eql(u8, a.model_id, b.model_id);
}

fn observationOrder(_: void, a: Observation, b: Observation) bool {
    const by_provider = mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider == .lt;
    const by_model = mem.order(u8, a.model_id, b.model_id);
    if (by_model != .eq) return by_model == .lt;
    return a.at_ms < b.at_ms;
}

/// The change flag over one model's rates in time order: the last few against the dozen
/// before them.
pub fn detectChange(arena: Allocator, rates: []const f64) !?Change {
    if (rates.len < recent_count + 3) return null;
    const recent = rates[rates.len - recent_count ..];
    const prior_end = rates.len - recent_count;
    const prior = rates[prior_end -| prior_count..prior_end];
    if (prior.len < 3) return null;
    const from = try weightedMedian(arena, prior, try ones(arena, prior.len)) orelse return null;
    const to = try weightedMedian(arena, recent, try ones(arena, recent.len)) orelse return null;
    if (from <= 0) return null;
    const ratio = to / from;
    if (ratio > change_ratio) return .{ .up = true, .from = from, .to = to };
    if (ratio < 1.0 / change_ratio) return .{ .up = false, .from = from, .to = to };
    return null;
}

fn ones(arena: Allocator, count: usize) ![]f64 {
    const weights = try arena.alloc(f64, count);
    @memset(weights, 1);
    return weights;
}

fn relativeSpread(arena: Allocator, values: []const f64) !f64 {
    if (values.len < 2) return 0;
    const sorted = try arena.dupe(f64, values);
    mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const last = sorted.len - 1;
    const median = (sorted[last / 2] + sorted[(last + 1) / 2]) / 2;
    if (median <= 0) return 0;
    return (sorted[last * 3 / 4] - sorted[last / 4]) / median;
}

fn statOf(arena: Allocator, run: []const Observation) !ModelStat {
    const values = try arena.alloc(f64, run.len);
    const weights = try arena.alloc(f64, run.len);
    var observed_usd: f64 = 0;
    for (run, values, weights) |observation, *value, *weight| {
        value.* = observation.rate;
        weight.* = observation.api_usd;
        observed_usd += observation.api_usd;
    }
    return .{
        .provider_id = run[0].provider_id,
        .model_id = run[0].model_id,
        .samples = @intCast(run.len),
        .rate = try weightedMedian(arena, values, weights),
        .spread = try relativeSpread(arena, values),
        .api_usd = observed_usd,
        .change = try detectChange(arena, values),
    };
}

/// One stat per model that has observations or API-priced usage, cheapest rate first.
pub fn buildStats(arena: Allocator, collected: observe.Collected) ![]ModelStat {
    const sorted = try arena.dupe(Observation, collected.observations);
    mem.sort(Observation, sorted, {}, observationOrder);
    var stats: std.ArrayList(ModelStat) = .empty;
    var start: usize = 0;
    while (start < sorted.len) {
        var end = start + 1;
        while (end < sorted.len and sameModel(sorted[start], sorted[end])) end += 1;
        try stats.append(arena, try statOf(arena, sorted[start..end]));
        start = end;
    }
    try applyTotals(arena, &stats, collected.totals);
    mem.sort(ModelStat, stats.items, {}, cheaperFirst);
    return stats.items;
}

/// Replaces each fitted model's rate with the joint fit's, which also counts mixed intervals:
/// samples become the intervals the model had spend in, spread its relative uncertainty. The
/// clean-interval median stays in `clean_rate`.
pub fn applyJoint(stats: []ModelStat, fitted: joint.Fit) void {
    for (fitted.models) |model| {
        const stat = find(stats, model.provider_id, model.model_id) orelse continue;
        stat.clean_rate = stat.rate;
        stat.rate = model.rate;
        stat.low = model.low;
        stat.high = model.high;
        stat.samples = model.samples;
        stat.spread = if (model.rate > 0) (model.high - model.low) / (2 * model.rate) else 0;
    }
    mem.sort(ModelStat, stats, {}, cheaperFirst);
}

/// Totals cover every interval the pool was observed on, so they replace the observed sums;
/// a model that only has priced usage still gets a row, without samples.
fn applyTotals(arena: Allocator, stats: *std.ArrayList(ModelStat), totals: []const observe.ModelTotal) !void {
    for (totals) |total| {
        if (find(stats.items, total.provider_id, total.model_id)) |stat| {
            if (total.api_usd > 0) stat.api_usd = total.api_usd;
        } else if (total.api_usd > 0) {
            try stats.append(arena, .{
                .provider_id = total.provider_id,
                .model_id = total.model_id,
                .api_usd = total.api_usd,
            });
        }
    }
}

pub fn find(stats: []ModelStat, provider_id: []const u8, model_id: []const u8) ?*ModelStat {
    for (stats) |*stat| {
        if (mem.eql(u8, stat.provider_id, provider_id) and mem.eql(u8, stat.model_id, model_id)) return stat;
    }
    return null;
}

fn cheaperFirst(_: void, a: ModelStat, b: ModelStat) bool {
    const a_rate = a.rate orelse std.math.inf(f64);
    const b_rate = b.rate orelse std.math.inf(f64);
    if (a_rate != b_rate) return a_rate < b_rate;
    if (a.samples != b.samples) return a.samples > b.samples;
    return a.api_usd > b.api_usd;
}

/// The model with the most samples (ties: most API dollars); relative rates divide by it.
pub fn baseline(stats: []const ModelStat) ?ModelStat {
    var best: ?ModelStat = null;
    for (stats) |stat| {
        if (stat.rate == null) continue;
        const better = best == null or stat.samples > best.?.samples or
            (stat.samples == best.?.samples and stat.api_usd > best.?.api_usd);
        if (better) best = stat;
    }
    return best;
}

/// The pool's blended plan-month fraction burned per API dollar: every rated model's rate
/// weighted by its API spend. Null when no rated model has spend.
pub fn blendedRate(stats: []const ModelStat) ?f64 {
    var burned: f64 = 0;
    var spent: f64 = 0;
    for (stats) |stat| {
        const rate = stat.rate orelse continue;
        burned += rate * stat.api_usd;
        spent += stat.api_usd;
    }
    if (spent <= 0 or burned <= 0) return null;
    return burned / spent;
}

/// How much of the burn the models leave unexplained.
pub const Residual = struct {
    /// Share (0..1) of the burn the models' median rates do not explain, counting every interval
    /// holding a message of unknown login as unexplained.
    unattributed: f64,
    /// Share of the burn that fell in such intervals.
    unassigned: f64,
};

/// The residual over `intervals`. A model without a rate of its own is explained at the
/// baseline's; with no baseline nothing is explained.
pub fn residual(
    arena: Allocator,
    messages: []const route.PoolMessage,
    intervals: []const calibrate.Interval,
    plan_share: f64,
    stats: []const ModelStat,
) !?Residual {
    const samples = try arena.alloc(observe.IntervalSample, intervals.len);
    var tally: observe.Tally = .{};
    for (intervals, samples) |interval, *slot| {
        try observe.tallyInterval(arena, &tally, messages, interval);
        slot.* = .{
            .interval = interval,
            .models = try arena.dupe(observe.ModelTotal, tally.models.items),
            .foreign_api_usd = tally.foreign_api_usd,
            .foreign_tokens = tally.foreign_tokens,
            .foreign_count = tally.foreign_count,
        };
    }
    return residualSamples(samples, plan_share, stats);
}

/// Same as `residual`, over pre-aggregated `IntervalSample`s loaded from storage.
pub fn residualSamples(
    samples: []const observe.IntervalSample,
    plan_share: f64,
    stats: []const ModelStat,
) ?Residual {
    const base_rate = if (baseline(stats)) |base| base.rate else null;
    var consumed: f64 = 0;
    var explained: f64 = 0;
    var blocked: f64 = 0;
    for (samples) |sample| {
        const burned = sample.interval.delta / 100.0 * plan_share;
        consumed += burned;
        if (sample.foreign_count > 0) {
            blocked += burned;
            continue;
        }
        for (sample.models) |model| {
            const rate = rateOf(stats, model) orelse base_rate orelse continue;
            explained += rate * model.api_usd;
        }
    }
    if (consumed <= 0) return null;
    return .{
        .unattributed = std.math.clamp(1 - explained / consumed, 0, 1),
        .unassigned = blocked / consumed,
    };
}

fn rateOf(stats: []const ModelStat, model: observe.ModelTotal) ?f64 {
    for (stats) |stat| {
        if (mem.eql(u8, stat.provider_id, model.provider_id) and mem.eql(u8, stat.model_id, model.model_id)) return stat.rate;
    }
    return null;
}

test "weighted median follows the weights" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const values = [_]f64{ 1, 2, 3 };
    try std.testing.expectEqual(@as(?f64, 3), try weightedMedian(arena.allocator(), &values, &[_]f64{ 1, 1, 5 }));
    try std.testing.expectEqual(@as(?f64, 2), try weightedMedian(arena.allocator(), &values, &[_]f64{ 0, 0, 0 }));
    try std.testing.expectEqual(@as(?f64, null), try weightedMedian(arena.allocator(), &.{}, &.{}));
}
