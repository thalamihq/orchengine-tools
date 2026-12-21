//! Anthropic Claude quota, one row set per Claude login.
//!
//! Source: `GET https://api.anthropic.com/api/oauth/usage` with an OAuth access
//! token and `anthropic-beta: oauth-2025-04-20`
//! (`opencode-plugins/opencode-quota/src/lib/anthropic.ts`, `providers/anthropic.ts`).
//!
//! Where the token comes from, per OpenCode credential:
//! - integration `anthropic`, `type: oauth`: the credential's own `value`
//!   (`access`, `expires` epoch ms; `commonAuthPlaceholder: true` marks an auth
//!   plugin's fake token, such a login is skipped);
//! - integrations `claude-code` and `claude-agent` (OpenCode's Claude Agent
//!   runtime, `CLAUDE_CODE_RUNTIME_IDS` in the TypeScript): the credential
//!   holds no token, so it is read, read-only, from Claude Code's own file
//!   `$CLAUDE_CONFIG_DIR/.credentials.json` (default `~/.claude/.credentials.json`),
//!   `{"claudeAiOauth":{"accessToken","expiresAt","subscriptionType",...}}`.
//!   Claude Code owns that token: it is never written or refreshed here, and an
//!   expired one says "open Claude Code". Only one credential reads the file
//!   (the active one, else the first); the rows keep its `credential_id`, which
//!   is how allowance attributes Claude Code burn.
//! - no Claude credential at all, but the file exists (the standalone CLI): the
//!   same file, rows with `credential_id = null`.
//!
//! Row ids: `anthropic.<credential key>.<key>` (the credential key is the whole
//! `Credential.id` made id-safe, `rows.credentialKey`; `claude-code` for the
//! standalone file login) with `<key>` one of `five_hour`, `weekly`,
//! `extra_usage` (Usage Credits, monthly), `weekly_fable`, and, when the reply
//! has them non-null, `weekly_opus` and `weekly_sonnet`. A plan without a
//! 5-hour limit (Ultra) or weekly limit (Enterprise) has no such row. `pool` is
//! the model bucket (`weekly_fable`, `weekly_opus`, `weekly_sonnet`) for those
//! rows and empty otherwise. Percentages use `utilization_precise` (and
//! `percent_precise` in `limits`) when the reply has it, else the rounded one. The account is
//! the login's alias, else the capitalised `subscriptionType` (`Max`); `plan` is
//! `subscriptionType` lower-cased (`pro`, `max`), refined by `rateLimitTier`
//! to `max_5x` / `max_20x` for Max, empty when the credential does not say.
//!
//! The binary never refreshes tokens. Not ported: the Claude CLI probe
//! (`claude auth status --json`), the macOS Keychain, and the in-process 429
//! cooldown (this process is stateless). `CLAUDE_CONFIG_DIR` is honoured
//! although the TypeScript only reads `~/.claude`, because Claude Code does.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");
const types = @import("types.zig");

pub const provider_id = "anthropic";
pub const provider_name = "Claude";
pub const usage_url = "https://api.anthropic.com/api/oauth/usage";
const beta_header = "oauth-2025-04-20";
/// Row-id key of the login that only exists as Claude Code's credentials file.
const standalone_key = "claude-code";
const credentials_file_name = ".credentials.json";
const claude_code_expired_text = "login expired — open Claude Code to refresh it";

/// OpenCode integrations whose Claude quota is Claude Code's own login.
const claude_code_ids = [_][]const u8{ "claude-code", "claude-agent" };
pub const integration_ids = [_][]const u8{"anthropic"} ++ claude_code_ids;

pub fn handles(integration_id: []const u8) bool {
    for (integration_ids) |id| if (mem.eql(u8, id, integration_id)) return true;
    return false;
}

fn usesClaudeCodeFile(integration_id: []const u8) bool {
    for (claude_code_ids) |id| if (mem.eql(u8, id, integration_id)) return true;
    return false;
}

/// One Claude login to check.
pub const Login = struct {
    /// The OpenCode credential; null for the standalone credentials file.
    credential: ?types.Credential,
    /// Set when the token comes from Claude Code's credentials file.
    file_path: ?[]const u8,
};

