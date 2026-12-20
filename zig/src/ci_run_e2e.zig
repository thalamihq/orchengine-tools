//! End-to-end tests of the real `ci-run` binary against a stand-in for QEMU.
//!
//! `build.zig` builds `ci-run` first and passes its path in as `e2e_options`. The stand-in is a shell script that
//! reads the argument vector the host built, opens the job disk with `debugfs`
//! and speaks the result protocol, so everything on the host runs for real:
//! argument parsing, staging, the disks, the lane, the signals, the reports.

const std = @import("std");
const mem = std.mem;
const e2e_options = @import("e2e_options");
const exec = @import("ci_vm_exec.zig");

const tools_ref = "9e641d042982f060908512c30fd0f5e130588388";
const other_ref = "0123456789abcdef0123456789abcdef01234567";

const fake_qemu =
    \\#!/bin/bash
    \\here=$(dirname "$0")
    \\mode=$(cat "$here/mode")
    \\dir=""; job=""; cache=""
    \\for a in "$@"; do
    \\  case "$a" in
    \\    pipe,id=chresult,path=*) p=${a#*path=}; dir=$(dirname "$p");;
    \\    if=none,id=job,file=*) job=${a#*file=}; job=${job%%,format*};;
    \\    if=none,id=cache,file=*) cache=${a#*file=}; cache=${cache%%,format*};;
    \\  esac
    \\done
    \\# The marker comes after the trap: whoever sees it knows SIGTERM is ignored.
    \\[ "$mode" = stubborn ] && trap '' TERM
    \\echo "$$" > "$here/started"
    \\r="$dir/result.out"; l="$dir/log.out"
    \\say() { echo "$1" >> "$r"; }
    \\say '{"event":"ready","image":"sha256:fake","boot_ms":5}'
    \\debugfs -R "cat /job.json" "$job" 2>/dev/null > "$here/job.json.seen"
    \\names=$(grep -o '"name":"[^"]*"' "$here/job.json.seen" | sed 's/"name":"//;s/"//')
    \\mark_cache() { printf 'DIRTY' | dd of="$cache" bs=1 seek=100000 conv=notrunc 2>/dev/null; }
    \\case "$mode" in
    \\ pass)
    \\  for n in $names; do
    \\    say "{\"event\":\"start\",\"check\":\"$n\"}"; echo "output of $n" >> "$l"
    \\    say "{\"event\":\"end\",\"check\":\"$n\",\"exit_code\":0,\"timed_out\":false,\"duration_ms\":11,\"max_rss_kb\":2048}"
    \\  done
    \\  mark_cache
    \\  say '{"event":"done","passed":true}';;
    \\ fail)
    \\  for n in $names; do
    \\    say "{\"event\":\"start\",\"check\":\"$n\"}"
    \\    say "{\"event\":\"end\",\"check\":\"$n\",\"exit_code\":1,\"timed_out\":false,\"duration_ms\":11,\"max_rss_kb\":2048}"
    \\  done
    \\  mark_cache
    \\  say '{"event":"done","passed":false}';;
    \\ crash) mark_cache; echo "kernel panic" >> "$dir/console.out"; exit 7;;
    \\ stubborn)
    \\  mark_cache
    \\  for i in $(seq 1 40); do sleep 0.5; done
    \\  touch "$here/survived";;
    \\esac
    \\exit 0
    \\
