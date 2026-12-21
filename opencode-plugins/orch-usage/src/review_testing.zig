//! Test fixture for the usage review: builds an OpenCode 2 `opencode.db` with
//! sessions, messages and tool calls (the shapes `opencode_review_db.zig`
//! reads). Used by tests only; it stores an arena and a database handle, which
//! a test scope may own.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const opencode_review_db = @import("opencode_review_db.zig");
const pricing = @import("pricing.zig");
const review_metrics = @import("review_metrics.zig");
const review_report = @import("review_report.zig");
const review_types = @import("review_types.zig");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");

pub const t0: i64 = 1_794_000_000_000;

const schema =
    \\CREATE TABLE session_v2 (id TEXT PRIMARY KEY, title TEXT, directory TEXT NOT NULL, parent_id TEXT,
    \\  fork_session_id TEXT, fork_boundary TEXT, agent TEXT, idle_outcome TEXT, time_created INTEGER NOT NULL);
    \\CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL,
    \\  seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
    \\CREATE TABLE session_part (message_id TEXT NOT NULL, session_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
    \\  type TEXT NOT NULL, call_id TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL,
    \\  data TEXT NOT NULL, PRIMARY KEY (message_id, ordinal));
;

pub const SessionSpec = struct {
    id: []const u8,
    title: []const u8,
    parent_id: ?[]const u8 = null,
    fork_of: ?[]const u8 = null,
    /// `{"type":"before","messageID":...}` of a fork.
    boundary_before: ?[]const u8 = null,
};

pub const ToolSpec = struct {
    name: []const u8,
    path: ?[]const u8 = null,
    command: ?[]const u8 = null,
    pattern: ?[]const u8 = null,
    offset: ?i64 = null,
    limit: ?i64 = null,
    status: []const u8 = "completed",
    output: []const u8 = "",
    exit: ?i64 = null,
    at: i64,
};

pub const AssistantSpec = struct {
    id: []const u8,
    session: []const u8,
    seq: i64,
    at: i64,
    completed: ?i64 = null,
    model: []const u8 = "deepseek-v4.1-flash",
    provider: []const u8 = "opencode-go",
    tokens: types.Tokens = .{ .input = 100, .output = 20, .reasoning = 10, .cache_read = 1000 },
    finish: []const u8 = "tool-calls",
    tools: []const ToolSpec = &.{},
    /// Store the tool calls as `session_part` rows (OpenCode 2) instead of
    /// inside the message's `content` array.
    as_parts: bool = false,
};

const Input = struct { path: ?[]const u8, command: ?[]const u8, pattern: ?[]const u8, offset: ?i64, limit: ?i64 };
const Content = struct { type: []const u8, text: []const u8 };
const State = struct {
    status: []const u8,
    input: Input,
    content: []const Content,
    metadata: struct { exit: ?i64 },
    time: struct { created: i64 },
};
const ToolPart = struct { type: []const u8, id: []const u8, name: []const u8, state: State, time: struct { created: i64 } };