fn isPlaceholder(cred: types.Credential) bool {
    const flag = http.get(cred.value, "commonAuthPlaceholder") orelse return false;
    return flag == .bool and flag.bool;
}

/// The logins to check, in credential order: `anthropic` OAuth logins with a
/// token, one Claude Code file login for the runtime credentials (the active
/// one, else the first), and, when there are none, the standalone file login.
/// `file_path` is the credentials file location, null when it cannot be found.
pub fn selectLogins(arena: Allocator, creds: []const types.Credential, file_path: ?[]const u8) Allocator.Error![]const Login {
    var logins: std.ArrayList(Login) = .empty;
    var file_backed: ?types.Credential = null;
    for (creds) |cred| {
        if (!handles(cred.integration_id) or isPlaceholder(cred)) continue;
        if (usesClaudeCodeFile(cred.integration_id)) {
            if (http.credentialMethod(cred.value) == .oauth and http.credentialStr(cred.value, "access") != null) {
                try logins.append(arena, .{ .credential = cred, .file_path = null });
            } else if (file_backed == null or (cred.active and !file_backed.?.active)) {
                file_backed = cred;
            }
        } else if (http.credentialMethod(cred.value) == .oauth) {
            try logins.append(arena, .{ .credential = cred, .file_path = null });
        }
    }
    if (file_backed) |cred| try logins.append(arena, .{ .credential = cred, .file_path = file_path });
    if (logins.items.len == 0 and file_path != null) {
        try logins.append(arena, .{ .credential = null, .file_path = file_path });
    }
    return logins.toOwnedSlice(arena);
}

/// The default credentials file: `$CLAUDE_CONFIG_DIR/.credentials.json`, else
/// `$HOME/.claude/.credentials.json`.
pub fn credentialsPath(arena: Allocator, config_dir: ?[]const u8, home: ?[]const u8) Allocator.Error!?[]const u8 {
    if (config_dir) |dir| if (dir.len > 0) return try arena.print("{s}/{s}", .{ mem.trimEnd(u8, dir, "/"), credentials_file_name });
    const base = home orelse return null;
    if (base.len == 0) return null;
    return try arena.print("{s}/.claude/{s}", .{ mem.trimEnd(u8, base, "/"), credentials_file_name });
}

pub const Token = struct {
    access: []const u8,
    expires_ms: ?i64,
    /// Claude Code's `subscriptionType`, for the account label and the plan.
    subscription: ?[]const u8,
    /// Claude Code's `rateLimitTier`, which tells Max 5x from Max 20x.
    tier: ?[]const u8 = null,
};

/// `Row.plan`: `subscriptionType` lower-cased; a Max plan whose
/// `rateLimitTier` names its size (`default_claude_max_20x`) becomes `max_5x`
/// or `max_20x`, the two prices.
fn planName(arena: Allocator, token: Token) Allocator.Error![]const u8 {
    const subscription = token.subscription orelse return "";
    const plan = try std.ascii.allocLowerString(arena, try http.scrub(arena, subscription, &.{}, 24));
    if (!mem.eql(u8, plan, "max")) return plan;
    const tier = token.tier orelse return plan;
    const lower = try std.ascii.allocLowerString(arena, tier);
    if (mem.find(u8, lower, "max_20x") != null) return "max_20x";
    if (mem.find(u8, lower, "max_5x") != null) return "max_5x";
    return plan;
}

/// Parse Claude Code's credentials file: the OAuth object is `claudeAiOauth`
/// (or `oauth`, or the root), the token `accessToken`/`access_token`/`token`.
pub fn parseCredentialsFile(text: []const u8, arena: Allocator) Allocator.Error!?Token {
    const root = try http.parseJson(arena, text) orelse return null;
    if (http.asObject(root) == null) return null;
    const candidates = [_]?std.json.Value{ http.get(root, "claudeAiOauth"), http.get(root, "oauth"), root };
    for (candidates) |maybe| {
        const candidate = maybe orelse continue;
        for ([_][]const u8{ "accessToken", "access_token", "token" }) |key| {
            const access = http.str(candidate, key) orelse continue;
            const expires = http.num(candidate, "expiresAt") orelse http.num(candidate, "expires_at");
            return .{
                .access = access,
                .expires_ms = if (expires) |e| http.checkedInt(e) else null,
                .subscription = http.str(candidate, "subscriptionType"),
                .tier = http.str(candidate, "rateLimitTier"),
            };
        }
    }
    return null;
}

