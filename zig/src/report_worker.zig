//! Report worker: makes the dependency report of every open pull request of
//! thalamihq/orchengine, uploads it, and links it from the `Dependency report`
//! commit status. `pr-worker` reads that status for its cards.
//!
//! Each cycle lists the open pull requests and handles each head commit that
//! has no status yet: a new pull request, or a new push. A commit whose report
//! was refused gets a status too, without a link, so it is not tried again. The
//! state is always `success`: the report is informational and must not fail a
//! pull request. Any other failure sets no status and is retried later.
//!
//! The pull request is data. Nothing from it is built or run: `zigdepends` reads
//! its files inside a bubblewrap sandbox that has no network, no environment
//! and no files but the two checkouts, so a symlink or an import that points
//! out of the checkout finds nothing. The checkouts have no symlinks either.
//!
//! Configuration comes from the environment:
//!   GITHUB_TOKEN             this repository only: Contents and Pull requests
//!                            read, Commit statuses read and write
//!   REPORT_STORE_URL         S3 endpoint and bucket, https://HOST/BUCKET
//!   REPORT_STORE_KEY_ID, REPORT_STORE_KEY_SECRET
//! Flags: --zigdepends FILE --work-dir DIR (both required) --interval SECONDS
//!   --once --pr NUMBER (only this one)
//!   --dry-run (one cycle that uploads nothing, sets no status and leaves the
//!   last report in the work directory; needs only GITHUB_TOKEN)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const preview = @import("worker_preview.zig");

const api_url = "https://api.github.com/repos/thalamihq/orchengine";
const default_remote = "https://github.com/thalamihq/orchengine.git";
const report_bytes_max = 8 * 1024 * 1024;
const tool_timeout_s = 15 * 60;
const git_timeout_s = 10 * 60;
const retry_delay_s = 5 * 60;

const Config = struct {
    zigdepends: []const u8 = "",
    work_dir: []const u8 = "",
    store_url: []const u8 = "",
    remote: []const u8 = default_remote,
    interval_s: u32 = 30,
    once: bool = false,
    dry_run: bool = false,
    only_pr: i64 = 0,
};

const Pull = struct {
    number: i64,
    head_sha: []const u8,
    base_ref: []const u8,
};

/// What the worker knows about a commit. Lost on a restart, which costs one
/// status request per open pull request.
const Memory = union(enum) {
    /// The commit has its status.
    done,
    /// The last try failed; not before this time.
    retry_at_s: i64,
};

const Worker = struct {
    config: Config,
    io: std.Io,
    /// The worker's own environment. curl reads the secrets from it by name, so
    /// they are never in an argument list.
    env: *const std.process.Environ.Map,
    /// `env` with the git settings of `gitEnvironment`.
    git_env: *const std.process.Environ.Map,
    memory: std.StringHashMap(Memory),
};

pub fn main(init: std.process.Init) !void {
    const config = try parseConfig(init);
    try std.Io.Dir.cwd().createDirPath(init.io, config.work_dir);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();

    // Two workers would share the checkouts.
    const lock_path = try std.Io.Dir.path.join(arena.allocator(), &.{ config.work_dir, "lock" });
    var lock = try std.Io.Dir.cwd().createFile(init.io, lock_path, .{ .truncate = false });
    defer lock.close(init.io);
    if (!try lock.tryLock(init.io, .exclusive)) return error.WorkDirAlreadyInUse;
    defer lock.unlock(init.io);

    var git_env = try gitEnvironment(arena.allocator(), init.environ_map, init.environ_map.get("GITHUB_TOKEN").?);
    defer git_env.deinit();
    var worker: Worker = .{
        .config = config,
        .io = init.io,
        .env = init.environ_map,
        .git_env = &git_env,
        .memory = .init(arena.allocator()),
    };
    try checkSandbox(&worker, arena.allocator());

    while (true) {
        const complete = runCycle(&worker, init.gpa);
        if (config.once) return if (complete) {} else error.IncompleteCycle;
        try std.Io.sleep(init.io, .fromMilliseconds(@as(i64, config.interval_s) * 1000), .awake);
    }
}

