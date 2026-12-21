//! Window shares: what fraction of a plan month 100% of each quota window is worth.
//!
//! The longest window with burn anchors the pool (a monthly window is exactly one month; a
//! weekly-only pool gets the nominal 12/52 (monthly = weekly × 52/12) and is flagged
//! estimated). Shorter windows are
//! pacing caps on the same usage, so their share is calibrated from how the two windows moved
//! together, only over the spans where both were tracked. The pool is observed on the
//! shortest calibrated window, which gives the finest intervals, and only on that window, so
//! one burn is never counted once per window.
const std = @import("std");
const types = @import("types.zig");

/// Percent of a window consumed between two readings.
pub const Interval = struct {
    from_ms: i64,
    to_ms: i64,
    delta: f64,
    /// True when a reading bounding the interval carried decimals, so the provider reports
    /// more than whole percents and `delta` is trustworthy to far better than half a point.
    precise: bool = false,
};

/// One window's burn: `intervals` are the spans a model can be credited with (only where the
/// percent fell, duplicates collapsed to the earliest), `tracked` are the spans the window was
/// actually watched inside one reset epoch, idle ones (delta 0) included. Calibration compares
/// windows over `tracked`, so a window that went quiet is not treated as unobserved.
pub const WindowIntervals = struct {
    window: types.Window,
    intervals: []const Interval,
    tracked: []const Interval,
};

pub const Calibration = struct {
    anchor: types.Window,
    /// The window the pool is observed on.
    observe: types.Window,
    /// Fraction of a plan month that 100% of `observe` is worth.
    share: f64,
    /// Time both `anchor` and `observe` were tracked, 0 when they are the same window.
    common_ms: i64,
    /// True when the anchor is not monthly, so `share` rests on a nominal conversion.
    estimated: bool,
};

/// A month is 52/12 weeks (a year of 52 weeks over 12 months): monthly = weekly × 52/12.
const weeks_per_month = 52.0 / 12.0;

/// Longer windows rank higher; `other` has no calendar meaning and is not used.
pub fn windowRank(window: types.Window) ?u8 {
    return switch (window) {
        .five_hour => 1,
        .daily => 2,
        .weekly => 3,
        .monthly => 4,
        .other => null,
    };
}

/// How long one reset epoch of the window lasts, and how far a measured gap between two resets
/// may differ from it and still count as one epoch (calendar months vary by a few days).
pub fn windowLengthMs(window: types.Window) ?i64 {
    const hour_ms: i64 = 3_600_000;
    return switch (window) {
        .five_hour => 5 * hour_ms,
        .daily => 24 * hour_ms,
        .weekly => 7 * 24 * hour_ms,
        .monthly => 30 * 24 * hour_ms + 10 * hour_ms,
        .other => null,
    };
}

pub fn lengthToleranceMs(window: types.Window) i64 {
    return if (window == .monthly) 3 * 24 * 3_600_000 else 120_000;
}

/// Share of a monthly plan one whole window represents when nothing longer calibrates it.
pub fn nominalShare(window: types.Window) f64 {
    return switch (window) {
        .five_hour => 5.0 / 24.0 / 7.0 / weeks_per_month,
        .daily => 1.0 / 7.0 / weeks_per_month,
        .weekly => 1.0 / weeks_per_month,
        .monthly => 1.0,
        .other => 0,
    };
}

pub fn totalDelta(intervals: []const Interval) f64 {
    var total: f64 = 0;
    for (intervals) |interval| total += interval.delta;
    return total;
}

const Common = struct { a_burn: f64 = 0, b_burn: f64 = 0, span_ms: i64 = 0 };

fn span(interval: Interval) f64 {
    return @floatFromInt(interval.to_ms - interval.from_ms);
}

/// Burn of two interval lists (each sorted and disjoint) inside the time both cover; an
/// interval's burn is spread evenly over its length.
fn commonBurn(a: []const Interval, b: []const Interval) Common {
    var common: Common = .{};
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const from = @max(a[i].from_ms, b[j].from_ms);
        const to = @min(a[i].to_ms, b[j].to_ms);
        if (to > from) {
            const overlap: f64 = @floatFromInt(to - from);
            common.a_burn += a[i].delta * overlap / span(a[i]);
            common.b_burn += b[j].delta * overlap / span(b[j]);
            common.span_ms += to - from;
        }
        if (a[i].to_ms <= b[j].to_ms) i += 1 else j += 1;
    }
    return common;
}

