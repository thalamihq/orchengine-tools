//! Linux-only task runner for OrchEngine projects.
//!
//! The command surface stays stable; multiplatform support is tracked by the
//! follow-up ticket.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

const usage =
    \\orche — OrchEngine tooling runner
    \\
    \\usage: orche <command> [target] [options]
    \\
    \\commands:
    \\  lint              build/select zlint and run it on target
    \\  check             zlint findings + zdepends project findings
    \\  verify            check, build, test, TSan, generation, system tests
    \\  test-system       run the system tests
    \\  generation-check  check generated files are current
    \\  coverage          build test binaries and run kcov
    \\  coverage-view     print or open the coverage report
    \\  test-audit        run coverage and print the test count
    \\  typecheck-js      type-check the editor JavaScript
    \\  test-js           run the editor JavaScript tests
    \\  build-ui          build the editor UI
    \\  test-ui           run the editor UI tests
    \\  test-ui-update    update the editor UI snapshots
    \\  watch-ui          watch and rebuild the editor UI
    \\
    \\options:
    \\  --release         use the pinned prebuilt zlint (CI)
    \\  --source          build zlint from the tooling checkout (default)
    \\  --tools-dir DIR   orchengine-tools checkout (default: ../orchengine-tools)
    \\  -h, --help        print this help
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        std.debug.print("{s}", .{usage});
        return;
    }

    const command = args[1];
    if (mem.eql(u8, command, "-h") or mem.eql(u8, command, "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    var target: []const u8 = ".";
    var release = false;
    var tools_arg: ?[]const u8 = null;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.eql(u8, arg, "--release")) {
            release = true;
        } else if (mem.eql(u8, arg, "--source")) {
            release = false;
        } else if (mem.eql(u8, arg, "--tools-dir")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("orche: --tools-dir requires a value\n", .{});
                std.process.exit(2);
            }
            tools_arg = args[i];
        } else if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (mem.startsWith(u8, arg, "-")) {
            std.debug.print("orche: unknown option '{s}'\n", .{arg});
            std.process.exit(2);
        } else {
            target = arg;
        }
    }

    const cwd = try std.process.currentPathAlloc(io, arena);
    const target_abs = try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, target });
    const tools_dir = try resolveToolsDir(arena, cwd, target_abs, tools_arg, init.environ_map);
    const zig_dir = try std.Io.Dir.path.join(arena, &.{ tools_dir, "zig" });

    dispatch(io, arena, zig_dir, target_abs, command, release, init.environ_map) catch |err| {
        std.debug.print("orche: {s} failed: {s}\n", .{ command, @errorName(err) });
        std.process.exit(1);
    };
}

fn resolveToolsDir(
    arena: Allocator,
    cwd: []const u8,
    target: []const u8,
    tools_arg: ?[]const u8,
    env: *const std.process.Environ.Map,
) ![]const u8 {
    if (tools_arg) |t| return std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, t });
    if (env.get("ORCHENGINE_TOOLS")) |t| return std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, t });
    return std.Io.Dir.path.resolveAlloc(arena, &.{ target, "..", "orchengine-tools" });
}

fn dispatch(
    io: Io,
    arena: Allocator,
    zig_dir: []const u8,
    target: []const u8,
    command: []const u8,
    release: bool,
    environ_map: *const std.process.Environ.Map,
) !void {
    if (mem.eql(u8, command, "lint")) return cmdLint(io, arena, zig_dir, target, release);
    if (mem.eql(u8, command, "check")) return cmdCheck(io, arena, zig_dir, target, release);
    if (mem.eql(u8, command, "verify")) return cmdVerify(io, arena, zig_dir, target, release);
    if (mem.eql(u8, command, "test-system")) return cmdTestSystem(io, arena, target);
    if (mem.eql(u8, command, "generation-check")) return cmdGenerationCheck(io, target);
    if (mem.eql(u8, command, "coverage")) return cmdCoverage(io, arena, target, environ_map);
    if (mem.eql(u8, command, "coverage-view")) return cmdCoverageView(io, arena, target, environ_map);
    if (mem.eql(u8, command, "test-audit")) return cmdTestAudit(io, arena, target, environ_map);
    if (mem.eql(u8, command, "typecheck-js")) return runBun(io, arena, target, &.{ "run", "typecheck:js" });
    if (mem.eql(u8, command, "test-js")) return runBun(io, arena, target, &.{ "run", "test:js" });
    if (mem.eql(u8, command, "build-ui")) return runBun(io, arena, target, &.{ "run", "build:ui" });
    if (mem.eql(u8, command, "test-ui")) return cmdTestUi(io, arena, target, false);
    if (mem.eql(u8, command, "test-ui-update")) return cmdTestUi(io, arena, target, true);
    if (mem.eql(u8, command, "watch-ui")) return runBun(io, arena, target, &.{ "run", "dev:ui" });

    std.debug.print("orche: unknown command '{s}'\n\n{s}", .{ command, usage });
    std.process.exit(2);
}

