//! Where a session's tokens went: each assistant step's tokens and list value
//! are split equally across its tool calls and attributed to an activity
//! (reading, writing, fixing, verifying, ...). A step with no tools is
//! planning. This is an attribution, not a per-tool invoice.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_data = @import("review_data.zig");
const review_shell = @import("review_shell.zig");
const review_types = @import("review_types.zig");

const ActivityKey = review_types.ActivityKey;
const ToolClass = review_shell.ToolClass;

pub const Breakdown = struct {
    activities: []review_types.ActivityMetrics,
    tools: []review_types.ToolExpenditure,
};

/// After a failure the next steps count as fixing: three steps, or until a
/// verification succeeds.
const failure_window: u8 = 3;

const FailureState = struct {
    pending_steps: u8 = 0,
    verification_failed: bool = false,
};

fn classifyTool(tool: review_data.ToolCall, fixing: bool) ToolClass {
    const name = tool.name;
    if (mem.eql(u8, name, "read") or mem.eql(u8, name, "grep") or mem.eql(u8, name, "glob") or
        mem.eql(u8, name, "webfetch") or mem.eql(u8, name, "websearch"))
    {
        return .{ .category = .exploration, .key = name, .name = name };
    }
    if (mem.eql(u8, name, "edit") or mem.eql(u8, name, "write")) {
        return .{ .category = if (fixing) .fixing else .writing, .key = name, .name = name };
    }
    if (tool.isShell()) return review_shell.classify(tool.command);
    if (mem.eql(u8, name, "question")) return .{ .category = .interaction, .key = "question", .name = "question" };
    if (mem.eql(u8, name, "execute")) return .{ .category = .analysis, .key = "execute", .name = "execute" };
    const label = if (name.len == 0) "other" else name;
    return .{ .category = .other, .key = label, .name = label };
}

fn verificationFailed(tool: review_data.ToolCall) bool {
    return tool.failed() or tool.failure_text;
}

fn toolFailed(tool: review_data.ToolCall, class: ToolClass) bool {
    return if (class.category == .verification) verificationFailed(tool) else tool.failed();
}

fn updateFailureState(message: review_data.Message, classes: []const ToolClass, state: *FailureState) void {
    var failed_verification = false;
    var succeeded_verification = false;
    var any_failure = mem.eql(u8, message.finish, "error");
    for (message.tools, classes) |tool, class| {
        if (class.category == .verification) {
            if (verificationFailed(tool)) failed_verification = true;
            if (mem.eql(u8, tool.status, "completed") and !verificationFailed(tool)) succeeded_verification = true;
        }
        if (toolFailed(tool, class)) any_failure = true;
    }
    if (failed_verification) {
        state.verification_failed = true;
    } else if (succeeded_verification) {
        state.verification_failed = false;
    }
    if (any_failure) {
        state.pending_steps = failure_window;
    } else if (succeeded_verification) {
        state.pending_steps = 0;
    } else if (state.pending_steps > 0) {
        state.pending_steps -= 1;
    }
}

fn newActivities() [review_types.activity_count]review_types.ActivityMetrics {
    var list: [review_types.activity_count]review_types.ActivityMetrics = undefined;
    for (&list, 0..) |*item, i| {
        const key: ActivityKey = @fromBackingInt(@intCast(i));
        item.* = .{ .key = key, .label = review_types.activityLabel(key) };
    }
    return list;
}

/// Tools in first-seen order; `finalize` sorts them.
const ToolTable = struct {
    index: std.array_hash_map.String(usize) = .empty,
    items: std.ArrayList(review_types.ToolExpenditure) = .empty,

    fn entry(self: *ToolTable, arena: Allocator, class: ToolClass) Allocator.Error!*review_types.ToolExpenditure {
        const found = try self.index.getOrPut(arena, class.key);
        if (!found.found_existing) {
            found.value_ptr.* = self.items.items.len;
            try self.items.append(arena, .{ .key = class.key, .name = class.name, .category = class.category });
        }
        return &self.items.items[found.value_ptr.*];
    }
};

fn addStep(activity: *review_types.ActivityMetrics, tokens: @import("types.zig").Tokens, fraction: f64, usd: f64) void {
    activity.steps += fraction;
    activity.tokens.addScaled(tokens, fraction);
    activity.list_usd += usd * fraction;
}

