//! QEMU command line for `ci-run vm`, built as an argument vector: no shell is
//! ever involved, and nothing here can add a network device or a monitor.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const log_port_name = "org.orchengine.log";
pub const result_port_name = "org.orchengine.result";

pub const Config = struct {
    qemu: []const u8,
    sandbox: []const u8,
    cpus: u32,
    /// Host CPU list QEMU is pinned to, for `taskset -c`.
    cpu_set: []const u8,
    memory_mib: u32,
    kernel: []const u8,
    initrd: []const u8,
    root_disk: []const u8,
    job_disk: []const u8,
    cache_disk: []const u8,
    /// Directory for the three FIFOs; see `fifoBase`.
    run_dir: []const u8,
};

pub const Channel = enum { log, result, console };

/// QEMU's `pipe` chardev reads `<base>.in` and writes `<base>.out`.
pub fn fifoBase(arena: Allocator, run_dir: []const u8, channel: Channel) ![]const u8 {
    return arena.print("{s}/{t}", .{ run_dir, channel });
}

/// The host side of the guest-to-host direction of a channel.
pub fn fifoOut(arena: Allocator, run_dir: []const u8, channel: Channel) ![]const u8 {
    return arena.print("{s}/{t}.out", .{ run_dir, channel });
}

pub fn fifoIn(arena: Allocator, run_dir: []const u8, channel: Channel) ![]const u8 {
    return arena.print("{s}/{t}.in", .{ run_dir, channel });
}

/// QEMU option values use ',' as a separator and '' as its escape.
fn escaped(arena: Allocator, value: []const u8) ![]const u8 {
    return mem.replaceOwned(u8, arena, value, ",", ",,");
}

/// Priority, CPU pinning and parent-death protection, in front of QEMU. The
/// signal is delivered by the kernel when `ci-run` dies, even from a SIGKILL.
pub fn wrapperArgv(arena: Allocator, cpu_set: []const u8) ![]const []const u8 {
    const w = [_][]const u8{
        "nice",    "-n",      "10",
        "taskset", "-c",      cpu_set,
        // When memory runs out the guest goes first, not the user's programs.
        "choom",   "-n",      "500",
        "--",      "setpriv", "--pdeathsig",
        "SIGKILL", "--",
    };
    return arena.dupe([]const u8, &w);
}

pub fn buildArgv(arena: Allocator, cfg: Config) ![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, try wrapperArgv(arena, cfg.cpu_set));
    try a.appendSlice(arena, &.{
        cfg.qemu,
        "-name",
        "ci-vm",
        "-machine",
        "q35,accel=kvm",
        "-cpu",
        "host,vmx=off,svm=off",
        "-smp",
        try arena.print("{d}", .{cfg.cpus}),
        "-m",
        try arena.print("{d}", .{cfg.memory_mib}),
        "-nodefaults",
        "-no-user-config",
        "-display",
        "none",
        "-monitor",
        "none",
        "-nic",
        "none",
        "-no-reboot",
        "-sandbox",
        cfg.sandbox,
        "-kernel",
        cfg.kernel,
        "-initrd",
        cfg.initrd,
        "-append",
        "console=ttyS0 root=/dev/vda ro quiet panic=-1",
    });

    const disks = [_]struct { id: []const u8, path: []const u8, readonly: bool }{
        .{ .id = "root", .path = cfg.root_disk, .readonly = true },
        .{ .id = "job", .path = cfg.job_disk, .readonly = true },
        .{ .id = "cache", .path = cfg.cache_disk, .readonly = false },
    };
    for (disks) |d| {
        const drive = try arena.print(
            "if=none,id={s},file={s},format=raw{s}",
            .{ d.id, try escaped(arena, d.path), if (d.readonly) ",readonly=on" else ",discard=unmap,detect-zeroes=unmap" },
        );
        const device = try arena.print("virtio-blk-pci,drive={s},serial={s}", .{ d.id, d.id });
        try a.appendSlice(arena, &.{ "-drive", drive, "-device", device });
    }

    try a.appendSlice(arena, &.{ "-device", "virtio-serial-pci,id=vser" });
    const ports = [_]struct { channel: Channel, name: []const u8 }{
        .{ .channel = .log, .name = log_port_name },
        .{ .channel = .result, .name = result_port_name },
    };
    for (ports) |p| {
        const base = try escaped(arena, try fifoBase(arena, cfg.run_dir, p.channel));
        try a.appendSlice(arena, &.{
            "-chardev",
            try arena.print("pipe,id=ch{t},path={s}", .{ p.channel, base }),
            "-device",
            try arena.print("virtserialport,bus=vser.0,chardev=ch{t},name={s}", .{ p.channel, p.name }),
        });
    }

    const console = try escaped(arena, try fifoBase(arena, cfg.run_dir, .console));
    try a.appendSlice(arena, &.{
        "-chardev",
        try arena.print("pipe,id=chconsole,path={s}", .{console}),
        "-serial",
        "chardev:chconsole",
    });
    return a.items;
}

