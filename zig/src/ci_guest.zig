//! CI guest agent: PID 1 of the throwaway CI virtual machine.
//!
//! The VM has no network and three virtio disks, found by serial number:
//! `root` (read-only, already mounted by the initrd), `job` (read-only, holds
//! `/job.json` and `/src`) and `cache` (read-write). The agent prepares a
//! writable copy of the source, runs every check of the job as the
//! unprivileged `ci` user, and reports to the host over two virtio-serial
//! ports: `org.orchengine.log` (raw check output) and `org.orchengine.result`
//! (one JSON object per line, root-only so checks cannot forge results).
//!
//! `--dev` runs the check-running half against ordinary files so the process
//! handling can be exercised in a container:
//!   ci-guest --dev --job FILE --work DIR --cache DIR --result FILE --log FILE
//!            [--cgroup-root DIR] [--mem-total-mib N]
//! where DIR/src is the already prepared source tree. `--dev --dirs-only
//! --cache DIR --src DIR --result FILE` runs only the steps that open and chown
//! the cache and overlay-target directories, which is what the tests with
//! planted symlinks use.

const std = @import("std");
const cgroup = @import("ci_guest_cgroup.zig");
const fs = @import("ci_guest_fs.zig");
const mem = std.mem;
const Allocator = mem.Allocator;
const linux = std.os.linux;

const log = std.log.scoped(.ci_guest);

const ci_uid: u32 = 1000;
const ci_gid: u32 = 1000;
const max_timeout_seconds: u32 = 24 * 60 * 60;
const default_timeout_seconds: u32 = 600;
const helper_timeout_ms: u32 = 5 * 60 * 1000;

const image_dir = "/etc/orchengine-ci";
const inputs_dir = "/opt/orchengine";
/// The tarballs `zig build --fetch=all` leaves in the global cache's `p/`, kept
/// from the image build. A build outside /work/src finds its packages there.
const zig_packages_dir = inputs_dir ++ "/zig-global-p";
const cache_zig_packages = "zig-global/p";

// ---------------------------------------------------------------------------
// Job description and result events (pure; unit tested)
// ---------------------------------------------------------------------------

pub const Check = struct {
    name: []const u8,
    command: []const u8,
    timeout_seconds: u32 = default_timeout_seconds,
    cwd: []const u8 = ".",
};

pub const Job = struct {
    version: u32,
    checks: []const Check,
    stop_on_failure: bool = true,
};

pub const JobError = error{
    InvalidJson,
    UnsupportedVersion,
    EmptyCheckName,
    EmptyCommand,
    DuplicateCheckName,
    InvalidTimeout,
    InvalidCwd,
    OutOfMemory,
};

/// Parses and validates `job.json`. All memory belongs to `arena`.
pub fn parseJob(arena: Allocator, bytes: []const u8) JobError!Job {
    const job = std.json.parseFromSliceLeaky(Job, arena, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    if (job.version != 1) return error.UnsupportedVersion;
    for (job.checks, 0..) |check, i| {
        if (check.name.len == 0) return error.EmptyCheckName;
        if (check.command.len == 0) return error.EmptyCommand;
        if (check.timeout_seconds == 0 or check.timeout_seconds > max_timeout_seconds) {
            return error.InvalidTimeout;
        }
        if (!isSafeCwd(check.cwd)) return error.InvalidCwd;
        for (job.checks[0..i]) |earlier| {
            if (mem.eql(u8, earlier.name, check.name)) return error.DuplicateCheckName;
        }
    }
    return job;
}

/// A check's cwd must stay inside the source tree: relative, no `..`, no NUL.
fn isSafeCwd(cwd: []const u8) bool {
    if (cwd.len == 0 or cwd[0] == '/') return false;
    if (mem.findScalar(u8, cwd, 0) != null) return false;
    var parts = mem.splitScalar(u8, cwd, '/');
    while (parts.next()) |part| {
        if (mem.eql(u8, part, "..")) return false;
    }
    return true;
}

pub const Ready = struct { event: []const u8 = "ready", image: []const u8, boot_ms: u64 };
pub const Start = struct { event: []const u8 = "start", check: []const u8 };
pub const End = struct {
    event: []const u8 = "end",
    check: []const u8,
    exit_code: i32,
    timed_out: bool,
    duration_ms: u64,
    max_rss_kb: u64,
};
pub const Skipped = struct { event: []const u8 = "skipped", check: []const u8 };
pub const Done = struct { event: []const u8 = "done", passed: bool };
pub const Failure = struct { event: []const u8 = "error", message: []const u8 };

/// Encodes one event as a newline-terminated JSON line. Caller owns the result.
pub fn encodeLine(gpa: Allocator, event: anytype) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    std.json.Stringify.value(event, .{}, &aw.writer) catch return error.OutOfMemory;
    aw.writer.writeByte('\n') catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

pub const Outcome = struct {
    exit_code: i32,
    timed_out: bool,
    duration_ms: u64,
    max_rss_kb: u64,

    fn failed(self: Outcome) bool {
        return self.exit_code != 0 or self.timed_out;
    }
};

/// Runs the checks in order and emits start/end/skipped events. Returns whether
/// every check passed; a check that fails is not an error. `runner.run(check)`
/// returns an `Outcome`; `sink.emit(event)` records one event.
pub fn execute(job: Job, runner: anytype, sink: anytype) !bool {
    var passed = true;
    for (job.checks) |check| {
        if (!passed and job.stop_on_failure) {
            try sink.emit(Skipped{ .check = check.name });
            continue;
        }
        try sink.emit(Start{ .check = check.name });
        const outcome = try runner.run(check);
        try sink.emit(End{
            .check = check.name,
            .exit_code = outcome.exit_code,
            .timed_out = outcome.timed_out,
            .duration_ms = outcome.duration_ms,
            .max_rss_kb = outcome.max_rss_kb,
        });
        if (outcome.failed()) passed = false;
    }
    return passed;
}

// ---------------------------------------------------------------------------
// Offline inputs and environment (pure parts unit tested)
// ---------------------------------------------------------------------------

/// What identifies the offline inputs: the image records it when they are built
/// and the agent recomputes it from the job's source tree. `lockfile` is the
/// frontend lockfile's path inside the tree (`frontend/bun.lock` or
/// `frontend/package-lock.json`); `package_json_deps` digests the dependency
/// fields of `frontend/package.json`, because the install step fails when they
/// disagree with the lockfile but not when only its scripts change. The three
/// version files decide which toolchain the commit asks for; the image carries
/// exactly one.
pub const Inputs = struct {
    build_zig_zon: []const u8,
    zig_version: []const u8,
    node_version: []const u8,
    bun_version: []const u8,
    package_json_deps: []const u8,
    lockfile: []const u8,
    lockfile_sha256: []const u8,
};

/// Returns the file that differs, or null if the image's offline inputs are
/// valid for the job. A missing or unreadable file never matches a record.
pub fn staleInput(recorded: Inputs, actual: Inputs) ?[]const u8 {
    if (!mem.eql(u8, recorded.build_zig_zon, actual.build_zig_zon)) return "build.zig.zon";
    if (!mem.eql(u8, recorded.zig_version, actual.zig_version)) return ".zig-version";
    if (!mem.eql(u8, recorded.node_version, actual.node_version)) return ".node-version";
    if (!mem.eql(u8, recorded.bun_version, actual.bun_version)) return ".bun-version";
    if (!mem.eql(u8, recorded.package_json_deps, actual.package_json_deps)) return "frontend/package.json";
    if (!mem.eql(u8, recorded.lockfile_sha256, actual.lockfile_sha256)) return recorded.lockfile;
    return null;
}

const dependency_keys = [_][]const u8{
    "dependencies",         "devDependencies", "optionalDependencies", "peerDependencies",
    "peerDependenciesMeta", "overrides",       "resolutions",          "workspaces",
    "trustedDependencies",
};

/// The deepest nesting a package.json may have. The JSON parser and writer
/// recurse per level, and the file is PR-controlled input read by PID 1, so the
/// depth is bounded by a scan that does not recurse. Real files nest 4 or 5.
const max_json_depth = 64;

/// Whether `bytes` opens more than `max_json_depth` arrays and objects at once.
/// Strings are skipped, so a bracket inside one does not count. It does not
/// validate: whatever it lets through, the parser still judges.
pub fn nestingTooDeep(bytes: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > max_json_depth) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// Digest of the parts of a package.json that decide what an install fetches.
pub fn dependencyDigest(gpa: Allocator, package_json: []const u8) error{ InvalidJson, OutOfMemory }![64]u8 {
    if (nestingTooDeep(package_json)) return error.InvalidJson;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, package_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var out: std.json.Stringify = .{ .writer = &aw.writer };
    out.beginObject() catch return error.OutOfMemory;
    for (dependency_keys) |key| {
        const value = parsed.value.object.get(key) orelse continue;
        out.objectField(key) catch return error.OutOfMemory;
        out.write(value) catch return error.OutOfMemory;
    }
    out.endObject() catch return error.OutOfMemory;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(aw.written(), &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// An input that is not in the tree. It never equals a hash, but it equals the
/// same absence recorded by the image (a commit without a `.bun-version`).
const missing_hash = "missing";
/// A package.json that is not valid JSON; it never equals a digest.
const invalid_hash = "invalid";

const InputError = fs.Error || error{ FileTooBig, OutOfMemory };

fn hashBelow(gpa: Allocator, arena: Allocator, root: i32, rel: []const u8, diag: *fs.Diag) InputError![]const u8 {
    const bytes = fs.readFileBelow(gpa, root, rel, 16 * 1024 * 1024, "src", diag) catch |err| switch (err) {
        error.Missing => return missing_hash,
        else => |e| return e,
    };
    defer gpa.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn dependencyHash(gpa: Allocator, arena: Allocator, root: i32, diag: *fs.Diag) InputError![]const u8 {
    const bytes = fs.readFileBelow(gpa, root, "frontend/package.json", 1024 * 1024, "src", diag) catch |err| switch (err) {
        error.Missing => return missing_hash,
        else => |e| return e,
    };
    defer gpa.free(bytes);
    const hex = dependencyDigest(gpa, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return invalid_hash,
    };
    return arena.dupe(u8, &hex);
}

/// Computes `Inputs` for the source tree open at `src`. This is also how the
/// image records its own, so both sides use one definition. Every file is read
/// without following a link; a link or a non-regular file is an error that
/// names it, not a quiet "missing".
pub fn computeInputs(gpa: Allocator, arena: Allocator, src: i32, lockfile: []const u8, diag: *fs.Diag) InputError!Inputs {
    return .{
        .build_zig_zon = try hashBelow(gpa, arena, src, "build.zig.zon", diag),
        .zig_version = try hashBelow(gpa, arena, src, ".zig-version", diag),
        .node_version = try hashBelow(gpa, arena, src, ".node-version", diag),
        .bun_version = try hashBelow(gpa, arena, src, ".bun-version", diag),
        .package_json_deps = try dependencyHash(gpa, arena, src, diag),
        .lockfile = lockfile,
        .lockfile_sha256 = try hashBelow(gpa, arena, src, lockfile, diag),
    };
}

/// Builds `KEY=VALUE` strings from an image env file, dropping comments, blank
/// lines and any key in `fixed`, then appends `fixed` so the agent's values win.
pub fn buildEnv(arena: Allocator, file_text: []const u8, fixed: []const [2][]const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var lines = mem.splitScalar(u8, file_text, '\n');
    outer: while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = mem.findScalar(u8, line, '=') orelse continue;
        if (eq == 0) continue;
        for (fixed) |kv| {
            if (mem.eql(u8, line[0..eq], kv[0])) continue :outer;
        }
        try list.append(arena, line);
    }
    for (fixed) |kv| {
        try list.append(arena, try arena.print("{s}={s}", .{ kv[0], kv[1] }));
    }
    return list.items;
}

// ---------------------------------------------------------------------------
// Linux plumbing
// ---------------------------------------------------------------------------

const SysError = error{ Syscall, Timeout, Stale, MissingDevice, BadJob } || cgroup.ContainError;

fn failed(rc: usize) bool {
    return linux.errno(rc) != .SUCCESS;
}

fn sys(what: []const u8, rc: usize) SysError!void {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return;
    log.err("{s}: {s}", .{ what, @tagName(e) });
    return error.Syscall;
}

fn openPath(path: [*:0]const u8, flags: linux.O) SysError!i32 {
    const rc = linux.open(path, flags, 0o600);
    // Optional files are probed all the time; a missing one is not worth a log line.
    if (linux.errno(rc) == .NOENT) return error.Syscall;
    try sys("open", rc);
    return @intCast(rc);
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

fn readFile(gpa: Allocator, path: [*:0]const u8, max: usize) ![]u8 {
    const fd = try openPath(path, .{ .CLOEXEC = true });
    defer closeFd(fd);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Syscall,
        }
        if (rc == 0) break;
        if (buf.items.len + rc > max) return error.FileTooBig;
        try buf.appendSlice(gpa, chunk[0..rc]);
    }
    return buf.toOwnedSlice(gpa);
}

fn writeAll(fd: i32, bytes: []const u8) SysError!void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => {
                log.err("write: {s}", .{@tagName(linux.errno(rc))});
                return error.Syscall;
            },
        }
    }
}