fn parseConfig(init: std.process.Init) !Config {
    const arena = init.arena.allocator();
    var config: Config = .{};
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    _ = args.next();
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--once")) {
            config.once = true;
        } else if (mem.eql(u8, arg, "--dry-run")) {
            config.dry_run = true;
            config.once = true;
        } else if (mem.eql(u8, arg, "--zigdepends")) {
            config.zigdepends = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--work-dir")) {
            config.work_dir = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--interval")) {
            config.interval_s = try std.fmt.parseInt(u32, args.next() orelse return error.MissingFlagValue, 10);
        } else if (mem.eql(u8, arg, "--pr")) {
            config.only_pr = try std.fmt.parseInt(i64, args.next() orelse return error.MissingFlagValue, 10);
        } else {
            return error.UnknownArgument;
        }
    }
    // The sandbox binds these, and git runs in another directory.
    if (!std.Io.Dir.path.isAbsolute(config.zigdepends)) return error.ZigdependsMustBeAbsolutePath;
    if (!std.Io.Dir.path.isAbsolute(config.work_dir)) return error.WorkDirMustBeAbsolutePath;
    try requireEnv(init.environ_map, "GITHUB_TOKEN");
    if (!config.dry_run) {
        try requireEnv(init.environ_map, "REPORT_STORE_URL");
        try requireEnv(init.environ_map, "REPORT_STORE_KEY_ID");
        try requireEnv(init.environ_map, "REPORT_STORE_KEY_SECRET");
        config.store_url = mem.trimEnd(u8, init.environ_map.get("REPORT_STORE_URL").?, "/");
        if (!mem.startsWith(u8, config.store_url, "https://")) return error.ReportStoreUrlMustBeHttps;
    }
    return config;
}

fn requireEnv(env: *const std.process.Environ.Map, name: []const u8) !void {
    if (env.get(name)) |value| if (value.len > 0) return;
    std.log.err("{s} is not set", .{name});
    return error.MissingEnvironmentVariable;
}

// ---------------------------------------------------------------------------
// Cycle

/// Handles every head that is due. Lists again after each one, because a report
/// takes minutes and the pull requests change meanwhile. False when something
/// failed.
fn runCycle(worker: *Worker, gpa: Allocator) bool {
    var complete = true;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const pulls = listPulls(worker, allocator) catch |err| {
            std.log.err("listing the pull requests failed: {t}", .{err});
            return false;
        };
        const pull = nextDue(worker, pulls) orelse return complete;
        const outcome: Memory = if (handlePull(worker, allocator, pull)) .done else |err| blk: {
            std.log.err("#{d} at {s} failed: {t}", .{ pull.number, pull.head_sha, err });
            complete = false;
            break :blk .{ .retry_at_s = nowSeconds(worker.io) + retry_delay_s };
        };
        remember(&worker.memory, pull.head_sha, outcome) catch return false;
    }
}

fn nextDue(worker: *const Worker, pulls: []const Pull) ?Pull {
    const now = nowSeconds(worker.io);
    for (pulls) |pull| {
        if (worker.config.only_pr != 0 and pull.number != worker.config.only_pr) continue;
        if (isDue(worker.memory.get(pull.head_sha), now)) return pull;
    }
    return null;
}

fn isDue(memory: ?Memory, now_s: i64) bool {
    return switch (memory orelse return true) {
        .done => false,
        .retry_at_s => |time| now_s >= time,
    };
}

fn remember(memory: *std.StringHashMap(Memory), sha: []const u8, outcome: Memory) !void {
    const entry = try memory.getOrPut(sha);
    if (!entry.found_existing) {
        errdefer memory.removeByPtr(entry.key_ptr);
        entry.key_ptr.* = try memory.allocator.dupe(u8, sha);
    }
    entry.value_ptr.* = outcome;
}

