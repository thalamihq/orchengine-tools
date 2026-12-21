//! Small text helpers shared by the review renderers.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

/// Runs of ASCII whitespace become one space; the ends are trimmed.
pub fn collapseWhitespace(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tokens = mem.tokenizeAny(u8, text, " \t\r\n\x0b\x0c");
    while (tokens.next()) |token| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, token);
    }
    return out.toOwnedSlice(arena);
}

/// The first `max_chars` Unicode code points of `text`, or all of it.
pub fn firstChars(text: []const u8, max_chars: usize) []const u8 {
    var index: usize = 0;
    var seen: usize = 0;
    while (index < text.len and seen < max_chars) : (seen += 1) {
        index += std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
    }
    return text[0..@min(index, text.len)];
}

fn charCount(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// The last `parts` path components of `path`, joined by `/`.
pub fn lastComponents(path: []const u8, parts: usize) []const u8 {
    var end = path.len;
    var seen: usize = 0;
    while (end > 0) {
        const slash = mem.findScalarLast(u8, path[0..end], '/') orelse return path;
        seen += 1;
        if (seen == parts) return path[slash + 1 ..];
        end = slash;
    }
    return path;
}

/// Whitespace collapsed and cut to `length` characters with a final `…`.
pub fn shortTitle(arena: Allocator, title: []const u8, length: usize) Allocator.Error![]const u8 {
    const clean = try collapseWhitespace(arena, title);
    if (charCount(clean) <= length) return clean;
    return arena.print("{s}…", .{firstChars(clean, length - 1)});
}

/// `ses_01abcdefghi…` for ids longer than 18 characters.
pub fn shortSessionId(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    if (charCount(id) <= 18) return id;
    return arena.print("{s}…", .{firstChars(id, 15)});
}

/// Markdown table cell: `|` escaped, newlines flattened.
pub fn escapeCell(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |byte| switch (byte) {
        '|' => try out.appendSlice(arena, "\\|"),
        '\n' => try out.append(arena, ' '),
        else => try out.append(arena, byte),
    };
    return out.toOwnedSlice(arena);
}

/// A whole number prints plain, anything else with one decimal.
pub fn formatSteps(arena: Allocator, value: f64) Allocator.Error![]const u8 {
    if (value == @floor(value)) return arena.print("{d}", .{@as(i64, @intFromFloat(value))});
    return arena.print("{d:.1}", .{value});
}

/// `1.2M`, `340K`, `57`.
pub fn formatTokenCount(arena: Allocator, value: f64) Allocator.Error![]const u8 {
    if (value >= 10_000_000) return arena.print("{d:.0}M", .{value / 1_000_000});
    if (value >= 1_000_000) return arena.print("{d:.1}M", .{value / 1_000_000});
    if (value >= 1_000) return arena.print("{d}K", .{@as(i64, @intFromFloat(@floor(value / 1_000 + 0.5)))});
    return arena.print("{d}", .{@as(i64, @intFromFloat(@floor(value + 0.5)))});
}

test "trailing path components" {
    try std.testing.expectEqualStrings("b/c.go", lastComponents("/a/b/c.go", 2));
    try std.testing.expectEqualStrings("c.go", lastComponents("c.go", 2));
}

test "titles are collapsed, cut by characters and escaped for tables" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("a b", try shortTitle(arena, "  a \n b ", 10));
    try std.testing.expectEqualStrings("héllo…", try shortTitle(arena, "héllo wörld", 6));
    try std.testing.expectEqualStrings("ses_0123456789a…", try shortSessionId(arena, "ses_0123456789abcdefgh"));
    try std.testing.expectEqualStrings("ses_short", try shortSessionId(arena, "ses_short"));
    try std.testing.expectEqualStrings("a\\|b c", try escapeCell(arena, "a|b\nc"));
    try std.testing.expectEqualStrings("3", try formatSteps(arena, 3));
    try std.testing.expectEqualStrings("2.5", try formatSteps(arena, 2.5));
    try std.testing.expectEqualStrings("1.2M", try formatTokenCount(arena, 1_230_000));
    try std.testing.expectEqualStrings("12M", try formatTokenCount(arena, 12_300_000));
    try std.testing.expectEqualStrings("340K", try formatTokenCount(arena, 340_400));
    try std.testing.expectEqualStrings("57", try formatTokenCount(arena, 56.6));
}
