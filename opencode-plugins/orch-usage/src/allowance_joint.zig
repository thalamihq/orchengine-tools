//! Joint multiplier estimate: one weighted, ridge-regularised, non-negative least-squares fit
//! over every interval of a pool, so intervals that mix models still count. Burn from other
//! clients only ever adds to an interval, so the fit is iteratively reweighted toward the
//! median (L1) rather than the mean: such intervals stay unexplained instead of inflating
//! every model's rate.
//!
//! Each interval says `burned ≈ Σ_model rate_model × api_usd_model`. Rows are weighted by how
//! well the burn is known (whole-percent providers ±0.5 pt per reading, decimal ones far
//! tighter). A ridge term pulls every model's rate toward the pool's blended rate, so a model
//! with little spend stays near the blend instead of swinging; rates stay non-negative. The
//! spread comes from refitting bootstrap resamples of the intervals.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const observe = @import("allowance_observe.zig");
const route = @import("allowance_route.zig");

/// Most models fitted per pool. The rest share one pooled "other" column: they stay in the fit,
/// so their burn is explained by a rate of their own rather than loaded onto the fitted models
/// (leaving them out of the inputs while their burn stayed in the target biased every rate
/// upward; dropping the intervals they appear in would instead discard data and favour
/// intervals without small models). They get no result row and keep the blended rate through
/// the fallback.
pub const max_models = 12;
const bootstrap_runs = 40;
const ridge_strength = 0.005;
const sweeps = 400;
const robust_passes = 8;
const bootstrap_passes = 2;
/// Relative residual below which an interval counts as fitted exactly (bounds IRLS weights).
const residual_floor = 0.02;
const settled = 1e-10;

/// Standard error of one whole-percent reading and of one decimal reading, in percent points.
const coarse_sigma_pt = 0.5;
const fine_sigma_pt = 0.05;

pub const ModelFit = struct {
    provider_id: []const u8,
    model_id: []const u8,
    /// Plan-month fraction burned per API dollar.
    rate: f64,
    /// 16th and 84th percentile of the rate over bootstrap resamples.
    low: f64,
    high: f64,
    /// Intervals in which the model had priced spend.
    samples: u32,
};

pub const Fit = struct {
    /// The pool's blended plan-month fraction per API dollar (the fit without per-model terms).
    blended: f64,
    models: []const ModelFit,
};

const Row = struct {
    /// Design row: API dollars per fitted model, over the interval's burn uncertainty.
    x: []f64,
    /// Burn (plan-month fraction) over the same uncertainty.
    y: f64,
    /// Total API dollars over the uncertainty, for the blended fit.
    total: f64,
};

const Key = struct { provider_id: []const u8, model_id: []const u8 };

/// Burn uncertainty of an interval in plan-month fraction: two readings' errors add.
fn sigmaOf(interval: calibrate.Interval, share: f64) f64 {
    const reading_pt: f64 = if (interval.precise) fine_sigma_pt else coarse_sigma_pt;
    return reading_pt * std.math.sqrt2 / 100.0 * share;
}

/// An interval joins the fit when it burned, every own model is priced and no message of
/// unknown login could have caused the burn.
fn usableSample(sample: observe.IntervalSample) bool {
    if (sample.foreign_count > 0 or sample.interval.delta <= 0) return false;
    for (sample.models) |model| {
        if (!model.priced) return false;
    }
    return true;
}

/// The fitted models, and whether more models spent than fit (their spend is pooled).
const Picked = struct { keys: []Key, overflow: bool };

/// Models with priced spend inside usable intervals, biggest spenders first (at most `max_models`).
/// The rest are not dropped: `overflow` tells the fit to give them one shared "other" column.
fn pickModels(arena: Allocator, samples: []const observe.IntervalSample) !Picked {
    var totals: std.ArrayList(observe.ModelTotal) = .empty;
    for (samples) |sample| {
        if (!usableSample(sample)) continue;
        for (sample.models) |model| try observe.addTotal(arena, &totals, model);
    }
    mem.sort(observe.ModelTotal, totals.items, {}, bySpend);
    var keys: std.ArrayList(Key) = .empty;
    var overflow = false;
    for (totals.items) |total| {
        if (total.api_usd <= 0) continue;
        if (keys.items.len == max_models) {
            overflow = true;
            continue;
        }
        try keys.append(arena, .{ .provider_id = total.provider_id, .model_id = total.model_id });
    }
    return .{ .keys = keys.items, .overflow = overflow };
}

