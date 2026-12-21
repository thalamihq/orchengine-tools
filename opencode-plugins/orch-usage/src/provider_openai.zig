//! OpenAI (ChatGPT Plus/Pro/Business) quota, one row set per login.
//!
//! Source: `GET https://chatgpt.com/backend-api/wham/usage` with the login's
//! OAuth access token (`opencode-plugins/opencode-quota/src/lib/openai.ts`).
//!
//! Credentials: integration ids `openai`, `codex`, `chatgpt`. `value` fields
//! used: `type` (`oauth` | `key`/`api`), `access` (bearer token), `expires`
//! (epoch ms), `accountId` (also read from the JWT claim
//! `https://api.openai.com/auth`.`chatgpt_account_id`), `methodID`.
//!
//! Row ids: `openai.<credential key>.<key>` where the credential key is the
//! whole `Credential.id` made id-safe (`rows.credentialKey`), so it depends on
//! that login alone, and `<key>` is one of `five_hour`, `weekly`, `monthly`,
//! `code_review`, `codex_credits`, `status`. Every row carries `credential_id`
//! and an empty `pool` (each row meters the login's whole ChatGPT quota).
//! `plan` is the lower-cased raw `plan_type` (`plus`, `pro`, `team`, `go`, ...);
//! `account` is the pretty label.
//!
//! The binary never refreshes tokens: an expired or rejected token becomes a
//! failure telling the user to open OpenCode.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");
const types = @import("types.zig");

pub const provider_id = "openai";
pub const provider_name = "OpenAI";
pub const usage_url = "https://chatgpt.com/backend-api/wham/usage";
pub const integration_ids = [_][]const u8{ "openai", "codex", "chatgpt" };
/// OpenCode 2's "Sign in with ChatGPT": its token is scoped to api.openai.com
/// and the usage endpoint rejects it, so it only gets a status row.
const token_sharing_method_id = "chatgpt-token-sharing";

pub fn handles(integration_id: []const u8) bool {
    for (integration_ids) |id| if (mem.eql(u8, id, integration_id)) return true;
    return false;
}

pub const Login = union(enum) {
    token_sharing,
    api_key,
    oauth: Oauth,
    /// The credential cannot be queried; the text says why.
    unusable: []const u8,

    pub const Oauth = struct {
        access: []const u8,
        account_id: ?[]const u8,
        expires_ms: ?i64,
    };
};

pub fn classify(arena: Allocator, cred: types.Credential) Allocator.Error!Login {
    switch (http.credentialMethod(cred.value)) {
        .key => return .api_key,
        .other => return .{ .unusable = "login has no ChatGPT sign-in" },
        .oauth => {},
    }
    if (http.credentialStr(cred.value, "methodID")) |method| {
        if (mem.eql(u8, method, token_sharing_method_id)) return .token_sharing;
    }
    const access = http.credentialStr(cred.value, "access") orelse
        return .{ .unusable = "login has no access token, sign in again" };
    const account_id = try jwtAccountId(arena, access) orelse http.credentialStr(cred.value, "accountId");
    const expires_ms: ?i64 = if (http.credentialNum(cred.value, "expires")) |expires| http.checkedInt(expires) else null;
    return .{ .oauth = .{ .access = access, .account_id = account_id, .expires_ms = expires_ms } };
}

/// `chatgpt_account_id` from the access token's JWT payload, if it has one.
fn jwtAccountId(arena: Allocator, token: []const u8) Allocator.Error!?[]const u8 {
    var parts = mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return null;
    const payload = parts.next() orelse return null;
    if (parts.next() == null or parts.next() != null) return null;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(payload) catch return null;
    const json = try arena.alloc(u8, size);
    decoder.decode(json, payload) catch return null;
    const value = try http.parseJson(arena, json) orelse return null;
    const auth = http.get(value, "https://api.openai.com/auth") orelse return null;
    return http.str(auth, "chatgpt_account_id");
}

