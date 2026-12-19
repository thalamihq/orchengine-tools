//! Builds the `job` disk of `ci-run vm`: the commit's files, `job.json`, and,
//! for checks that read git state, a one-commit repository with no history.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const checks_mod = @import("ci_checks.zig");
const exec = @import("ci_vm_exec.zig");
const sys = @import("ci_vm_sys.zig");
const tree_mod = @import("ci_vm_tree.zig");

pub const Error = error{ BadCommit, SourceFailed, DiskFailed, RejectedTree, Interrupted } || Allocator.Error;

pub const Entry = tree_mod.Entry;

/// What one job may take from a commit. A commit is a few kilobytes that can
/// name a subtree many times over, so its size says nothing about what it
/// expands to; these bound the expansion before any blob is read.
pub const max_entries = 100_000;
pub const max_total_bytes: u64 = 1 << 30;
/// The longest `git ls-tree -r -l -z` line that is plausible, times the entries.
const max_listing_bytes: usize = max_entries * 256;

pub const Tree = struct {
    entries: []const Entry,
    total_bytes: u64,
    /// Directories the entries imply, for sizing the disk.
    dirs: u64 = 0,
};

/// Parses `git ls-tree -r -l -z` output into entries. It only reads the
/// format and the size limits; whether the tree may be staged is
/// `tree_mod.validate`'s decision.
pub fn parseLsTree(arena: Allocator, bytes: []const u8) !Tree {
    var entries: std.ArrayList(Entry) = .empty;
    var total: u64 = 0;
    var it = mem.splitScalar(u8, bytes, 0);
    while (it.next()) |record| {
        if (record.len == 0) continue;
        if (entries.items.len >= max_entries) return error.TooManyEntries;
        const tab = mem.findScalar(u8, record, '\t') orelse return error.SourceFailed;
        var fields = mem.tokenizeScalar(u8, record[0..tab], ' ');
        const mode = fields.next() orelse return error.SourceFailed;
        _ = fields.next() orelse return error.SourceFailed; // type; the mode decides
        const object = fields.next() orelse return error.SourceFailed;
        const size_text = fields.next() orelse return error.SourceFailed;
        const size = if (mem.eql(u8, size_text, "-")) 0 else std.fmt.parseInt(u64, size_text, 10) catch return error.SourceFailed;
        total = std.math.add(u64, total, size) catch return error.TooMuchContent;
        if (total > max_total_bytes) return error.TooMuchContent;
        try entries.append(arena, .{
            .path = record[tab + 1 ..],
            .mode = mode,
            .kind = tree_mod.Kind.fromMode(mode),
            .object = object,
            .size = size,
        });
    }
    return .{ .entries = entries.items, .total_bytes = total, .dirs = try countDirs(arena, entries.items) };
}

/// Distinct directories that the entries' paths pass through.
fn countDirs(arena: Allocator, entries: []const Entry) Allocator.Error!u64 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| {
        var i: usize = 0;
        while (mem.findScalarPos(u8, e.path, i, '/')) |slash| : (i = slash + 1) {
            try seen.put(arena, e.path[0..slash], {});
        }
        if (e.kind == .gitlink) try seen.put(arena, e.path, {});
    }
    return seen.count();
}

pub const Mtime = struct { sec: i64, nsec: i64 };

/// A file time that is a pure function of the content (its blob id), long in
/// the past. Zig's cache keys a file on path, size, inode and mtime, so a file
/// that is the same in two commits keeps its time and its cache entry, and a
/// changed file gets a new time and therefore a miss. Equal times do not prove
/// equal bytes: only 28 bits of the id become seconds, so two different files
/// share a time with probability near 2^-28; a stale hit would also need the
/// same path, size and inode, and the inode follows the order mke2fs adds
/// files in, which changes whenever a file is added or removed before it.
pub fn mtimeFor(object_hex: []const u8) Mtime {
    // 28 bits of the id as seconds: a span of eight years from 2000, all long
    // past. mke2fs keeps whole seconds, so the nanoseconds are only a bonus.
    const base: i64 = 946_684_800; // 2000-01-01
    const hi = std.fmt.parseInt(u32, object_hex[0..@min(7, object_hex.len)], 16) catch 0;
    const lo_text = if (object_hex.len >= 15) object_hex[7..15] else "0";
    const lo = std.fmt.parseInt(u32, lo_text, 16) catch 0;
    return .{ .sec = base + hi, .nsec = lo % 1_000_000_000 };
}

/// Image size for a tree of `total` bytes in `files` files and `dirs`
/// directories: every file and directory takes at least a block, git's copy
/// roughly doubles the content, and the rest is headroom.
pub fn diskSizeBytes(total: u64, files: usize, dirs: u64, with_git: bool) u64 {
    const mib: u64 = 1 << 20;
    var need = total + (@as(u64, files) + dirs) * 4096;
    if (with_git) need *= 2;
    need += need / 4 + 64 * mib;
    return (need + mib - 1) / mib * mib;
}

const JobCheck = struct {
    name: []const u8,
    command: []const u8,
    timeout_seconds: u32,
    cwd: []const u8,
};

pub fn jobJson(arena: Allocator, list: []const checks_mod.Check, stop_on_failure: bool) ![]u8 {
    const items = try arena.alloc(JobCheck, list.len);
    for (list, items) |c, *o| o.* = .{
        .name = c.name,
        .command = c.command,
        .timeout_seconds = c.timeout_seconds,
        .cwd = c.cwd,
    };
    return std.json.Stringify.valueAlloc(arena, .{
        .version = 1,
        .checks = items,
        .stop_on_failure = stop_on_failure,
    }, .{});
}