fn bySpend(_: void, a: observe.ModelTotal, b: observe.ModelTotal) bool {
    return a.api_usd > b.api_usd;
}

/// The design column of a model: its own, or (when `overflow`) the shared "other" column after them.
fn columnOf(keys: []const Key, overflow: bool, model: observe.ModelTotal) ?usize {
    for (keys, 0..) |key, column| {
        if (mem.eql(u8, key.provider_id, model.provider_id) and mem.eql(u8, key.model_id, model.model_id)) return column;
    }
    return if (overflow) keys.len else null;
}

/// One row per interval that has priced own spend, burn and no message of unknown login. A model
/// beyond `max_models` adds its spend to the "other" column, so the burn it caused is explained
/// there instead of being charged to the fitted models.
fn buildRows(arena: Allocator, samples: []const observe.IntervalSample, share: f64, picked: Picked) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    const size = picked.keys.len + @intFromBool(picked.overflow);
    for (samples) |sample| {
        if (!usableSample(sample)) continue;
        const sigma = sigmaOf(sample.interval, share);
        const x = try arena.alloc(f64, size);
        @memset(x, 0);
        var total: f64 = 0;
        for (sample.models) |model| {
            const column = columnOf(picked.keys, picked.overflow, model) orelse continue;
            x[column] += model.api_usd / sigma;
            total += model.api_usd / sigma;
        }
        if (total <= 0) continue;
        try rows.append(arena, .{ .x = x, .y = sample.interval.delta / 100.0 * share / sigma, .total = total });
    }
    return rows.items;
}

/// The one-parameter fit: plan-month fraction per API dollar over all rows.
fn blendedRate(rows: []const Row) ?f64 {
    var cross: f64 = 0;
    var square: f64 = 0;
    for (rows) |row| {
        cross += row.total * row.y;
        square += row.total * row.total;
    }
    if (square <= 0 or cross <= 0) return null;
    return cross / square;
}

/// Normal equations of the fit with design columns scaled by the blended rate, so the unknowns
/// (rate over blended rate) are near 1.
const Normal = struct {
    gram: []f64,
    moment: []f64,
    size: usize,

    fn init(arena: Allocator, size: usize) !Normal {
        const gram = try arena.alloc(f64, size * size);
        const moment = try arena.alloc(f64, size);
        return .{ .gram = gram, .moment = moment, .size = size };
    }

    fn reset(self: *Normal) void {
        @memset(self.gram, 0);
        @memset(self.moment, 0);
    }

    fn add(self: *Normal, row: Row, blended: f64, weight: f64) void {
        for (0..self.size) |i| {
            const left = row.x[i] * blended * weight;
            if (left == 0) continue;
            self.moment[i] += left * row.y;
            for (0..self.size) |j| self.gram[i * self.size + j] += left * row.x[j] * blended;
        }
    }

    /// Projected Gauss-Seidel on `(G + λI) s = h + λ·1`, `s ≥ 0`.
    fn solve(self: Normal, scale: []f64) void {
        var diagonal: f64 = 0;
        for (0..self.size) |i| diagonal += self.gram[i * self.size + i];
        const lambda = ridge_strength * diagonal / @as(f64, @floatFromInt(self.size));
        @memset(scale, 1);
        for (0..sweeps) |_| {
            var change: f64 = 0;
            for (0..self.size) |i| change = @max(change, self.update(scale, i, lambda));
            if (change < settled) return;
        }
    }

    fn update(self: Normal, scale: []f64, i: usize, lambda: f64) f64 {
        var rest = self.moment[i] + lambda;
        for (0..self.size) |j| {
            if (j != i) rest -= self.gram[i * self.size + j] * scale[j];
        }
        const next = @max(0, rest / (self.gram[i * self.size + i] + lambda));
        const moved = @abs(next - scale[i]);
        scale[i] = next;
        return moved;
    }
};

