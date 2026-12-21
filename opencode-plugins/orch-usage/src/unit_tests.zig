const std = @import("std");
const mem = std.mem;

test {
    _ = @import("main.zig");
    _ = @import("types.zig");
    _ = @import("sqlite.zig");
    _ = @import("paths.zig");
    _ = @import("opencode_db.zig");
    _ = @import("history.zig");
    _ = @import("history_file.zig");
    _ = @import("pricing.zig");
    _ = @import("allowance_plans.zig");
    _ = @import("allowance_series.zig");
    _ = @import("allowance_calibrate.zig");
    _ = @import("allowance_route.zig");
    _ = @import("allowance_models.zig");
    _ = @import("allowance_test.zig");
    _ = @import("allowance_fix_test.zig");
    _ = @import("allowance_format.zig");
    _ = @import("allowance_pools_test.zig");
    _ = @import("allowance_joint.zig");
    _ = @import("allowance_store.zig");
    _ = @import("allowance_review_test.zig");
    _ = @import("source_logs.zig");
    _ = @import("allowance_sources.zig");
    _ = @import("source_agy.zig");
    _ = @import("source_claude_code.zig");
    _ = @import("http_json.zig");
    _ = @import("text.zig");
    _ = @import("rows.zig");
    _ = @import("providers.zig");
    _ = @import("provider_state.zig");
    _ = @import("provider_openai.zig");
    _ = @import("provider_anthropic.zig");
    _ = @import("provider_google_agy.zig");
    _ = @import("provider_opencode_go.zig");
    _ = @import("review_time.zig");
    _ = @import("opencode_review_db.zig");
    _ = @import("review_data.zig");
    _ = @import("review_types.zig");
    _ = @import("review_load_test.zig");
    _ = @import("review_report_test.zig");
    _ = @import("review_shell.zig");
    _ = @import("review_format.zig");
    _ = @import("review_experiments.zig");
    _ = @import("review_state.zig");
    _ = @import("review_args.zig");
    _ = @import("review_quota.zig");
    _ = @import("review_cli.zig");
    _ = @import("review_cli_test.zig");
    _ = @import("review_history_test.zig");
    _ = @import("integration_ids_test.zig");
}

test "every source file with tests is imported by the test root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const test_root = @embedFile("unit_tests.zig");

    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);

    var missing: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!mem.endsWith(u8, entry.name, ".zig")) continue;
        if (mem.eql(u8, entry.name, "unit_tests.zig")) continue;

        const source = try dir.readFileAlloc(io, entry.name, gpa, .limited(4 * 1024 * 1024));
        defer gpa.free(source);
        const has_tests = mem.startsWith(u8, source, "test ") or
            mem.find(u8, source, "\ntest ") != null;
        if (!has_tests) continue;

        const import = try gpa.print("@import(\"{s}\")", .{entry.name});
        defer gpa.free(import);
        if (mem.find(u8, test_root, import) == null) {
            std.log.warn("src/{s} has tests but unit_tests.zig does not import it", .{entry.name});
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}
