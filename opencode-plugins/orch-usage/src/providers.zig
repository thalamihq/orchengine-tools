//! Quota checks for each provider: turns OpenCode credentials into one
//! `types.Snapshot`.
//!
//! Work is split into units (one per login for OpenAI, Claude and Google AGY
//! accounts; one for OpenCode Go). Units run concurrently under one deadline;
//! each owns a private arena, so no allocator is shared between tasks and the
//! unit's memory has one lifetime (`std.heap.ArenaAllocator` is thread safe
//! over a thread-safe child in 0.17.1, but nothing here relies on that); its
//! rows are copied into the caller's arena afterwards. A failing unit never fails the
//! call: it becomes `ok = false` with a scrubbed `error_text` on its provider.
//!
//! A provider with several logins reports `ok = false` when any login failed,
//! but still returns the rows of the logins that worked.
//!
//! Polling is remembered (`provider_state.zig`) and claimed before any request
//! is sent: a unit is not asked again within its provider's minimum spacing
//! (counted from the last attempt, whatever came of it), nor before a 429
//! cooldown ends, and meanwhile shows its last good rows, marked `stale`.
//! Without usable stored state nothing is polled.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const http = @import("http_json.zig");
const anthropic = @import("provider_anthropic.zig");
const google_agy = @import("provider_google_agy.zig");
const openai = @import("provider_openai.zig");
const opencode_go = @import("provider_opencode_go.zig");
const provider_state = @import("provider_state.zig");
const rows_mod = @import("rows.zig");
const types = @import("types.zig");

/// `std.http.Client.fetch` has no timeout, so every unit shares one deadline,
/// enforced by cancelling the units still running (`runAll`). Units run
/// concurrently, so this also bounds the whole call.
pub const deadline_ms: i64 = 15_000;

/// Every OpenCode integration id a provider reads, from the providers' own lists.
pub const integration_ids = openai.integration_ids ++ anthropic.integration_ids ++
    google_agy.integration_ids ++ opencode_go.integration_ids;

const Provider = enum {
    openai,
    anthropic,
    google_agy,
    opencode_go,

    fn id(provider: Provider) []const u8 {
        return switch (provider) {
            .openai => openai.provider_id,
            .anthropic => anthropic.provider_id,
            .google_agy => google_agy.provider_id,
            .opencode_go => opencode_go.provider_id,
        };
    }

    /// The least time between two requests for one login. Anthropic answers
    /// 429 to frequent polling; the others are cheap but gain nothing from
    /// being asked faster than the quota moves.
    fn minSpacingMs(provider: Provider) i64 {
        return switch (provider) {
            .anthropic => 5 * std.time.ms_per_min,
            .openai, .google_agy, .opencode_go => std.time.ms_per_min,
        };
    }

    fn name(provider: Provider) []const u8 {
        return switch (provider) {
            .openai => openai.provider_name,
            .anthropic => anthropic.provider_name,
            .google_agy => google_agy.provider_name,
            .opencode_go => opencode_go.provider_name,
        };
    }
};

const Source = union(enum) {
    login: types.Credential,
    claude: anthropic.Login,
    agy_account: google_agy.Account,
    go: []const types.Credential,
};

/// One piece of work. Lives in the caller's arena; `arena_state` is private to
/// the task that runs the unit until the run ends.
const Unit = struct {
    provider: Provider,
    source: Source,
    /// Names the login in failure messages when a provider has several.
    label: []const u8,
    /// Names this unit in `provider_state`: provider plus login or account.
    /// Holds no secret.
    key: []const u8,
    /// What `provider_state` held when this run claimed the unit (for a unit
    /// to be polled, with this run's attempt time).
    state: provider_state.State = .{},
    arena_state: std.heap.ArenaAllocator,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: rows_mod.Outcome = .{ .failure = "no answer" },
    timed_out: bool = false,
    /// No request is made for this unit: its outcome is stored rows, a
    /// cooldown or spacing message, or a report that state is unusable, and
    /// nothing is stored for it afterwards (no new success, no strike).
    not_polled: bool = false,
    /// A token this unit read itself (Claude Code's credentials file), for
    /// scrubbing error text. Lives in `arena_state`.
    secret: ?[]const u8 = null,
    /// Set by `runAll` when no task was available and the unit ran on the caller.
    inline_run: bool = false,
};

/// Check every provider that has a usable credential (or only `only`). `env`
/// locates Claude Code's credentials file (`CLAUDE_CONFIG_DIR`, `HOME`).
/// A failing provider becomes `ok = false` with `error_text`; it never fails the call.
/// Everything returned lives in `arena`.
/// `history_db` is the history database path, where each attempt, rate-limit
/// cooldown and last-good rows are kept. Without it, or when it cannot be
/// used, no provider is asked: each unit reports why (a polling limit that
/// cannot be remembered cannot be kept).
pub fn fetchAll(arena: Allocator, io: Io, env: *const std.process.Environ.Map, creds: []const types.Credential, now_ms: i64, only: ?[]const u8, history_db: ?[]const u8) !types.Snapshot {
    const units = try buildUnits(arena, io, env, creds, only);
    defer for (units) |*unit| unit.arena_state.deinit();
    try claimAttempts(arena, io, history_db, units, now_ms);
    // One client for the whole call: its connection pool and CA bundle are
    // thread safe, so the concurrent units share one TLS setup. Its allocator
    // must be thread safe too: `smp_allocator` is, and the caller's arena is
    // not assumed to be.
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = io };
    defer client.deinit();
    runAll(arena, &client, units, now_ms, deadline_ms, runUnit);
    try settle(arena, io, history_db, units, now_ms);
    return .{ .generated_at_ms = now_ms, .providers = try collect(arena, creds, units) };
}

fn wanted(only: ?[]const u8, provider: Provider) bool {
    const filter = only orelse return true;
    return mem.eql(u8, filter, provider.id());
}

