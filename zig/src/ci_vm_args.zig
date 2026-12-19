//! Command line of `ci-run vm`: parsing and validation, with no side effects.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const checks = @import("ci_checks.zig");
const state = @import("ci_vm_state.zig");

pub const usage =
    \\usage: ci-run vm --repo PATH --commit SHA --tier push|premerge [options]
    \\
    \\Runs the CI checks for one commit in a throwaway VM with no network.
    \\
    \\required:
    \\  --repo PATH        git repository holding the commit (only its objects are read:
    \\                     its working tree, hooks and configuration are never used)
    \\  --commit SHA       full 40-character commit id
    \\  --tier NAME        check set: push or premerge
    \\
    \\options:
    \\  --image DIR        guest image directory (default: <state>/image)
    \\  --state DIR        state directory (default: ~/.cache/orchengine-ci)
    \\  --cache NAME       cache lane (default: default)
    \\  --cold             start from an empty cache; the lane is replaced if the guest shuts down cleanly
    \\  --cpus N           guest CPUs (default: 4)
    \\  --cpu-set LIST     host CPUs QEMU is pinned to, such as 12-15 (default: first --cpus CPUs)
    \\  --memory MIB       guest memory (default: 6144)
    \\  --keep-going       run the remaining checks after a failure
    \\  --only a,b         run only these checks of the tier
    \\  --qemu PATH        QEMU binary (default: qemu-system-x86_64)
    \\  --qemu-sandbox S   QEMU -sandbox value (default: on,obsolete=deny,elevateprivileges=deny,
    \\                     spawn=deny,resourcecontrol=deny)
    \\  --keep-results N   keep the newest N result pairs in <state>/results (default: 200)
    \\  --min-free-gib N   refuse to start with less than N GiB free in the state
    \\                     directory, and stop a run (exit 75, "low disk space", cache
    \\                     not kept) when it falls below N/2 GiB while the guest runs;
    \\                     0 turns both checks off (default: 20)
    \\  --min-spare-memory-mib N
    \\                     refuse to start unless N MiB of memory stay available
    \\                     beside the guest's; 0 turns the check off (default: 3072)
    \\  -h, --help         print this help
    \\
    \\The image directory holds vmlinuz, initrd.img, root.ext4 and manifest.json
    \\(version, digest and tools_ref). Cache lanes live in <state>/lanes/<name>; they
    \\are never deleted automatically, and one is removed by deleting that directory.
    \\
    \\exit status: 0 all checks passed, 1 a check failed, 75 infrastructure failure
    \\(crash, hang, interrupt, bad image, image and commit pin different tools, a
    \\commit that was refused, protocol violation, busy lane, low disk space or memory), 2 usage.
    \\
;

pub const default_sandbox = "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny";

pub const Options = struct {
    repo: []const u8,
    commit: []const u8,
    tier: checks.Tier,
    image: ?[]const u8 = null,
    state: ?[]const u8 = null,
    cache: []const u8 = "default",
    cold: bool = false,
    cpus: u32 = 4,
    cpu_set: ?[]const u8 = null,
    memory_mib: u32 = 6144,
    keep_going: bool = false,
    /// Selected check names, in the order the tier lists them; null means all.
    only: ?[]const []const u8 = null,
    qemu: []const u8 = "qemu-system-x86_64",
    qemu_sandbox: []const u8 = default_sandbox,
    keep_results: u32 = state.default_keep_results,
    min_free_gib: u32 = state.default_min_free_gib,
    min_spare_memory_mib: u32 = state.default_min_spare_memory_mib,
};

pub const Parsed = union(enum) {
    help,
    run: Options,
    /// A usage error; the text is static or arena-owned.
    usage_error: []const u8,
};

/// A name that is safe to use as one path component.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '.' or name[0] == '-') return false;
    // `<name>.lock` is the lock file of lane `<name>`.
    if (mem.endsWith(u8, name, ".lock")) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return true;
}

pub fn validCommit(sha: []const u8) bool {
    if (sha.len != 40) return false;
    for (sha) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// `12-15`, `0,2,4-5`: digits, commas and dashes in a sensible shape.
pub fn validCpuSet(set: []const u8) bool {
    if (set.len == 0 or set.len > 64) return false;
    var it = mem.splitScalar(u8, set, ',');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        var bounds = mem.splitScalar(u8, part, '-');
        const lo_text = bounds.next().?;
        const lo = std.fmt.parseInt(u16, lo_text, 10) catch return false;
        if (bounds.next()) |hi_text| {
            const hi = std.fmt.parseInt(u16, hi_text, 10) catch return false;
            if (hi < lo or bounds.next() != null) return false;
        }
    }
    return true;
}

