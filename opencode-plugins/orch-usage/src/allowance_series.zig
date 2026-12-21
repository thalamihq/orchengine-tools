//! Turns sampled readings into consumption intervals, grouped into pools.
//!
//! A series is one row of one login (`row_id` + `credential_id`); its pool comes from the
//! reading's `pool`, never from parsing the row id. Consecutive readings of a
//! series inside one reset epoch pair into intervals of percent consumed; a reading without a
//! reset time never pairs. A pool is every series of one provider, pool name and login.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const types = @import("types.zig");

const Interval = calibrate.Interval;

/// Reset times of one epoch jitter between fetches (providers compute them from a countdown);
/// readings whose resets differ by less than this are the same epoch.
pub const epoch_tolerance_ms: i64 = 120_000;

pub const PoolKey = struct {
    provider_id: []const u8,
    /// `Reading.pool`: "" meters the provider's whole quota, a name one of its pools.
    pool: []const u8,
    credential_id: ?[]const u8,
};

pub const WindowIntervals = calibrate.WindowIntervals;

pub const Pool = struct {
    key: PoolKey,
    /// The latest non-empty `Reading.plan` among the pool's readings, or "".
    plan: []const u8,
    /// The latest non-empty `Reading.account` among the pool's readings, or "".
    account: []const u8,
    /// Distinct logins the pool's provider has series for (a missing credential id counts as one).
    accounts: usize,
    windows: []const WindowIntervals,
};

const SeriesEntry = struct {
    key: PoolKey,
    plan: []const u8,
    plan_ms: i64,
    account: []const u8,
    account_ms: i64,
    window: types.Window,
    intervals: []const Interval,
    tracked: []const Interval,
};

fn sameEpoch(a: ?i64, b: ?i64) bool {
    const left = a orelse return false;
    const right = b orelse return false;
    return @abs(left - right) <= epoch_tolerance_ms;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return mem.eql(u8, a.?, b.?);
}

fn optionalOrder(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    if (a == null or b == null) return std.math.order(@intFromBool(a != null), @intFromBool(b != null));
    return mem.order(u8, a.?, b.?);
}

fn seriesOrder(_: void, a: types.Reading, b: types.Reading) bool {
    const by_provider = mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider == .lt;
    const by_row = mem.order(u8, a.row_id, b.row_id);
    if (by_row != .eq) return by_row == .lt;
    const by_login = optionalOrder(a.credential_id, b.credential_id);
    if (by_login != .eq) return by_login == .lt;
    return a.t_ms < b.t_ms;
}

fn sameSeries(a: types.Reading, b: types.Reading) bool {
    return mem.eql(u8, a.provider_id, b.provider_id) and
        mem.eql(u8, a.row_id, b.row_id) and
        optionalEql(a.credential_id, b.credential_id);
}

fn usable(reading: types.Reading, only: ?[]const u8) bool {
    const window = reading.window orelse return false;
    if (calibrate.windowRank(window) == null) return false;
    if (!std.math.isFinite(reading.percent_remaining)) return false;
    if (only) |provider| return mem.eql(u8, provider, reading.provider_id);
    return true;
}

/// One series' readings (oldest first) with a later reading at the same instant replacing the
/// earlier one, so every pair has a positive span.
fn dedupeTimes(arena: Allocator, run: []const types.Reading) ![]types.Reading {
    var kept: std.ArrayList(types.Reading) = .empty;
    for (run) |reading| {
        if (kept.items.len > 0 and kept.items[kept.items.len - 1].t_ms == reading.t_ms) {
            kept.items[kept.items.len - 1] = reading;
        } else {
            try kept.append(arena, reading);
        }
    }
    return kept.items;
}

/// The readings that bound attributable intervals: one repeating the previous percent in the
/// same epoch is dropped, so a duplicate appended later by another process cannot shrink the
/// interval that follows.
fn collapse(arena: Allocator, run: []const types.Reading) ![]types.Reading {
    var kept: std.ArrayList(types.Reading) = .empty;
    for (run) |reading| {
        if (kept.items.len > 0) {
            const last = kept.items[kept.items.len - 1];
            if (last.percent_remaining == reading.percent_remaining and
                sameEpoch(last.resets_at_ms, reading.resets_at_ms)) continue;
        }
        try kept.append(arena, reading);
    }
    return kept.items;
}

