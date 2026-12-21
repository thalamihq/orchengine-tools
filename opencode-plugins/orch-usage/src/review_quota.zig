//! The review's quota section: the latest stored reading of each quota row
//! from orch-usage's own history (`orch-usage quota --record`). No network
//! access; a stale reading says when it was taken.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");
const types = @import("types.zig");

/// Only readings from the last week are shown.
pub const lookback_ms: i64 = 7 * review_time.ms_per_day;
/// A reading older than this is labelled with its age.
const stale_after_ms: i64 = 6 * review_time.ms_per_hour;
/// At or below this many percent left a row is flagged.
pub const low_percent: f64 = 20;

fn windowLabel(window: ?types.Window) []const u8 {
    const value = window orelse return "Quota";
    return switch (value) {
        .five_hour => "5h",
        .daily => "Daily",
        .weekly => "Weekly",
        .monthly => "Monthly",
        .other => "Balance",
    };
}

fn labelOf(arena: Allocator, reading: types.Reading) Allocator.Error![]const u8 {
    const scope = if (reading.pool.len > 0) reading.pool else reading.plan;
    if (scope.len == 0) return windowLabel(reading.window);
    return arena.print("{s} {s}", .{ scope, windowLabel(reading.window) });
}

fn sameRow(left: types.Reading, right: types.Reading) bool {
    if (!mem.eql(u8, left.row_id, right.row_id)) return false;
    return mem.eql(u8, left.credential_id orelse "", right.credential_id orelse "");
}

/// The newest reading of every row and login. `readings` is ordered by row,
/// then login, then time (as `history.load` returns it).
fn latest(arena: Allocator, readings: []const types.Reading) Allocator.Error![]types.Reading {
    var list: std.ArrayList(types.Reading) = .empty;
    for (readings) |reading| {
        if (list.items.len > 0 and sameRow(list.items[list.items.len - 1], reading)) {
            list.items[list.items.len - 1] = reading;
        } else {
            try list.append(arena, reading);
        }
    }
    return list.toOwnedSlice(arena);
}

const Login = struct { provider_id: []const u8, credential_id: []const u8, name: []const u8 };

/// The distinct logins (credential ids) of each provider among `latest_readings`, in order.
fn loginsOf(arena: Allocator, latest_readings: []const types.Reading) Allocator.Error![]const Login {
    var list: std.ArrayList(Login) = .empty;
    for (latest_readings) |reading| {
        const credential = reading.credential_id orelse continue;
        const known = for (list.items) |login| {
            if (mem.eql(u8, login.provider_id, reading.provider_id) and mem.eql(u8, login.credential_id, credential)) break true;
        } else false;
        if (!known) try list.append(arena, .{ .provider_id = reading.provider_id, .credential_id = credential, .name = reading.account });
    }
    return list.toOwnedSlice(arena);
}

/// What tells this reading's login apart from the provider's other logins, or null when the
/// provider has one login. The account name when it is unique, else a number (`Plus 2`); a login
/// without a name is "login N". Never an id.
fn accountOf(arena: Allocator, logins: []const Login, reading: types.Reading) Allocator.Error!?[]const u8 {
    const credential = reading.credential_id orelse return null;
    var count: usize = 0;
    var position: usize = 0;
    var name: []const u8 = "";
    for (logins) |login| {
        if (!mem.eql(u8, login.provider_id, reading.provider_id)) continue;
        count += 1;
        if (mem.eql(u8, login.credential_id, credential)) {
            position = count;
            name = login.name;
        }
    }
    if (count < 2) return null;
    if (name.len == 0) return try arena.print("login {d}", .{position});
    for (logins) |login| {
        const other = !mem.eql(u8, login.credential_id, credential);
        if (other and mem.eql(u8, login.provider_id, reading.provider_id) and mem.eql(u8, login.name, name)) {
            return try arena.print("{s} {d}", .{ name, position });
        }
    }
    return name;
}

fn byProvider(_: void, left: review_types.QuotaLine, right: review_types.QuotaLine) bool {
    return mem.order(u8, left.provider_id, right.provider_id) == .lt;
}