const FileToken = union(enum) {
    token: Token,
    missing,
    unusable: []const u8,
};

/// Read Claude Code's credentials file (read-only).
fn readCredentialsFile(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error!FileToken {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .missing,
        else => return .{ .unusable = "could not read Claude Code credentials file" },
    };
    const token = try parseCredentialsFile(text, arena) orelse
        return .{ .unusable = "Claude Code credentials file has no access token" };
    return .{ .token = token };
}

/// The access token in Claude Code's credentials file for `login`, if it uses
/// one and the file is readable. Only for the caller's scrub list.
pub fn fileToken(arena: Allocator, io: std.Io, login: Login) ?[]const u8 {
    const path = login.file_path orelse return null;
    const found = readCredentialsFile(arena, io, path) catch return null;
    return switch (found) {
        .token => |token| token.access,
        else => null,
    };
}

fn subscriptionLabel(arena: Allocator, subscription: ?[]const u8) Allocator.Error!?[]const u8 {
    const text = subscription orelse return null;
    const clean = try http.scrub(arena, text, &.{}, 24);
    if (clean.len == 0) return null;
    const label = try arena.dupe(u8, clean);
    label[0] = std.ascii.toUpper(label[0]);
    return label;
}

/// Check one login.
pub fn fetchLogin(arena: Allocator, client: *std.http.Client, login: Login, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    // SAFETY: every branch below either assigns `token` or returns before it is read.
    var token: Token = undefined;
    var expired_text: []const u8 = http.login_expired_text;
    if (login.file_path) |path| {
        expired_text = claude_code_expired_text;
        switch (try readCredentialsFile(arena, client.io, path)) {
            .token => |found| token = found,
            // Without an OpenCode credential, a missing file just means Claude Code is not used.
            .missing => return if (login.credential == null) .skip else .{ .failure = "Claude Code credentials not found, sign in with Claude Code" },
            .unusable => |reason| return .{ .failure = reason },
        }
    } else {
        const cred = login.credential orelse return .skip;
        token = .{
            .access = http.credentialStr(cred.value, "access") orelse
                return .{ .failure = "login has no access token, sign in again" },
            .expires_ms = if (http.credentialNum(cred.value, "expires")) |e| http.checkedInt(e) else null,
            .subscription = http.credentialStr(cred.value, "subscriptionType"),
            .tier = http.credentialStr(cred.value, "rateLimitTier"),
        };
    }
    if (token.expires_ms) |expires| {
        if (expires <= now_ms) return .{ .failure = expired_text };
    }

    const bearer = try arena.print("Bearer {s}", .{token.access});
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "anthropic-beta", .value = beta_header },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = "orch-usage/1" },
    };
    const reply = http.send(arena, client, .{ .url = usage_url, .headers = &headers }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = http.sendFailureText(err) },
    };
    if (!reply.ok()) return http.failureOutcome(arena, "Anthropic", reply, now_ms);

    const key = if (login.credential) |cred| try rows_mod.credentialKey(arena, cred.id) else standalone_key;
    const alias = if (login.credential) |cred| rows_mod.aliasOf(cred.label, provider_name) else null;
    const context: rows_mod.RowContext = .{
        .id_prefix = try arena.print("{s}.{s}", .{ provider_id, key }),
        .provider_id = provider_id,
        .account = alias orelse try subscriptionLabel(arena, token.subscription),
        .plan = try planName(arena, token),
        .credential_id = if (login.credential) |cred| cred.id else null,
        .now_ms = now_ms,
    };
    const rows = parseUsage(arena, reply.body, context) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return .{ .failure = "Anthropic returned a reply that is not JSON" },
        error.UnexpectedShape => return .{ .failure = "Unexpected Anthropic quota response shape" },
    };
    return .{ .rows = rows };
}