/// Writes a small control file such as cgroup.procs, cgroup.kill or a sysctl.
fn writeControl(path: [*:0]const u8, bytes: []const u8) SysError!void {
    const fd = try openPath(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    defer closeFd(fd);
    try writeAll(fd, bytes);
}

fn zpath(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![:0]u8 {
    return arena.printSentinel(fmt, args, 0);
}

/// Creates `path` and its parents under a directory the agent just made or
/// mounted itself (`/mnt`, `/work`, `/cache` mount points in the image). Never
/// use it below the cache disk or the source tree; `ci_guest_fs` does that.
fn mkdirAll(arena: Allocator, path: []const u8) !void {
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end != path.len and path[end] != '/') continue;
        const partial = try arena.dupeSentinel(u8, path[0..end], 0);
        const rc = linux.mkdir(partial, 0o755);
        switch (linux.errno(rc)) {
            .SUCCESS, .EXIST => {},
            else => |e| {
                log.err("mkdir {s}: {s}", .{ partial, @tagName(e) });
                return error.Syscall;
            },
        }
    }
}

fn mountFs(
    source: [*:0]const u8,
    target: [*:0]const u8,
    fstype: [*:0]const u8,
    flags: u32,
    data: ?[*:0]const u8,
) SysError!void {
    const rc = linux.mount(source, target, fstype, flags, if (data) |d| @intFromPtr(d) else 0);
    const e = linux.errno(rc);
    if (e == .SUCCESS) return;
    log.err("mount {s} on {s}: {s}", .{ fstype, target, @tagName(e) });
    return error.Syscall;
}

fn exists(path: [*:0]const u8) bool {
    return !failed(linux.access(path, 0));
}

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

fn uptimeMs(gpa: Allocator) u64 {
    const text = readFile(gpa, "/proc/uptime", 256) catch return 0;
    defer gpa.free(text);
    const end = mem.findScalar(u8, text, ' ') orelse return 0;
    const seconds = std.fmt.parseFloat(f64, text[0..end]) catch return 0;
    return @intFromFloat(seconds * 1000);
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------

const Spawn = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: [*:0]const u8,
    /// A cgroup's `cgroup.procs`; the child moves itself in before dropping privileges.
    cgroup_procs: ?[*:0]const u8,
    drop_privileges: bool,
    stdin_fd: i32,
    out_fd: i32,
};

/// Forks and execs. Everything the child needs is prepared beforehand because
/// nothing but raw system calls is safe between fork and exec.
fn spawn(s: Spawn) SysError!i32 {
    const rc = linux.fork();
    try sys("fork", rc);
    if (rc != 0) return @intCast(rc);
    childExec(s);
}

const pr_cap_ambient = 47;
const pr_cap_ambient_clear_all = 4;
const securebits_locked_down: usize = linux.SECBIT_NOROOT | linux.SECBIT_NOROOT_LOCKED |
    linux.SECBIT_NO_CAP_AMBIENT_RAISE | linux.SECBIT_NO_CAP_AMBIENT_RAISE_LOCKED |
    linux.SECBIT_KEEP_CAPS_LOCKED;
const capability_version_3: u32 = 0x20080522;

fn prctlOk(option: linux.PR, arg2: usize) bool {
    return !failed(linux.prctl(@backingInt(option), arg2, 0, 0, 0));
}

/// Gives up root completely, with every step checked: no new privileges, an
/// empty capability bounding set, locked secure bits, then the groups, gid and
/// uid, and finally proof that root cannot come back. Raw system calls only,
/// because it runs between fork and exec. Returns false on the first failure.
fn dropPrivileges() bool {
    if (!prctlOk(.SET_NO_NEW_PRIVS, 1)) return false;
    // Capabilities beyond the kernel's last one answer EINVAL, which ends the loop.
    var cap: usize = 0;
    while (cap < 64) : (cap += 1) {
        const rc = linux.prctl(@backingInt(linux.PR.CAPBSET_DROP), cap, 0, 0, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INVAL => break,
            else => return false,
        }
    }
    if (cap == 0 or cap == 64) return false;
    if (failed(linux.prctl(pr_cap_ambient, pr_cap_ambient_clear_all, 0, 0, 0))) return false;
    if (!prctlOk(.SET_SECUREBITS, securebits_locked_down)) return false;

    const no_groups = [_]u32{};
    if (failed(linux.setgroups(0, &no_groups))) return false;
    if (failed(linux.setresgid(ci_gid, ci_gid, ci_gid))) return false;
    if (failed(linux.setresuid(ci_uid, ci_uid, ci_uid))) return false;
    return privilegesDropped();
}

/// The state `dropPrivileges` must have reached: ids are `ci`'s everywhere, no
/// supplementary groups, no capabilities, no_new_privs, and root is out of reach.
fn privilegesDropped() bool {
    var ruid: u32 = undefined;
    var euid: u32 = undefined;
    var suid: u32 = undefined;
    if (failed(linux.getresuid(&ruid, &euid, &suid))) return false;
    if (ruid != ci_uid or euid != ci_uid or suid != ci_uid) return false;
    if (linux.getgid() != ci_gid or linux.getegid() != ci_gid) return false;
    if (linux.getgroups(0, null) != 0) return false;
    if (linux.prctl(@backingInt(linux.PR.GET_NO_NEW_PRIVS), 0, 0, 0, 0) != 1) return false;
    // std's header type has a pointer-sized pid; the kernel's is 32 bits.
    const Header = extern struct { version: u32, pid: i32 };
    var header: Header = .{ .version = capability_version_3, .pid = 0 };
    // SAFETY: capget fills both words before they are read.
    var data: [2]linux.cap_user_data_t = undefined;
    if (failed(linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&data)))) return false;
    for (data) |word| {
        if (word.effective != 0 or word.permitted != 0) return false;
    }
    // Coming back must be refused.
    if (!failed(linux.setuid(0)) or !failed(linux.setgid(0))) return false;
    if (!failed(linux.setresuid(0, 0, 0))) return false;
    return true;
}

fn childExec(s: Spawn) noreturn {
    _ = linux.setsid();
    // The agent blocks SIGCHLD for its signalfd; a check must start with nothing blocked.
    const unblocked = linux.sigemptyset();
    if (failed(linux.sigprocmask(linux.SIG.SETMASK, &unblocked, null))) linux.exit_group(125);
    if (s.cgroup_procs) |procs| {
        const fd = linux.open(procs, .{ .ACCMODE = .WRONLY }, 0);
        if (failed(fd)) linux.exit_group(125);
        const zero = "0";
        if (failed(linux.write(@intCast(fd), zero, zero.len))) linux.exit_group(125);
        _ = linux.close(@intCast(fd));
    }
    if (s.drop_privileges and !dropPrivileges()) linux.exit_group(125);
    if (failed(linux.chdir(s.cwd))) linux.exit_group(125);
    if (failed(linux.dup2(s.stdin_fd, 0))) linux.exit_group(125);
    if (failed(linux.dup2(s.out_fd, 1))) linux.exit_group(125);
    if (failed(linux.dup2(s.out_fd, 2))) linux.exit_group(125);
    _ = linux.execve(s.argv[0].?, s.argv, s.envp);
    linux.exit_group(127);
}