fn fromTool(err: exec.Error) Error {
    return switch (err) {
        error.Interrupted => error.Interrupted,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SourceFailed,
    };
}

/// The commit's file list, checked: within the size limits and acceptable to
/// `tree_mod.validate`. Nothing has been written when this returns. A commit
/// that is refused is described in `why` and as `error.RejectedTree`.
pub fn listTree(tool: exec.Tool, repo: []const u8, commit: []const u8, why: *?tree_mod.Rejection) Error!Tree {
    const arena = tool.arena;
    tool.run(&.{ "git", "-C", repo, "cat-file", "-e", try arena.print("{s}^{{commit}}", .{commit}) }, null) catch |err| {
        if (err == error.Interrupted) return error.Interrupted;
        std.log.err("commit {s} is not in {s}", .{ commit, repo });
        return error.BadCommit;
    };

    // Stopped while it writes, not after: a tree can list far more than it weighs.
    const listing = tool.capture(&.{ "git", "-C", repo, "ls-tree", "-r", "-l", "-z", commit }, max_listing_bytes) catch |err| switch (err) {
        error.TooMuchOutput => return refuse(why, "(tree)", std.fmt.comptimePrint("the list of the tree's files is longer than {d} bytes", .{max_listing_bytes})),
        else => return fromTool(err),
    };
    const tree = parseLsTree(arena, listing) catch |err| switch (err) {
        error.TooManyEntries => return refuse(why, "(tree)", "the tree has more than 100000 files"),
        error.TooMuchContent => return refuse(why, "(tree)", "the tree holds more than 1 GiB of file content"),
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.SourceFailed,
    };
    if (try tree_mod.validate(arena, tree.entries)) |r| {
        why.* = r;
        return error.RejectedTree;
    }
    return tree;
}

fn refuse(why: *?tree_mod.Rejection, path: []const u8, reason: []const u8) Error {
    why.* = .{ .path = path, .reason = reason };
    return error.RejectedTree;
}

pub fn findEntry(tree: Tree, path: []const u8) ?Entry {
    for (tree.entries) |e| if (mem.eql(u8, e.path, path)) return e;
    return null;
}

/// One blob's content, which may not exceed `limit` bytes.
pub fn readBlob(tool: exec.Tool, repo: []const u8, object: []const u8, limit: usize) Error![]const u8 {
    return tool.capture(&.{ "git", "-C", repo, "cat-file", "blob", object }, limit) catch |err| return fromTool(err);
}

pub const Request = struct {
    repo: []const u8,
    /// The job disk's content: `src/` and `job.json`, and nothing else.
    stage: []const u8,
    /// Working files that must not reach the disk.
    scratch: []const u8,
    checks: []const checks_mod.Check,
    stop_on_failure: bool,
};

/// Writes `tree` into `<stage>/src` and `job.json` into `<stage>`.
///
/// The commit is untrusted. Files are created through directory descriptors
/// that never follow a symlink, with symlinks created last, and git never runs
/// with configuration or attributes from the commit.
pub fn stageTree(tool: exec.Tool, req: Request, tree: Tree) Error!void {
    const arena = tool.arena;
    const cwd = std.Io.Dir.cwd();
    const src = try arena.print("{s}/src", .{req.stage});
    cwd.createDirPath(tool.io, src) catch return error.SourceFailed;
    cwd.createDirPath(tool.io, req.scratch) catch return error.SourceFailed;

    const root = sys.openRoot(src) catch return error.SourceFailed;
    defer sys.close(root);
    const links = try streamBlobs(tool, req, tree, root);
    cwd.deleteFile(tool.io, try arena.print("{s}/blobs.out", .{req.scratch})) catch |err| {
        std.log.warn("cannot remove the blob scratch file: {t}", .{err});
    };
    if (checks_mod.anyNeedsGit(req.checks)) try buildOneCommitRepo(tool, req, src, tree, links);
    for (tree.entries, links) |e, target| {
        if (e.kind != .symlink) continue;
        sys.symlinkBeneath(root, e.path, target) catch return error.SourceFailed;
    }
    for (tree.entries, 0..) |e, i| {
        if (e.kind == .gitlink) continue;
        if (i % 1024 == 0 and tool.interrupted()) return error.Interrupted;
        const m = mtimeFor(e.object);
        sys.setMtimeBeneath(root, e.path, m.sec, m.nsec) catch return error.SourceFailed;
    }

    const json = try jobJson(arena, req.checks, req.stop_on_failure);
    const job_path = try arena.print("{s}/job.json", .{req.stage});
    cwd.writeFile(tool.io, .{ .sub_path = job_path, .data = json }) catch return error.SourceFailed;
}

