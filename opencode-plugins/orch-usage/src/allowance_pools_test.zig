//! Pool identity: readings stored without a login join the account they belong to, and pools
//! are named after the account, never after a credential id.
const std = @import("std");
const mem = std.mem;
const allowance = @import("allowance.zig");
const format = @import("allowance_format.zig");
const plans_mod = @import("allowance_plans.zig");
const t = @import("allowance_testing.zig");
const history = @import("history.zig");
const google_agy = @import("provider_google_agy.zig");
const types = @import("types.zig");

const Allocator = mem.Allocator;

const hour = t.hour;
const t0 = t.t0;

fn arenaFor() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

const max_prices = "{\"plans\":{\"anthropic\":{\"max_5x\":100}}}";

test "legacy Anthropic readings join the one live login" {
    var arena = arenaFor();
    defer arena.deinit();
    const weekly: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly", .window = .weekly };
    const fable_legacy: t.Opts = .{ .provider = "anthropic", .row = "anthropic.weekly_fable", .pool = "weekly_fable", .window = .weekly };
    const live: t.Opts = .{ .provider = "anthropic", .row = "anthropic.cred_286.weekly", .login = "cred_286", .plan = "max_5x", .account = "Max 5x", .window = .weekly };
    var live_fable = live;
    live_fable.row = "anthropic.cred_286.weekly_fable";
    live_fable.pool = "weekly_fable";
    const readings = [_]types.Reading{
        t.reading(t0, 100, weekly),
        t.reading(t0 + hour, 99, weekly),
        t.reading(t0, 100, fable_legacy),
        t.reading(t0 + hour, 98, fable_legacy),
        t.reading(t0 + 2 * hour, 98, live),
        t.reading(t0 + 3 * hour, 97, live),
        t.reading(t0 + 2 * hour, 97, live_fable),
        t.reading(t0 + 3 * hour, 96, live_fable),
    };
    const report = try t.run(arena.allocator(), &readings, &.{}, max_prices);
    // One pool per limit, not one per history half.
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    const general = t.poolNamed(report, "anthropic").?;
    try std.testing.expectEqualStrings("Claude · Max 5x", general.label);
    try std.testing.expectEqual(@as(f64, 100), general.plan_usd_month.?);
    const fable = t.poolNamed(report, "anthropic.weekly_fable").?;
    try std.testing.expectEqualStrings("Claude · Max 5x · Fable weekly", fable.label);
    // The legacy and live halves are one series: all three consecutive spans burn.
    try std.testing.expect(mem.find(u8, general.note, "No consumption") == null);
}

test "legacy OpenAI readings go to the login with their plan" {
    var arena = arenaFor();
    defer arena.deinit();
    const legacy_plus: t.Opts = .{ .row = "openai.weekly", .plan = "plus", .window = .weekly };
    const legacy_go: t.Opts = .{ .row = "openai.weekly", .plan = "go", .window = .weekly };
    const plus: t.Opts = .{ .row = "openai.a.weekly", .login = "a", .plan = "plus", .account = "Plus", .window = .weekly };
    const go: t.Opts = .{ .row = "openai.b.weekly", .login = "b", .plan = "go", .account = "Nubank (go)", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, legacy_plus),    t.reading(t0 + hour, 99, legacy_plus),
        t.reading(t0, 100, legacy_go),      t.reading(t0 + hour, 98, legacy_go),
        t.reading(t0 + 2 * hour, 99, plus), t.reading(t0 + 3 * hour, 98, plus),
        t.reading(t0 + 2 * hour, 98, go),   t.reading(t0 + 3 * hour, 96, go),
    };
    const report = try t.run(arena.allocator(), &readings, &.{}, "{\"plans\":{\"openai\":{\"go\":8}}}");
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    try std.testing.expectEqualStrings("OpenAI · Plus", t.poolNamed(report, "openai:a").?.label);
    try std.testing.expectEqualStrings("OpenAI · Nubank (go)", t.poolNamed(report, "openai:b").?.label);
    try std.testing.expectEqual(@as(f64, 8), t.poolNamed(report, "openai:b").?.plan_usd_month.?);
}

test "an ambiguous legacy reading stays a separate pool" {
    var arena = arenaFor();
    defer arena.deinit();
    const legacy: t.Opts = .{ .row = "openai.weekly", .plan = "plus", .window = .weekly };
    const a: t.Opts = .{ .row = "openai.a.weekly", .login = "a", .plan = "plus", .account = "Plus", .window = .weekly };
    const b: t.Opts = .{ .row = "openai.b.weekly", .login = "b", .plan = "plus", .account = "Work", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, legacy),
        t.reading(t0 + hour, 99, legacy),
        t.reading(t0, 100, a),
        t.reading(t0 + hour, 99, a),
        t.reading(t0, 100, b),
        t.reading(t0 + hour, 99, b),
    };
    const report = try t.run(arena.allocator(), &readings, &.{}, t.default_plans);
    try std.testing.expectEqual(@as(usize, 3), report.pools.len);
    try std.testing.expect(t.poolNamed(report, "openai") != null);
    // Three series now count as three logins, so the unabsorbed one is told apart too.
    try std.testing.expect(t.poolNamed(report, "openai:a") != null);
}

