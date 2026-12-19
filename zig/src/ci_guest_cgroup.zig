//! Resource and containment policy of the CI guest agent: how much memory the
//! checks may use together, how big the in-memory filesystems are, and how a
//! check's cgroup is emptied. Pure functions, so the numbers and the
//! fail-closed rules are unit tested without a VM.
//!
//! All checks run below one parent cgroup. The memory limit sits on that parent
//! because the kernel charges a tmpfs page to the cgroup of the process that
//! wrote it, and when a check's own cgroup is removed the charge moves to its
//! parent. A limit on each check would therefore stop counting a check's tmpfs
//! files the moment its cgroup went away, and a later check would start with
//! less memory than it was promised.

const std = @import("std");
const mem = std.mem;

const mib: u64 = 1024 * 1024;

/// Memory kept out of the checks' reach: the agent, the kernel's own
/// allocations that no cgroup is charged for, and the initrd root's tmpfs.
const reserve_floor_mib: u64 = 512;

/// What the guest hands to checks, derived from the RAM the kernel reports.
pub const Budget = struct {
    /// `memory.max` of the parent cgroup: RAM minus the reserve.
    memory_max: u64,
    /// `pids.max` of the parent cgroup. Threads count, so this is generous for
    /// Chromium and the Zig and Node thread pools, and still far below the
    /// kernel's pid space, so a fork bomb stops at the cgroup.
    pids_max: u32,
    /// Sizes of the tmpfs mounts, in MiB. Their sum stays under `memory_max`
    /// with room left for processes, so filling them is stopped by the cgroup's
    /// OOM kill and never reaches the guest-wide OOM killer.
    work_mib: u64,
    tmp_mib: u64,
    shm_mib: u64,
};

pub const pids_limit: u32 = 4096;

/// 6 GiB guest: MemTotal is about 5.8 GiB, so checks get about 5.2 GiB and the
/// tmpfs mounts about 2.0 GiB (`/work`), 1.1 GiB (`/tmp`) and 0.6 GiB
/// (`/dev/shm`), 3.7 GiB together at their caps. A full tmpfs set still leaves
/// 1.5 GiB for processes; the real checks need far less in `/work` (the source is
/// tens of MiB, a debug build about 120 MiB), and their memory goes to the Zig
/// compiler, test binaries and Chromium, which the cgroup does not restrict
/// below what the VM has anyway.
pub fn budgetFor(mem_total_kib: u64) Budget {
    const total = mem_total_kib * 1024;
    const reserve = @max(reserve_floor_mib * mib, total / 10);
    const max = if (total > reserve * 2) total - reserve else total / 2;
    const total_mib = total / mib;
    return .{
        .memory_max = max / mib * mib,
        .pids_max = pids_limit,
        .work_mib = total_mib * 35 / 100,
        .tmp_mib = total_mib * 20 / 100,
        .shm_mib = total_mib * 10 / 100,
    };
}

/// The checks' memory limit once `used` bytes of tmpfs are held by the agent.
/// The agent copies the job's source into /work in its own cgroup, so those
/// pages are charged outside `checks`; the limit shrinks by their size, so that
/// the checks at their limit and the copy still fit in RAM. Never below half of
/// the limit: a source tree that large fails its job on /work's size anyway.
pub fn memoryAfterCopy(memory_max: u64, used: u64) u64 {
    const floor = memory_max / 2;
    const left = if (used >= memory_max) 0 else memory_max - used;
    return @max(left, floor) / mib * mib;
}

/// `MemTotal` of /proc/meminfo, in KiB.
pub fn parseMemTotalKib(meminfo: []const u8) ?u64 {
    var lines = mem.splitScalar(u8, meminfo, '\n');
    while (lines.next()) |line| {
        if (!mem.startsWith(u8, line, "MemTotal:")) continue;
        const rest = mem.trim(u8, line["MemTotal:".len..], " \t");
        const end = mem.findScalar(u8, rest, ' ') orelse rest.len;
        return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
    }
    return null;
}

/// The `populated` flag of a cgroup's `cgroup.events`; null when it is missing
/// or not 0 or 1.
pub fn populated(events: []const u8) ?bool {
    var lines = mem.splitScalar(u8, events, '\n');
    while (lines.next()) |line| {
        if (!mem.startsWith(u8, line, "populated ")) continue;
        const value = mem.trim(u8, line["populated ".len..], " \t\r");
        if (mem.eql(u8, value, "0")) return false;
        if (mem.eql(u8, value, "1")) return true;
        return null;
    }
    return null;
}

pub const ContainError = error{
    /// Writing `cgroup.kill` failed: the check's processes may still run.
    KillFailed,
    /// `cgroup.events` could not be read or understood.
    EventsUnreadable,
    /// The cgroup still held processes after the bounded wait.
    NotEmpty,
};