fn newUnit(provider: Provider, source: Source, label: []const u8, key: []const u8) Unit {
    return .{
        .provider = provider,
        .source = source,
        .label = label,
        .key = key,
        .arena_state = .init(std.heap.smp_allocator),
    };
}

fn buildUnits(arena: Allocator, io: Io, env: *const std.process.Environ.Map, creds: []const types.Credential, only: ?[]const u8) Allocator.Error![]Unit {
    var units: std.ArrayList(Unit) = .empty;
    errdefer for (units.items) |*unit| unit.arena_state.deinit();

    if (wanted(only, .openai)) {
        const logins = try select(arena, creds, openai.handles);
        try appendLogins(arena, &units, .openai, logins);
    }
    if (wanted(only, .anthropic)) {
        const file_path = try anthropic.credentialsPath(arena, env.get("CLAUDE_CONFIG_DIR"), env.get("HOME"));
        for (try anthropic.selectLogins(arena, creds, file_path)) |login| {
            const label = if (login.credential) |cred|
                rows_mod.aliasOf(cred.label, anthropic.provider_name) orelse rows_mod.shortTail(try rows_mod.credentialKey(arena, cred.id), 8)
            else
                "Claude Code";
            const key = try arena.print("{s}.{s}", .{ anthropic.provider_id, if (login.credential) |cred| try rows_mod.credentialKey(arena, cred.id) else "claude-code" });
            try units.append(arena, newUnit(.anthropic, .{ .claude = login }, label, key));
        }
    }
    if (wanted(only, .google_agy)) {
        var accounts: std.ArrayList(google_agy.Account) = .empty;
        try accounts.appendSlice(arena, try google_agy.accountsFromCredentials(arena, creds));
        if (try google_agy.readCliAccount(arena, io)) |cli| try accounts.append(arena, cli);
        try appendAgyAccounts(arena, &units, accounts.items);
    }
    if (wanted(only, .opencode_go)) {
        if (opencode_go.selectConsole(creds) != null or (try opencode_go.selectKeys(arena, creds)).len > 0) {
            try units.append(arena, newUnit(.opencode_go, .{ .go = creds }, opencode_go.provider_name, opencode_go.provider_id));
        }
    }
    return units.toOwnedSlice(arena);
}

fn select(arena: Allocator, creds: []const types.Credential, comptime handles: fn ([]const u8) bool) Allocator.Error![]const types.Credential {
    var out: std.ArrayList(types.Credential) = .empty;
    for (creds) |cred| {
        if (handles(cred.integration_id)) try out.append(arena, cred);
    }
    return out.toOwnedSlice(arena);
}

fn appendLogins(arena: Allocator, units: *std.ArrayList(Unit), provider: Provider, logins: []const types.Credential) Allocator.Error!void {
    for (logins) |login| {
        const key = try rows_mod.credentialKey(arena, login.id);
        const label = rows_mod.aliasOf(login.label, provider.name()) orelse rows_mod.shortTail(key, 8);
        try units.append(arena, newUnit(provider, .{ .login = login }, label, try arena.print("{s}.{s}", .{ provider.id(), key })));
    }
}

/// Each account's rows carry its own key in their ids, so accounts never
/// collide and adding one renames nothing.
fn appendAgyAccounts(arena: Allocator, units: *std.ArrayList(Unit), accounts: []const google_agy.Account) Allocator.Error!void {
    for (accounts) |account| {
        const label = account.label orelse rows_mod.shortTail(account.key, 8);
        try units.append(arena, newUnit(.google_agy, .{ .agy_account = account }, label, try arena.print("{s}.{s}", .{ google_agy.provider_id, account.key })));
    }
}

fn runUnit(client: *std.http.Client, unit: *Unit, now_ms: i64) void {
    // A unit in cooldown already has its outcome: no request.
    if (unit.finished.load(.acquire)) return;
    const arena = unit.arena_state.allocator();
    switch (unit.source) {
        // The token is read again inside `fetchLogin`; this copy only feeds the scrub list.
        .claude => |login| unit.secret = anthropic.fileToken(arena, client.io, login),
        else => {},
    }
    unit.outcome = dispatch(arena, client, unit.source, now_ms) catch |err| switch (err) {
        error.OutOfMemory => .{ .failure = "out of memory" },
    };
    unit.finished.store(true, .release);
}

fn dispatch(arena: Allocator, client: *std.http.Client, source: Source, now_ms: i64) Allocator.Error!rows_mod.Outcome {
    return switch (source) {
        .login => |cred| openai.fetchLogin(arena, client, cred, now_ms),
        .claude => |login| anthropic.fetchLogin(arena, client, login, now_ms),
        .agy_account => |account| google_agy.fetchAccount(arena, client, account, now_ms),
        .go => |creds| opencode_go.fetch(arena, client, creds, now_ms),
    };
}

/// Claim every unit's attempt in one transaction (`provider_state.claim`) before
/// anything is sent. A unit still in cooldown, or asked less than its
/// provider's minimum spacing ago, gets its outcome now (cached rows, or a
/// "retry in" / "next check in" failure) and is marked finished so `runUnit`
/// makes no request. If the state cannot be read or stored (no path, locked,
/// permissions, disk full) every unit fails with that reason and none is
/// polled: a polling limit that cannot be remembered cannot be kept.
fn claimAttempts(arena: Allocator, io: Io, history_db: ?[]const u8, units: []Unit, now_ms: i64) Allocator.Error!void {
    if (units.len == 0) return;
    const db_path = history_db orelse return refuseAll(units, "no history database path");
    const requests = try arena.alloc(provider_state.ClaimRequest, units.len);
    for (units, requests) |unit, *request| request.* = .{ .key = unit.key, .spacing_ms = unit.provider.minSpacingMs() };
    const claims = provider_state.claim(arena, io, db_path, requests, now_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("provider polling state unavailable: {t}", .{err});
            return refuseAll(units, @errorName(err));
        },
    };
    for (units, claims) |*unit, claimed| {
        unit.state = claimed.state;
        const unit_arena = unit.arena_state.allocator();
        unit.outcome = switch (claimed.decision) {
            .poll => continue,
            .cooling => try provider_state.cooldownOutcome(unit_arena, unit.provider.name(), claimed.state, now_ms),
            .spaced => try provider_state.spacedOutcome(unit_arena, unit.provider.name(), claimed.state, unit.provider.minSpacingMs(), now_ms),
        };
        unit.not_polled = true;
        unit.finished.store(true, .release);
    }
}

