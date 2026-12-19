//! Checks a commit's whole tree before `ci-run vm` writes any of it to disk.
//!
//! The commit is untrusted input. A tree that git itself would refuse to check
//! out (a `.git` entry, two entries with one name, a file that is also a
//! directory) is refused here too, with the path and the reason.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Kind = enum {
    file,
    executable,
    symlink,
    /// A submodule entry; staged as an empty directory.
    gitlink,
    /// Any other mode: not stageable.
    other,

    pub fn fromMode(mode: []const u8) Kind {
        if (mem.eql(u8, mode, "100644")) return .file;
        if (mem.eql(u8, mode, "100755")) return .executable;
        if (mem.eql(u8, mode, "120000")) return .symlink;
        if (mem.eql(u8, mode, "160000")) return .gitlink;
        return .other;
    }
};

pub const Entry = struct {
    path: []const u8,
    mode: []const u8,
    kind: Kind,
    /// Hex object id.
    object: []const u8,
    size: u64,
};

pub const Rejection = struct {
    /// Escaped for a terminal.
    path: []const u8,
    reason: []const u8,
};

fn utf8Ignorable(cp: u21) bool {
    return switch (cp) {
        0x200c...0x200f, 0x202a...0x202e, 0x206a...0x206f, 0xfeff => true,
        else => false,
    };
}

fn lowerEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// What git's `is_ntfs_dotgit` refuses: `.git` or `git~1` followed by nothing,
/// by spaces and dots, or by a stream suffix such as `::$INDEX_ALLOCATION`.
fn ntfsDotGit(name: []const u8) bool {
    for ([_][]const u8{ ".git", "git~1" }) |prefix| {
        if (name.len < prefix.len or !lowerEql(name[0..prefix.len], prefix)) continue;
        var rest = name[prefix.len..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '.')) rest = rest[1..];
        if (rest.len == 0 or rest[0] == ':') return true;
    }
    return false;
}

/// What git's `is_hfs_dotgit` refuses: `.git` once the code points HFS+ ignores
/// are removed, in any case.
fn hfsDotGit(name: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    var buf: [8]u8 = undefined;
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(name).iterator();
    while (it.nextCodepoint()) |cp| {
        if (utf8Ignorable(cp)) continue;
        if (cp >= 0x80 or n == buf.len) return false;
        buf[n] = @intCast(cp);
        n += 1;
    }
    return lowerEql(buf[0..n], ".git");
}

pub fn isDotGit(name: []const u8) bool {
    return lowerEql(name, ".git") or ntfsDotGit(name) or hfsDotGit(name);
}

