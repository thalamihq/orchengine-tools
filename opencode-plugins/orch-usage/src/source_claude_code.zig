//! Claude Code's own session logs (`$CLAUDE_CONFIG_DIR/projects/**/*.jsonl`) as messages.
//!
//! The Claude subscription is burned by every Claude Code run, whether OpenCode's claude-agent
//! drove it or the CLI did directly; only these logs see all of them. Assistant lines carry
//! `message.usage`; one API message is logged once per content block with the usage repeated,
//! so lines are merged by `message.id` + `requestId`. Transcripts hold full prompts: only
//! the metadata fields below are parsed, and no content is ever kept or printed.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const paths = @import("paths.zig");
const logs = @import("source_logs.zig");
const types = @import("types.zig");

const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
    cache_creation: ?struct { ephemeral_1h_input_tokens: ?u64 = null } = null,
};

const Line = struct {
    type: ?[]const u8 = null,
    timestamp: ?[]const u8 = null,
    sessionId: ?[]const u8 = null,
    requestId: ?[]const u8 = null,
    message: ?struct {
        id: ?[]const u8 = null,
        model: ?[]const u8 = null,
        usage: ?Usage = null,
    } = null,
};

/// Cheap test run before any JSON parsing: only assistant lines with usage matter.
fn mayHaveUsage(line: []const u8) bool {
    return mem.find(u8, line, "\"usage\"") != null and mem.find(u8, line, "\"type\":\"assistant\"") != null;
}

/// Every Claude Code message in `range` as `provider_id = "anthropic"`, oldest first. An
/// absent log directory gives none. `scratch` holds one file at a time.
pub fn read(scratch: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, range: logs.Range) ![]types.Message {
    const root = try paths.claudeProjects(arena, env);
    const files = try logs.recentFiles(scratch, arena, io, root, ".jsonl", range.since_ms);
    var collector: logs.Collector = .{};
    for (files) |path| {
        const data = logs.readFile(scratch, io, path) catch continue;
        defer scratch.free(data);
        try collectFile(scratch, arena, &collector, data);
    }
    return collector.finish(range);
}

fn collectFile(scratch: Allocator, arena: Allocator, collector: *logs.Collector, data: []const u8) !void {
    var line_arena = std.heap.ArenaAllocator.init(scratch);
    defer line_arena.deinit();
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!mayHaveUsage(line)) continue;
        _ = line_arena.reset(.retain_capacity);
        const parsed = std.json.parseFromSliceLeaky(Line, line_arena.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
        const message = messageOf(parsed) orelse continue;
        const key = try line_arena.allocator().print("{s}|{s}", .{ message.id, parsed.requestId orelse "" });
        try collector.add(arena, key, message);
    }
}

fn messageOf(line: Line) ?types.Message {
    if (!mem.eql(u8, line.type orelse "", "assistant")) return null;
    const message = line.message orelse return null;
    const usage = message.usage orelse return null;
    const model = message.model orelse return null;
    if (model.len == 0 or model[0] == '<') return null;
    const time_ms = logs.parseIsoMs(line.timestamp orelse return null) orelse return null;
    const tokens: types.Tokens = .{
        .input = usage.input_tokens orelse 0,
        .output = usage.output_tokens orelse 0,
        .cache_read = usage.cache_read_input_tokens orelse 0,
        .cache_write = usage.cache_creation_input_tokens orelse 0,
        .cache_write_1h = if (usage.cache_creation) |split| split.ephemeral_1h_input_tokens orelse 0 else 0,
    };
    if (logs.isAllZero(tokens)) return null;
    return .{
        .id = message.id orelse return null,
        .session_id = line.sessionId orelse "",
        .time_ms = time_ms,
        .provider_id = "anthropic",
        .model_id = model,
        .tokens = tokens,
    };
}

// --- tests -----------------------------------------------------------------