;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    base: []const u8,
    bin: []const u8,
    env: std.process.Environ.Map,

    fn init(self: *Fixture) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const a = self.arena.allocator();
        const io = std.testing.io;
        // The path is relative to the build root, which is where the tests run.
        const here = try std.process.currentPathAlloc(io, a);
        self.bin = try std.Io.Dir.path.resolve(a, &.{ here, e2e_options.ci_run_bin });
        self.env = std.process.Environ.Map.init(a);
        try self.env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
        try self.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try self.env.put("GIT_CONFIG_SYSTEM", "/dev/null");
        // Looked up where `ci-run` itself looks, given the PATH above.
        const helpers = try exec.toolEnviron(a, &self.env);
        for ([_][]const u8{ "git", "mke2fs", "debugfs", "setpriv", "nice", "taskset", "choom" }) |name| {
            const r = try std.process.run(a, io, .{ .argv = &.{ "sh", "-c", "command -v \"$1\"", "sh", name }, .environ_map = &helpers });
            if (!r.term.success()) return error.SkipZigTest;
        }
        self.base = try self.tmp.dir.realPathFileAlloc(io, ".", a);
        try self.tmp.dir.createDirPath(io, "image");
        for ([_][]const u8{ "vmlinuz", "initrd.img", "root.ext4" }) |f| {
            try self.tmp.dir.writeFile(io, .{ .sub_path = try a.print("image/{s}", .{f}), .data = "" });
        }
        try self.setManifest(tools_ref);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "fakeqemu.sh", .data = fake_qemu, .flags = .{ .permissions = .executable_file } });
        try self.mode("pass");
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn tool(self: *Fixture) exec.Tool {
        return .{ .io = std.testing.io, .arena = self.arena.allocator(), .env = &self.env };
    }

    fn mode(self: *Fixture, name: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mode", .data = name });
    }

    fn setManifest(self: *Fixture, ref: ?[]const u8) !void {
        const a = self.arena.allocator();
        const text = if (ref) |r|
            try a.print("{{\"version\":1,\"digest\":\"sha256:fake\",\"tools_ref\":\"{s}\"}}", .{r})
        else
            "{\"version\":1,\"digest\":\"sha256:fake\"}";
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image/manifest.json", .data = text });
    }

    /// A repository with one commit holding a README and a CI workflow that
    /// pins `ref`; returns the commit id.
    fn repoWithCommit(self: *Fixture, ref: []const u8) ![]const u8 {
        return self.repoWithWorkflow(try self.arena.allocator().print("env:\n  ORCHENGINE_TOOLS_REF: {s}\n", .{ref}));
    }

    fn repoWithWorkflow(self: *Fixture, workflow: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const io = std.testing.io;
        try self.tmp.dir.createDirPath(io, "repo/.github/workflows");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "repo/README.md", .data = "hello\n" });
        try self.tmp.dir.writeFile(io, .{
            .sub_path = "repo/.github/workflows/ci.yml",
            .data = workflow,
        });
        const repo = try a.print("{s}/repo", .{self.base});
        const git = [_][]const u8{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false" };
        const t = self.tool();
        try t.run(&(git ++ [_][]const u8{ "init", "-q" }), null);
        try t.run(&(git ++ [_][]const u8{ "add", "-A" }), null);
        try t.run(&(git ++ [_][]const u8{ "commit", "-q", "-m", "one" }), null);
        const out = try t.capture(&(git ++ [_][]const u8{ "rev-parse", "HEAD" }), 128);
        return mem.trim(u8, out, "\n");
    }

    fn argv(self: *Fixture, commit: []const u8, extra: []const []const u8) ![]const []const u8 {
        // Both streams go to one file, as under `ci-run ... > log 2>&1`.
        return self.argvRedirected(commit, extra, "> output.txt 2>&1");
    }

    fn argvRedirected(self: *Fixture, commit: []const u8, extra: []const []const u8, redirect: []const u8) ![]const []const u8 {
        const a = self.arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(a, &.{ "sh", "-c", try a.print("exec \"$0\" \"$@\" {s}", .{redirect}), self.bin, "vm" });
        try list.appendSlice(a, &.{
            "--repo",                 try a.print("{s}/repo", .{self.base}),
            "--commit",               commit,
            "--tier",                 "push",
            "--only",                 "docs-check",
            "--image",                try a.print("{s}/image", .{self.base}),
            "--state",                try a.print("{s}/state", .{self.base}),
            "--qemu",                 try a.print("{s}/fakeqemu.sh", .{self.base}),
            "--cpus",                 "1",
            // The stand-in needs no memory; a busy machine must not fail the tests.
            "--min-spare-memory-mib", "0",
        });
        try list.appendSlice(a, extra);
        return list.items;
    }

    /// Runs ci-run to completion and returns its exit status.
    fn run(self: *Fixture, commit: []const u8, extra: []const []const u8) !u8 {
        const r = try std.process.run(self.arena.allocator(), std.testing.io, .{
            .argv = try self.argv(commit, extra),
            .environ_map = &self.env,
            .cwd = .{ .path = self.base },
        });
        return switch (r.term) {
            .exited => |c| c,
            else => 255,
        };
    }

    fn pidIn(self: *Fixture, path: []const u8) ![]const u8 {
        const text = try self.tmp.dir.readFileAlloc(std.testing.io, path, self.arena.allocator(), .limited(32));
        return mem.trim(u8, text, " \n");
    }

    fn processExists(self: *Fixture, pid: []const u8) bool {
        const path = self.arena.allocator().print("/proc/{s}", .{pid}) catch return true;
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
        return true;
    }

    fn output(self: *Fixture) ![]const u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, "output.txt", self.arena.allocator(), .limited(1 << 20));
    }

    fn exists(self: *Fixture, path: []const u8) bool {
        _ = self.tmp.dir.statFile(std.testing.io, path, .{}) catch return false;
        return true;
    }

    /// The only JSON report in `state/results`, parsed.
    fn report(self: *Fixture) !std.json.Value {
        const a = self.arena.allocator();
        const io = std.testing.io;
        var dir = try self.tmp.dir.openDir(io, "state/results", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var found: ?[]const u8 = null;
        while (try it.next(io)) |e| {
            if (mem.endsWith(u8, e.name, ".json")) {
                try std.testing.expect(found == null);
                found = try a.dupe(u8, e.name);
            }
        }
        const text = try dir.readFileAlloc(io, found.?, a, .limited(1 << 20));
        return (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}));
    }

    fn jobDirIsEmpty(self: *Fixture, lane: []const u8) !bool {
        const io = std.testing.io;
        var dir = self.tmp.dir.openDir(io, try self.arena.allocator().print("state/jobs/{s}", .{lane}), .{ .iterate = true }) catch return true;
        defer dir.close(io);
        var it = dir.iterate();
        return (try it.next(io)) == null;
    }
};

