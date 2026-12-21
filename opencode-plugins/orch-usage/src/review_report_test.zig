//! Tests of the review metrics against fixture databases (ported from the
//! TypeScript `report.test.ts`).
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const pricing = @import("pricing.zig");
const review_render = @import("review_render.zig");
const review_render_text = @import("review_render_text.zig");
const review_testing = @import("review_testing.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

const t0 = review_testing.t0;
const Scope = review_testing.Scope;
const minute: i64 = 60_000;

fn sessionById(report: review_types.ReviewReport, id: []const u8) ?review_types.SessionMetrics {
    for (report.sessions) |session| {
        if (mem.eql(u8, session.session_id, id)) return session;
    }
    return null;
}

test "fork inherited messages are excluded from steps and tokens" {
    const scope = try Scope.init("fork.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_parent", .title = "Parent" });
    try fx.session(.{ .id = "ses_fork", .title = "Fork", .fork_of = "ses_parent", .boundary_before = "msg_f6" });
    try fx.user("msg_p1", "ses_parent", 1, t0);
    try fx.assistant(.{ .id = "msg_p2", .session = "ses_parent", .seq = 2, .at = t0 + 1_000, .completed = t0 + 10_000, .tokens = .{ .input = 100, .output = 10, .cache_read = 1_000 } });
    try fx.user("msg_p3", "ses_parent", 3, t0 + 20_000);
    try fx.user("msg_p4", "ses_parent", 4, t0 + 30_000);
    try fx.assistant(.{ .id = "msg_p5", .session = "ses_parent", .seq = 5, .at = t0 + 31_000, .completed = t0 + 40_000, .tokens = .{ .input = 200, .output = 20, .cache_read = 2_000 } });
    try fx.user("msg_f1", "ses_fork", 1, t0);
    try fx.assistant(.{ .id = "msg_f2", .session = "ses_fork", .seq = 2, .at = t0 + 1_000, .completed = t0 + 10_000, .tokens = .{ .input = 100, .output = 10, .cache_read = 1_000 } });
    try fx.user("msg_f3", "ses_fork", 3, t0 + 20_000);
    try fx.user("msg_f4", "ses_fork", 4, t0 + 30_000);
    try fx.assistant(.{ .id = "msg_f5", .session = "ses_fork", .seq = 5, .at = t0 + 31_000, .completed = t0 + 40_000, .tokens = .{ .input = 200, .output = 20, .cache_read = 2_000 } });
    try fx.user("msg_f6", "ses_fork", 6, t0 + 50_000);
    try fx.assistant(.{ .id = "msg_f7", .session = "ses_fork", .seq = 7, .at = t0 + 51_000, .completed = t0 + 60_000, .tokens = .{ .input = 300, .output = 30, .cache_read = 3_000 } });

    const report = try scope.report(t0 - 1_000, t0 + 100_000);
    try std.testing.expectEqual(@as(u32, 2), sessionById(report, "ses_parent").?.steps);
    const fork = sessionById(report, "ses_fork").?;
    try std.testing.expectEqual(@as(u32, 1), fork.steps);
    try std.testing.expectEqual(@as(u32, 5), fork.inherited_messages);
    try std.testing.expectEqual(@as(u32, 3), report.totals.steps);
    try std.testing.expectEqual(@as(u64, 600), report.totals.tokens.input);
}