fn needValue(args: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 >= args.len) return null;
    i.* += 1;
    return args[i.*];
}

/// Parses everything after the `vm` word. `arena` owns the returned slices.
pub fn parse(arena: Allocator, args: []const []const u8) !Parsed {
    var repo: ?[]const u8 = null;
    var commit: ?[]const u8 = null;
    var tier: ?checks.Tier = null;
    var o: Options = .{ .repo = "", .commit = "", .tier = .push };
    var only_text: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (mem.eql(u8, a, "-h") or mem.eql(u8, a, "--help")) return .help;
        if (mem.eql(u8, a, "--cold")) {
            o.cold = true;
        } else if (mem.eql(u8, a, "--keep-going")) {
            o.keep_going = true;
        } else if (isValueFlag(a)) {
            const v = needValue(args, &i) orelse
                return .{ .usage_error = try arena.print("{s} needs a value", .{a}) };
            if (try applyValue(arena, &o, a, v, &repo, &commit, &tier, &only_text)) |msg| return .{ .usage_error = msg };
        } else {
            return .{ .usage_error = try arena.print("unknown argument '{s}'", .{a}) };
        }
    }

    o.repo = repo orelse return .{ .usage_error = "--repo is required" };
    o.commit = commit orelse return .{ .usage_error = "--commit is required" };
    o.tier = tier orelse return .{ .usage_error = "--tier is required" };
    if (o.cpu_set == null) {
        o.cpu_set = try arena.print("0-{d}", .{o.cpus - 1});
    }
    if (only_text) |text| {
        if (try resolveOnly(arena, o.tier, text, &o)) |msg| return .{ .usage_error = msg };
    }
    return .{ .run = o };
}

const value_flags = [_][]const u8{
    "--repo",         "--commit",       "--tier",                 "--image", "--state", "--cache",
    "--cpus",         "--cpu-set",      "--memory",               "--only",  "--qemu",  "--qemu-sandbox",
    "--keep-results", "--min-free-gib", "--min-spare-memory-mib",
};

fn isValueFlag(a: []const u8) bool {
    for (value_flags) |f| if (mem.eql(u8, a, f)) return true;
    return false;
}

fn bad(arena: Allocator, comptime fmt: []const u8, args: anytype) !?[]const u8 {
    return try arena.print(fmt, args);
}

fn applyValue(
    arena: Allocator,
    o: *Options,
    flag: []const u8,
    v: []const u8,
    repo: *?[]const u8,
    commit: *?[]const u8,
    tier: *?checks.Tier,
    only_text: *?[]const u8,
) !?[]const u8 {
    if (mem.eql(u8, flag, "--repo")) {
        if (v.len == 0 or mem.findScalar(u8, v, 0) != null) return try bad(arena, "--repo is not a path", .{});
        repo.* = v;
    } else if (mem.eql(u8, flag, "--commit")) {
        if (!validCommit(v)) return try bad(arena, "--commit must be 40 hex characters", .{});
        commit.* = try std.ascii.allocLowerString(arena, v);
    } else if (mem.eql(u8, flag, "--tier")) {
        tier.* = checks.Tier.parse(v) orelse return try bad(arena, "--tier must be push or premerge", .{});
    } else if (mem.eql(u8, flag, "--image")) {
        o.image = v;
    } else if (mem.eql(u8, flag, "--state")) {
        o.state = v;
    } else if (mem.eql(u8, flag, "--cache")) {
        if (!validName(v)) return try bad(arena, "--cache '{s}' is not a valid name (letters, digits, - _ ., not ending in .lock)", .{v});
        o.cache = v;
    } else if (mem.eql(u8, flag, "--cpus")) {
        o.cpus = std.fmt.parseInt(u32, v, 10) catch 0;
        if (o.cpus < 1 or o.cpus > 64) return try bad(arena, "--cpus must be 1 to 64", .{});
    } else if (mem.eql(u8, flag, "--cpu-set")) {
        if (!validCpuSet(v)) return try bad(arena, "--cpu-set '{s}' is not a CPU list such as 12-15", .{v});
        o.cpu_set = v;
    } else if (mem.eql(u8, flag, "--memory")) {
        o.memory_mib = std.fmt.parseInt(u32, v, 10) catch 0;
        if (o.memory_mib < 512 or o.memory_mib > 262144) return try bad(arena, "--memory must be 512 to 262144 MiB", .{});
    } else if (mem.eql(u8, flag, "--only")) {
        only_text.* = v;
    } else if (mem.eql(u8, flag, "--qemu")) {
        if (v.len == 0) return try bad(arena, "--qemu is empty", .{});
        o.qemu = v;
    } else if (mem.eql(u8, flag, "--keep-results")) {
        o.keep_results = std.fmt.parseInt(u32, v, 10) catch 0;
        if (o.keep_results < 1) return try bad(arena, "--keep-results must be at least 1", .{});
    } else if (mem.eql(u8, flag, "--min-free-gib")) {
        o.min_free_gib = std.fmt.parseInt(u32, v, 10) catch return try bad(arena, "--min-free-gib must be a number of GiB (0 turns the check off)", .{});
    } else if (mem.eql(u8, flag, "--min-spare-memory-mib")) {
        o.min_spare_memory_mib = std.fmt.parseInt(u32, v, 10) catch return try bad(arena, "--min-spare-memory-mib must be a number of MiB (0 turns the check off)", .{});
    } else if (mem.eql(u8, flag, "--qemu-sandbox")) {
        if (v.len == 0) return try bad(arena, "--qemu-sandbox is empty", .{});
        o.qemu_sandbox = v;
    }
    return null;
}