const Containment = union(enum) {
    cgroup: [:0]const u8,
    process_group,
};

const Reaped = struct { status: u32, max_rss_kb: u64 };

/// The agent is PID 1, so every orphan in the guest ends up as its child, and a
/// child that is not waited for stays a zombie that `kill(pid, 0)` still finds.
/// Tests that kill a process tree and then poll for ESRCH need those zombies
/// gone while the check still runs. SIGCHLD is therefore blocked for the
/// agent's whole life and read from a signalfd, which `waitCheck` polls: no
/// busy loop, and no signal handler to interrupt other system calls.
const Reaper = struct {
    fd: i32,

    fn init() SysError!Reaper {
        var set = linux.sigemptyset();
        linux.sigaddset(&set, .CHLD);
        try sys("sigprocmask", linux.sigprocmask(linux.SIG.BLOCK, &set, null));
        const rc = linux.signalfd(-1, &set, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
        try sys("signalfd", rc);
        // Outside a VM (the container tests) the agent is not PID 1; this makes
        // it the reaper of its descendants all the same.
        _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
        return .{ .fd = @intCast(rc) };
    }

    /// Consumes the pending SIGCHLD notifications.
    fn drain(self: Reaper) void {
        var info: linux.signalfd_siginfo = undefined;
        while (true) {
            const rc = linux.read(self.fd, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo));
            if (linux.errno(rc) == .INTR) continue;
            if (failed(rc)) return;
        }
    }
};

/// Reaps every child that has already exited, without waiting for the others.
/// If `pid` is among them, returns its status and resource usage: the check's
/// own result must not be lost to the sweep.
fn reapExited(pid: i32) ?Reaped {
    var own: ?Reaped = null;
    while (true) {
        var status: i32 = 0;
        var usage: linux.rusage = undefined;
        const rc = linux.wait4(-1, &status, linux.W.NOHANG, &usage);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) return own;
                if (rc == pid) own = .{ .status = @bitCast(status), .max_rss_kb = @intCast(@max(usage.maxrss, 0)) };
            },
            else => return own,
        }
    }
}

const Waited = struct { reaped: Reaped, timed_out: bool };

/// Waits for `pid` for at most `timeout_ms`, reaping orphans as they die. At
/// the deadline the check's whole containment is killed and the wait goes on
/// for the check's own exit.
fn waitCheck(reaper: Reaper, pid: i32, timeout_ms: u32, containment: Containment) SysError!Waited {
    var fds = [1]linux.pollfd{.{ .fd = reaper.fd, .events = linux.POLL.IN }};
    var deadline = nowMs() + timeout_ms;
    var timed_out = false;
    while (true) {
        reaper.drain();
        if (reapExited(pid)) |reaped| return .{ .reaped = reaped, .timed_out = timed_out };
        const now = nowMs();
        if (now >= deadline) {
            // After the kill, the check's exit is immediate; give it a bounded moment.
            if (timed_out) return error.Timeout;
            timed_out = true;
            try contain(pid, containment);
            deadline = nowMs() + 10_000;
            continue;
        }
        const n = linux.poll(&fds, 1, @intCast(deadline - now));
        switch (linux.errno(n)) {
            .SUCCESS, .INTR => {},
            else => |e| {
                log.err("poll: {s}", .{@tagName(e)});
                return error.Syscall;
            },
        }
    }
}

/// A cgroup as the containment policy sees it.
const CgroupHandle = struct {
    dir: []const u8,

    fn path(self: CgroupHandle, buf: []u8, comptime file: []const u8) ![:0]u8 {
        return mem.printSentinel(buf, "{s}/" ++ file, .{self.dir}, 0);
    }

    pub fn kill(self: CgroupHandle) !void {
        var buf: [192]u8 = undefined;
        const p = self.path(&buf, "cgroup.kill") catch return error.Syscall;
        try writeControl(p, "1");
    }

    pub fn populated(self: CgroupHandle) !bool {
        var buf: [192]u8 = undefined;
        const p = self.path(&buf, "cgroup.events") catch return error.Syscall;
        var text: [256]u8 = undefined;
        const fd = try openPath(p, .{ .CLOEXEC = true });
        defer closeFd(fd);
        const n = linux.read(fd, &text, text.len);
        if (failed(n)) return error.Syscall;
        return cgroup.populated(text[0..n]) orelse error.Syscall;
    }

    /// A killed process that nobody has waited for yet no longer counts as
    /// populated, so waiting for the cgroup to empty needs no reaping here. The
    /// zombies are collected by `runToCompletion` once it is empty.
    pub fn pause(self: CgroupHandle) void {
        _ = self;
        const tick: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&tick, null);
    }
};

/// Ten seconds in 10 ms steps: cgroup.kill is delivered at once, so a cgroup
/// that is still populated after this is not going to empty.
const containment_polls = 1000;

/// Kills everything the check started, including processes that left its
/// process group, and proves that none is left. A cgroup that cannot be
/// emptied is an error, never a quiet success.
fn contain(pid: i32, containment: Containment) cgroup.ContainError!void {
    _ = linux.kill(-pid, .KILL);
    switch (containment) {
        .cgroup => |dir| cgroup.terminate(CgroupHandle{ .dir = dir }, containment_polls) catch |err| {
            log.err("cannot empty {s}: {s}", .{ dir, @errorName(err) });
            return err;
        },
        .process_group => {},
    }
}

fn exitCode(status: u32) i32 {
    if (linux.W.IFEXITED(status)) return linux.W.EXITSTATUS(status);
    if (linux.W.IFSIGNALED(status)) return 128 + @as(i32, @intCast(@backingInt(linux.W.TERMSIG(status))));
    return 255;
}

/// Runs a command to completion with output on `out_fd`, enforcing a timeout.
fn runToCompletion(reaper: Reaper, spec: Spawn, containment: Containment, timeout_ms: u32) SysError!Outcome {
    const start = nowMs();
    const pid = try spawn(spec);
    const waited = waitCheck(reaper, pid, timeout_ms, containment) catch |err| {
        contain(pid, containment) catch |contain_err| log.err("containment after a failed wait: {s}", .{@errorName(contain_err)});
        _ = reapExited(pid);
        return err;
    };
    // A check that exits normally may leave background processes behind.
    try contain(pid, containment);
    // Whatever it left was reparented to the agent; collect it.
    _ = reapExited(pid);
    return .{
        .exit_code = exitCode(waited.reaped.status),
        .timed_out = waited.timed_out,
        .duration_ms = nowMs() - start,
        .max_rss_kb = waited.reaped.max_rss_kb,
    };
}

// ---------------------------------------------------------------------------
// Agent
// ---------------------------------------------------------------------------

/// What the agent reports when it cannot even run the checks.
const Fatal = struct {
    message: []const u8,

    fn set(self: *Fatal, arena: Allocator, comptime fmt: []const u8, args: anytype) void {
        self.message = arena.print(fmt, args) catch fmt;
    }
};

const Paths = struct {
    job_json: [:0]const u8,
    work_src: [:0]const u8,
    cache: [:0]const u8,
    cgroup_root: [:0]const u8,
};

const Sink = struct {
    gpa: Allocator,
    result_fd: i32,

    fn emit(self: *Sink, event: anytype) !void {
        const line = try encodeLine(self.gpa, event);
        defer self.gpa.free(line);
        try writeAll(self.result_fd, line);
    }
};

const checks_cgroup = "checks";

const CheckRunner = struct {
    arena: Allocator,
    paths: Paths,
    envp: [*:null]const ?[*:0]const u8,
    log_fd: i32,
    null_fd: i32,
    drop_privileges: bool,
    fatal: *Fatal,
    reaper: Reaper,
    index: usize = 0,

    fn run(self: *CheckRunner, check: Check) !Outcome {
        defer self.index += 1;
        const argv = try self.arena.allocSentinel(?[*:0]const u8, 5, null);
        argv[0] = "/bin/bash";
        // -u is stricter than GitHub Actions' `bash -eo pipefail`: a command that
        // reads an unset variable fails here, so it cannot pass here and fail there.
        argv[1] = "-euo";
        argv[2] = "pipefail";
        argv[3] = "-c";
        argv[4] = try self.arena.dupeSentinel(u8, check.command, 0);
        const cwd = try zpath(self.arena, "{s}/{s}", .{ self.paths.work_src, check.cwd });

        const dir = try zpath(self.arena, "{s}/" ++ checks_cgroup ++ "/check-{d}", .{ self.paths.cgroup_root, self.index });
        try sys("mkdir cgroup", linux.mkdir(dir, 0o755));
        // The kernel kills the whole check, not one process of it, when memory runs out.
        const oom_group = try zpath(self.arena, "{s}/memory.oom.group", .{dir});
        try writeControl(oom_group, "1");
        const procs = try zpath(self.arena, "{s}/cgroup.procs", .{dir});

        const outcome = runToCompletion(self.reaper, .{
            .argv = argv,
            .envp = self.envp,
            .cwd = cwd,
            .cgroup_procs = procs,
            .drop_privileges = self.drop_privileges,
            .stdin_fd = self.null_fd,
            .out_fd = self.log_fd,
        }, .{ .cgroup = dir }, check.timeout_seconds * 1000) catch |err| {
            self.fatal.set(self.arena, "cannot confirm that check '{s}' left no process behind: {s}", .{ check.name, @errorName(err) });
            return err;
        };
        self.logPeak(dir, check.name);
        const rc = linux.rmdir(dir);
        if (failed(rc)) {
            self.fatal.set(self.arena, "cannot remove the cgroup of check '{s}': {s}", .{ check.name, @tagName(linux.errno(rc)) });
            return error.Syscall;
        }
        return outcome;
    }

    /// The check's peak memory, for sizing the limits. Best effort.
    fn logPeak(self: *CheckRunner, dir: [:0]const u8, name: []const u8) void {
        const path = zpath(self.arena, "{s}/memory.peak", .{dir}) catch return;
        var text: [64]u8 = undefined;
        const fd = openPath(path, .{ .CLOEXEC = true }) catch return;
        defer closeFd(fd);
        const n = linux.read(fd, &text, text.len);
        if (failed(n)) return;
        log.info("check '{s}' memory.peak {s}", .{ name, mem.trim(u8, text[0..n], " \n") });
    }
};