/// Lines for the report, grouped by provider.
pub fn lines(arena: Allocator, readings: []const types.Reading, now_ms: i64) Allocator.Error![]review_types.QuotaLine {
    var list: std.ArrayList(review_types.QuotaLine) = .empty;
    const newest = try latest(arena, readings);
    const logins = try loginsOf(arena, newest);
    for (newest) |reading| {
        if (reading.t_ms < now_ms - lookback_ms) continue;
        const remaining = std.math.clamp(reading.percent_remaining, 0, 100);
        var detail: std.ArrayList(u8) = .empty;
        if (reading.resets_at_ms) |at| try detail.appendSlice(arena, try arena.print("resets {s}", .{try review_time.formatDateTime(arena, at)}));
        if (now_ms - reading.t_ms > stale_after_ms) {
            if (detail.items.len > 0) try detail.appendSlice(arena, " · ");
            try detail.appendSlice(arena, try arena.print("read {s}", .{try review_time.formatDateTime(arena, reading.t_ms)}));
        }
        try list.append(arena, .{
            .provider_id = reading.provider_id,
            .row_id = reading.row_id,
            .label = try labelOf(arena, reading),
            .account = try accountOf(arena, logins, reading) orelse "",
            .window = reading.window,
            .percent_remaining = remaining,
            .resets_at_ms = reading.resets_at_ms,
            .read_at_ms = reading.t_ms,
            .value_text = try arena.print("{d}% left", .{@as(i64, @intFromFloat(review_time.jsRound(remaining)))}),
            .detail_text = detail.items,
            .low = remaining <= low_percent,
        });
    }
    mem.sort(review_types.QuotaLine, list.items, {}, byProvider);
    return list.toOwnedSlice(arena);
}

test "the latest reading per row wins and low rows are flagged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_794_000_000_000;
    const readings = [_]types.Reading{
        .{ .t_ms = now - 7_200_000, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .window = .weekly, .percent_remaining = 40 },
        .{ .t_ms = now - 3_600_000, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .window = .weekly, .percent_remaining = 14.4 },
        .{ .t_ms = now - 100, .row_id = "openai.a.weekly", .provider_id = "openai", .credential_id = "a", .plan = "plus", .window = .weekly, .percent_remaining = 80 },
        .{ .t_ms = now - 30 * review_time.ms_per_day, .row_id = "openai.old", .provider_id = "openai", .window = .daily, .percent_remaining = 10 },
        .{ .t_ms = now - 12 * review_time.ms_per_hour, .row_id = "z.monthly", .provider_id = "z", .window = .monthly, .percent_remaining = 130 },
    };
    const result = try lines(arena, &readings, now);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("openai", result[0].provider_id);
    try std.testing.expectEqualStrings("plus Weekly", result[0].label);
    try std.testing.expect(!result[0].low);
    try std.testing.expectEqualStrings("14% left", result[1].value_text);
    try std.testing.expect(result[1].low);
    try std.testing.expectEqualStrings("100% left", result[2].value_text);
    try std.testing.expect(mem.startsWith(u8, result[2].detail_text, "read "));
}

test "a provider with several logins shows which login each line is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_794_000_000_000;
    const readings = [_]types.Reading{
        .{ .t_ms = now - 100, .row_id = "openai.a.weekly", .provider_id = "openai", .credential_id = "a", .account = "Work", .plan = "plus", .window = .weekly, .percent_remaining = 80 },
        .{ .t_ms = now - 100, .row_id = "openai.b.weekly", .provider_id = "openai", .credential_id = "b", .account = "Home", .plan = "plus", .window = .weekly, .percent_remaining = 30 },
        .{ .t_ms = now - 100, .row_id = "anthropic.c.weekly", .provider_id = "anthropic", .credential_id = "c", .account = "Max", .window = .weekly, .percent_remaining = 50 },
        .{ .t_ms = now - 100, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .window = .weekly, .percent_remaining = 60 },
        .{ .t_ms = now - 100, .row_id = "google-agy.a.x", .provider_id = "google-agy", .credential_id = "x", .account = "Pro", .window = .daily, .percent_remaining = 60 },
        .{ .t_ms = now - 100, .row_id = "google-agy.b.x", .provider_id = "google-agy", .credential_id = "y", .account = "Pro", .window = .daily, .percent_remaining = 60 },
        .{ .t_ms = now - 100, .row_id = "z.a.x", .provider_id = "z", .credential_id = "x", .window = .daily, .percent_remaining = 60 },
        .{ .t_ms = now - 100, .row_id = "z.b.x", .provider_id = "z", .credential_id = "y", .window = .daily, .percent_remaining = 60 },
    };
    const result = try lines(arena, &readings, now);
    const expected = [_]struct { row: []const u8, account: []const u8 }{
        .{ .row = "anthropic.c.weekly", .account = "" },
        .{ .row = "google-agy.a.x", .account = "Pro 1" },
        .{ .row = "google-agy.b.x", .account = "Pro 2" },
        .{ .row = "openai.a.weekly", .account = "Work" },
        .{ .row = "openai.b.weekly", .account = "Home" },
        .{ .row = "opencode-go.weekly", .account = "" },
        .{ .row = "z.a.x", .account = "login 1" },
        .{ .row = "z.b.x", .account = "login 2" },
    };
    try std.testing.expectEqual(expected.len, result.len);
    for (expected) |want| {
        const line = for (result) |candidate| {
            if (mem.eql(u8, candidate.row_id, want.row)) break candidate;
        } else return error.RowMissing;
        try std.testing.expectEqualStrings(want.account, line.account);
    }
}
