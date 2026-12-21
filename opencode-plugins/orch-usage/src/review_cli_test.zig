//! End-to-end tests of `orch-usage review` against a fixture database and a
//! temporary state directory.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const review_cli = @import("review_cli.zig");
const review_state = @import("review_state.zig");
const review_testing = @import("review_testing.zig");

const t0 = review_testing.t0;

const Harness = struct {
    scope: *review_testing.Scope,
    env: std.process.Environ.Map,
    out: Io.Writer.Allocating,

    fn init() !*Harness {
        const harness = try std.testing.allocator.create(Harness);
        harness.scope = try review_testing.Scope.init("cli.db");
        const arena = harness.scope.arena();
        const dir = try harness.scope.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
        harness.env = std.process.Environ.Map.init(std.testing.allocator);
        try harness.env.put("HOME", dir);
        try harness.env.put("XDG_STATE_HOME", try arena.print("{s}/state", .{dir}));
        harness.out = .init(arena);
        return harness;
    }

    fn deinit(self: *Harness) void {
        self.env.deinit();
        self.scope.deinit();
        std.testing.allocator.destroy(self);
    }

    /// Run the command and return what it printed.
    fn run(self: *Harness, argv: []const []const u8) ![]const u8 {
        self.out.writer.end = 0;
        try review_cli.execute(.{
            .arena = self.scope.arena(),
            .io = std.testing.io,
            .env = &self.env,
            .now_ms = t0 + 60_000,
            .out = &self.out.writer,
            .quiet = true,
        }, argv);
        return try self.scope.arena().dupe(u8, self.out.written());
    }
};

fn seed(harness: *Harness) !void {
    var fx = &harness.scope.fixture;
    try fx.session(.{ .id = "ses_cli", .title = "CLI session" });
    try fx.user("u1", "ses_cli", 1, t0);
    try fx.assistant(.{ .id = "a1", .session = "ses_cli", .seq = 2, .at = t0 + 1_000, .completed = t0 + 5_000 });
    try fx.assistant(.{ .id = "a2", .session = "ses_cli", .seq = 3, .at = t0 + 6_000, .completed = t0 + 9_000 });
}

test "report prints JSON and Markdown and saves a snapshot" {
    const harness = try Harness.init();
    defer harness.deinit();
    try seed(harness);
    const db = harness.scope.fixture.path;

    const json = try harness.run(&.{ "report", "--days", "2", "--json", "--no-quota", "--db", db });
    const parsed = try std.json.parseFromSliceLeaky(struct { totals: struct { steps: u32, user_turns: u32, sessions: u32 } }, harness.scope.arena(), json, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(u32, 2), parsed.totals.steps);
    try std.testing.expectEqual(@as(u32, 1), parsed.totals.user_turns);
    try std.testing.expectEqual(@as(u32, 1), parsed.totals.sessions);

    const markdown = try harness.run(&.{ "week", "--no-quota", "--db", db });
    try std.testing.expect(mem.startsWith(u8, markdown, "# AI usage review — last 7 days"));
    try std.testing.expect(mem.find(u8, markdown, "CLI session") != null);

    const listing = try harness.run(&.{ "history", "list" });
    try std.testing.expect(mem.find(u8, listing, "range-last-7-days-") != null);
    try std.testing.expectError(error.UnknownCommand, harness.run(&.{"bogus"}));
    try std.testing.expectError(error.DayAndDays, harness.run(&.{ "report", "--day", "today", "--days", "3", "--db", db }));
}

test "labels and done items work through the CLI" {
    const harness = try Harness.init();
    defer harness.deinit();
    try std.testing.expectEqualStrings("No labels yet.\n", try harness.run(&.{ "labels", "list" }));
    _ = try harness.run(&.{ "labels", "set", "ses_cli", "rework", "--note", "repeated reads", "--task", "debug" });
    const listed = try harness.run(&.{ "labels", "list" });
    try std.testing.expectEqualStrings("ses_cli: rework · debug\n  repeated reads\n", listed);
    try std.testing.expectEqualStrings("ses_cli: removed\n", try harness.run(&.{ "labels", "remove", "ses_cli" }));
    try std.testing.expectEqualStrings("ses_cli: no label\n", try harness.run(&.{ "labels", "remove", "ses_cli" }));

    const added = try harness.run(&.{ "done", "add", "ship", "it", "--session", "ses_cli", "--tag", "x" });
    try std.testing.expect(mem.startsWith(u8, added, "done_"));
    try std.testing.expect(mem.endsWith(u8, added, ": ship it\n"));
    const listing = try harness.run(&.{ "done", "list", "--days", "3" });
    try std.testing.expect(mem.find(u8, listing, "ship it  (ses_cli)") != null);
}