test "an absorbed legacy login does not raise the login count" {
    var arena = arenaFor();
    defer arena.deinit();
    const legacy: t.Opts = .{ .row = "openai.weekly", .window = .weekly };
    const live: t.Opts = .{ .row = "openai.a.weekly", .login = "a", .plan = "plus", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, legacy),
        t.reading(t0 + hour, 99, legacy),
        t.reading(t0 + 2 * hour, 98, live),
        t.reading(t0 + 3 * hour, 97, live),
    };
    const report = try t.run(arena.allocator(), &readings, &.{}, t.default_plans);
    try std.testing.expectEqual(@as(usize, 1), report.pools.len);
    // One login: no ":login" suffix, so messages without a login id still count as its own.
    try std.testing.expectEqualStrings("openai", report.pools[0].id);
}

test "readings of another pool or window do not absorb" {
    var arena = arenaFor();
    defer arena.deinit();
    const legacy: t.Opts = .{ .row = "openai.five_hour", .window = .five_hour };
    const live: t.Opts = .{ .row = "openai.a.weekly", .login = "a", .window = .weekly };
    const readings = [_]types.Reading{
        t.reading(t0, 100, legacy),
        t.reading(t0 + hour, 99, legacy),
        t.reading(t0, 100, live),
        t.reading(t0 + hour, 99, live),
    };
    const report = try t.run(arena.allocator(), &readings, &.{}, t.default_plans);
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
}

test "pool labels use the account or the plan, never an id or an e-mail address" {
    var arena = arenaFor();
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("OpenAI · Plus", try format.poolLabel(a, "openai", "", "Plus", "plus"));
    try std.testing.expectEqualStrings("Claude · Max 5x", try format.poolLabel(a, "anthropic", "", "", "max_5x"));
    try std.testing.expectEqualStrings("Claude · Work · Opus weekly", try format.poolLabel(a, "anthropic", "weekly_opus", "Work", "max_20x"));
    try std.testing.expectEqualStrings("Antigravity · Gemini", try format.poolLabel(a, "google-agy", "gemini", "me@example.com", ""));
    try std.testing.expectEqualStrings("OpenCode Go · Go", try format.poolLabel(a, "opencode-go", "", "", "go"));
    try std.testing.expectEqualStrings("OpenAI", try format.poolLabel(a, "openai", "", "", ""));
    // OpenCode's own name for the Claude login says nothing the provider name does not.
    try std.testing.expectEqualStrings("Claude · Max 5x", try format.poolLabel(a, "anthropic", "", "Claude Agent", "max_5x"));
}

/// The readings one Antigravity account's quota row leaves in the history, made the way the
/// provider and `--record` make them.
fn agyReadings(arena: Allocator, account: google_agy.Account, at: i64, remaining: f64) ![]types.Reading {
    const body = try arena.print(
        \\{{"groups":[{{"displayName":"Gemini","buckets":[{{"bucketId":"g","window":"WEEKLY","remainingFraction":{d},"resetTime":"2023-12-14T22:13:20Z"}}]}}]}}
    , .{remaining / 100});
    const rows = try google_agy.parseQuota(arena, body, google_agy.rowContext(account, at), account.key);
    const snapshot: types.Snapshot = .{ .generated_at_ms = at, .providers = &.{.{ .id = "google-agy", .name = "Google AGY", .ok = true, .rows = rows }} };
    return history.readingsFromSnapshot(arena, snapshot);
}

const agy_work: google_agy.Account = .{ .key = "c_work", .credential_id = "c-work", .label = null, .access = null, .expires_ms = null, .project_id = null, .is_cli = false };
const agy_cli: google_agy.Account = .{ .key = "cli", .credential_id = null, .label = null, .access = null, .expires_ms = null, .project_id = null, .is_cli = true };

