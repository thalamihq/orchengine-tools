//! Tests of report snapshots and their comparison (ported from the TypeScript
//! `history.test.ts`).
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_history = @import("review_history.zig");
const review_state = @import("review_state.zig");
const review_testing = @import("review_testing.zig");
const review_types = @import("review_types.zig");

const t0 = review_testing.t0;

fn fixtureReport(scope: *review_testing.Scope) !review_types.ReviewReport {
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_history", .title = "History" });
    try fx.user("m1", "ses_history", 1, t0);
    try fx.assistant(.{ .id = "m2", .session = "ses_history", .seq = 2, .at = t0 + 1_000, .completed = t0 + 2_000 });
    return scope.report(t0 - 1_000, t0 + 60_000);
}

fn historyDir(arena: Allocator, scope: *review_testing.Scope) ![]const u8 {
    const dir = try scope.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    return arena.print("{s}/history", .{dir});
}

test "history snapshots round-trip and compare" {
    const scope = try review_testing.Scope.init("history.db");
    defer scope.deinit();
    const arena = scope.arena();
    const io = std.testing.io;
    var current = try fixtureReport(scope);
    current.day = "2026-11-08";
    var previous = current;
    previous.day = "2026-11-07";
    previous.to_ms -= 86_400_000;
    previous.from_ms -= 86_400_000;
    previous.generated_at_ms -= 86_400_000;
    previous.totals.list_usd = current.totals.list_usd * 1.1;
    previous.totals.active_ms = @intFromFloat(@as(f64, @floatFromInt(current.totals.active_ms)) * 0.8);

    const dir = try historyDir(arena, scope);
    const saved_current = try review_history.save(arena, io, dir, current);
    const saved_previous = try review_history.save(arena, io, dir, previous);
    try std.testing.expectEqualStrings("day-2026-11-08", saved_current.key);
    try std.testing.expectEqualStrings("day-2026-11-07", saved_previous.key);

    const entries = try review_history.list(arena, io, dir);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("day-2026-11-08", entries[0].key);
    const pair = try review_history.resolvePair(entries, null, null);
    try std.testing.expectEqualStrings("day-2026-11-07", pair.previous);

    const loaded = try review_history.loadReport(arena, io, dir, saved_current.key);
    try std.testing.expectEqualStrings("2026-11-08", loaded.day);
    try std.testing.expectEqual(current.totals.steps, loaded.totals.steps);
    try std.testing.expectEqual(current.sessions.len, loaded.sessions.len);

    var out: std.Io.Writer.Allocating = .init(arena);
    const a = try review_history.loadDigest(arena, io, dir, pair.current);
    const b = try review_history.loadDigest(arena, io, dir, pair.previous);
    try review_history.renderComparison(arena, &out.writer, a, b);
    for ([_][]const u8{ "Usage comparison", "Writing share", "Read amplification", "List value" }) |needle| {
        try std.testing.expect(mem.find(u8, out.written(), needle) != null);
    }
}

test "range snapshots get a slugged key" {
    const scope = try review_testing.Scope.init("range.db");
    defer scope.deinit();
    var report = try fixtureReport(scope);
    report.day = "last 7 days";
    const key = try review_history.snapshotKey(scope.arena(), report);
    try std.testing.expect(mem.startsWith(u8, key, "range-last-7-days-"));
}

test "snapshots written by the TypeScript review list, compare and refuse to show" {
    const scope = try review_testing.Scope.init("legacy.db");
    defer scope.deinit();
    const arena = scope.arena();
    const io = std.testing.io;
    const dir = try historyDir(arena, scope);
    try review_state.writeAtomic(io, try arena.print("{s}/day-2026-11-06.json", .{dir}),
        \\{"version":1,"key":"day-2026-11-06","report":{"day":"2026-11-06","from":1000,"to":90001000,"generatedAt":90002000,
        \\ "totals":{"sessions":3,"listCost":2.5,"activeMs":600000,"userTurns":4,"steps":40,"freeModelCalls":2,"preEditCost":0.5},
        \\ "activities":[{"key":"writing","listCost":1.0},{"key":"fixing","listCost":0.5}],
        \\ "sessions":[{"hasEdit":true,"listCost":2.0}],
        \\ "exploration":{"readCalls":10,"fullFileReads":5,"readAmplification":2.5,"exactRepeats":3},"quota":[]}}
    );
    const entries = try review_history.list(arena, io, dir);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(@as(u32, 3), entries[0].sessions);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), entries[0].writing_share, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), entries[0].pre_edit_share, 1e-9);
    try std.testing.expectError(error.LegacySnapshot, review_history.loadReport(arena, io, dir, "day-2026-11-06"));
    try std.testing.expectError(error.SnapshotNotFound, review_history.loadDigest(arena, io, dir, "day-1999-01-01"));
    try std.testing.expectError(error.NoSnapshots, review_history.resolvePair(&.{}, null, null));
}
