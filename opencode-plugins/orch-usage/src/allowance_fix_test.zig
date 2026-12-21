//! Tests for the fixes over the TypeScript estimator (see `DESIGN.md`, "Allowance model").
const std = @import("std");
const mem = std.mem;
const format = @import("allowance_format.zig");
const models = @import("allowance_models.zig");
const route = @import("allowance_route.zig");
const t = @import("allowance_testing.zig");
const types = @import("types.zig");

const hour = t.hour;
const t0 = t.t0;
const expectApprox = std.testing.expectApproxEqAbs;

fn arenaFor() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return mem.find(u8, haystack, needle) != null;
}

/// One hour, 1% burned on the default monthly row.
fn oneTick(login: ?[]const u8) [2]types.Reading {
    return .{ t.reading(t0, 100, .{ .login = login }), t.reading(t0 + hour, 99, .{ .login = login }) };
}

test "fix 1: free and Zen messages neither count nor block a clean interval" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = oneTick(null);
    var huge_free = t.asFree(t.message(t0 + 90_000, "openai", "big-free", 50));
    huge_free.message.tokens.input = 50_000_000;
    const messages = [_]route.PricedMessage{
        t.message(t0 + 60_000, "openai", "model-a", 2),
        huge_free,
        t.asFree(t.message(t0 + 120_000, "opencode", "zen-paid", 40)),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    const pool = report.pools[0];
    try std.testing.expectEqual(@as(usize, 1), pool.models.len);
    try expectApprox(0.1, pool.models[0].multiplier.?, 1e-9);
    try std.testing.expect(t.modelNamed(pool, "big-free") == null);
}

test "fix 2: logins with disjoint windows only see their own messages" {
    var arena = arenaFor();
    defer arena.deinit();
    const only_month: t.Opts = .{ .login = "a", .window = .monthly };
    const five: t.Opts = .{ .login = "b", .window = .five_hour };
    const week: t.Opts = .{ .login = "b", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, only_month), t.reading(t0 + hour, 99, only_month),
        t.reading(t0, 100, week),       t.reading(t0 + hour, 96, week),
        t.reading(t0, 100, five),       t.reading(t0 + hour, 60, five),
    };
    const messages = [_]route.PricedMessage{
        t.withLogin(t.message(t0 + 60_000, "openai", "model-a", 2), "a"),
        t.withLogin(t.message(t0 + 120_000, "openai", "model-b", 2), "b"),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    const a = t.poolNamed(report, "openai:a").?;
    const b = t.poolNamed(report, "openai:b").?;
    try std.testing.expectEqual(@as(usize, 1), a.models.len);
    try expectApprox(0.1, a.models[0].multiplier.?, 1e-9);
    try std.testing.expectEqual(@as(usize, 1), b.models.len);
    try std.testing.expectEqualStrings("model-b", b.models[0].model_id);
    // Weekly anchors nominally at 12/52 (a month is 52/12 weeks) of $20; the 5 h window moved 10x as much.
    try expectApprox(0.092, b.models[0].multiplier.?, 0.001);
}

test "fix 2: a message without a login id is unassigned when the provider has several logins" {
    var arena = arenaFor();
    defer arena.deinit();
    const a = oneTick("a");
    const b = [_]types.Reading{ t.reading(t0, 100, .{ .login = "b" }), t.reading(t0 + hour, 100, .{ .login = "b" }) };
    const readings = a ++ b;
    const messages = [_]route.PricedMessage{
        t.withLogin(t.message(t0 + 60_000, "openai", "model-a", 2), "a"),
        t.message(t0 + 120_000, "openai", "model-x", 2),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    const pool = t.poolNamed(report, "openai:a").?;
    try std.testing.expectEqual(@as(u32, 0), t.totalSamples(pool));
    try expectApprox(1.0, pool.unattributed_share, 1e-9);
    try std.testing.expect(contains(pool.note, "could not be attributed"));
    try std.testing.expectEqualStrings("100% of burn unattributed", pool.unattributed_text);
    try std.testing.expectEqualStrings("$20/mo", pool.summary_text);
    try std.testing.expect(t.modelNamed(pool, "model-x") == null);
}

test "fix 2: a message without a login id is attributed when the provider has one login" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = oneTick("a");
    const messages = [_]route.PricedMessage{t.message(t0 + 60_000, "openai", "model-a", 2)};
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqualStrings("openai", report.pools[0].id);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(report.pools[0]));
}

test "fix 3: a duplicate reading appended later does not shrink the interval" {
    var arena = arenaFor();
    defer arena.deinit();
    const jitter: t.Opts = .{ .resets = t.reset_far + 30_000 };
    const readings = [_]types.Reading{
        t.reading(t0, 100, .{}),
        t.reading(t0 + hour, 99, .{}),
        t.reading(t0 + 2 * hour, 99, jitter),
        t.reading(t0 + 3 * hour, 98, .{}),
    };
    // The message sits between the first 99 and its duplicate: it belongs to the 99 -> 98 burn.
    const messages = [_]route.PricedMessage{t.message(t0 + 90 * 60_000, "openai", "model-a", 1)};
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(report.pools[0]));
    try expectApprox(0.2, report.pools[0].models[0].multiplier.?, 1e-9);
}

