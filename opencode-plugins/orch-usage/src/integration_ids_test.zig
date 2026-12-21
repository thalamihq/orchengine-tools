//! Keeps the server plugin's fallback list of OpenCode integration ids in step
//! with the binary's own (`providers.integration_ids`). The plugin uses its list
//! only while the binary cannot answer `orch-usage integrations --json`, so a
//! login missing from it would silently get no quota rows.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const providers = @import("providers.zig");

const fallback_marker = "FALLBACK_INTEGRATION_IDS = [";

/// The string literals of the array that starts at `marker` in `source`.
fn quotedIds(arena: Allocator, source: []const u8, marker: []const u8) ![]const []const u8 {
    const start = (mem.find(u8, source, marker) orelse return error.MarkerNotFound) + marker.len;
    const end = mem.findPos(u8, source, start, "]") orelse return error.ArrayNotClosed;
    var ids: std.ArrayList([]const u8) = .empty;
    var parts = mem.splitScalar(u8, source[start..end], '"');
    _ = parts.next(); // text before the first quote
    while (parts.next()) |id| {
        try ids.append(arena, id);
        _ = parts.next(); // the separator between two literals
    }
    return ids.toOwnedSlice(arena);
}

fn contains(list: []const []const u8, id: []const u8) bool {
    for (list) |item| if (mem.eql(u8, item, id)) return true;
    return false;
}

test "the plugin's fallback integration ids match the binary's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "plugin/credentials.js", arena, .limited(1 << 20));
    const fallback = try quotedIds(arena, source, fallback_marker);

    var missing_in_plugin: usize = 0;
    for (providers.integration_ids) |id| {
        if (contains(fallback, id)) continue;
        std.log.warn("plugin/credentials.js FALLBACK_INTEGRATION_IDS lacks \"{s}\"", .{id});
        missing_in_plugin += 1;
    }
    var unknown_to_binary: usize = 0;
    for (fallback) |id| {
        if (contains(&providers.integration_ids, id)) continue;
        std.log.warn("plugin/credentials.js FALLBACK_INTEGRATION_IDS has \"{s}\", which no provider reads", .{id});
        unknown_to_binary += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), missing_in_plugin);
    try std.testing.expectEqual(@as(usize, 0), unknown_to_binary);
    try std.testing.expectEqual(providers.integration_ids.len, fallback.len);
}

test "the quoted-id reader finds every literal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ids = try quotedIds(arena_state.allocator(), "x = [\n  \"a\",\n  \"b-c\",\n];", "x = [");
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    try std.testing.expectEqualStrings("b-c", ids[1]);
}
