//! Regression tests for the estimator review findings (epoch starts, idle spans in calibration,
//! login counting cost).
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const route = @import("allowance_route.zig");
const t = @import("allowance_testing.zig");
const types = @import("types.zig");

const hour = t.hour;
const t0 = t.t0;

fn arenaFor() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

test "an epoch start is not stretched back over epochs the sampler missed" {
    var arena = arenaFor();
    defer arena.deinit();
    const reset_a = t0 + 10 * hour;
    const reset_b = reset_a + 10 * hour;
    // The 5 h window reset at reset_a, then (unsampled) again, and the next reading shows burn
    // since the epoch that began at reset_b - 5 h.
    const readings = [_]types.Reading{
        t.reading(reset_a - hour, 90, .{ .window = .five_hour, .resets = reset_a }),
        t.reading(reset_b - 4 * hour, 97, .{ .window = .five_hour, .resets = reset_b }),
    };
    var heavy = t.message(reset_a + hour, "openai", "model-a", 200);
    heavy.message.tokens.input = 10_000_000;
    const messages = [_]route.PricedMessage{
        heavy,
        t.message(reset_b - 4 * hour - 30 * 60_000, "openai", "model-b", 2),
    };
    const report = try t.run(arena.allocator(), &readings, &messages, t.default_plans);
    try std.testing.expectEqual(@as(u32, 1), t.totalSamples(report.pools[0]));
    try std.testing.expect(t.modelNamed(report.pools[0], "model-b").?.samples == 1);
    const heavy_row = t.modelNamed(report.pools[0], "model-a");
    try std.testing.expect(heavy_row == null or heavy_row.?.samples == 0);
}

test "calibration counts tracked but idle spans of the short window" {
    var arena = arenaFor();
    defer arena.deinit();
    const month: t.Opts = .{ .window = .monthly };
    const five: t.Opts = .{ .window = .five_hour };
    var readings: std.ArrayList(types.Reading) = .empty;
    try readings.append(arena.allocator(), t.reading(t0, 100, month));
    try readings.append(arena.allocator(), t.reading(t0 + 10 * hour, 98, month));
    try readings.append(arena.allocator(), t.reading(t0, 100, five));
    for (1..11) |i| try readings.append(arena.allocator(), t.reading(t0 + @as(i64, @intCast(i)) * hour, 80, five));
    const messages = [_]route.PricedMessage{t.message(t0 + 30 * 60_000, "openai", "model-a", 4)};
    const report = try t.run(arena.allocator(), readings.items, &messages, t.default_plans);
    // 20% of the 5 h window moved the monthly one by 2%: a share of 0.1, so 20% = $0.4 for $4 of API.
    try std.testing.expectApproxEqAbs(0.1, report.pools[0].models[0].multiplier.?, 1e-9);
}

fn series(arena: Allocator, list: *std.ArrayList(types.Reading), login: []const u8, opts: t.Opts, step: f64) !void {
    var local = opts;
    local.login = login;
    for (0..8640) |i| {
        const at = t0 + @as(i64, @intCast(i)) * 5 * 60_000;
        const percent = 100 - @mod(@as(f64, @floatFromInt(i)) * step, 100);
        try list.append(arena, t.reading(at, percent, local));
    }
}

test "thirty days of five-minute readings estimate quickly" {
    var arena = arenaFor();
    defer arena.deinit();
    const gpa = arena.allocator();
    var readings: std.ArrayList(types.Reading) = .empty;
    try series(gpa, &readings, "a", .{ .window = .five_hour }, 0.7);
    try series(gpa, &readings, "a", .{ .window = .weekly }, 0.05);
    try series(gpa, &readings, "a", .{ .window = .monthly }, 0.01);
    try series(gpa, &readings, "b", .{ .window = .monthly }, 0.01);
    var messages: std.ArrayList(route.PricedMessage) = .empty;
    for (0..8640) |i| {
        const at = t0 + @as(i64, @intCast(i)) * 5 * 60_000 + 60_000;
        try messages.append(gpa, t.withLogin(t.message(at, "openai", "model-a", 0.05), "a"));
    }
    const start = std.Io.Clock.awake.now(std.testing.io);
    const report = try t.run(gpa, readings.items, messages.items, t.default_plans);
    const elapsed_ms = start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds();
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    try std.testing.expect(elapsed_ms < 2000);
}