/// The span between two consecutive readings of one series. `tracked` spans keep idle stretches
/// (delta 0) so calibration sees every watched span; attributable spans need burn.
fn intervalBetween(prev: types.Reading, cur: types.Reading, window: types.Window, tracked: bool) ?Interval {
    if (sameEpoch(prev.resets_at_ms, cur.resets_at_ms)) {
        const delta = prev.percent_remaining - cur.percent_remaining;
        if (delta <= 0 and !tracked) return null;
        return .{ .from_ms = prev.t_ms, .to_ms = cur.t_ms, .delta = @max(delta, 0), .precise = hasDecimals(prev.percent_remaining) or hasDecimals(cur.percent_remaining) };
    }
    return epochStart(prev, cur, window);
}

/// A new epoch's first reading already shows burn since the reset (the window restarted at
/// 100%): count it from the previous epoch's reset instant, so that burn is not lost. When more
/// than one epoch passed between the readings (the sampler was off) the epochs in between are
/// unmeasured, so the span starts where the current epoch did: one window length before its reset.
fn epochStart(prev: types.Reading, cur: types.Reading, window: types.Window) ?Interval {
    const prev_reset = prev.resets_at_ms orelse return null;
    const cur_reset = cur.resets_at_ms orelse return null;
    if (cur.percent_remaining >= 100) return null;
    const length = calibrate.windowLengthMs(window) orelse return null;
    const contiguous = @abs(cur_reset - prev_reset - length) <= calibrate.lengthToleranceMs(window);
    const from = if (contiguous) prev_reset else cur_reset - length;
    if (from <= prev.t_ms or from >= cur.t_ms) return null;
    return .{ .from_ms = from, .to_ms = cur.t_ms, .delta = 100 - cur.percent_remaining, .precise = hasDecimals(cur.percent_remaining) };
}

/// A percent with a fractional part can only come from a provider that reports more than
/// whole percents (the ones that do not never produce one).
fn hasDecimals(percent: f64) bool {
    return percent != @round(percent);
}

fn pairIntervals(arena: Allocator, kept: []const types.Reading, window: types.Window, tracked: bool) ![]Interval {
    var list: std.ArrayList(Interval) = .empty;
    for (1..kept.len) |index| {
        if (intervalBetween(kept[index - 1], kept[index], window, tracked)) |interval| try list.append(arena, interval);
    }
    return list.items;
}

fn entryFor(arena: Allocator, run: []const types.Reading) !?SeriesEntry {
    const last = run[run.len - 1];
    const window = last.window orelse return null;
    const timed = try dedupeTimes(arena, run);
    const latest_plan = latestNonEmpty(run, "plan");
    const latest_account = latestNonEmpty(run, "account");
    return .{
        .plan = latest_plan.text,
        .plan_ms = latest_plan.t_ms,
        .account = latest_account.text,
        .account_ms = latest_account.t_ms,
        .key = .{
            .provider_id = last.provider_id,
            .pool = last.pool,
            .credential_id = last.credential_id,
        },
        .window = window,
        .intervals = try pairIntervals(arena, try collapse(arena, timed), window, false),
        .tracked = try pairIntervals(arena, timed, window, true),
    };
}

const Latest = struct { text: []const u8 = "", t_ms: i64 = std.math.minInt(i64) };

/// The newest non-empty value of a text field (`plan`, `account`) among the readings.
fn latestNonEmpty(run: []const types.Reading, comptime field: []const u8) Latest {
    var latest: Latest = .{};
    for (run) |reading| {
        const text = @field(reading, field);
        if (text.len > 0 and reading.t_ms >= latest.t_ms) latest = .{ .text = text, .t_ms = reading.t_ms };
    }
    return latest;
}

fn keyOrder(a: PoolKey, b: PoolKey) std.math.Order {
    const by_provider = mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider;
    const by_pool = mem.order(u8, a.pool, b.pool);
    if (by_pool != .eq) return by_pool;
    return optionalOrder(a.credential_id, b.credential_id);
}

fn entryLess(_: void, a: SeriesEntry, b: SeriesEntry) bool {
    const by_key = keyOrder(a.key, b.key);
    if (by_key != .eq) return by_key == .lt;
    return calibrate.windowRank(a.window).? < calibrate.windowRank(b.window).?;
}

/// A login's series: where its readings are, and under which plan.
const Target = struct {
    provider_id: []const u8,
    pool: []const u8,
    window: types.Window,
    credential_id: []const u8,
    plan: []const u8,
    row_id: []const u8,
};

