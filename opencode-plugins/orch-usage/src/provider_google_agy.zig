//! Google AGY (Antigravity) quota: the `gemini` and `claude_gpt` pools.
//!
//! Source: `POST https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary`
//! (`opencode-plugins/opencode-quota/src/lib/google-agy.ts`,
//! `google-oauth-quota.ts`, `agy-cli-quota.ts`). Two kinds of account:
//!
//! 1. OpenCode logins, integration ids `google-agy`, `opencode-agy-auth`,
//!    `google-agy-auth`, and `google` when `methodID` is `antigravity`. `value`
//!    fields used: `access`, `expires` (epoch ms), `refresh` (may be packed as
//!    `refreshToken|projectId|managedProjectId`), `managedProjectId`,
//!    `quotaProjectId`, `projectId`/`projectID`. The request body is
//!    `{"project": <project id>}`. Email and login-name fields are never read.
//! 2. The Antigravity CLI's own login, read read-only from the desktop secret
//!    service (`secret-tool lookup service gemini username antigravity`); the
//!    request body is `{}`.
//!
//! Row ids: `google-agy.<pool>.<account key>.<window>` (`google-agy.gemini.<key>.weekly`,
//! `google-agy.claude_gpt.<key>.five_hour`, ...) where the pool slug and window
//! are the TypeScript row keys and the account key is the whole
//! `Credential.id` made id-safe (`rows.credentialKey`), or `cli` for the CLI
//! login. The id depends on that account alone, never on how many others
//! exist. `Row.pool` is the pool slug (`gemini`, `claude_gpt`, or the slug of a
//! model-specific group). `Row.credential_id` is the account's `Credential.id`,
//! or `cli` for the CLI login, so the allowance estimator keeps accounts apart
//! (several accounts never share one pool). `Row.account` is the user's alias for
//! the login, `CLI` for the CLI login, else empty: never an email. The endpoint may return several
//! buckets for one pool and window; the row shows the most constrained one, so
//! ids are unique by construction.
//!
//! The binary never refreshes tokens, so an expired access token is reported as
//! such. Not ported: refreshing through the companion plugin's OAuth client,
//! running `agy models` to refresh the CLI token, the `google` pool-file check
//! for legacy `methodID: oauth` imports, and project ids from the environment
//! or OpenCode config.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const http = @import("http_json.zig");
const rows_mod = @import("rows.zig");
const types = @import("types.zig");

pub const provider_id = "google-agy";
pub const provider_name = "Google AGY";
pub const quota_url = "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary";
const user_agent = "antigravity/cli/1.5.8 darwin/amd64";

/// Integration ids in the TypeScript's `AGY_AUTH_KEYS` order.
pub const integration_ids = [_][]const u8{ "google", "google-agy", "opencode-agy-auth", "google-agy-auth" };

pub fn handles(integration_id: []const u8) bool {
    for (integration_ids) |key| if (mem.eql(u8, key, integration_id)) return true;
    return false;
}

pub const Account = struct {
    /// Row-id key: the id-safe `Credential.id` of an OpenCode login, `cli` for the CLI login.
    key: []const u8,
    /// `Credential.id` of an OpenCode login; null for the CLI login.
    credential_id: ?[]const u8,
    /// The alias the user gave the OpenCode login (never an email, never a login
    /// name); null for the CLI login and for unnamed logins.
    label: ?[]const u8,
    access: ?[]const u8,
    expires_ms: ?i64,
    /// Required for OpenCode logins, absent for the CLI login.
    project_id: ?[]const u8,
    is_cli: bool,
};

