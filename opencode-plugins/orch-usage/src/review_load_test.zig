//! Tests of `opencode_review_db.load` against fixture databases.
const std = @import("std");
const opencode_review_db = @import("opencode_review_db.zig");
const testing_fixture = @import("review_testing.zig");

const t0 = testing_fixture.t0;

test "a fork's inherited messages are skipped and counted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try testing_fixture.Fixture.open(arena, io, &tmp, "fork.db");
    defer fx.close();
    try fx.session(.{ .id = "ses_parent", .title = "Parent" });
    try fx.session(.{ .id = "ses_fork", .title = "Fork", .fork_of = "ses_parent", .boundary_before = "msg_f6" });
    try fx.user("msg_p1", "ses_parent", 1, t0);
    try fx.assistant(.{ .id = "msg_p2", .session = "ses_parent", .seq = 2, .at = t0 + 1_000 });
    try fx.user("msg_f1", "ses_fork", 1, t0);
    try fx.assistant(.{ .id = "msg_f2", .session = "ses_fork", .seq = 2, .at = t0 + 1_000 });
    try fx.user("msg_f3", "ses_fork", 3, t0 + 2_000);
    try fx.user("msg_f4", "ses_fork", 4, t0 + 3_000);
    try fx.user("msg_f5", "ses_fork", 5, t0 + 4_000);
    try fx.user("msg_f6", "ses_fork", 6, t0 + 5_000);
    try fx.assistant(.{ .id = "msg_f7", .session = "ses_fork", .seq = 7, .at = t0 + 6_000 });

    const loaded = try opencode_review_db.load(arena, io, fx.path, t0 - 1_000, t0 + 100_000);
    try std.testing.expectEqual(@as(usize, 2), loaded.sessions.len);
    try std.testing.expectEqualStrings("ses_parent", loaded.sessions[0].id);
    try std.testing.expectEqual(@as(usize, 2), loaded.sessions[0].messages.len);
    const fork = loaded.sessions[1];
    try std.testing.expectEqual(@as(u32, 5), fork.inherited);
    try std.testing.expectEqual(@as(usize, 2), fork.messages.len);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", fork.messages[1].model_id);
    try std.testing.expectEqual(@as(u64, 100), fork.messages[1].tokens.input);
}

test "tool calls load from session_part rows and from message content" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try testing_fixture.Fixture.open(arena, io, &tmp, "tools.db");
    defer fx.close();
    try fx.session(.{ .id = "ses_a", .title = "A" });
    const tools = [_]testing_fixture.ToolSpec{
        .{ .name = "read", .path = "/tmp/a.go", .offset = 0, .limit = 100, .output = "héllo", .at = t0 + 10 },
        .{ .name = "shell", .command = "go test ./...", .exit = 1, .output = "ok\nFAIL pkg", .at = t0 + 20 },
    };
    try fx.assistant(.{ .id = "m_inline", .session = "ses_a", .seq = 1, .at = t0, .tools = &tools });
    try fx.assistant(.{ .id = "m_part", .session = "ses_a", .seq = 2, .at = t0 + 100, .tools = &tools, .as_parts = true });

    const loaded = try opencode_review_db.load(arena, io, fx.path, t0 - 1, t0 + 1_000);
    try std.testing.expectEqual(@as(usize, 1), loaded.sessions.len);
    for (loaded.sessions[0].messages) |message| {
        try std.testing.expectEqual(@as(usize, 2), message.tools.len);
        try std.testing.expectEqualStrings("read", message.tools[0].name);
        try std.testing.expectEqualStrings("/tmp/a.go", message.tools[0].path);
        try std.testing.expectEqual(@as(?i64, 0), message.tools[0].offset);
        try std.testing.expectEqual(@as(?i64, 100), message.tools[0].limit);
        try std.testing.expectEqual(@as(u64, 6), message.tools[0].output_bytes);
        try std.testing.expectEqual(@as(?i64, 1), message.tools[1].exit_code);
        try std.testing.expect(message.tools[1].failure_text);
        try std.testing.expect(!message.tools[0].failure_text);
        try std.testing.expectEqualStrings("go test ./...", message.tools[1].command);
    }
}

test "messages outside the range and unknown sessions are ignored" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx = try testing_fixture.Fixture.open(arena, io, &tmp, "range.db");
    defer fx.close();
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.session(.{ .id = "ses_sub", .title = "Sub", .parent_id = "ses_a" });
    try fx.assistant(.{ .id = "m1", .session = "ses_a", .seq = 1, .at = t0 });
    try fx.assistant(.{ .id = "m2", .session = "ses_a", .seq = 2, .at = t0 + 10_000 });
    try fx.assistant(.{ .id = "m3", .session = "ses_sub", .seq = 1, .at = t0 + 20_000 });
    try fx.assistant(.{ .id = "m4", .session = "ses_gone", .seq = 1, .at = t0 });

    const loaded = try opencode_review_db.load(arena, io, fx.path, t0, t0 + 10_000);
    try std.testing.expectEqual(@as(usize, 1), loaded.sessions.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.sessions[0].messages.len);
    const sub = try opencode_review_db.load(arena, io, fx.path, t0 + 15_000, t0 + 30_000);
    try std.testing.expect(sub.sessions[0].is_subagent);
}

test "a database without the session tables is unsupported" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sqlite = @import("sqlite.zig");
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try arena.print("{s}/empty.db", .{dir});
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
    try db.exec("CREATE TABLE other (x INTEGER)");
    db.deinit();
    try std.testing.expectError(error.UnsupportedOpenCodeSchema, opencode_review_db.load(arena, io, path, 0, 1));
}