/// Attribute every assistant message of `messages` (priced already).
pub fn compute(arena: Allocator, messages: []const review_data.Message) Allocator.Error!Breakdown {
    var activities = newActivities();
    var table: ToolTable = .{};
    var state: FailureState = .{};
    for (messages) |message| {
        if (message.kind != .assistant) continue;
        const classes = try arena.alloc(ToolClass, message.tools.len);
        for (message.tools, classes) |tool, *class| class.* = classifyTool(tool, state.pending_steps > 0 or state.verification_failed);
        const usd = message.list_usd orelse 0;
        if (classes.len == 0) {
            addStep(&activities[@backingInt(ActivityKey.planning)], message.tokens, 1, usd);
        } else {
            try attributeTools(arena, &activities, &table, message, classes, usd);
        }
        updateFailureState(message, classes, &state);
    }
    return finalize(arena, &activities, table.items.items);
}

fn attributeTools(
    arena: Allocator,
    activities: *[review_types.activity_count]review_types.ActivityMetrics,
    table: *ToolTable,
    message: review_data.Message,
    classes: []const ToolClass,
    usd: f64,
) Allocator.Error!void {
    const fraction = 1.0 / @as(f64, @floatFromInt(classes.len));
    for (message.tools, classes) |tool, base| {
        var class = base;
        if (toolFailed(tool, base)) class.category = .fixing;
        const activity = &activities[@backingInt(class.category)];
        activity.tool_calls += 1;
        addStep(activity, message.tokens, fraction, usd);
        const expenditure = try table.entry(arena, class);
        expenditure.calls += 1;
        expenditure.steps += fraction;
        expenditure.tokens.addScaled(message.tokens, fraction);
        expenditure.list_usd += usd * fraction;
    }
}

fn toolOrder(_: void, left: review_types.ToolExpenditure, right: review_types.ToolExpenditure) bool {
    if (left.list_usd != right.list_usd) return left.list_usd > right.list_usd;
    return left.calls > right.calls;
}

fn finalize(
    arena: Allocator,
    activities: *[review_types.activity_count]review_types.ActivityMetrics,
    tool_items: []review_types.ToolExpenditure,
) Allocator.Error!Breakdown {
    var activity_usd: f64 = 0;
    for (activities) |item| activity_usd += item.list_usd;
    for (activities) |*item| item.share = if (activity_usd > 0) item.list_usd / activity_usd else 0;
    const tools = try arena.dupe(review_types.ToolExpenditure, tool_items);
    var tool_usd: f64 = 0;
    for (tools) |item| tool_usd += item.list_usd;
    for (tools) |*item| item.share = if (tool_usd > 0) item.list_usd / tool_usd else 0;
    mem.sort(review_types.ToolExpenditure, tools, {}, toolOrder);
    return .{ .activities = try arena.dupe(review_types.ActivityMetrics, activities), .tools = tools };
}

/// Sum per-session activities into one list (share recomputed).
pub fn mergeActivities(arena: Allocator, lists: []const []const review_types.ActivityMetrics) Allocator.Error![]review_types.ActivityMetrics {
    var merged = newActivities();
    for (lists) |list| {
        for (list) |item| {
            const target = &merged[@backingInt(item.key)];
            target.steps += item.steps;
            target.tool_calls += item.tool_calls;
            target.tokens.addShare(item.tokens);
            target.list_usd += item.list_usd;
        }
    }
    return (try finalize(arena, &merged, &.{})).activities;
}

/// Sum per-session tool expenditure into one list (share recomputed, sorted).
pub fn mergeTools(arena: Allocator, lists: []const []const review_types.ToolExpenditure) Allocator.Error![]review_types.ToolExpenditure {
    var table: ToolTable = .{};
    for (lists) |list| {
        for (list) |item| {
            const target = try table.entry(arena, .{ .category = item.category, .key = item.key, .name = item.name });
            target.calls += item.calls;
            target.steps += item.steps;
            target.tokens.addShare(item.tokens);
            target.list_usd += item.list_usd;
        }
    }
    var empty = newActivities();
    return (try finalize(arena, &empty, table.items.items)).tools;
}