fn resolveOnly(arena: Allocator, tier: checks.Tier, text: []const u8, o: *Options) !?[]const u8 {
    const set = checks.forTier(tier);
    var wanted: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, text, ',');
    while (it.next()) |name| {
        var known = false;
        for (set) |c| known = known or mem.eql(u8, c.name, name);
        if (!known) return try bad(arena, "--only: '{s}' is not a check in the {t} tier", .{ name, tier });
        for (wanted.items) |w| if (mem.eql(u8, w, name)) return try bad(arena, "--only: '{s}' is listed twice", .{name});
        try wanted.append(arena, name);
    }
    // Keep the tier's order: later checks reuse the earlier ones' build output.
    var ordered: std.ArrayList([]const u8) = .empty;
    for (set) |c| {
        for (wanted.items) |w| if (mem.eql(u8, w, c.name)) try ordered.append(arena, c.name);
    }
    o.only = ordered.items;
    return null;
}

/// The checks to run for `o`, in order, allocated in `arena`.
pub fn selectChecks(arena: Allocator, o: Options) ![]const checks.Check {
    const set = checks.forTier(o.tier);
    const names = o.only orelse return set;
    var out: std.ArrayList(checks.Check) = .empty;
    for (names) |n| {
        for (set) |c| if (mem.eql(u8, c.name, n)) try out.append(arena, c);
    }
    return out.items;
}

// ---- tests -------------------------------------------------------------

const bad_sha: [40]u8 = @splat('g');
const long_name: [65]u8 = @splat('x');
const test_sha = "0123456789abcdef0123456789abcdef01234567";

test "defaults and every option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, &.{ "--repo", "/r", "--commit", test_sha, "--tier", "premerge" });
    const o = p.run;
    try std.testing.expectEqualStrings("/r", o.repo);
    try std.testing.expectEqual(checks.Tier.premerge, o.tier);
    try std.testing.expectEqual(@as(u32, 4), o.cpus);
    try std.testing.expectEqualStrings("0-3", o.cpu_set.?);
    try std.testing.expectEqual(@as(u32, 6144), o.memory_mib);
    try std.testing.expectEqualStrings("default", o.cache);
    try std.testing.expect(!o.cold and !o.keep_going and o.only == null);

    const q = try parse(a, &.{
        "--repo",               "/r",   "--commit",  test_sha, "--tier",   "push", "--cold",
        "--cpus",               "2",    "--cpu-set", "12-13",  "--memory", "2048", "--keep-going",
        "--cache",              "pr.1", "--state",   "/s",     "--image",  "/i",   "--only",
        "zig-test,orche-check",
    });
    try std.testing.expect(q.run.cold and q.run.keep_going);
    try std.testing.expectEqualStrings("12-13", q.run.cpu_set.?);
    try std.testing.expectEqual(@as(usize, 2), q.run.only.?.len);
    // Tier order wins over the order given.
    try std.testing.expectEqualStrings("orche-check", q.run.only.?[0]);
    const chosen = try selectChecks(a, q.run);
    try std.testing.expectEqual(@as(usize, 2), chosen.len);
    try std.testing.expectEqualStrings("zig-test", chosen[1].name);
}