fn nowSeconds(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.awake.now(io).toMicroseconds(), std.time.us_per_s));
}

fn handlePull(worker: *const Worker, allocator: Allocator, pull: Pull) !void {
    if (!worker.config.dry_run and try hasStatus(worker, allocator, pull.head_sha)) return;

    std.log.info("#{d} at {s}: making the report", .{ pull.number, pull.head_sha });
    const paths = try prepareCheckouts(worker, allocator, pull);
    if (try makeReport(worker, allocator, pull, paths)) |refusal| {
        std.log.warn("#{d} at {s}: {s}", .{ pull.number, pull.head_sha, refusal });
        return setStatus(worker, allocator, pull, refusal, null);
    }
    const url = try preview.allocReportUrl(allocator, pull.number, pull.head_sha);
    if (worker.config.dry_run) {
        std.log.info("#{d}: report in {s}, not uploaded to {s}", .{ pull.number, paths.report, url });
        return;
    }
    try upload(worker, allocator, paths.report, try preview.allocReportKey(allocator, pull.number, pull.head_sha));
    try setStatus(worker, allocator, pull, "Open the dependency report", url);
    std.log.info("#{d}: published {s}", .{ pull.number, url });
}

// ---------------------------------------------------------------------------
// Checkouts

const Paths = struct {
    head: []const u8,
    base: []const u8,
    out: []const u8,
    report: []const u8,
};

/// Checks out the head commit, and the commit of the base branch it started from:
/// against the tip of the base, newer commits there would show as removals.
fn prepareCheckouts(worker: *const Worker, allocator: Allocator, pull: Pull) !Paths {
    const work_dir = worker.config.work_dir;
    const out = try std.Io.Dir.path.join(allocator, &.{ work_dir, "out" });
    const paths: Paths = .{
        .head = try std.Io.Dir.path.join(allocator, &.{ work_dir, "head" }),
        .base = try std.Io.Dir.path.join(allocator, &.{ work_dir, "base" }),
        .out = out,
        .report = try std.Io.Dir.path.join(allocator, &.{ out, "report.html" }),
    };
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ paths.head, paths.base, paths.out }) |path| try cwd.deleteTree(worker.io, path);
    try cwd.createDirPath(worker.io, paths.out);

    _ = try git(worker, allocator, &.{ "init", "--quiet", "--bare", "." });
    _ = try git(worker, allocator, &.{ "worktree", "prune" });
    _ = try git(worker, allocator, &.{
        "fetch",                                                                   "--quiet",            "--no-tags",
        "--end-of-options",                                                        worker.config.remote, try allocator.print("+refs/pull/{d}/head:refs/report/head", .{pull.number}),
        try allocator.print("+refs/heads/{s}:refs/report/base", .{pull.base_ref}),
    });
    const fetched = try git(worker, allocator, &.{ "rev-parse", "refs/report/head" });
    if (!mem.eql(u8, fetched, pull.head_sha)) return error.HeadMoved;
    const base_sha = try git(worker, allocator, &.{ "merge-base", "refs/report/base", "refs/report/head" });
    _ = try git(worker, allocator, &.{ "worktree", "add", "--quiet", "--detach", paths.head, pull.head_sha });
    _ = try git(worker, allocator, &.{ "worktree", "add", "--quiet", "--detach", paths.base, base_sha });
    return paths;
}