/// Check one login.
pub fn fetchLogin(arena: Allocator, client: *std.http.Client, cred: types.Credential, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    const context = try baseContext(arena, cred, now_ms);
    switch (try classify(arena, cred)) {
        .token_sharing => return statusOutcome(arena, context, "ChatGPT quota unavailable for Sign in with ChatGPT"),
        .api_key => return statusOutcome(arena, context, "ChatGPT quota unavailable for API key"),
        .unusable => |reason| return .{ .failure = reason },
        .oauth => |login| {
            if (login.expires_ms) |expires| {
                if (expires <= now_ms) return .{ .failure = http.login_expired_text };
            }
            const bearer = try arena.print("Bearer {s}", .{login.access});
            var headers: std.ArrayList(std.http.Header) = .empty;
            try headers.append(arena, .{ .name = "Authorization", .value = bearer });
            try headers.append(arena, .{ .name = "Accept", .value = "application/json" });
            try headers.append(arena, .{ .name = "User-Agent", .value = "orch-usage/1" });
            if (login.account_id) |account_id| {
                try headers.append(arena, .{ .name = "ChatGPT-Account-Id", .value = account_id });
            }
            const reply = http.send(arena, client, .{ .url = usage_url, .headers = headers.items }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failure = http.sendFailureText(err) },
            };
            if (!reply.ok()) return http.failureOutcome(arena, provider_name, reply, now_ms);
            const alias = rows_mod.aliasOf(cred.label, provider_name);
            const rows = parseUsage(arena, reply.body, context, alias) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidJson => return .{ .failure = "OpenAI returned a reply that is not JSON" },
                error.NoQuotaData => return .{ .failure = "OpenAI returned no quota data" },
            };
            return .{ .rows = rows };
        },
    }
}

fn baseContext(arena: Allocator, cred: types.Credential, now_ms: i64) Allocator.Error!rows_mod.RowContext {
    return .{
        .id_prefix = try arena.print("{s}.{s}", .{ provider_id, try rows_mod.credentialKey(arena, cred.id) }),
        .provider_id = provider_id,
        .credential_id = cred.id,
        .now_ms = now_ms,
    };
}

fn statusOutcome(arena: Allocator, context: rows_mod.RowContext, text: []const u8) Allocator.Error!rows_mod.Outcome {
    const row = try rows_mod.textRow(arena, context, "status", "Status", null, text);
    const out = try arena.alloc(types.Row, 1);
    out[0] = row;
    return .{ .rows = out };
}

const WindowKind = enum { hourly, weekly, monthly };

const WindowValue = struct {
    percent_remaining: f64,
    resets_at_ms: ?i64,

    fn eql(a: WindowValue, b: WindowValue) bool {
        return a.percent_remaining == b.percent_remaining and a.resets_at_ms == b.resets_at_ms;
    }
};

/// Both month lengths ChatGPT reports: an average month (2628000 s) and an
/// exact 30-day month (2592000 s, the Go plan's only window).
fn kindForDuration(seconds: f64) ?WindowKind {
    if (seconds == 18000) return .hourly;
    if (seconds == 604800) return .weekly;
    if (seconds == 2592000 or seconds == 2628000) return .monthly;
    return null;
}

fn positiveSeconds(window: std.json.Value, key: []const u8) ?f64 {
    const seconds = http.num(window, key) orelse return null;
    return if (seconds > 0) seconds else null;
}

/// `reset_at` (epoch seconds) when set, else `reset_after_seconds` from now.
fn resetsAtMs(window: std.json.Value, now_ms: i64) ?i64 {
    if (positiveSeconds(window, "reset_at")) |at| return http.checkedInt(at * 1000);
    if (positiveSeconds(window, "reset_after_seconds")) |after| {
        const after_ms = http.checkedInt(after * 1000) orelse return null;
        return now_ms +| after_ms;
    }
    return null;
}

const PercentField = enum { used_percent, remaining_percent };

fn parseWindowValue(window: ?std.json.Value, now_ms: i64, field: PercentField) ?WindowValue {
    const value = window orelse return null;
    if (http.asObject(value) == null) return null;
    const percent = http.num(value, @tagName(field)) orelse return null;
    return .{
        .percent_remaining = if (field == .used_percent) 100 - percent else percent,
        .resets_at_ms = resetsAtMs(value, now_ms),
    };
}

