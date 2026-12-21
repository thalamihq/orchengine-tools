//! Where orch-usage reads and writes: OpenCode's database and its own history.
//! Everything is resolved from the environment map the caller hands in; no
//! function here touches the file system. Results live in the caller's arena.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

pub const Error = error{ MissingHome, OutOfMemory };

/// `$XDG_DATA_HOME/opencode/opencode.db` (default `~/.local/share`).
/// `OPENCODE_DB` overrides it as in OpenCode: an absolute path, a path relative
/// to the data dir, or `:memory:` (passed through unchanged).
pub fn opencodeDb(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const data_dir = try xdgDir(arena, env, "XDG_DATA_HOME", ".local/share");
    const base = try Io.Dir.path.join(arena, &.{ data_dir, "opencode" });
    const override = mem.trim(u8, env.get("OPENCODE_DB") orelse "", " \t\r\n");
    if (mem.eql(u8, override, ":memory:")) return override;
    if (override.len == 0) return Io.Dir.path.join(arena, &.{ base, "opencode.db" });
    if (Io.Dir.path.isAbsolute(override)) return arena.dupe(u8, override);
    return Io.Dir.path.join(arena, &.{ base, override });
}

/// `$XDG_STATE_HOME/orch-usage/history.sqlite` (default `~/.local/state`).
pub fn historyDb(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const state_dir = try xdgDir(arena, env, "XDG_STATE_HOME", ".local/state");
    return Io.Dir.path.join(arena, &.{ state_dir, "orch-usage", "history.sqlite" });
}

/// `$XDG_STATE_HOME/opencode/opencode-quota/allowance-history.jsonl`: the PR #145
/// JSONL history that `orch-usage import-history` reads by default.
pub fn legacyHistoryJsonl(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const state_dir = try xdgDir(arena, env, "XDG_STATE_HOME", ".local/state");
    return Io.Dir.path.join(arena, &.{ state_dir, "opencode", "opencode-quota", "allowance-history.jsonl" });
}

/// `$XDG_CONFIG_HOME/orch-usage/plans.json` (default `~/.config`).
pub fn plansOverride(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const config_dir = try xdgDir(arena, env, "XDG_CONFIG_HOME", ".config");
    return Io.Dir.path.join(arena, &.{ config_dir, "orch-usage", "plans.json" });
}

/// `$XDG_STATE_HOME/opencode-usage-review`: where `orch-usage review` keeps its
/// own state, the same directory the TypeScript `opencode-usage-review` used so
/// existing labels, done items and snapshots carry over:
/// - `labels.json`  session outcome labels (`review labels`)
/// - `done.json`    done items (`review done`)
/// - `history/`     one `<key>.json` snapshot per saved report (`review history`)
/// - `daily/`, `weekly/`, `latest*.md`, `logs/`  written by the systemd script
pub fn reviewStateDir(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const state_dir = try xdgDir(arena, env, "XDG_STATE_HOME", ".local/state");
    return Io.Dir.path.join(arena, &.{ state_dir, "opencode-usage-review" });
}

/// A file or directory inside `reviewStateDir`.
pub fn reviewState(arena: Allocator, env: *const std.process.Environ.Map, name: []const u8) Error![]const u8 {
    return Io.Dir.path.join(arena, &.{ try reviewStateDir(arena, env), name });
}

/// `$CLAUDE_CONFIG_DIR/projects` (default `~/.claude/projects`): Claude Code's session logs.
pub fn claudeProjects(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    if (env.get("CLAUDE_CONFIG_DIR")) |dir| {
        if (Io.Dir.path.isAbsolute(dir)) return Io.Dir.path.join(arena, &.{ dir, "projects" });
    }
    const home = env.get("HOME") orelse return error.MissingHome;
    return Io.Dir.path.join(arena, &.{ home, ".claude", "projects" });
}

const antigravity_homes = [_][]const u8{ "antigravity-cli", "antigravity", "antigravity-ide" };

/// `~/.gemini/{antigravity-cli,antigravity,antigravity-ide}/brain`: one directory per
/// conversation holds the Antigravity transcripts. Not all of them exist.
pub fn antigravityBrains(arena: Allocator, env: *const std.process.Environ.Map) Error![]const []const u8 {
    const home = env.get("HOME") orelse return error.MissingHome;
    const roots = try arena.alloc([]const u8, antigravity_homes.len);
    for (antigravity_homes, roots) |name, *root| root.* = try Io.Dir.path.join(arena, &.{ home, ".gemini", name, "brain" });
    return roots;
}