/// Fail every unit without a request because the polling state is unusable.
fn refuseAll(units: []Unit, reason: []const u8) void {
    for (units) |*unit| {
        const unit_arena = unit.arena_state.allocator();
        unit.outcome = .{ .failure = unit_arena.print("{s} not checked: history database unavailable ({s})", .{ unit.provider.name(), reason }) catch "not checked: history database unavailable" };
        unit.not_polled = true;
        unit.finished.store(true, .release);
    }
}

/// After the run: store each polled unit's answer, merged with what the
/// database holds by then (`provider_state.commit`), and turn a 429 into its
/// cooldown outcome. Failures and timeouts store nothing here: their attempt
/// was claimed before the request.
fn settle(arena: Allocator, io: Io, history_db: ?[]const u8, units: []Unit, now_ms: i64) Allocator.Error!void {
    var settlements: std.ArrayList(provider_state.Settlement) = .empty;
    var owners: std.ArrayList(*Unit) = .empty;
    for (units) |*unit| {
        if (unit.timed_out or unit.not_polled) continue;
        const unit_arena = unit.arena_state.allocator();
        const answer: provider_state.Answer = switch (unit.outcome) {
            .rows => |found| .{ .rows_json = try provider_state.rowsToJson(unit_arena, found) },
            .rate_limited => |limit| .{ .rate_limited = .{ .server_delay_ms = limit.delay_ms, .min_wait_ms = unit.provider.minSpacingMs() } },
            else => continue,
        };
        try settlements.append(arena, .{ .key = unit.key, .attempt_ms = now_ms, .answer = answer });
        try owners.append(arena, unit);
    }
    if (settlements.items.len == 0) return;

    const stored = if (history_db) |db_path|
        provider_state.commit(arena, io, db_path, now_ms, settlements.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                std.log.warn("provider polling state not saved: {t}", .{err});
                break :blk null;
            },
        }
    else
        null;
    for (owners.items, settlements.items, 0..) |unit, settlement, index| {
        if (settlement.answer != .rate_limited) continue;
        const limit = settlement.answer.rate_limited;
        // If the cooldown could not be stored, still report the one this answer asks for.
        const state = if (stored) |states| states[index] else provider_state.rateLimited(unit.state, limit.server_delay_ms, limit.min_wait_ms, now_ms);
        unit.outcome = try provider_state.cooldownOutcome(unit.arena_state.allocator(), unit.provider.name(), state, now_ms);
    }
}

const Event = union(enum) { unit: void, deadline: void };

fn sleepDeadline(io: Io, milliseconds: i64) void {
    io.sleep(.fromMilliseconds(milliseconds), .awake) catch |err| switch (err) {
        // Cancelled because every unit finished first: nothing to report.
        error.Canceled => {},
    };
}

/// Run every unit concurrently and wait until all finish or `deadline` (ms) passes;
/// units still running then are cancelled and marked `timed_out`. If the `Io`
/// cannot run tasks concurrently, units run one after the other without a
/// deadline.
fn runAll(arena: Allocator, client: *std.http.Client, units: []Unit, now_ms: i64, deadline: i64, comptime run: fn (*std.http.Client, *Unit, i64) void) void {
    if (units.len == 0) return;
    const io = client.io;
    const buffer = arena.alloc(Event, units.len + 1) catch {
        for (units) |*unit| run(client, unit, now_ms);
        return;
    };
    var group: Io.Select(Event) = .init(io, buffer);
    group.concurrent(.deadline, sleepDeadline, .{ io, deadline }) catch |err| switch (err) {
        // No concurrency: run the units one after the other, without a deadline.
        error.ConcurrencyUnavailable => {
            for (units) |*unit| run(client, unit, now_ms);
            return;
        },
    };
    // `Io.async` may run a task on the calling thread once the pool is busy,
    // where the deadline could not cancel it, so units start with `concurrent`.
    // A unit that cannot get a task runs inline after the others have started
    // (without a deadline of its own).
    var pending: usize = 0;
    var inline_runs: usize = 0;
    for (units) |*unit| {
        group.concurrent(.unit, run, .{ client, unit, now_ms }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => {
                inline_runs += 1;
                unit.inline_run = true;
                continue;
            },
        };
        pending += 1;
    }
    if (inline_runs > 0) {
        for (units) |*unit| {
            if (unit.inline_run) run(client, unit, now_ms);
        }
    }

    while (pending > 0) {
        const event = group.await() catch break;
        switch (event) {
            .unit => pending -= 1,
            .deadline => {
                for (units) |*unit| unit.timed_out = !unit.finished.load(.acquire);
                break;
            },
        }
    }
    group.cancelDiscard();
}

fn collect(arena: Allocator, creds: []const types.Credential, units: []const Unit) Allocator.Error![]const types.ProviderResult {
    var secrets: std.ArrayList([]const u8) = .empty;
    for (creds) |cred| try collectSecrets(arena, &secrets, cred.value, 0);
    // Tokens that are not in the credentials: the Antigravity CLI's (from the
    // secret service) and the one in Claude Code's credentials file.
    for (units) |unit| {
        if (unit.secret) |token| try appendSecret(arena, &secrets, token);
        switch (unit.source) {
            .agy_account => |account| if (account.access) |token| try appendSecret(arena, &secrets, token),
            else => {},
        }
    }

    var results: std.ArrayList(types.ProviderResult) = .empty;
    for (std.enums.values(Provider)) |provider| {
        if (try providerResult(arena, creds, units, provider, secrets.items)) |result| try results.append(arena, result);
    }
    return results.toOwnedSlice(arena);
}