/// Everything one fit needs: rows, how often each was drawn, and the robust weights.
const Problem = struct {
    rows: []const Row,
    /// Bootstrap multiplicity of each row (all 1 for the main fit).
    draws: []f64,
    /// Median-seeking weight of each row, refreshed every pass.
    robust: []f64,
    blended: f64,
    normal: Normal,
    scale: []f64,

    fn init(arena: Allocator, rows: []const Row, blended: f64, size: usize) !Problem {
        const draws = try arena.alloc(f64, rows.len);
        const robust = try arena.alloc(f64, rows.len);
        @memset(draws, 1);
        @memset(robust, 1);
        return .{
            .rows = rows,
            .draws = draws,
            .robust = robust,
            .blended = blended,
            .normal = try Normal.init(arena, size),
            .scale = try arena.alloc(f64, size),
        };
    }

    fn solveOnce(self: *Problem) void {
        self.normal.reset();
        for (self.rows, self.draws, self.robust) |row, draw, weight| {
            if (draw > 0) self.normal.add(row, self.blended, draw * weight);
        }
        self.normal.solve(self.scale);
    }

    fn reweigh(self: *Problem) void {
        for (self.rows, self.robust) |row, *weight| {
            var predicted: f64 = 0;
            for (row.x, self.scale) |x, s| predicted += x * self.blended * s;
            weight.* = 1 / @max(@abs(row.y - predicted), residual_floor * row.y);
        }
    }

    fn run(self: *Problem, passes: usize) void {
        for (0..passes) |_| {
            self.solveOnce();
            self.reweigh();
        }
        self.solveOnce();
    }
};

fn samplesOf(rows: []const Row, column: usize) u32 {
    var count: u32 = 0;
    for (rows) |row| count += @intFromBool(row.x[column] > 0);
    return count;
}

/// Rate percentile `at` (0..1) of a sorted column of bootstrap rates.
fn percentile(sorted: []const f64, at: f64) f64 {
    const position = at * @as(f64, @floatFromInt(sorted.len - 1));
    return sorted[@intFromFloat(@round(position))];
}

/// Refits `bootstrap_runs` resamples from the main fit's weights; returns per-model rate draws
/// (model-major, each model's draws sorted).
fn bootstrap(arena: Allocator, problem: *Problem) ![]f64 {
    var prng = std.Random.DefaultPrng.init(0x5eed_f17);
    const random = prng.random();
    const size = problem.scale.len;
    const rows = problem.rows.len;
    const fitted_weights = try arena.dupe(f64, problem.robust);
    const samples = try arena.alloc(f64, size * bootstrap_runs);
    for (0..bootstrap_runs) |run| {
        @memset(problem.draws, 0);
        for (0..rows) |_| problem.draws[random.uintLessThan(usize, rows)] += 1;
        @memcpy(problem.robust, fitted_weights);
        problem.run(bootstrap_passes);
        for (0..size) |column| samples[column * bootstrap_runs + run] = problem.scale[column] * problem.blended;
    }
    for (0..size) |column| mem.sort(f64, samples[column * bootstrap_runs ..][0..bootstrap_runs], {}, std.sort.asc(f64));
    return samples;
}

/// The joint fit over `intervals`, or null when no interval offers priced spend and burn.
/// `share` is the plan-month fraction 100% of the observed window is worth.
pub fn fit(arena: Allocator, messages: []const route.PoolMessage, intervals: []const calibrate.Interval, share: f64) !?Fit {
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
    return fitSamples(arena, samples, share);
}

/// Same as `fit`, over pre-aggregated `IntervalSample`s loaded from storage.
pub fn fitSamples(arena: Allocator, samples: []const observe.IntervalSample, share: f64) !?Fit {
    const picked = try pickModels(arena, samples);
    const keys = picked.keys;
    if (keys.len == 0) return null;
    const rows = try buildRows(arena, samples, share, picked);
    const blended = blendedRate(rows) orelse return null;
    var problem = try Problem.init(arena, rows, blended, keys.len + @intFromBool(picked.overflow));
    problem.run(robust_passes);
    const rates = try arena.dupe(f64, problem.scale);
    const spread = try bootstrap(arena, &problem);
    const out = try arena.alloc(ModelFit, keys.len);
    for (keys, out, 0..) |key, *slot, column| {
        const draws = spread[column * bootstrap_runs ..][0..bootstrap_runs];
        slot.* = .{
            .provider_id = key.provider_id,
            .model_id = key.model_id,
            .rate = rates[column] * blended,
            .low = percentile(draws, 0.16),
            .high = percentile(draws, 0.84),
            .samples = samplesOf(rows, column),
        };
    }
    return .{ .blended = blended, .models = out };
}

// --- tests -----------------------------------------------------------------

const hour_ms: i64 = 3_600_000;

