//! Rework signals of one session's tool calls: reads repeated without an edit
//! in between, repeated shell commands, retries after a failure, edit counts.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_data = @import("review_data.zig");
const review_format = @import("review_format.zig");

pub const Rework = struct {
    redundant_reads: u32 = 0,
    repeated_commands: u32 = 0,
    failed_command_retries: u32 = 0,
    edited_files: u32 = 0,
    most_edited_file: ?[]const u8 = null,
    most_edited_file_count: u32 = 0,
};

const CommandStats = struct { total: u32 = 0, failures: u32 = 0, retries: u32 = 0 };

/// `path|offset|limit`: the identity of one read, as the TypeScript review had it.
pub fn readKey(arena: Allocator, tool: review_data.ToolCall) Allocator.Error![]const u8 {
    return arena.print("{s}|{d}|{d}", .{ tool.path, tool.offset orelse 0, tool.limit orelse 0 });
}

/// `tools` must be in time order.
pub fn count(arena: Allocator, tools: []const review_data.ToolCall) Allocator.Error!Rework {
    var last_read: std.StringHashMapUnmanaged(i64) = .empty;
    var last_edit: std.StringHashMapUnmanaged(i64) = .empty;
    var commands: std.array_hash_map.String(CommandStats) = .empty;
    var edits: std.array_hash_map.String(u32) = .empty;
    var result: Rework = .{};
    for (tools) |tool| {
        if (mem.eql(u8, tool.name, "read")) {
            if (tool.path.len > 0) try noteRead(arena, &last_read, &last_edit, tool, &result.redundant_reads);
        } else if (mem.eql(u8, tool.name, "edit") or mem.eql(u8, tool.name, "write")) {
            if (tool.path.len > 0) try noteEdit(arena, &last_edit, &edits, tool);
        } else if (tool.isShell()) {
            try noteCommand(arena, &commands, tool);
        }
    }
    for (commands.values()) |stats| {
        if (stats.total > 1) result.repeated_commands += stats.total - 1;
        result.failed_command_retries += stats.retries;
    }
    result.edited_files = @intCast(edits.count());
    for (edits.keys(), edits.values()) |path, edit_count| {
        if (edit_count > result.most_edited_file_count) {
            result.most_edited_file = path;
            result.most_edited_file_count = edit_count;
        }
    }
    return result;
}

fn noteRead(
    arena: Allocator,
    last_read: *std.StringHashMapUnmanaged(i64),
    last_edit: *const std.StringHashMapUnmanaged(i64),
    tool: review_data.ToolCall,
    redundant: *u32,
) Allocator.Error!void {
    const key = try readKey(arena, tool);
    if (last_read.get(key)) |previous| {
        const edited_at = last_edit.get(tool.path);
        if (edited_at == null or edited_at.? <= previous) redundant.* += 1;
    }
    try last_read.put(arena, key, tool.time_ms);
}

fn noteEdit(
    arena: Allocator,
    last_edit: *std.StringHashMapUnmanaged(i64),
    edits: *std.array_hash_map.String(u32),
    tool: review_data.ToolCall,
) Allocator.Error!void {
    try last_edit.put(arena, tool.path, tool.time_ms);
    if (!mem.eql(u8, tool.name, "edit")) return;
    const entry = try edits.getOrPut(arena, tool.path);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* += 1;
}

fn noteCommand(arena: Allocator, commands: *std.array_hash_map.String(CommandStats), tool: review_data.ToolCall) Allocator.Error!void {
    const command = try review_format.collapseWhitespace(arena, tool.command);
    if (command.len == 0) return;
    const entry = try commands.getOrPut(arena, command);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    const stats = entry.value_ptr;
    if (stats.failures > 0) stats.retries += 1;
    stats.total += 1;
    if (tool.failed()) stats.failures += 1;
}

pub const Largest = struct { bytes: u64 = 0, name: ?[]const u8 = null };

/// The tool with the biggest output (the first one on ties).
pub fn largestOutput(tools: []const review_data.ToolCall) Largest {
    var largest: Largest = .{};
    for (tools) |tool| {
        if (tool.output_bytes > largest.bytes) largest = .{ .bytes = tool.output_bytes, .name = tool.name };
    }
    return largest;
}