fn isTarget(target: Target, reading: types.Reading, credential: []const u8) bool {
    return mem.eql(u8, target.provider_id, reading.provider_id) and mem.eql(u8, target.pool, reading.pool) and
        target.window == reading.window.? and mem.eql(u8, target.credential_id, credential) and mem.eql(u8, target.plan, reading.plan);
}

fn loginTargets(arena: Allocator, readings: []const types.Reading) ![]Target {
    var targets: std.ArrayList(Target) = .empty;
    for (readings) |reading| {
        const credential = reading.credential_id orelse continue;
        for (targets.items) |known| {
            if (isTarget(known, reading, credential)) break;
        } else try targets.append(arena, .{
            .provider_id = reading.provider_id,
            .pool = reading.pool,
            .window = reading.window.?,
            .credential_id = credential,
            .plan = reading.plan,
            .row_id = reading.row_id,
        });
    }
    return targets.items;
}

/// The only login a reading of unknown login can belong to: the one login of its provider that
/// has readings of the same pool and window (and of the same plan, when the reading names one).
/// Null when none or several do.
fn soleLogin(targets: []const Target, reading: types.Reading) ?Target {
    var found: ?Target = null;
    for (targets) |target| {
        if (!mem.eql(u8, target.provider_id, reading.provider_id) or !mem.eql(u8, target.pool, reading.pool)) continue;
        if (target.window != reading.window.?) continue;
        if (reading.plan.len > 0 and !mem.eql(u8, target.plan, reading.plan)) continue;
        if (found) |other| {
            if (!mem.eql(u8, other.credential_id, target.credential_id)) return null;
        } else found = target;
    }
    return found;
}

/// Readings stored without a login (the legacy history, single-login providers before logins
/// were recorded) join the login that unambiguously owns their pool and window, so one account
/// is one pool; ambiguous ones stay a separate pool. They also take the login's row id, so both
/// halves of the history form one series.
fn absorbLegacy(arena: Allocator, readings: []types.Reading) !void {
    const targets = try loginTargets(arena, readings);
    if (targets.len == 0) return;
    for (readings) |*reading| {
        if (reading.credential_id != null) continue;
        const login = soleLogin(targets, reading.*) orelse continue;
        reading.credential_id = login.credential_id;
        reading.row_id = login.row_id;
    }
}

/// Every series of the readings (filtered to `only` provider), as one entry per series.
fn seriesEntries(arena: Allocator, readings: []const types.Reading, only: ?[]const u8) ![]SeriesEntry {
    var sorted: std.ArrayList(types.Reading) = .empty;
    for (readings) |reading| {
        if (usable(reading, only)) try sorted.append(arena, reading);
    }
    try absorbLegacy(arena, sorted.items);
    mem.sort(types.Reading, sorted.items, {}, seriesOrder);
    var entries: std.ArrayList(SeriesEntry) = .empty;
    var start: usize = 0;
    while (start < sorted.items.len) {
        var end = start + 1;
        while (end < sorted.items.len and sameSeries(sorted.items[start], sorted.items[end])) end += 1;
        if (try entryFor(arena, sorted.items[start..end])) |entry| try entries.append(arena, entry);
        start = end;
    }
    mem.sort(SeriesEntry, entries.items, {}, entryLess);
    return entries.items;
}

/// Pools in key order. When one pool has several series on the same window the one with the
/// most intervals wins, so a window is never counted twice.
pub fn buildPools(arena: Allocator, readings: []const types.Reading, only: ?[]const u8) ![]Pool {
    const entries = try seriesEntries(arena, readings, only);
    const logins = try loginCounts(arena, entries);
    var pools: std.ArrayList(Pool) = .empty;
    var start: usize = 0;
    while (start < entries.len) {
        var end = start + 1;
        while (end < entries.len and keyOrder(entries[start].key, entries[end].key) == .eq) end += 1;
        try pools.append(arena, .{
            .key = entries[start].key,
            .plan = poolLatest(entries[start..end], "plan"),
            .account = poolLatest(entries[start..end], "account"),
            .accounts = logins[start],
            .windows = try windowsOf(arena, entries[start..end]),
        });
        start = end;
    }
    return pools.items;
}

/// The newest non-empty `plan` or `account` among a pool's series.
fn poolLatest(group: []const SeriesEntry, comptime field: []const u8) []const u8 {
    var latest: Latest = .{};
    for (group) |entry| {
        const text = @field(entry, field);
        const at = @field(entry, field ++ "_ms");
        if (text.len > 0 and at >= latest.t_ms) latest = .{ .text = text, .t_ms = at };
    }
    return latest.text;
}