fn providerResult(
    arena: Allocator,
    creds: []const types.Credential,
    units: []const Unit,
    provider: Provider,
    secrets: []const []const u8,
) Allocator.Error!?types.ProviderResult {
    var unit_count: usize = 0;
    for (units) |unit| unit_count += @intFromBool(unit.provider == provider);
    if (unit_count == 0) return null;

    var rows: std.ArrayList(types.Row) = .empty;
    var failures: std.ArrayList(u8) = .empty;
    var failure_count: usize = 0;
    for (units) |unit| {
        if (unit.provider != provider) continue;
        const outcome: rows_mod.Outcome = if (unit.timed_out)
            .{ .failure = "timed out waiting for the provider" }
        else
            unit.outcome;
        // `settle` already turned rate limits into cooldown outcomes; this is
        // only the fallback for one that reaches here unsettled.
        const failure: ?[]const u8 = switch (outcome) {
            .failure => |text| text,
            .rate_limited => try arena.print("{s} is rate limiting quota checks, try again later", .{provider.name()}),
            else => null,
        };
        if (outcome == .rows) {
            for (outcome.rows) |row| try rows.append(arena, try rows_mod.cloneRow(arena, row));
        }
        if (failure) |text| {
            const clean = try http.scrub(arena, text, secrets, 200);
            if (failure_count > 0) try failures.appendSlice(arena, "; ");
            if (unit_count > 1) {
                const label = try http.scrub(arena, unit.label, secrets, 40);
                try failures.print(arena, "{s}: ", .{label});
            }
            try failures.appendSlice(arena, clean);
            failure_count += 1;
        }
    }
    if (rows.items.len == 0 and failure_count == 0) return null;

    try finishAccounts(arena, creds, rows.items);
    return .{
        .id = provider.id(),
        .name = provider.name(),
        .ok = failure_count == 0,
        .error_text = if (failure_count == 0) null else try failures.toOwnedSlice(arena),
        .rows = try rows.toOwnedSlice(arena),
    };
}

/// Make account names tell logins apart: repeats get a number, unnamed logins
/// of a multi-login provider get "Login n", and the login OpenCode uses is
/// marked "(active)" when there are several.
fn finishAccounts(arena: Allocator, creds: []const types.Credential, rows: []types.Row) Allocator.Error!void {
    var groups: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        const id = row.credential_id orelse continue;
        if (!containsText(groups.items, id)) try groups.append(arena, id);
    }
    if (groups.items.len < 2) return;

    const names = try arena.alloc(?[]const u8, groups.items.len);
    for (groups.items, names, 0..) |id, *name, index| {
        var base: ?[]const u8 = null;
        for (rows) |row| {
            if (row.credential_id != null and mem.eql(u8, row.credential_id.?, id)) {
                base = row.account;
                break;
            }
        }
        var repeats: usize = 0;
        if (base) |text| {
            for (groups.items[0..index], names[0..index]) |_, earlier| {
                if (earlier != null and sameBase(earlier.?, text)) repeats += 1;
            }
        }
        name.* = if (base) |text|
            (if (repeats == 0) text else try arena.print("{s} {d}", .{ text, repeats + 1 }))
        else
            try arena.print("Login {d}", .{index + 1});
        if (isActive(creds, id)) name.* = try arena.print("{s} (active)", .{name.*.?});
    }
    for (rows) |*row| {
        const id = row.credential_id orelse continue;
        for (groups.items, names) |group_id, name| {
            if (mem.eql(u8, group_id, id)) row.account = name;
        }
    }
}

/// Whether `candidate` is `base` or `base` plus a repeat number / active mark.
fn sameBase(candidate: []const u8, base: []const u8) bool {
    if (!mem.startsWith(u8, candidate, base)) return false;
    const rest = candidate[base.len..];
    if (rest.len == 0) return true;
    var index: usize = 0;
    if (rest[0] == ' ') {
        index = 1;
        while (index < rest.len and std.ascii.isDigit(rest[index])) index += 1;
    }
    return mem.eql(u8, rest[index..], "") or mem.eql(u8, rest[index..], " (active)");
}

fn isActive(creds: []const types.Credential, id: []const u8) bool {
    for (creds) |cred| if (mem.eql(u8, cred.id, id)) return cred.active;
    return false;
}

fn containsText(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (mem.eql(u8, item, needle)) return true;
    return false;
}

fn appendSecret(arena: Allocator, out: *std.ArrayList([]const u8), token: []const u8) Allocator.Error!void {
    if (token.len >= 6) try out.append(arena, token);
}

/// Every string in a credential value (depth-limited), for scrubbing error text.
fn collectSecrets(arena: Allocator, out: *std.ArrayList([]const u8), value: std.json.Value, depth: u8) Allocator.Error!void {
    if (depth > 4) return;
    switch (value) {
        .string => |text| try appendSecret(arena, out, text),
        .object => |object| for (object.values()) |child| try collectSecrets(arena, out, child, depth + 1),
        .array => |items| for (items.items) |child| try collectSecrets(arena, out, child, depth + 1),
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn credential(arena: Allocator, id: []const u8, integration_id: []const u8, label: []const u8, active: bool, json: []const u8) !types.Credential {
    return .{
        .id = id,
        .integration_id = integration_id,
        .label = label,
        .active = active,
        .value = (try http.parseJson(arena, json)).?,
    };
}

/// A history database path inside `tmp` (nothing is created yet).
fn historyPath(arena: Allocator, tmp: *testing.TmpDir) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });
}

test "no credentials gives an empty snapshot without network" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    // `only` names a provider with no Google AGY lookup, so no process is spawned.
    const snapshot = try fetchAll(arena_state.allocator(), testing.io, &env, &.{}, 1234, "openai", null);
    try testing.expectEqual(@as(i64, 1234), snapshot.generated_at_ms);
    try testing.expectEqual(@as(usize, 0), snapshot.providers.len);
}

