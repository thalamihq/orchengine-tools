//! Housekeeping for the state directory of `ci-run vm`: old results are
//! pruned, and a run does not start on a nearly full disk. Cache lanes are
//! never touched here: a lane is only ever deleted by a person.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const sys = @import("ci_vm_sys.zig");

pub const default_keep_results = 200;
pub const default_min_free_gib = 20;
const gib: u64 = 1 << 30;

/// What a run must leave free while it runs: half of the start requirement, so
/// a run that began with enough room is not stopped by ordinary writes.
pub fn runningFloorBytes(min_free_gib: u64) u64 {
    return min_free_gib *| gib / 2;
}

/// Memory left for everything else on the machine once the guest has its own.
pub const default_min_spare_memory_mib = 3072;

pub const Error = error{ LowDiskSpace, LowMemory } || Allocator.Error;

/// Refuses to start when the filesystem under `path` has less than
/// `min_free_gib` GiB available. `message` receives the explanation.
pub fn requireFree(arena: Allocator, path: []const u8, min_free_gib: u64, message: *[]const u8) Error!void {
    if (min_free_gib == 0) return;
    const free = sys.freeBytes(path) catch return; // unknown: do not block the run
    if (free >= min_free_gib *| gib) return;
    message.* = try arena.print(
        "only {d}.{d} GiB are free where {s} lives and a run needs at least {d} GiB (--min-free-gib); free some space or delete a cache lane you no longer need",
        .{ free / gib, (free % gib) * 10 / gib, path, min_free_gib },
    );
    return error.LowDiskSpace;
}

/// The `MemAvailable` line of /proc/meminfo, in MiB; null when there is none.
fn availableMib(meminfo: []const u8) ?u64 {
    var lines = mem.splitScalar(u8, meminfo, '\n');
    while (lines.next()) |line| {
        if (!mem.startsWith(u8, line, "MemAvailable:")) continue;
        var words = mem.tokenizeAny(u8, line["MemAvailable:".len..], " \tkB");
        const kib = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return kib / 1024;
    }
    return null;
}

/// Refuses to start a guest of `guest_mib` when that would leave less than
/// `spare_mib` of the available memory for the rest of the machine: the kernel
/// or systemd-oomd could then kill the user's programs. `message` receives the
/// explanation.
pub fn requireMemory(arena: Allocator, meminfo: []const u8, guest_mib: u64, spare_mib: u64, message: *[]const u8) Error!void {
    if (spare_mib == 0) return;
    const available = availableMib(meminfo) orelse {
        std.log.warn("cannot tell how much memory is available, so it is not checked", .{});
        return;
    };
    if (available >= guest_mib +| spare_mib) return;
    message.* = try arena.print(
        "only {d} MiB of memory are available and a run needs {d} MiB: {d} for the guest (--memory) and {d} left for everything else (--min-spare-memory-mib); close something or wait",
        .{ available, guest_mib +| spare_mib, guest_mib, spare_mib },
    );
    return error.LowMemory;
}

const suffixes = [_][]const u8{ ".json.tmp", ".json", ".log" };

fn stemOf(name: []const u8) ?[]const u8 {
    for (suffixes) |suffix| {
        if (!mem.endsWith(u8, name, suffix)) continue;
        const stem = name[0 .. name.len - suffix.len];
        // `<epoch ms>-<pid>-...`: leave anything else in the directory alone.
        const dash = mem.findScalar(u8, stem, '-') orelse return null;
        if (dash == 0) return null;
        for (stem[0..dash]) |c| if (!std.ascii.isDigit(c)) return null;
        return stem;
    }
    return null;
}

fn newerFirst(_: void, a: []const u8, b: []const u8) bool {
    const ka = leadingNumber(a);
    const kb = leadingNumber(b);
    if (ka != kb) return ka > kb;
    return mem.order(u8, a, b) == .gt;
}

fn leadingNumber(stem: []const u8) u64 {
    const dash = mem.findScalar(u8, stem, '-') orelse stem.len;
    return std.fmt.parseInt(u64, stem[0..dash], 10) catch 0;
}

/// The process id inside a result stem `<epoch ms>-<pid>-...`.
fn pidOf(stem: []const u8) ?std.os.linux.pid_t {
    const first = mem.findScalar(u8, stem, '-') orelse return null;
    const rest = stem[first + 1 ..];
    const end = mem.findScalar(u8, rest, '-') orelse rest.len;
    return std.fmt.parseInt(std.os.linux.pid_t, rest[0..end], 10) catch null;
}

/// A run writes its `.log` while it goes and its `.json` last, so a stem with
/// no `.json` whose process still exists belongs to a run that is in progress.
/// A process id that was reused only keeps an old stem a little longer.
fn inProgress(dir: std.Io.Dir, io: std.Io, arena: Allocator, stem: []const u8) bool {
    const pid = pidOf(stem) orelse return false;
    if (!sys.pidAlive(pid)) return false;
    const name = arena.print("{s}.json", .{stem}) catch return true;
    _ = dir.statFile(io, name, .{}) catch return true;
    return false;
}