const QuotaWindow = struct {
    percent_remaining: f64,
    resets_at_ms: ?i64,
};

/// `utilization_precise` carries the decimals `utilization` rounds away, so it
/// wins when present (the allowance estimator's error is mostly that rounding).
const used_percent_keys = [_][]const u8{
    "utilization_precise", "utilizationPrecise", "percent_precise", "percentPrecise",
    "utilization",         "used_percentage",    "usedPercentage",  "used_percent",
    "usedPercent",         "percent_used",       "percentUsed",
};
const nested_usage_keys = [_][]const u8{ "quota", "usage", "rate_limits", "rateLimits", "oauth_usage", "oauthUsage" };
const reset_keys = [_][]const u8{ "resets_at", "resetsAt", "reset_at", "resetAt" };

fn parseQuotaWindow(window: std.json.Value) ?QuotaWindow {
    if (http.asObject(window) == null) return null;
    var used: ?f64 = null;
    for (used_percent_keys) |key| {
        const field = http.get(window, key) orelse continue;
        if (http.numOrNumericString(field)) |number| {
            used = number;
            break;
        }
    }
    const used_percent = used orelse return null;

    var resets_at_ms: ?i64 = null;
    for (reset_keys) |key| {
        const field = http.get(window, key) orelse continue;
        if (field == .null) continue;
        // A present key decides, like the TypeScript `??` chain; an unparseable
        // value simply gives no reset time.
        if (http.nonEmpty(field)) |text| resets_at_ms = rows_mod.parseIsoMs(text);
        break;
    }
    return .{
        .percent_remaining = 100 - used_percent,
        .resets_at_ms = resets_at_ms,
    };
}

/// A usage window under its snake_case or camelCase key.
const WindowState = union(enum) {
    /// An explicit `null`: the plan has no such limit.
    absent,
    /// Missing or malformed.
    unknown,
    window: QuotaWindow,
};

fn readWindow(candidate: std.json.Value, snake: []const u8, camel: []const u8) WindowState {
    if (http.isNull(candidate, snake) or http.isNull(candidate, camel)) return .absent;
    const field = http.get(candidate, snake) orelse http.get(candidate, camel) orelse return .unknown;
    const parsed = parseQuotaWindow(field) orelse return .unknown;
    return .{ .window = parsed };
}

const Windows = struct {
    root: std.json.Value,
    five_hour: ?QuotaWindow,
    seven_day: ?QuotaWindow,
};

/// The first of the response root and its nested usage objects that has the 5h
/// and 7d windows. A plan without one limit sends it as `null` and keeps the
/// other; a missing or malformed window is an unknown shape.
fn findUsageWindows(root: std.json.Value) ?Windows {
    if (http.asObject(root) == null) return null;
    var candidates: [1 + nested_usage_keys.len]?std.json.Value = undefined;
    candidates[0] = root;
    for (nested_usage_keys, 1..) |key, i| candidates[i] = http.get(root, key);
    for (candidates) |maybe| {
        const candidate = maybe orelse continue;
        if (http.asObject(candidate) == null) continue;
        const five = readWindow(candidate, "five_hour", "fiveHour");
        const seven = readWindow(candidate, "seven_day", "sevenDay");
        if (five == .unknown or seven == .unknown) continue;
        if (five == .absent and seven == .absent) continue;
        return .{
            .root = candidate,
            .five_hour = if (five == .window) five.window else null,
            .seven_day = if (seven == .window) seven.window else null,
        };
    }
    return null;
}

/// Share of Usage Credits used: `utilization`, or `used_credits` over
/// `monthly_limit`, which an Enterprise login gets with a null `utilization`.
fn extraUsagePercentRemaining(extra: std.json.Value) ?f64 {
    if (http.asObject(extra) == null) return null;
    const enabled = http.get(extra, "is_enabled") orelse return null;
    if (enabled != .bool or !enabled.bool) return null;
    const used = http.num(extra, "utilization_precise") orelse http.num(extra, "utilization") orelse blk: {
        const credits = http.num(extra, "used_credits") orelse return null;
        const limit = http.num(extra, "monthly_limit") orelse return null;
        if (limit <= 0) return null;
        break :blk credits / limit * 100;
    };
    if (used < 0 or used > 100) return null;
    return 100 - used;
}