fn isCreditBalance(text: []const u8) bool {
    const dot = mem.findScalar(u8, text, '.');
    const whole = if (dot) |d| text[0..d] else text;
    if (whole.len == 0 or (whole.len > 1 and whole[0] == '0')) return false;
    for (whole) |byte| if (!std.ascii.isDigit(byte)) return false;
    if (dot) |d| {
        const fraction = text[d + 1 ..];
        if (fraction.len == 0) return false;
        for (fraction) |byte| if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

fn planLabel(arena: Allocator, plan_type: ?[]const u8) Allocator.Error!?[]const u8 {
    const plan = plan_type orelse return null;
    const lower = try std.ascii.allocLowerString(arena, plan);
    if (mem.eql(u8, lower, "team") or mem.eql(u8, lower, "business")) return "Business";
    if (mem.find(u8, lower, "pro") != null) return "Pro";
    if (mem.find(u8, lower, "plus") != null) return "Plus";
    return try http.scrub(arena, plan, &.{}, 32);
}

fn accountLabel(arena: Allocator, alias: ?[]const u8, plan: ?[]const u8) Allocator.Error!?[]const u8 {
    if (alias) |name| {
        // "Plus" for a login the user named after its plan, not "Plus (Plus)".
        if (plan) |label| {
            if (std.ascii.eqlIgnoreCase(name, label)) return name;
            return try arena.print("{s} ({s})", .{ name, label });
        }
        return name;
    }
    return plan;
}

pub const ParseError = error{ InvalidJson, NoQuotaData, OutOfMemory };

/// Parse a usage reply into rows. `context` carries the row-id prefix and the
/// credential; `alias` is the login's user-chosen label, if any. Pure.
pub fn parseUsage(arena: Allocator, body: []const u8, context: rows_mod.RowContext, alias: ?[]const u8) ParseError![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    if (http.asObject(root) == null) return error.InvalidJson;
    const now_ms = context.now_ms;

    var windows: [3]?WindowValue = .{ null, null, null };
    var conflicting: [3]bool = .{ false, false, false };
    const rate_limit = http.get(root, "rate_limit");
    for ([_][]const u8{ "primary_window", "secondary_window" }) |name| {
        const window = if (rate_limit) |limit| http.get(limit, name) else null;
        const parsed = parseRateLimitWindow(window, now_ms) orelse continue;
        const index = @backingInt(parsed.kind);
        if (conflicting[index]) continue;
        if (windows[index]) |existing| {
            // Two windows of the same duration that disagree are both dropped
            // instead of guessing.
            if (!existing.eql(parsed.value)) {
                windows[index] = null;
                conflicting[index] = true;
            }
        } else {
            windows[index] = parsed.value;
        }
    }
    const spend = if (http.get(root, "spend_control")) |control| http.get(control, "individual_limit") else null;
    if (windows[@backingInt(WindowKind.monthly)] == null) {
        windows[@backingInt(WindowKind.monthly)] = parseWindowValue(spend, now_ms, .remaining_percent);
    }
    const review = if (http.get(root, "code_review_rate_limit")) |limit| http.get(limit, "primary_window") else null;
    const code_review = parseWindowValue(review, now_ms, .used_percent);

    const credits = http.get(root, "credits");
    const credits_text: ?[]const u8 = if (credits) |value| try creditsText(arena, value) else null;

    var any_window = code_review != null;
    for (windows) |window| any_window = any_window or window != null;
    if (!any_window and credits_text == null) return error.NoQuotaData;

    const plan = try planLabel(arena, http.str(root, "plan_type"));
    var with_account = context;
    with_account.account = try accountLabel(arena, alias, plan);
    if (http.str(root, "plan_type")) |raw| {
        with_account.plan = try std.ascii.allocLowerString(arena, try http.scrub(arena, raw, &.{}, 32));
    }

    var out: std.ArrayList(types.Row) = .empty;
    const slots = [_]struct { kind: WindowKind, key: []const u8, label: []const u8, window: types.Window }{
        .{ .kind = .hourly, .key = "five_hour", .label = "5h", .window = .five_hour },
        .{ .kind = .weekly, .key = "weekly", .label = "Weekly", .window = .weekly },
        .{ .kind = .monthly, .key = "monthly", .label = "Monthly", .window = .monthly },
    };
    for (slots) |slot| {
        const value = windows[@backingInt(slot.kind)] orelse continue;
        try out.append(arena, try rows_mod.percentRow(arena, with_account, .{
            .key = slot.key,
            .label = slot.label,
            .window = slot.window,
            .percent_remaining = value.percent_remaining,
            .resets_at_ms = value.resets_at_ms,
        }));
    }
    if (code_review) |value| {
        try out.append(arena, try rows_mod.percentRow(arena, with_account, .{
            .key = "code_review",
            .label = "Code review",
            .window = .other,
            .percent_remaining = value.percent_remaining,
            .resets_at_ms = value.resets_at_ms,
        }));
    }
    if (credits_text) |text| {
        try out.append(arena, try rows_mod.textRow(arena, with_account, "codex_credits", "Codex credits", .other, text));
    }
    return out.toOwnedSlice(arena);
}

fn parseRateLimitWindow(window: ?std.json.Value, now_ms: i64) ?struct { kind: WindowKind, value: WindowValue } {
    const value = window orelse return null;
    const duration = http.num(value, "limit_window_seconds") orelse return null;
    const kind = kindForDuration(duration) orelse return null;
    const parsed = parseWindowValue(value, now_ms, .used_percent) orelse return null;
    return .{ .kind = kind, .value = parsed };
}

/// Credits only for an account OpenAI says has them (or unlimited).
fn creditsText(arena: Allocator, credits: std.json.Value) Allocator.Error!?[]const u8 {
    if (http.asObject(credits) == null) return null;
    const unlimited = if (http.get(credits, "unlimited")) |v| v == .bool and v.bool else false;
    const has_credits = if (http.get(credits, "has_credits")) |v| v == .bool and v.bool else false;
    if (!has_credits and !unlimited) return null;
    if (unlimited) return "Unlimited credits";
    if (http.str(credits, "balance")) |balance| {
        if (isCreditBalance(balance)) return try arena.print("{s} credits", .{balance});
    }
    return "No data";
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const test_now_ms: i64 = 1_766_000_000_000;

fn testContext() rows_mod.RowContext {
    return .{ .id_prefix = "openai.abc12345", .provider_id = provider_id, .credential_id = "con_abc12345", .now_ms = test_now_ms };
}

fn findRow(rows: []const types.Row, id: []const u8) ?types.Row {
    for (rows) |row| if (mem.eql(u8, row.id, id)) return row;
    return null;
}

test "plus plan: five hour and weekly windows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,
        \\ "primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_after_seconds":3600,"reset_at":1766003600},
        \\ "secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":200000,"reset_at":1766200000}},
        \\ "code_review_rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":604800,"reset_after_seconds":100,"reset_at":1766000100}},
        \\ "credits":{"has_credits":true,"unlimited":false,"balance":"12.50"}}
    ;
    const rows = try parseUsage(arena, body, testContext(), null);
    try testing.expectEqual(@as(usize, 4), rows.len);

    const five = findRow(rows, "openai.abc12345.five_hour").?;
    try testing.expectEqual(@as(f64, 88), five.percent_remaining.?);
    try testing.expectEqual(types.Window.five_hour, five.window.?);
    try testing.expectEqual(@as(i64, 1_766_003_600_000), five.resets_at_ms.?);
    try testing.expectEqualStrings("88% left", five.value_text);
    try testing.expectEqualStrings("resets in 1h 0m", five.detail_text);
    try testing.expectEqualStrings("Plus", five.account.?);
    try testing.expectEqualStrings("plus", five.plan);
    try testing.expectEqualStrings("con_abc12345", five.credential_id.?);

    const weekly = findRow(rows, "openai.abc12345.weekly").?;
    try testing.expectEqualStrings("60% left", weekly.value_text);
    try testing.expectEqualStrings("resets in 2d 7h", weekly.detail_text);

    const review = findRow(rows, "openai.abc12345.code_review").?;
    try testing.expectEqualStrings("Code review", review.label);
    try testing.expectEqualStrings("resets in 2m", review.detail_text);

    const credits = findRow(rows, "openai.abc12345.codex_credits").?;
    try testing.expectEqualStrings("12.50 credits", credits.value_text);
    try testing.expect(credits.percent_remaining == null);
}