test "logins that cannot be queried become scrubbed provider errors, no network" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        try credential(arena, "con_aaaaaaaa", "openai", "", false, "{\"type\":\"oauth\",\"access\":\"expired-secret-token\",\"expires\":10}"),
        try credential(arena, "con_bbbbbbbb", "openai", "Work", true, "{\"type\":\"key\",\"key\":\"sk-placeholder-key\"}"),
        try credential(arena, "con_cccccccc", "anthropic", "", false, "{\"type\":\"oauth\",\"access\":\"another-token\",\"expires\":10}"),
        try credential(arena, "con_dddddddd", "anthropic", "", false, "{\"type\":\"oauth\",\"access\":\"fake\",\"commonAuthPlaceholder\":true}"),
    };
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const history_db = try historyPath(arena, &tmp);
    const snapshot = try fetchAll(arena, testing.io, &env, &creds, 1_766_000_000_000, "openai", history_db);
    try testing.expectEqual(@as(usize, 1), snapshot.providers.len);
    const result = snapshot.providers[0];
    try testing.expectEqualStrings("openai", result.id);
    try testing.expect(!result.ok);
    try testing.expectEqualStrings("aaaaaaaa: " ++ http.login_expired_text, result.error_text.?);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqualStrings("openai.con_bbbbbbbb.status", result.rows[0].id);
    try testing.expectEqualStrings("con_bbbbbbbb", result.rows[0].credential_id.?);

    const anthropic_snapshot = try fetchAll(arena, testing.io, &env, &creds, 1_766_000_000_000, "anthropic", history_db);
    try testing.expectEqual(@as(usize, 1), anthropic_snapshot.providers.len);
    try testing.expectEqualStrings(http.login_expired_text, anthropic_snapshot.providers[0].error_text.?);
}

test "error text never contains a credential secret" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{try credential(arena, "c", "openai", "", false, "{\"type\":\"oauth\",\"access\":\"super-secret-access\"}")};
    var secrets: std.ArrayList([]const u8) = .empty;
    for (creds) |cred| try collectSecrets(arena, &secrets, cred.value, 0);
    const clean = try http.scrub(arena, "request with super-secret-access failed", secrets.items, 200);
    try testing.expectEqualStrings("request with [redacted] failed", clean);
}

test "accounts of several logins are numbered, named and marked active" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const creds = [_]types.Credential{
        try credential(arena, "a", "openai", "", false, "null"),
        try credential(arena, "b", "openai", "", true, "null"),
        try credential(arena, "c", "openai", "", false, "null"),
    };
    var rows = [_]types.Row{
        .{ .id = "openai.a.weekly", .provider_id = "openai", .account = "Plus", .credential_id = "a", .label = "Weekly", .value_text = "" },
        .{ .id = "openai.b.weekly", .provider_id = "openai", .account = "Plus", .credential_id = "b", .label = "Weekly", .value_text = "" },
        .{ .id = "openai.c.status", .provider_id = "openai", .account = null, .credential_id = "c", .label = "Status", .value_text = "" },
    };
    try finishAccounts(arena, &creds, &rows);
    try testing.expectEqualStrings("Plus", rows[0].account.?);
    try testing.expectEqualStrings("Plus 2 (active)", rows[1].account.?);
    try testing.expectEqualStrings("Login 3", rows[2].account.?);
}

fn finishInstantly(_: *std.http.Client, unit: *Unit, _: i64) void {
    unit.outcome = .skip;
    unit.finished.store(true, .release);
}

fn hang(client: *std.http.Client, unit: *Unit, _: i64) void {
    client.io.sleep(.fromSeconds(30), .awake) catch return;
    unit.outcome = .skip;
    unit.finished.store(true, .release);
}

fn hangBriefly(client: *std.http.Client, unit: *Unit, _: i64) void {
    client.io.sleep(.fromSeconds(4), .awake) catch return;
    unit.outcome = .skip;
    unit.finished.store(true, .release);
}

fn testUnit() Unit {
    return newUnit(.openai, .{ .login = .{ .id = "x", .integration_id = "openai" } }, "x", "openai.x");
}

test "runAll waits for quick units" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = testing.io };
    defer client.deinit();
    var units = [_]Unit{ testUnit(), testUnit() };
    defer for (&units) |*unit| unit.arena_state.deinit();
    runAll(arena_state.allocator(), &client, &units, 0, 5_000, finishInstantly);
    for (units) |unit| {
        try testing.expect(!unit.timed_out);
        try testing.expect(unit.outcome == .skip);
    }
}

test "runAll cancels units past the deadline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = testing.io };
    defer client.deinit();
    var units = [_]Unit{ testUnit(), testUnit() };
    defer for (&units) |*unit| unit.arena_state.deinit();
    const started = Io.Clock.awake.now(testing.io);
    runAll(arena_state.allocator(), &client, &units, 0, 100, hang);
    const elapsed = started.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(elapsed.toMilliseconds() < 10_000);
    for (units) |unit| try testing.expect(unit.timed_out);
}

test "runAll cancels every straggler even when the pool's async limit is tiny" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // `Io.async` past the limit runs the task on the calling thread, where no
    // deadline can cancel it; units must start with `concurrent` (B1).
    var threaded: Io.Threaded = .init(std.heap.smp_allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = threaded.io() };
    defer client.deinit();
    var units: [8]Unit = undefined;
    for (&units) |*unit| unit.* = testUnit();
    defer for (&units) |*unit| unit.arena_state.deinit();
    const started = Io.Clock.awake.now(client.io);
    runAll(arena_state.allocator(), &client, &units, 0, 200, hangBriefly);
    const elapsed = started.durationTo(Io.Clock.awake.now(client.io));
    try testing.expect(elapsed.toMilliseconds() < 3_000);
    for (units) |unit| try testing.expect(unit.timed_out);
}