test "a passing run: exit 0, lane replaced, job directory gone, report written, both streams in one file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);

    try std.testing.expectEqual(@as(u8, 0), try f.run(commit, &.{}));

    const out = try f.output();
    // stderr (std.log) and stdout (the table) were written to the same file
    // and neither overwrote the other.
    try std.testing.expect(mem.find(u8, out, "preparing") != null);
    try std.testing.expect(mem.find(u8, out, "booting the VM") != null);
    try std.testing.expect(mem.find(u8, out, "output of docs-check") != null);
    try std.testing.expect(mem.find(u8, out, "result: passed") != null);
    try std.testing.expect(mem.find(u8, out, "cache lane default: updated") != null);

    try std.testing.expect(f.exists("state/lanes/default/cache.ext4"));
    var marker: [5]u8 = undefined;
    const lane = try f.tmp.dir.openFile(std.testing.io, "state/lanes/default/cache.ext4", .{});
    defer lane.close(std.testing.io);
    _ = try lane.readPositionalAll(std.testing.io, &marker, 100000);
    try std.testing.expectEqualStrings("DIRTY", &marker);
    try std.testing.expect(try f.jobDirIsEmpty("default"));

    const rep = try f.report();
    try std.testing.expectEqualStrings("passed", rep.object.get("outcome").?.string);
    try std.testing.expectEqual(@as(i64, 0), rep.object.get("exit_code").?.integer);
    try std.testing.expectEqual(@as(usize, 1), rep.object.get("checks").?.array.items.len);
    try std.testing.expect(f.exists("state/results") and rep.object.get("cache_updated").?.bool);
}

test "a failed check exits 1 and still updates the lane" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);
    try f.mode("fail");

    try std.testing.expectEqual(@as(u8, 1), try f.run(commit, &.{}));
    try std.testing.expect(mem.find(u8, try f.output(), "result: a check failed") != null);
    try std.testing.expect(f.exists("state/lanes/default/cache.ext4"));
    try std.testing.expect(try f.jobDirIsEmpty("default"));
    try std.testing.expectEqualStrings("failed", (try f.report()).object.get("outcome").?.string);
}