fn envPointers(arena: Allocator, vars: []const []const u8) ![*:null]const ?[*:0]const u8 {
    const envp = try arena.allocSentinel(?[*:0]const u8, vars.len, null);
    for (vars, 0..) |v, i| envp[i] = try arena.dupeSentinel(u8, v, 0);
    return envp.ptr;
}

fn checkEnv(arena: Allocator, gpa: Allocator, cache: []const u8) ![*:null]const ?[*:0]const u8 {
    const file = readFile(gpa, image_dir ++ "/env", 64 * 1024) catch try gpa.dupe(u8, "");
    defer gpa.free(file);
    const fixed = [_][2][]const u8{
        .{ "HOME", try arena.print("{s}/home", .{cache}) },
        .{ "USER", "ci" },
        .{ "LOGNAME", "ci" },
        .{ "SHELL", "/bin/bash" },
        .{ "CI", "true" },
        .{ "TMPDIR", "/tmp" },
        .{ "ZIG_GLOBAL_CACHE_DIR", try arena.print("{s}/zig-global", .{cache}) },
        .{ "ZIG_LOCAL_CACHE_DIR", try arena.print("{s}/zig-local", .{cache}) },
    };
    return envPointers(arena, try buildEnv(arena, file, &fixed));
}

fn runJob(gpa: Allocator, arena: Allocator, paths: Paths, sink: *Sink, log_fd: i32, drop_privileges: bool, fatal: *Fatal, reaper: Reaper) !bool {
    const job_bytes = readFile(gpa, paths.job_json, 1024 * 1024) catch |err| {
        log.err("reading job.json: {s}", .{@errorName(err)});
        return error.BadJob;
    };
    defer gpa.free(job_bytes);
    const job = parseJob(arena, job_bytes) catch |err| {
        log.err("job.json: {s}", .{@errorName(err)});
        return error.BadJob;
    };
    const null_fd = try openPath("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    defer closeFd(null_fd);
    var runner: CheckRunner = .{
        .arena = arena,
        .paths = paths,
        .envp = try checkEnv(arena, gpa, paths.cache),
        .log_fd = log_fd,
        .null_fd = null_fd,
        .drop_privileges = drop_privileges,
        .fatal = fatal,
        .reaper = reaper,
    };
    return execute(job, &runner, sink);
}

/// Prepares the cgroup tree the checks run in: the agent steps into its own
/// leaf (so the root may hand controllers to children), and one parent cgroup
/// carries the memory and pid limits of all checks together.
fn setupCgroups(arena: Allocator, root: []const u8, budget: cgroup.Budget) !void {
    const agent = try zpath(arena, "{s}/agent", .{root});
    _ = linux.mkdir(agent, 0o755);
    try writeControl(try zpath(arena, "{s}/agent/cgroup.procs", .{root}), "0");
    try writeControl(try zpath(arena, "{s}/cgroup.subtree_control", .{root}), "+memory +pids");
    const parent = try zpath(arena, "{s}/" ++ checks_cgroup, .{root});
    try sys("mkdir cgroup", linux.mkdir(parent, 0o755));
    try writeControl(try zpath(arena, "{s}/cgroup.subtree_control", .{parent}), "+memory +pids");
    try writeControl(try zpath(arena, "{s}/memory.max", .{parent}), try arena.print("{d}", .{budget.memory_max}));
    try writeControl(try zpath(arena, "{s}/pids.max", .{parent}), try arena.print("{d}", .{budget.pids_max}));
}

/// The `statfs` of a 64-bit Linux, which is all the guest runs on.
const StatFs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// The agent copied the source into /work from its own cgroup, so the pages are
/// charged outside `checks`. Take their size off the checks' limit, so that the
/// checks at their limit plus that copy still fit in RAM.
fn shrinkChecksForSource(arena: Allocator, root: []const u8, budget: cgroup.Budget) !void {
    var st: StatFs = undefined; // SAFETY: only read after statfs succeeded, which fills it.
    if (failed(linux.syscall2(.statfs, @intFromPtr("/work"), @intFromPtr(&st)))) return error.Syscall;
    const used = (st.f_blocks - st.f_bfree) * @as(u64, @intCast(st.f_bsize));
    const limit = cgroup.memoryAfterCopy(budget.memory_max, used);
    try writeControl(try zpath(arena, "{s}/" ++ checks_cgroup ++ "/memory.max", .{root}), try arena.print("{d}", .{limit}));
}

const Disks = struct { root: bool = false, job: ?[:0]const u8 = null, cache: ?[:0]const u8 = null };

fn findDisks(arena: Allocator, gpa: Allocator) !Disks {
    var disks: Disks = .{};
    var letter: u8 = 'a';
    while (letter <= 'p') : (letter += 1) {
        const serial_path = try zpath(arena, "/sys/block/vd{c}/serial", .{letter});
        const raw = readFile(gpa, serial_path, 256) catch continue;
        defer gpa.free(raw);
        const serial = mem.trim(u8, raw, " \t\r\n\x00");
        const dev = try zpath(arena, "/dev/vd{c}", .{letter});
        if (mem.eql(u8, serial, "root")) disks.root = true;
        if (mem.eql(u8, serial, "job")) disks.job = dev;
        if (mem.eql(u8, serial, "cache")) disks.cache = dev;
    }
    return disks;
}

fn findPort(arena: Allocator, gpa: Allocator, name: []const u8) !?[:0]const u8 {
    var dev: u8 = 0;
    while (dev < 4) : (dev += 1) {
        var port: u8 = 0;
        while (port < 16) : (port += 1) {
            const name_path = try zpath(arena, "/sys/class/virtio-ports/vport{d}p{d}/name", .{ dev, port });
            const raw = readFile(gpa, name_path, 256) catch continue;
            defer gpa.free(raw);
            if (mem.eql(u8, mem.trim(u8, raw, " \t\r\n\x00"), name)) {
                return try zpath(arena, "/dev/vport{d}p{d}", .{ dev, port });
            }
        }
    }
    return null;
}

fn bringUpLoopback() SysError!void {
    const IfReq = extern struct { name: [16]u8, flags: i16, pad: [22]u8 };
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    try sys("socket", rc);
    const sock: i32 = @intCast(rc);
    defer closeFd(sock);
    var req: IfReq = .{ .name = @splat(0), .flags = 0, .pad = @splat(0) };
    @memcpy(req.name[0..2], "lo");
    const SIOCGIFFLAGS = 0x8913;
    const SIOCSIFFLAGS = 0x8914;
    const IFF_UP = 1;
    try sys("SIOCGIFFLAGS", linux.ioctl(sock, SIOCGIFFLAGS, @intFromPtr(&req)));
    req.flags |= IFF_UP;
    try sys("SIOCSIFFLAGS", linux.ioctl(sock, SIOCSIFFLAGS, @intFromPtr(&req)));
}

/// The three pseudo filesystems the agent needs to find its devices.
fn mountEssentials() SysError!void {
    if (!exists("/proc/self")) try mountFs("proc", "/proc", "proc", 0, null);
    if (!exists("/sys/block")) try mountFs("sysfs", "/sys", "sysfs", 0, null);
    if (!exists("/dev/null")) try mountFs("devtmpfs", "/dev", "devtmpfs", 0, null);
}

/// Links that udev or systemd makes on a normal host and devtmpfs does not.
/// Bash's process substitution, `<(...)`, opens /dev/fd/N.
const dev_links = [_][2][:0]const u8{
    .{ "/proc/self/fd", "/dev/fd" },
    .{ "/proc/self/fd/0", "/dev/stdin" },
    .{ "/proc/self/fd/1", "/dev/stdout" },
    .{ "/proc/self/fd/2", "/dev/stderr" },
};

/// Every in-memory filesystem has a size, so a check that fills one meets the
/// cgroup's limit and not the guest's OOM killer. `devpts` takes no setuid
/// files and no executables.
fn mountRest(arena: Allocator, budget: cgroup.Budget) !void {
    _ = linux.mkdir("/dev/pts", 0o755);
    _ = linux.mkdir("/dev/shm", 0o755);
    for (dev_links) |link| {
        const rc = linux.symlink(link[0], link[1]);
        if (linux.errno(rc) != .EXIST) try sys(link[1], rc);
    }
    const nosuid_nodev = linux.MS.NOSUID | linux.MS.NODEV;
    try mountFs("devpts", "/dev/pts", "devpts", linux.MS.NOSUID | linux.MS.NOEXEC, "mode=0620,ptmxmode=0666");
    try mountFs("tmpfs", "/dev/shm", "tmpfs", nosuid_nodev, try zpath(arena, "mode=1777,size={d}m", .{budget.shm_mib}));
    try mountFs("tmpfs", "/run", "tmpfs", nosuid_nodev, "mode=0755,size=64m");
    try mountFs("tmpfs", "/tmp", "tmpfs", nosuid_nodev, try zpath(arena, "mode=1777,size={d}m", .{budget.tmp_mib}));
    try mountFs("cgroup2", "/sys/fs/cgroup", "cgroup2", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, null);
    try bringUpLoopback();
}

/// Kernel settings that shrink what a check can reach. Every write must
/// succeed: a guest that cannot be hardened does not run the job.
const sysctls = [_][2][:0]const u8{
    // Checks do not need user namespaces (Playwright starts Chromium with
    // --no-sandbox), and they give an unprivileged process capabilities
    // inside a namespace, which widens the kernel surface it can attack.
    .{ "/proc/sys/user/max_user_namespaces", "0" },
    .{ "/proc/sys/kernel/kptr_restrict", "2" },
    .{ "/proc/sys/kernel/dmesg_restrict", "1" },
    .{ "/proc/sys/kernel/sysrq", "0" },
    .{ "/proc/sys/kernel/unprivileged_bpf_disabled", "1" },
    .{ "/proc/sys/kernel/core_pattern", "core" },
    .{ "/proc/sys/fs/protected_symlinks", "1" },
    .{ "/proc/sys/fs/protected_hardlinks", "1" },
    // A bare kernel allows 10 queued datagrams on a Unix datagram socket, a
    // systemd host (sysctl.d/50-default.conf, or its early setup) 512. A sender
    // that writes more datagrams than a slow reader has taken, such as the
    // WATCHDOG=1 messages to a notify socket, blocks at the limit on the bare
    // kernel and never does on a normal CI host.
    .{ "/proc/sys/net/unix/max_dgram_qlen", "512" },
    // Last, and irreversible until reboot: nothing loads a module after this,
    // so a check cannot trigger the autoload of a rarely used kernel feature.
    .{ "/proc/sys/kernel/modules_disabled", "1" },
};

fn hardenKernel(arena: Allocator, fatal: *Fatal) !void {
    for (sysctls) |entry| {
        writeControl(entry[0], entry[1]) catch {
            fatal.set(arena, "cannot set {s} to {s}", .{ entry[0], entry[1] });
            return error.Syscall;
        };
    }
}

const guest_hostname = "orchengine-ci";

/// What systemd sets up on a normal host and a bare kernel leaves out, limited
/// to what a test result could depend on:
///  - RLIMIT_NOFILE: the kernel starts PID 1 with soft 1024 and hard 4096;
///    systemd gives services soft 1024 and hard 524288. Programs that raise
///    their soft limit to the hard one (Bun, Node, Chromium) get 4096 here and
///    524288 on a host. The soft limit stays at 1024, as on a host.
///  - the host name, which a bare kernel reports as "(none)"; /etc/hosts names it.
/// Left out on purpose: fs.file-max and fs.nr_open (the kernel's own defaults
/// match a host), vm.max_map_count, kernel.pid_max, net.core.* and
/// fs.inotify.* (systemd does not change them; distributions do and CI hosts
/// differ), net.ipv4.ping_group_range (no network).
fn applyHostDefaults(arena: Allocator, fatal: *Fatal) !void {
    const nofile: linux.rlimit = .{ .cur = 1024, .max = 524288 };
    const limit = linux.setrlimit(.NOFILE, &nofile);
    if (failed(limit)) {
        fatal.set(arena, "cannot set RLIMIT_NOFILE: {s}", .{@tagName(linux.errno(limit))});
        return error.Syscall;
    }
    const named = linux.syscall2(.sethostname, @intFromPtr(guest_hostname.ptr), guest_hostname.len);
    if (failed(named)) {
        fatal.set(arena, "cannot set the host name: {s}", .{@tagName(linux.errno(named))});
        return error.Syscall;
    }
}

const ci_owner: fs.Owner = .{ .uid = ci_uid, .gid = ci_gid };

/// Gives `ci` the directories the checks use on the cache disk. Whatever an
/// earlier job left there is untrusted: a link or a file in place of a
/// directory refuses the job.
fn ownCacheDirs(cache_root: i32, diag: *fs.Diag) fs.Error!void {
    for ([_][]const u8{ "", "zig-global", "zig-local", "home" }) |rel| {
        fs.close(try fs.ensureOwnedDir(cache_root, rel, ci_owner, "cache", diag));
    }
}

/// Opens (creating and handing to `ci`) the directory an overlay will cover.
fn openOverlayTarget(src_root: i32, rel: []const u8, diag: *fs.Diag) fs.Error!i32 {
    return fs.ensureOwnedDir(src_root, rel, ci_owner, "src", diag);
}

/// Puts the image's Zig package tarballs at `<cache>/zig-global/p`, read-only.
/// Zig checks every unpacked package against the hash in the manifest, but it
/// also trusts what it finds unpacked in `p/`, and the cache disk is written by
/// earlier jobs. The mount hides whatever was there and takes nothing new.
fn mountZigPackages(cache_root: i32, diag: *fs.Diag) fs.Error!void {
    const p_dir = try fs.openBelow(cache_root, cache_zig_packages, true, "cache", diag);
    // Kept open until the end of the job: it is how the mount is removed, see
    // `releasePackages`. It is close-on-exec, so no check inherits it.
    fs.bindReadOnlyOnFd(p_dir, "/ro" ++ zig_packages_dir, diag) catch |err| {
        fs.close(p_dir);
        return err;
    };
    package_mount_fd = p_dir;
    // Look again, through the name: it must now be the image's directory and read-only.
    const mounted = try fs.openBelow(cache_root, cache_zig_packages, false, "cache", diag);
    defer fs.close(mounted);
    if (!fs.isReadOnly(mounted)) {
        diag.set("cache/{s} is writable after the bind mount", .{cache_zig_packages});
        return error.Unsafe;
    }
}

/// The descriptor of the directory the package mount covers, opened before the
/// mount and never used by a check. A job can rename `zig-global` on the cache
/// disk, so the mount is never named by path after it is made. -1: no mount.
var package_mount_fd: i32 = -1;

/// Removes the package mount through its descriptor, then closes the
/// descriptor, which the cache disk's own unmount needs. After a failure the
/// descriptor stays open so that `powerOff` can still detach the mount. Safe to
/// call twice.
fn releasePackages(detach: bool, diag: *fs.Diag) fs.Error!void {
    const fd = package_mount_fd;
    if (fd < 0) return;
    try fs.unmountFd(fd, detach, diag);
    package_mount_fd = -1;
    fs.close(fd);
}

fn runHelper(reaper: Reaper, arena: Allocator, null_fd: i32, envp: [*:null]const ?[*:0]const u8, args: []const [:0]const u8) !void {
    const argv = try arena.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, 0..) |a, i| argv[i] = a.ptr;
    const outcome = try runToCompletion(reaper, .{
        .argv = argv,
        .envp = envp,
        .cwd = "/",
        .cgroup_procs = null,
        .drop_privileges = false,
        .stdin_fd = null_fd,
        .out_fd = 2,
    }, .process_group, helper_timeout_ms);
    if (outcome.exit_code != 0 or outcome.timed_out) {
        log.err("{s} failed (exit {d}, timed out {})", .{ args[0], outcome.exit_code, outcome.timed_out });
        return error.Syscall;
    }
}

