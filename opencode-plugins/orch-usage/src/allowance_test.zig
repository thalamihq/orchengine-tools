//! Ports of the TypeScript estimator checks (PR #145, `scripts/test-allowance.mjs`).
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const route = @import("allowance_route.zig");
const t = @import("allowance_testing.zig");
const text = @import("text.zig");
const types = @import("types.zig");

const hour = t.hour;
const t0 = t.t0;
const expectApprox = std.testing.expectApproxEqAbs;

fn arenaFor() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

const Burn = struct { readings: []types.Reading, messages: []route.PricedMessage };

/// Two models on one $20 monthly pool: A burns 1% per interval at $2 API (0.1x), B burns 2% at
/// $2 API (0.2x), then one mixed interval where both spend $1 (must not attribute).
fn twoModelPool(arena: Allocator) !Burn {
    var readings: std.ArrayList(types.Reading) = .empty;
    var messages: std.ArrayList(route.PricedMessage) = .empty;
    var percent: f64 = 100;
    for (0..11) |i| {
        const at = t0 + @as(i64, @intCast(i)) * hour;
        try readings.append(arena, t.reading(at, percent, .{}));
        const model = if (i < 5) "model-a" else "model-b";
        if (i < 10) try messages.append(arena, t.message(at + 60_000, "openai", model, 2));
        percent -= if (i < 5) 1 else 2;
    }
    try readings.append(arena, t.reading(t0 + 11 * hour, percent, .{}));
    try messages.append(arena, t.message(t0 + 10 * hour + 60_000, "openai", "model-a", 1));
    try messages.append(arena, t.message(t0 + 10 * hour + 120_000, "openai", "model-b", 1));
    return .{ .readings = readings.items, .messages = messages.items };
}

test "check 1: clean intervals give dollar multipliers 0.1 and 0.2, and the joint fit agrees" {
    var arena = arenaFor();
    defer arena.deinit();
    const burn = try twoModelPool(arena.allocator());
    const report = try t.run(arena.allocator(), burn.readings, burn.messages, t.default_plans);
    try std.testing.expectEqual(@as(usize, 1), report.pools.len);
    const pool = report.pools[0];
    // The clean-interval estimate is exact; the joint fit also sees the mixed last interval,
    // whose extra burn it spreads over both models, so it lands a little above.
    try expectApprox(0.1, t.modelNamed(pool, "model-a").?.clean_multiplier.?, 1e-9);
    try expectApprox(0.2, t.modelNamed(pool, "model-b").?.clean_multiplier.?, 1e-9);
    try expectApprox(0.1, t.modelNamed(pool, "model-a").?.multiplier.?, 0.005);
    try expectApprox(0.2, t.modelNamed(pool, "model-b").?.multiplier.?, 0.01);
    // Samples are the intervals the model had spend in: five clean ones and the mixed one.
    try std.testing.expectEqual(@as(u32, 6), t.modelNamed(pool, "model-a").?.samples);
    try std.testing.expectEqual(@as(u32, 6), t.modelNamed(pool, "model-b").?.samples);
    try std.testing.expectEqual(types.Confidence.medium, t.modelNamed(pool, "model-a").?.confidence);
}

test "check 2: the cheaper model sorts first and relatives use the baseline" {
    var arena = arenaFor();
    defer arena.deinit();
    const burn = try twoModelPool(arena.allocator());
    const report = try t.run(arena.allocator(), burn.readings, burn.messages, t.default_plans);
    const pool = report.pools[0];
    try std.testing.expectEqualStrings("model-a", pool.models[0].model_id);
    try expectApprox(2.0, t.modelNamed(pool, "model-b").?.relative.?, 0.15);
    try std.testing.expectEqualStrings("model-a", pool.baseline_model.?);
    try std.testing.expectEqualStrings("$20/mo · ≈6.7× list", pool.summary_text);
    try expectApprox(6.7, pool.cap_multiplier.?, 0.3);
    try expectApprox(pool.cap_multiplier.? * 20, pool.cap_usd_month.?, 1e-6);
    // The mixed last interval is the only burn the medians do not fully explain.
    try std.testing.expectEqualStrings("3% of burn unattributed", pool.unattributed_text);
}

test "check 3: the terminal text renders both models" {
    var arena = arenaFor();
    defer arena.deinit();
    const burn = try twoModelPool(arena.allocator());
    const report = try t.run(arena.allocator(), burn.readings, burn.messages, t.default_plans);
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try text.allowance(&aw.writer, report);
    const out = aw.writer.buffered();
    try std.testing.expect(mem.find(u8, out, "model-a") != null);
    // About 0.1 plan $ per API $ is a 10x cap multiplier on a $20 plan: about $200/mo of list price.
    try std.testing.expect(mem.find(u8, out, "× list ($") != null);
    try std.testing.expect(mem.find(u8, out, "/mo cap)") != null);
}

