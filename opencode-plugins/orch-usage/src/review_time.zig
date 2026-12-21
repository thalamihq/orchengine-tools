//! Local calendar days and display formatting for `orch-usage review`.
//! Day boundaries use the process's local time zone through libc (`TZ`, else
//! `/etc/localtime`), as the TypeScript review did with `Date`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const c = @import("c");

pub const ms_per_minute: i64 = 60_000;
pub const ms_per_hour: i64 = 60 * ms_per_minute;
pub const ms_per_day: i64 = 24 * ms_per_hour;

pub const Error = error{ InvalidDay, InvalidDays } || Allocator.Error;

/// A half-open time range `[from, to)` in epoch milliseconds.
pub const Range = struct {
    from: i64,
    to: i64,
    /// `YYYY-MM-DD` for a day, `last N days` for a rolling range.
    label: []const u8,
};

/// A non-negative `struct tm` field as unsigned, so `{d:0>2}` prints no sign.
fn unsigned(value: c_int) u32 {
    return @intCast(value);
}

fn localTm(ms: i64) c.struct_tm {
    var seconds: c.time_t = @intCast(@divFloor(ms, 1000));
    // SAFETY: `localtime_r` fills every field before `tm` is read.
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&seconds, &tm);
    return tm;
}

fn fromTm(tm: *c.struct_tm) i64 {
    tm.tm_isdst = -1;
    return @as(i64, c.mktime(tm)) * 1000;
}

/// Local midnight of the day containing `ms`.
pub fn startOfLocalDay(ms: i64) i64 {
    var tm = localTm(ms);
    tm.tm_hour = 0;
    tm.tm_min = 0;
    tm.tm_sec = 0;
    return fromTm(&tm);
}

/// Local midnight `days` calendar days after the local midnight at `midnight_ms`
/// (daylight-saving safe: days are added to the calendar date, not 24h blocks).
pub fn addLocalDays(midnight_ms: i64, days: i32) i64 {
    var tm = localTm(midnight_ms);
    tm.tm_mday += days;
    return fromTm(&tm);
}

/// Local midnight of the first day of the month containing `ms`.
pub fn startOfLocalMonth(ms: i64) i64 {
    var tm = localTm(ms);
    tm.tm_mday = 1;
    tm.tm_hour = 0;
    tm.tm_min = 0;
    tm.tm_sec = 0;
    return fromTm(&tm);
}

/// `YYYY-MM` of the local calendar month containing `ms`.
pub fn localMonthKey(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    const tm = localTm(ms);
    return arena.print("{d:0>4}-{d:0>2}", .{ unsigned(tm.tm_year + 1900), unsigned(tm.tm_mon + 1) });
}

const full_month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

/// `December spend` for the local calendar month containing `ms`.
pub fn localMonthLabel(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    const tm = localTm(ms);
    return arena.print("{s} spend", .{full_month_names[unsigned(tm.tm_mon)]});
}

/// `YYYY-MM-DD` of the local day containing `ms`.
pub fn localDayKey(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    const tm = localTm(ms);
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ unsigned(tm.tm_year + 1900), unsigned(tm.tm_mon + 1), unsigned(tm.tm_mday) });
}

/// `today`, `yesterday` or `YYYY-MM-DD` as a local-day range.
pub fn localDayRange(arena: Allocator, day: []const u8, now_ms: i64) Error!Range {
    const today = startOfLocalDay(now_ms);
    if (mem.eql(u8, day, "today")) return dayRange(arena, today);
    if (mem.eql(u8, day, "yesterday")) return dayRange(arena, addLocalDays(today, -1));
    return dayRange(arena, try parseDay(day));
}

fn dayRange(arena: Allocator, start: i64) Allocator.Error!Range {
    return .{ .from = start, .to = addLocalDays(start, 1), .label = try localDayKey(arena, start) };
}