/// One interval of an hour whose messages are `spend` dollars of model-a and model-b, burning
/// exactly `rate_a * a + rate_b * b` of the plan month (reported as percent of a 1.0 share).
const Synthetic = struct {
    messages: std.ArrayList(route.PoolMessage) = .empty,
    intervals: std.ArrayList(calibrate.Interval) = .empty,

    fn add(self: *Synthetic, arena: Allocator, index: i64, a: f64, b: f64, rates: [2]f64, precise: bool) !void {
        const from = index * hour_ms;
        const burned = rates[0] * a + rates[1] * b;
        try self.intervals.append(arena, .{ .from_ms = from, .to_ms = from + hour_ms, .delta = burned * 100, .precise = precise });
        if (a > 0) try self.messages.append(arena, message(from + 1000, "model-a", a));
        if (b > 0) try self.messages.append(arena, message(from + 2000, "model-b", b));
    }
};

fn message(at: i64, model: []const u8, usd: f64) route.PoolMessage {
    return .{ .time_ms = at, .provider_id = "p", .model_id = model, .api_usd = usd, .tokens = 5000, .own = true };
}

fn rateOfModel(result: Fit, model: []const u8) ModelFit {
    for (result.models) |entry| {
        if (mem.eql(u8, entry.model_id, model)) return entry;
    }
    unreachable;
}

test "joint fit recovers each model's rate when no interval is clean" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: Synthetic = .{};
    // Every interval mixes both models, in different proportions; truth is 0.01 and 0.03.
    const mixes = [_][2]f64{ .{ 4, 1 }, .{ 1, 3 }, .{ 2, 2 }, .{ 5, 1 }, .{ 1, 5 }, .{ 3, 3 }, .{ 6, 2 }, .{ 2, 6 } };
    for (mixes, 0..) |mix, index| try data.add(arena, @intCast(index), mix[0], mix[1], .{ 0.01, 0.03 }, true);
    const result = (try fit(arena, data.messages.items, data.intervals.items, 1.0)).?;
    try std.testing.expectApproxEqRel(0.01, rateOfModel(result, "model-a").rate, 0.05);
    try std.testing.expectApproxEqRel(0.03, rateOfModel(result, "model-b").rate, 0.05);
    try std.testing.expectEqual(@as(u32, 8), rateOfModel(result, "model-a").samples);
}

test "on clean intervals the joint fit matches the plain per-interval rate" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: Synthetic = .{};
    for (0..6) |index| try data.add(arena, @intCast(index), 2 + @as(f64, @floatFromInt(index)), 0, .{ 0.02, 0 }, true);
    for (6..12) |index| try data.add(arena, @intCast(index), 0, 1 + @as(f64, @floatFromInt(index)) / 2, .{ 0, 0.05 }, true);
    const result = (try fit(arena, data.messages.items, data.intervals.items, 1.0)).?;
    try std.testing.expectApproxEqRel(0.02, rateOfModel(result, "model-a").rate, 0.01);
    try std.testing.expectApproxEqRel(0.05, rateOfModel(result, "model-b").rate, 0.01);
}

test "an interval with burn from other clients does not inflate the rates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: Synthetic = .{};
    for (0..9) |index| try data.add(arena, @intCast(index), 2, 0, .{ 0.01, 0 }, true);
    // The same spend burns four times as much once: other clients used the quota.
    try data.add(arena, 9, 2, 0, .{ 0.04, 0 }, true);
    const result = (try fit(arena, data.messages.items, data.intervals.items, 1.0)).?;
    try std.testing.expectApproxEqRel(0.01, rateOfModel(result, "model-a").rate, 0.05);
}

test "rates never go negative and a lone spend stays near the blend" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: Synthetic = .{};
    for (0..8) |index| try data.add(arena, @intCast(index), 3, 0.1, .{ 0.01, 0 }, true);
    const result = (try fit(arena, data.messages.items, data.intervals.items, 1.0)).?;
    for (result.models) |entry| try std.testing.expect(entry.rate >= 0 and entry.low >= 0 and entry.high >= entry.low);
    // model-b is barely used and never burns anything on its own: it cannot be negative or huge.
    try std.testing.expect(rateOfModel(result, "model-b").rate < 0.05);
}

test "whole-percent intervals are less certain than decimal ones" {
    const coarse: calibrate.Interval = .{ .from_ms = 0, .to_ms = 1, .delta = 1 };
    var fine = coarse;
    fine.precise = true;
    try std.testing.expectApproxEqRel(10.0, sigmaOf(coarse, 1.0) / sigmaOf(fine, 1.0), 1e-9);
    // Two readings of ±0.5 point each, over a plan month share of 0.5.
    try std.testing.expectApproxEqRel(0.5 * std.math.sqrt2 / 100.0 * 0.5, sigmaOf(coarse, 0.5), 1e-12);
}