test "overlapping sessions contribute active time once" {
    const scope = try Scope.init("overlap.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.session(.{ .id = "ses_b", .title = "B" });
    try fx.assistant(.{ .id = "m_a1", .session = "ses_a", .seq = 1, .at = t0, .completed = t0 + 10 * minute });
    try fx.assistant(.{ .id = "m_b1", .session = "ses_b", .seq = 1, .at = t0 + 5 * minute, .completed = t0 + 15 * minute });
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    try std.testing.expectEqual(@as(i64, 15 * minute), report.totals.active_ms);
}

test "a gap longer than ten minutes is not counted as active" {
    const scope = try Scope.init("gap.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.assistant(.{ .id = "m_a1", .session = "ses_a", .seq = 1, .at = t0, .completed = t0 + 2 * minute });
    try fx.assistant(.{ .id = "m_a2", .session = "ses_a", .seq = 2, .at = t0 + 22 * minute, .completed = t0 + 24 * minute });
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    try std.testing.expectEqual(@as(i64, 4 * minute), report.totals.active_ms);
    try std.testing.expectEqual(@as(i64, 20 * minute), report.totals.idle_ms);
}

test "redundant reads are counted only when the file did not change" {
    const scope = try Scope.init("reads.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_dup", .title = "Duplicate read" });
    try fx.session(.{ .id = "ses_edit", .title = "Read after edit" });
    try fx.session(.{ .id = "ses_write", .title = "Read after write" });
    const dup = [_]review_testing.ToolSpec{
        .{ .name = "read", .path = "/tmp/a.go", .at = t0 },
        .{ .name = "read", .path = "/tmp/a.go", .at = t0 + 500 },
    };
    const edited = [_]review_testing.ToolSpec{
        .{ .name = "read", .path = "/tmp/b.go", .at = t0 },
        .{ .name = "edit", .path = "/tmp/b.go", .at = t0 + 500 },
        .{ .name = "read", .path = "/tmp/b.go", .at = t0 + 900 },
    };
    const written = [_]review_testing.ToolSpec{
        .{ .name = "read", .path = "/tmp/c.go", .at = t0 },
        .{ .name = "write", .path = "/tmp/c.go", .at = t0 + 500 },
        .{ .name = "read", .path = "/tmp/c.go", .at = t0 + 900 },
    };
    try fx.assistant(.{ .id = "m1", .session = "ses_dup", .seq = 1, .at = t0, .tools = &dup });
    try fx.assistant(.{ .id = "m2", .session = "ses_edit", .seq = 1, .at = t0, .tools = &edited, .as_parts = true });
    try fx.assistant(.{ .id = "m3", .session = "ses_write", .seq = 1, .at = t0, .tools = &written });
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    try std.testing.expectEqual(@as(u32, 1), sessionById(report, "ses_dup").?.redundant_reads);
    try std.testing.expectEqual(@as(u32, 0), sessionById(report, "ses_edit").?.redundant_reads);
    try std.testing.expectEqual(@as(u32, 0), sessionById(report, "ses_write").?.redundant_reads);
}

test "unknown models are reported as unpriced" {
    const scope = try Scope.init("unpriced.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.assistant(.{ .id = "m1", .session = "ses_a", .seq = 1, .at = t0, .model = "mystery-model" });
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    try std.testing.expectEqual(@as(u32, 1), report.totals.unpriced_steps);
    try std.testing.expectEqual(@as(f64, 0), report.totals.list_usd);
}

test "model mix ranks models by list value" {
    const scope = try Scope.init("models.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.assistant(.{ .id = "m1", .session = "ses_a", .seq = 1, .at = t0, .model = "deepseek-v4.1-flash", .tokens = .{ .output = 1_000_000 } });
    try fx.assistant(.{ .id = "m2", .session = "ses_a", .seq = 2, .at = t0 + 1_000, .model = "claude-haiku-5-5", .tokens = .{ .output = 6_000_000 } });
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    try std.testing.expectEqual(@as(usize, 2), report.models.len);
    try std.testing.expectEqualStrings("claude-haiku-5-5", report.models[0].model_id);
    try std.testing.expect(report.models[0].list_usd > report.models[1].list_usd);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", report.models[1].model_id);
}

test "activity breakdown separates reading, writing, fixing, and verification" {
    const scope = try Scope.init("activity.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_activity", .title = "Activity" });
    const steps = [_][]const review_testing.ToolSpec{
        &.{},
        &.{.{ .name = "read", .path = "/tmp/a.go", .at = t0 + 1_000 }},
        &.{.{ .name = "edit", .path = "/tmp/a.go", .at = t0 + 2_000 }},
        &.{.{ .name = "shell", .command = "go test ./...", .exit = 1, .output = "--- FAIL: TestA", .at = t0 + 3_000 }},
        &.{.{ .name = "edit", .path = "/tmp/a.go", .at = t0 + 4_000 }},
        &.{.{ .name = "shell", .command = "go test ./...", .exit = 0, .output = "ok", .at = t0 + 5_000 }},
        &.{.{ .name = "edit", .path = "/tmp/a.go", .at = t0 + 6_000 }},
    };
    for (steps, 0..) |tools, i| {
        const offset: i64 = @intCast(i);
        try fx.assistant(.{
            .id = try fx.arena.print("m{d}", .{i}),
            .session = "ses_activity",
            .seq = offset + 1,
            .at = t0 + offset * 1_000,
            .completed = t0 + offset * 1_000 + 500,
            .tokens = .{ .input = 100 * (@as(u64, @intCast(i)) + 1), .output = 10, .cache_read = 1_000 },
            .tools = tools,
        });
    }
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    const session = report.sessions[0];
    const planning = session.activities[@backingInt(review_types.ActivityKey.planning)];
    try std.testing.expectEqual(@as(f64, 1), planning.steps);
    try std.testing.expectEqual(@as(f64, 1), session.activities[@backingInt(review_types.ActivityKey.exploration)].steps);
    try std.testing.expectEqual(@as(f64, 2), session.activities[@backingInt(review_types.ActivityKey.writing)].steps);
    try std.testing.expectEqual(@as(f64, 2), session.activities[@backingInt(review_types.ActivityKey.fixing)].steps);
    try std.testing.expectEqual(@as(f64, 1), session.activities[@backingInt(review_types.ActivityKey.verification)].steps);
    try std.testing.expectEqual(@as(u32, 1), session.failed_commands);
    try std.testing.expectEqual(@as(u32, 1), report.totals.failed_commands);
    try std.testing.expectEqual(@as(u32, 2), session.pre_edit_steps);
    try std.testing.expect(session.pre_edit_usd > 0);
    try expectTool(report, "shell:test", 2);
    try expectTool(report, "read", 1);
    try expectTool(report, "edit", 3);
    var input_total: f64 = 0;
    var usd_total: f64 = 0;
    for (session.activities) |item| {
        input_total += item.tokens.input;
        usd_total += item.list_usd;
    }
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(session.tokens.input)), input_total, 1e-6);
    try std.testing.expectApproxEqAbs(session.list_usd, usd_total, 1e-9);
}

