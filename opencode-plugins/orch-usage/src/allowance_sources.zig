//! Where the allowance estimate gets its messages: OpenCode's database, and for Claude Code
//! and Antigravity those tools' own usage logs.
//!
//! Both quotas are also burned outside OpenCode (the Claude Code CLI, direct `agy` sessions),
//! which shows up as unattributed burn when only `opencode.db` is read. Where a tool's log has
//! messages, it is the source of truth for that quota: the database messages of the providers
//! that drive the tool are dropped from the point the log begins (an earlier part of the range
//! the log no longer covers keeps its database messages), so no message is counted twice.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const source_agy = @import("source_agy.zig");
const source_claude_code = @import("source_claude_code.zig");
const logs = @import("source_logs.zig");
const types = @import("types.zig");

/// A database message this close before the first log message may be the same request as a
/// log message the log timestamps a little differently.
const overlap_slack_ms: i64 = 120_000;

const ReadFn = *const fn (Allocator, Allocator, Io, *const std.process.Environ.Map, logs.Range) anyerror![]types.Message;

const Source = struct {
    /// The quota provider the log feeds (`types.Message.provider_id` of its messages).
    quota_provider: []const u8,
    label: []const u8,
    /// Database providers that run the tool: their messages are in the log.
    covered_providers: []const []const u8,
    read: ReadFn,
    /// A limit of the log for the pools whose id ends with `caveat_pool`; said in their note.
    caveat: []const u8 = "",
    caveat_pool: []const u8 = "",
};

pub const claude_providers = [_][]const u8{ "claude-agent", "claude-code" };
pub const agy_providers = [_][]const u8{ "antigravity", "antigravity-acp", "google-agy" };

/// Minimum overlap slack when dropping `opencode.db` messages already covered by a tool log.
pub const overlap_slack_ms_pub: i64 = overlap_slack_ms;

/// Anthropic bills cache writes, but Antigravity transcripts only count cache reads, so Claude
/// spend seen there leaves out the writes.
const agy_caveat = "Claude cache writes are not logged by Antigravity, so Claude prices here are floors.";

const sources = [_]Source{
    .{ .quota_provider = "anthropic", .label = "Claude Code logs", .covered_providers = &claude_providers, .read = source_claude_code.read },
    .{ .quota_provider = "google-agy", .label = "Antigravity transcripts", .covered_providers = &agy_providers, .read = source_agy.read, .caveat = agy_caveat, .caveat_pool = "claude_gpt" },
};

/// A quota provider whose messages came from a log.
pub const Used = struct {
    provider_id: []const u8,
    label: []const u8,
    caveat: []const u8 = "",
    caveat_pool: []const u8 = "",
};

pub const Collected = struct {
    messages: []const types.Message,
    used: []const Used,
};

/// `opencode_messages` with each available log replacing the database messages it covers.
/// `scratch` holds one log file at a time; the result lives in `arena`.
pub fn collect(
    scratch: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opencode_messages: []const types.Message,
    range: logs.Range,
) !Collected {
    var messages: []const types.Message = opencode_messages;
    var used: std.ArrayList(Used) = .empty;
    for (sources) |source| {
        const log = try source.read(scratch, arena, io, env, range);
        if (log.len == 0) continue;
        messages = try replaceCovered(arena, messages, source, log);
        try used.append(arena, .{ .provider_id = source.quota_provider, .label = source.label, .caveat = source.caveat, .caveat_pool = source.caveat_pool });
    }
    return .{ .messages = messages, .used = used.items };
}

fn replaceCovered(arena: Allocator, messages: []const types.Message, source: Source, log: []const types.Message) ![]const types.Message {
    const from_ms = log[0].time_ms - overlap_slack_ms;
    var merged: std.ArrayList(types.Message) = .empty;
    for (messages) |message| {
        if (!(isCovered(source, message) and message.time_ms >= from_ms)) try merged.append(arena, message);
    }
    try merged.appendSlice(arena, log);
    return merged.items;
}

fn isCovered(source: Source, message: types.Message) bool {
    for (source.covered_providers) |provider| {
        if (mem.eql(u8, provider, message.provider_id)) return true;
    }
    return false;
}

/// The report with each pool's note saying where its messages came from (and what that
/// source leaves out).
pub fn annotate(arena: Allocator, report: types.AllowanceReport, used: []const Used) !types.AllowanceReport {
    const pools = try arena.dupe(types.AllowancePool, report.pools);
    for (pools) |*pool| {
        const found = findSource(used, providerOf(pool.id));
        const source = found orelse Used{ .provider_id = providerOf(pool.id), .label = "opencode.db" };
        const prefix = if (pool.note.len == 0) "" else try arena.print("{s} ", .{pool.note});
        pool.note = try arena.print("{s}Messages from {s}.{s}{s}", .{ prefix, source.label, try caveatText(arena, source, pool.id), try loginBlindText(arena, found, pool.id) });
    }
    var annotated = report;
    annotated.pools = pools;
    return annotated;
}

/// A pool id `provider[.pool]:login` names one of several logins. The tools' own logs record
/// no login, so their messages cannot be tied to one of them: the pool says so plainly.
fn loginBlindText(arena: Allocator, source: ?Used, pool_id: []const u8) ![]const u8 {
    const log = source orelse return "";
    if (mem.findScalar(u8, pool_id, ':') == null) return "";
    return arena.print(" The {s} do not record which login a message used, so with several logins their messages cannot be attributed to one.", .{log.label});
}

fn caveatText(arena: Allocator, source: Used, pool_id: []const u8) ![]const u8 {
    if (source.caveat.len == 0 or !mem.endsWith(u8, pool_id, source.caveat_pool)) return "";
    return arena.print(" {s}", .{source.caveat});
}

