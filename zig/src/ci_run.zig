//! `ci-run`: runs OrchEngine CI checks for one commit in a throwaway VM.
//!
//! `ci-run vm` copies the commit's files onto a read-only disk, boots the guest
//! image under QEMU/KVM with no network, and reports each check's result and
//! time. The VM, its disks and its processes are gone when the command ends.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const checks_mod = @import("ci_checks.zig");
const args_mod = @import("ci_vm_args.zig");
const exec = @import("ci_vm_exec.zig");
const lane_mod = @import("ci_vm_lane.zig");
const log_mod = @import("ci_vm_log.zig");
const proto = @import("ci_vm_protocol.zig");
const qemu = @import("ci_vm_qemu.zig");
const report_mod = @import("ci_vm_report.zig");
const session = @import("ci_vm_session.zig");
const source = @import("ci_vm_source.zig");
const state_mod = @import("ci_vm_state.zig");
const sys = @import("ci_vm_sys.zig");
const tree_mod = @import("ci_vm_tree.zig");

const top_usage =
    \\usage: ci-run vm [options]     run CI checks for a commit in a throwaway VM
    \\       ci-run vm --help        show the options
    \\
;

/// Write end of the self-pipe the signal handler pokes; -1 until installed.
var interrupt_write_fd: std.atomic.Value(i32) = .init(-1);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    const fd = interrupt_write_fd.load(.monotonic);
    if (fd >= 0) _ = std.os.linux.write(fd, "x", 1);
}

fn installSignalHandlers() !sys.Fd {
    const p = try sys.pipe();
    interrupt_write_fd.store(p.write, .monotonic);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.HUP, &act, null);
    return p.read;
}

fn printText(io: std.Io, text: []const u8) void {
    std.Io.File.writeStreamingAll(.stdout(), io, text) catch |err| std.log.warn("cannot write to standard output: {t}", .{err});
}

/// A usage mistake: what is wrong, and where the options are listed.
fn usageError(comptime fmt: []const u8, args: anytype) u8 {
    std.log.err(fmt, args);
    std.log.err("run 'ci-run vm --help' for the options", .{});
    return report_mod.exit_usage;
}

pub fn main(init: std.process.Init) !void {
    // Before anything opens a descriptor that could take a closed one's number.
    sys.fillClosedStdio();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) std.process.exit(usageError("missing command\n{s}", .{top_usage}));
    if (mem.eql(u8, args[1], "-h") or mem.eql(u8, args[1], "--help")) return printText(init.io, top_usage);
    if (!mem.eql(u8, args[1], "vm")) std.process.exit(usageError("unknown command '{s}'\n{s}", .{ args[1], top_usage }));

    const parsed = try args_mod.parse(arena, args[2..]);
    const options = switch (parsed) {
        .help => return printText(init.io, args_mod.usage),
        .usage_error => |msg| std.process.exit(usageError("{s}", .{msg})),
        .run => |o| o,
    };

    const code = runVm(init, arena, options) catch |err| blk: {
        std.log.err("infrastructure failure: {t}", .{err});
        break :blk report_mod.exit_infrastructure;
    };
    std.process.exit(code);
}

const Paths = struct {
    state: []const u8,
    image: []const u8,
    repo: []const u8,
};

fn resolvePaths(init: std.process.Init, arena: Allocator, o: args_mod.Options) !Paths {
    const io = init.io;
    const cwd = try std.process.currentPathAlloc(io, arena);
    const state_raw = o.state orelse blk: {
        const home = init.environ_map.get("HOME") orelse {
            std.log.err("HOME is not set; pass --state", .{});
            return error.NoHome;
        };
        break :blk try arena.print("{s}/.cache/orchengine-ci", .{home});
    };
    const state = try std.Io.Dir.path.resolve(arena, &.{ cwd, state_raw });
    const image_raw = o.image orelse try arena.print("{s}/image", .{state});
    return .{
        .state = state,
        .image = try std.Io.Dir.path.resolve(arena, &.{ cwd, image_raw }),
        .repo = try std.Io.Dir.path.resolve(arena, &.{ cwd, o.repo }),
    };
}