/// The settings git gets for every command, and no others: the user's own could
/// name a filter program that a `.gitattributes` in the pull request selects.
fn gitEnvironment(allocator: Allocator, env: *const std.process.Environ.Map, token: []const u8) !std.process.Environ.Map {
    var result = try env.clone(allocator);
    errdefer result.deinit();
    const login = try mem.concat(allocator, u8, &.{ "x-access-token:", token });
    defer allocator.free(login);
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(login.len));
    defer allocator.free(encoded);
    const header = try mem.concat(allocator, u8, &.{ "Authorization: Basic ", std.base64.standard.Encoder.encode(encoded, login) });
    defer allocator.free(header);
    const settings = [_][2][]const u8{
        .{ "GIT_CONFIG_GLOBAL", "/dev/null" },
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_TERMINAL_PROMPT", "0" },
        .{ "GIT_CONFIG_COUNT", "3" },
        .{ "GIT_CONFIG_KEY_0", "http.https://github.com/.extraHeader" },
        .{ "GIT_CONFIG_VALUE_0", header },
        // A symlink becomes a small text file.
        .{ "GIT_CONFIG_KEY_1", "core.symlinks" },
        .{ "GIT_CONFIG_VALUE_1", "false" },
        .{ "GIT_CONFIG_KEY_2", "core.hooksPath" },
        .{ "GIT_CONFIG_VALUE_2", "/dev/null" },
    };
    for (settings) |setting| try result.put(setting[0], setting[1]);
    return result;
}

/// Runs git on the mirror and returns its trimmed output.
fn git(worker: *const Worker, allocator: Allocator, args: []const []const u8) ![]const u8 {
    const mirror = try std.Io.Dir.path.join(allocator, &.{ worker.config.work_dir, "mirror.git" });
    try std.Io.Dir.cwd().createDirPath(worker.io, mirror);
    const argv = try mem.concat(allocator, []const u8, &.{ &.{"git"}, args });
    const result = try std.process.run(allocator, worker.io, .{
        .argv = argv,
        .cwd = .{ .path = mirror },
        .environ_map = worker.git_env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = seconds(git_timeout_s),
    });
    if (!result.term.success()) {
        std.log.err("git {s} {f}: {s}", .{ args[0], result.term, mem.trimEnd(u8, result.stderr, "\n") });
        return error.GitFailed;
    }
    return mem.trimEnd(u8, result.stdout, "\n");
}

fn seconds(count: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(count * 1000), .clock = .awake } };
}

// ---------------------------------------------------------------------------
// Report

/// `/usr` holds the libraries and nothing private; there is no `/etc`, `/proc` or
/// home, and `--clearenv` drops the secrets.
const sandbox_args = [_][]const u8{
    "bwrap",     "--unshare-all", "--die-with-parent", "--new-session", "--clearenv",
    "--ro-bind", "/usr",          "/usr",              "--symlink",     "usr/lib",
    "/lib",      "--symlink",     "usr/lib64",         "/lib64",        "--dev",
    "/dev",      "--tmpfs",       "/tmp",
};

/// Null when the report is ready, or why there is none for this commit.
fn makeReport(worker: *const Worker, allocator: Allocator, pull: Pull, paths: Paths) !?[]const u8 {
    const title = try allocator.print("PR {d}", .{pull.number});
    const argv = try mem.concat(allocator, []const u8, &.{ &sandbox_args, &.{
        "--ro-bind",     worker.config.zigdepends, "/zigdepends",
        "--ro-bind",     paths.head,               "/head",
        "--ro-bind",     paths.base,               "/base",
        "--bind",        paths.out,                "/out",
        "--chdir",       "/head",                  "/zigdepends",
        "--diff",        "/base",                  "--title",
        title,           "--no-open",              "--no-graph",
        "--single-file", "-o",                     "/out",
        ".",
    } });
    const result = std.process.run(allocator, worker.io, .{
        .argv = argv,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = seconds(tool_timeout_s),
    }) catch |err| switch (err) {
        error.Timeout => return "No report: zigdepends took longer than 15 minutes",
        else => return err,
    };
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.log.err("zigdepends {f}: {s}", .{ result.term, mem.trimEnd(u8, result.stderr, "\n") });
            return "No report: zigdepends failed on this commit";
        },
        // Killed from outside, such as by a shutdown: says nothing about the commit.
        else => return error.ZigdependsKilled,
    }
    const stat = try std.Io.Dir.cwd().statFile(worker.io, paths.report, .{});
    return sizeRefusal(stat.size);
}