fn expectUsageError(args: []const []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), args);
    switch (p) {
        .usage_error => |m| try std.testing.expect(mem.find(u8, m, needle) != null),
        else => return error.TestUnexpectedResult,
    }
}

test "invalid input is a usage error" {
    try expectUsageError(&.{}, "--repo is required");
    try expectUsageError(&.{ "--repo", "/r" }, "--commit is required");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha }, "--tier is required");
    try expectUsageError(&.{ "--repo", "/r", "--commit", "abc", "--tier", "push" }, "40 hex");
    try expectUsageError(&.{ "--repo", "/r", "--commit", &bad_sha, "--tier", "push" }, "40 hex");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "nightly" }, "push or premerge");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--cache", "../x" }, "valid name");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--cache", "a/b" }, "valid name");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--cpus", "0" }, "--cpus");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--cpu-set", "3-1" }, "--cpu-set");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--cpu-set", "1;rm" }, "--cpu-set");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--memory", "9" }, "--memory");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--only", "nope" }, "not a check");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--only", "zig-test,zig-test" }, "twice");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--only", "postgres-16" }, "not a check");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier", "push", "--bogus" }, "unknown argument");
    try expectUsageError(&.{ "--repo", "/r", "--commit", test_sha, "--tier" }, "needs a value");
}

test "help wins and names are validated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try parse(arena.allocator(), &.{"--help"})) == .help);
    try std.testing.expect(validName("pr-12.cache_1"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName(".hidden"));
    try std.testing.expect(!validName("a b"));
    try std.testing.expect(!validName("a.lock"));
    try std.testing.expect(validName("a.locked"));
    try std.testing.expect(!validName(&long_name));
    try std.testing.expect(validCpuSet("0,2,4-5"));
    try std.testing.expect(!validCpuSet("4-"));
    try std.testing.expect(!validCpuSet("1-2-3"));
}

test "uppercase commit ids are normalized" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const upper = "0123456789ABCDEF0123456789ABCDEF01234567";
    const p = try parse(arena.allocator(), &.{ "--repo", "/r", "--commit", upper, "--tier", "push" });
    try std.testing.expectEqualStrings(test_sha, p.run.commit);
}

test "result retention and the free-space threshold have defaults and bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_][]const u8{ "--repo", "/r", "--commit", test_sha, "--tier", "push" };
    const d = (try parse(a, &base)).run;
    try std.testing.expectEqual(@as(u32, 200), d.keep_results);
    try std.testing.expectEqual(@as(u32, 20), d.min_free_gib);
    const o = (try parse(a, &(base ++ [_][]const u8{ "--keep-results", "7", "--min-free-gib", "0" }))).run;
    try std.testing.expectEqual(@as(u32, 7), o.keep_results);
    try std.testing.expectEqual(@as(u32, 0), o.min_free_gib);
    try expectUsageError(&(base ++ [_][]const u8{ "--keep-results", "0" }), "--keep-results");
    try expectUsageError(&(base ++ [_][]const u8{ "--min-free-gib", "lots" }), "--min-free-gib");
    try std.testing.expectEqual(@as(u32, 3072), d.min_spare_memory_mib);
    try std.testing.expectEqual(@as(u32, 0), (try parse(a, &(base ++ [_][]const u8{ "--min-spare-memory-mib", "0" }))).run.min_spare_memory_mib);
    try expectUsageError(&(base ++ [_][]const u8{ "--min-spare-memory-mib", "-1" }), "--min-spare-memory-mib");
}

test "the help text names no archive tool and mentions every option" {
    try std.testing.expect(mem.find(u8, usage, "git archive") == null);
    try std.testing.expect(mem.find(u8, usage, " tar ") == null);
    for (value_flags) |f| try std.testing.expect(mem.find(u8, usage, f) != null);
    try std.testing.expect(mem.find(u8, usage, "tools_ref") != null);
    try std.testing.expect(mem.find(u8, usage, "low disk space") != null);
}
