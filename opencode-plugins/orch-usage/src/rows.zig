//! Row construction and display formatting shared by the provider modules:
//! percent and reset text, timestamp parsing, row-id keys and the per-login
//! `Outcome` every provider returns.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const types = @import("types.zig");

/// What checking one login (or one provider-level source) produced.
pub const Outcome = union(enum) {
    /// Display-ready rows. Allocated in the unit's arena.
    rows: []const types.Row,
    /// Nothing to show and nothing wrong (not set up, not subscribed).
    skip,
    /// Scrubbed, user-facing reason.
    failure: []const u8,
    /// The provider answered 429 (or 503 with `Retry-After`). `providers.zig`
    /// turns this into a cooldown and cached rows.
    rate_limited: RateLimit,

    pub const RateLimit = struct {
        /// The server's `Retry-After`, as a delay; null when it gave none.
        delay_ms: ?i64 = null,
    };
};

// ---------------------------------------------------------------------------
// Percent and time text
// ---------------------------------------------------------------------------

pub fn clampPercent(percent: f64) f64 {
    return std.math.clamp(percent, 0, 100);
}

/// "42% left".
pub fn percentLeftText(arena: Allocator, percent_remaining: f64) Allocator.Error![]const u8 {
    const rounded: i64 = @intFromFloat(@round(clampPercent(percent_remaining)));
    return arena.print("{d}% left", .{rounded});
}

/// A span as "3h 12m", "2d 5h", "42m" or "<1m"; rounded up to the minute.
pub fn durationText(arena: Allocator, span_ms: i64) Allocator.Error![]const u8 {
    if (span_ms <= 0) return "<1m";
    const total_minutes = @divTrunc(span_ms + std.time.ms_per_min - 1, std.time.ms_per_min);
    const days = @divTrunc(total_minutes, 24 * 60);
    const hours = @divTrunc(@mod(total_minutes, 24 * 60), 60);
    const minutes = @mod(total_minutes, 60);
    if (days > 0) return arena.print("{d}d {d}h", .{ days, hours });
    if (hours > 0) return arena.print("{d}h {d}m", .{ hours, minutes });
    return arena.print("{d}m", .{minutes});
}

/// "resets in 3h 12m" relative to `now_ms`; "" without a reset time.
pub fn resetsInText(arena: Allocator, resets_at_ms: ?i64, now_ms: i64) Allocator.Error![]const u8 {
    const at = resets_at_ms orelse return "";
    if (at - now_ms <= 0) return "resets now";
    return arena.print("resets in {s}", .{try durationText(arena, at - now_ms)});
}

pub fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn digits(text: []const u8, start: usize, len: usize) ?i64 {
    if (start + len > text.len) return null;
    return std.fmt.parseInt(i64, text[start..][0..len], 10) catch null;
}

/// Parse an RFC 3339 timestamp (`2026-12-18T20:00:00.123Z`, `...+02:00`) to
/// epoch milliseconds. Null for anything else, including impossible dates.
pub fn parseIsoMs(text: []const u8) ?i64 {
    if (text.len < 20) return null;
    const year = digits(text, 0, 4) orelse return null;
    if (text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't' and text[10] != ' ')) return null;
    const month = digits(text, 5, 2) orelse return null;
    const day = digits(text, 8, 2) orelse return null;
    const hour = digits(text, 11, 2) orelse return null;
    if (text[13] != ':') return null;
    const minute = digits(text, 14, 2) orelse return null;
    if (text[16] != ':') return null;
    const second = digits(text, 17, 2) orelse return null;
    if (month < 1 or month > 12 or day < 1 or hour > 23 or minute > 59 or second > 60) return null;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const month_days = [_]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > month_days[@intCast(month - 1)]) return null;

    var index: usize = 19;
    var millis: i64 = 0;
    if (text[index] == '.') {
        index += 1;
        var scale: i64 = 100;
        const fraction_start = index;
        while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {
            if (scale > 0) millis += @as(i64, text[index] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
        if (index == fraction_start) return null;
    }
    if (index >= text.len) return null;
    var offset_minutes: i64 = 0;
    switch (text[index]) {
        'Z', 'z' => if (index + 1 != text.len) return null,
        '+', '-' => {
            if (index + 6 != text.len or text[index + 3] != ':') return null;
            const offset_hour = digits(text, index + 1, 2) orelse return null;
            const offset_minute = digits(text, index + 4, 2) orelse return null;
            if (offset_hour > 23 or offset_minute > 59) return null;
            offset_minutes = offset_hour * 60 + offset_minute;
            if (text[index] == '-') offset_minutes = -offset_minutes;
        },
        else => return null,
    }
    const days = daysFromCivil(year, month, day);
    const seconds = days * 86400 + hour * 3600 + minute * 60 + second - offset_minutes * 60;
    return seconds * 1000 + millis;
}

// ---------------------------------------------------------------------------
// Keys and labels
// ---------------------------------------------------------------------------

/// Lower-case text with `_` for runs of anything else: "Claude/GPT" -> "claude_gpt".
pub fn keySlug(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_separator = false;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            if (pending_separator and out.items.len > 0) try out.append(arena, '_');
            pending_separator = false;
            try out.append(arena, std.ascii.toLower(byte));
        } else {
            pending_separator = true;
        }
    }
    return out.toOwnedSlice(arena);
}