/// Renders `text` for a terminal: control characters, C1 controls and invalid
/// UTF-8 become `\xNN`, so a path cannot move the cursor or retitle the window.
pub fn escape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const valid = std.unicode.utf8ValidateSlice(text);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        const c1 = valid and c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f;
        if (c == '\\' or c < 0x20 or c == 0x7f or (!valid and c >= 0x80)) {
            try out.print(arena, "\\x{x:0>2}", .{c});
        } else if (c1) {
            try out.print(arena, "\\x{x:0>2}\\x{x:0>2}", .{ c, text[i + 1] });
            i += 1;
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

fn reject(arena: Allocator, path: []const u8, reason: []const u8) Allocator.Error!Rejection {
    return .{ .path = try escape(arena, path), .reason = reason };
}

const max_component = 255;
/// A symlink target is a path; ext4 stores at most this many bytes of it.
pub const max_link_bytes = 4096;

/// Returns the first reason this tree cannot be staged, or null.
pub fn validate(arena: Allocator, entries: []const Entry) Allocator.Error!?Rejection {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| {
        if (e.kind == .other) {
            return try reject(arena, e.path, try arena.print("unsupported file mode {s}", .{e.mode}));
        }
        if (e.kind == .symlink and e.size > max_link_bytes) return try reject(arena, e.path, "symlink target longer than 4096 bytes");
        if (e.path.len == 0 or e.path[0] == '/') return try reject(arena, e.path, "absolute or empty path");
        var parts = mem.splitScalar(u8, e.path, '/');
        while (parts.next()) |part| {
            if (part.len == 0) return try reject(arena, e.path, "empty path component");
            if (mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return try reject(arena, e.path, "path component is . or ..");
            if (isDotGit(part)) return try reject(arena, e.path, "path component names a git directory (.git)");
            if (part.len > max_component) return try reject(arena, e.path, "path component longer than 255 bytes");
            for (part) |c| {
                if (c < 0x20 or c == 0x7f) return try reject(arena, e.path, "control character in path");
            }
        }
        const slot = try seen.getOrPut(arena, e.path);
        if (slot.found_existing) return try reject(arena, e.path, "duplicate path");
    }
    for (entries) |e| {
        var i: usize = 0;
        while (mem.findScalarPos(u8, e.path, i, '/')) |slash| : (i = slash + 1) {
            if (seen.contains(e.path[0..slash])) {
                return try reject(arena, e.path, "a parent directory of this path is also a file, symlink or submodule entry");
            }
        }
    }
    return null;
}

// ---- tests -------------------------------------------------------------

fn entry(path: []const u8, mode: []const u8) Entry {
    return .{ .path = path, .mode = mode, .kind = Kind.fromMode(mode), .object = "aa", .size = 0 };
}

test "git directory names are refused in every spelling git refuses" {
    const bad = [_][]const u8{
        ".git",                    ".GIT",         ".Git",         ".git ",
        ".git.",                   ".git. .",      "git~1",        "GIT~1",
        ".git::$INDEX_ALLOCATION", ".git:stream",  ".g\u{200c}it", ".\u{feff}git",
        ".gi\u{202e}t",            "\u{200d}.GIT",
    };
    for (bad) |name| try std.testing.expect(isDotGit(name));
    const fine = [_][]const u8{ ".gitignore", ".github", "a.git", "git", "gitx", ".gi", ".git2", "x.git ", "git~2", "é.git" };
    for (fine) |name| try std.testing.expect(!isDotGit(name));
}

test "a tree is refused for a .git component at any depth, with the path named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = (try validate(arena.allocator(), &.{ entry("ok.txt", "100644"), entry("sub/.git/config", "100644") })).?;
    try std.testing.expectEqualStrings("sub/.git/config", r.path);
    try std.testing.expect(mem.find(u8, r.reason, ".git") != null);
}

test "duplicate paths and file-versus-directory conflicts are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dup = (try validate(a, &.{ entry("a", "120000"), entry("a", "100644") })).?;
    try std.testing.expectEqualStrings("duplicate path", dup.reason);
    const parent = (try validate(a, &.{ entry("a", "120000"), entry("a/b/planted.txt", "100644") })).?;
    try std.testing.expectEqualStrings("a/b/planted.txt", parent.path);
    const parent1 = (try validate(a, &.{ entry("a/b", "100644"), entry("a", "160000") })).?;
    try std.testing.expect(mem.find(u8, parent1.reason, "parent") != null);
    try std.testing.expect((try validate(a, &.{ entry("a/b", "100644"), entry("a/c", "120000"), entry("ab", "100755") })) == null);
}

test "only the four git modes are accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "100644", "100755", "120000", "160000" }) |m| {
        try std.testing.expect((try validate(a, &.{entry("f", m)})) == null);
    }
    for ([_][]const u8{ "100664", "100600", "040000", "000000", "100777" }) |m| {
        const r = (try validate(a, &.{entry("f", m)})).?;
        try std.testing.expect(mem.find(u8, r.reason, m) != null);
    }
}

test "odd components are refused and messages are escaped for the terminal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "a//b", "a/./b", "../x", "/abs", "a/..", "a\nb", "a\x1bb", "a\tb", "a\x7fb", "d/\x01", "\x00x" }) |p| {
        try std.testing.expect((try validate(a, &.{entry(p, "100644")})) != null);
    }
    const long: [256]u8 = @splat('x');
    try std.testing.expect((try validate(a, &.{entry(&long, "100644")})) != null);
    try std.testing.expect((try validate(a, &.{entry("a..b/c...d", "100644")})) == null);

    const ctl = (try validate(a, &.{entry("x/\x1b]0;pwn", "100644")})).?;
    try std.testing.expectEqualStrings("control character in path", ctl.reason);
    try std.testing.expectEqualStrings("x/\\x1b]0;pwn", ctl.path);
    const r = (try validate(a, &.{entry("x/\x1b]0;pwn\x07/.git", "100644")})).?;
    try std.testing.expectEqualStrings("x/\\x1b]0;pwn\\x07/.git", r.path);
    try std.testing.expectEqualStrings("a\\x5cb\\xc2\\x9b", try escape(a, "a\\b\u{9b}"));
    try std.testing.expectEqualStrings("\\xff", try escape(a, "\xff"));
}

test "a symlink whose target is longer than a path is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var long = entry("l", "120000");
    long.size = max_link_bytes + 1;
    const r = (try validate(arena.allocator(), &.{long})).?;
    try std.testing.expect(mem.find(u8, r.reason, "symlink") != null);
    long.size = max_link_bytes;
    try std.testing.expect((try validate(arena.allocator(), &.{long})) == null);
}