fn expectTool(report: review_types.ReviewReport, key: []const u8, calls: u32) !void {
    for (report.tools) |tool| {
        if (mem.eql(u8, tool.key, key)) return std.testing.expectEqual(calls, tool.calls);
    }
    return error.ToolNotFound;
}

test "exploration stats separate redundant, edited, and post-compaction reads" {
    const scope = try Scope.init("explore.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_explore", .title = "Explore" });
    const specs = [_]struct { seq: i64, tools: []const review_testing.ToolSpec }{
        .{ .seq = 1, .tools = &.{.{ .name = "read", .path = "/tmp/a.go", .offset = 0, .limit = 100, .at = t0 + 1_000 }} },
        .{ .seq = 2, .tools = &.{.{ .name = "edit", .path = "/tmp/a.go", .at = t0 + 2_000 }} },
        .{ .seq = 3, .tools = &.{.{ .name = "read", .path = "/tmp/a.go", .offset = 0, .limit = 100, .at = t0 + 3_000 }} },
        .{ .seq = 5, .tools = &.{.{ .name = "read", .path = "/tmp/a.go", .offset = 0, .limit = 100, .at = t0 + 5_000 }} },
        .{ .seq = 6, .tools = &.{.{ .name = "read", .path = "/tmp/a.go", .offset = 0, .limit = 100, .at = t0 + 6_000 }} },
        .{ .seq = 7, .tools = &.{.{ .name = "grep", .pattern = "Needle", .at = t0 + 7_000 }} },
        .{ .seq = 8, .tools = &.{.{ .name = "grep", .pattern = "Needle", .at = t0 + 8_000 }} },
        .{ .seq = 9, .tools = &.{.{ .name = "read", .path = "/tmp/b.go", .at = t0 + 9_000 }} },
    };
    for (specs) |spec| {
        try fx.assistant(.{ .id = try fx.arena.print("m{d}", .{spec.seq}), .session = "ses_explore", .seq = spec.seq, .at = t0 + spec.seq * 1_000, .tools = spec.tools });
    }
    try fx.compaction("c1", "ses_explore", 4, t0 + 4_000);
    const stats = (try scope.report(t0 - 1_000, t0 + 100 * minute)).exploration;
    try std.testing.expectEqual(@as(u32, 5), stats.read_calls);
    try std.testing.expectEqual(@as(u32, 2), stats.unique_read_paths);
    try std.testing.expectEqual(@as(u32, 1), stats.full_file_reads);
    try std.testing.expectEqual(@as(u32, 4), stats.range_reads);
    try std.testing.expectEqual(@as(f64, 2.5), stats.read_amplification);
    try std.testing.expectEqual(@as(u32, 3), stats.exact_repeats);
    try std.testing.expectEqual(@as(u32, 1), stats.edited_repeats);
    try std.testing.expectEqual(@as(u32, 1), stats.post_compaction_repeats);
    try std.testing.expectEqual(@as(u32, 1), stats.redundant_repeats);
    try std.testing.expectEqual(@as(u32, 2), stats.grep_calls);
    try std.testing.expectEqual(@as(u32, 1), stats.unique_grep_patterns);
    try std.testing.expectEqual(@as(u32, 1), stats.repeated_grep_patterns);
    try std.testing.expectEqual(@as(u32, 1), stats.edit_calls);
    try std.testing.expectEqual(@as(u32, 1), stats.files_read_then_edited);
    try std.testing.expectEqual(@as(u32, 1), stats.files_read_never_edited);
}

