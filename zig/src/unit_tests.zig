const std = @import("std");
const mem = std.mem;

test {
    _ = @import("analyze.zig");
    _ = @import("check.zig");
    _ = @import("ci_guest.zig");
    _ = @import("ci_guest_cgroup.zig");
    _ = @import("ci_guest_fs.zig");
    _ = @import("config.zig");
    _ = @import("diff.zig");
    _ = @import("extract.zig");
    _ = @import("graph.zig");
    _ = @import("main.zig");
    _ = @import("model.zig");
    _ = @import("report.zig");
    _ = @import("worker.zig");
    _ = @import("worker_preview.zig");
    _ = @import("zulip.zig");
    _ = @import("zlint.zig");
    _ = @import("opencode.zig");
    _ = @import("patch_worker.zig");
    _ = @import("benchmark_worker.zig");
    _ = @import("health_worker.zig");
    _ = @import("github_wire.zig");
    _ = @import("github_wire_extract.zig");
    _ = @import("github_wire_gen.zig");
    _ = @import("ci_checks.zig");
    _ = @import("ci_vm_protocol.zig");
    _ = @import("ci_vm_sys.zig");
    _ = @import("ci_vm_args.zig");
    _ = @import("ci_vm_log.zig");
    _ = @import("ci_vm_qemu.zig");
    _ = @import("ci_vm_session.zig");
    _ = @import("ci_vm_lane.zig");
    _ = @import("ci_vm_exec.zig");
    _ = @import("ci_vm_ext4.zig");
    _ = @import("ci_vm_source.zig");
    _ = @import("ci_vm_state.zig");
    _ = @import("ci_vm_tree.zig");
    _ = @import("ci_vm_report.zig");
    _ = @import("ci_run.zig");
    _ = @import("ci_run_e2e.zig");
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