const Image = struct {
    kernel: []const u8,
    initrd: []const u8,
    root: []const u8,
    digest: []const u8,
    /// The orchengine-tools commit the image's `orche` was built from; null
    /// when the manifest does not give one.
    tools_ref: ?[]const u8,
};

const Manifest = struct {
    version: u32,
    digest: []const u8,
    tools_ref: ?[]const u8 = null,
};

fn loadImage(io: std.Io, arena: Allocator, dir: []const u8) !Image {
    const cwd = std.Io.Dir.cwd();
    const manifest_path = try arena.print("{s}/manifest.json", .{dir});
    const text = cwd.readFileAlloc(io, manifest_path, arena, .limited(64 * 1024)) catch |err| {
        std.log.err("cannot read {s}: {t}", .{ manifest_path, err });
        return error.BadImage;
    };
    const manifest = std.json.parseFromSliceLeaky(Manifest, arena, text, .{ .ignore_unknown_fields = true }) catch {
        std.log.err("{s} is not a valid image manifest", .{manifest_path});
        return error.BadImage;
    };
    if (manifest.version != 1 or manifest.digest.len == 0 or manifest.digest.len > 128) {
        std.log.err("{s}: unsupported manifest (version {d})", .{ manifest_path, manifest.version });
        return error.BadImage;
    }
    const tools_ref = if (manifest.tools_ref) |t| (if (args_mod.validCommit(t)) t else null) else null;
    var img: Image = .{
        .kernel = try arena.print("{s}/vmlinuz", .{dir}),
        .initrd = try arena.print("{s}/initrd.img", .{dir}),
        .root = try arena.print("{s}/root.ext4", .{dir}),
        .digest = try arena.dupe(u8, manifest.digest),
        .tools_ref = tools_ref,
    };
    for ([_][]const u8{ img.kernel, img.initrd, img.root }) |p| {
        const st = cwd.statFile(io, p, .{}) catch |err| {
            std.log.err("image file {s}: {t}", .{ p, err });
            return error.BadImage;
        };
        if (st.kind != .file) {
            std.log.err("image file {s} is not a regular file", .{p});
            return error.BadImage;
        }
    }
    img.digest = try arena.dupe(u8, manifest.digest);
    return img;
}

fn elapsed(start: u64) u64 {
    return sys.monotonicMs() - start;
}

/// Everything one run shares between its steps.
const Run = struct {
    io: std.Io,
    arena: Allocator,
    o: args_mod.Options,
    paths: Paths,
    tool: exec.Tool,
    selected: []const checks_mod.Check,
    image: Image,
    t_start: u64,
    /// `<state>/results/<id>-<sha>-<tier>`, without extension.
    stem: []const u8,
    job_dir: []const u8,
};

/// A commit that is compared with the image or the rules and refused before
/// any VM starts. The JSON report carries `kind`, so that a scheduler can tell
/// it from a failure worth retrying; the exit status is still 75.
fn refuse(run: *const Run, kind: []const u8, detail: []const u8) !u8 {
    const results = try run.arena.alloc(proto.CheckResult, run.selected.len);
    for (run.selected, results) |c, *r| r.* = .{ .name = c.name };
    const rep: report_mod.Report = .{
        .commit = run.o.commit,
        .tier = @tagName(run.o.tier),
        .lane = run.o.cache,
        .cold = run.o.cold,
        .image_digest = run.image.digest,
        .outcome = .infrastructure,
        .infra_kind = kind,
        .infra_detail = detail,
        .cache_promoted = false,
        .cache_detail = "no VM was started",
        .checks = results,
        .prepare_ms = elapsed(run.t_start),
        .boot_ms = 0,
        .run_ms = 0,
        .shutdown_ms = 0,
        .total_ms = elapsed(run.t_start),
    };
    std.log.err("commit {s} cannot be run ({s}): {s}", .{ run.o.commit[0..12], kind, detail });
    writeJsonReport(run.io, run.arena, run.stem, rep) catch |err| std.log.err("cannot write the JSON report: {t}", .{err});
    return rep.exitCode();
}