fn parseDay(day: []const u8) Error!i64 {
    if (day.len != 10 or day[4] != '-' or day[7] != '-') return error.InvalidDay;
    const year = std.fmt.parseInt(i32, day[0..4], 10) catch return error.InvalidDay;
    const month = std.fmt.parseInt(i32, day[5..7], 10) catch return error.InvalidDay;
    const date = std.fmt.parseInt(i32, day[8..10], 10) catch return error.InvalidDay;
    if (month < 1 or month > 12 or date < 1 or date > 31) return error.InvalidDay;
    var tm = mem.zeroes(c.struct_tm);
    tm.tm_year = year - 1900;
    tm.tm_mon = month - 1;
    tm.tm_mday = date;
    return fromTm(&tm);
}

/// The last `days` local days including today, ending at `now_ms`.
pub fn lastDaysRange(arena: Allocator, days: i64, now_ms: i64) Error!Range {
    if (days < 1 or days > 366) return error.InvalidDays;
    const end = addLocalDays(startOfLocalDay(now_ms), 1);
    const start = addLocalDays(end, -@as(i32, @intCast(days)));
    const label = try arena.print("last {d} day{s}", .{ days, if (days == 1) "" else "s" });
    return .{ .from = start, .to = @min(end, now_ms + 1), .label = label };
}

/// The ISO week (Monday to Sunday, local days) containing `day` (`today`,
/// `yesterday` or `YYYY-MM-DD`), labelled like `date +%G-W%V` (`week 2026-W13`).
/// A week that has not ended stops at `now_ms`. Days are added to the calendar
/// date, so a week with a daylight-saving change is still seven local days.
pub fn isoWeekRange(arena: Allocator, day: []const u8, now_ms: i64) Error!Range {
    const start = (try localDayRange(arena, day, now_ms)).from;
    const days_since_monday: i32 = @intCast(@mod(localTm(start).tm_wday + 6, 7));
    const monday = addLocalDays(start, -days_since_monday);
    // The ISO year and week number are those of the week's Thursday.
    const thursday = localTm(addLocalDays(monday, 3));
    const label = try arena.print("week {d:0>4}-W{d:0>2}", .{ unsigned(thursday.tm_year + 1900), unsigned(@divFloor(thursday.tm_yday, 7) + 1) });
    return .{ .from = monday, .to = @min(addLocalDays(monday, 7), now_ms + 1), .label = label };
}

/// IANA zone name: `TZ` (without a leading `:`), else the `/etc/localtime`
/// symlink target below `zoneinfo/`, else the libc abbreviation.
pub fn timezoneName(arena: Allocator, env: *const std.process.Environ.Map, now_ms: i64) Allocator.Error![]const u8 {
    if (env.get("TZ")) |value| {
        const name = mem.trimStart(u8, value, ":");
        if (name.len > 0) return arena.dupe(u8, name);
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = c.readlink("/etc/localtime", &buffer, buffer.len);
    if (length > 0) {
        const target = buffer[0..@intCast(length)];
        if (mem.find(u8, target, "zoneinfo/")) |index| return arena.dupe(u8, target[index + "zoneinfo/".len ..]);
    }
    const tm = localTm(now_ms);
    if (tm.tm_zone) |abbreviation| return arena.dupe(u8, mem.span(abbreviation));
    return "UTC";
}

/// JavaScript's `Math.round`: halves round up.
pub fn jsRound(value: f64) f64 {
    return @floor(value + 0.5);
}

/// `45m`, `1.5h`, `12.3h` (minutes are rounded first, as the TypeScript did).
pub fn formatDuration(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    if (ms <= 0) return "0m";
    const minutes: i64 = @intFromFloat(jsRound(@as(f64, @floatFromInt(ms)) / @as(f64, ms_per_minute)));
    if (minutes < 60) return arena.print("{d}m", .{minutes});
    const hours = @as(f64, @floatFromInt(minutes)) / 60.0;
    if (hours >= 10) return arena.print("{d:.1}h", .{hours});
    const text = try arena.print("{d:.2}", .{hours});
    const trimmed = if (text[text.len - 1] == '0') text[0 .. text.len - 1] else text;
    return arena.print("{s}h", .{trimmed});
}

pub fn formatMoney(arena: Allocator, usd: f64) Allocator.Error![]const u8 {
    if (!std.math.isFinite(usd) or usd == 0) return "$0.00";
    if (usd < 0.01) return arena.print("${d:.4}", .{usd});
    if (usd < 10) return arena.print("${d:.2}", .{usd});
    return arena.print("${d:.1}", .{usd});
}

/// `42%` for 0.42.
pub fn formatPercent(arena: Allocator, share: f64) Allocator.Error![]const u8 {
    return arena.print("{d}%", .{@as(i64, @intFromFloat(jsRound(share * 100)))});
}

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// `Dec 17, 15:04` in local time.
pub fn formatDateTime(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    const tm = localTm(ms);
    return arena.print("{s} {d}, {d:0>2}:{d:0>2}", .{
        month_names[unsigned(tm.tm_mon)], unsigned(tm.tm_mday), unsigned(tm.tm_hour), unsigned(tm.tm_min),
    });
}

/// `2026-12-17 15:04` in local time.
pub fn formatStamp(arena: Allocator, ms: i64) Allocator.Error![]const u8 {
    const tm = localTm(ms);
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        unsigned(tm.tm_year + 1900), unsigned(tm.tm_mon + 1), unsigned(tm.tm_mday), unsigned(tm.tm_hour), unsigned(tm.tm_min),
    });
}