test "a crashed VM exits 75, leaves the lane alone and removes the job directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);
    try f.mode("crash");

    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    const out = try f.output();
    try std.testing.expect(mem.find(u8, out, "infrastructure failure (crash)") != null);
    try std.testing.expect(mem.find(u8, out, "kernel panic") != null);
    try std.testing.expect(!f.exists("state/lanes/default/cache.ext4"));
    try std.testing.expect(try f.jobDirIsEmpty("default"));
    const rep = try f.report();
    try std.testing.expectEqualStrings("crash", rep.object.get("infrastructure_failure").?.string);
    try std.testing.expect(!rep.object.get("cache_updated").?.bool);
}

test "a commit and an image that pin different tools are refused before any VM starts, with their own kind" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);

    try f.setManifest(other_ref);
    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    try std.testing.expect(!f.exists("started"));
    const out = try f.output();
    try std.testing.expect(mem.find(u8, out, tools_ref) != null);
    try std.testing.expect(mem.find(u8, out, other_ref) != null);
    const rep = try f.report();
    try std.testing.expectEqualStrings("tools ref mismatch", rep.object.get("infrastructure_failure").?.string);
    try std.testing.expectEqual(@as(i64, 75), rep.object.get("exit_code").?.integer);
    try std.testing.expect(try f.jobDirIsEmpty("default"));

    // An image that names no tools commit is refused the same way.
    try f.tmp.dir.deleteTree(std.testing.io, "state/results");
    try f.setManifest(null);
    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    try std.testing.expect(mem.find(u8, try f.output(), "(missing)") != null);
    try std.testing.expect(!f.exists("started"));
}

test "a commit without a pinned tools ref is refused too" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit("main");
    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    try std.testing.expect(mem.find(u8, try f.output(), "not set exactly once") != null);
    try std.testing.expectEqualStrings("tools ref mismatch", (try f.report()).object.get("infrastructure_failure").?.string);
}

test "closed standard streams do not let terminal output reach ci-run's own descriptors" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);
    const r = try std.process.run(f.arena.allocator(), std.testing.io, .{
        .argv = try f.argvRedirected(commit, &.{}, "<&- >&- 2>&-"),
        .environ_map = &f.env,
        .cwd = .{ .path = f.base },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expectEqualStrings("passed", (try f.report()).object.get("outcome").?.string);
}

test "a run that would leave too little memory is refused before a VM starts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);
    // A later flag wins, so this overrides the fixture's 0. No machine has this much.
    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{ "--min-spare-memory-mib", "4000000000" }));
    try std.testing.expect(mem.find(u8, try f.output(), "--min-spare-memory-mib") != null);
    try std.testing.expect(!f.exists("started"));
}

test "SIGINT ends a VM that ignores SIGTERM, exits 75 and removes the job directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;
    const commit = try f.repoWithCommit(tools_ref);
    try f.mode("stubborn");

    var child = try std.process.spawn(io, .{
        .argv = try f.argv(commit, &.{}),
        .environ_map = &f.env,
        .cwd = .{ .path = f.base },
    });
    // The stand-in writes its pid only after it has set its trap.
    var waited: usize = 0;
    while (!f.exists("started") and waited < 600) : (waited += 1) try io.sleep(.fromMilliseconds(100), .awake);
    try std.testing.expect(f.exists("started"));
    const vm_pid = try f.pidIn("started");
    try std.testing.expect(f.processExists(vm_pid));
    _ = std.os.linux.kill(child.id.?, .INT);
    const term = try child.wait(io);
    try std.testing.expectEqual(@as(u8, 75), term.exited);

    // ci-run returns only after the VM is gone, not merely told to stop.
    try std.testing.expect(!f.processExists(vm_pid));
    try std.testing.expect(!f.exists("survived"));
    try std.testing.expect(!f.exists("state/lanes/default/cache.ext4"));
    try std.testing.expect(try f.jobDirIsEmpty("default"));
    try std.testing.expect(mem.find(u8, try f.output(), "interrupted") != null);
}