test "integration ids come from the providers" {
    var seen = std.StringHashMap(void).init(testing.allocator);
    defer seen.deinit();
    for (integration_ids) |id| try seen.put(id, {});
    try testing.expectEqual(integration_ids.len, seen.count());
    for ([_][]const u8{ "openai", "codex", "chatgpt", "anthropic", "google-agy", "opencode-agy-auth", "google-agy-auth", "google", "opencode", "opencode-go" }) |id| {
        try testing.expect(seen.contains(id));
    }
}

var stalled_url: []const u8 = "";

fn stalledRequest(client: *std.http.Client, unit: *Unit, _: i64) void {
    const arena = unit.arena_state.allocator();
    const reply = http.send(arena, client, .{ .url = stalled_url }) catch {
        unit.outcome = .{ .failure = "cancelled" };
        unit.finished.store(true, .release);
        return;
    };
    unit.outcome = if (reply.ok()) .skip else .{ .failure = "unexpected reply" };
    unit.finished.store(true, .release);
}

test "a real HTTP request that never answers is cancelled at the deadline" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A listener that accepts connections in the kernel but never replies.
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{});
    defer server.deinit(testing.io);
    stalled_url = try arena.print("http://127.0.0.1:{d}/usage", .{server.socket.address.getPort()});

    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = testing.io };
    defer client.deinit();
    var units = [_]Unit{ testUnit(), testUnit() };
    defer for (&units) |*unit| unit.arena_state.deinit();
    const started = Io.Clock.awake.now(testing.io);
    runAll(arena, &client, &units, 0, 300, stalledRequest);
    const elapsed = started.durationTo(Io.Clock.awake.now(testing.io));
    try testing.expect(elapsed.toMilliseconds() < 5_000);
    for (units) |unit| try testing.expect(unit.timed_out);
}

test "claude agent credential reads Claude Code's file located by CLAUDE_CONFIG_DIR" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".credentials.json", .data = "{\"claudeAiOauth\":{\"accessToken\":\"file-secret-token\",\"expiresAt\":5,\"subscriptionType\":\"max\"}}" });
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("CLAUDE_CONFIG_DIR", try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    const history_db = try Io.Dir.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "state", "history.sqlite" });

    const creds = [_]types.Credential{try credential(arena, "agent-1", "claude-agent", "", true, "{\"type\":\"external\",\"methodID\":\"claude\"}")};
    const snapshot = try fetchAll(arena, testing.io, &env, &creds, 1_766_000_000_000, "anthropic", history_db);
    try testing.expectEqual(@as(usize, 1), snapshot.providers.len);
    try testing.expect(!snapshot.providers[0].ok);
    try testing.expectEqualStrings("login expired — open Claude Code to refresh it", snapshot.providers[0].error_text.?);

    // No OpenCode credential and no file: nothing to report, not an error.
    var empty_env = std.process.Environ.Map.init(testing.allocator);
    defer empty_env.deinit();
    try empty_env.put("CLAUDE_CONFIG_DIR", "/nonexistent-orch-usage-test");
    const none = try fetchAll(arena, testing.io, &empty_env, &.{}, 1_766_000_000_000, "anthropic", history_db);
    try testing.expectEqual(@as(usize, 0), none.providers.len);
}

test "tokens read outside the credentials (CLI secret, Claude Code file) are scrubbed too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var units = [_]Unit{
        newUnit(.google_agy, .{ .agy_account = .{ .key = "cli", .credential_id = null, .label = null, .access = "agy-cli-secret-token", .expires_ms = null, .project_id = null, .is_cli = true } }, "CLI", "google-agy.cli"),
        newUnit(.anthropic, .{ .claude = .{ .credential = null, .file_path = "/x" } }, "Claude Code", "anthropic.claude-code"),
    };
    defer for (&units) |*unit| unit.arena_state.deinit();
    units[0].outcome = .{ .failure = "request with agy-cli-secret-token failed" };
    units[1].secret = "claude-file-secret-token";
    units[1].outcome = .{ .failure = "request with claude-file-secret-token failed" };

    const results = try collect(arena, &.{}, &units);
    try testing.expectEqual(@as(usize, 2), results.len);
    for (results) |result| {
        try testing.expect(mem.find(u8, result.error_text.?, "secret-token") == null);
        try testing.expect(mem.find(u8, result.error_text.?, "[redacted]") != null);
    }
}

fn oauthCredential(arena: Allocator, id: []const u8) !types.Credential {
    return credential(arena, id, "anthropic", "", true, "{\"type\":\"oauth\",\"access\":\"live-looking-token\",\"expires\":4102444800000}");
}

test "a unit in cooldown makes no request and shows its cached rows, stale" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });

    const good = [_]types.Row{.{ .id = "anthropic.c1.five_hour", .provider_id = "anthropic", .credential_id = "c1", .label = "5h", .window = .five_hour, .percent_remaining = 64, .value_text = "64% left" }};
    const minute = std.time.ms_per_min;
    const now: i64 = 1_766_000_000_000;
    const stored = provider_state.rateLimited(provider_state.succeeded(try provider_state.rowsToJson(arena, &good), now - 12 * minute), null, 0, now - 2 * minute);
    try provider_state.save(arena, testing.io, db_path, &.{.{ .key = "anthropic.c1", .state = stored }});

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    // Were the unit not skipped, a request to the real API would be made.
    const creds = [_]types.Credential{try oauthCredential(arena, "c1")};
    const snapshot = try fetchAll(arena, testing.io, &env, &creds, now, "anthropic", db_path);
    try testing.expectEqual(@as(usize, 1), snapshot.providers.len);
    const result = snapshot.providers[0];
    try testing.expect(result.ok);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expect(result.rows[0].stale);
    try testing.expectEqualStrings("cached 12m ago · rate limited, retry in 3m", result.rows[0].detail_text);
    try testing.expectEqual(@as(f64, 64), result.rows[0].percent_remaining.?);
    // The cooldown is unchanged: skipping is not another strike.
    const after = try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"});
    try testing.expectEqual(stored.retry_after_ms, after[0].retry_after_ms);
    try testing.expectEqual(@as(u32, 1), after[0].strikes);
}