/// The `weekly_scoped` limit for the Fable model in the `limits` list.
fn fableWeekly(root: std.json.Value) ?QuotaWindow {
    return scopedWeekly(root, "Fable");
}

fn scopedWeekly(root: std.json.Value, model_name: []const u8) ?QuotaWindow {
    const limits = http.array(root, "limits") orelse return null;
    for (limits) |limit| {
        const kind = http.str(limit, "kind") orelse continue;
        if (!mem.eql(u8, kind, "weekly_scoped")) continue;
        const scope = http.get(limit, "scope") orelse continue;
        const model = http.get(scope, "model") orelse continue;
        const name = http.str(model, "display_name") orelse continue;
        if (!mem.eql(u8, name, model_name)) continue;
        const percent = http.num(limit, "percent_precise") orelse http.num(limit, "percentPrecise") orelse
            http.num(limit, "percent") orelse continue;
        const reset = if (http.str(limit, "resets_at")) |text| rows_mod.parseIsoMs(text) else null;
        return .{ .percent_remaining = 100 - percent, .resets_at_ms = reset };
    }
    return null;
}

const ModelBucket = struct { snake: []const u8, camel: []const u8, key: []const u8, label: []const u8 };

pub const ParseError = error{ InvalidJson, UnexpectedShape, OutOfMemory };

/// Parse a usage reply into rows. Pure.
pub fn parseUsage(arena: Allocator, body: []const u8, context: rows_mod.RowContext) ParseError![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    const windows = findUsageWindows(root) orelse return error.UnexpectedShape;

    var out: std.ArrayList(types.Row) = .empty;
    if (windows.five_hour) |w| {
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = "five_hour",
            .label = "5h",
            .window = .five_hour,
            .percent_remaining = w.percent_remaining,
            .resets_at_ms = w.resets_at_ms,
        }));
    }
    if (windows.seven_day) |w| {
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = "weekly",
            .label = "Weekly",
            .window = .weekly,
            .percent_remaining = w.percent_remaining,
            .resets_at_ms = w.resets_at_ms,
        }));
    }
    if (http.get(windows.root, "extra_usage")) |extra| {
        if (extraUsagePercentRemaining(extra)) |remaining| {
            try out.append(arena, try rows_mod.percentRow(arena, context, .{
                .key = "extra_usage",
                .label = "Extra usage",
                .window = .monthly,
                .percent_remaining = remaining,
            }));
        }
    }
    if (fableWeekly(windows.root)) |w| {
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = "weekly_fable",
            .label = "Fable",
            .window = .weekly,
            .pool = "weekly_fable",
            .percent_remaining = w.percent_remaining,
            .resets_at_ms = w.resets_at_ms,
        }));
    }
    // Model-specific weekly buckets, sent as `null` when the plan has none. A
    // message to such a model burns this pool and the general weekly one.
    for ([_]ModelBucket{
        .{ .snake = "seven_day_opus", .camel = "sevenDayOpus", .key = "weekly_opus", .label = "Opus" },
        .{ .snake = "seven_day_sonnet", .camel = "sevenDaySonnet", .key = "weekly_sonnet", .label = "Sonnet" },
    }) |bucket| {
        const state = readWindow(windows.root, bucket.snake, bucket.camel);
        if (state != .window) continue;
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = bucket.key,
            .label = bucket.label,
            .window = .weekly,
            .pool = bucket.key,
            .percent_remaining = state.window.percent_remaining,
            .resets_at_ms = state.window.resets_at_ms,
        }));
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const test_now_ms: i64 = 1_766_000_000_000;

fn testContext() rows_mod.RowContext {
    return .{ .id_prefix = "anthropic.k1", .provider_id = provider_id, .account = "Work", .credential_id = "con_k1", .now_ms = test_now_ms };
}