/// Writes every regular file and submodule placeholder below `root` from the
/// raw blobs, with no attribute, line-ending or filter processing, each checked
/// against its listed id and size. The blobs are read from a scratch file one
/// at a time, so memory use does not depend on the size of the tree. Returns
/// the symlink targets by entry (empty for the others).
fn streamBlobs(tool: exec.Tool, req: Request, tree: Tree, root: sys.Fd) Error![]const []const u8 {
    const arena = tool.arena;
    const cwd = std.Io.Dir.cwd();
    var ids: std.ArrayList(u8) = .empty;
    for (tree.entries) |e| {
        if (e.kind == .gitlink) continue;
        try ids.appendSlice(arena, e.object);
        try ids.append(arena, '\n');
    }
    const in_path = try arena.print("{s}/blobs.in", .{req.scratch});
    const out_path = try arena.print("{s}/blobs.out", .{req.scratch});
    cwd.writeFile(tool.io, .{ .sub_path = in_path, .data = ids.items }) catch return error.SourceFailed;
    // Header lines are short; the bodies are what the listing said they are.
    const out_limit = tree.total_bytes + @as(u64, tree.entries.len) * 128;
    tool.pipeFiles(&.{ "git", "-C", req.repo, "cat-file", "--batch" }, in_path, out_path, out_limit) catch |err| return fromTool(err);

    const file = cwd.openFile(tool.io, out_path, .{}) catch return error.SourceFailed;
    defer file.close(tool.io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(tool.io, &read_buf);
    const r = &reader.interface;
    var chunk: [64 * 1024]u8 = undefined;

    const links = try arena.alloc([]const u8, tree.entries.len);
    for (tree.entries, links, 0..) |e, *link, i| {
        link.* = "";
        if (i % 1024 == 0 and tool.interrupted()) return error.Interrupted;
        if (e.kind == .gitlink) {
            sys.makeDirBeneath(root, e.path) catch return error.SourceFailed;
            continue;
        }
        const header = (r.takeDelimiter('\n') catch return error.SourceFailed) orelse return error.SourceFailed;
        var fields = mem.tokenizeScalar(u8, header, ' ');
        const oid = fields.next() orelse return error.SourceFailed;
        const kind = fields.next() orelse return error.SourceFailed;
        const size_text = fields.next() orelse return error.SourceFailed;
        const size = std.fmt.parseInt(u64, size_text, 10) catch return error.SourceFailed;
        if (!mem.eql(u8, oid, e.object) or !mem.eql(u8, kind, "blob") or size != e.size) return error.SourceFailed;

        if (e.kind == .symlink) {
            const target = try arena.alloc(u8, size);
            r.readSliceAll(target) catch return error.SourceFailed;
            link.* = target;
        } else {
            const mode: u32 = if (e.kind == .executable) 0o755 else 0o644;
            const fd = sys.createFileBeneathFd(root, e.path, mode) catch return error.SourceFailed;
            defer sys.close(fd);
            var left = size;
            while (left > 0) {
                const n: usize = @intCast(@min(left, chunk.len));
                r.readSliceAll(chunk[0..n]) catch return error.SourceFailed;
                sys.writeAll(fd, chunk[0..n]) catch return error.SourceFailed;
                left -= n;
            }
        }
        const end = r.takeByte() catch return error.SourceFailed;
        if (end != '\n') return error.SourceFailed;
    }
    return links;
}

/// A repository in `<src>/.git` whose only commit is the staged tree, so
/// `git status` and `git ls-files` work in the guest without any real history.
///
/// Nothing from the commit is interpreted: the blobs are hashed raw
/// (`--no-filters`) with the commit's own object ids, the index is written from
/// the listing with `update-index --index-info`, and the tree and commit come
/// from `write-tree` and `commit-tree`. No `git add`, no checkout, no
/// attributes, and the repository's only configuration is what `git init`
/// writes from an empty template. The guest's `git status` hashes each file the
/// way git does for any checkout, so a tree is clean there exactly when it
/// would be clean after a normal clone.
fn buildOneCommitRepo(tool: exec.Tool, req: Request, src: []const u8, tree: Tree, links: []const []const u8) Error!void {
    const arena = tool.arena;
    const cwd = std.Io.Dir.cwd();
    const template = try arena.print("{s}/empty-template", .{req.scratch});
    const link_dir = try arena.print("{s}/link-targets", .{req.scratch});
    cwd.createDirPath(tool.io, template) catch return error.SourceFailed;
    cwd.createDirPath(tool.io, link_dir) catch return error.SourceFailed;
    const git_dir = try arena.print("{s}/.git", .{src});

    var env = tool.env.clone(arena) catch return error.OutOfMemory;
    try env.put("GIT_AUTHOR_NAME", "ci");
    try env.put("GIT_AUTHOR_EMAIL", "ci@localhost");
    try env.put("GIT_COMMITTER_NAME", "ci");
    try env.put("GIT_COMMITTER_EMAIL", "ci@localhost");
    try env.put("GIT_AUTHOR_DATE", "2021-01-01T00:00:00Z");
    try env.put("GIT_COMMITTER_DATE", "2021-01-01T00:00:00Z");
    const git_tool = tool.withEnv(&env);
    const git = [_][]const u8{ "git", try arena.print("--git-dir={s}", .{git_dir}), try arena.print("--work-tree={s}", .{src}) };

    git_tool.run(&.{ "git", "init", "-q", try arena.print("--template={s}", .{template}), "--initial-branch=main", src }, req.scratch) catch |err| return fromTool(err);

    // Objects: regular files by path, symlink targets from scratch files.
    var paths: std.ArrayList(u8) = .empty;
    var hashed: std.ArrayList(usize) = .empty;
    for (tree.entries, links, 0..) |en, target_text, i| {
        switch (en.kind) {
            .file, .executable => try paths.print(arena, "{s}/{s}\n", .{ src, en.path }),
            .symlink => {
                const target = try arena.print("{s}/{d}", .{ link_dir, i });
                cwd.writeFile(tool.io, .{ .sub_path = target, .data = target_text }) catch return error.SourceFailed;
                try paths.print(arena, "{s}\n", .{target});
            },
            .gitlink, .other => continue,
        }
        try hashed.append(arena, i);
    }
    const paths_file = try arena.print("{s}/hash.in", .{req.scratch});
    const oids_file = try arena.print("{s}/hash.out", .{req.scratch});
    cwd.writeFile(tool.io, .{ .sub_path = paths_file, .data = paths.items }) catch return error.SourceFailed;
    const oid_limit = tree.entries.len * 65 + 4096;
    git_tool.pipeFiles(&(git ++ [_][]const u8{ "hash-object", "-w", "--no-filters", "--stdin-paths" }), paths_file, oids_file, oid_limit) catch |err| return fromTool(err);
    const oids = cwd.readFileAlloc(tool.io, oids_file, arena, .limited(oid_limit)) catch return error.SourceFailed;
    var lines = mem.splitScalar(u8, oids, '\n');
    for (hashed.items) |i| {
        const got = lines.next() orelse return error.SourceFailed;
        if (!mem.eql(u8, got, tree.entries[i].object)) return error.SourceFailed;
    }

    var index: std.ArrayList(u8) = .empty;
    for (tree.entries) |en| try index.print(arena, "{s} {s}\t{s}\x00", .{ en.mode, en.object, en.path });
    const index_file = try arena.print("{s}/index.in", .{req.scratch});
    cwd.writeFile(tool.io, .{ .sub_path = index_file, .data = index.items }) catch return error.SourceFailed;
    const no_out = try arena.print("{s}/index.out", .{req.scratch});
    git_tool.pipeFiles(&(git ++ [_][]const u8{ "update-index", "--add", "-z", "--index-info" }), index_file, no_out, 1 << 20) catch |err| return fromTool(err);
    const tree_out = git_tool.capture(&(git ++ [_][]const u8{"write-tree"}), 256) catch |err| return fromTool(err);
    const tree_id = mem.trim(u8, tree_out, " \n");
    const commit_out = git_tool.capture(&(git ++ [_][]const u8{ "commit-tree", tree_id, "-m", "ci snapshot" }), 256) catch |err| return fromTool(err);
    const commit_id = mem.trim(u8, commit_out, " \n");
    git_tool.run(&(git ++ [_][]const u8{ "update-ref", "refs/heads/main", commit_id }), req.scratch) catch |err| return fromTool(err);
}

/// Packs `dir` into an ext4 image at `out` with `mke2fs -d`, as an ordinary user.
pub fn buildExt4(tool: exec.Tool, dir: []const u8, out: []const u8, size_bytes: u64, label: []const u8) Error!void {
    const file = std.Io.Dir.cwd().createFile(tool.io, out, .{}) catch return error.DiskFailed;
    defer file.close(tool.io);
    file.setLength(tool.io, size_bytes) catch return error.DiskFailed;

    const uid = std.os.linux.getuid();
    const gid = std.os.linux.getgid();
    const owner = try tool.arena.print("root_owner={d}:{d}", .{ uid, gid });
    tool.run(&.{
        "mke2fs", "-q",           "-F", "-t",  "ext4", "-m",  "0",  "-i", "4096",
        "-O",     "^has_journal", "-L", label, "-E",   owner, "-d", dir,  out,
    }, null) catch |err| return switch (err) {
        error.Interrupted => error.Interrupted,
        error.OutOfMemory => error.OutOfMemory,
        else => error.DiskFailed,
    };
}

// ---- tests -------------------------------------------------------------

test "ls-tree output is parsed, submodules and bad records handled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = "100644 blob aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa      12\tsrc/a b.zig\x00" ++
        "100755 blob bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb       3\tbuild.sh\x00" ++
        "160000 commit cccccccccccccccccccccccccccccccccccccccc       -\tvendor/sub\x00";
    const tree = try parseLsTree(arena.allocator(), out);
    try std.testing.expectEqual(@as(usize, 3), tree.entries.len);
    try std.testing.expectEqualStrings("src/a b.zig", tree.entries[0].path);
    try std.testing.expectEqual(tree_mod.Kind.executable, tree.entries[1].kind);
    try std.testing.expectEqual(tree_mod.Kind.gitlink, tree.entries[2].kind);
    try std.testing.expectEqual(@as(u64, 15), tree.total_bytes);
    try std.testing.expectError(error.SourceFailed, parseLsTree(arena.allocator(), "garbage\x00"));
}