test "history compares the two newest snapshots of the same kind" {
    const harness = try Harness.init();
    defer harness.deinit();
    try seed(harness);
    const db = harness.scope.fixture.path;
    _ = try harness.run(&.{ "report", "--day", "2026-11-05", "--no-quota", "--db", db });
    _ = try harness.run(&.{ "report", "--day", "2026-11-06", "--no-quota", "--db", db });
    const comparison = try harness.run(&.{ "history", "compare" });
    try std.testing.expect(mem.find(u8, comparison, "Current: **2026-11-06**") != null);
    try std.testing.expect(mem.find(u8, comparison, "Previous: **2026-11-05**") != null);
    const shown = try harness.run(&.{ "history", "show", "day-2026-11-06" });
    try std.testing.expect(mem.startsWith(u8, shown, "# AI usage review — 2026-11-06"));
    try std.testing.expectError(error.SnapshotNotFound, harness.run(&.{ "history", "show", "day-1999-01-01" }));
}

test "doctor summarises the database" {
    const harness = try Harness.init();
    defer harness.deinit();
    try seed(harness);
    const report = try harness.run(&.{ "doctor", "--db", harness.scope.fixture.path });
    try std.testing.expect(mem.find(u8, report, "Schema: supported") != null);
    try std.testing.expect(mem.find(u8, report, "Sessions: 1") != null);
    try std.testing.expect(mem.find(u8, report, "Assistant messages: 2") != null);
    try std.testing.expect(mem.find(u8, report, "deepseek-v4.1-flash (2)") != null);
}

fn stateFile(harness: *Harness, name: []const u8) ![]const u8 {
    const arena = harness.scope.arena();
    return arena.print("{s}/opencode-usage-review/{s}", .{ harness.env.get("XDG_STATE_HOME").?, name });
}

fn bytesOf(harness: *Harness, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(std.testing.io, path, harness.scope.arena(), .limited(1 << 20));
}

test "a corrupt labels or done file is reported and never overwritten" {
    const harness = try Harness.init();
    defer harness.deinit();
    try seed(harness);
    const db = harness.scope.fixture.path;
    const labels_path = try stateFile(harness, "labels.json");
    const done_path = try stateFile(harness, "done.json");
    const labels_bytes = "{\"version\":1,\"sessions\":{\"ses_cli\":{\"outcome\":\"useful\",";
    const done_bytes = "{\"version\":7,\"items\":[]}";
    try review_state.writeAtomic(std.testing.io, labels_path, labels_bytes);
    try review_state.writeAtomic(std.testing.io, done_path, done_bytes);

    try std.testing.expectError(error.UsageShown, harness.run(&.{ "labels", "set", "ses_cli", "rework" }));
    try std.testing.expectError(error.UsageShown, harness.run(&.{ "labels", "remove", "ses_cli" }));
    try std.testing.expectError(error.UsageShown, harness.run(&.{ "done", "add", "keep", "me" }));
    try std.testing.expectEqualStrings(labels_bytes, try bytesOf(harness, labels_path));
    try std.testing.expectEqualStrings(done_bytes, try bytesOf(harness, done_path));

    const listed = try harness.run(&.{ "labels", "list" });
    try std.testing.expect(mem.find(u8, listed, "Labels could not be read") != null);
    const done_listed = try harness.run(&.{ "done", "list" });
    try std.testing.expect(mem.find(u8, done_listed, "Done items could not be read") != null);

    const json = try harness.run(&.{ "report", "--day", "2026-11-05", "--json", "--no-quota", "--no-save", "--db", db });
    const parsed = try std.json.parseFromSliceLeaky(struct { notes: []const []const u8 }, harness.scope.arena(), json, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 2), parsed.notes.len);
    const markdown = try harness.run(&.{ "report", "--day", "2026-11-05", "--no-quota", "--no-save", "--db", db });
    try std.testing.expect(mem.find(u8, markdown, "> ⚠ Labels could not be read") != null);
    try std.testing.expectEqualStrings(labels_bytes, try bytesOf(harness, labels_path));
}

test "report --week covers the ISO week of the given day" {
    const harness = try Harness.init();
    defer harness.deinit();
    try seed(harness);
    const db = harness.scope.fixture.path;
    const json = try harness.run(&.{ "report", "--week", "2026-11-05", "--json", "--no-quota", "--no-save", "--db", db });
    const parsed = try std.json.parseFromSliceLeaky(struct { day: []const u8, from_ms: i64 }, harness.scope.arena(), json, .{ .ignore_unknown_fields = true });
    try std.testing.expect(mem.startsWith(u8, parsed.day, "week 2026-W"));
    try std.testing.expectError(error.WeekAndRange, harness.run(&.{ "report", "--week", "2026-11-05", "--days", "3", "--db", db }));
}
