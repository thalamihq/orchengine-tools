const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // `@cImport` is gone in Zig 0.17, so the SQLite header is translated by the build system.
    const sqlite_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_mod = sqlite_c.createModule();
    c_mod.linkSystemLibrary("sqlite3", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.linkSystemLibrary("sqlite3", .{});
    mod.addImport("c", c_mod);
    const exe = b.addExecutable(.{
        .name = "orch-usage",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run orch-usage").dependOn(&run.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/unit_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.linkSystemLibrary("sqlite3", .{});
    test_mod.addImport("c", c_mod);
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    // The import guard in unit_tests.zig reads src/, which the Run step cache does
    // not track, so a cached result could hide a newly added, unimported file.
    run_tests.setCwd(b.path("."));
    run_tests.has_side_effects = true;
    b.step("test", "Run tests").dependOn(&run_tests.step);
}