test "equal times mean equal blobs, different blobs differ" {
    const a = mtimeFor("0123456789abcdef0123456789abcdef01234567");
    const b = mtimeFor("0123456789abcdef0123456789abcdef01234567");
    const c = mtimeFor("0123459999abcdef0123456789abcdef01234567");
    try std.testing.expectEqual(a, b);
    try std.testing.expect(a.sec != c.sec or a.nsec != c.nsec);
    // Always well in the past and within a valid nanosecond range.
    try std.testing.expect(a.sec >= 946_684_800 and a.sec < 1_300_000_000);
    try std.testing.expect(a.nsec >= 0 and a.nsec < 1_000_000_000);
    const worst = mtimeFor("ffffffffffffffffffffffffffffffffffffffff");
    try std.testing.expect(worst.sec < 1_300_000_000);
}

test "disk size grows with content and with git" {
    const small = diskSizeBytes(1 << 20, 100, 0, false);
    try std.testing.expect(small >= 64 << 20);
    try std.testing.expectEqual(@as(u64, 0), small % (1 << 20));
    try std.testing.expect(diskSizeBytes(1 << 30, 100, 0, false) > small);
    try std.testing.expect(diskSizeBytes(1 << 28, 100, 0, true) > diskSizeBytes(1 << 28, 100, 0, false));
}

