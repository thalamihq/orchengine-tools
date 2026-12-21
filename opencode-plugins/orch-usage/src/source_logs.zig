//! Shared plumbing for the local usage-log sources (Claude Code, Antigravity): finding the
//! recent JSONL files, reading one into scratch memory, parsing ISO timestamps, and merging
//! repeated lines of one API message into one `types.Message`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");

/// Messages with `since_ms <= time_ms < until_ms` (UTC epoch milliseconds).
pub const Range = struct {
    since_ms: i64,
    until_ms: i64,
};

const max_file_bytes = 256 * 1024 * 1024;

/// Paths (under `root`) of the files named `*<suffix>` modified at or after `since_ms`, sorted.
/// A missing or unreadable root yields none. Files that were last written before `since_ms`
/// cannot hold a message from the range, so they are never opened.
pub fn recentFiles(scratch: Allocator, arena: Allocator, io: Io, root: []const u8, suffix: []const u8, since_ms: i64) ![]const []const u8 {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var walker = try dir.walk(scratch);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file or !mem.endsWith(u8, entry.basename, suffix)) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        if (stat.mtime.toMilliseconds() < since_ms) continue;
        try paths.append(arena, try Io.Dir.path.join(arena, &.{ root, entry.path }));
    }
    mem.sort([]const u8, paths.items, {}, pathLess);
    return paths.items;
}

fn pathLess(_: void, a: []const u8, b: []const u8) bool {
    return mem.order(u8, a, b) == .lt;
}

/// The whole file in `scratch` memory; the caller frees it.
pub fn readFile(scratch: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, scratch, .limited(max_file_bytes));
}

/// UTC epoch milliseconds of `YYYY-MM-DDTHH:MM:SS[.fff]Z`, or null for anything else.
pub fn parseIsoMs(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    const millis = fractionMs(text[19..]) orelse return null;
    const days = daysFromCivil(year, month, day);
    return ((days * 24 + hour) * 60 + minute) * 60_000 + second * 1000 + millis;
}