/// The XDG variable when it is set to an absolute path (the spec ignores
/// relative values), else `$HOME/<fallback>`.
fn xdgDir(arena: Allocator, env: *const std.process.Environ.Map, name: []const u8, fallback: []const u8) Error![]const u8 {
    if (env.get(name)) |value| {
        if (Io.Dir.path.isAbsolute(value)) return value;
    }
    const home = env.get("HOME") orelse return error.MissingHome;
    return Io.Dir.path.join(arena, &.{ home, fallback });
}

fn testEnv(gpa: Allocator, pairs: []const [2][]const u8) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    for (pairs) |pair| try env.put(pair[0], pair[1]);
    return env;
}

test "defaults come from HOME" {
    var env = try testEnv(std.testing.allocator, &.{.{ "HOME", "/home/u" }});
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/home/u/.local/share/opencode/opencode.db", try opencodeDb(arena, &env));
    try std.testing.expectEqualStrings("/home/u/.local/state/orch-usage/history.sqlite", try historyDb(arena, &env));
    try std.testing.expectEqualStrings("/home/u/.config/orch-usage/plans.json", try plansOverride(arena, &env));
    try std.testing.expectEqualStrings(
        "/home/u/.local/state/opencode/opencode-quota/allowance-history.jsonl",
        try legacyHistoryJsonl(arena, &env),
    );
}

test "local log roots" {
    var env = try testEnv(std.testing.allocator, &.{.{ "HOME", "/home/u" }});
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/home/u/.claude/projects", try claudeProjects(arena, &env));
    try env.put("CLAUDE_CONFIG_DIR", "/cfg/claude");
    try std.testing.expectEqualStrings("/cfg/claude/projects", try claudeProjects(arena, &env));
    const brains = try antigravityBrains(arena, &env);
    try std.testing.expectEqual(@as(usize, 3), brains.len);
    try std.testing.expectEqualStrings("/home/u/.gemini/antigravity-cli/brain", brains[0]);
}

test "XDG variables win when absolute, relative ones are ignored" {
    var env = try testEnv(std.testing.allocator, &.{
        .{ "HOME", "/home/u" },
        .{ "XDG_DATA_HOME", "/data" },
        .{ "XDG_STATE_HOME", "relative/state" },
    });
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/data/opencode/opencode.db", try opencodeDb(arena, &env));
    try std.testing.expectEqualStrings("/home/u/.local/state/orch-usage/history.sqlite", try historyDb(arena, &env));
}

test "OPENCODE_DB override" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var relative = try testEnv(std.testing.allocator, &.{ .{ "HOME", "/h" }, .{ "OPENCODE_DB", "alt.db" } });
    defer relative.deinit();
    try std.testing.expectEqualStrings("/h/.local/share/opencode/alt.db", try opencodeDb(arena, &relative));

    var absolute = try testEnv(std.testing.allocator, &.{ .{ "HOME", "/h" }, .{ "OPENCODE_DB", "/x/y.db" } });
    defer absolute.deinit();
    try std.testing.expectEqualStrings("/x/y.db", try opencodeDb(arena, &absolute));

    var memory = try testEnv(std.testing.allocator, &.{ .{ "HOME", "/h" }, .{ "OPENCODE_DB", ":memory:" } });
    defer memory.deinit();
    try std.testing.expectEqualStrings(":memory:", try opencodeDb(arena, &memory));
}

test "missing HOME is an error" {
    var env = try testEnv(std.testing.allocator, &.{});
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.MissingHome, historyDb(arena_state.allocator(), &env));
}

test "review state lives in the TypeScript review's directory" {
    var env = try testEnv(std.testing.allocator, &.{.{ "HOME", "/home/u" }});
    defer env.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/home/u/.local/state/opencode-usage-review/labels.json", try reviewState(arena, &env, "labels.json"));
    try env.put("XDG_STATE_HOME", "/s");
    try std.testing.expectEqualStrings("/s/opencode-usage-review/history", try reviewState(arena, &env, "history"));
}
