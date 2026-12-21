//! Clean-interval attribution: when one model accounts for nearly all of a pool's messages in
//! an interval, the interval's burn is that model's cost.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const route = @import("allowance_route.zig");

const Interval = calibrate.Interval;
const PoolMessage = route.PoolMessage;

/// The dominant model must hold this share of both priced dollars and tokens.
pub const clean_share: f64 = 0.9;
/// Smallest interval an observation may rest on (rounding ticks are not evidence).
pub const min_api_usd: f64 = 0.01;
pub const min_tokens: u64 = 1_000;

pub const ModelTotal = struct {
    provider_id: []const u8,
    model_id: []const u8,
    api_usd: f64 = 0,
    tokens: u64 = 0,
    priced: bool = false,
};

/// One clean interval: `rate` is the plan-month fraction burned per API dollar.
pub const Observation = struct {
    provider_id: []const u8,
    model_id: []const u8,
    at_ms: i64,
    rate: f64,
    api_usd: f64,
    tokens: u64,
};

/// What the messages of one interval add up to, per model.
pub const Tally = struct {
    models: std.ArrayList(ModelTotal) = .empty,
    /// Messages of unknown login: counted against dominance, never credited.
    foreign_api_usd: f64 = 0,
    foreign_tokens: u64 = 0,
    foreign_count: usize = 0,

    pub fn clear(self: *Tally) void {
        self.models.clearRetainingCapacity();
        self.foreign_api_usd = 0;
        self.foreign_tokens = 0;
        self.foreign_count = 0;
    }
};

pub fn addTo(arena: Allocator, list: *std.ArrayList(ModelTotal), message: PoolMessage) !void {
    for (list.items) |*total| {
        if (mem.eql(u8, total.provider_id, message.provider_id) and
            mem.eql(u8, total.model_id, message.model_id))
        {
            accumulate(total, message);
            return;
        }
    }
    var total: ModelTotal = .{ .provider_id = message.provider_id, .model_id = message.model_id };
    accumulate(&total, message);
    try list.append(arena, total);
}

fn accumulate(total: *ModelTotal, message: PoolMessage) void {
    total.tokens += message.tokens;
    if (message.api_usd) |usd| {
        total.api_usd += usd;
        total.priced = true;
    }
}

/// Fills `out` with the pool's messages in `[from_ms, to_ms)`.
pub fn tallyInterval(arena: Allocator, out: *Tally, messages: []const PoolMessage, interval: Interval) !void {
    out.clear();
    var index = route.firstAtOrAfter(messages, interval.from_ms);
    while (index < messages.len and messages[index].time_ms < interval.to_ms) : (index += 1) {
        const message = messages[index];
        if (message.own) {
            try addTo(arena, &out.models, message);
        } else {
            out.foreign_api_usd += message.api_usd orelse 0;
            out.foreign_tokens += message.tokens;
            out.foreign_count += 1;
        }
    }
}

fn beats(a: ModelTotal, b: ModelTotal) bool {
    return a.api_usd > b.api_usd or (a.api_usd == b.api_usd and a.tokens > b.tokens);
}

/// The model that dominates the tally, or null when the interval is mixed. It must dominate
/// both priced dollars and all tokens: an unpriced heavyweight breaks the claim.
pub fn dominant(tally: Tally) ?ModelTotal {
    var total_usd = tally.foreign_api_usd;
    var total_tokens = tally.foreign_tokens;
    var best: ?ModelTotal = null;
    for (tally.models.items) |model| {
        total_usd += model.api_usd;
        total_tokens += model.tokens;
        if (best == null or beats(model, best.?)) best = model;
    }
    const top = best orelse return null;
    if (total_usd <= 0 or total_tokens == 0) return null;
    const tokens: f64 = @floatFromInt(top.tokens);
    if (top.api_usd / total_usd < clean_share) return null;
    if (tokens / @as(f64, @floatFromInt(total_tokens)) < clean_share) return null;
    if (top.api_usd < min_api_usd or top.tokens < min_tokens) return null;
    return top;
}

/// One closed burn interval with its pre-aggregated message tally, stored in `history.sqlite`
/// so allowance fitting does not re-scan raw messages.
pub const IntervalSample = struct {
    interval: Interval,
    models: []const ModelTotal = &.{},
    foreign_api_usd: f64 = 0,
    foreign_tokens: u64 = 0,
    foreign_count: usize = 0,
};

/// Observations from every clean interval, and every model's totals over all intervals.
pub const Collected = struct {
    observations: []const Observation,
    totals: []const ModelTotal,
};

/// `share` is the plan-month fraction 100% of the observed window is worth.
pub fn collect(arena: Allocator, messages: []const PoolMessage, intervals: []const Interval, share: f64) !Collected {
    var observations: std.ArrayList(Observation) = .empty;
    var totals: std.ArrayList(ModelTotal) = .empty;
    var tally: Tally = .{};
    for (intervals) |interval| {
        try tallyInterval(arena, &tally, messages, interval);
        try recordSample(arena, &observations, &totals, interval, tally, share);
    }
    return .{ .observations = observations.items, .totals = totals.items };
}

/// Same as `collect`, over pre-aggregated `IntervalSample`s loaded from storage.
pub fn collectSamples(arena: Allocator, samples: []const IntervalSample, share: f64) !Collected {
    var observations: std.ArrayList(Observation) = .empty;
    var totals: std.ArrayList(ModelTotal) = .empty;
    for (samples) |sample| {
        var tally: Tally = .{
            .foreign_api_usd = sample.foreign_api_usd,
            .foreign_tokens = sample.foreign_tokens,
            .foreign_count = sample.foreign_count,
        };
        try tally.models.appendSlice(arena, sample.models);
        try recordSample(arena, &observations, &totals, sample.interval, tally, share);
    }
    return .{ .observations = observations.items, .totals = totals.items };
}

fn recordSample(
    arena: Allocator,
    observations: *std.ArrayList(Observation),
    totals: *std.ArrayList(ModelTotal),
    interval: Interval,
    tally: Tally,
    share: f64,
) !void {
    for (tally.models.items) |model| try mergeTotal(arena, totals, model);
    const top = dominant(tally) orelse return;
    const burned = interval.delta / 100.0 * share;
    try observations.append(arena, .{
        .provider_id = top.provider_id,
        .model_id = top.model_id,
        .at_ms = interval.to_ms,
        .rate = burned / top.api_usd,
        .api_usd = top.api_usd,
        .tokens = top.tokens,
    });
}

pub const addTotal = mergeTotal;

fn mergeTotal(arena: Allocator, list: *std.ArrayList(ModelTotal), model: ModelTotal) !void {
    for (list.items) |*total| {
        if (!mem.eql(u8, total.provider_id, model.provider_id)) continue;
        if (!mem.eql(u8, total.model_id, model.model_id)) continue;
        total.api_usd += model.api_usd;
        total.tokens += model.tokens;
        total.priced = total.priced or model.priced;
        return;
    }
    try list.append(arena, model);
}