/// Covers `target_rel` of the source tree with an overlay whose lower layer is
/// the image's copy. Its upper and work directories live in `/work/overlay`,
/// which only root can enter; `ci` reaches the result through the mount.
fn overlayDir(arena: Allocator, work_root: i32, src_root: i32, lower: []const u8, name: []const u8, target_rel: []const u8, diag: *fs.Diag) !void {
    const base = try arena.print("overlay/{s}", .{name});
    const upper_rel = try arena.print("{s}/upper", .{base});
    const work_rel = try arena.print("{s}/work", .{base});
    fs.close(try fs.ensureOwnedDir(work_root, upper_rel, ci_owner, "work", diag));
    fs.close(try fs.openBelow(work_root, work_rel, true, "work", diag));
    const target = try openOverlayTarget(src_root, target_rel, diag);
    defer fs.close(target);
    const opts = try zpath(arena, "lowerdir={s},upperdir=/work/{s},workdir=/work/{s}", .{ lower, upper_rel, work_rel });
    try fs.mountOnFd(target, "overlay", "overlay", linux.MS.NOSUID | linux.MS.NODEV, opts, diag);
}

fn failWith(fatal: *Fatal, diag: *const fs.Diag, arena: Allocator) error{Syscall} {
    fatal.set(arena, "{s}", .{diag.text()});
    return error.Syscall;
}