/// A `git` that never finishes and ignores SIGTERM, first in the PATH of ci-run.
const stuck_git =
    \\#!/bin/bash
    \\trap '' TERM
    \\here=$(dirname "$0")
    \\echo "$$" > "$here/../git-pid"
    \\for i in $(seq 1 40); do sleep 0.5; done
    \\touch "$here/../git-survived"
    \\
;

fn spawnWithStuckGit(f: *Fixture, commit: []const u8) !std.process.Child {
    const a = f.arena.allocator();
    const io = std.testing.io;
    try f.tmp.dir.createDirPath(io, "bin");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "bin/git", .data = stuck_git, .flags = .{ .permissions = .executable_file } });
    var env = try f.env.clone(a);
    try env.put("PATH", try a.print("{s}/bin:/usr/local/bin:/usr/bin:/bin", .{f.base}));
    const child = try std.process.spawn(io, .{
        .argv = try f.argv(commit, &.{}),
        .environ_map = &env,
        .cwd = .{ .path = f.base },
    });
    var waited: usize = 0;
    while (!f.exists("git-pid") and waited < 600) : (waited += 1) try io.sleep(.fromMilliseconds(100), .awake);
    try std.testing.expect(f.exists("git-pid"));
    return child;
}

test "an interrupt while a helper runs ends it, exits 75 and removes the job directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const commit = try f.repoWithCommit(tools_ref);
    var child = try spawnWithStuckGit(&f, commit);
    const git_pid = try f.pidIn("git-pid");
    try std.testing.expect(f.processExists(git_pid));
    _ = std.os.linux.kill(child.id.?, .INT);
    const term = try child.wait(std.testing.io);
    try std.testing.expectEqual(@as(u8, 75), term.exited);
    try std.testing.expect(!f.processExists(git_pid));
    // ci-run returns only once the helper is gone; one that was waited for
    // would have written this marker.
    try std.testing.expect(!f.exists("git-survived"));
    try std.testing.expect(!f.exists("started"));
    try std.testing.expect(try f.jobDirIsEmpty("default"));
    try std.testing.expect(mem.find(u8, try f.output(), "interrupted while preparing") != null);
}

test "a helper dies with ci-run even when ci-run is killed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = std.testing.io;
    const commit = try f.repoWithCommit(tools_ref);
    var child = try spawnWithStuckGit(&f, commit);
    const pid_text = try f.tmp.dir.readFileAlloc(io, "git-pid", a, .limited(32));
    const proc = try a.print("/proc/{s}", .{mem.trim(u8, pid_text, "\n")});
    try std.testing.expect(std.Io.Dir.cwd().access(io, proc, .{}) != error.FileNotFound);

    _ = std.os.linux.kill(child.id.?, .KILL);
    _ = try child.wait(io);
    // The kernel delivers SIGKILL to the helper; allow it a generous while.
    var waited: usize = 0;
    while (waited < 100) : (waited += 1) {
        std.Io.Dir.cwd().access(io, proc, .{}) catch break;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, proc, .{}));
    try std.testing.expect(!f.exists("git-survived"));
}

test "a refused commit writes a report with its own kind, exits 75 and starts no VM" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = std.testing.io;
    const t = f.tool();
    const repo = try a.print("{s}/repo", .{f.base});
    try f.tmp.dir.createDirPath(io, "repo");
    const git = [_][]const u8{ "git", "-C", repo };
    try t.run(&(git ++ [_][]const u8{ "init", "-q" }), null);
    // A symlink whose target is longer than any path: git stores it happily,
    // the job disk could not.
    const long: [5000]u8 = @splat('x');
    try f.tmp.dir.writeFile(io, .{ .sub_path = "target.bin", .data = &long });
    const oid = mem.trim(u8, try t.capture(&(git ++ [_][]const u8{ "hash-object", "-w", try a.print("{s}/target.bin", .{f.base}) }), 128), "\n");
    try t.run(&(git ++ [_][]const u8{ "update-index", "--add", "--cacheinfo", try a.print("120000,{s},long-link", .{oid}) }), null);
    const tree = mem.trim(u8, try t.capture(&(git ++ [_][]const u8{"write-tree"}), 128), "\n");
    const commit = mem.trim(u8, try t.capture(&(git ++ [_][]const u8{ "-c", "user.name=t", "-c", "user.email=t@t", "commit-tree", tree, "-m", "x" }), 128), "\n");

    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    const out = try f.output();
    try std.testing.expect(mem.find(u8, out, "long-link: symlink target longer than 4096 bytes") != null);
    try std.testing.expect(!f.exists("started"));
    const rep = try f.report();
    try std.testing.expectEqualStrings("refused commit", rep.object.get("infrastructure_failure").?.string);
    try std.testing.expect(mem.find(u8, rep.object.get("infrastructure_detail").?.string, "long-link") != null);
    try std.testing.expectEqual(@as(i64, 75), rep.object.get("exit_code").?.integer);
    try std.testing.expect(!f.exists("state/lanes/default/cache.ext4"));
    try std.testing.expect(try f.jobDirIsEmpty("default"));
}

