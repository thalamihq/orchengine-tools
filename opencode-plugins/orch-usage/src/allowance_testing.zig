//! Builders shared by the allowance tests. Not part of the program.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const allowance = @import("allowance.zig");
const plans_mod = @import("allowance_plans.zig");
const types = @import("types.zig");

pub const hour: i64 = 3_600_000;
pub const t0: i64 = 1_700_000_000_000;
/// The reset instant readings share unless a test says otherwise.
pub const reset_far: i64 = t0 + 30 * 24 * hour;

pub const Opts = struct {
    provider: []const u8 = "openai",
    row: ?[]const u8 = null,
    window: types.Window = .monthly,
    login: ?[]const u8 = null,
    pool: []const u8 = "",
    plan: []const u8 = "",
    account: []const u8 = "",
    resets: ?i64 = reset_far,
};

fn defaultRow(window: types.Window) []const u8 {
    return switch (window) {
        .five_hour => "openai.five_hour",
        .daily => "openai.daily",
        .weekly => "openai.weekly",
        .monthly => "openai.monthly",
        .other => "openai.other",
    };
}

pub fn reading(at: i64, percent: f64, opts: Opts) types.Reading {
    return .{
        .t_ms = at,
        .row_id = opts.row orelse defaultRow(opts.window),
        .provider_id = opts.provider,
        .credential_id = opts.login,
        .pool = opts.pool,
        .plan = opts.plan,
        .account = opts.account,
        .window = opts.window,
        .percent_remaining = percent,
        .resets_at_ms = opts.resets,
    };
}

/// One API-priced message of a million input tokens.
pub fn message(at: i64, provider: []const u8, model: []const u8, usd: ?f64) allowance.PricedMessage {
    return .{
        .message = .{
            .id = "m",
            .session_id = "s",
            .time_ms = at,
            .provider_id = provider,
            .model_id = model,
            .tokens = .{ .input = 1_000_000 },
        },
        .api_usd = usd,
    };
}

pub fn asFree(priced: allowance.PricedMessage) allowance.PricedMessage {
    var copy = priced;
    copy.free = true;
    return copy;
}

pub fn withLogin(priced: allowance.PricedMessage, login: ?[]const u8) allowance.PricedMessage {
    var copy = priced;
    copy.message.credential_id = login;
    return copy;
}

pub const default_plans = "{}";

pub fn run(
    arena: Allocator,
    readings: []const types.Reading,
    messages: []const allowance.PricedMessage,
    plans_json: []const u8,
) !types.AllowanceReport {
    return runOnly(arena, readings, messages, plans_json, null);
}

pub fn runOnly(
    arena: Allocator,
    readings: []const types.Reading,
    messages: []const allowance.PricedMessage,
    plans_json: []const u8,
    only: ?[]const u8,
) !types.AllowanceReport {
    const plans = try plans_mod.parse(arena, plans_json);
    return allowance.estimateCore(arena, readings, messages, plans, t0 + 100 * hour, only);
}

pub fn modelNamed(pool: types.AllowancePool, model_id: []const u8) ?types.ModelMultiplier {
    for (pool.models) |model| {
        if (mem.eql(u8, model.model_id, model_id)) return model;
    }
    return null;
}

pub fn poolNamed(report: types.AllowanceReport, id: []const u8) ?types.AllowancePool {
    for (report.pools) |pool| {
        if (mem.eql(u8, pool.id, id)) return pool;
    }
    return null;
}

pub fn totalSamples(pool: types.AllowancePool) u32 {
    var total: u32 = 0;
    for (pool.models) |model| total += model.samples;
    return total;
}