fn selectZlint(io: Io, arena: Allocator, zig_dir: []const u8, release: bool) ![]const u8 {
    if (release) {
        try runTool(io, arena, zig_dir, "zlint-download");
        return std.Io.Dir.path.join(arena, &.{ zig_dir, ".tmp", "zlint", "zlint" });
    }
    try runTool(io, arena, zig_dir, "zlint-rules-build");
    return std.Io.Dir.path.join(arena, &.{ zig_dir, "bin", "zlint-orche" });
}

fn cmdLint(io: Io, arena: Allocator, zig_dir: []const u8, target: []const u8, release: bool) !void {
    const bin = try selectZlint(io, arena, zig_dir, release);
    try run(io, &.{bin}, target);
    try runFmtCheck(io, arena, target);
}

fn cmdCheck(io: Io, arena: Allocator, zig_dir: []const u8, target: []const u8, release: bool) !void {
    const zlint_bin = try selectZlint(io, arena, zig_dir, release);
    const tmp_root = try std.Io.Dir.path.join(arena, &.{ zig_dir, ".tmp" });
    try std.Io.Dir.cwd().createDirPath(io, tmp_root);
    var random_bytes: [8]u8 = undefined;
    std.Io.random(io, &random_bytes);
    const random_id = mem.readInt(u64, &random_bytes, .little);
    const unique = try arena.print("check-{x}", .{random_id});
    const tmp_dir = try std.Io.Dir.path.join(arena, &.{ tmp_root, unique });
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);

    var keep = false;
    defer if (!keep) std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    errdefer {
        keep = true;
        std.debug.print("orche: check artifacts kept at {s}\n", .{tmp_dir});
    }

    const report = try std.Io.Dir.path.join(arena, &.{ tmp_dir, "zlint-report.jsonl" });

    try run(io, &.{
        "bash",
        "-c",
        "\"$1\" --format json . > \"$2\"; status=$?; [ \"$status\" -eq 0 ] || [ \"$status\" -eq 1 ]",
        "orche",
        zlint_bin,
        report,
    }, target);

    const zdepends = try std.Io.Dir.path.join(arena, &.{ zig_dir, "zig-out", "bin", "zigdepends" });
    try run(io, &.{ zdepends, "--check", "--zlint-report", report, target }, null);
    try runFmtCheck(io, arena, target);
}

fn cmdVerify(io: Io, arena: Allocator, zig_dir: []const u8, target: []const u8, release: bool) !void {
    try cmdCheck(io, arena, zig_dir, target, release);
    try run(io, &.{ "zig", "build" }, target);
    try run(io, &.{ "zig", "build", "test" }, target);
    try run(io, &.{ "zig", "build", "test", "-Dtsan=true" }, target);
    // Generation freshness and the system tests are the target repository's own
    // build steps.
    try run(io, &.{ "zig", "build", "generation-check" }, target);
    try cmdTestSystem(io, arena, target);
}

fn cmdTestSystem(io: Io, arena: Allocator, target: []const u8) !void {
    try run(io, &.{ "zig", "build", try systemTestStep(io, arena, target) }, target);
}

/// `test-system`, or `e2e` for a target from before the step was renamed.
fn systemTestStep(io: Io, arena: Allocator, target: []const u8) ![]const u8 {
    const path = try std.Io.Dir.path.join(arena, &.{ target, "build", "system_test_steps.zig" });
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return "test-system",
        else => return err,
    };
    return if (mem.find(u8, source, "\"test-system\"") != null) "test-system" else "e2e";
}

fn cmdGenerationCheck(io: Io, target: []const u8) !void {
    try run(io, &.{ "zig", "build", "generation-check" }, target);
}

fn cmdCoverage(io: Io, arena: Allocator, target: []const u8, environ_map: *const std.process.Environ.Map) !void {
    try run(io, &.{ "zig", "build", "test-bin" }, target);
    run(io, &.{ "kcov", "--version" }, target) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("orche: coverage: kcov is not installed\n", .{});
            return error.CommandFailed;
        },
        else => return err,
    };
    for ([_][]const u8{ ".tmp/coverage", ".tmp/coverage-root", ".tmp/coverage-nodes", ".tmp/coverage-generated" }) |path| {
        const full = try std.Io.Dir.path.join(arena, &.{ target, path });
        defer arena.free(full);
        std.Io.Dir.cwd().deleteTree(io, full) catch {};
    }
    const bin_dir = blk: {
        if (environ_map.get("ZIG_OUT")) |zig_out| {
            if (zig_out.len > 0) break :blk zig_out;
        }
        break :blk try std.Io.Dir.path.join(arena, &.{ target, "zig-out" });
    };
    const test_bin = try std.Io.Dir.path.join(arena, &.{ bin_dir, "bin/orchengine-test" });
    const nodes_bin = try std.Io.Dir.path.join(arena, &.{ bin_dir, "bin/orchengine-test-nodes" });
    const generated_bin = try std.Io.Dir.path.join(arena, &.{ bin_dir, "bin/orchengine-test-generated" });
    try run(io, &.{ "kcov", "--include-pattern=src/", ".tmp/coverage-root", test_bin }, target);
    try run(io, &.{ "kcov", "--include-pattern=src/", ".tmp/coverage-nodes", nodes_bin }, target);
    try run(io, &.{ "kcov", "--include-pattern=customworkflows/", ".tmp/coverage-generated", generated_bin }, target);
    try run(io, &.{ "kcov", "--merge", ".tmp/coverage", ".tmp/coverage-root", ".tmp/coverage-nodes", ".tmp/coverage-generated" }, target);
}