fn describeRejection(arena: Allocator, r: tree_mod.Rejection) ![]const u8 {
    return arena.print("{s}: {s}", .{ r.path, r.reason });
}

const Refusal = struct { kind: []const u8, detail: []const u8 };

/// The image's `orche` and the commit's CI must come from the same
/// orchengine-tools commit, or the checks would run other tooling than CI does.
/// This catches an image that is out of date, not a hostile commit: the VM runs
/// the image's own tools whatever the commit's workflow says.
fn toolsMismatch(run: *const Run, tree: source.Tree) !?Refusal {
    const arena = run.arena;
    const wanted = blk: {
        const entry = source.findEntry(tree, ".github/workflows/ci.yml") orelse break :blk null;
        if (entry.kind != .file and entry.kind != .executable) break :blk null;
        const text = source.readBlob(run.tool, run.paths.repo, entry.object, 1 << 20) catch |err| switch (err) {
            error.Interrupted, error.OutOfMemory => |e| return e,
            else => return .{
                .kind = report_mod.kind_refused_commit,
                .detail = ".github/workflows/ci.yml is larger than 1 MiB or cannot be read, so the tools it pins cannot be told",
            },
        };
        break :blk checks_mod.pinnedToolsRef(text);
    };
    if (wanted != null and run.image.tools_ref != null and mem.eql(u8, wanted.?, run.image.tools_ref.?)) return null;
    return .{ .kind = report_mod.kind_tools_mismatch, .detail = try arena.print(
        "the commit pins orchengine-tools {s} (ORCHENGINE_TOOLS_REF in .github/workflows/ci.yml) but the image's orche was built from {s} (tools_ref in manifest.json)",
        .{ wanted orelse "(not set exactly once, as a plain 40-hex key under the top-level env:)", run.image.tools_ref orelse "(missing)" },
    ) };
}

fn runVm(init: std.process.Init, arena: Allocator, o: args_mod.Options) !u8 {
    const io = init.io;
    const t_start = sys.monotonicMs();
    // First of all: from here on an interrupt ends whatever is running.
    const intr_fd = try installSignalHandlers();
    const paths = try resolvePaths(init, arena, o);
    const selected = try args_mod.selectChecks(arena, o);
    if (selected.len == 0) {
        std.log.err("no checks selected", .{});
        return report_mod.exit_usage;
    }
    var env = try exec.toolEnviron(arena, init.environ_map);
    const tool: exec.Tool = .{ .io = io, .arena = arena, .env = &env, .interrupt_fd = intr_fd };

    const image = loadImage(io, arena, paths.image) catch return report_mod.exit_infrastructure;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, paths.state);
    var why_low: []const u8 = "";
    state_mod.requireFree(arena, paths.state, o.min_free_gib, &why_low) catch |err| switch (err) {
        error.LowDiskSpace => {
            std.log.err("{s}", .{why_low});
            return report_mod.exit_infrastructure;
        },
        else => return err,
    };
    // Into a fixed buffer: /proc files report a size of 0, which `readFileAlloc` takes for empty.
    const meminfo = cwd.readFile(io, "/proc/meminfo", try arena.alloc(u8, 16 * 1024)) catch "";
    state_mod.requireMemory(arena, meminfo, o.memory_mib, o.min_spare_memory_mib, &why_low) catch |err| switch (err) {
        error.LowMemory => {
            std.log.err("{s}", .{why_low});
            return report_mod.exit_infrastructure;
        },
        else => return err,
    };
    const results_dir = try arena.print("{s}/results", .{paths.state});
    try cwd.createDirPath(io, results_dir);
    state_mod.pruneResults(io, arena, results_dir, o.keep_results - 1);

    var lane = lane_mod.Lane.acquire(io, arena, paths.state, o.cache) catch |err| switch (err) {
        error.LaneBusy => {
            std.log.err("cache lane '{s}' is in use by another job; choose another --cache or wait", .{o.cache});
            return report_mod.exit_infrastructure;
        },
        else => return err,
    };
    defer lane.release();

    const run_id = try arena.print("{d}-{d}", .{ std.Io.Clock.real.now(io).toMilliseconds(), std.os.linux.getpid() });
    const job_dir = try lane.jobDir(arena, run_id);
    // The disks are always removed, whatever happens below, an interrupt included.
    defer cwd.deleteTree(io, job_dir) catch |err| std.log.warn("cannot remove {s}: {t}", .{ job_dir, err });
    const run: Run = .{
        .io = io,
        .arena = arena,
        .o = o,
        .paths = paths,
        .tool = tool,
        .selected = selected,
        .image = image,
        .t_start = t_start,
        .stem = try arena.print("{s}/{s}-{s}-{s}", .{ results_dir, run_id, o.commit[0..12], @tagName(o.tier) }),
        .job_dir = job_dir,
    };

    const step = prepare(&run, &lane) catch |err| switch (err) {
        error.Interrupted => {
            std.log.err("interrupted while preparing the job; nothing was started", .{});
            return report_mod.exit_infrastructure;
        },
        else => return err,
    };
    return switch (step) {
        .finished => |code| code,
        .ready => |p| try boot(&run, &lane, p, intr_fd),
    };
}