test "noisy intervals widen the range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var exact: Synthetic = .{};
    var noisy: Synthetic = .{};
    for (0..12) |index| {
        const wobble: f64 = if (index % 2 == 0) 0.6 else 1.4;
        try exact.add(arena, @intCast(index), 2, 0, .{ 0.01, 0 }, true);
        try noisy.add(arena, @intCast(index), 2, 0, .{ 0.01 * wobble, 0 }, true);
    }
    const tight = rateOfModel((try fit(arena, exact.messages.items, exact.intervals.items, 1.0)).?, "model-a");
    const loose = rateOfModel((try fit(arena, noisy.messages.items, noisy.intervals.items, 1.0)).?, "model-a");
    try std.testing.expect(loose.high - loose.low > 5 * (tight.high - tight.low));
    try std.testing.expect(loose.low <= loose.rate and loose.rate <= loose.high);
}

test "models beyond the limit share an other column instead of biasing the fitted rates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(route.PoolMessage) = .empty;
    var intervals: std.ArrayList(calibrate.Interval) = .empty;
    var index: i64 = 0;

    // model-a burns 0.01 of the month per API dollar. Four intervals are clean, twelve add a
    // filler model (same rate) that outspends the two small models over the whole range.
    // Fourteen intervals add a small model that burns 0.02 per dollar: more of them than clean
    // ones, so burn left in the target without an input to explain it would win the fit.
    var filler_names: [max_models][]const u8 = undefined;
    for (&filler_names, 0..) |*name, number| name.* = try arena.print("filler-{d}", .{number});
    const small_names = [_][]const u8{ "small-0", "small-1" };
    for (0..4) |_| {
        try addInterval(arena, &messages, &intervals, index, &.{.{ "model-a", 10, 0.01 }});
        index += 1;
    }
    for (filler_names) |name| {
        try addInterval(arena, &messages, &intervals, index, &.{ .{ "model-a", 10, 0.01 }, .{ name, 40, 0.01 } });
        index += 1;
    }
    for (0..14) |number| {
        try addInterval(arena, &messages, &intervals, index, &.{ .{ "model-a", 10, 0.01 }, .{ small_names[number % 2], 5, 0.02 } });
        index += 1;
    }

    const result = (try fit(arena, messages.items, intervals.items, 1.0)).?;
    // Twelve fitted models, and the two small ones are not among them.
    try std.testing.expectEqual(@as(usize, max_models), result.models.len);
    for (result.models) |entry| try std.testing.expect(!mem.startsWith(u8, entry.model_id, "small-"));
    // Without the other column the burn of the small models is charged to model-a, which then
    // reads 0.0199, twice its true rate. The ridge keeps the pooled column near the blend, so
    // the fit is not exact (0.0154), but the bias is gone for the most part.
    try std.testing.expect(rateOfModel(result, "model-a").rate < 0.017);
}

/// One interval of an hour: each `{model, api_usd, rate}` spends that much and burns `rate × api_usd`.
fn addInterval(
    arena: Allocator,
    messages: *std.ArrayList(route.PoolMessage),
    intervals: *std.ArrayList(calibrate.Interval),
    index: i64,
    spend: []const struct { []const u8, f64, f64 },
) !void {
    const from = index * hour_ms;
    var burned: f64 = 0;
    for (spend, 0..) |entry, slot| {
        burned += entry[1] * entry[2];
        try messages.append(arena, message(from + 1000 * @as(i64, @intCast(slot + 1)), entry[0], entry[1]));
    }
    try intervals.append(arena, .{ .from_ms = from, .to_ms = from + hour_ms, .delta = burned * 100, .precise = true });
}

test "no spend or no burn gives no fit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const interval = [_]calibrate.Interval{.{ .from_ms = 0, .to_ms = hour_ms, .delta = 0 }};
    const spend = [_]route.PoolMessage{message(1000, "model-a", 2)};
    try std.testing.expect(try fit(arena, &spend, &interval, 1.0) == null);
    try std.testing.expect(try fit(arena, &.{}, &.{.{ .from_ms = 0, .to_ms = hour_ms, .delta = 5 }}, 1.0) == null);
}