/// Run `body` with the process time zone set to a fixed offset (POSIX `TZ`).
fn withZone(zone: [:0]const u8, comptime body: fn () anyerror!void) !void {
    const previous = c.getenv("TZ");
    _ = c.setenv("TZ", zone.ptr, 1);
    c.tzset();
    defer {
        if (previous) |value| _ = c.setenv("TZ", value, 1) else _ = c.unsetenv("TZ");
        c.tzset();
    }
    try body();
}

fn dayRangeTest() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // POSIX `XXX3` is UTC-3. 2026-11-09 02:30 UTC is 2026-11-08 23:30 local.
    const now = 1_794_277_800_000 + 12 * ms_per_hour;
    const range = try localDayRange(arena, "2026-11-08", now);
    try std.testing.expectEqualStrings("2026-11-08", range.label);
    try std.testing.expectEqual(range.from + ms_per_day, range.to);
    try std.testing.expectEqual(@as(i64, 3 * ms_per_hour), @mod(range.from, ms_per_day));
    const late = range.to - 60_000;
    try std.testing.expectEqualStrings("2026-11-08", try localDayKey(arena, late));
    try std.testing.expectEqualStrings("2026-11-09", try localDayKey(arena, range.to));
    try std.testing.expectError(error.InvalidDay, localDayRange(arena, "nope", now));
    try std.testing.expectError(error.InvalidDay, localDayRange(arena, "2026-13-01", now));
}

test "local day ranges follow the time zone" {
    try withZone("XXX3", dayRangeTest);
}

fn rollingRangeTest() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_797_000_000_000;
    const week = try lastDaysRange(arena, 7, now);
    try std.testing.expectEqualStrings("last 7 days", week.label);
    try std.testing.expectEqual(now + 1, week.to);
    try std.testing.expectEqual(addLocalDays(startOfLocalDay(now), -6), week.from);
    const one = try lastDaysRange(arena, 1, now);
    try std.testing.expectEqualStrings("last 1 day", one.label);
    try std.testing.expectEqual(startOfLocalDay(now), one.from);
    try std.testing.expectError(error.InvalidDays, lastDaysRange(arena, 0, now));
    try std.testing.expectError(error.InvalidDays, lastDaysRange(arena, 367, now));
}

test "rolling ranges end now and start on a local midnight" {
    try withZone("XXX3", rollingRangeTest);
}