const Prepared = struct {
    cache_disk: []const u8,
    argv: []const []const u8,
    prepare_ms: u64,
};

const Step = union(enum) {
    /// The run ends here with this exit status.
    finished: u8,
    ready: Prepared,
};

/// Lists, checks and stages the commit, and makes the two disks.
fn prepare(run: *const Run, lane: *const lane_mod.Lane) !Step {
    const arena = run.arena;
    const o = run.o;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(run.io, run.job_dir);
    const stage = try arena.print("{s}/stage", .{run.job_dir});
    const scratch = try arena.print("{s}/scratch", .{run.job_dir});
    const run_dir = try arena.print("{s}/run", .{run.job_dir});
    try cwd.createDirPath(run.io, run_dir);

    std.log.info("preparing {s} ({s}, {d} checks)", .{ o.commit[0..12], @tagName(o.tier), run.selected.len });
    var rejected: ?tree_mod.Rejection = null;
    const tree = source.listTree(run.tool, run.paths.repo, o.commit, &rejected) catch |err| switch (err) {
        error.RejectedTree => return .{ .finished = try refuse(run, report_mod.kind_refused_commit, try describeRejection(arena, rejected.?)) },
        error.BadCommit => return .{ .finished = report_mod.exit_usage },
        error.Interrupted => return error.Interrupted,
        else => {
            std.log.err("cannot read the commit: {t}", .{err});
            return .{ .finished = report_mod.exit_infrastructure };
        },
    };
    if (try toolsMismatch(run, tree)) |r| return .{ .finished = try refuse(run, r.kind, r.detail) };

    source.stageTree(run.tool, .{
        .repo = run.paths.repo,
        .stage = stage,
        .scratch = scratch,
        .checks = run.selected,
        .stop_on_failure = !o.keep_going,
    }, tree) catch |err| switch (err) {
        error.Interrupted => return error.Interrupted,
        else => {
            std.log.err("cannot prepare the source: {t}", .{err});
            return .{ .finished = report_mod.exit_infrastructure };
        },
    };
    const job_disk = try arena.print("{s}/job.ext4", .{run.job_dir});
    const size = source.diskSizeBytes(tree.total_bytes, tree.entries.len, tree.dirs, checks_mod.anyNeedsGit(run.selected));
    source.buildExt4(run.tool, stage, job_disk, size, "job") catch |err| switch (err) {
        error.Interrupted => return error.Interrupted,
        else => {
            std.log.err("cannot build the job disk: {t}", .{err});
            return .{ .finished = report_mod.exit_infrastructure };
        },
    };
    cwd.deleteTree(run.io, stage) catch |err| std.log.warn("cannot remove {s}: {t}", .{ stage, err });
    cwd.deleteTree(run.io, scratch) catch |err| std.log.warn("cannot remove {s}: {t}", .{ scratch, err });
    const cache_disk = lane.cloneFor(run.tool, run.job_dir, o.cold) catch |err| switch (err) {
        error.Interrupted => return error.Interrupted,
        error.ReflinkUnsupported => {
            std.log.err("the filesystem of {s} does not support reflinks; the cache lane needs btrfs or xfs", .{run.paths.state});
            return .{ .finished = report_mod.exit_infrastructure };
        },
        else => {
            std.log.err("cannot prepare the cache disk: {t}", .{err});
            return .{ .finished = report_mod.exit_infrastructure };
        },
    };
    if (run.tool.interrupted()) return error.Interrupted;

    return .{ .ready = .{
        .cache_disk = cache_disk,
        .prepare_ms = elapsed(run.t_start),
        .argv = try qemu.buildArgv(arena, .{
            .qemu = o.qemu,
            .sandbox = o.qemu_sandbox,
            .cpus = o.cpus,
            .cpu_set = o.cpu_set.?,
            .memory_mib = o.memory_mib,
            .kernel = run.image.kernel,
            .initrd = run.image.initrd,
            .root_disk = run.image.root,
            .job_disk = job_disk,
            .cache_disk = cache_disk,
            .run_dir = run_dir,
        }),
    } };
}