fn sizeRefusal(size: u64) ?[]const u8 {
    if (size == 0) return "No report: zigdepends wrote an empty file";
    if (size > report_bytes_max) return "No report: it is larger than 8 MiB";
    return null;
}

/// Fails at startup when the sandbox or the tool does not run on this machine.
/// Later that would look like a pull request zigdepends cannot read.
fn checkSandbox(worker: *const Worker, allocator: Allocator) !void {
    const argv = try mem.concat(allocator, []const u8, &.{ &sandbox_args, &.{
        "--ro-bind", worker.config.zigdepends, "/zigdepends", "/zigdepends", "--help",
    } });
    const result = try std.process.run(allocator, worker.io, .{
        .argv = argv,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = seconds(60),
    });
    if (result.term.success()) return;
    std.log.err("zigdepends does not run in the sandbox: {f}: {s}", .{ result.term, mem.trimEnd(u8, result.stderr, "\n") });
    return error.SandboxUnavailable;
}

// ---------------------------------------------------------------------------
// GitHub and the store, through curl

fn listPulls(worker: *const Worker, allocator: Allocator) ![]const Pull {
    // Newest activity first, so a new pull request does not wait for old ones.
    const body = try github(worker, allocator, api_url ++ "/pulls?state=open&sort=updated&direction=desc&per_page=100", null);
    return parsePulls(allocator, body);
}

fn parsePulls(allocator: Allocator, body: []const u8) ![]const Pull {
    const Entry = struct {
        number: i64,
        head: struct { sha: []const u8 },
        base: struct { ref: []const u8 },
    };
    const entries = std.json.parseFromSliceLeaky([]const Entry, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.GithubInvalidJson;
    const pulls = try allocator.alloc(Pull, entries.len);
    for (pulls, entries) |*pull, entry| {
        if (entry.number <= 0 or !isCommit(entry.head.sha) or entry.base.ref.len == 0) return error.GithubInvalidJson;
        pull.* = .{ .number = entry.number, .head_sha = entry.head.sha, .base_ref = entry.base.ref };
    }
    return pulls;
}

fn isCommit(sha: []const u8) bool {
    if (sha.len != 40) return false;
    for (sha) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn hasStatus(worker: *const Worker, allocator: Allocator, sha: []const u8) !bool {
    const url = try allocator.print(api_url ++ "/commits/{s}/status?per_page=100", .{sha});
    const body = try github(worker, allocator, url, null);
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return error.GithubInvalidJson;
    return preview.hasReportStatus(value) orelse error.GithubInvalidJson;
}

fn setStatus(worker: *const Worker, allocator: Allocator, pull: Pull, description: []const u8, link: ?[]const u8) !void {
    if (worker.config.dry_run) return;
    const url = try allocator.print(api_url ++ "/statuses/{s}", .{pull.head_sha});
    _ = try github(worker, allocator, url, try statusBody(allocator, description, link));
}

fn statusBody(allocator: Allocator, description: []const u8, link: ?[]const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .state = "success",
        .context = preview.status_context,
        .description = description,
        .target_url = link,
    }, .{ .emit_null_optional_fields = false });
}

/// `--disable` first, so that no `.curlrc` applies. Redirects are not followed.
const curl_args = [_][]const u8{
    "curl", "--disable", "--silent", "--show-error", "--fail-with-body", "--proto", "=https", "--max-time", "120",
};

/// GET, or POST when there is a body.
fn github(worker: *const Worker, allocator: Allocator, url: []const u8, body: ?[]const u8) ![]const u8 {
    const post: []const []const u8 = if (body) |bytes|
        &.{ "--header", "Content-Type: application/json", "--data-raw", bytes }
    else
        &.{};
    return curl(worker, allocator, try mem.concat(allocator, []const u8, &.{ &curl_args, &.{
        "--variable",      "%GITHUB_TOKEN",
        "--expand-header", "Authorization: Bearer {{GITHUB_TOKEN}}",
        "--header",        "Accept: application/vnd.github+json",
        "--header",        "X-GitHub-Api-Version: 2026-03-10",
        "--header",        "User-Agent: orchengine-tools",
    }, post, &.{ "--url", url } }));
}