test "formatters match the TypeScript report" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("0m", try formatDuration(arena, 0));
    try std.testing.expectEqualStrings("45m", try formatDuration(arena, 45 * ms_per_minute));
    try std.testing.expectEqualStrings("1.5h", try formatDuration(arena, 90 * ms_per_minute));
    try std.testing.expectEqualStrings("2.0h", try formatDuration(arena, 120 * ms_per_minute));
    try std.testing.expectEqualStrings("1.25h", try formatDuration(arena, 75 * ms_per_minute));
    try std.testing.expectEqualStrings("12.3h", try formatDuration(arena, 740 * ms_per_minute));
    try std.testing.expectEqualStrings("$0.00", try formatMoney(arena, 0));
    try std.testing.expectEqualStrings("$0.0050", try formatMoney(arena, 0.005));
    try std.testing.expectEqualStrings("$1.61", try formatMoney(arena, 1.6075));
    try std.testing.expectEqualStrings("$323.2", try formatMoney(arena, 323.2));
    try std.testing.expectEqualStrings("50%", try formatPercent(arena, 0.5));
    try std.testing.expectEqualStrings("13%", try formatPercent(arena, 0.125));
}

fn dateTimeTest() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at = try parseDay("2026-12-17") + 15 * ms_per_hour + 4 * ms_per_minute;
    try std.testing.expectEqualStrings("Dec 17, 15:04", try formatDateTime(arena, at));
    try std.testing.expectEqualStrings("2026-12-17 15:04", try formatStamp(arena, at));
}

test "date-time formats use local time" {
    try withZone("XXX3", dateTimeTest);
}

test "zone name comes from TZ" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TZ", "America/Sao_Paulo");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("America/Sao_Paulo", try timezoneName(arena_state.allocator(), &env, 0));
}

fn monthTest() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 2026-12-01 01:00 UTC is 2026-11-30 22:00 in UTC-3 (POSIX XXX3).
    const boundary = try parseDay("2026-11-30") + 22 * ms_per_hour;
    try std.testing.expectEqualStrings("2026-11", try localMonthKey(arena, boundary));
    try std.testing.expectEqualStrings("November spend", try localMonthLabel(arena, boundary));
    const mid = try parseDay("2026-12-20") + 15 * ms_per_hour;
    try std.testing.expectEqualStrings("2026-12", try localMonthKey(arena, mid));
    try std.testing.expectEqualStrings("December spend", try localMonthLabel(arena, mid));
    try std.testing.expectEqual(try parseDay("2026-12-01"), startOfLocalMonth(mid));
}

test "month keys, labels and starts follow the local time zone" {
    try withZone("XXX3", monthTest);
}

fn isoWeekTest() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = try parseDay("2026-06-01");

    // 2026-03-29 is a Sunday and the day Central Europe moves its clocks forward.
    const dst = try isoWeekRange(arena, "2026-03-29", now);
    try std.testing.expectEqualStrings("week 2026-W13", dst.label);
    try std.testing.expectEqualStrings("2026-03-23", try localDayKey(arena, dst.from));
    try std.testing.expectEqual(dst.from, startOfLocalDay(dst.from));
    try std.testing.expectEqualStrings("2026-03-29", try localDayKey(arena, dst.to - 1));
    try std.testing.expectEqualStrings("2026-03-30", try localDayKey(arena, dst.to));
    try std.testing.expectEqual(dst.to, startOfLocalDay(dst.to));
    try std.testing.expectEqual(@as(i64, 7 * ms_per_day - ms_per_hour), dst.to - dst.from);

    // Any day of the week gives the same week; Monday itself is the first day.
    const monday = try isoWeekRange(arena, "2026-03-23", now);
    try std.testing.expectEqual(dst.from, monday.from);
    try std.testing.expectEqual(dst.to, monday.to);

    // The ISO year follows the week's Thursday.
    try std.testing.expectEqualStrings("week 2026-W53", (try isoWeekRange(arena, "2027-01-02", now + 365 * ms_per_day)).label);
    try std.testing.expectEqualStrings("week 2026-W01", (try isoWeekRange(arena, "2025-12-30", now)).label);

    // An unfinished week stops at now.
    const open = try isoWeekRange(arena, "2026-05-28", try parseDay("2026-05-28") + ms_per_hour);
    try std.testing.expectEqual(try parseDay("2026-05-28") + ms_per_hour + 1, open.to);
    try std.testing.expectError(error.InvalidDay, isoWeekRange(arena, "nope", now));
}

test "ISO weeks run Monday to Sunday across a daylight-saving change" {
    try withZone("CET-1CEST,M3.5.0,M10.5.0/3", isoWeekTest);
}