/// Everything between boot and the first check. Messages for the host go to
/// `fatal`; the returned error only says that something failed.
fn prepare(gpa: Allocator, arena: Allocator, disks: Disks, budget: cgroup.Budget, reaper: Reaper, fatal: *Fatal) !void {
    const job_dev = disks.job orelse {
        fatal.message = "no virtio disk with serial \"job\"";
        return error.MissingDevice;
    };
    const cache_dev = disks.cache orelse {
        fatal.message = "no virtio disk with serial \"cache\"";
        return error.MissingDevice;
    };
    var diag: fs.Diag = .{};
    try mkdirAll(arena, "/mnt/job");
    try mkdirAll(arena, "/cache");
    try mountFs(job_dev, "/mnt/job", "ext4", linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NODEV, "noload");
    try mountFs(cache_dev, "/cache", "ext4", linux.MS.NOSUID | linux.MS.NODEV, null);
    {
        const cache_root = fs.openRoot("/cache", &diag) catch return failWith(fatal, &diag, arena);
        defer fs.close(cache_root);
        ownCacheDirs(cache_root, &diag) catch return failWith(fatal, &diag, arena);
        mountZigPackages(cache_root, &diag) catch return failWith(fatal, &diag, arena);
    }

    // /work belongs to root; only /work/src is handed to ci.
    try mkdirAll(arena, "/work");
    try mountFs("tmpfs", "/work", "tmpfs", linux.MS.NOSUID | linux.MS.NODEV, try zpath(arena, "mode=0755,size={d}m", .{budget.work_mib}));

    const recorded_bytes = readFile(gpa, inputs_dir ++ "/inputs.json", 64 * 1024) catch {
        fatal.message = "image has no offline inputs record";
        return error.Stale;
    };
    defer gpa.free(recorded_bytes);
    const recorded = std.json.parseFromSliceLeaky(Inputs, arena, recorded_bytes, .{
        .ignore_unknown_fields = true,
    }) catch {
        fatal.message = "image offline inputs record is malformed";
        return error.Stale;
    };
    if (!isSafeCwd(recorded.lockfile)) {
        fatal.message = "image offline inputs record names an unsafe lockfile path";
        return error.Stale;
    }
    {
        const job_src = fs.openRoot("/mnt/job/src", &diag) catch return failWith(fatal, &diag, arena);
        defer fs.close(job_src);
        const actual = computeInputs(gpa, arena, job_src, recorded.lockfile, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failWith(fatal, &diag, arena),
        };
        if (staleInput(recorded, actual)) |name| {
            fatal.set(arena, "image is stale: {s} differs from (or is missing compared with) the file the offline inputs were built from", .{name});
            return error.Stale;
        }
    }

    const null_fd = try openPath("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    defer closeFd(null_fd);
    const helper_env = try envPointers(arena, &.{"PATH=/usr/local/bin:/usr/bin:/bin"});
    const work_root = fs.openRoot("/work", &diag) catch return failWith(fatal, &diag, arena);
    defer fs.close(work_root);
    fs.close(fs.ensureOwnedDir(work_root, "src", ci_owner, "work", &diag) catch return failWith(fatal, &diag, arena));
    // Copy as root so unreadable files cannot fail it, then hand the tree to ci.
    // -a keeps mtimes, which Zig's caches key on, and copies links as links.
    try runHelper(reaper, arena, null_fd, helper_env, &.{ "/bin/cp", "-a", "--no-preserve=ownership", "/mnt/job/src/.", "/work/src/" });
    try runHelper(reaper, arena, null_fd, helper_env, &.{ "/bin/chown", "-R", "1000:1000", "/work/src" });
    try shrinkChecksForSource(arena, "/sys/fs/cgroup", budget);

    // The image root is mounted at /ro so the lower layers are plain ext4. The
    // overlay parent is private to root: ci cannot rename the layers under a mount.
    {
        const overlay = fs.openBelow(work_root, "overlay", true, "work", &diag) catch return failWith(fatal, &diag, arena);
        defer fs.close(overlay);
        if (failed(linux.fchmod(overlay, 0o700))) {
            fatal.message = "cannot make /work/overlay private";
            return error.Syscall;
        }
    }
    const src_root = fs.openRoot("/work/src", &diag) catch return failWith(fatal, &diag, arena);
    defer fs.close(src_root);
    overlayDir(arena, work_root, src_root, "/ro" ++ inputs_dir ++ "/zig-pkg", "zig-pkg", "zig-pkg", &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failWith(fatal, &diag, arena),
    };
    overlayDir(arena, work_root, src_root, "/ro" ++ inputs_dir ++ "/node_modules", "node_modules", "frontend/node_modules", &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failWith(fatal, &diag, arena),
    };
}

fn powerOff() noreturn {
    linux.sync();
    // Whatever failed before, the package mount must not keep the cache disk
    // busy. It is read-only, so detaching it lazily loses nothing; the cache
    // disk itself is still unmounted without MNT_DETACH.
    var diag: fs.Diag = .{};
    releasePackages(true, &diag) catch log.err("{s}", .{diag.text()});
    // Not lazy: the host checks the cache disk's superblock, and a failure here
    // must show on the console, which ci-run prints after an infrastructure error.
    // EINVAL: not mounted, because the job ended well or never got that far.
    const cache_rc = linux.umount2("/cache", 0);
    switch (linux.errno(cache_rc)) {
        .SUCCESS => log.info("unmounted the cache disk after an error", .{}),
        .INVAL => {},
        else => |e| log.err("cannot unmount the cache disk: {s}", .{@tagName(e)}),
    }
    _ = linux.umount2("/mnt/job", 0);
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    linux.exit_group(0);
}

fn vmMain(gpa: Allocator, arena: Allocator) noreturn {
    var fatal: Fatal = .{ .message = "" };
    var result_fd: i32 = -1;
    vmRun(gpa, arena, &fatal, &result_fd) catch |err| {
        const message = if (fatal.message.len > 0) fatal.message else @errorName(err);
        log.err("fatal: {s}", .{message});
        if (result_fd >= 0) {
            var sink: Sink = .{ .gpa = gpa, .result_fd = result_fd };
            sink.emit(Failure{ .message = message }) catch |emit_err| log.err("cannot report: {s}", .{@errorName(emit_err)});
        }
    };
    powerOff();
}

fn memTotalKib(gpa: Allocator) ?u64 {
    const text = readFile(gpa, "/proc/meminfo", 16 * 1024) catch return null;
    defer gpa.free(text);
    return cgroup.parseMemTotalKib(text);
}

fn vmRun(gpa: Allocator, arena: Allocator, fatal: *Fatal, result_fd: *i32) !void {
    try mountEssentials();
    const disks = try findDisks(arena, gpa);
    const result_path = (try findPort(arena, gpa, "org.orchengine.result")) orelse {
        fatal.message = "no virtio-serial port org.orchengine.result";
        return error.MissingDevice;
    };
    const log_path = (try findPort(arena, gpa, "org.orchengine.log")) orelse {
        fatal.message = "no virtio-serial port org.orchengine.log";
        return error.MissingDevice;
    };
    // Only root may open the ports; checks get the log port as an inherited fd.
    _ = linux.chmod(result_path, 0o600);
    _ = linux.chmod(log_path, 0o600);
    result_fd.* = try openPath(result_path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    const log_fd = try openPath(log_path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    var sink: Sink = .{ .gpa = gpa, .result_fd = result_fd.* };
    const reaper = try Reaper.init();

    // From here on a failure reaches the host as an `error` event.
    const mem_kib = memTotalKib(gpa) orelse {
        fatal.message = "cannot read MemTotal from /proc/meminfo";
        return error.Syscall;
    };
    const budget = cgroup.budgetFor(mem_kib);
    try mountRest(arena, budget);
    try hardenKernel(arena, fatal);
    try applyHostDefaults(arena, fatal);
    setupCgroups(arena, "/sys/fs/cgroup", budget) catch |err| {
        fatal.message = "cannot set up the memory and pid limits of the checks";
        return err;
    };
    try prepare(gpa, arena, disks, budget, reaper, fatal);

    // Sent after prepare: the copy of a large tree and the overlays must not
    // run inside the host's idle limit, and the boot limit is the longer one.
    const image_raw = readFile(gpa, image_dir ++ "/image-id", 256) catch try gpa.dupe(u8, "unknown");
    defer gpa.free(image_raw);
    try sink.emit(Ready{ .image = mem.trim(u8, image_raw, " \t\r\n"), .boot_ms = uptimeMs(gpa) });

    const paths: Paths = .{
        .job_json = "/mnt/job/job.json",
        .work_src = "/work/src",
        .cache = "/cache",
        .cgroup_root = "/sys/fs/cgroup",
    };
    const passed = try runJob(gpa, arena, paths, &sink, log_fd, true, fatal, reaper);
    // Nothing may be left running before the cache is unmounted: prove it.
    cgroup.terminate(CgroupHandle{ .dir = "/sys/fs/cgroup/" ++ checks_cgroup }, containment_polls) catch |err| {
        fatal.set(arena, "cannot empty the checks' cgroup at the end of the job: {s}", .{@errorName(err)});
        return err;
    };
    _ = linux.kill(-1, .KILL);
    _ = reapExited(-1);
    // Leave the cache clean before telling the host anything final: it refuses
    // a cache disk whose superblock is not. The package mount goes first.
    linux.sync();
    var diag: fs.Diag = .{};
    releasePackages(false, &diag) catch {
        fatal.set(arena, "{s}", .{diag.text()});
        return error.Syscall;
    };
    const unmounted = linux.umount2("/cache", 0);
    if (failed(unmounted)) {
        fatal.set(arena, "cannot unmount the cache disk: {s}", .{@tagName(linux.errno(unmounted))});
        return error.Syscall;
    }
    try sink.emit(Done{ .passed = passed });
}

const DevArgs = struct {
    job: [:0]const u8 = "",
    work: [:0]const u8 = "",
    cache: [:0]const u8 = "",
    result: [:0]const u8 = "",
    log_file: [:0]const u8 = "",
    cgroup_root: [:0]const u8 = "/sys/fs/cgroup",
    /// Pretend the guest has this much RAM when sizing the checks' memory limit.
    mem_total_mib: u64 = 0,
    /// Only open and chown the cache and overlay-target directories, as the VM does.
    dirs_only: bool = false,
    src: [:0]const u8 = "",
};

fn devMain(gpa: Allocator, arena: Allocator, args: DevArgs) !void {
    const result_fd = try openPath(args.result, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
    const log_fd = try openPath(args.log_file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true });
    var sink: Sink = .{ .gpa = gpa, .result_fd = result_fd };
    var fatal: Fatal = .{ .message = "" };
    devRun(gpa, arena, args, &sink, log_fd, &fatal) catch |err| {
        const message = if (fatal.message.len > 0) fatal.message else @errorName(err);
        sink.emit(Failure{ .message = message }) catch |emit_err| log.err("cannot report: {s}", .{@errorName(emit_err)});
        return err;
    };
}

fn devRun(gpa: Allocator, arena: Allocator, args: DevArgs, sink: *Sink, log_fd: i32, fatal: *Fatal) !void {
    var diag: fs.Diag = .{};
    const reaper = try Reaper.init();
    if (args.dirs_only) {
        const cache_root = fs.openRoot(args.cache, &diag) catch return failWith(fatal, &diag, arena);
        defer fs.close(cache_root);
        ownCacheDirs(cache_root, &diag) catch return failWith(fatal, &diag, arena);
        fs.close(fs.openBelow(cache_root, cache_zig_packages, true, "cache", &diag) catch return failWith(fatal, &diag, arena));
        const src_root = fs.openRoot(args.src, &diag) catch return failWith(fatal, &diag, arena);
        defer fs.close(src_root);
        for ([_][]const u8{ "zig-pkg", "frontend/node_modules" }) |rel| {
            fs.close(openOverlayTarget(src_root, rel, &diag) catch return failWith(fatal, &diag, arena));
        }
        return sink.emit(Done{ .passed = true });
    }
    const total_kib = if (args.mem_total_mib != 0) args.mem_total_mib * 1024 else memTotalKib(gpa) orelse 6 * 1024 * 1024;
    setupCgroups(arena, args.cgroup_root, cgroup.budgetFor(total_kib)) catch |err| {
        fatal.message = "cannot set up the memory and pid limits of the checks";
        return err;
    };
    try sink.emit(Ready{ .image = "dev", .boot_ms = 0 });
    const paths: Paths = .{
        .job_json = args.job,
        .work_src = try zpath(arena, "{s}/src", .{args.work}),
        .cache = args.cache,
        .cgroup_root = args.cgroup_root,
    };
    const passed = try runJob(gpa, arena, paths, sink, log_fd, true, fatal, reaper);
    try sink.emit(Done{ .passed = passed });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    var dev: ?DevArgs = null;
    var it = init.minimal.args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (mem.eql(u8, arg, "--record-inputs")) {
            const src = try arena.dupeSentinel(u8, it.next() orelse return error.MissingArgument, 0);
            const lockfile = it.next() orelse return error.MissingArgument;
            var diag: fs.Diag = .{};
            const root = fs.openRoot(src, &diag) catch |err| {
                log.err("{s}", .{diag.text()});
                return err;
            };
            defer fs.close(root);
            const inputs = computeInputs(gpa, arena, root, lockfile, &diag) catch |err| {
                log.err("{s}", .{diag.text()});
                return err;
            };
            const line = try encodeLine(gpa, inputs);
            defer gpa.free(line);
            return writeAll(1, line);
        } else if (mem.eql(u8, arg, "--dev")) {
            dev = .{};
        } else if (dev) |*d| {
            if (mem.eql(u8, arg, "--dirs-only")) {
                d.dirs_only = true;
                continue;
            }
            const value = try arena.dupeSentinel(u8, it.next() orelse return error.MissingArgument, 0);
            if (mem.eql(u8, arg, "--job")) d.job = value //
            else if (mem.eql(u8, arg, "--work")) d.work = value //
            else if (mem.eql(u8, arg, "--cache")) d.cache = value //
            else if (mem.eql(u8, arg, "--src")) d.src = value //
            else if (mem.eql(u8, arg, "--result")) d.result = value //
            else if (mem.eql(u8, arg, "--log")) d.log_file = value //
            else if (mem.eql(u8, arg, "--cgroup-root")) d.cgroup_root = value //
            else if (mem.eql(u8, arg, "--mem-total-mib")) d.mem_total_mib = try std.fmt.parseInt(u64, value, 10) //
            else return error.UnknownArgument;
        } else return error.UnknownArgument;
    }

    if (dev) |d| return devMain(gpa, arena, d);
    // PR_SET_DUMPABLE 0: checks cannot read the agent's /proc entries or attach to it.
    _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    vmMain(gpa, arena);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseJob reads the contract example and applies defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const job = try parseJob(arena_state.allocator(),
        \\{"version":1,"checks":[{"name":"zig-test","command":"zig build test","timeout_seconds":600,"cwd":"."},
        \\{"name":"fmt","command":"zig fmt --check ."}],"stop_on_failure":true,"extra":1}
    );
    try testing.expectEqual(@as(usize, 2), job.checks.len);
    try testing.expectEqualStrings("zig-test", job.checks[0].name);
    try testing.expectEqual(@as(u32, 600), job.checks[1].timeout_seconds);
    try testing.expectEqualStrings(".", job.checks[1].cwd);
    try testing.expect(job.stop_on_failure);
}

test "parseJob defaults stop_on_failure to true and honours false" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect((try parseJob(a, "{\"version\":1,\"checks\":[]}")).stop_on_failure);
    try testing.expect(!(try parseJob(a, "{\"version\":1,\"checks\":[],\"stop_on_failure\":false}")).stop_on_failure);
}

test "parseJob rejects bad jobs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectError(error.InvalidJson, parseJob(a, "{"));
    try testing.expectError(error.UnsupportedVersion, parseJob(a, "{\"version\":2,\"checks\":[]}"));
    try testing.expectError(error.EmptyCheckName, parseJob(a, "{\"version\":1,\"checks\":[{\"name\":\"\",\"command\":\"x\"}]}"));
    try testing.expectError(error.EmptyCommand, parseJob(a, "{\"version\":1,\"checks\":[{\"name\":\"a\",\"command\":\"\"}]}"));
    try testing.expectError(error.InvalidTimeout, parseJob(a, "{\"version\":1,\"checks\":[{\"name\":\"a\",\"command\":\"x\",\"timeout_seconds\":0}]}"));
    try testing.expectError(error.InvalidCwd, parseJob(a, "{\"version\":1,\"checks\":[{\"name\":\"a\",\"command\":\"x\",\"cwd\":\"../x\"}]}"));
    try testing.expectError(error.InvalidCwd, parseJob(a, "{\"version\":1,\"checks\":[{\"name\":\"a\",\"command\":\"x\",\"cwd\":\"/etc\"}]}"));
    try testing.expectError(error.DuplicateCheckName, parseJob(a, "{\"version\":1,\"checks\":[{\"name\":\"a\",\"command\":\"x\"},{\"name\":\"a\",\"command\":\"y\"}]}"));
}

test "isSafeCwd allows nested relative paths only" {
    try testing.expect(isSafeCwd("."));
    try testing.expect(isSafeCwd("frontend/ui_test"));
    try testing.expect(!isSafeCwd(""));
    try testing.expect(!isSafeCwd("a/../b"));
    try testing.expect(!isSafeCwd("/abs"));
}

test "events encode to the contract's JSON lines" {
    const gpa = testing.allocator;
    const cases = [_]struct { line: []u8, want: []const u8 }{
        .{ .line = try encodeLine(gpa, Ready{ .image = "sha256:ab", .boot_ms = 1200 }), .want = "{\"event\":\"ready\",\"image\":\"sha256:ab\",\"boot_ms\":1200}\n" },
        .{ .line = try encodeLine(gpa, Start{ .check = "x" }), .want = "{\"event\":\"start\",\"check\":\"x\"}\n" },
        .{ .line = try encodeLine(gpa, End{ .check = "x", .exit_code = 1, .timed_out = false, .duration_ms = 5, .max_rss_kb = 9 }), .want = "{\"event\":\"end\",\"check\":\"x\",\"exit_code\":1,\"timed_out\":false,\"duration_ms\":5,\"max_rss_kb\":9}\n" },
        .{ .line = try encodeLine(gpa, Skipped{ .check = "a\"b" }), .want = "{\"event\":\"skipped\",\"check\":\"a\\\"b\"}\n" },
        .{ .line = try encodeLine(gpa, Done{ .passed = true }), .want = "{\"event\":\"done\",\"passed\":true}\n" },
        .{ .line = try encodeLine(gpa, Failure{ .message = "boom" }), .want = "{\"event\":\"error\",\"message\":\"boom\"}\n" },
    };
    for (cases) |c| {
        defer gpa.free(c.line);
        try testing.expectEqualStrings(c.want, c.line);
    }
}

const FakeRunner = struct {
    exit_codes: []const i32,
    timed_out_at: ?usize = null,
    next: usize = 0,

    fn run(self: *FakeRunner, check: Check) !Outcome {
        _ = check;
        defer self.next += 1;
        return .{
            .exit_code = self.exit_codes[self.next],
            .timed_out = self.timed_out_at == self.next,
            .duration_ms = 10,
            .max_rss_kb = 20,
        };
    }
};

const ListSink = struct {
    gpa: Allocator,
    lines: std.ArrayList(u8) = .empty,

    fn emit(self: *ListSink, event: anytype) !void {
        const line = try encodeLine(self.gpa, event);
        defer self.gpa.free(line);
        try self.lines.appendSlice(self.gpa, line);
    }
};

fn testJob(stop_on_failure: bool) Job {
    const checks = [_]Check{
        .{ .name = "a", .command = "true" },
        .{ .name = "b", .command = "false" },
        .{ .name = "c", .command = "true" },
    };
    return .{ .version = 1, .checks = &checks, .stop_on_failure = stop_on_failure };
}

test "execute skips the remaining checks after a failure" {
    var sink: ListSink = .{ .gpa = testing.allocator };
    defer sink.lines.deinit(testing.allocator);
    var runner: FakeRunner = .{ .exit_codes = &.{ 0, 3, 0 } };
    const passed = try execute(testJob(true), &runner, &sink);
    try testing.expect(!passed);
    try testing.expectEqualStrings(
        "{\"event\":\"start\",\"check\":\"a\"}\n" ++
            "{\"event\":\"end\",\"check\":\"a\",\"exit_code\":0,\"timed_out\":false,\"duration_ms\":10,\"max_rss_kb\":20}\n" ++
            "{\"event\":\"start\",\"check\":\"b\"}\n" ++
            "{\"event\":\"end\",\"check\":\"b\",\"exit_code\":3,\"timed_out\":false,\"duration_ms\":10,\"max_rss_kb\":20}\n" ++
            "{\"event\":\"skipped\",\"check\":\"c\"}\n",
        sink.lines.items,
    );
    try testing.expectEqual(@as(usize, 2), runner.next);
}

test "execute runs every check when stop_on_failure is false" {
    var sink: ListSink = .{ .gpa = testing.allocator };
    defer sink.lines.deinit(testing.allocator);
    var runner: FakeRunner = .{ .exit_codes = &.{ 0, 1, 0 } };
    try testing.expect(!try execute(testJob(false), &runner, &sink));
    try testing.expectEqual(@as(usize, 3), runner.next);
    try testing.expect(mem.find(u8, sink.lines.items, "skipped") == null);
}

test "execute treats a timeout as a failure even with exit code zero" {
    var sink: ListSink = .{ .gpa = testing.allocator };
    defer sink.lines.deinit(testing.allocator);
    var runner: FakeRunner = .{ .exit_codes = &.{ 0, 0, 0 }, .timed_out_at = 0 };
    try testing.expect(!try execute(testJob(true), &runner, &sink));
    try testing.expectEqual(@as(usize, 1), runner.next);
}

test "execute passes when every check passes" {
    var sink: ListSink = .{ .gpa = testing.allocator };
    defer sink.lines.deinit(testing.allocator);
    var runner: FakeRunner = .{ .exit_codes = &.{ 0, 0, 0 } };
    try testing.expect(try execute(testJob(true), &runner, &sink));
}

fn testInputs(lockfile: []const u8) Inputs {
    return .{
        .build_zig_zon = "1",
        .zig_version = "4",
        .node_version = "5",
        .bun_version = "6",
        .package_json_deps = "3",
        .lockfile = lockfile,
        .lockfile_sha256 = "2",
    };
}

test "staleInput names the file that changed" {
    const a = testInputs("frontend/bun.lock");
    try testing.expect(staleInput(a, a) == null);
    var b = a;
    b.build_zig_zon = "9";
    try testing.expectEqualStrings("build.zig.zon", staleInput(a, b).?);
    b = a;
    b.zig_version = "9";
    try testing.expectEqualStrings(".zig-version", staleInput(a, b).?);
    b = a;
    b.node_version = "9";
    try testing.expectEqualStrings(".node-version", staleInput(a, b).?);
    b = a;
    b.bun_version = "9";
    try testing.expectEqualStrings(".bun-version", staleInput(a, b).?);
    b = a;
    b.package_json_deps = "9";
    try testing.expectEqualStrings("frontend/package.json", staleInput(a, b).?);
    b = a;
    b.lockfile_sha256 = "9";
    try testing.expectEqualStrings("frontend/bun.lock", staleInput(a, b).?);
    const npm = testInputs("frontend/package-lock.json");
    b = npm;
    b.lockfile_sha256 = "missing";
    try testing.expectEqualStrings("frontend/package-lock.json", staleInput(npm, b).?);
}

fn writeT(root: i32, rel: [*:0]const u8, text: []const u8) !void {
    const fd = linux.openat(root, rel, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    defer closeFd(@intCast(fd));
    try testing.expectEqual(text.len, linux.write(@intCast(fd), text.ptr, text.len));
}

fn plantSource(root: i32) !void {
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(root, "frontend", 0o755)));
    try writeT(root, "build.zig.zon", ".{}");
    try writeT(root, ".zig-version", "0.17.1\n");
    try writeT(root, ".node-version", "26\n");
    try writeT(root, "frontend/package.json", "{\"dependencies\":{\"a\":\"1\"}}");
    try writeT(root, "frontend/package-lock.json", "{}");
}