/// One account per Antigravity OpenCode login, in auth-key order. Logins that
/// share a token and project are one account.
pub fn accountsFromCredentials(arena: Allocator, creds: []const types.Credential) Allocator.Error![]const Account {
    var accounts: std.ArrayList(Account) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (integration_ids) |auth_key| {
        for (creds) |cred| {
            if (!mem.eql(u8, cred.integration_id, auth_key)) continue;
            if (http.credentialMethod(cred.value) != .oauth) continue;
            if (mem.eql(u8, auth_key, "google")) {
                // `google` also holds Gemini CLI logins; only Antigravity's are ours.
                const method = http.credentialStr(cred.value, "methodID") orelse continue;
                if (!mem.eql(u8, method, "antigravity")) continue;
            }
            const packed_refresh = http.credentialStr(cred.value, "refresh") orelse "";
            var parts = mem.splitScalar(u8, packed_refresh, '|');
            const refresh_token = mem.trim(u8, parts.next() orelse "", " \t");
            const packed_project = nonEmptyText(parts.next());
            const packed_managed = nonEmptyText(parts.next());
            const access = http.credentialStr(cred.value, "access");
            const project_id = http.credentialStr(cred.value, "managedProjectId") orelse
                http.credentialStr(cred.value, "quotaProjectId") orelse
                packed_managed orelse
                http.credentialStr(cred.value, "projectId") orelse
                http.credentialStr(cred.value, "projectID") orelse
                packed_project;

            const identity = if (refresh_token.len > 0) refresh_token else access orelse cred.id;
            const dedupe_key = try arena.print("{s}\n{s}", .{ identity, project_id orelse "" });
            if (containsText(seen.items, dedupe_key)) continue;
            try seen.append(arena, dedupe_key);

            const expires: ?i64 = if (http.credentialNum(cred.value, "expires")) |e| http.checkedInt(e) else null;
            try accounts.append(arena, .{
                .key = try rows_mod.credentialKey(arena, cred.id),
                .credential_id = cred.id,
                // The credential's `email`, `accountEmail` and `login` fields are personal and
                // never read: the account is named by the user's alias, else by its key tail.
                .label = rows_mod.aliasOf(cred.label, provider_name),
                .access = access,
                .expires_ms = expires,
                .project_id = project_id,
                .is_cli = false,
            });
        }
    }
    return accounts.toOwnedSlice(arena);
}

fn nonEmptyText(text: ?[]const u8) ?[]const u8 {
    const trimmed = mem.trim(u8, text orelse return null, " \t");
    return if (trimmed.len == 0) null else trimmed;
}

fn containsText(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (mem.eql(u8, item, needle)) return true;
    return false;
}