test "job.json carries the contract fields and no host-only ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = [_]checks_mod.Check{
        .{ .name = "a", .command = "echo \"hi\"", .timeout_seconds = 5, .needs_git = true },
        .{ .name = "b", .command = "true", .timeout_seconds = 6, .cwd = "frontend" },
    };
    const json = try jobJson(arena.allocator(), &list, true);
    try std.testing.expectEqualStrings(
        \\{"version":1,"checks":[{"name":"a","command":"echo \"hi\"","timeout_seconds":5,"cwd":"."},{"name":"b","command":"true","timeout_seconds":6,"cwd":"frontend"}],"stop_on_failure":true}
    , json);
}

fn haveTool(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) bool {
    const flag = if (mem.eql(u8, name, "mke2fs")) "-V" else "--version";
    const result = std.process.run(arena, io, .{ .argv = &.{ name, flag }, .environ_map = env }) catch return false;
    if (!result.term.success()) return false;
    return true;
}

test "a committed tree becomes an ext4 disk with job.json, without uncommitted files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env = try toolEnvironForTest(a);
    const tool = exec.Tool{ .io = io, .arena = a, .env = &env };
    if (!haveTool(a, io, &env, "git")) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const repo = try a.print("{s}/repo", .{base});
    try tmp.dir.createDirPath(io, "repo/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "committed\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/b.txt", .data = "nested\n" });
    const git = [_][]const u8{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false" };
    try tool.run(&(git ++ [_][]const u8{"init"}), null);
    try tool.run(&(git ++ [_][]const u8{ "add", "-A" }), null);
    try tool.run(&(git ++ [_][]const u8{ "commit", "-q", "-m", "one" }), null);
    const head = mem.trim(u8, try tool.capture(&(git ++ [_][]const u8{ "rev-parse", "HEAD" }), 1024), "\n");
    // Neither an uncommitted edit nor an untracked file may reach the guest.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "EDITED\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/secret.env", .data = "KEY=1\n" });

    const list = [_]checks_mod.Check{.{ .name = "g", .command = "true", .timeout_seconds = 1, .needs_git = true }};
    const stage = try a.print("{s}/stage", .{base});
    var why: ?tree_mod.Rejection = null;
    const tree = try stageForTest(tool, repo, head, base, &list, &why);
    try std.testing.expectEqual(@as(usize, 2), tree.entries.len);

    const staged = try tmp.dir.readFileAlloc(io, "stage/src/a.txt", a, .limited(1024));
    try std.testing.expectEqualStrings("committed\n", staged);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "stage/src/secret.env", .{}));
    _ = try tmp.dir.statFile(io, "stage/job.json", .{});
    // The one-commit repository carries no history of the real one.
    const count = mem.trim(u8, try tool.capture(&.{ "git", "-C", try a.print("{s}/src", .{stage}), "rev-list", "--count", "HEAD" }, 64), "\n");
    try std.testing.expectEqualStrings("1", count);
    const st = try tmp.dir.statFile(io, "stage/src/a.txt", .{});
    const want = mtimeFor(tree.entries[0].object);
    try std.testing.expectEqual(want.sec, @divFloor(st.mtime.toNanoseconds(), std.time.ns_per_s));

    if (!haveTool(a, io, &env, "mke2fs")) return;
    const disk = try a.print("{s}/job.ext4", .{base});
    try buildExt4(tool, stage, disk, diskSizeBytes(tree.total_bytes, 2, tree.dirs, true), "job");
    var magic: [2]u8 = undefined;
    const f = try tmp.dir.openFile(io, "job.ext4", .{});
    defer f.close(io);
    _ = try f.readPositionalAll(io, &magic, 1080);
    try std.testing.expectEqualSlices(u8, &.{ 0x53, 0xEF }, &magic);
}

fn toolEnvironForTest(arena: Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_SYSTEM", "/dev/null");
    return env;
}

test "attributes and local git config cannot change the staged content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env = try toolEnvironForTest(a);
    const tool = exec.Tool{ .io = io, .arena = a, .env = &env };
    if (!haveTool(a, io, &env, "git")) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const repo = try a.print("{s}/repo", .{base});
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitattributes", .data = "ignored.txt export-ignore\nsubst.txt export-subst\nfiltered.txt filter=evil\ncrlf.txt text eol=crlf\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/ignored.txt", .data = "must still be staged\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/subst.txt", .data = "$Format:%H$\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/filtered.txt", .data = "plain\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/crlf.txt", .data = "line\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/run.sh", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    const git = [_][]const u8{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false" };
    try tool.run(&(git ++ [_][]const u8{"init"}), null);
    try tool.run(&(git ++ [_][]const u8{ "add", "-A" }), null);
    try tool.run(&(git ++ [_][]const u8{ "commit", "-q", "-m", "one" }), null);
    // Local configuration that would rewrite content on checkout or archive.
    try tool.run(&(git ++ [_][]const u8{ "config", "core.autocrlf", "true" }), null);
    try tool.run(&(git ++ [_][]const u8{ "config", "filter.evil.smudge", "echo SMUDGED" }), null);
    const head = mem.trim(u8, try tool.capture(&(git ++ [_][]const u8{ "rev-parse", "HEAD" }), 1024), "\n");

    const list = [_]checks_mod.Check{.{ .name = "g", .command = "true", .timeout_seconds = 1, .needs_git = true }};
    var why: ?tree_mod.Rejection = null;
    _ = try stageForTest(tool, repo, head, base, &list, &why);

    const expect = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "stage/src/ignored.txt", .data = "must still be staged\n" },
        .{ .path = "stage/src/subst.txt", .data = "$Format:%H$\n" },
        .{ .path = "stage/src/filtered.txt", .data = "plain\n" },
        .{ .path = "stage/src/crlf.txt", .data = "line\n" },
    };
    for (expect) |e| {
        const got = try tmp.dir.readFileAlloc(io, e.path, a, .limited(1024));
        try std.testing.expectEqualStrings(e.data, got);
    }
    const st = try tmp.dir.statFile(io, "stage/src/run.sh", .{});
    try std.testing.expect(st.permissions.toMode() & 0o100 != 0);

    // The guest's `git status` must be clean for a tree with text and eol
    // attributes, exactly as it is after a normal checkout.
    const src = try a.print("{s}/stage/src", .{base});
    const status = try tool.capture(&.{ "git", "-C", src, "status", "--porcelain" }, 4096);
    try std.testing.expectEqualStrings("", status);
}