test "fix 4: a pool without model routing sees the provider's whole message list" {
    var arena = arenaFor();
    defer arena.deinit();
    const opts: t.Opts = .{ .provider = "copilot", .row = "copilot.allowance", .pool = "allowance" };
    const readings = [_]types.Reading{ t.reading(t0, 100, opts), t.reading(t0 + hour, 99, opts) };
    const messages = [_]route.PricedMessage{t.message(t0 + 60_000, "github-copilot", "gpt-5", 2)};
    const report = try t.run(arena.allocator(), &readings, &messages, "{\"providers\":{\"copilot\":10}}");
    try std.testing.expectEqualStrings("copilot.allowance", report.pools[0].id);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(report.pools[0]));
    try expectApprox(0.05, report.pools[0].models[0].multiplier.?, 1e-9);
}

test "a Fable message burns the general weekly pool and the Fable-only pool" {
    var arena = arenaFor();
    defer arena.deinit();
    const general: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly", .window = .weekly };
    const fable: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly_fable", .pool = "weekly_fable", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, general),           t.reading(t0 + hour, 99, general),
        t.reading(t0 + 2 * hour, 98, general), t.reading(t0, 100, fable),
        t.reading(t0 + hour, 90, fable),
    };
    const messages = [_]route.PricedMessage{
        t.message(t0 + 60_000, "anthropic", "claude-fable-5-2", 2),
        t.message(t0 + hour + 60_000, "anthropic", "claude-sonnet-5-5", 2),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    const general_pool = t.poolNamed(report, "anthropic").?;
    const fable_pool = t.poolNamed(report, "anthropic.weekly_fable").?;
    try std.testing.expectEqual(@as(u32, 2), t.totalSamples(general_pool));
    try expectApprox(0.023, t.modelNamed(general_pool, "claude-fable-5-2").?.multiplier.?, 0.001);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(fable_pool));
    try expectApprox(0.23, fable_pool.models[0].multiplier.?, 0.001);
    try std.testing.expect(t.modelNamed(fable_pool, "claude-sonnet-5-5") == null);
}

test "fix 5: one observation window per pool, the shortest" {
    var arena = arenaFor();
    defer arena.deinit();
    const month: t.Opts = .{ .window = .monthly };
    const week: t.Opts = .{ .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, month),           t.reading(t0 + hour, 99, month),
        t.reading(t0 + 2 * hour, 98, month), t.reading(t0, 100, week),
        t.reading(t0 + hour, 96, week),      t.reading(t0 + 2 * hour, 92, week),
    };
    const messages = [_]route.PricedMessage{
        t.message(t0 + 60_000, "openai", "model-a", 2),
        t.message(t0 + hour + 60_000, "openai", "model-a", 2),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 2), report.pools[0].models[0].samples);
    try std.testing.expect(contains(report.pools[0].note, "Observed on the weekly window, calibrated to the monthly window"));
}

test "fix 6: calibration uses only the span both windows were tracked" {
    var arena = arenaFor();
    defer arena.deinit();
    const month: t.Opts = .{ .window = .monthly };
    const week: t.Opts = .{ .window = .weekly };
    // The monthly window burned 10% before the weekly one was tracked, then 2% beside it.
    const readings = [_]types.Reading{
        t.reading(t0, 100, month),           t.reading(t0 + 2 * hour, 90, month),
        t.reading(t0 + 4 * hour, 88, month), t.reading(t0 + 2 * hour, 100, week),
        t.reading(t0 + 4 * hour, 92, week),
    };
    const messages = [_]route.PricedMessage{t.message(t0 + 3 * hour, "openai", "model-a", 4)};
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    // Lifetime totals (12% vs 8%) would give 0.6; the shared span gives 8% of a 0.25 share.
    try expectApprox(0.1, report.pools[0].models[0].multiplier.?, 1e-9);
}

test "fix 6: burn since a reset is kept" {
    var arena = arenaFor();
    defer arena.deinit();
    const first = t0 + 3 * hour / 2;
    const readings = [_]types.Reading{
        t.reading(t0, 50, .{ .resets = first }),
        t.reading(t0 + hour, 49, .{ .resets = first }),
        t.reading(t0 + 2 * hour, 97, .{ .resets = t.reset_far }),
    };
    const messages = [_]route.PricedMessage{t.message(t0 + 100 * 60_000, "openai", "model-a", 3)};
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    // 3% of a $20 month over the reset-to-reading span, against $3 of API.
    try expectApprox(0.2, report.pools[0].models[0].multiplier.?, 1e-9);
}