/// Kills every process of a cgroup and waits, for a bounded time, until none
/// is left. `source` provides `kill() !void`, `populated() !bool` and `pause() void`.
/// Any failure is an error: the caller must not report the check's result.
pub fn terminate(source: anytype, max_polls: u32) ContainError!void {
    source.kill() catch return error.KillFailed;
    var polls: u32 = 0;
    while (true) {
        const alive = source.populated() catch return error.EventsUnreadable;
        if (!alive) return;
        if (polls >= max_polls) return error.NotEmpty;
        polls += 1;
        source.pause();
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "budgetFor sizes a 6 GiB guest and keeps tmpfs under the memory limit" {
    const kib: u64 = 6015000; // MemTotal of a 6144 MiB QEMU guest, about 5.74 GiB
    const b = budgetFor(kib);
    const total = kib * 1024;
    try testing.expect(b.memory_max < total);
    try testing.expect(total - b.memory_max >= reserve_floor_mib * mib);
    const tmpfs = (b.work_mib + b.tmp_mib + b.shm_mib) * mib;
    try testing.expect(tmpfs < b.memory_max);
    // Room is left for processes even when every tmpfs is full.
    try testing.expect(b.memory_max - tmpfs >= 1024 * mib);
    // A real debug build and a 1 GiB source tree both fit in /work.
    try testing.expect(b.work_mib >= 2000);
    try testing.expect(b.shm_mib >= 512);
}

test "memoryAfterCopy subtracts the copy and keeps half the limit at least" {
    try testing.expectEqual(@as(u64, 4096 * mib), memoryAfterCopy(5000 * mib, 904 * mib));
    try testing.expectEqual(@as(u64, 2500 * mib), memoryAfterCopy(5000 * mib, 4900 * mib));
    try testing.expectEqual(@as(u64, 2500 * mib), memoryAfterCopy(5000 * mib, 9000 * mib));
    try testing.expectEqual(@as(u64, 5000 * mib), memoryAfterCopy(5000 * mib, 0));
}

test "budgetFor stays sane for tiny and huge guests" {
    const small = budgetFor(256 * 1024);
    try testing.expect(small.memory_max <= 256 * mib);
    try testing.expect(small.memory_max > 0);
    const big = budgetFor(64 * 1024 * 1024);
    try testing.expect(big.memory_max < 64 * 1024 * mib);
    try testing.expect((big.work_mib + big.tmp_mib + big.shm_mib) * mib < big.memory_max);
}

test "parseMemTotalKib reads /proc/meminfo" {
    try testing.expectEqual(@as(?u64, 6015000), parseMemTotalKib("MemTotal:        6015000 kB\nMemFree: 1 kB\n"));
    try testing.expectEqual(@as(?u64, null), parseMemTotalKib("MemFree: 1 kB\n"));
    try testing.expectEqual(@as(?u64, null), parseMemTotalKib("MemTotal: lots kB\n"));
}

test "populated reads cgroup.events" {
    try testing.expectEqual(@as(?bool, false), populated("populated 0\nfrozen 0\n"));
    try testing.expectEqual(@as(?bool, true), populated("populated 1\nfrozen 0\n"));
    try testing.expectEqual(@as(?bool, null), populated("frozen 0\n"));
    try testing.expectEqual(@as(?bool, null), populated("populated 2\n"));
    try testing.expectEqual(@as(?bool, null), populated(""));
}

const FakeCgroup = struct {
    kill_ok: bool = true,
    events_ok: bool = true,
    /// Polls that still report processes before the cgroup empties; null never empties.
    busy_polls: ?u32 = 0,
    killed: bool = false,
    polls: u32 = 0,
    pauses: u32 = 0,

    fn kill(self: *FakeCgroup) !void {
        self.killed = true;
        if (!self.kill_ok) return error.Syscall;
    }

    fn populated(self: *FakeCgroup) !bool {
        self.polls += 1;
        if (!self.events_ok) return error.Syscall;
        const busy = self.busy_polls orelse return true;
        return self.polls <= busy;
    }

    fn pause(self: *FakeCgroup) void {
        self.pauses += 1;
    }
};

test "terminate returns once the cgroup is empty" {
    var cg: FakeCgroup = .{ .busy_polls = 3 };
    try terminate(&cg, 10);
    try testing.expect(cg.killed);
    try testing.expectEqual(@as(u32, 4), cg.polls);
    try testing.expectEqual(@as(u32, 3), cg.pauses);
}

test "terminate fails closed when the kill write fails" {
    var cg: FakeCgroup = .{ .kill_ok = false };
    try testing.expectError(error.KillFailed, terminate(&cg, 10));
    try testing.expectEqual(@as(u32, 0), cg.polls);
}

test "terminate fails closed when the cgroup never empties" {
    var cg: FakeCgroup = .{ .busy_polls = null };
    try testing.expectError(error.NotEmpty, terminate(&cg, 5));
    try testing.expectEqual(@as(u32, 6), cg.polls);
    try testing.expectEqual(@as(u32, 5), cg.pauses);
}

test "terminate fails closed when cgroup.events cannot be read" {
    var cg: FakeCgroup = .{ .events_ok = false };
    try testing.expectError(error.EventsUnreadable, terminate(&cg, 5));
}