fn anchorOf(windows: []const WindowIntervals) ?WindowIntervals {
    var best: ?WindowIntervals = null;
    for (windows) |entry| {
        if (totalDelta(entry.tracked) <= 0) continue;
        const rank = windowRank(entry.window) orelse continue;
        if (best == null or rank > windowRank(best.?.window).?) best = entry;
    }
    return best;
}

fn shorter(a: WindowIntervals, b: ?WindowIntervals) bool {
    const other = b orelse return true;
    return windowRank(a.window).? < windowRank(other.window).?;
}

/// The anchor and the shortest window that calibrates against it, or null when no window of
/// the pool has any burn.
pub fn calibrate(windows: []const WindowIntervals) ?Calibration {
    const anchor = anchorOf(windows) orelse return null;
    var found: ?Calibration = null;
    var found_window: ?WindowIntervals = null;
    for (windows) |entry| {
        if (entry.window == anchor.window or !shorter(entry, found_window)) continue;
        const common = commonBurn(anchor.tracked, entry.tracked);
        if (common.a_burn <= 0 or common.b_burn <= 0) continue;
        found_window = entry;
        found = .{
            .anchor = anchor.window,
            .observe = entry.window,
            .share = nominalShare(anchor.window) * common.a_burn / common.b_burn,
            .common_ms = common.span_ms,
            .estimated = anchor.window != .monthly,
        };
    }
    return found orelse .{
        .anchor = anchor.window,
        .observe = anchor.window,
        .share = nominalShare(anchor.window),
        .common_ms = 0,
        .estimated = anchor.window != .monthly,
    };
}

/// The intervals of `window` in the pool, empty when it has none.
pub fn intervalsOf(windows: []const WindowIntervals, window: types.Window) []const Interval {
    for (windows) |entry| {
        if (entry.window == window) return entry.intervals;
    }
    return &.{};
}

test "calibration compares windows only where both were tracked" {
    // The monthly window is tracked for 4 h, the weekly one only for the last 2 h.
    const monthly = [_]Interval{
        .{ .from_ms = 0, .to_ms = 2 * 3_600_000, .delta = 10 },
        .{ .from_ms = 2 * 3_600_000, .to_ms = 4 * 3_600_000, .delta = 2 },
    };
    const weekly = [_]Interval{.{ .from_ms = 2 * 3_600_000, .to_ms = 4 * 3_600_000, .delta = 8 }};
    const windows = [_]WindowIntervals{
        .{ .window = .monthly, .intervals = &monthly, .tracked = &monthly },
        .{ .window = .weekly, .intervals = &weekly, .tracked = &weekly },
    };
    const result = calibrate(&windows).?;
    try std.testing.expectEqual(types.Window.weekly, result.observe);
    try std.testing.expectEqual(@as(i64, 2 * 3_600_000), result.common_ms);
    // Lifetime totals (12 vs 8) would give 1.5; the shared span gives 2 / 8.
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), result.share, 1e-9);
}

test "a lone weekly window anchors nominally and is estimated" {
    const weekly = [_]Interval{.{ .from_ms = 0, .to_ms = 10, .delta = 5 }};
    const windows = [_]WindowIntervals{.{ .window = .weekly, .intervals = &weekly, .tracked = &weekly }};
    const result = calibrate(&windows).?;
    try std.testing.expect(result.estimated);
    try std.testing.expectApproxEqAbs(12.0 / 52.0, result.share, 1e-12);
    // One month is 52/12 weeks, and the shorter windows nest inside the week.
    try std.testing.expectApproxEqAbs(1.0, nominalShare(.weekly) * 52.0 / 12.0, 1e-12);
    try std.testing.expectApproxEqAbs(nominalShare(.weekly) / 7.0, nominalShare(.daily), 1e-12);
    try std.testing.expectApproxEqAbs(nominalShare(.daily) * 5.0 / 24.0, nominalShare(.five_hour), 1e-12);
    try std.testing.expect(calibrate(&.{}) == null);
}