test "several Antigravity accounts are separate pools and unlogged messages are credited to none" {
    var arena = arenaFor();
    defer arena.deinit();
    const a = arena.allocator();
    var readings: std.ArrayList(types.Reading) = .empty;
    // Both accounts burn, the second more often: the old shared pool would have kept the
    // series with the most intervals and credited it with every account's messages.
    try readings.appendSlice(a, try agyReadings(a, agy_work, t0, 100));
    try readings.appendSlice(a, try agyReadings(a, agy_work, t0 + hour, 99));
    try readings.appendSlice(a, try agyReadings(a, agy_cli, t0, 100));
    try readings.appendSlice(a, try agyReadings(a, agy_cli, t0 + hour, 99));
    try readings.appendSlice(a, try agyReadings(a, agy_cli, t0 + 2 * hour, 97));
    // A transcript message names no login; one OpenCode message names the work login.
    const messages = [_]allowance.PricedMessage{
        t.message(t0 + 60_000, "google-agy", "gemini-4-hydrogen", 2),
        t.withLogin(t.message(t0 + 120_000, "opencode-agy-auth", "gemini-4-hydrogen", 1), "c-work"),
    };
    const report = try t.run(a, readings.items, &messages, t.default_plans);
    try std.testing.expectEqual(@as(usize, 2), report.pools.len);
    const work = t.poolNamed(report, "google-agy.gemini:c-work").?;
    const cli = t.poolNamed(report, "google-agy.gemini:cli").?;
    // The CLI pool has no message it can own: the transcript message is unattributable.
    try std.testing.expectEqual(@as(u32, 0), t.totalSamples(cli));
    try std.testing.expect(mem.find(u8, cli.note, "could not be attributed") != null);
    try std.testing.expect(mem.find(u8, cli.note, "carry no login id and this provider has several logins") != null);
    // The work pool owns only the message that names its login, and the unlogged one in the
    // same interval blocks any attribution rather than being guessed.
    try std.testing.expectEqual(@as(u32, 0), t.totalSamples(work));
    try std.testing.expect(mem.find(u8, work.note, "could not be attributed") != null);
}

test "one Antigravity account still joins its older readings and credits its messages" {
    var arena = arenaFor();
    defer arena.deinit();
    const a = arena.allocator();
    var readings: std.ArrayList(types.Reading) = .empty;
    // Recorded before the rows carried a key: no credential id.
    const before = try agyReadings(a, agy_work, t0, 100);
    for (before) |*reading| reading.credential_id = null;
    try readings.appendSlice(a, before);
    const second = try agyReadings(a, agy_work, t0 + hour, 99);
    for (second) |*reading| reading.credential_id = null;
    try readings.appendSlice(a, second);
    try readings.appendSlice(a, try agyReadings(a, agy_work, t0 + 2 * hour, 98));
    try readings.appendSlice(a, try agyReadings(a, agy_work, t0 + 3 * hour, 97));
    const messages = [_]allowance.PricedMessage{
        t.message(t0 + 30 * 60_000, "google-agy", "gemini-4-hydrogen", 2),
        t.message(t0 + 150 * 60_000, "google-agy", "gemini-4-hydrogen", 2),
    };
    const report = try t.run(a, readings.items, &messages, t.default_plans);
    // One pool, named without a login; both halves of the history form one series.
    try std.testing.expectEqual(@as(usize, 1), report.pools.len);
    try std.testing.expectEqualStrings("google-agy.gemini", report.pools[0].id);
    try std.testing.expectEqual(@as(u32, 2), t.totalSamples(report.pools[0]));
}

test "plan names are spelled for people" {
    var arena = arenaFor();
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Plus", try format.planName(a, "plus"));
    try std.testing.expectEqualStrings("Max 5x", try format.planName(a, "max_5x"));
    try std.testing.expectEqualStrings("Max 20x", try format.planName(a, "max_20x"));
    try std.testing.expectEqualStrings("Some plan", try format.planName(a, "some_plan"));
}

test "notes name the plan as people write it" {
    var arena = arenaFor();
    defer arena.deinit();
    const a = arena.allocator();
    const price: plans_mod.Price = .{ .usd = 10, .source = .plan };
    const calibration: @import("allowance_calibrate.zig").Calibration = .{ .anchor = .monthly, .observe = .monthly, .share = 1, .common_ms = 0, .estimated = false };
    const go = try format.poolNote(a, .{ .calibration = calibration, .price = price, .login = null, .provider_id = "opencode-go", .plan = "go", .unattributed = null, .unassigned_messages = 0, .unassigned_burn = 0, .stats = &.{} });
    try std.testing.expect(mem.find(u8, go, "Priced as OpenCode Go at $10/mo.") != null);
    const max = try format.poolNote(a, .{ .calibration = calibration, .price = price, .login = null, .provider_id = "anthropic", .plan = "max_5x", .unattributed = null, .unassigned_messages = 0, .unassigned_burn = 0, .stats = &.{} });
    try std.testing.expect(mem.find(u8, max, "Priced as Claude Max 5x at $10/mo.") != null);
}