fn sanitizeId(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, id.len);
    for (id, out) |byte, *slot| {
        slot.* = if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') byte else '_';
    }
    return out;
}

/// The row-id key of a credential: its whole id with every character outside
/// `[A-Za-z0-9_-]` replaced by `_`. It depends on that credential alone, so
/// adding or removing other logins never renames an existing row.
pub fn credentialKey(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return sanitizeId(arena, id);
}

/// The last `max` characters of `key`, for naming a login in a message.
pub fn shortTail(key: []const u8, max: usize) []const u8 {
    return if (key.len > max) key[key.len - max ..] else key;
}

/// A credential label that names the account, or null for the generic labels
/// OpenCode assigns when the user never named the login, and for a label that
/// holds an email address anywhere in it (`me@example.com (Pro)`): an email is
/// personal and is never shown or stored.
pub fn aliasOf(label: []const u8, provider_name: []const u8) ?[]const u8 {
    const alias = mem.trim(u8, label, " \t\r\n");
    if (alias.len == 0) return null;
    if (safeAccount(alias) == null) return null;
    const generic = [_][]const u8{ "default", "oauth", "api key", "openai", "anthropic", "claude" };
    for (generic) |name| if (std.ascii.eqlIgnoreCase(alias, name)) return null;
    if (std.ascii.eqlIgnoreCase(alias, provider_name)) return null;
    return alias;
}

// ---------------------------------------------------------------------------
// Emails: never shown, never stored
// ---------------------------------------------------------------------------

/// Text that stands in for an email address.
pub const email_placeholder = "[email]";

pub const EmailSpan = struct { start: usize, end: usize };

/// Bytes allowed around the `@` of an address. Anything non-ASCII counts, so
/// internationalised addresses are caught too; over-matching only costs a label.
fn isEmailByte(byte: u8, in_domain: bool) bool {
    if (byte >= 0x80 or std.ascii.isAlphanumeric(byte)) return true;
    return if (in_domain) byte == '.' or byte == '-' else mem.findScalar(u8, "._%+-'", byte) != null;
}

/// The first `local@domain` at or after `from`: at least one local byte, one
/// domain byte and a domain that holds a letter or digit.
pub fn findEmail(text: []const u8, from: usize) ?EmailSpan {
    var at = from;
    while (mem.findScalarPos(u8, text, at, '@')) |sign| {
        at = sign + 1;
        var start = sign;
        while (start > from and isEmailByte(text[start - 1], false)) start -= 1;
        var end = sign + 1;
        while (end < text.len and isEmailByte(text[end], true)) end += 1;
        // A sentence's full stop after the address is not part of it.
        while (end > sign + 1 and (text[end - 1] == '.' or text[end - 1] == '-')) end -= 1;
        if (start == sign or end == sign + 1) continue;
        var has_alnum = false;
        for (text[sign + 1 .. end]) |byte| has_alnum = has_alnum or byte >= 0x80 or std.ascii.isAlphanumeric(byte);
        if (has_alnum) return .{ .start = start, .end = end };
    }
    return null;
}

pub fn containsEmail(text: []const u8) bool {
    return findEmail(text, 0) != null;
}

