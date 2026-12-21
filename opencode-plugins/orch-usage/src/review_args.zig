//! Command-line parsing of `orch-usage review`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const ParseError = error{ UnknownFlag, MissingFlagValue } || Allocator.Error;

pub const Args = struct {
    /// Everything that is not a flag: the subcommand and its operands.
    positional: []const []const u8 = &.{},
    day: ?[]const u8 = null,
    days: ?[]const u8 = null,
    week: ?[]const u8 = null,
    out: ?[]const u8 = null,
    db: ?[]const u8 = null,
    note: ?[]const u8 = null,
    task: ?[]const u8 = null,
    session: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    json: bool = false,
    text: bool = false,
    no_quota: bool = false,
    no_save: bool = false,
    help: bool = false,

    pub fn command(self: Args) []const u8 {
        return if (self.positional.len > 0) self.positional[0] else "report";
    }

    /// The operand at `index` (0 is the command, 1 the subcommand).
    pub fn operand(self: Args, index: usize) ?[]const u8 {
        return if (index < self.positional.len) self.positional[index] else null;
    }
};

const ValueFlag = struct { name: []const u8, field: []const u8 };

const value_flags = [_]ValueFlag{
    .{ .name = "day", .field = "day" },
    .{ .name = "days", .field = "days" },
    .{ .name = "week", .field = "week" },
    .{ .name = "out", .field = "out" },
    .{ .name = "db", .field = "db" },
    .{ .name = "note", .field = "note" },
    .{ .name = "task", .field = "task" },
    .{ .name = "session", .field = "session" },
    .{ .name = "tag", .field = "tag" },
};

const switch_flags = [_]ValueFlag{
    .{ .name = "json", .field = "json" },
    .{ .name = "text", .field = "text" },
    .{ .name = "no-quota", .field = "no_quota" },
    .{ .name = "no-save", .field = "no_save" },
    .{ .name = "help", .field = "help" },
    .{ .name = "h", .field = "help" },
};

fn setValue(args: *Args, name: []const u8, value: []const u8) bool {
    inline for (value_flags) |flag| {
        if (mem.eql(u8, name, flag.name)) {
            @field(args, flag.field) = value;
            return true;
        }
    }
    return false;
}

fn isValueFlag(name: []const u8) bool {
    inline for (value_flags) |flag| {
        if (mem.eql(u8, name, flag.name)) return true;
    }
    return false;
}

fn setSwitch(args: *Args, name: []const u8) bool {
    inline for (switch_flags) |flag| {
        if (mem.eql(u8, name, flag.name)) {
            @field(args, flag.field) = true;
            return true;
        }
    }
    return false;
}

/// `--flag value`, `--flag=value` and switches, anywhere between the operands;
/// `--` ends flag parsing.
pub fn parse(arena: Allocator, argv: []const []const u8) ParseError!Args {
    var args: Args = .{};
    var positional: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (mem.eql(u8, arg, "--")) {
            try positional.appendSlice(arena, argv[index + 1 ..]);
            break;
        }
        if (!mem.startsWith(u8, arg, "--")) {
            try positional.append(arena, arg);
            continue;
        }
        const body = arg[2..];
        if (mem.findScalar(u8, body, '=')) |equals| {
            if (!setValue(&args, body[0..equals], body[equals + 1 ..])) return error.UnknownFlag;
        } else if (!setSwitch(&args, body)) {
            if (!isValueFlag(body)) return error.UnknownFlag;
            index += 1;
            if (index >= argv.len) return error.MissingFlagValue;
            if (!setValue(&args, body, argv[index])) return error.UnknownFlag;
        }
    }
    args.positional = try positional.toOwnedSlice(arena);
    return args;
}

test "flags and operands parse like the TypeScript CLI" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try parse(arena, &.{ "report", "--day", "yesterday", "--json", "--out=/tmp/x.md", "--no-save" });
    try std.testing.expectEqualStrings("report", args.command());
    try std.testing.expectEqualStrings("yesterday", args.day.?);
    try std.testing.expectEqualStrings("/tmp/x.md", args.out.?);
    try std.testing.expect(args.json and args.no_save and !args.text);

    const done = try parse(arena, &.{ "done", "add", "ship", "it", "--tag", "x", "--session", "ses_1" });
    try std.testing.expectEqual(@as(usize, 4), done.positional.len);
    try std.testing.expectEqualStrings("x", done.tag.?);

    try std.testing.expectEqualStrings("report", (try parse(arena, &.{})).command());
    try std.testing.expectError(error.UnknownFlag, parse(arena, &.{"--bogus"}));
    try std.testing.expectError(error.MissingFlagValue, parse(arena, &.{"--days"}));
    const dashed = try parse(arena, &.{ "done", "add", "--", "--literal" });
    try std.testing.expectEqualStrings("--literal", dashed.positional[2]);
}