fn boot(run: *const Run, lane: *const lane_mod.Lane, p: Prepared, intr_fd: sys.Fd) !u8 {
    const arena = run.arena;
    const o = run.o;
    const io = run.io;
    const names = try arena.alloc([]const u8, run.selected.len);
    const timeouts = try arena.alloc(u64, run.selected.len);
    const results = try arena.alloc(proto.CheckResult, run.selected.len);
    for (run.selected, names, timeouts) |c, *n, *t| {
        n.* = c.name;
        t.* = @as(u64, c.timeout_seconds) * 1000;
    }
    var protocol = proto.Protocol.init(names, results, !o.keep_going);
    protocol.timeouts_ms = timeouts;

    const log_path = try arena.print("{s}.log", .{run.stem});
    var log_file = try std.Io.Dir.cwd().createFile(io, log_path, .{});
    defer log_file.close(io);
    var file_buf: [8192]u8 = undefined;
    var file_writer = log_file.writer(io, &file_buf);
    // The terminal is never waited for: when it stops accepting output, output
    // is dropped (and counted) so deadlines and interrupts keep working.
    var term_buf: [8192]u8 = undefined;
    var terminal = log_mod.Terminal.init(std.Io.File.stdout().handle, &term_buf);
    defer terminal.deinit();
    var sink: log_mod.LogSink = .{ .file = &file_writer.interface, .terminal = &terminal.interface };

    // QEMU gets PATH and nothing else of the caller's environment.
    var qemu_env = std.process.Environ.Map.init(arena);
    if (run.tool.env.get("PATH")) |path| try qemu_env.put("PATH", path);

    std.log.info("booting the VM (prepared in {d}ms); log: {s}", .{ p.prepare_ms, log_path });
    const result = session.run(io, arena, .{
        .argv = p.argv,
        .run_dir = try arena.print("{s}/run", .{run.job_dir}),
        .environ = &qemu_env,
        .expected_image = run.image.digest,
        .protocol = &protocol,
        .log = &sink,
        .overall_timeout_ms = checks_mod.totalTimeoutSeconds(run.selected, 600) * 1000,
        .interrupt_fd = intr_fd,
        .disk = if (o.min_free_gib == 0) null else .{
            .path = run.paths.state,
            .min_free_bytes = state_mod.runningFloorBytes(o.min_free_gib),
        },
    });
    sink.flush();

    const settled = lane.settle(io, p.cache_disk, .{
        .guest_done = result.guestDone(),
        .qemu_exit_zero = result.qemu_exit_zero,
        .killed_by_host = result.killed_by_host,
    });
    const cache = cacheNote(settled);
    if (cache.problem) std.log.err("{s}", .{cache.detail});

    const outcome = report_mod.classify(result.kind, &protocol);
    if (outcome == .infrastructure) reportDiagnostics(arena, &sink, result);
    sink.flush();
    if (sink.write_errors > 0) {
        std.log.warn("{d} writes to {s} failed (a full disk?); the log is incomplete", .{ sink.write_errors, log_path });
    }

    const ready = result.ready_ms orelse result.exit_ms;
    const done = result.done_ms orelse result.exit_ms;
    const rep: report_mod.Report = .{
        .commit = o.commit,
        .tier = @tagName(o.tier),
        .lane = o.cache,
        .cold = o.cold,
        .image_digest = run.image.digest,
        .outcome = outcome,
        .infra_kind = report_mod.kindName(result.kind),
        .infra_detail = result.detail,
        .cache_promoted = cache.promoted,
        .cache_detail = if (cache.problem) cache.detail else "",
        .log_write_errors = sink.write_errors,
        .checks = protocol.results,
        .prepare_ms = p.prepare_ms,
        .boot_ms = ready,
        .run_ms = done - ready,
        .shutdown_ms = result.exit_ms - done,
        .total_ms = elapsed(run.t_start),
    };
    const stdout = &terminal.interface;
    stdout.writeByte('\n') catch |err| std.log.warn("cannot write the report: {t}", .{err});
    report_mod.writeTable(stdout, rep) catch |err| std.log.warn("cannot write the report: {t}", .{err});
    stdout.flush() catch |err| std.log.warn("cannot write the report: {t}", .{err});
    if (terminal.dropped_bytes > 0) {
        std.log.warn("{d} bytes of terminal output were dropped because the terminal was not accepting them; {s} has everything", .{ terminal.dropped_bytes, log_path });
    }
    writeJsonReport(io, arena, run.stem, rep) catch |err| std.log.err("cannot write the JSON report: {t}", .{err});
    return rep.exitCode();
}