/// `text` with every email address replaced by `[email]`; `text` itself when it has none.
pub fn redactEmails(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var found = findEmail(text, 0) orelse return text;
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    while (true) {
        try out.appendSlice(arena, text[copied..found.start]);
        try out.appendSlice(arena, email_placeholder);
        copied = found.end;
        found = findEmail(text, copied) orelse break;
    }
    try out.appendSlice(arena, text[copied..]);
    return out.toOwnedSlice(arena);
}

/// The central safeguard for account labels: a label that holds an `@` is
/// dropped (null), whoever produced it. Any `@`, not just a whole address, so
/// that this is exactly what `history.purgeStoredEmails` looks for: a stored
/// label it would match again would make every open clean and rewrite the file.
pub fn safeAccount(account: ?[]const u8) ?[]const u8 {
    const text = account orelse return null;
    return if (mem.findScalar(u8, text, '@') != null) null else text;
}

// ---------------------------------------------------------------------------
// Row builders
// ---------------------------------------------------------------------------

pub const RowContext = struct {
    /// Row-id prefix: `<provider_id>` or `<provider_id>.<credential key>`.
    id_prefix: []const u8,
    provider_id: []const u8,
    account: ?[]const u8 = null,
    credential_id: ?[]const u8 = null,
    /// `Row.plan`: the subscription plan, lower-case as the provider reports it.
    plan: []const u8 = "",
    now_ms: i64,
};

pub const PercentSpec = struct {
    key: []const u8,
    label: []const u8,
    window: ?types.Window,
    /// `Row.pool`: "" when the row meters the provider's whole quota.
    pool: []const u8 = "",
    /// Percent left, raw: below 0 when over quota. Clamped only in `value_text`.
    percent_remaining: f64,
    resets_at_ms: ?i64 = null,
};

pub fn rowId(arena: Allocator, context: RowContext, key: []const u8) Allocator.Error![]const u8 {
    return arena.print("{s}.{s}", .{ context.id_prefix, key });
}

pub fn percentRow(arena: Allocator, context: RowContext, spec: PercentSpec) Allocator.Error!types.Row {
    return .{
        .id = try rowId(arena, context, spec.key),
        .provider_id = context.provider_id,
        .account = safeAccount(context.account),
        .credential_id = context.credential_id,
        .plan = context.plan,
        .pool = spec.pool,
        .label = spec.label,
        .window = spec.window,
        .percent_remaining = spec.percent_remaining,
        .resets_at_ms = spec.resets_at_ms,
        .value_text = try percentLeftText(arena, spec.percent_remaining),
        .detail_text = try resetsInText(arena, spec.resets_at_ms, context.now_ms),
    };
}

/// A row without a percent: a balance or a status line.
pub fn textRow(
    arena: Allocator,
    context: RowContext,
    key: []const u8,
    label: []const u8,
    window: ?types.Window,
    value_text: []const u8,
) Allocator.Error!types.Row {
    return .{
        .id = try rowId(arena, context, key),
        .provider_id = context.provider_id,
        .account = safeAccount(context.account),
        .credential_id = context.credential_id,
        .plan = context.plan,
        .label = label,
        .window = window,
        .value_text = value_text,
    };
}