/// Keeps the newest `keep` results (a result is the `.json` and `.log` of one
/// run) in `results_dir` and deletes the rest, except those of a run that is
/// still in progress, which neither count nor go.
pub fn pruneResults(io: std.Io, arena: Allocator, results_dir: []const u8, keep: usize) void {
    var dir = std.Io.Dir.cwd().openDir(io, results_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var stems: std.StringHashMapUnmanaged(void) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const stem = stemOf(entry.name) orelse continue;
        if (inProgress(dir, io, arena, stem)) continue;
        const owned = arena.dupe(u8, stem) catch return;
        stems.put(arena, owned, {}) catch return;
    }
    const list = arena.alloc([]const u8, stems.count()) catch return;
    var keys = stems.keyIterator();
    var i: usize = 0;
    while (keys.next()) |k| : (i += 1) list[i] = k.*;
    mem.sort([]const u8, list, {}, newerFirst);
    if (list.len <= keep) return;
    for (list[keep..]) |stem| {
        for (suffixes) |suffix| {
            const name = arena.print("{s}{s}", .{ stem, suffix }) catch return;
            dir.deleteFile(io, name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.log.warn("cannot remove old result {s}: {t}", .{ name, err }),
            };
        }
    }
}

// ---- tests -------------------------------------------------------------

test "only the newest results are kept, whole pairs at a time, and other files stay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "results");
    for (1..8) |n| {
        for ([_][]const u8{ "json", "log" }) |ext| {
            const name = try a.print("results/{d}-77-0123456789ab-push.{s}", .{ 1_700_000_000_000 + n, ext });
            try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
        }
    }
    // A run that died before its JSON was renamed, and unrelated files.
    try tmp.dir.writeFile(io, .{ .sub_path = "results/1700000000001-77-0123456789ab-push.json.tmp", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "results/notes.txt", .data = "mine" });
    try tmp.dir.writeFile(io, .{ .sub_path = "results/-x.log", .data = "mine" });

    pruneResults(io, a, try tmp.dir.realPathFileAlloc(io, "results", a), 3);

    for (1..5) |n| {
        for ([_][]const u8{ "json", "log", "json.tmp" }) |ext| {
            const name = try a.print("results/{d}-77-0123456789ab-push.{s}", .{ 1_700_000_000_000 + n, ext });
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{}));
        }
    }
    for (5..8) |n| {
        for ([_][]const u8{ "json", "log" }) |ext| {
            _ = try tmp.dir.statFile(io, try a.print("results/{d}-77-0123456789ab-push.{s}", .{ 1_700_000_000_000 + n, ext }), .{});
        }
    }
    _ = try tmp.dir.statFile(io, "results/notes.txt", .{});
    _ = try tmp.dir.statFile(io, "results/-x.log", .{});
}

test "a run refuses to start below the free-space threshold, and says how much is free" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var message: []const u8 = "";
    // No machine has this much free; every machine has more than none.
    try std.testing.expectError(error.LowDiskSpace, requireFree(a, path, 1 << 40, &message));
    try std.testing.expect(mem.find(u8, message, "--min-free-gib") != null);
    try std.testing.expect(mem.find(u8, message, path) != null);
    try requireFree(a, path, 0, &message);
}

test "a guest that would leave too little memory is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info = "MemTotal:       32177716 kB\nMemFree:          900000 kB\nMemAvailable:    9437184 kB\nSwapFree: 0 kB\n";
    var message: []const u8 = "";
    // 9216 MiB available: exactly enough for 6144 + 3072, and not for one more.
    try requireMemory(a, info, 6144, 3072, &message);
    try std.testing.expectError(error.LowMemory, requireMemory(a, info, 6144, 3073, &message));
    try std.testing.expect(mem.find(u8, message, "9216 MiB") != null);
    try std.testing.expect(mem.find(u8, message, "--min-spare-memory-mib") != null);
    try requireMemory(a, info, 1 << 40, 0, &message);
    // Unknown does not block a run.
    try requireMemory(a, "MemTotal: 1 kB\n", 6144, 3072, &message);
    try requireMemory(a, "MemAvailable: lots\n", 6144, 3072, &message);
}

test "the files of a run that is still going are never pruned, even with nothing to keep" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "results");

    // A process that has ended, so its id is free.
    var child = try std.process.spawn(io, .{ .argv = &.{"true"} });
    const gone: std.os.linux.pid_t = child.id.?;
    _ = try child.wait(io);
    const me = std.os.linux.getpid();

    const live = try a.print("1700000000001-{d}-0123456789ab-push", .{me});
    const finished_live = try a.print("1700000000002-{d}-0123456789ab-push", .{me});
    const dead = try a.print("1700000000003-{d}-0123456789ab-push", .{gone});
    for ([_]struct { stem: []const u8, exts: []const []const u8 }{
        .{ .stem = live, .exts = &.{ "log", "json.tmp" } },
        .{ .stem = finished_live, .exts = &.{ "log", "json" } },
        .{ .stem = dead, .exts = &.{"log"} },
    }) |r| {
        for (r.exts) |ext| try tmp.dir.writeFile(io, .{ .sub_path = try a.print("results/{s}.{s}", .{ r.stem, ext }), .data = "x" });
    }

    pruneResults(io, a, try tmp.dir.realPathFileAlloc(io, "results", a), 0);

    _ = try tmp.dir.statFile(io, try a.print("results/{s}.log", .{live}), .{});
    _ = try tmp.dir.statFile(io, try a.print("results/{s}.json.tmp", .{live}), .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, try a.print("results/{s}.log", .{finished_live}), .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, try a.print("results/{s}.json", .{finished_live}), .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, try a.print("results/{s}.log", .{dead}), .{}));
}