test "a cooldown with no cache is a failure; an unusable database means no polling" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });
    const now: i64 = 1_766_000_000_000;
    try provider_state.save(arena, testing.io, db_path, &.{.{ .key = "anthropic.c1", .state = provider_state.rateLimited(.{}, null, 0, now) }});

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const creds = [_]types.Credential{try oauthCredential(arena, "c1")};
    const snapshot = try fetchAll(arena, testing.io, &env, &creds, now, "anthropic", db_path);
    try testing.expect(!snapshot.providers[0].ok);
    try testing.expectEqualStrings("Claude is rate limiting quota checks, retry in 5m", snapshot.providers[0].error_text.?);

    // A path that is a directory cannot be opened as a database: nothing is
    // polled (a valid token would have hit the real API), each unit says why.
    const broken = try fetchAll(arena, testing.io, &env, &creds, now, "anthropic", dir);
    try testing.expect(!broken.providers[0].ok);
    try testing.expectEqualStrings("Claude not checked: history database unavailable (CannotOpen)", broken.providers[0].error_text.?);
    // No history path at all is the same.
    const unpathed = try fetchAll(arena, testing.io, &env, &creds, now, "anthropic", null);
    try testing.expectEqualStrings("Claude not checked: history database unavailable (no history database path)", unpathed.providers[0].error_text.?);
}

test "settle turns a 429 into a cooldown, serves the cache and escalates; a success clears it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });
    const minute = std.time.ms_per_min;
    var now: i64 = 1_766_000_000_000;

    const good = [_]types.Row{.{ .id = "anthropic.c1.weekly", .provider_id = "anthropic", .label = "Weekly", .percent_remaining = 40, .value_text = "40% left" }};
    var unit = newUnit(.anthropic, .{ .claude = .{ .credential = null, .file_path = null } }, "Claude", "anthropic.c1");
    defer unit.arena_state.deinit();

    // 1. A success is stored.
    unit.outcome = .{ .rows = &good };
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);
    var stored = (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0];
    try testing.expectEqual(@as(?i64, now), stored.last_ok_ms);
    try testing.expectEqual(@as(?i64, null), stored.retry_after_ms);

    // 2. The next answer is 429 without Retry-After: 5 minutes, cached rows shown.
    now += 10 * minute;
    unit.state = stored;
    unit.outcome = .{ .rate_limited = .{} };
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);
    try testing.expect(unit.outcome == .rows);
    try testing.expect(unit.outcome.rows[0].stale);
    try testing.expectEqualStrings("cached 10m ago · rate limited, retry in 5m", unit.outcome.rows[0].detail_text);
    stored = (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0];
    try testing.expectEqual(@as(?i64, now + 5 * minute), stored.retry_after_ms);

    // 3. Still cooling: a settle changes nothing.
    now += 2 * minute;
    unit.state = stored;
    unit.outcome = .{ .failure = "unused" };
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);
    try testing.expectEqual(stored.retry_after_ms, (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0].retry_after_ms);

    // 4. After the cooldown, another 429 backs off 10 minutes.
    now += 4 * minute;
    unit.state = stored;
    unit.outcome = .{ .rate_limited = .{} };
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);
    stored = (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0];
    try testing.expectEqual(@as(?i64, now + 10 * minute), stored.retry_after_ms);
    try testing.expectEqual(@as(u32, 2), stored.strikes);

    // 5. A success clears it.
    now += 11 * minute;
    unit.state = stored;
    unit.outcome = .{ .rows = &good };
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);
    stored = (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0];
    try testing.expectEqual(@as(?i64, null), stored.retry_after_ms);
    try testing.expectEqual(@as(u32, 0), stored.strikes);
}

test "a 429 that cannot be stored still reports its cooldown" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory cannot be opened as a database.
    const unusable = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var unit = newUnit(.anthropic, .{ .claude = .{ .credential = null, .file_path = null } }, "Claude", "anthropic.c1");
    defer unit.arena_state.deinit();
    unit.outcome = .{ .rate_limited = .{ .delay_ms = 20 * std.time.ms_per_min } };
    try settle(arena, testing.io, unusable, (&unit)[0..1], 1000);
    try testing.expectEqualStrings("Claude is rate limiting quota checks, retry in 20m", unit.outcome.failure);
}

test "minimum fetch spacing: Claude 5 minutes, the others 1 minute" {
    try testing.expectEqual(@as(i64, 300_000), Provider.anthropic.minSpacingMs());
    try testing.expectEqual(@as(i64, 60_000), Provider.openai.minSpacingMs());
    try testing.expectEqual(@as(i64, 60_000), Provider.google_agy.minSpacingMs());
    try testing.expectEqual(@as(i64, 60_000), Provider.opencode_go.minSpacingMs());
}

test "a recent success is served stale without a request or a strike; an older one is fetched" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const db_path = try Io.Dir.path.join(arena, &.{ dir, "history.sqlite" });

    const good = [_]types.Row{.{ .id = "openai.c1.weekly", .provider_id = "openai", .credential_id = "c1", .label = "Weekly", .window = .weekly, .percent_remaining = 55, .value_text = "55% left" }};
    const json = try provider_state.rowsToJson(arena, &good);
    const now: i64 = 1_766_000_000_000;
    // An expired login: a real fetch fails ("login expired") without any network.
    const creds = [_]types.Credential{try credential(arena, "c1", "openai", "", true, "{\"type\":\"oauth\",\"access\":\"tok-expired\",\"expires\":5}")};
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    // 30 s ago: inside the 1 minute spacing, so the cache is served.
    const recent = provider_state.succeeded(json, now - 30_000);
    try provider_state.save(arena, testing.io, db_path, &.{.{ .key = "openai.c1", .state = recent }});
    const cached = try fetchAll(arena, testing.io, &env, &creds, now, "openai", db_path);
    try testing.expect(cached.providers[0].ok);
    try testing.expect(cached.providers[0].rows[0].stale);
    try testing.expectEqualStrings("cached 1m ago", cached.providers[0].rows[0].detail_text);
    const kept = (try provider_state.load(arena, testing.io, db_path, &.{"openai.c1"}))[0];
    try testing.expectEqual(@as(?i64, now - 30_000), kept.last_ok_ms);
    try testing.expectEqual(@as(u32, 0), kept.strikes);
    try testing.expectEqual(@as(?i64, null), kept.retry_after_ms);

    // 90 s ago: old enough, so the unit is fetched (and fails offline).
    try provider_state.save(arena, testing.io, db_path, &.{.{ .key = "openai.c1", .state = provider_state.succeeded(json, now - 90_000) }});
    const fetched = try fetchAll(arena, testing.io, &env, &creds, now, "openai", db_path);
    try testing.expect(!fetched.providers[0].ok);
    try testing.expectEqualStrings(http.login_expired_text, fetched.providers[0].error_text.?);
}