fn cmdCoverageView(io: Io, arena: Allocator, target: []const u8, environ_map: *const std.process.Environ.Map) !void {
    const index = try std.Io.Dir.path.join(arena, &.{ target, ".tmp/coverage/index.html" });
    std.Io.Dir.cwd().access(io, index, .{}) catch {
        std.debug.print("orche: run 'orche coverage' first\n", .{});
        return error.FileNotFound;
    };
    const has_display = blk: {
        if (environ_map.get("DISPLAY")) |value| if (value.len > 0) break :blk true;
        if (environ_map.get("WAYLAND_DISPLAY")) |value| if (value.len > 0) break :blk true;
        break :blk false;
    };
    if (has_display) {
        if (run(io, &.{ "xdg-open", index }, null)) |_| {
            std.debug.print("Opened {s}\n", .{index});
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    std.debug.print("Open file://{s}\n", .{index});
}

fn cmdTestAudit(io: Io, arena: Allocator, target: []const u8, environ_map: *const std.process.Environ.Map) !void {
    try cmdCoverage(io, arena, target, environ_map);
    var test_count: usize = 0;
    var test_files: usize = 0;
    for ([_][]const u8{ "src", "customworkflows" }) |dir_name| {
        const dir_path = try std.Io.Dir.path.join(arena, &.{ target, dir_name });
        defer arena.free(dir_path);
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!mem.endsWith(u8, entry.basename, ".zig")) continue;
            const data = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(16 << 20));
            defer arena.free(data);
            var file_tests: usize = 0;
            var lines = mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (mem.startsWith(u8, line, "test ")) file_tests += 1;
            }
            if (file_tests > 0) test_files += 1;
            test_count += file_tests;
        }
    }
    std.debug.print("test audit: {d} test declarations across {d} files\n", .{ test_count, test_files });
    std.debug.print("coverage report: .tmp/coverage/index.html\n", .{});
}

fn cmdTestUi(io: Io, arena: Allocator, target: []const u8, update: bool) !void {
    // Build the bundle first: `zig build` embeds whatever is in
    // frontend/static/app at compile time, and `test:ui` would otherwise swap
    // the bundle after the binary was compiled, testing the previous UI.
    try runBun(io, arena, target, &.{ "run", "build:ui" });
    try run(io, &.{ "zig", "build" }, target);
    if (update) {
        try runBun(io, arena, target, &.{ "run", "test:ui:update" });
    } else {
        try runBun(io, arena, target, &.{ "run", "test:ui" });
    }
}

fn runTool(io: Io, arena: Allocator, zig_dir: []const u8, name: []const u8) !void {
    const script = try std.Io.Dir.path.join(arena, &.{ zig_dir, name });
    try run(io, &.{ "bash", script }, null);
}

/// `zig fmt --check` over build.zig and the top-level .zig files in src/
/// and customworkflows/ (the retired fmt-check.sh glob scope).
fn runFmtCheck(io: Io, arena: Allocator, target: []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(arena);
    try argv.appendSlice(arena, &.{ "zig", "fmt", "--check", "build.zig" });
    for ([_][]const u8{ "src", "customworkflows" }) |dir_name| {
        const dir_path = try std.Io.Dir.path.join(arena, &.{ target, dir_name });
        defer arena.free(dir_path);
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(arena);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!mem.endsWith(u8, entry.name, ".zig")) continue;
            try names.append(arena, try arena.print("{s}/{s}", .{ dir_name, entry.name }));
        }
        mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return mem.order(u8, a, b) == .lt;
            }
        }.lt);
        try argv.appendSlice(arena, names.items);
    }
    try run(io, argv.items, target);
}

fn runBun(io: Io, arena: Allocator, target: []const u8, args: []const []const u8) !void {
    const editor = try std.Io.Dir.path.join(arena, &.{ target, "frontend" });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "bun");
    try argv.appendSlice(arena, args);
    try run(io, argv.items, editor);
}

fn run(io: Io, argv: []const []const u8, cwd: ?[]const u8) !void {
    std.debug.print("orche:", .{});
    for (argv) |arg| std.debug.print(" {s}", .{arg});
    std.debug.print("\n", .{});

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
    });
    const term = try child.wait(io);
    if (!term.success()) return error.CommandFailed;
}