test "check 4: a reset epoch pairs only within itself" {
    var arena = arenaFor();
    defer arena.deinit();
    const first = t0 + 3 * hour / 2;
    const readings = [_]types.Reading{
        t.reading(t0, 50, .{ .resets = first }),
        t.reading(t0 + hour, 49, .{ .resets = first }),
        t.reading(t0 + 2 * hour, 100, .{ .resets = t.reset_far }),
        t.reading(t0 + 3 * hour, 99, .{ .resets = t.reset_far }),
    };
    const messages = [_]route.PricedMessage{
        t.message(t0 + 60_000, "openai", "model-a", 2),
        t.message(t0 + 2 * hour + 60_000, "openai", "model-a", 2),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 2), t.totalSamples(report.pools[0]));
    try std.testing.expectEqual(@as(u32, 2), report.pools[0].models[0].samples);
}

test "check 5: without a plan price the rate remains but no multiplier" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = [_]types.Reading{ t.reading(t0, 100, .{}), t.reading(t0 + hour, 99, .{}) };
    const messages = [_]route.PricedMessage{t.message(t0 + 60_000, "openai", "model-a", 2)};
    const report = try t.run(arena.allocator(), &readings, &messages, "{\"providers\":{\"openai\":0}}");
    const row = report.pools[0].models[0];
    try std.testing.expect(row.multiplier == null);
    try std.testing.expect(report.pools[0].plan_usd_month == null);
    try expectApprox(1.0, row.relative.?, 1e-9);
    try std.testing.expectEqualStrings("$200/mo list-price cap", row.value_text);
    try expectApprox(200, row.cap_usd_month.?, 1e-6);
    try std.testing.expect(row.cap_multiplier == null);
}

test "check 6: a weekly-only pool anchors nominally and says so" {
    var arena = arenaFor();
    defer arena.deinit();
    const drop = (12.0 / 52.0) * 100.0 * 0.189;
    const opts: t.Opts = .{ .provider = "google-agy", .row = "google-agy.gemini.weekly", .pool = "gemini", .window = .weekly };
    const readings = [_]types.Reading{ t.reading(t0, 100, opts), t.reading(t0 + hour, 100 - drop, opts) };
    const messages = [_]route.PricedMessage{t.message(t0 + 60_000, "antigravity", "gemini-4-hydrogen", 2)};
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    const pool = report.pools[0];
    try std.testing.expectEqualStrings("google-agy.gemini", pool.id);
    try std.testing.expect(mem.find(u8, pool.note, "No monthly window") != null);
    try expectApprox(0.1, pool.models[0].multiplier.?, 0.01);
}

test "check 7: pool mapping sends antigravity gemini to the gemini family" {
    const gemini = route.poolOfModel("antigravity", "gemini-4-hydrogen");
    try std.testing.expectEqualStrings("google-agy", gemini.provider_id);
    try std.testing.expectEqualStrings("gemini", gemini.pool);
    try std.testing.expectEqualStrings("claude_gpt", route.poolOfModel("antigravity", "claude-sonnet-5-5").pool);
}

test "check 8: a doubled recent multiplier is flagged as a price increase" {
    var arena = arenaFor();
    defer arena.deinit();
    var readings: std.ArrayList(types.Reading) = .empty;
    var messages: std.ArrayList(route.PricedMessage) = .empty;
    var percent: f64 = 100;
    for (0..10) |i| {
        const at = t0 + @as(i64, @intCast(i)) * hour;
        try readings.append(arena.allocator(), t.reading(at, percent, .{}));
        if (i < 9) try messages.append(arena.allocator(), t.message(at + 60_000, "openai", "model-a", 2));
        percent -= if (i < 6) 1 else 2;
    }
    const report = try t.run(arena.allocator(), readings.items, messages.items, t.default_plans);
    try std.testing.expect(mem.find(u8, report.pools[0].note, "model-a rose from 0.10 to 0.20 lately") != null);
}

test "check 9: unusable readings are skipped" {
    var arena = arenaFor();
    defer arena.deinit();
    var bad_window = t.reading(t0 + hour, 90, .{});
    bad_window.window = null;
    var other = t.reading(t0 + hour, 90, .{});
    other.window = .other;
    const readings = [_]types.Reading{
        t.reading(t0, 100, .{}),
        t.reading(t0 + hour, std.math.nan(f64), .{}),
        bad_window,
        other,
    };
    const report = try t.run(arena.allocator(), &readings, &.{}, t.default_plans);
    try std.testing.expectEqual(@as(usize, 1), report.pools.len);
    try std.testing.expectEqual(@as(usize, 0), report.pools[0].models.len);
    try std.testing.expectEqualStrings("No consumption observed yet.", report.pools[0].note);
}