test "max plan: 5h, weekly, extra usage and Fable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"five_hour":{"utilization":35,"resets_at":"2025-12-17T20:00:00.123456+00:00"},
        \\ "seven_day":{"utilization":"10.5","resets_at":"2025-12-20T08:00:00+00:00"},
        \\ "seven_day_opus":null,
        \\ "extra_usage":{"is_enabled":true,"monthly_limit":5000,"used_credits":1250,"utilization":null},
        \\ "limits":[{"kind":"weekly_scoped","scope":{"model":{"display_name":"Other"}},"percent":1},
        \\           {"kind":"weekly_scoped","scope":{"model":{"display_name":"Fable"}},"percent":80,"resets_at":"2025-12-19T00:00:00Z"}]}
    ;
    const rows = try parseUsage(arena, body, testContext());
    try testing.expectEqual(@as(usize, 4), rows.len);

    try testing.expectEqualStrings("anthropic.k1.five_hour", rows[0].id);
    try testing.expectEqual(@as(f64, 65), rows[0].percent_remaining.?);
    try testing.expectEqualStrings("65% left", rows[0].value_text);
    try testing.expectEqual(@as(i64, 1_766_001_600_123), rows[0].resets_at_ms.?);
    try testing.expectEqualStrings("Work", rows[0].account.?);

    try testing.expectEqualStrings("anthropic.k1.weekly", rows[1].id);
    try testing.expectEqualStrings("90% left", rows[1].value_text);

    try testing.expectEqualStrings("anthropic.k1.extra_usage", rows[2].id);
    try testing.expectEqual(types.Window.monthly, rows[2].window.?);
    try testing.expectEqual(@as(f64, 75), rows[2].percent_remaining.?);
    try testing.expectEqualStrings("", rows[2].detail_text);

    try testing.expectEqualStrings("anthropic.k1.weekly_fable", rows[3].id);
    try testing.expectEqualStrings("weekly_fable", rows[3].pool);
    try testing.expectEqualStrings("", rows[0].pool);
    try testing.expectEqual(@as(f64, 20), rows[3].percent_remaining.?);
    try testing.expectEqual(@as(i64, 1_766_102_400_000), rows[3].resets_at_ms.?);
}

test "ultra plan has no five hour window; nested and camelCase shapes work" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ultra = try parseUsage(arena, "{\"five_hour\":null,\"seven_day\":{\"utilization\":20,\"resets_at\":\"2025-12-20T08:00:00Z\"}}", testContext());
    try testing.expectEqual(@as(usize, 1), ultra.len);
    try testing.expectEqualStrings("anthropic.k1.weekly", ultra[0].id);

    const nested = try parseUsage(arena, "{\"usage\":{\"fiveHour\":{\"usedPercent\":50,\"resetsAt\":\"2025-12-17T20:00:00Z\"},\"sevenDay\":{\"usedPercent\":60}}}", testContext());
    try testing.expectEqual(@as(usize, 2), nested.len);
    try testing.expectEqualStrings("50% left", nested[0].value_text);
    try testing.expectEqualStrings("40% left", nested[1].value_text);
}

test "unknown shapes and disabled extra usage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.UnexpectedShape, parseUsage(arena, "{\"five_hour\":null,\"seven_day\":null}", testContext()));
    try testing.expectError(error.UnexpectedShape, parseUsage(arena, "{\"five_hour\":{\"utilization\":1}}", testContext()));
    try testing.expectError(error.UnexpectedShape, parseUsage(arena, "[1]", testContext()));
    try testing.expectError(error.InvalidJson, parseUsage(arena, "oops", testContext()));

    const rows = try parseUsage(arena, "{\"five_hour\":{\"utilization\":120},\"seven_day\":{\"utilization\":0},\"extra_usage\":{\"is_enabled\":false,\"utilization\":10}}", testContext());
    try testing.expectEqual(@as(usize, 2), rows.len);
    // Over quota stays negative in the raw value; only the text is clamped.
    try testing.expectEqual(@as(f64, -20), rows[0].percent_remaining.?);
    try testing.expectEqualStrings("0% left", rows[0].value_text);
}

fn tempCredentialsFile(tmp: *testing.TmpDir, arena: Allocator, json: []const u8) ![]const u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = credentials_file_name, .data = json });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return (try credentialsPath(arena, dir, null)).?;
}