// ---- crafted trees: hostile commits ----------------------------------------

const TreeEntry = struct { mode: []const u8, name: []const u8, oid: []const u8 };

/// A scratch repository for building trees git itself would not write.
const Crafted = struct {
    tool: exec.Tool,
    repo: []const u8,
    scratch: []const u8,

    fn blob(self: Crafted, bytes: []const u8) ![]const u8 {
        const path = try self.tool.arena.print("{s}/blob.bin", .{self.scratch});
        try std.Io.Dir.cwd().writeFile(self.tool.io, .{ .sub_path = path, .data = bytes });
        const out = try self.tool.capture(&.{ "git", "-C", self.repo, "hash-object", "-w", "-t", "blob", path }, 256);
        return mem.trim(u8, out, "\n");
    }

    fn tree(self: Crafted, entries: []const TreeEntry) ![]const u8 {
        const arena = self.tool.arena;
        var raw: std.ArrayList(u8) = .empty;
        for (entries) |e| {
            try raw.print(arena, "{s} {s}\x00", .{ e.mode, e.name });
            var bytes: [20]u8 = undefined;
            _ = try std.fmt.hexToBytes(&bytes, e.oid);
            try raw.appendSlice(arena, &bytes);
        }
        const path = try arena.print("{s}/tree.bin", .{self.scratch});
        try std.Io.Dir.cwd().writeFile(self.tool.io, .{ .sub_path = path, .data = raw.items });
        const out = try self.tool.capture(&.{ "git", "-C", self.repo, "hash-object", "-t", "tree", "--literally", "-w", path }, 256);
        return mem.trim(u8, out, "\n");
    }

    fn commit(self: Crafted, tree_id: []const u8) ![]const u8 {
        const out = try self.tool.capture(&.{
            "git",            "-C",          self.repo,
            "-c",             "user.name=t", "-c",
            "user.email=t@t", "commit-tree", tree_id,
            "-m",             "crafted",
        }, 256);
        return mem.trim(u8, out, "\n");
    }
};

/// Lists and stages `commit` below `<base>/stage`, scratch files in `<base>/scratch-job`.
fn stageForTest(
    tool: exec.Tool,
    repo: []const u8,
    commit: []const u8,
    base: []const u8,
    list: []const checks_mod.Check,
    why: *?tree_mod.Rejection,
) Error!Tree {
    const tree = try listTree(tool, repo, commit, why);
    try stageTree(tool, .{
        .repo = repo,
        .stage = try tool.arena.print("{s}/stage", .{base}),
        .scratch = try tool.arena.print("{s}/scratch-job", .{base}),
        .checks = list,
        .stop_on_failure = true,
    }, tree);
    return tree;
}

const Attack = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    base: []const u8,
    crafted: Crafted,
    env: std.process.Environ.Map,

    fn init(self: *Attack) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        const a = self.arena.allocator();
        const io = std.testing.io;
        self.env = try toolEnvironForTest(a);
        if (!haveTool(a, io, &self.env, "git")) return error.SkipZigTest;
        self.base = try self.tmp.dir.realPathFileAlloc(io, ".", a);
        try self.tmp.dir.createDirPath(io, "repo");
        try self.tmp.dir.createDirPath(io, "scratch");
        try self.tmp.dir.createDirPath(io, "outside");
        const repo = try a.print("{s}/repo", .{self.base});
        try self.tool().run(&.{ "git", "init", "-q", repo }, null);
        self.crafted = .{ .tool = self.tool(), .repo = repo, .scratch = try a.print("{s}/scratch", .{self.base}) };
    }

    fn tool(self: *Attack) exec.Tool {
        return .{ .io = std.testing.io, .arena = self.arena.allocator(), .env = &self.env };
    }

    fn deinit(self: *Attack) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// Stages `commit_id` and returns how that ended; `why` says what was refused.
    fn stage(self: *Attack, commit_id: []const u8, why: *?tree_mod.Rejection) Error!Tree {
        const list = [_]checks_mod.Check{.{ .name = "g", .command = "true", .timeout_seconds = 1, .needs_git = true }};
        return stageForTest(self.tool(), self.crafted.repo, commit_id, self.base, &list, why);
    }

    fn outsideIsEmpty(self: *Attack) !bool {
        var dir = try self.tmp.dir.openDir(std.testing.io, "outside", .{ .iterate = true });
        defer dir.close(std.testing.io);
        var it = dir.iterate();
        return (try it.next(std.testing.io)) == null;
    }
};