fn fixtureLine(arena: Allocator, output: u64, id: []const u8, timestamp: []const u8, model: []const u8) ![]const u8 {
    return arena.print(
        \\{{"type":"assistant","timestamp":"{s}","sessionId":"s1","requestId":"r1","message":{{"id":"{s}","model":"{s}","content":[{{"type":"text","text":"SECRET"}}],"usage":{{"input_tokens":10,"output_tokens":{d},"cache_read_input_tokens":100,"cache_creation_input_tokens":40,"cache_creation":{{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":30}}}}}}}}
    , .{ timestamp, id, model, output });
}

test "claude logs: content-block repeats merge, synthetic and non-usage lines are skipped" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "claude/projects/p1/subagents");
    const body = try mem.join(arena, "\n", &.{
        try fixtureLine(arena, 5, "m1", "2023-11-14T22:13:20.000Z", "claude-sonnet-5-5"),
        try fixtureLine(arena, 80, "m1", "2023-11-14T22:13:25.000Z", "claude-sonnet-5-5"),
        try fixtureLine(arena, 7, "m2", "2023-11-14T22:14:00.000Z", "<synthetic>"),
        \\{"type":"user","timestamp":"2023-11-14T22:14:01.000Z","message":{"content":"usage"}}
        ,
        "not json but \"usage\" and \"type\":\"assistant\"",
        try fixtureLine(arena, 9, "m3", "2023-11-15T01:00:00.000Z", "claude-opus-5-5"),
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "claude/projects/p1/a.jsonl", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "claude/projects/p1/subagents/b.jsonl", .data = try fixtureLine(arena, 3, "m1", "2023-11-14T22:13:21.000Z", "claude-sonnet-5-5") });
    const root = try tmp.dir.realPathFileAlloc(io, "claude", arena);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("CLAUDE_CONFIG_DIR", root);
    try env.put("HOME", root);
    const list = try read(gpa, arena, io, &env, .{ .since_ms = 0, .until_ms = std.math.maxInt(i64) });
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("anthropic", list[0].provider_id);
    try std.testing.expectEqualStrings("claude-sonnet-5-5", list[0].model_id);
    try std.testing.expectEqualStrings("s1", list[0].session_id);
    // The repeats (across lines and files) merge: largest counts, latest time.
    try std.testing.expectEqual(@as(u64, 80), list[0].tokens.output);
    try std.testing.expectEqual(@as(i64, 1_700_000_005_000), list[0].time_ms);
    try std.testing.expectEqual(@as(u64, 40), list[0].tokens.cache_write);
    try std.testing.expectEqual(@as(u64, 30), list[0].tokens.cache_write_1h);
    try std.testing.expectEqual(@as(u64, 100), list[0].tokens.cache_read);
    try std.testing.expect(list[0].credential_id == null);
    try std.testing.expectEqualStrings("claude-opus-5-5", list[1].model_id);

    // The range filters on the message time.
    const later = try read(gpa, arena, io, &env, .{ .since_ms = 1_700_000_100_000, .until_ms = std.math.maxInt(i64) });
    try std.testing.expectEqual(@as(usize, 1), later.len);
}

test "claude logs: files last written before the range are never opened" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "claude/projects/p1");
    try tmp.dir.writeFile(io, .{ .sub_path = "claude/projects/p1/a.jsonl", .data = try fixtureLine(arena, 5, "m1", "2023-11-14T22:13:20.000Z", "claude-sonnet-5-5") });
    const root = try tmp.dir.realPathFileAlloc(io, "claude", arena);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("CLAUDE_CONFIG_DIR", root);
    // The file was written just now: a range starting in the far future skips it by mtime.
    const future_ms = std.Io.Timestamp.now(io, .real).toMilliseconds() + 24 * 3_600_000;
    const none = try read(gpa, arena, io, &env, .{ .since_ms = future_ms, .until_ms = future_ms + 1000 });
    try std.testing.expectEqual(@as(usize, 0), none.len);
    const some = try read(gpa, arena, io, &env, .{ .since_ms = 0, .until_ms = std.math.maxInt(i64) });
    try std.testing.expectEqual(@as(usize, 1), some.len);
}

test "claude logs: the pre-filter rejects lines without usage before parsing" {
    try std.testing.expect(!mayHaveUsage("{\"type\":\"user\",\"message\":{\"content\":\"usage\"}}"));
    try std.testing.expect(!mayHaveUsage("{\"type\":\"assistant\",\"message\":{\"content\":\"hi\"}}"));
    try std.testing.expect(mayHaveUsage("{\"type\":\"assistant\",\"message\":{\"usage\":{}}}"));
}

test "claude logs: a missing directory gives no messages" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("CLAUDE_CONFIG_DIR", "/nonexistent/claude");
    const list = try read(gpa, arena_state.allocator(), std.testing.io, &env, .{ .since_ms = 0, .until_ms = 1 });
    try std.testing.expectEqual(@as(usize, 0), list.len);
}