/// The Antigravity CLI login from the secret service, or null when
/// `secret-tool` is missing, the entry is absent or unreadable. Read-only.
pub fn readCliAccount(arena: Allocator, io: std.Io) Allocator.Error!?Account {
    const result = std.process.run(arena, io, .{
        .argv = &.{ "secret-tool", "lookup", "service", "gemini", "username", "antigravity" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return parseCliCredential(arena, result.stdout);
}

/// Parse the secret-service payload `{"token":{"access_token","refresh_token","expiry"},"id_token_email"}`.
/// `id_token_email` is never read: an email is not kept or shown.
pub fn parseCliCredential(arena: Allocator, text: []const u8) Allocator.Error!?Account {
    const root = try http.parseJson(arena, mem.trim(u8, text, " \t\r\n")) orelse return null;
    const token = http.get(root, "token") orelse return null;
    if (http.asObject(token) == null) return null;
    const access = http.str(token, "access_token");
    const refresh = http.str(token, "refresh_token");
    if (access == null and refresh == null) return null;
    const expires_ms = if (http.str(token, "expiry")) |expiry| rows_mod.parseIsoMs(expiry) else null;
    return .{
        .key = "cli",
        .credential_id = null,
        .label = null,
        .access = access,
        .expires_ms = expires_ms,
        .project_id = null,
        .is_cli = true,
    };
}

/// Check one account.
pub fn fetchAccount(arena: Allocator, client: *std.http.Client, account: Account, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    const access = account.access orelse return .{ .failure = if (account.is_cli)
        "Antigravity CLI token expired; run `agy` to refresh it"
    else
        http.login_expired_text };
    if (account.expires_ms) |expires| {
        if (expires <= now_ms) return .{ .failure = if (account.is_cli)
            "Antigravity CLI token expired; run `agy` to refresh it"
        else
            http.login_expired_text };
    }

    var body: []const u8 = "{}";
    if (!account.is_cli) {
        const project = account.project_id orelse
            return .{ .failure = "Antigravity login has no project id" };
        var out: std.Io.Writer.Allocating = .init(arena);
        // An allocating writer only fails when allocation does.
        std.json.Stringify.value(.{ .project = project }, .{}, &out.writer) catch return error.OutOfMemory;
        body = out.written();
    }
    const bearer = try arena.print("Bearer {s}", .{access});
    const request_id = try uuidV4(arena, client.io);
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = user_agent },
        .{ .name = "x-activity-request-id", .value = request_id },
    };
    const reply = http.send(arena, client, .{
        .method = .POST,
        .url = quota_url,
        .headers = &headers,
        .payload = body,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = http.sendFailureText(err) },
    };
    if (!reply.ok()) return http.failureOutcome(arena, provider_name, reply, now_ms);

    const rows = parseQuota(arena, reply.body, rowContext(account, now_ms), account.key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return .{ .failure = "Google AGY returned a reply that is not JSON" },
        error.NoQuotaData => return .{ .failure = "Quota summary API unavailable" },
    };
    return .{ .rows = rows };
}

pub fn rowContext(account: Account, now_ms: i64) rows_mod.RowContext {
    return .{
        .id_prefix = provider_id,
        .provider_id = provider_id,
        .account = account.label orelse if (account.is_cli) "CLI" else null,
        // The account's stable key tells several accounts apart when estimating; the CLI
        // login has no credential, so its key ("cli") stands in.
        .credential_id = account.credential_id orelse account.key,
        .now_ms = now_ms,
    };
}

fn uuidV4(arena: Allocator, io: std.Io) Allocator.Error![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return arena.print("{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

const BucketWindow = enum { five_hour, weekly };

const Bucket = struct {
    family: []const u8,
    window: BucketWindow,
    bucket_id: ?[]const u8,
    bucket_label: ?[]const u8,
    remaining_fraction: f64,
    resets_at_ms: ?i64,
};

fn normalizeWindow(arena: Allocator, value: ?std.json.Value) Allocator.Error!?BucketWindow {
    const text = http.nonEmpty(value orelse return null) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    var pending_separator = false;
    for (text) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '-') {
            pending_separator = true;
            continue;
        }
        if (pending_separator) try out.append(arena, '_');
        pending_separator = false;
        try out.append(arena, std.ascii.toUpper(byte));
    }
    if (pending_separator) try out.append(arena, '_');
    if (mem.eql(u8, out.items, "WEEKLY")) return .weekly;
    if (mem.eql(u8, out.items, "FIVE_HOUR") or mem.eql(u8, out.items, "5H")) return .five_hour;
    return null;
}

/// Only the two shared pools get canonical names; a model-specific group keeps
/// its own name.
fn normalizeFamily(arena: Allocator, value: ?std.json.Value) Allocator.Error!?[]const u8 {
    const display_name = http.nonEmpty(value orelse return null) orelse return null;
    const lower = try std.ascii.allocLowerString(arena, display_name);
    var collapsed: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (lower) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
            pending_space = true;
            continue;
        }
        if (pending_space) try collapsed.append(arena, ' ');
        pending_space = false;
        try collapsed.append(arena, byte);
    }
    if (mem.eql(u8, collapsed.items, "gemini") or mem.eql(u8, collapsed.items, "gemini models")) return "Gemini Models";
    if (mem.find(u8, collapsed.items, "claude") != null and mem.find(u8, collapsed.items, "gpt") != null) {
        return "Claude and GPT models";
    }
    return display_name;
}