// ---- tests -------------------------------------------------------------

const test_cfg: Config = .{
    .qemu = "qemu-system-x86_64",
    .sandbox = "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny",
    .cpus = 4,
    .cpu_set = "12-15",
    .memory_mib = 6144,
    .kernel = "/img/vmlinuz",
    .initrd = "/img/initrd.img",
    .root_disk = "/img/root.ext4",
    .job_disk = "/run/job.ext4",
    .cache_disk = "/run/cache.ext4",
    .run_dir = "/run/x",
};

fn indexOfArg(argv: []const []const u8, needle: []const u8) ?usize {
    for (argv, 0..) |a, i| if (mem.eql(u8, a, needle)) return i;
    return null;
}

test "the guest gets no network device and no monitor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = try buildArgv(arena.allocator(), test_cfg);

    const nic = indexOfArg(argv, "-nic").?;
    try std.testing.expectEqualStrings("none", argv[nic + 1]);
    const monitor = indexOfArg(argv, "-monitor").?;
    try std.testing.expectEqualStrings("none", argv[monitor + 1]);
    try std.testing.expect(indexOfArg(argv, "-nodefaults") != null);
    try std.testing.expect(indexOfArg(argv, "-no-reboot") != null);

    const forbidden = [_][]const u8{ "-netdev", "-net", "-qmp", "-vnc", "-spice", "-usb", "-fsdev", "-virtfs" };
    for (argv) |arg| {
        for (forbidden) |f| try std.testing.expect(!mem.eql(u8, arg, f));
        for ([_][]const u8{ "virtio-net", "e1000", "rtl8139", "vmxnet", "socket", "tcp:", "telnet", "virtio-9p", "vhost" }) |bad| {
            try std.testing.expect(mem.find(u8, arg, bad) == null);
        }
    }
}

test "the three disks carry the contract serials and only the cache is writable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = try buildArgv(arena.allocator(), test_cfg);

    var devices: usize = 0;
    for (argv, 0..) |arg, i| {
        if (!mem.eql(u8, arg, "-drive")) continue;
        const spec = argv[i + 1];
        try std.testing.expect(mem.find(u8, spec, "format=raw") != null);
        if (mem.find(u8, spec, "id=cache") != null) {
            try std.testing.expect(mem.find(u8, spec, "readonly") == null);
        } else {
            try std.testing.expect(mem.find(u8, spec, "readonly=on") != null);
        }
        devices += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), devices);
    for ([_][]const u8{ "serial=root", "serial=job", "serial=cache" }) |s| {
        var found = false;
        for (argv) |arg| found = found or (mem.find(u8, arg, s) != null and mem.startsWith(u8, arg, "virtio-blk-pci"));
        try std.testing.expect(found);
    }
}

test "ports, sandbox, limits and the wrapper are present in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = try buildArgv(arena.allocator(), test_cfg);

    try std.testing.expectEqualStrings("nice", argv[0]);
    const taskset = indexOfArg(argv, "taskset").?;
    try std.testing.expectEqualStrings("500", argv[indexOfArg(argv, "choom").? + 2]);
    try std.testing.expectEqualStrings("12-15", argv[taskset + 2]);
    try std.testing.expect(indexOfArg(argv, "--pdeathsig").? < indexOfArg(argv, "qemu-system-x86_64").?);
    try std.testing.expectEqualStrings("host,vmx=off,svm=off", argv[indexOfArg(argv, "-cpu").? + 1]);
    try std.testing.expectEqualStrings(test_cfg.sandbox, argv[indexOfArg(argv, "-sandbox").? + 1]);
    try std.testing.expectEqualStrings("6144", argv[indexOfArg(argv, "-m").? + 1]);
    try std.testing.expectEqualStrings("4", argv[indexOfArg(argv, "-smp").? + 1]);

    var ports: usize = 0;
    for (argv) |arg| {
        if (mem.find(u8, arg, "name=" ++ log_port_name) != null) ports += 1;
        if (mem.find(u8, arg, "name=" ++ result_port_name) != null) ports += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), ports);
}

test "commas in paths are escaped for QEMU" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = test_cfg;
    cfg.cache_disk = "/run/a,b/cache.ext4";
    const argv = try buildArgv(arena.allocator(), cfg);
    var found = false;
    for (argv) |arg| found = found or mem.find(u8, arg, "file=/run/a,,b/cache.ext4") != null;
    try std.testing.expect(found);
}