test "claude code credentials file: path, parsing and account label" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("/cfg/.credentials.json", (try credentialsPath(arena, "/cfg/", "/home/u")).?);
    try testing.expectEqualStrings("/home/u/.claude/.credentials.json", (try credentialsPath(arena, null, "/home/u")).?);
    try testing.expectEqualStrings("/home/u/.claude/.credentials.json", (try credentialsPath(arena, "", "/home/u/")).?);
    try testing.expect((try credentialsPath(arena, null, null)) == null);

    const token = (try parseCredentialsFile(
        \\{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x","refreshToken":"r","expiresAt":1766999999999,"scopes":["user:inference"],"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}
    , arena)).?;
    try testing.expectEqualStrings("sk-ant-oat01-x", token.access);
    try testing.expectEqual(@as(i64, 1_766_999_999_999), token.expires_ms.?);
    try testing.expectEqualStrings("Max", (try subscriptionLabel(arena, token.subscription)).?);
    // `rateLimitTier: default_claude_max_5x` makes the Max plan `max_5x`.
    try testing.expectEqualStrings("max_5x", try planName(arena, token));
    try testing.expectEqualStrings("pro", try planName(arena, .{ .access = "t", .expires_ms = null, .subscription = "Pro", .tier = "default_claude_ai" }));
    try testing.expectEqualStrings("", try planName(arena, .{ .access = "t", .expires_ms = null, .subscription = null }));
    try testing.expect((try parseCredentialsFile("{\"claudeAiOauth\":{}}", arena)) == null);
    try testing.expect((try parseCredentialsFile("not json", arena)) == null);
}

test "login selection: runtime credentials read the file once, standalone fallback" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const own: types.Credential = .{ .id = "a", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"tok\"}")).? };
    const placeholder: types.Credential = .{ .id = "b", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"fake\",\"commonAuthPlaceholder\":true}")).? };
    const key: types.Credential = .{ .id = "c", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"key\",\"key\":\"sk\"}")).? };
    const agent: types.Credential = .{ .id = "d", .integration_id = "claude-agent", .value = (try http.parseJson(arena, "{\"type\":\"external\",\"methodID\":\"claude\"}")).? };
    const active_code: types.Credential = .{ .id = "e", .integration_id = "claude-code", .active = true, .value = .null };

    const only_own = try selectLogins(arena, &.{ own, placeholder, key }, "/f");
    try testing.expectEqual(@as(usize, 1), only_own.len);
    try testing.expect(only_own[0].file_path == null);

    const runtime = try selectLogins(arena, &.{ agent, active_code }, "/f");
    try testing.expectEqual(@as(usize, 1), runtime.len);
    try testing.expectEqualStrings("e", runtime[0].credential.?.id);
    try testing.expectEqualStrings("/f", runtime[0].file_path.?);

    const mixed = try selectLogins(arena, &.{ own, agent }, "/f");
    try testing.expectEqual(@as(usize, 2), mixed.len);

    const standalone = try selectLogins(arena, &.{}, "/f");
    try testing.expectEqual(@as(usize, 1), standalone.len);
    try testing.expect(standalone[0].credential == null);
    try testing.expectEqual(@as(usize, 0), (try selectLogins(arena, &.{}, null)).len);
}