test "check 10: two logins burning one span are priced separately" {
    var arena = arenaFor();
    defer arena.deinit();
    const a: t.Opts = .{ .login = "a" };
    const b: t.Opts = .{ .login = "b" };
    const readings = [_]types.Reading{
        t.reading(t0, 100, a),
        t.reading(t0 + hour, 99, a),
        t.reading(t0, 100, b),
        t.reading(t0 + hour, 99, b),
    };
    const messages = [_]route.PricedMessage{
        t.withLogin(t.message(t0 + 60_000, "openai", "model-a", 2), "a"),
        t.withLogin(t.message(t0 + 120_000, "openai", "model-a", 2), "b"),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    for (report.pools) |pool| try expectApprox(0.1, pool.models[0].multiplier.?, 1e-9);
}

test "check 11: staggered logins each keep their own segments" {
    var arena = arenaFor();
    defer arena.deinit();
    const a: t.Opts = .{ .login = "a" };
    const b: t.Opts = .{ .login = "b" };
    const readings = [_]types.Reading{
        t.reading(t0, 100, a),
        t.reading(t0 + 2 * hour, 98, a),
        t.reading(t0 + hour, 100, b),
        t.reading(t0 + 3 * hour, 98, b),
    };
    var messages: [3]route.PricedMessage = undefined;
    for (&messages, 0..) |*slot, i| {
        const login: []const u8 = if (i == 0) "a" else "b";
        slot.* = t.withLogin(t.message(t0 + @as(i64, @intCast(i)) * hour + 30 * 60_000, "openai", "model-a", 1), login);
    }
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(t.poolNamed(report, "openai:a").?));
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(t.poolNamed(report, "openai:b").?));
}

test "check 12: weekly and weekly_fable stay separate pools" {
    var arena = arenaFor();
    defer arena.deinit();
    const plain: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly", .window = .weekly };
    const fable: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly_fable", .pool = "weekly_fable", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, plain),
        t.reading(t0 + hour, 99, plain),
        t.reading(t0, 100, fable),
        t.reading(t0 + hour, 90, fable),
    };
    const messages = [_]route.PricedMessage{t.message(t0 + 60_000, "anthropic", "model-a", 2)};
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(t.poolNamed(report, "anthropic").?));
    try std.testing.expectEqual(@as(usize, 0), t.poolNamed(report, "anthropic.weekly_fable").?.models.len);
}

test "check 13: an unpriced token majority blocks attribution" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = [_]types.Reading{ t.reading(t0, 100, .{}), t.reading(t0 + hour, 99, .{}) };
    var small = t.message(t0 + 60_000, "openai", "model-a", 10);
    small.message.tokens.input = 100_000;
    const messages = [_]route.PricedMessage{ small, t.message(t0 + 120_000, "openai", "model-b", null) };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 0), t.totalSamples(report.pools[0]));
    try std.testing.expectEqualStrings("not enough data yet", t.modelNamed(report.pools[0], "model-a").?.value_text);
    try std.testing.expect(t.modelNamed(report.pools[0], "model-b") == null);
}

test "check 14: all three windows calibrate to one 0.1x on one observation window" {
    var arena = arenaFor();
    defer arena.deinit();
    const month: t.Opts = .{ .window = .monthly };
    const week: t.Opts = .{ .window = .weekly };
    const five: t.Opts = .{ .window = .five_hour };
    const readings = [_]types.Reading{
        t.reading(t0, 100, month),           t.reading(t0 + hour, 99, month),
        t.reading(t0 + 2 * hour, 98, month), t.reading(t0, 100, week),
        t.reading(t0 + hour, 96, week),      t.reading(t0 + 2 * hour, 92, week),
        t.reading(t0, 100, five),            t.reading(t0 + hour, 60, five),
        t.reading(t0 + 2 * hour, 20, five),
    };
    const messages = [_]route.PricedMessage{
        t.message(t0 + 60_000, "openai", "model-a", 2),
        t.message(t0 + hour + 60_000, "openai", "model-a", 2),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    // The TypeScript counted one burn per window (6); one observation window gives 2.
    try std.testing.expectEqual(@as(u32, 2), t.totalSamples(report.pools[0]));
    try expectApprox(0.1, report.pools[0].models[0].multiplier.?, 1e-9);
}

test "check 15: unexplained burn shows up as the unattributed share" {
    var arena = arenaFor();
    defer arena.deinit();
    var readings: std.ArrayList(types.Reading) = .empty;
    var messages: std.ArrayList(route.PricedMessage) = .empty;
    var percent: f64 = 100;
    for (0..7) |i| {
        const at = t0 + @as(i64, @intCast(i)) * hour;
        try readings.append(arena.allocator(), t.reading(at, percent, .{}));
        if (i < 6) try messages.append(arena.allocator(), t.message(at + 60_000, "openai", "model-a", 2));
        percent -= if (i < 5) 1 else 2;
    }
    const report = try t.run(arena.allocator(), readings.items, messages.items, t.default_plans);
    // The fit follows the median interval (1% per $2), so the last interval's extra point
    // stays unexplained: about a seventh of the burn.
    try expectApprox(1.0 / 7.0, report.pools[0].unattributed_share, 0.02);
}