fn familyRank(family: []const u8) u8 {
    if (mem.eql(u8, family, "Gemini Models")) return 0;
    if (mem.eql(u8, family, "Claude and GPT models")) return 1;
    return 2;
}

const PoolBucket = struct { pool: []const u8, bucket: Bucket };

/// Gemini before Claude/GPT before other families, then weekly before 5h.
fn poolBucketLessThan(_: void, left_entry: PoolBucket, right_entry: PoolBucket) bool {
    const left = left_entry.bucket;
    const right = right_entry.bucket;
    const left_rank = familyRank(left.family);
    const right_rank = familyRank(right.family);
    if (left_rank != right_rank) return left_rank < right_rank;
    const family_order = mem.order(u8, left.family, right.family);
    if (family_order != .eq) return family_order == .lt;
    if (left.window != right.window) return left.window == .weekly;
    const label_order = mem.order(u8, left.bucket_label orelse "", right.bucket_label orelse "");
    if (label_order != .eq) return label_order == .lt;
    return mem.order(u8, left.bucket_id orelse "", right.bucket_id orelse "") == .lt;
}

fn toBucket(arena: Allocator, bucket: std.json.Value, family: []const u8) Allocator.Error!?Bucket {
    if (http.asObject(bucket) == null or http.truthy(bucket, "disabled")) return null;
    const window = try normalizeWindow(arena, http.get(bucket, "window")) orelse return null;
    const fraction = http.num(bucket, "remainingFraction") orelse return null;
    const reset = if (http.str(bucket, "resetTime")) |text| rows_mod.parseIsoMs(text) else null;
    return .{
        .family = family,
        .window = window,
        .bucket_id = http.str(bucket, "bucketId"),
        .bucket_label = http.str(bucket, "displayName"),
        .remaining_fraction = fraction,
        .resets_at_ms = reset,
    };
}

fn addBuckets(arena: Allocator, out: *std.ArrayList(Bucket), buckets: ?[]const std.json.Value, family: ?[]const u8) Allocator.Error!void {
    const family_name = family orelse return;
    for (buckets orelse return) |bucket| {
        if (try toBucket(arena, bucket, family_name)) |parsed| try out.append(arena, parsed);
    }
}

fn formatFamilyLabel(family: []const u8) []const u8 {
    if (mem.eql(u8, family, "Gemini Models")) return "Gemini";
    if (mem.eql(u8, family, "Claude and GPT models")) return "Claude/GPT";
    return family;
}

pub const ParseError = error{ InvalidJson, NoQuotaData, OutOfMemory };