test "free-model calls are counted per range, not accumulated" {
    const scope = try Scope.init("free.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    const day8 = t0;
    const day9 = t0 + review_time.ms_per_day;
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.assistant(.{ .id = "m1", .session = "ses_a", .seq = 1, .at = day8, .model = "mimo-v2.6-flash-free", .provider = "opencode" });
    try fx.assistant(.{ .id = "m2", .session = "ses_a", .seq = 2, .at = day8 + 1_000, .model = "deepseek-v4.1-flash" });
    try fx.assistant(.{ .id = "m3", .session = "ses_a", .seq = 3, .at = day9, .model = "nemotron-3.5-lightning-free", .provider = "opencode" });

    const first = try scope.report(day8 - 1_000, day8 + 10_000);
    try std.testing.expectEqual(@as(u32, 2), first.totals.steps);
    try std.testing.expectEqual(@as(u32, 1), first.totals.free_model_calls);
    try std.testing.expectEqual(@as(u32, 1), first.sessions[0].free_model_calls);
    const second = try scope.report(day9 - 1_000, day9 + 10_000);
    try std.testing.expectEqual(@as(u32, 1), second.totals.steps);
    try std.testing.expectEqual(@as(u32, 1), second.totals.free_model_calls);
    const both = try scope.report(day8 - 1_000, day9 + 10_000);
    try std.testing.expectEqual(@as(u32, 2), both.totals.free_model_calls);
}

fn renderAll(arena: Allocator, report: review_types.ReviewReport) !struct { markdown: []const u8, text: []const u8 } {
    var md: std.Io.Writer.Allocating = .init(arena);
    try review_render.markdown(arena, &md.writer, report);
    var txt: std.Io.Writer.Allocating = .init(arena);
    try review_render_text.text(arena, &txt.writer, report);
    return .{ .markdown = md.written(), .text = txt.written() };
}

test "markdown report includes quota warnings and top sessions" {
    const scope = try Scope.init("markdown.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_a", .title = "Important session" });
    try fx.assistant(.{ .id = "m1", .session = "ses_a", .seq = 1, .at = t0, .completed = t0 + minute });
    var report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    const quota = [_]review_types.QuotaLine{.{
        .provider_id = "opencode-go",
        .row_id = "opencode-go.weekly",
        .label = "OpenCode Go Weekly",
        .window = .weekly,
        .percent_remaining = 14,
        .read_at_ms = t0,
        .value_text = "14% left",
        .low = true,
    }};
    report.quota = &quota;
    const rendered = try renderAll(scope.arena(), report);
    for ([_][]const u8{ "## Quota", "## Where the tokens went", "## Agent economics", "14% left ⚠", "Important session", "## Experiments for tomorrow", "## Appendix" }) |needle| {
        try std.testing.expect(mem.find(u8, rendered.markdown, needle) != null);
    }
}