fn windowsOf(arena: Allocator, group: []const SeriesEntry) ![]WindowIntervals {
    var windows: std.ArrayList(WindowIntervals) = .empty;
    for (group) |entry| {
        const item: WindowIntervals = .{ .window = entry.window, .intervals = entry.intervals, .tracked = entry.tracked };
        const last = if (windows.items.len > 0) &windows.items[windows.items.len - 1] else null;
        if (last == null or last.?.window != entry.window) {
            try windows.append(arena, item);
        } else if (entry.intervals.len > last.?.intervals.len) {
            last.?.* = item;
        }
    }
    return windows.items;
}

/// For every entry, how many distinct logins its provider has (entries are sorted by provider).
fn loginCounts(arena: Allocator, entries: []const SeriesEntry) ![]usize {
    const counts = try arena.alloc(usize, entries.len);
    var start: usize = 0;
    var seen: std.ArrayList(?[]const u8) = .empty;
    while (start < entries.len) {
        var end = start;
        seen.clearRetainingCapacity();
        while (end < entries.len and mem.eql(u8, entries[end].key.provider_id, entries[start].key.provider_id)) : (end += 1) {
            if (!containsLogin(seen.items, entries[end].key.credential_id)) try seen.append(arena, entries[end].key.credential_id);
        }
        @memset(counts[start..end], seen.items.len);
        start = end;
    }
    return counts;
}

fn containsLogin(seen: []const ?[]const u8, login: ?[]const u8) bool {
    for (seen) |other| {
        if (optionalEql(other, login)) return true;
    }
    return false;
}

test "pools carry the number of logins of their provider" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = [_]types.Reading{
        .{ .t_ms = 1, .row_id = "openai.a.weekly", .provider_id = "openai", .credential_id = "a", .window = .weekly, .percent_remaining = 1 },
        .{ .t_ms = 2, .row_id = "openai.a.weekly", .provider_id = "openai", .credential_id = "a", .window = .weekly, .percent_remaining = 1 },
        .{ .t_ms = 3, .row_id = "openai.b.weekly", .provider_id = "openai", .credential_id = "b", .window = .weekly, .percent_remaining = 1 },
        .{ .t_ms = 4, .row_id = "anthropic.weekly", .provider_id = "anthropic", .window = .weekly, .percent_remaining = 1 },
    };
    const pools = try buildPools(arena.allocator(), &rows, null);
    try std.testing.expectEqual(@as(usize, 3), pools.len);
    try std.testing.expectEqual(@as(usize, 1), pools[0].accounts);
    try std.testing.expectEqual(@as(usize, 2), pools[1].accounts);
    try std.testing.expectEqual(@as(usize, 2), pools[2].accounts);
}

test "intervals between decimal readings are flagged precise, whole percents are not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = [_]types.Reading{
        .{ .t_ms = 0, .row_id = "anthropic.weekly", .provider_id = "anthropic", .window = .weekly, .percent_remaining = 80, .resets_at_ms = 9_000_000 },
        .{ .t_ms = 1000, .row_id = "anthropic.weekly", .provider_id = "anthropic", .window = .weekly, .percent_remaining = 79.4, .resets_at_ms = 9_000_000 },
        .{ .t_ms = 2000, .row_id = "anthropic.weekly", .provider_id = "anthropic", .window = .weekly, .percent_remaining = 78.4, .resets_at_ms = 9_000_000 },
        .{ .t_ms = 0, .row_id = "openai.weekly", .provider_id = "openai", .window = .weekly, .percent_remaining = 80, .resets_at_ms = 9_000_000 },
        .{ .t_ms = 1000, .row_id = "openai.weekly", .provider_id = "openai", .window = .weekly, .percent_remaining = 79, .resets_at_ms = 9_000_000 },
    };
    const pools = try buildPools(arena.allocator(), &rows, null);
    try std.testing.expectEqual(@as(usize, 2), pools.len);
    const anthropic = pools[0].windows[0].intervals;
    try std.testing.expectEqual(@as(usize, 2), anthropic.len);
    // A decimal on either end is enough; a whole-percent provider never has one.
    try std.testing.expect(anthropic[0].precise and anthropic[1].precise);
    try std.testing.expect(!pools[1].windows[0].intervals[0].precise);
}