test "confidence follows clean intervals and their spread" {
    const steady: models.ModelStat = .{ .provider_id = "p", .model_id = "m", .samples = 8, .spread = 0.1 };
    try std.testing.expectEqual(types.Confidence.high, format.confidenceOf(steady));
    var scattered = steady;
    scattered.spread = 0.4;
    try std.testing.expectEqual(types.Confidence.medium, format.confidenceOf(scattered));
    scattered.spread = 0.9;
    try std.testing.expectEqual(types.Confidence.low, format.confidenceOf(scattered));
    var few = steady;
    few.samples = 2;
    try std.testing.expectEqual(types.Confidence.low, format.confidenceOf(few));
}

test "the provider filter limits the report" {
    var arena = arenaFor();
    defer arena.deinit();
    const other: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, .{}),   t.reading(t0 + hour, 99, .{}),
        t.reading(t0, 100, other), t.reading(t0 + hour, 99, other),
    };
    const report = try t.runOnly(arena.allocator(), &readings, &.{}, t.default_plans, "anthropic");
    try std.testing.expectEqual(@as(usize, 1), report.pools.len);
    try std.testing.expectEqualStrings("anthropic", report.pools[0].id);
}

test "claude-agent messages burn the Anthropic pools through the login's credential id" {
    var arena = arenaFor();
    defer arena.deinit();
    const general: t.Opts = .{ .provider = "anthropic", .row = "anthropic.cred1.weekly", .login = "cred1", .window = .weekly };
    const fable: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly_fable.cred1", .login = "cred1", .pool = "weekly_fable", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, general), t.reading(t0 + hour, 99, general),
        t.reading(t0, 100, fable),   t.reading(t0 + hour, 90, fable),
    };
    const messages = [_]route.PricedMessage{
        t.withLogin(t.message(t0 + 60_000, "claude-agent", "fable", 2), "cred1"),
        // Another login's message must not count.
        t.withLogin(t.message(t0 + 90_000, "claude-agent", "sonnet", 50), "other"),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(t.poolNamed(report, "anthropic").?));
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(t.poolNamed(report, "anthropic.weekly_fable").?));
}

test "antigravity-acp messages burn the Antigravity pool of their model" {
    var arena = arenaFor();
    defer arena.deinit();
    const opts: t.Opts = .{ .provider = "google-agy", .row = "google-agy.gemini.weekly", .pool = "gemini", .window = .weekly };
    const readings = [_]types.Reading{ t.reading(t0, 100, opts), t.reading(t0 + hour, 99, opts) };
    const messages = [_]route.PricedMessage{
        t.message(t0 + 60_000, "antigravity-acp", "gemini-4-hydrogen", 2),
        t.message(t0 + 90_000, "antigravity-acp", "claude-sonnet-5-5", 40),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(usize, 1), report.pools[0].models.len);
    try std.testing.expectEqualStrings("gemini-4-hydrogen", report.pools[0].models[0].model_id);
}

fn loginTicks(login: []const u8, plan: []const u8, late_plan: []const u8) [3]types.Reading {
    return .{
        t.reading(t0, 100, .{ .login = login, .plan = plan }),
        t.reading(t0 + hour, 99, .{ .login = login, .plan = plan }),
        t.reading(t0 + 2 * hour, 99, .{ .login = login, .plan = late_plan, .resets = t.reset_far + 30_000 }),
    };
}

test "Plus and Go logins of one provider are priced by their plan" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = loginTicks("a", "plus", "plus") ++ loginTicks("b", "go", "go");
    const messages = [_]route.PricedMessage{
        t.withLogin(t.message(t0 + 60_000, "openai", "model-a", 2), "a"),
        t.withLogin(t.message(t0 + 90_000, "openai", "model-a", 2), "b"),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, "{\"plans\":{\"openai\":{\"go\":8}}}");
    const plus = t.poolNamed(report, "openai:a").?;
    const go = t.poolNamed(report, "openai:b").?;
    try std.testing.expectEqual(@as(f64, 20), plus.plan_usd_month.?);
    try std.testing.expectEqual(@as(f64, 8), go.plan_usd_month.?);
    try expectApprox(0.1, plus.models[0].multiplier.?, 1e-9);
    try expectApprox(0.04, go.models[0].multiplier.?, 1e-9);
    try std.testing.expect(contains(go.note, "Priced as ChatGPT Go at $8/mo."));
    try std.testing.expect(mem.startsWith(u8, go.summary_text, "Go · $8/mo"));
}

test "an unpriced plan falls back to the provider default and says so" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = loginTicks("a", "go", "go");
    const report = try t.run(arena.allocator(), &readings, &.{}, t.default_plans);
    try std.testing.expectEqual(@as(f64, 20), report.pools[0].plan_usd_month.?);
    try std.testing.expect(contains(report.pools[0].note, "No price for ChatGPT Go; using the provider default $20/mo (set plans.openai.go in plans.json)."));
}

test "the latest non-empty plan of a pool wins" {
    var arena = arenaFor();
    defer arena.deinit();
    const readings = loginTicks("a", "plus", "pro") ++ [_]types.Reading{t.reading(t0 + 3 * hour, 98, .{ .login = "a" })};
    const report = try t.run(arena.allocator(), &readings, &.{}, t.default_plans);
    try std.testing.expectEqual(@as(f64, 200), report.pools[0].plan_usd_month.?);
}