test "a commit that plants .git/config with a clean filter never runs a command on the host" {
    var at: Attack = undefined;
    try at.init();
    defer at.deinit();
    const c = at.crafted;
    const a = at.arena.allocator();
    const marker = try a.print("{s}/outside/command-ran", .{at.base});
    const config = try c.blob(try a.print("[filter \"x\"]\n\tclean = touch {s}\n", .{marker}));
    const git_dir = try c.tree(&.{.{ .mode = "100644", .name = "config", .oid = config }});
    const attrs = try c.blob("*.txt filter=x\n");
    const text = try c.blob("hello\n");
    const root = try c.tree(&.{
        .{ .mode = "40000", .name = ".git", .oid = git_dir },
        .{ .mode = "100644", .name = ".gitattributes", .oid = attrs },
        .{ .mode = "100644", .name = "f.txt", .oid = text },
    });
    var why: ?tree_mod.Rejection = null;
    try std.testing.expectError(error.RejectedTree, at.stage(try c.commit(root), &why));
    try std.testing.expect(mem.find(u8, why.?.reason, "git directory") != null);
    try std.testing.expectEqualStrings(".git/config", why.?.path);
    try std.testing.expect(try at.outsideIsEmpty());
    try std.testing.expectError(error.FileNotFound, at.tmp.dir.statFile(std.testing.io, "stage/src/.git/config", .{}));
}

test "a symlink and a directory with one name cannot write outside the stage, at one and two levels" {
    var at: Attack = undefined;
    try at.init();
    defer at.deinit();
    const c = at.crafted;
    const a = at.arena.allocator();
    const outside = try a.print("{s}/outside", .{at.base});
    const link = try c.blob(outside);
    const planted = try c.blob("planted\n");

    const one = try c.tree(&.{.{ .mode = "100644", .name = "planted.txt", .oid = planted }});
    const inner = try c.tree(&.{.{ .mode = "100644", .name = "planted.txt", .oid = planted }});
    const two = try c.tree(&.{.{ .mode = "40000", .name = "b", .oid = inner }});

    for ([_][]const u8{ one, two }) |dir_tree| {
        const root = try c.tree(&.{
            .{ .mode = "120000", .name = "a", .oid = link },
            .{ .mode = "40000", .name = "a", .oid = dir_tree },
        });
        var why: ?tree_mod.Rejection = null;
        try std.testing.expectError(error.RejectedTree, at.stage(try c.commit(root), &why));
        try std.testing.expect(why != null);
        try std.testing.expect(try at.outsideIsEmpty());
        try at.tmp.dir.deleteTree(std.testing.io, "stage");
    }
}

test "a symlink stays a symlink: nothing is written through it, mke2fs and deleteTree leave its target alone" {
    var at: Attack = undefined;
    try at.init();
    defer at.deinit();
    const c = at.crafted;
    const a = at.arena.allocator();
    const io = std.testing.io;
    try at.tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "host secret\n" });
    const outside = try a.print("{s}/outside", .{at.base});
    const link = try c.blob(outside);
    const body = try c.blob("body\n");
    const root = try c.tree(&.{
        .{ .mode = "100644", .name = "file.txt", .oid = body },
        .{ .mode = "120000", .name = "link", .oid = link },
    });
    var why: ?tree_mod.Rejection = null;
    const tree = try at.stage(try c.commit(root), &why);
    try std.testing.expectEqual(@as(usize, 2), tree.entries.len);

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try at.tmp.dir.readLink(io, "stage/src/link", &buf);
    try std.testing.expectEqualStrings(outside, buf[0..n]);
    const secret = try at.tmp.dir.statFile(io, "outside/secret.txt", .{});
    try std.testing.expect(@divFloor(secret.mtime.toNanoseconds(), std.time.ns_per_s) > 1_700_000_000);

    if (haveTool(a, io, &at.env, "mke2fs") and haveTool(a, io, &at.env, "debugfs")) {
        const disk = try a.print("{s}/job.ext4", .{at.base});
        try buildExt4(at.tool(), try a.print("{s}/stage", .{at.base}), disk, diskSizeBytes(tree.total_bytes, 2, tree.dirs, true), "job");
        const r = try std.process.run(a, io, .{ .argv = &.{ "debugfs", "-R", "cat /src/link/secret.txt", disk }, .environ_map = &at.env });
        try std.testing.expect(mem.find(u8, r.stdout, "host secret") == null);
        const st = try std.process.run(a, io, .{ .argv = &.{ "debugfs", "-R", "stat /src/link", disk }, .environ_map = &at.env });
        try std.testing.expect(mem.find(u8, st.stdout, "symlink") != null);
    }

    try at.tmp.dir.deleteTree(io, "stage");
    _ = try at.tmp.dir.statFile(io, "outside/secret.txt", .{});
}

fn lsRecord(arena: Allocator, mode: []const u8, size: u64, path: []const u8) ![]const u8 {
    return arena.print("{s} blob aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa {d:>7}\t{s}\x00", .{ mode, size, path });
}

test "a listing with too many entries or too much content is refused before anything is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var many: std.ArrayList(u8) = .empty;
    for (0..max_entries + 1) |i| try many.appendSlice(a, try lsRecord(a, "100644", 1, try a.print("f{d}", .{i})));
    try std.testing.expectError(error.TooManyEntries, parseLsTree(a, many.items));
    // Exactly the limit is fine.
    const fit = many.items[0 .. many.items.len - (try lsRecord(a, "100644", 1, try a.print("f{d}", .{max_entries}))).len];
    try std.testing.expectEqual(@as(usize, max_entries), (try parseLsTree(a, fit)).entries.len);

    const half = max_total_bytes / 2 + 1;
    const two = try mem.concat(a, u8, &.{ try lsRecord(a, "100644", half, "a"), try lsRecord(a, "100644", half, "b") });
    try std.testing.expectError(error.TooMuchContent, parseLsTree(a, two));
    // Sizes that would wrap a u64 are caught by checked arithmetic, not by luck.
    const wrap = try mem.concat(a, u8, &.{ try lsRecord(a, "100644", std.math.maxInt(u64), "a"), try lsRecord(a, "100644", 2, "b") });
    try std.testing.expectError(error.TooMuchContent, parseLsTree(a, wrap));
    const one = try lsRecord(a, "100644", max_total_bytes, "a");
    try std.testing.expectEqual(max_total_bytes, (try parseLsTree(a, one)).total_bytes);
}

