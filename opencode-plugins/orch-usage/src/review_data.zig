//! What `orch-usage review` loads from `opencode.db` before it computes
//! anything: sessions with the messages that fall in the report range, each
//! assistant message with its tool calls. Plain data; slices live in the
//! per-command arena and no capability is stored.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const types = @import("types.zig");

pub const MessageKind = enum { assistant, user, compaction, other };

/// One tool call of an assistant message, reduced to what the review reads.
pub const ToolCall = struct {
    name: []const u8,
    status: []const u8 = "",
    /// `input.path`, `input.command`, `input.pattern`; "" when absent.
    path: []const u8 = "",
    command: []const u8 = "",
    pattern: []const u8 = "",
    /// `input.offset` / `input.limit` when they are numbers.
    offset: ?i64 = null,
    limit: ?i64 = null,
    /// `state.metadata.exit` when it is a number.
    exit_code: ?i64 = null,
    truncated: bool = false,
    /// UTF-8 size of the joined output text.
    output_bytes: u64 = 0,
    /// A shell output line that looks like a test/build failure.
    failure_text: bool = false,
    time_ms: i64,

    /// The tool errored or exited non-zero.
    pub fn failed(self: ToolCall) bool {
        if (mem.eql(u8, self.status, "error")) return true;
        return if (self.exit_code) |code| code != 0 else false;
    }

    pub fn isShell(self: ToolCall) bool {
        return mem.eql(u8, self.name, "shell") or mem.eql(u8, self.name, "bash");
    }
};

pub const Message = struct {
    kind: MessageKind,
    seq: i64 = 0,
    /// Creation time.
    time_ms: i64,
    /// Assistant only: completion time, 0 when still running.
    completed_ms: i64 = 0,
    provider_id: []const u8 = "",
    model_id: []const u8 = "",
    variant: ?[]const u8 = null,
    finish: []const u8 = "",
    tokens: types.Tokens = .{},
    tools: []const ToolCall = &.{},
    /// Filled by `review_metrics.priceSessions`: list value, null when unpriced.
    list_usd: ?f64 = null,
    free: bool = false,
};

pub const Session = struct {
    id: []const u8,
    title: []const u8,
    directory: []const u8,
    agent: ?[]const u8 = null,
    idle_outcome: ?[]const u8 = null,
    /// Has a parent and is not a fork of another session.
    is_subagent: bool,
    /// Messages a fork inherited from its parent (not counted in `messages`).
    inherited: u32 = 0,
    /// Messages created inside the report range, in sequence order.
    messages: []Message,
};

/// Everything the review needs from one database for one range.
pub const Loaded = struct {
    sessions: []Session,
};

/// The model key the report groups by: `provider/id` or `provider/id#variant`.
pub fn modelKey(arena: Allocator, message: Message) Allocator.Error![]const u8 {
    if (message.variant) |variant| return arena.print("{s}/{s}#{s}", .{ message.provider_id, message.model_id, variant });
    return arena.print("{s}/{s}", .{ message.provider_id, message.model_id });
}