test "a failed poll counts towards the spacing: the next call within it makes no request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try historyPath(arena, &tmp);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const minute = std.time.ms_per_min;
    const now: i64 = 1_766_000_000_000;
    // An expired login fails on its own without any request; it stands in for a
    // 401, a 5xx or a timeout: an attempt with no success.
    const expired = [_]types.Credential{try credential(arena, "c1", "anthropic", "", true, "{\"type\":\"oauth\",\"access\":\"tok-expired\",\"expires\":5}")};

    const first = try fetchAll(arena, testing.io, &env, &expired, now, "anthropic", db_path);
    try testing.expectEqualStrings(http.login_expired_text, first.providers[0].error_text.?);
    // No cache: the user is told when the next check comes, not left to a retry.
    const second = try fetchAll(arena, testing.io, &env, &expired, now + minute, "anthropic", db_path);
    try testing.expect(!second.providers[0].ok);
    try testing.expectEqualStrings("Claude checked 1m ago, next check in 4m", second.providers[0].error_text.?);
    const third = try fetchAll(arena, testing.io, &env, &expired, now + 5 * minute, "anthropic", db_path);
    try testing.expectEqualStrings(http.login_expired_text, third.providers[0].error_text.?);

    // With cached rows from an earlier success, they are shown, stale.
    const good = [_]types.Row{.{ .id = "anthropic.c1.weekly", .provider_id = "anthropic", .credential_id = "c1", .label = "Weekly", .percent_remaining = 40, .value_text = "40% left" }};
    try provider_state.save(arena, testing.io, db_path, &.{.{ .key = "anthropic.c1", .state = .{
        .last_ok_ms = now - 20 * minute,
        .last_rows_json = try provider_state.rowsToJson(arena, &good),
        .last_attempt_ms = now - 20 * minute,
    } }});
    const polled = try fetchAll(arena, testing.io, &env, &expired, now, "anthropic", db_path);
    try testing.expectEqualStrings(http.login_expired_text, polled.providers[0].error_text.?);
    const served = try fetchAll(arena, testing.io, &env, &expired, now + minute, "anthropic", db_path);
    try testing.expect(served.providers[0].ok);
    try testing.expect(served.providers[0].rows[0].stale);
    try testing.expectEqualStrings("cached 21m ago", served.providers[0].rows[0].detail_text);
}

test "a poll that timed out is remembered as an attempt, with no success" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try historyPath(arena, &tmp);
    const now: i64 = 1_766_000_000_000;

    var unit = newUnit(.anthropic, .{ .claude = .{ .credential = null, .file_path = null } }, "Claude", "anthropic.c1");
    defer unit.arena_state.deinit();
    try claimAttempts(arena, testing.io, db_path, (&unit)[0..1], now);
    try testing.expect(!unit.not_polled);
    // The request hung and was cancelled at the deadline.
    unit.timed_out = true;
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);

    const stored = (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0];
    try testing.expectEqual(@as(?i64, now), stored.last_attempt_ms);
    try testing.expectEqual(@as(?i64, null), stored.last_ok_ms);
    var again = newUnit(.anthropic, .{ .claude = .{ .credential = null, .file_path = null } }, "Claude", "anthropic.c1");
    defer again.arena_state.deinit();
    try claimAttempts(arena, testing.io, db_path, (&again)[0..1], now + 2 * std.time.ms_per_min);
    try testing.expect(again.not_polled);
    try testing.expectEqualStrings("Claude checked 2m ago, next check in 3m", again.outcome.failure);
}

test "a Retry-After shorter than Claude's spacing still waits the full 5 minutes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try historyPath(arena, &tmp);
    const now: i64 = 1_766_000_000_000;

    var unit = newUnit(.anthropic, .{ .claude = .{ .credential = null, .file_path = null } }, "Claude", "anthropic.c1");
    defer unit.arena_state.deinit();
    try claimAttempts(arena, testing.io, db_path, (&unit)[0..1], now);
    unit.outcome = .{ .rate_limited = .{ .delay_ms = 10_000 } };
    try settle(arena, testing.io, db_path, (&unit)[0..1], now);
    try testing.expectEqualStrings("Claude is rate limiting quota checks, retry in 5m", unit.outcome.failure);
    const stored = (try provider_state.load(arena, testing.io, db_path, &.{"anthropic.c1"}))[0];
    try testing.expectEqual(@as(?i64, now + 5 * std.time.ms_per_min), stored.retry_after_ms);

    // The others only wait their own minute.
    var other = newUnit(.openai, .{ .login = .{ .id = "x", .integration_id = "openai" } }, "x", "openai.x");
    defer other.arena_state.deinit();
    try claimAttempts(arena, testing.io, db_path, (&other)[0..1], now);
    other.outcome = .{ .rate_limited = .{ .delay_ms = 10_000 } };
    try settle(arena, testing.io, db_path, (&other)[0..1], now);
    const quick = (try provider_state.load(arena, testing.io, db_path, &.{"openai.x"}))[0];
    try testing.expectEqual(@as(?i64, now + std.time.ms_per_min), quick.retry_after_ms);
}