test "computeInputs notices a changed toolchain file and treats an absent one as a record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = tmp.dir.handle;
    try plantSource(root);
    var diag: fs.Diag = .{};

    const recorded = try computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag);
    try testing.expectEqualStrings(missing_hash, recorded.bun_version);
    try testing.expect(staleInput(recorded, try computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag)) == null);

    try writeT(root, ".zig-version", "0.18.0\n");
    const changed = try computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag);
    try testing.expectEqualStrings(".zig-version", staleInput(recorded, changed).?);
    try writeT(root, ".zig-version", "0.17.1\n");

    try writeT(root, ".node-version", "27\n");
    try testing.expectEqualStrings(".node-version", staleInput(recorded, try computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag)).?);
    try writeT(root, ".node-version", "26\n");

    // A commit that adds .bun-version asks for a toolchain the image does not have.
    try writeT(root, ".bun-version", "1.5.0\n");
    try testing.expectEqualStrings(".bun-version", staleInput(recorded, try computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag)).?);
}

test "computeInputs refuses an input that is a link and a frontend that is a link" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = tmp.dir.handle;
    try plantSource(root);
    var diag: fs.Diag = .{};

    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlinkat(root, "frontend/package-lock.json", 0)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat("package.json", root, "frontend/package-lock.json")));
    try testing.expectError(error.Unsafe, computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag));
    try testing.expect(mem.find(u8, diag.text(), "src/frontend/package-lock.json") != null);

    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlinkat(root, ".zig-version", 0)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat("/etc/hostname", root, ".zig-version")));
    try testing.expectError(error.Unsafe, computeInputs(testing.allocator, arena, root, "frontend/package-lock.json", &diag));
    try testing.expect(mem.find(u8, diag.text(), "src/.zig-version") != null);
}

