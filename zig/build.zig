const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "zigdepends",
        .root_module = mod,
    });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);
    // The wrapper builds only this, so a broken worker cannot block zigdepends.
    b.step("zigdepends", "Build and install only zigdepends").dependOn(&install_exe.step);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    const run_step = b.step("run", "Run zigdepends");
    run_step.dependOn(&run.step);

    const orche_mod = b.createModule(.{
        .root_source_file = b.path("src/orche.zig"),
        .target = target,
        .optimize = optimize,
    });
    const orche = b.addExecutable(.{
        .name = "orche",
        .root_module = orche_mod,
    });
    b.installArtifact(orche);

    const github_wire_mod = b.createModule(.{
        .root_source_file = b.path("src/github_wire_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const github_wire = b.addExecutable(.{
        .name = "github-wire",
        .root_module = github_wire_mod,
    });
    b.installArtifact(github_wire);

    const ci_run_mod = b.createModule(.{
        .root_source_file = b.path("src/ci_run.zig"),
        .target = target,
        .optimize = optimize,
    });
    const ci_run = b.addExecutable(.{
        .name = "ci-run",
        .root_module = ci_run_mod,
    });
    b.installArtifact(ci_run);

    const worker_mod = b.createModule(.{
        .root_source_file = b.path("src/worker.zig"),
        .target = target,
        .optimize = optimize,
    });
    const worker = b.addExecutable(.{
        .name = "pr-worker",
        .root_module = worker_mod,
    });
    b.installArtifact(worker);

    const run_worker = b.addRunArtifact(worker);
    run_worker.addPassthruArgs();
    b.step("worker", "Run the PR status worker").dependOn(&run_worker.step);

    const patch_mod = b.createModule(.{
        .root_source_file = b.path("src/patch_worker.zig"),
        .target = target,
        .optimize = optimize,
    });
    const patch_worker = b.addExecutable(.{
        .name = "patch-worker",
        .root_module = patch_mod,
    });
    b.installArtifact(patch_worker);

    const run_patch = b.addRunArtifact(patch_worker);
    run_patch.addPassthruArgs();
    b.step("patch-worker", "Run the VM update worker").dependOn(&run_patch.step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_worker.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bench_worker = b.addExecutable(.{
        .name = "benchmark-worker",
        .root_module = bench_mod,
    });
    b.installArtifact(bench_worker);

    const run_bench = b.addRunArtifact(bench_worker);
    run_bench.addPassthruArgs();
    b.step("benchmark-worker", "Run the benchmark summary worker").dependOn(&run_bench.step);

    const health_mod = b.createModule(.{
        .root_source_file = b.path("src/health_worker.zig"),
        .target = target,
        .optimize = optimize,
    });
    const health_worker = b.addExecutable(.{
        .name = "health-worker",
        .root_module = health_mod,
    });
    b.installArtifact(health_worker);

    const run_health = b.addRunArtifact(health_worker);
    run_health.addPassthruArgs();
    b.step("health-worker", "Run the health status worker").dependOn(&run_health.step);

    const ci_guest_mod = b.createModule(.{
        .root_source_file = b.path("src/ci_guest.zig"),
        .target = target,
        .optimize = optimize,
    });
    const ci_guest = b.addExecutable(.{
        .name = "ci-guest",
        .root_module = ci_guest_mod,
    });
    b.installArtifact(ci_guest);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/unit_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The end-to-end tests of ci-run run the real binary, which is built first.
    const e2e_options = b.addOptions();
    e2e_options.addOptionPath("ci_run_bin", ci_run.getEmittedBin());
    test_mod.addImport("e2e_options", e2e_options.createModule());
    const tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    // The import guard in unit_tests.zig reads src/, which the Run step cache does
    // not track, so a cached result could hide a newly added, unimported file.
    run_tests.setCwd(b.path("."));
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);
}