const CacheNote = struct { promoted: bool, problem: bool, detail: []const u8 };

fn cacheNote(settled: lane_mod.Settled) CacheNote {
    return switch (settled) {
        .promoted => .{ .promoted = true, .problem = false, .detail = "" },
        .kept => .{ .promoted = false, .problem = false, .detail = "" },
        .failed => .{ .promoted = false, .problem = true, .detail = "the cache could not be written to its lane; the lane keeps its previous content" },
        .unclean => .{ .promoted = false, .problem = true, .detail = "the guest left the cache mid-write; the lane keeps its previous content" },
        .replaced_not_durable => .{
            .promoted = true,
            .problem = true,
            .detail = "the lane was replaced, but flushing its directory failed; after a power loss the previous content may return",
        },
    };
}

fn reportDiagnostics(arena: Allocator, sink: *log_mod.LogSink, r: session.Result) void {
    const parts = [_]struct { title: []const u8, text: []const u8 }{
        .{ .title = "QEMU said", .text = r.qemu_stderr },
        .{ .title = "guest console (tail)", .text = r.console },
    };
    for (parts) |part| {
        if (part.text.len == 0) continue;
        const clean = log_mod.sanitizedLines(arena, part.text) catch |err| {
            std.log.warn("cannot show {s}: {t}", .{ part.title, err });
            continue;
        };
        std.log.err("{s}:\n{s}", .{ part.title, mem.trim(u8, clean, "\n") });
        sink.note(part.title, part.text);
    }
}

fn writeJsonReport(io: std.Io, arena: Allocator, stem: []const u8, rep: report_mod.Report) !void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try report_mod.writeJson(&aw.writer, rep);
    const final = try arena.print("{s}.json", .{stem});
    const tmp = try arena.print("{s}.json.tmp", .{stem});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = aw.written() });
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), final, io);
    std.log.info("report: {s}", .{final});
}