test "logins that cannot be queried make no request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();

    // An expired token of the credential's own value.
    const expired_own: types.Credential = .{ .id = "c", .integration_id = "anthropic", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"tok\",\"expires\":5}")).? };
    const own = try fetchLogin(arena, &client, .{ .credential = expired_own, .file_path = null }, test_now_ms);
    try testing.expectEqualStrings(http.login_expired_text, own.failure);

    // An expired Claude Code credentials file.
    const agent: types.Credential = .{ .id = "d", .integration_id = "claude-agent", .value = .null };
    const path = try tempCredentialsFile(&tmp, arena, "{\"claudeAiOauth\":{\"accessToken\":\"tok\",\"expiresAt\":5}}");
    const file_expired = try fetchLogin(arena, &client, .{ .credential = agent, .file_path = path }, test_now_ms);
    try testing.expectEqualStrings(claude_code_expired_text, file_expired.failure);

    // A file without a token.
    const bad_path = try tempCredentialsFile(&tmp, arena, "{\"claudeAiOauth\":{}}");
    const bad = try fetchLogin(arena, &client, .{ .credential = agent, .file_path = bad_path }, test_now_ms);
    try testing.expectEqualStrings("Claude Code credentials file has no access token", bad.failure);

    // A missing file: a failure for an OpenCode credential, nothing for the standalone login.
    const missing_path = try arena.print("{s}.missing", .{path});
    const missing = try fetchLogin(arena, &client, .{ .credential = agent, .file_path = missing_path }, test_now_ms);
    try testing.expect(mem.find(u8, missing.failure, "not found") != null);
    const standalone = try fetchLogin(arena, &client, .{ .credential = null, .file_path = missing_path }, test_now_ms);
    try testing.expect(standalone == .skip);
}

test "absurd expiry numbers never panic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = (try parseCredentialsFile("{\"claudeAiOauth\":{\"accessToken\":\"tok\",\"expiresAt\":1e300}}", arena)).?;
    try testing.expectEqual(@as(?i64, null), token.expires_ms);
}

test "precise utilization wins over the rounded one, in every bucket" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try parseUsage(arena,
        \\{"five_hour":{"utilization":35,"utilization_precise":34.62,"resets_at":"2025-12-17T20:00:00Z"},
        \\ "seven_day":{"utilization":11,"utilization_precise":10.5,"resets_at":"2025-12-20T08:00:00Z"},
        \\ "extra_usage":{"is_enabled":true,"utilization":3,"utilization_precise":2.25},
        \\ "limits":[{"kind":"weekly_scoped","scope":{"model":{"display_name":"Fable"}},"percent":80,"percent_precise":79.5}]}
    , testContext());
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectApproxEqAbs(@as(f64, 65.38), rows[0].percent_remaining.?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 89.5), rows[1].percent_remaining.?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 97.75), rows[2].percent_remaining.?, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 20.5), rows[3].percent_remaining.?, 1e-9);
    // The text still rounds for display.
    try testing.expectEqualStrings("65% left", rows[0].value_text);

    // Without a precise field the rounded one is used.
    const plain = try parseUsage(arena, "{\"five_hour\":{\"utilization\":35},\"seven_day\":{\"utilization\":11}}", testContext());
    try testing.expectEqual(@as(f64, 65), plain[0].percent_remaining.?);
}

test "seven_day_opus and seven_day_sonnet become their own weekly pools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try parseUsage(arena,
        \\{"five_hour":{"utilization":10,"resets_at":"2025-12-17T20:00:00Z"},
        \\ "seven_day":{"utilization":20,"resets_at":"2025-12-20T08:00:00Z"},
        \\ "seven_day_opus":{"utilization":40,"utilization_precise":39.5,"resets_at":"2025-12-20T08:00:00Z"},
        \\ "seven_day_sonnet":{"utilization":5,"resets_at":"2025-12-20T08:00:00Z"}}
    , testContext());
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("anthropic.k1.weekly_opus", rows[2].id);
    try testing.expectEqualStrings("weekly_opus", rows[2].pool);
    try testing.expectEqualStrings("Opus", rows[2].label);
    try testing.expectEqual(types.Window.weekly, rows[2].window.?);
    try testing.expectApproxEqAbs(@as(f64, 60.5), rows[2].percent_remaining.?, 1e-9);
    try testing.expectEqualStrings("anthropic.k1.weekly_sonnet", rows[3].id);
    try testing.expectEqualStrings("weekly_sonnet", rows[3].pool);
    try testing.expectEqualStrings("Sonnet", rows[3].label);
    // The general weekly row keeps its own pool.
    try testing.expectEqualStrings("", rows[1].pool);

    // Null buckets (today's reply for most plans) add nothing.
    const none = try parseUsage(arena, "{\"five_hour\":{\"utilization\":10},\"seven_day\":{\"utilization\":20},\"seven_day_opus\":null,\"seven_day_sonnet\":null}", testContext());
    try testing.expectEqual(@as(usize, 2), none.len);
}