test "a workflow file that cannot be read gives a refusal report, not a bare failure" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const big = try a.alloc(u8, (1 << 20) + 1024);
    @memset(big, '#');
    const commit = try f.repoWithWorkflow(big);

    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    try std.testing.expect(!f.exists("started"));
    const rep = try f.report();
    try std.testing.expectEqualStrings("refused commit", rep.object.get("infrastructure_failure").?.string);
    try std.testing.expect(mem.find(u8, rep.object.get("infrastructure_detail").?.string, "ci.yml is larger than 1 MiB") != null);
    try std.testing.expect(try f.jobDirIsEmpty("default"));
}

test "a workflow that sets the tools ref twice is refused as a mismatch" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dup = "env:\n  ORCHENGINE_TOOLS_REF: " ++ tools_ref ++ "\njobs:\n  a:\n    env:\n      ORCHENGINE_TOOLS_REF: " ++ other_ref ++ "\n";
    const commit = try f.repoWithWorkflow(dup);
    try std.testing.expectEqual(@as(u8, 75), try f.run(commit, &.{}));
    try std.testing.expect(!f.exists("started"));
    try std.testing.expectEqualStrings("tools ref mismatch", (try f.report()).object.get("infrastructure_failure").?.string);
}

fn statusFlagsOf(fd: std.posix.fd_t) !u32 {
    const rc = std.os.linux.fcntl(fd, std.os.linux.F.GETFL, 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
    return @intCast(rc);
}

test "ci-run leaves the flags of a shared stdout alone, during the run and after SIGKILL" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;
    const linux = std.os.linux;
    const commit = try f.repoWithCommit(tools_ref);
    try f.mode("stubborn");

    // A blocking pipe, as a shell would hand to ci-run; this process keeps both
    // ends and so shares the open file description of the one ci-run writes to.
    var ends: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })));
    defer _ = linux.close(ends[0]);
    defer _ = linux.close(ends[1]);
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    try std.testing.expectEqual(@as(u32, 0), (try statusFlagsOf(ends[1])) & nonblock);

    var child = try std.process.spawn(io, .{
        .argv = try f.argvRedirected(commit, &.{}, "2> output.txt"),
        .environ_map = &f.env,
        .cwd = .{ .path = f.base },
        .stdout = .{ .file = .{ .handle = ends[1], .flags = .{ .nonblocking = false } } },
    });
    var waited: usize = 0;
    while (!f.exists("started") and waited < 600) : (waited += 1) try io.sleep(.fromMilliseconds(100), .awake);
    try std.testing.expect(f.exists("started"));
    // The run is under way, with its terminal in use.
    try std.testing.expectEqual(@as(u32, 0), (try statusFlagsOf(ends[1])) & nonblock);

    _ = linux.kill(child.id.?, .KILL);
    _ = try child.wait(io);
    // A killed ci-run cannot put anything back, so nothing may have been changed.
    try std.testing.expectEqual(@as(u32, 0), (try statusFlagsOf(ends[1])) & nonblock);
    const vm_pid = try f.pidIn("started");
    var gone = false;
    for (0..100) |_| {
        if (!f.processExists(vm_pid)) {
            gone = true;
            break;
        }
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    try std.testing.expect(gone);
}