/// A deep copy of `row` in `arena`.
pub fn cloneRow(arena: Allocator, row: types.Row) Allocator.Error!types.Row {
    var copy = row;
    copy.id = try arena.dupe(u8, row.id);
    copy.provider_id = try arena.dupe(u8, row.provider_id);
    copy.account = if (safeAccount(row.account)) |account| try arena.dupe(u8, account) else null;
    if (row.credential_id) |id| copy.credential_id = try arena.dupe(u8, id);
    copy.pool = try arena.dupe(u8, row.pool);
    copy.plan = try arena.dupe(u8, row.plan);
    copy.label = try arena.dupe(u8, row.label);
    copy.value_text = try arena.dupe(u8, row.value_text);
    copy.detail_text = try arena.dupe(u8, row.detail_text);
    return copy;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseIsoMs handles offsets, fractions and bad input" {
    try testing.expectEqual(@as(?i64, 0), parseIsoMs("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_000), parseIsoMs("2025-12-18T20:00:00Z"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_123), parseIsoMs("2025-12-18T20:00:00.123456+00:00"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_000), parseIsoMs("2025-12-18T22:00:00+02:00"));
    try testing.expectEqual(@as(?i64, 1_766_088_000_000), parseIsoMs("2025-12-18T15:30:00-04:30"));
    try testing.expectEqual(@as(?i64, 951_782_400_000), parseIsoMs("2000-02-29T00:00:00Z"));
    try testing.expect(parseIsoMs("2001-02-29T00:00:00Z") == null);
    try testing.expect(parseIsoMs("2025-13-01T00:00:00Z") == null);
    try testing.expect(parseIsoMs("2025-12-18T20:00:00") == null);
    try testing.expect(parseIsoMs("tomorrow") == null);
}

test "resets and percent text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const now: i64 = 1_000_000_000;
    try testing.expectEqualStrings("", try resetsInText(arena, null, now));
    try testing.expectEqualStrings("resets now", try resetsInText(arena, now - 5, now));
    try testing.expectEqualStrings("resets in 1m", try resetsInText(arena, now + 1, now));
    try testing.expectEqualStrings("resets in 42m", try resetsInText(arena, now + 42 * 60_000, now));
    try testing.expectEqualStrings("resets in 3h 12m", try resetsInText(arena, now + (3 * 60 + 12) * 60_000, now));
    try testing.expectEqualStrings("resets in 2d 5h", try resetsInText(arena, now + (53 * 60) * 60_000, now));
    try testing.expectEqualStrings("42% left", try percentLeftText(arena, 41.6));
    try testing.expectEqualStrings("0% left", try percentLeftText(arena, -4));
}

test "credential keys depend on one credential only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("con_01HABCDEFGH", try credentialKey(arena, "con_01HABCDEFGH"));
    try testing.expectEqualStrings("a_b_c-d", try credentialKey(arena, "a.b/c-d"));
    try testing.expectEqualStrings("EFGH", shortTail("con_01HABCDEFGH", 4));
    try testing.expectEqualStrings("claude_gpt", try keySlug(arena, "Claude/GPT"));
}

test "aliasOf drops generic labels" {
    try testing.expect(aliasOf("default", "OpenAI") == null);
    try testing.expect(aliasOf(" OpenAI ", "OpenAI") == null);
    try testing.expectEqualStrings("Work", aliasOf(" Work ", "OpenAI").?);
}

test "aliasOf never returns an email, alone or inside a longer label" {
    try testing.expect(aliasOf("me@example.com", "OpenAI") == null);
    try testing.expect(aliasOf("me@example.com (Pro)", "OpenAI") == null);
    try testing.expect(aliasOf("Work: first.last+tag@sub.example.com", "OpenAI") == null);
    // Any `@` counts, the same rule as the stored-email purge.
    try testing.expect(aliasOf("Team @ home", "OpenAI") == null);
    try testing.expect(safeAccount("Team @ home") == null);
}

test "emails are found and redacted wherever they sit in the text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(containsEmail("a@b.co"));
    try testing.expect(containsEmail("see (me@example.com)."));
    try testing.expect(!containsEmail("no address here"));
    try testing.expect(!containsEmail("@scope/pkg and a @ b"));
    try testing.expectEqualStrings("nothing to do", try redactEmails(arena, "nothing to do"));
    try testing.expectEqualStrings("[email] (Pro)", try redactEmails(arena, "me@example.com (Pro)"));
    try testing.expectEqualStrings("a [email] b, [email].", try redactEmails(arena, "a x.y@example.com b, other@example.org."));
    try testing.expect(safeAccount("me@example.com") == null);
    try testing.expectEqualStrings("Plus", safeAccount("Plus").?);
    try testing.expect(safeAccount(null) == null);
}

test "rows never carry an account that holds an email" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const leaky: RowContext = .{ .id_prefix = "p", .provider_id = "p", .account = "me@example.com (Pro)", .now_ms = 0 };
    const percent = try percentRow(arena, leaky, .{ .key = "weekly", .label = "Weekly", .window = .weekly, .percent_remaining = 50 });
    try testing.expect(percent.account == null);
    const text = try textRow(arena, leaky, "status", "Status", null, "ok");
    try testing.expect(text.account == null);
    const copy = try cloneRow(arena, .{ .id = "p.x", .provider_id = "p", .account = "me@example.com", .label = "L", .value_text = "v" });
    try testing.expect(copy.account == null);
}