pub const Fixture = struct {
    arena: Allocator,
    db: sqlite.Db,
    path: []const u8,

    pub fn open(arena: Allocator, io: Io, tmp: *std.testing.TmpDir, name: []const u8) !Fixture {
        const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const path = try arena.print("{s}/{s}", .{ dir, name });
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
        try db.exec(schema);
        return .{ .arena = arena, .db = db, .path = path };
    }

    pub fn close(self: *Fixture) void {
        self.db.deinit();
    }

    pub fn session(self: *Fixture, spec: SessionSpec) !void {
        var stmt = try self.db.prepare(
            "INSERT INTO session_v2(id, title, directory, parent_id, fork_session_id, fork_boundary, agent, idle_outcome, time_created)" ++
                " VALUES (?1, ?2, '/tmp/project', ?3, ?4, ?5, 'build', 'succeeded', ?6)",
        );
        defer stmt.deinit();
        try stmt.bindText(1, spec.id);
        try stmt.bindText(2, spec.title);
        try stmt.bindOptionalText(3, spec.parent_id);
        try stmt.bindOptionalText(4, spec.fork_of);
        const boundary = if (spec.boundary_before) |id| try self.arena.print("{{\"type\":\"before\",\"messageID\":\"{s}\"}}", .{id}) else null;
        try stmt.bindOptionalText(5, boundary);
        try stmt.bindInt(6, t0);
        _ = try stmt.step();
    }

    fn message(self: *Fixture, id: []const u8, session_id: []const u8, kind: []const u8, seq: i64, at: i64, data: []const u8) !void {
        var stmt = try self.db.prepare(
            "INSERT INTO session_message(id, session_id, type, seq, time_created, time_updated, data) VALUES (?1, ?2, ?3, ?4, ?5, ?5, ?6)",
        );
        defer stmt.deinit();
        try stmt.bindText(1, id);
        try stmt.bindText(2, session_id);
        try stmt.bindText(3, kind);
        try stmt.bindInt(4, seq);
        try stmt.bindInt(5, at);
        try stmt.bindText(6, data);
        _ = try stmt.step();
    }

    pub fn user(self: *Fixture, id: []const u8, session_id: []const u8, seq: i64, at: i64) !void {
        try self.message(id, session_id, "user", seq, at, try self.arena.print("{{\"time\":{{\"created\":{d}}},\"text\":\"prompt\"}}", .{at}));
    }

    pub fn compaction(self: *Fixture, id: []const u8, session_id: []const u8, seq: i64, at: i64) !void {
        try self.message(id, session_id, "compaction", seq, at, try self.arena.print("{{\"time\":{{\"created\":{d}}}}}", .{at}));
    }

    pub fn assistant(self: *Fixture, spec: AssistantSpec) !void {
        const parts = try self.toolParts(spec);
        const inline_parts: []const ToolPart = if (spec.as_parts) &.{} else parts;
        const tokens = spec.tokens;
        const data = try std.json.Stringify.valueAlloc(self.arena, .{
            .time = .{ .created = spec.at, .completed = spec.completed },
            .agent = "build",
            .model = .{ .id = spec.model, .providerID = spec.provider },
            .tokens = .{ .input = tokens.input, .output = tokens.output, .reasoning = tokens.reasoning, .cache = .{ .read = tokens.cache_read, .write = tokens.cache_write } },
            .cost = 0,
            .finish = spec.finish,
            .content = inline_parts,
        }, .{ .emit_null_optional_fields = false });
        try self.message(spec.id, spec.session, "assistant", spec.seq, spec.at, data);
        if (spec.as_parts) try self.insertParts(spec, parts);
    }

    fn toolParts(self: *Fixture, spec: AssistantSpec) ![]ToolPart {
        const parts = try self.arena.alloc(ToolPart, spec.tools.len);
        for (spec.tools, parts, 0..) |tool, *part, i| {
            const content = try self.arena.alloc(Content, 1);
            content[0] = .{ .type = "text", .text = tool.output };
            part.* = .{
                .type = "tool",
                .id = try self.arena.print("{s}_t{d}", .{ spec.id, i }),
                .name = tool.name,
                .state = .{
                    .status = tool.status,
                    .input = .{ .path = tool.path, .command = tool.command, .pattern = tool.pattern, .offset = tool.offset, .limit = tool.limit },
                    .content = content,
                    .metadata = .{ .exit = tool.exit },
                    .time = .{ .created = tool.at },
                },
                .time = .{ .created = tool.at },
            };
        }
        return parts;
    }

    fn insertParts(self: *Fixture, spec: AssistantSpec, parts: []const ToolPart) !void {
        var stmt = try self.db.prepare(
            "INSERT INTO session_part(message_id, session_id, ordinal, type, time_created, time_updated, data) VALUES (?1, ?2, ?3, 'tool', ?4, ?4, ?5)",
        );
        defer stmt.deinit();
        for (parts, 0..) |part, i| {
            try stmt.reset();
            try stmt.bindText(1, spec.id);
            try stmt.bindText(2, spec.session);
            try stmt.bindInt(3, @intCast(i));
            try stmt.bindInt(4, part.time.created);
            try stmt.bindText(5, try std.json.Stringify.valueAlloc(self.arena, part, .{ .emit_null_optional_fields = false }));
            _ = try stmt.step();
        }
    }
};

/// A fixture database plus its arena and temporary directory; `report` loads,
/// prices and builds a report over an explicit time range.
pub const Scope = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    fixture: Fixture,

    pub fn init(name: []const u8) !*Scope {
        const scope = try std.testing.allocator.create(Scope);
        scope.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        scope.tmp = std.testing.tmpDir(.{});
        scope.fixture = try Fixture.open(scope.arena_state.allocator(), std.testing.io, &scope.tmp, name);
        return scope;
    }

    pub fn deinit(self: *Scope) void {
        self.fixture.close();
        self.tmp.cleanup();
        self.arena_state.deinit();
        std.testing.allocator.destroy(self);
    }

    pub fn arena(self: *Scope) Allocator {
        return self.arena_state.allocator();
    }

    pub fn report(self: *Scope, from: i64, to: i64) !review_types.ReviewReport {
        const arena_ = self.arena();
        const loaded = try opencode_review_db.load(arena_, std.testing.io, self.fixture.path, from, to);
        const table = try pricing.PriceTable.loadLeaky(arena_);
        review_metrics.priceSessions(&table, loaded.sessions);
        return review_report.build(arena_, .{
            .sessions = loaded.sessions,
            .range = .{ .from = from, .to = to, .label = "test" },
            .now_ms = to,
            .timezone = "UTC",
        });
    }
};