/// Parse a quota-summary reply into rows (grouped summary first, else the
/// top-level buckets). `account_key` goes into every row id. Buckets of the
/// same pool and window collapse to the most constrained one, which keeps ids
/// unique and independent of response order. Pure.
pub fn parseQuota(arena: Allocator, body: []const u8, context: rows_mod.RowContext, account_key: []const u8) ParseError![]const types.Row {
    const root = try http.parseJson(arena, body) orelse return error.InvalidJson;
    if (http.asObject(root) == null) return error.InvalidJson;

    var found: std.ArrayList(Bucket) = .empty;
    if (http.array(root, "groups")) |groups| {
        for (groups) |group| {
            if (http.asObject(group) == null) continue;
            try addBuckets(arena, &found, http.array(group, "buckets"), try normalizeFamily(arena, http.get(group, "displayName")));
        }
    }
    if (found.items.len == 0) {
        const family = try normalizeFamily(arena, http.get(root, "description")) orelse "Quota Summary";
        try addBuckets(arena, &found, http.array(root, "buckets"), family);
    }

    var unique: std.ArrayList(PoolBucket) = .empty;
    for (found.items) |bucket| {
        const pool = try rows_mod.keySlug(arena, formatFamilyLabel(bucket.family));
        if (pool.len == 0) continue;
        var merged = false;
        for (unique.items) |*existing| {
            if (existing.bucket.window != bucket.window or !mem.eql(u8, existing.pool, pool)) continue;
            if (bucket.remaining_fraction < existing.bucket.remaining_fraction) existing.bucket = bucket;
            merged = true;
            break;
        }
        if (!merged) try unique.append(arena, .{ .pool = pool, .bucket = bucket });
    }
    if (unique.items.len == 0) return error.NoQuotaData;
    mem.sort(PoolBucket, unique.items, {}, poolBucketLessThan);

    var out: std.ArrayList(types.Row) = .empty;
    for (unique.items) |entry| {
        const bucket = entry.bucket;
        const family_label = formatFamilyLabel(bucket.family);
        const window_key = @tagName(bucket.window);
        const window_label = if (bucket.window == .weekly) "Weekly" else "5h";
        try out.append(arena, try rows_mod.percentRow(arena, context, .{
            .key = try arena.print("{s}.{s}.{s}", .{ entry.pool, account_key, window_key }),
            .label = try arena.print("{s} {s}", .{ family_label, window_label }),
            .window = if (bucket.window == .weekly) .weekly else .five_hour,
            .pool = entry.pool,
            .percent_remaining = bucket.remaining_fraction * 100,
            .resets_at_ms = bucket.resets_at_ms,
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
    return .{ .id_prefix = "google-agy", .provider_id = provider_id, .account = "Work", .now_ms = test_now_ms };
}

test "grouped summary produces gemini and claude_gpt pools in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"groups":[
        \\ {"displayName":"Claude and GPT models","buckets":[
        \\   {"bucketId":"cg-5h","window":"FIVE_HOUR","remainingFraction":0.5,"resetTime":"2025-12-18T20:00:00Z"},
        \\   {"bucketId":"cg-wk","window":"WEEKLY","remainingFraction":0.25,"resetTime":"2025-12-20T20:00:00Z","remainingAmount":"120"}]},
        \\ {"displayName":"Gemini","buckets":[
        \\   {"bucketId":"g-5h","window":"five-hour","remainingFraction":1,"resetTime":"2025-12-18T22:00:00Z"},
        \\   {"bucketId":"g-wk","window":"weekly","remainingFraction":0.8},
        \\   {"bucketId":"g-off","window":"weekly","remainingFraction":0.1,"disabled":true},
        \\   {"bucketId":"g-bad","window":"monthly","remainingFraction":0.1}]}]}
    ;
    const rows = try parseQuota(arena, body, testContext(), "acct");
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("google-agy.gemini.acct.weekly", rows[0].id);
    try testing.expectEqualStrings("gemini", rows[0].pool);
    try testing.expectEqualStrings("Gemini Weekly", rows[0].label);
    try testing.expectEqual(@as(f64, 80), rows[0].percent_remaining.?);
    try testing.expectEqual(types.Window.weekly, rows[0].window.?);
    try testing.expectEqualStrings("google-agy.gemini.acct.five_hour", rows[1].id);
    try testing.expectEqualStrings("Gemini 5h", rows[1].label);
    try testing.expectEqualStrings("100% left", rows[1].value_text);
    try testing.expectEqualStrings("google-agy.claude_gpt.acct.weekly", rows[2].id);
    try testing.expectEqualStrings("claude_gpt", rows[2].pool);
    try testing.expectEqualStrings("Claude/GPT Weekly", rows[2].label);
    try testing.expectEqualStrings("25% left", rows[2].value_text);
    try testing.expectEqualStrings("google-agy.claude_gpt.acct.five_hour", rows[3].id);
    try testing.expectEqual(@as(i64, 1_766_088_000_000), rows[3].resets_at_ms.?);
    try testing.expectEqualStrings("Work", rows[3].account.?);
    try testing.expect(rows[3].credential_id == null);
}

test "rows carry the account's stable key as credential id, the CLI login's is cli" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const login: Account = .{ .key = "c_1", .credential_id = "c.1", .label = null, .access = "a", .expires_ms = null, .project_id = "p", .is_cli = false };
    const cli: Account = .{ .key = "cli", .credential_id = null, .label = null, .access = "a", .expires_ms = null, .project_id = null, .is_cli = true };
    const body = "{\"groups\":[{\"displayName\":\"Gemini\",\"buckets\":[{\"bucketId\":\"g\",\"window\":\"WEEKLY\",\"remainingFraction\":0.8}]}]}";
    const login_rows = try parseQuota(arena, body, rowContext(login, test_now_ms), login.key);
    try testing.expectEqualStrings("c.1", login_rows[0].credential_id.?);
    try testing.expect(login_rows[0].account == null);
    const cli_rows = try parseQuota(arena, body, rowContext(cli, test_now_ms), cli.key);
    try testing.expectEqualStrings("cli", cli_rows[0].credential_id.?);
    try testing.expectEqualStrings("CLI", cli_rows[0].account.?);
}