/// A pool id is `provider[.pool][:credential]`.
fn providerOf(pool_id: []const u8) []const u8 {
    const end = mem.findAny(u8, pool_id, ".:") orelse pool_id.len;
    return pool_id[0..end];
}

fn findSource(used: []const Used, provider_id: []const u8) ?Used {
    for (used) |entry| {
        if (mem.eql(u8, entry.provider_id, provider_id)) return entry;
    }
    return null;
}

// --- tests -----------------------------------------------------------------

fn fixture(id: []const u8, provider: []const u8, model: []const u8, time_ms: i64) types.Message {
    return .{ .id = id, .session_id = "s", .time_ms = time_ms, .provider_id = provider, .model_id = model, .tokens = .{ .input = 1 } };
}

const claude_line =
    \\{"type":"assistant","timestamp":"2023-11-14T22:13:20.000Z","sessionId":"s1","requestId":"r1","message":{"id":"m1","model":"claude-sonnet-5-5","usage":{"input_tokens":10,"output_tokens":5}}}
;
const agy_line =
    \\{"step_index":1,"source":"MODEL","created_at":"2023-11-14T22:13:20Z","model":"gemini-4-neon-low","input_tokens":10,"cache_read_tokens":0,"output_tokens":5}
;

test "a log replaces the database messages of the providers that run its tool" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home/.claude/projects/p");
    try tmp.dir.createDirPath(io, "home/.gemini/antigravity-cli/brain/c/.system_generated/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/projects/p/a.jsonl", .data = claude_line });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.gemini/antigravity-cli/brain/c/.system_generated/logs/transcript_full.jsonl", .data = agy_line });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, "home", arena));

    const log_ms: i64 = 1_700_000_000_000;
    const database = [_]types.Message{
        fixture("covered", "claude-agent", "sonnet", log_ms + 5_000),
        fixture("older", "claude-agent", "sonnet", log_ms - 86_400_000),
        fixture("direct", "anthropic", "claude-sonnet-5-5", log_ms + 5_000),
        fixture("acp", "antigravity-acp", "gemini-4-neon", log_ms + 1_000),
        fixture("other", "openrouter", "x", log_ms),
    };
    const result = try collect(gpa, arena, io, &env, &database, .{ .since_ms = 0, .until_ms = std.math.maxInt(i64) });
    var ids: std.ArrayList([]const u8) = .empty;
    for (result.messages) |item| try ids.append(arena, item.id);
    const joined = try mem.join(arena, ",", ids.items);
    // Kept: the message from before the log began, the direct API one, the unrelated one.
    // Added: one Claude Code and one Antigravity message from the logs.
    try std.testing.expectEqualStrings("older,direct,other,m1,c:1", joined);
    try std.testing.expectEqual(@as(usize, 2), result.used.len);
    try std.testing.expectEqualStrings("anthropic", result.used[0].provider_id);
    try std.testing.expectEqualStrings("google-agy", result.used[1].provider_id);
}

test "without log messages the database stays the source" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/nonexistent/home");
    const database = [_]types.Message{fixture("a", "claude-agent", "sonnet", 5)};
    const result = try collect(gpa, arena_state.allocator(), std.testing.io, &env, &database, .{ .since_ms = 0, .until_ms = 100 });
    try std.testing.expectEqual(@as(usize, 1), result.messages.len);
    try std.testing.expectEqual(@as(usize, 0), result.used.len);
}

test "pool notes name their message source" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pools = [_]types.AllowancePool{
        .{ .id = "anthropic", .label = "A", .note = "Observed." },
        .{ .id = "google-agy.gemini", .label = "G" },
        .{ .id = "google-agy.claude_gpt", .label = "C" },
        .{ .id = "openai:cred", .label = "O", .note = "x" },
    };
    const report: types.AllowanceReport = .{ .generated_at_ms = 1, .pools = &pools };
    const used = [_]Used{
        .{ .provider_id = "anthropic", .label = "Claude Code logs" },
        .{ .provider_id = "google-agy", .label = "Antigravity transcripts", .caveat = "Floors.", .caveat_pool = "claude_gpt" },
    };
    const out = try annotate(arena, report, &used);
    try std.testing.expectEqualStrings("Observed. Messages from Claude Code logs.", out.pools[0].note);
    try std.testing.expectEqualStrings("Messages from Antigravity transcripts.", out.pools[1].note);
    try std.testing.expectEqualStrings("Messages from Antigravity transcripts. Floors.", out.pools[2].note);
    try std.testing.expectEqualStrings("x Messages from opencode.db.", out.pools[3].note);
}

test "with several logins a log-sourced pool says plainly that the log names no login" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pools = [_]types.AllowancePool{
        .{ .id = "anthropic:cred_1", .label = "A", .note = "1 messages carry no login id." },
        .{ .id = "google-agy.gemini:cli", .label = "G" },
        .{ .id = "openai:cred_2", .label = "O" },
    };
    const report: types.AllowanceReport = .{ .generated_at_ms = 1, .pools = &pools };
    const used = [_]Used{
        .{ .provider_id = "anthropic", .label = "Claude Code logs" },
        .{ .provider_id = "google-agy", .label = "Antigravity transcripts" },
    };
    const out = try annotate(arena, report, &used);
    try std.testing.expectEqualStrings(
        "1 messages carry no login id. Messages from Claude Code logs. The Claude Code logs do not record which login a message used, so with several logins their messages cannot be attributed to one.",
        out.pools[0].note,
    );
    try std.testing.expect(mem.find(u8, out.pools[1].note, "The Antigravity transcripts do not record which login a message used") != null);
    // OpenCode's database records the login: nothing to warn about.
    try std.testing.expectEqualStrings("Messages from opencode.db.", out.pools[2].note);
}