fn digits(text: []const u8) ?i64 {
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Milliseconds of an optional `.fff…` fraction before the closing `Z`.
fn fractionMs(rest: []const u8) ?i64 {
    if (rest.len == 0 or rest[rest.len - 1] != 'Z') return null;
    const body = rest[0 .. rest.len - 1];
    if (body.len == 0) return 0;
    if (body[0] != '.' or body.len == 1) return null;
    var millis: i64 = 0;
    var scale: i64 = 100;
    for (body[1..]) |char| {
        if (!std.ascii.isDigit(char)) return null;
        millis += @as(i64, char - '0') * scale;
        scale = @divTrunc(scale, 10);
    }
    return millis;
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's algorithm).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const shifted = if (month <= 2) year - 1 else year;
    const era = @divFloor(shifted, 400);
    const year_of_era = shifted - era * 400;
    const month_index = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_index + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

const effort_suffixes = [_][]const u8{ "-xhigh", "-high", "-medium", "-low", "-max", "-tiered" };

/// A model id without the reasoning-effort (and `-tiered`) suffixes the Antigravity CLI appends:
/// `gemini-4-neon-low` is `gemini-4-neon`, `claude-sonnet-5-5-high` is `claude-sonnet-5-5`.
pub fn stripEffort(model: []const u8) []const u8 {
    var name = model;
    var again = true;
    while (again) {
        again = false;
        for (effort_suffixes) |suffix| {
            if (name.len > suffix.len and mem.endsWith(u8, name, suffix)) {
                name = name[0 .. name.len - suffix.len];
                again = true;
            }
        }
    }
    return name;
}

/// Collects messages by a key, merging repeats: one API message is logged once per content
/// block, each line repeating the usage (streamed counts only grow), so a repeat keeps the
/// largest counts and the latest time.
pub const Collector = struct {
    messages: std.ArrayList(types.Message) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,

    /// `key` and the strings of `message` may be transient: they are copied when first seen.
    pub fn add(self: *Collector, arena: Allocator, key: []const u8, message: types.Message) !void {
        if (self.index.get(key)) |position| {
            merge(&self.messages.items[position], message);
            return;
        }
        var owned = message;
        owned.id = try arena.dupe(u8, message.id);
        owned.session_id = try arena.dupe(u8, message.session_id);
        owned.model_id = try arena.dupe(u8, message.model_id);
        try self.index.put(arena, try arena.dupe(u8, key), self.messages.items.len);
        try self.messages.append(arena, owned);
    }

    /// The messages inside `range`, oldest first.
    pub fn finish(self: *Collector, range: Range) []types.Message {
        var kept: usize = 0;
        for (self.messages.items) |message| {
            if (message.time_ms < range.since_ms or message.time_ms >= range.until_ms) continue;
            self.messages.items[kept] = message;
            kept += 1;
        }
        const list = self.messages.items[0..kept];
        mem.sort(types.Message, list, {}, byTime);
        return list;
    }
};

fn merge(into: *types.Message, other: types.Message) void {
    into.time_ms = @max(into.time_ms, other.time_ms);
    into.tokens.input = @max(into.tokens.input, other.tokens.input);
    into.tokens.output = @max(into.tokens.output, other.tokens.output);
    into.tokens.cache_read = @max(into.tokens.cache_read, other.tokens.cache_read);
    into.tokens.cache_write = @max(into.tokens.cache_write, other.tokens.cache_write);
    into.tokens.cache_write_1h = @max(into.tokens.cache_write_1h, other.tokens.cache_write_1h);
}

fn byTime(_: void, a: types.Message, b: types.Message) bool {
    return a.time_ms < b.time_ms;
}

pub fn isAllZero(tokens: types.Tokens) bool {
    return tokens.input == 0 and tokens.output == 0 and tokens.cache_read == 0 and tokens.cache_write == 0;
}

test "ISO timestamps parse to epoch milliseconds" {
    try std.testing.expectEqual(@as(?i64, 1_700_000_000_000), parseIsoMs("2023-11-14T22:13:20Z"));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000_123), parseIsoMs("2023-11-14T22:13:20.123Z"));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000_500), parseIsoMs("2023-11-14T22:13:20.5Z"));
    try std.testing.expectEqual(@as(?i64, 0), parseIsoMs("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 951_782_400_000), parseIsoMs("2000-02-29T00:00:00Z"));
    try std.testing.expect(parseIsoMs("2023-11-14 22:13:20Z") == null);
    try std.testing.expect(parseIsoMs("2023-13-14T22:13:20Z") == null);
    try std.testing.expect(parseIsoMs("2023-11-14T22:13:20+01:00") == null);
}

test "effort suffixes are stripped" {
    try std.testing.expectEqualStrings("gemini-4-hydrogen", stripEffort("gemini-4-hydrogen-medium"));
    try std.testing.expectEqualStrings("gemini-4-neon", stripEffort("gemini-4-neon-low"));
    try std.testing.expectEqualStrings("claude-sonnet-5-5", stripEffort("claude-sonnet-5-5-high"));
    try std.testing.expectEqualStrings("gemini-4-hydrogen", stripEffort("gemini-4-hydrogen-tiered-high"));
    try std.testing.expectEqualStrings("claude-opus-5-5", stripEffort("claude-opus-5-5-xhigh"));
    try std.testing.expectEqualStrings("gemini-4-neon", stripEffort("gemini-4-neon"));
    try std.testing.expectEqualStrings("-low", stripEffort("-low"));
}

test "repeated lines of one message keep the largest counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var collector: Collector = .{};
    const first: types.Message = .{ .id = "m", .session_id = "s", .time_ms = 10, .provider_id = "anthropic", .model_id = "x", .tokens = .{ .input = 5, .output = 1 } };
    var second = first;
    second.time_ms = 20;
    second.tokens.output = 9;
    try collector.add(arena, "m|r", first);
    try collector.add(arena, "m|r", second);
    const list = collector.finish(.{ .since_ms = 0, .until_ms = 100 });
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 20), list[0].time_ms);
    try std.testing.expectEqual(@as(u64, 9), list[0].tokens.output);
    try std.testing.expectEqual(@as(usize, 0), collector.finish(.{ .since_ms = 21, .until_ms = 100 }).len);
}