test "free-model calls render in markdown and text" {
    const scope = try Scope.init("free_render.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_a", .title = "A" });
    try fx.assistant(.{ .id = "m1", .session = "ses_a", .seq = 1, .at = t0, .model = "mimo-v2.6-flash-free", .provider = "opencode" });
    try fx.assistant(.{ .id = "m2", .session = "ses_a", .seq = 2, .at = t0 + 1_000, .model = "deepseek-v4.1-flash" });
    const report = try scope.report(t0 - 1_000, t0 + 10_000);
    const rendered = try renderAll(scope.arena(), report);
    try std.testing.expect(mem.find(u8, rendered.markdown, "Free-model calls: **1**") != null);
    try std.testing.expect(mem.find(u8, rendered.text, "Free-model calls: 1 (50% of steps)") != null);
}

test "DeepSeek peak pricing is twice off-peak" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try pricing.PriceTable.loadLeaky(arena_state.allocator());
    const usage: @import("types.zig").Tokens = .{ .output = 1_000_000 };
    const peak = pricing.apiCostUsd(&table, "opencode-go", "deepseek-v4.1-flash", usage, 1794276000000).?;
    const off_peak = pricing.apiCostUsd(&table, "opencode-go", "deepseek-v4.1-flash", usage, 1794312000000).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.2), peak, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), off_peak, 1e-9);
}

test "headline texts are stored in the report and match the Markdown" {
    const scope = try Scope.init("headlines.db");
    defer scope.deinit();
    var fx = &scope.fixture;
    try fx.session(.{ .id = "ses_h", .title = "H" });
    try fx.user("u1", "ses_h", 1, t0);
    try fx.assistant(.{ .id = "a1", .session = "ses_h", .seq = 2, .at = t0 + 1_000, .completed = t0 + 5_000, .tokens = .{ .input = 2_500_000, .output = 3_000, .cache_read = 12_300_000 } });
    const report = try scope.report(t0 - 1_000, t0 + 100 * minute);
    try std.testing.expectEqualStrings("2.5M input · 3K output · 12.3M cache read", report.totals.tokens_text);
    try std.testing.expectEqualStrings("1.0 steps/prompt · 0.0 tool calls/step · 0% reasoning", report.totals.rates_text);
    try std.testing.expect(mem.startsWith(u8, report.categories_text, "Understanding "));
    const rendered = try renderAll(scope.arena(), report);
    try std.testing.expect(mem.find(u8, rendered.markdown, "- Tokens: 2.5M input · 3K output · 12.3M cache read") != null);
    try std.testing.expect(mem.find(u8, rendered.markdown, report.categories_text) != null);
    // A snapshot from before the texts existed still renders them.
    var old = report;
    old.totals.tokens_text = "";
    old.totals.rates_text = "";
    old.categories_text = "";
    const legacy = try renderAll(scope.arena(), old);
    try std.testing.expectEqualStrings(rendered.markdown, legacy.markdown);
}