fn upload(worker: *const Worker, allocator: Allocator, file: []const u8, key: []const u8) !void {
    const url = try mem.concat(allocator, u8, &.{ worker.config.store_url, "/", key });
    _ = try curl(worker, allocator, try mem.concat(allocator, []const u8, &.{ &curl_args, &.{
        "--variable",    "%REPORT_STORE_KEY_ID",
        "--variable",    "%REPORT_STORE_KEY_SECRET",
        "--expand-user", "{{REPORT_STORE_KEY_ID}}:{{REPORT_STORE_KEY_SECRET}}",
        "--aws-sigv4",   "aws:amz:auto:s3",
        "--header",      "Content-Type: text/html; charset=utf-8",
        "--upload-file", file,
        "--url",         url,
    } }));
}

fn curl(worker: *const Worker, allocator: Allocator, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(allocator, worker.io, .{
        .argv = argv,
        .environ_map = worker.env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    if (result.term.success()) return result.stdout;
    std.log.err("{s}: {s} {s}", .{
        argv[argv.len - 1],
        mem.trimEnd(u8, result.stderr, "\n"),
        result.stdout[0..@min(result.stdout.len, 500)],
    });
    return error.HttpRequestFailed;
}

// ---------------------------------------------------------------------------

const testing = std.testing;
const test_sha = "0123456789abcdef0123456789abcdef01234567";

test "parsePulls reads the head and the base of each pull request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pulls = try parsePulls(arena.allocator(),
        \\[{"number":7,"title":"x","head":{"ref":"a","sha":"
    ++ test_sha ++
        \\"},"base":{"ref":"main","sha":"b"}}]
    );
    try testing.expectEqual(1, pulls.len);
    try testing.expectEqual(7, pulls[0].number);
    try testing.expectEqualStrings(test_sha, pulls[0].head_sha);
    try testing.expectEqualStrings("main", pulls[0].base_ref);
}

test "parsePulls refuses a malformed listing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "",
        "{}",
        "[{}]",
        "[{\"number\":0,\"head\":{\"sha\":\"" ++ test_sha ++ "\"},\"base\":{\"ref\":\"main\"}}]",
        "[{\"number\":7,\"head\":{\"sha\":\"../../x\"},\"base\":{\"ref\":\"main\"}}]",
        "[{\"number\":7,\"head\":{\"sha\":\"" ++ test_sha ++ "\"},\"base\":{\"ref\":\"\"}}]",
    }) |body| try testing.expectError(error.GithubInvalidJson, parsePulls(arena.allocator(), body));
}

test "a commit is due once, and again only after a failure and a pause" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory: std.StringHashMap(Memory) = .init(arena.allocator());
    try testing.expect(isDue(memory.get(test_sha), 0));
    try remember(&memory, test_sha, .{ .retry_at_s = 300 });
    try testing.expect(!isDue(memory.get(test_sha), 299));
    try testing.expect(isDue(memory.get(test_sha), 300));
    try remember(&memory, test_sha, .done);
    try testing.expect(!isDue(memory.get(test_sha), 1_000_000));
    try testing.expectEqual(1, memory.count());
}

test "sizeRefusal accepts up to 8 MiB" {
    try testing.expect(sizeRefusal(0) != null);
    try testing.expectEqual(null, sizeRefusal(1));
    try testing.expectEqual(null, sizeRefusal(report_bytes_max));
    try testing.expect(sizeRefusal(report_bytes_max + 1) != null);
}

test "statusBody never fails the pull request and links only a published report" {
    const refused = try statusBody(testing.allocator, "No report", null);
    defer testing.allocator.free(refused);
    try testing.expectEqualStrings(
        "{\"state\":\"success\",\"context\":\"Dependency report\",\"description\":\"No report\"}",
        refused,
    );
    const published = try statusBody(testing.allocator, "Open", "https://x");
    defer testing.allocator.free(published);
    try testing.expect(mem.endsWith(u8, published, "\"target_url\":\"https://x\"}"));
}

