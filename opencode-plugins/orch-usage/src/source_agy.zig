//! Antigravity CLI transcripts (`~/.gemini/antigravity*/brain/<conversation>/.system_generated/
//! logs/transcript_full.jsonl`) as messages.
//!
//! `agy` sessions burn the Antigravity quota whether OpenCode's ACP provider drove them or the
//! CLI did directly; only the transcripts see all of them. Model steps are lines with
//! `source == "MODEL"` and token counts; the model id carries a reasoning-effort suffix that is
//! stripped for pricing and routing. Transcripts hold full prompts: only the metadata fields
//! below are parsed, and no content is ever kept or printed.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const paths = @import("paths.zig");
const logs = @import("source_logs.zig");
const types = @import("types.zig");

const transcript_name = "transcript_full.jsonl";

const Line = struct {
    source: ?[]const u8 = null,
    step_index: ?u64 = null,
    created_at: ?[]const u8 = null,
    model: ?[]const u8 = null,
    input_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
};

/// Cheap test run before any JSON parsing: only lines with token counts matter.
fn mayHaveUsage(line: []const u8) bool {
    return mem.find(u8, line, "\"input_tokens\"") != null;
}

/// Every Antigravity model step in `range` as `provider_id = "google-agy"`, oldest first.
/// Missing directories give none. `scratch` holds one file at a time.
pub fn read(scratch: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, range: logs.Range) ![]types.Message {
    var collector: logs.Collector = .{};
    for (try paths.antigravityBrains(arena, env)) |root| {
        const files = try logs.recentFiles(scratch, arena, io, root, transcript_name, range.since_ms);
        for (files) |path| {
            const data = logs.readFile(scratch, io, path) catch continue;
            defer scratch.free(data);
            try collectFile(scratch, arena, &collector, conversationOf(path), data);
        }
    }
    return collector.finish(range);
}

/// The conversation id: the directory above `.system_generated/logs`.
fn conversationOf(path: []const u8) []const u8 {
    const logs_dir = Io.Dir.path.dirname(path) orelse return "";
    const generated = Io.Dir.path.dirname(logs_dir) orelse return "";
    const conversation = Io.Dir.path.dirname(generated) orelse return "";
    return Io.Dir.path.basename(conversation);
}

fn collectFile(scratch: Allocator, arena: Allocator, collector: *logs.Collector, conversation: []const u8, data: []const u8) !void {
    var line_arena = std.heap.ArenaAllocator.init(scratch);
    defer line_arena.deinit();
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!mayHaveUsage(line)) continue;
        _ = line_arena.reset(.retain_capacity);
        const parsed = std.json.parseFromSliceLeaky(Line, line_arena.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
        const step = parsed.step_index orelse continue;
        // Transient: the collector copies the id and key when the step is first seen.
        const key = try line_arena.allocator().print("{s}:{d}", .{ conversation, step });
        const message = messageOf(parsed, conversation, key) orelse continue;
        try collector.add(arena, key, message);
    }
}

fn messageOf(line: Line, conversation: []const u8, id: []const u8) ?types.Message {
    if (!mem.eql(u8, line.source orelse "", "MODEL")) return null;
    const model = line.model orelse return null;
    const time_ms = logs.parseIsoMs(line.created_at orelse return null) orelse return null;
    const tokens: types.Tokens = .{
        .input = line.input_tokens orelse 0,
        .output = line.output_tokens orelse 0,
        .cache_read = line.cache_read_tokens orelse 0,
    };
    if (logs.isAllZero(tokens)) return null;
    return .{
        .id = id,
        .session_id = conversation,
        .time_ms = time_ms,
        .provider_id = "google-agy",
        .model_id = logs.stripEffort(model),
        .tokens = tokens,
    };
}

// --- tests -----------------------------------------------------------------