test "go plan month window, alias and reset_after fallback" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"plan_type":"go","rate_limit":{"primary_window":{"used_percent":25.5,"limit_window_seconds":2592000,"reset_after_seconds":86400}}}
    ;
    const rows = try parseUsage(arena, body, testContext(), "Work");
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("openai.abc12345.monthly", rows[0].id);
    try testing.expectEqualStrings("Work (go)", rows[0].account.?);
    try testing.expectEqualStrings("go", rows[0].plan);
    try testing.expectEqual(test_now_ms + 86_400_000, rows[0].resets_at_ms.?);
    try testing.expectEqual(@as(f64, 74.5), rows[0].percent_remaining.?);
    try testing.expectEqualStrings("75% left", rows[0].value_text);
}

test "conflicting duplicate windows are dropped, spend limit fills monthly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"plan_type":"pro","rate_limit":{
        \\ "primary_window":{"used_percent":10,"limit_window_seconds":604800,"reset_at":1766100000},
        \\ "secondary_window":{"used_percent":20,"limit_window_seconds":604800,"reset_at":1766100000}},
        \\ "spend_control":{"individual_limit":{"remaining_percent":70,"reset_at":1766500000}}}
    ;
    const rows = try parseUsage(arena, body, testContext(), null);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("openai.abc12345.monthly", rows[0].id);
    try testing.expectEqualStrings("70% left", rows[0].value_text);
    try testing.expectEqualStrings("Pro", rows[0].account.?);
    try testing.expectEqualStrings("pro", rows[0].plan);
}