test "dependencyDigest ignores scripts and sees dependency changes" {
    const gpa = testing.allocator;
    const base = try dependencyDigest(gpa, "{\"name\":\"a\",\"scripts\":{\"x\":\"1\"},\"dependencies\":{\"svelte\":\"5.0.0\"}}");
    const scripts = try dependencyDigest(gpa, "{\"scripts\":{\"x\":\"2\"},\"name\":\"b\",\"dependencies\":{\"svelte\":\"5.0.0\"}}");
    const bumped = try dependencyDigest(gpa, "{\"dependencies\":{\"svelte\":\"5.0.1\"}}");
    const dev = try dependencyDigest(gpa, "{\"dependencies\":{\"svelte\":\"5.0.0\"},\"devDependencies\":{\"vite\":\"1\"}}");
    try testing.expectEqualSlices(u8, &base, &scripts);
    try testing.expect(!mem.eql(u8, &base, &bumped));
    try testing.expect(!mem.eql(u8, &base, &dev));
    try testing.expectError(error.InvalidJson, dependencyDigest(gpa, "[]"));
    try testing.expectError(error.InvalidJson, dependencyDigest(gpa, "{"));
}

test "buildEnv drops comments and lets fixed values win" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const env = try buildEnv(arena_state.allocator(),
        \\# toolchain
        \\PATH=/opt/zig:/usr/bin
        \\
        \\HOME=/root
        \\bogus
        \\
    , &.{.{ "HOME", "/cache/home" }});
    try testing.expectEqual(@as(usize, 2), env.len);
    try testing.expectEqualStrings("PATH=/opt/zig:/usr/bin", env[0]);
    try testing.expectEqualStrings("HOME=/cache/home", env[1]);
}

/// Runs `body` in a forked child and fails unless it returns without error.
/// `Reaper.init` blocks SIGCHLD and makes the process a subreaper, and the
/// reaper sweeps up every child of the process; the test runner is one process
/// shared by all tests, so those changes stay out of it.
fn inChild(body: *const fn () anyerror!void) !void {
    const pid = linux.fork();
    if (failed(pid)) return error.SkipZigTest;
    if (pid == 0) {
        body() catch linux.exit_group(1);
        linux.exit_group(0);
    }
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(@intCast(pid), &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        try testing.expectEqual(@as(usize, pid), rc);
        break;
    }
    try testing.expect(linux.W.IFEXITED(@bitCast(status)));
    try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(@bitCast(status)));
}

test "runToCompletion reaps an orphan while the check runs and keeps the check's own status" {
    if (!exists("/bin/sh")) return error.SkipZigTest;
    try inChild(orphanBody);
}

fn orphanBody() !void {
    const reaper = try Reaper.init();
    const null_fd = try openPath("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    defer closeFd(null_fd);
    // The inner subshell starts a short-lived process and exits, so that process
    // is orphaned and becomes the agent's child. The check then polls
    // kill(pid, 0), as orchengine's cancel tests do: it only gets ESRCH if the
    // agent reaped the orphan while the check is still running. Exit 7 means it
    // never did; exit 3 means it did, and the check's own status came through.
    const script =
        \\pid=$( (sleep 0.2 >/dev/null 2>&1 & echo $!) )
        \\i=0
        \\while kill -0 "$pid" 2>/dev/null; do
        \\  i=$((i + 1))
        \\  [ "$i" -gt 500 ] && exit 7
        \\  sleep 0.01
        \\done
        \\exit 3
    ;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script };
    const envp = [_:null]?[*:0]const u8{"PATH=/usr/local/bin:/usr/bin:/bin"};
    const outcome = try runToCompletion(reaper, .{
        .argv = &argv,
        .envp = &envp,
        .cwd = "/",
        .cgroup_procs = null,
        .drop_privileges = false,
        .stdin_fd = null_fd,
        .out_fd = 2,
    }, .process_group, 30_000);
    try testing.expectEqual(@as(i32, 3), outcome.exit_code);
    try testing.expect(!outcome.timed_out);
    try testing.expect(outcome.max_rss_kb > 0);
}

test "runToCompletion enforces the timeout and still returns the check's status" {
    if (!exists("/bin/sh")) return error.SkipZigTest;
    try inChild(timeoutBody);
}

fn timeoutBody() !void {
    const reaper = try Reaper.init();
    const null_fd = try openPath("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    defer closeFd(null_fd);
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exec sleep 1000" };
    const envp = [_:null]?[*:0]const u8{"PATH=/usr/local/bin:/usr/bin:/bin"};
    const outcome = try runToCompletion(reaper, .{
        .argv = &argv,
        .envp = &envp,
        .cwd = "/",
        .cgroup_procs = null,
        .drop_privileges = false,
        .stdin_fd = null_fd,
        .out_fd = 2,
    }, .process_group, 200);
    try testing.expect(outcome.timed_out);
    try testing.expectEqual(@as(i32, 128 + 9), outcome.exit_code);
}

test "nestingTooDeep rejects a megabyte of brackets without recursing and ignores brackets in strings" {
    const gpa = testing.allocator;
    const bomb = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(bomb);
    @memset(bomb, '[');
    try testing.expect(nestingTooDeep(bomb));
    try testing.expectError(error.InvalidJson, dependencyDigest(gpa, bomb));
    try testing.expect(!nestingTooDeep("{\"a\":{\"b\":[1,2,{\"c\":\"[[[[[[\"}]}}"));
    var deep: [65]u8 = undefined;
    @memset(&deep, '[');
    try testing.expect(nestingTooDeep(&deep));
    try testing.expect(!nestingTooDeep(deep[0..64]));
}