test "an email in the account or the error text never reaches a row or a message" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Whatever produced the label, a row never keeps an email.
    const leaky: rows_mod.RowContext = .{ .id_prefix = "google-agy", .provider_id = provider_id, .account = "me@example.com (Pro)", .now_ms = test_now_ms };
    const body = "{\"groups\":[{\"displayName\":\"Gemini\",\"buckets\":[{\"bucketId\":\"g\",\"window\":\"WEEKLY\",\"remainingFraction\":0.8}]}]}";
    const rows = try parseQuota(arena, body, leaky, "acct");
    try testing.expect(rows[0].account == null);
    // The CLI's address is in the secret-service payload but never in the account.
    const cli = (try parseCliCredential(arena, "{\"token\":{\"access_token\":\"at\"},\"id_token_email\":\"cli@example.com\"}")).?;
    try testing.expect(cli.label == null);
    try testing.expectEqualStrings("[email]", try http.scrub(arena, "cli@example.com", &.{}, 40));
}

test "duplicates keep the most constrained; top-level buckets and unknown families" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dup =
        \\{"groups":[{"displayName":"Gemini Models","buckets":[
        \\ {"bucketId":"a","window":"WEEKLY","remainingFraction":0.9},
        \\ {"bucketId":"a","window":"WEEKLY","remainingFraction":0.3}]}]}
    ;
    const rows = try parseQuota(arena, dup, testContext(), "acct");
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(@as(f64, 30), rows[0].percent_remaining.?);

    const flat =
        \\{"description":"Gemini 4 Argon","buckets":[
        \\ {"bucketId":"x","window":"5H","remainingFraction":0.6},
        \\ {"bucketId":"y","window":"5H","remainingFraction":0.7}]}
    ;
    const flat_rows = try parseQuota(arena, flat, testContext(), "acct");
    // Two buckets of one pool and window collapse to the most constrained.
    try testing.expectEqual(@as(usize, 1), flat_rows.len);
    try testing.expectEqualStrings("google-agy.gemini_4_argon.acct.five_hour", flat_rows[0].id);
    try testing.expectEqualStrings("gemini_4_argon", flat_rows[0].pool);
    try testing.expectEqual(@as(f64, 60), flat_rows[0].percent_remaining.?);

    try testing.expectError(error.NoQuotaData, parseQuota(arena, "{\"groups\":[]}", testContext(), "acct"));
    try testing.expectError(error.InvalidJson, parseQuota(arena, "nope", testContext(), "acct"));
}