/// A remote with one pull request whose branch is behind `main`, and a worker
/// that uses it.
const GitFixture = struct {
    tmp: testing.TmpDir,
    arena: *std.heap.ArenaAllocator,
    remote: []const u8,
    env: std.process.Environ.Map,
    git_env: std.process.Environ.Map,
    worker: Worker,

    const script =
        \\set -eu
        \\git init --quiet --initial-branch=main "$1"
        \\cd "$1"
        \\git config user.name t
        \\git config user.email t@example.com
        \\echo old >old.zig
        \\git add -A && git commit --quiet -m base
        \\git switch --quiet -c feature
        \\echo new >new.zig
        \\ln -s /etc/passwd link.zig
        \\git add -A && git commit --quiet -m head
        \\git update-ref refs/pull/7/head HEAD
        \\git switch --quiet main
        \\echo later >later.zig
        \\git add -A && git commit --quiet -m later
        \\git rev-parse refs/pull/7/head
    ;

    /// In place: the worker points into the fixture. Returns the head commit.
    fn init(self: *GitFixture, arena: *std.heap.ArenaAllocator) ![]const u8 {
        const allocator = arena.allocator();
        self.arena = arena;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
        self.remote = try std.Io.Dir.path.join(allocator, &.{ root, "remote" });
        self.env = .init(allocator);
        try self.env.put("PATH", "/usr/bin:/bin");
        self.git_env = try gitEnvironment(allocator, &self.env, "tok");
        self.worker = .{
            .config = .{ .work_dir = try std.Io.Dir.path.join(allocator, &.{ root, "work" }), .remote = self.remote },
            .io = testing.io,
            .env = &self.env,
            .git_env = &self.git_env,
            .memory = .init(allocator),
        };
        const result = try std.process.run(allocator, testing.io, .{
            .argv = &.{ "sh", "-c", script, "sh", self.remote },
            .environ_map = &self.git_env,
        });
        if (!result.term.success()) {
            std.log.warn("{s}", .{result.stderr});
            return error.FixtureFailed;
        }
        return mem.trimEnd(u8, result.stdout, "\n");
    }

    fn read(self: *GitFixture, dir: []const u8, name: []const u8) ![]const u8 {
        const allocator = self.arena.allocator();
        const path = try std.Io.Dir.path.join(allocator, &.{ dir, name });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(4096));
    }
};

test "prepareCheckouts compares with the fork point and follows no symlink" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // SAFETY: init sets every field before any use.
    var fixture: GitFixture = undefined;
    const head = try fixture.init(&arena);
    defer fixture.tmp.cleanup();

    const pull: Pull = .{ .number = 7, .head_sha = head, .base_ref = "main" };
    // Twice: the second one replaces the checkouts of the first.
    for (0..2) |_| {
        const paths = try prepareCheckouts(&fixture.worker, arena.allocator(), pull);
        try testing.expectEqualStrings("new\n", try fixture.read(paths.head, "new.zig"));
        try testing.expectEqualStrings("/etc/passwd", try fixture.read(paths.head, "link.zig"));
        try testing.expectEqualStrings("old\n", try fixture.read(paths.base, "old.zig"));
        try testing.expectError(error.FileNotFound, fixture.read(paths.base, "new.zig"));
        try testing.expectError(error.FileNotFound, fixture.read(paths.base, "later.zig"));
    }
}

test "prepareCheckouts refuses a commit that is no longer the head" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // SAFETY: init sets every field before any use.
    var fixture: GitFixture = undefined;
    _ = try fixture.init(&arena);
    defer fixture.tmp.cleanup();
    const pull: Pull = .{ .number = 7, .head_sha = test_sha, .base_ref = "main" };
    try testing.expectError(error.HeadMoved, prepareCheckouts(&fixture.worker, arena.allocator(), pull));
}