fn stepLine(arena: Allocator, step: u64, created: []const u8, model: []const u8, input: u64, output: u64) ![]const u8 {
    return arena.print(
        \\{{"step_index":{d},"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"{s}","model":"{s}","input_tokens":{d},"cache_read_tokens":50,"output_tokens":{d},"content":"SECRET"}}
    , .{ step, created, model, input, output });
}

test "agy transcripts: model steps become google-agy messages with the effort stripped" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home/.gemini/antigravity-cli/brain/conv-1/.system_generated/logs");
    try tmp.dir.createDirPath(io, "home/.gemini/antigravity/brain/conv-2/.system_generated/logs");
    const body = try mem.join(arena, "\n", &.{
        try stepLine(arena, 1, "2023-11-14T22:13:20Z", "gemini-4-neon-low", 100, 7),
        \\{"step_index":2,"source":"USER_EXPLICIT","created_at":"2023-11-14T22:13:21Z","input_tokens":5}
        ,
        try stepLine(arena, 3, "2023-11-14T22:14:00Z", "claude-sonnet-5-5-high", 300, 9),
        try stepLine(arena, 3, "2023-11-14T22:14:01Z", "claude-sonnet-5-5-high", 300, 12),
        "garbage with \"input_tokens\"",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.gemini/antigravity-cli/brain/conv-1/.system_generated/logs/transcript_full.jsonl", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.gemini/antigravity-cli/brain/conv-1/.system_generated/logs/transcript.jsonl", .data = try stepLine(arena, 9, "2023-11-14T22:15:00Z", "gemini-4-neon", 1, 1) });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.gemini/antigravity/brain/conv-2/.system_generated/logs/transcript_full.jsonl", .data = try stepLine(arena, 1, "2023-11-14T22:20:00Z", "gemini-4-hydrogen-tiered-high", 40, 2) });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, "home", arena));

    const list = try read(gpa, arena, io, &env, .{ .since_ms = 0, .until_ms = std.math.maxInt(i64) });
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("google-agy", list[0].provider_id);
    try std.testing.expectEqualStrings("gemini-4-neon", list[0].model_id);
    try std.testing.expectEqualStrings("conv-1", list[0].session_id);
    try std.testing.expectEqualStrings("conv-1:1", list[0].id);
    try std.testing.expectEqual(@as(u64, 100), list[0].tokens.input);
    try std.testing.expectEqual(@as(u64, 50), list[0].tokens.cache_read);
    try std.testing.expectEqual(@as(u64, 0), list[0].tokens.cache_write);
    try std.testing.expectEqualStrings("claude-sonnet-5-5", list[1].model_id);
    // A step logged twice keeps its largest counts and latest time.
    try std.testing.expectEqual(@as(u64, 12), list[1].tokens.output);
    try std.testing.expectEqualStrings("conv-2", list[2].session_id);
    try std.testing.expectEqualStrings("gemini-4-hydrogen", list[2].model_id);
}

test "agy transcripts: old files are skipped by mtime and the pre-filter drops other lines" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home/.gemini/antigravity-cli/brain/c/.system_generated/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.gemini/antigravity-cli/brain/c/.system_generated/logs/transcript_full.jsonl", .data = try stepLine(arena, 1, "2023-11-14T22:13:20Z", "gemini-4-neon", 1, 1) });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, "home", arena));
    const future_ms = std.Io.Timestamp.now(io, .real).toMilliseconds() + 24 * 3_600_000;
    const none = try read(gpa, arena, io, &env, .{ .since_ms = future_ms, .until_ms = future_ms + 1000 });
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expect(!mayHaveUsage("{\"source\":\"SYSTEM\",\"content\":\"hi\"}"));
    try std.testing.expect(mayHaveUsage("{\"input_tokens\":1}"));
}

test "agy transcripts: missing directories give no messages" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/nonexistent/home");
    const list = try read(gpa, arena_state.allocator(), std.testing.io, &env, .{ .since_ms = 0, .until_ms = 1 });
    try std.testing.expectEqual(@as(usize, 0), list.len);
}