test "unlimited credits only, and empty replies" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try parseUsage(arena, "{\"plan_type\":\"business\",\"credits\":{\"unlimited\":true}}", testContext(), null);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("Unlimited credits", rows[0].value_text);
    try testing.expectEqualStrings("Business", rows[0].account.?);
    try testing.expectEqualStrings("business", rows[0].plan);

    try testing.expectError(error.NoQuotaData, parseUsage(arena, "{\"plan_type\":\"plus\",\"rate_limit\":null}", testContext(), null));
    try testing.expectError(error.InvalidJson, parseUsage(arena, "<html>", testContext(), null));
    try testing.expectError(error.InvalidJson, parseUsage(arena, "[]", testContext(), null));
}

test "classify oauth, api key, token sharing and JWT account id" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // header.{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_9"}}.sig
    const payload = "eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdF85In19";
    const token = "aGVhZGVy." ++ payload ++ ".c2ln";
    const oauth_json = try arena.print(
        \\{{"type":"oauth","access":"{s}","refresh":"r","expires":1766999999999,"accountId":"stored"}}
    , .{token});
    const oauth = try classify(arena, .{ .id = "c1", .integration_id = "openai", .value = (try http.parseJson(arena, oauth_json)).? });
    try testing.expectEqualStrings("acct_9", oauth.oauth.account_id.?);
    try testing.expectEqual(@as(i64, 1_766_999_999_999), oauth.oauth.expires_ms.?);

    const key = try classify(arena, .{ .id = "c2", .integration_id = "openai", .value = (try http.parseJson(arena, "{\"type\":\"key\",\"key\":\"sk-x\"}")).? });
    try testing.expect(key == .api_key);

    const sharing = try classify(arena, .{ .id = "c3", .integration_id = "openai", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"t\",\"methodID\":\"chatgpt-token-sharing\"}")).? });
    try testing.expect(sharing == .token_sharing);

    const none = try classify(arena, .{ .id = "c4", .integration_id = "openai", .value = .null });
    try testing.expect(none == .unusable);
}

test "status and expired logins make no request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const key_cred: types.Credential = .{ .id = "con_key00001", .integration_id = "openai", .value = (try http.parseJson(arena, "{\"type\":\"key\",\"key\":\"sk-x\"}")).? };
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    const status = try fetchLogin(arena, &client, key_cred, test_now_ms);
    try testing.expectEqualStrings("openai.con_key00001.status", status.rows[0].id);
    try testing.expectEqualStrings("ChatGPT quota unavailable for API key", status.rows[0].value_text);

    const expired_cred: types.Credential = .{ .id = "con_old", .integration_id = "openai", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"tok\",\"expires\":1000}")).? };
    const expired = try fetchLogin(arena, &client, expired_cred, test_now_ms);
    try testing.expectEqualStrings(http.login_expired_text, expired.failure);
}

test "absurd numbers in a reply or a credential never panic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":1e300},
        \\ "secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":1e300}}}
    ;
    const rows = try parseUsage(arena, body, testContext(), null);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(?i64, null), rows[0].resets_at_ms);
    try testing.expectEqual(@as(?i64, null), rows[1].resets_at_ms);

    const login = try classify(arena, .{ .id = "c1", .integration_id = "openai", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"tok\",\"expires\":1e300}")).? });
    try testing.expectEqual(@as(?i64, null), login.oauth.expires_ms);
}

test "an alias that repeats the plan is shown once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("Plus", (try accountLabel(arena, "Plus", "Plus")).?);
    try testing.expectEqualStrings("plus", (try accountLabel(arena, "plus", "Plus")).?);
    try testing.expectEqualStrings("Work (Plus)", (try accountLabel(arena, "Work", "Plus")).?);
    try testing.expectEqualStrings("Work", (try accountLabel(arena, "Work", null)).?);
    try testing.expectEqualStrings("Plus", (try accountLabel(arena, null, "Plus")).?);
}