test "directories are counted for the disk size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try mem.concat(a, u8, &.{
        try lsRecord(a, "100644", 1, "a/b/c.txt"),
        try lsRecord(a, "100644", 1, "a/b/d.txt"),
        try lsRecord(a, "100644", 1, "a/e.txt"),
        try lsRecord(a, "100644", 1, "f.txt"),
        try lsRecord(a, "160000", 0, "vendor/sub"),
    });
    const tree = try parseLsTree(a, text);
    try std.testing.expectEqual(@as(u64, 4), tree.dirs); // a, a/b, vendor, vendor/sub
    try std.testing.expect(diskSizeBytes(0, 1, 1_000_000, false) > diskSizeBytes(0, 1, 0, false) + (3 << 30));
}

/// A tree that names one subtree `width` times at each of `depth` levels, so
/// that a few hundred bytes of objects expand to width^depth files.
fn bomb(at: *Attack, width: usize, depth: usize) ![]const u8 {
    const c = at.crafted;
    const a = at.arena.allocator();
    var node = try c.tree(&.{.{ .mode = "100644", .name = "f", .oid = try c.blob("x") }});
    for (0..depth) |_| {
        const entries = try a.alloc(TreeEntry, width);
        for (entries, 0..) |*e, i| e.* = .{ .mode = "40000", .name = try a.print("d{d:0>2}", .{i}), .oid = node };
        node = try c.tree(entries);
    }
    return c.commit(node);
}

test "a small commit that expands to too many files is refused and nothing is staged" {
    var at: Attack = undefined;
    try at.init();
    defer at.deinit();
    // 11^5 = 161051 files: past the entry limit but within the listing limit.
    var why: ?tree_mod.Rejection = null;
    try std.testing.expectError(error.RejectedTree, at.stage(try bomb(&at, 11, 5), &why));
    try std.testing.expect(mem.find(u8, why.?.reason, "more than 100000") != null);
    try std.testing.expectError(error.FileNotFound, at.tmp.dir.statFile(std.testing.io, "stage/src/d00", .{}));
}

test "a commit whose listing is enormous is stopped while git writes it" {
    var at: Attack = undefined;
    try at.init();
    defer at.deinit();
    // 12^7 is about 36 million files; collecting that listing first would take
    // gigabytes. The refusal has to come from the cap on the output.
    var why: ?tree_mod.Rejection = null;
    try std.testing.expectError(error.RejectedTree, at.stage(try bomb(&at, 12, 7), &why));
    try std.testing.expectEqualStrings("(tree)", why.?.path);
    // It is the size of the list that was exceeded, not a count of files.
    try std.testing.expect(mem.find(u8, why.?.reason, "list of the tree's files is longer than 25600000 bytes") != null);
    try std.testing.expect(mem.find(u8, why.?.reason, "more than 100000 files") == null);
}

test "the job disk holds only job.json and src, never the scratch files" {
    var at: Attack = undefined;
    try at.init();
    defer at.deinit();
    const c = at.crafted;
    const a = at.arena.allocator();
    const io = std.testing.io;
    const target = try c.blob("a.txt");
    const body = try c.blob("body\n");
    const root = try c.tree(&.{
        .{ .mode = "100644", .name = "a.txt", .oid = body },
        .{ .mode = "120000", .name = "l", .oid = target },
    });
    var why: ?tree_mod.Rejection = null;
    const tree = try at.stage(try c.commit(root), &why);

    var names: std.ArrayList([]const u8) = .empty;
    var dir = try at.tmp.dir.openDir(io, "stage", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(a, try a.dupe(u8, entry.name));
    mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return mem.lessThan(u8, x, y);
        }
    }.lt);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("job.json", names.items[0]);
    try std.testing.expectEqualStrings("src", names.items[1]);
    // The scratch files are where they were meant to be, outside the stage.
    _ = try at.tmp.dir.statFile(io, "scratch-job/hash.in", .{});

    if (!haveTool(a, io, &at.env, "mke2fs") or !haveTool(a, io, &at.env, "debugfs")) return;
    const disk = try a.print("{s}/job.ext4", .{at.base});
    try buildExt4(at.tool(), try a.print("{s}/stage", .{at.base}), disk, diskSizeBytes(tree.total_bytes, 2, tree.dirs, true), "job");
    const listing = try at.tool().capture(&.{ "debugfs", "-R", "ls -p /", disk }, 4096);
    var found: usize = 0;
    var lines = mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |l| {
        var f = mem.splitScalar(u8, l, '/');
        _ = f.next(); // before the leading slash
        _ = f.next(); // inode
        _ = f.next(); // mode
        _ = f.next(); // uid
        _ = f.next(); // gid
        const name = f.next() orelse continue;
        if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..") or mem.eql(u8, name, "lost+found")) continue;
        try std.testing.expect(mem.eql(u8, name, "job.json") or mem.eql(u8, name, "src"));
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), found);
}