test "accounts: project id sources, google filter, dedupe" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        .{ .id = "c1", .integration_id = "google-agy", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a1\",\"refresh\":\"r1|packed-proj|packed-managed\",\"expires\":1766999999999,\"email\":\"me@example.com\"}")).? },
        .{ .id = "c2", .integration_id = "google-agy", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a1b\",\"refresh\":\"r1|packed-proj|packed-managed\"}")).? },
        .{ .id = "c3", .integration_id = "google", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"g\",\"refresh\":\"r3|p3\",\"methodID\":\"oauth\"}")).? },
        .{ .id = "c4", .integration_id = "google", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"g4\",\"refresh\":\"r4\",\"methodID\":\"antigravity\",\"metadata\":{\"projectId\":\"meta-proj\"}}")).? },
        .{ .id = "c5", .integration_id = "openai", .value = .null },
    };
    const accounts = try accountsFromCredentials(arena, &creds);
    try testing.expectEqual(@as(usize, 2), accounts.len);
    // auth-key order: `google` (c4) before `google-agy` (c1)
    try testing.expectEqualStrings("c4", accounts[0].credential_id.?);
    try testing.expectEqualStrings("c4", accounts[0].key);
    try testing.expectEqualStrings("meta-proj", accounts[0].project_id.?);
    try testing.expectEqualStrings("c1", accounts[1].credential_id.?);
    try testing.expectEqualStrings("packed-managed", accounts[1].project_id.?);
    // The credential's `email` field is not an account name; neither is its label when that is an email.
    try testing.expect(accounts[1].label == null);
}

test "accounts are named by the user's alias only, never by email, accountEmail or login" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        .{ .id = "c1", .integration_id = "google-agy", .label = "Work", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a1\",\"refresh\":\"r1|p\",\"email\":\"me@example.com\",\"login\":\"jdoe\"}")).? },
        .{ .id = "c2", .integration_id = "google-agy", .label = "me@example.com (Pro)", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a2\",\"refresh\":\"r2|p\",\"accountEmail\":\"me@example.com\"}")).? },
    };
    const accounts = try accountsFromCredentials(arena, &creds);
    try testing.expectEqual(@as(usize, 2), accounts.len);
    try testing.expectEqualStrings("Work", accounts[0].label.?);
    try testing.expect(accounts[1].label == null);
}

test "CLI credential parsing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const account = (try parseCliCredential(arena, "{\"token\":{\"access_token\":\"at\",\"refresh_token\":\"rt\",\"expiry\":\"2025-12-18T20:00:00Z\"},\"id_token_email\":\"cli@example.com\"}\n")).?;
    try testing.expect(account.is_cli);
    try testing.expect(account.label == null);
    try testing.expectEqual(@as(i64, 1_766_088_000_000), account.expires_ms.?);
    try testing.expect((try parseCliCredential(arena, "{\"token\":{}}")) == null);
    try testing.expect((try parseCliCredential(arena, "garbage")) == null);
}

test "expired and unusable accounts make no request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();

    const expired: Account = .{ .key = "c", .credential_id = "c", .label = null, .access = "tok", .expires_ms = 5, .project_id = "p", .is_cli = false };
    try testing.expectEqualStrings(http.login_expired_text, (try fetchAccount(arena, &client, expired, test_now_ms)).failure);
    const cli: Account = .{ .key = "cli", .credential_id = null, .label = null, .access = null, .expires_ms = null, .project_id = null, .is_cli = true };
    try testing.expect(mem.find(u8, (try fetchAccount(arena, &client, cli, test_now_ms)).failure, "agy") != null);
    const no_project: Account = .{ .key = "c", .credential_id = "c", .label = null, .access = "tok", .expires_ms = null, .project_id = null, .is_cli = false };
    try testing.expectEqualStrings("Antigravity login has no project id", (try fetchAccount(arena, &client, no_project, test_now_ms)).failure);
}

test "absurd expiry numbers never panic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        .{ .id = "c1", .integration_id = "google-agy", .value = (try http.parseJson(arena, "{\"type\":\"oauth\",\"access\":\"a1\",\"refresh\":\"r1|p\",\"expires\":1e300}")).? },
    };
    const accounts = try accountsFromCredentials(arena, &creds);
    try testing.expectEqual(@as(?i64, null), accounts[0].expires_ms);
}
