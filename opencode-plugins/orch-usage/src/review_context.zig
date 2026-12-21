//! The invocation context shared by the `orch-usage review` command files:
//! the capabilities one run may use, and how problems reach the user.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

/// Everything one invocation may touch; created by `main` and passed down.
pub const Context = struct {
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    now_ms: i64,
    out: *Io.Writer,
    /// Print nothing to stderr (tests).
    quiet: bool = false,
};

pub const UsageError = error{UsageShown};

/// Print a message to stderr (progress and errors never mix into stdout).
pub fn warn(ctx: Context, comptime fmt: []const u8, args: anytype) void {
    if (ctx.quiet) return;
    var buffer: [2048]u8 = undefined;
    var writer = Io.File.stderr().writer(ctx.io, &buffer);
    writer.interface.print(fmt, args) catch return;
    writer.interface.flush() catch return;
}

/// Print `error: <message>` and return `UsageShown`.
pub fn fail(ctx: Context, comptime fmt: []const u8, args: anytype) UsageError {
    warn(ctx, "error: " ++ fmt ++ "\n", args);
    return error.UsageShown;
}
