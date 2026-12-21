//! Plain-text rendering for terminals. `snapshot`: providers agent;
//! `allowance`: allowance agent.
const std = @import("std");
const mem = std.mem;
const types = @import("types.zig");

test "snapshot text names accounts and errors" {
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const rows = [_]types.Row{
        .{ .id = "openai.a.five_hour", .provider_id = "openai", .account = "Plus", .label = "5h", .value_text = "88% left", .detail_text = "resets in 1h 0m" },
        .{ .id = "openai.a.weekly", .provider_id = "openai", .account = "Plus", .label = "Weekly", .value_text = "60% left" },
    };
    const providers = [_]types.ProviderResult{.{ .id = "openai", .name = "OpenAI", .ok = false, .error_text = "second login failed", .rows = &rows }};
    try snapshot(&out, .{ .generated_at_ms = 0, .providers = &providers });
    try std.testing.expectEqualStrings(
        "OpenAI\n  error: second login failed\n  Plus\n    5h      88% left  resets in 1h 0m\n    Weekly  60% left\n",
        out.buffered(),
    );
}

test "a long label widens the columns instead of pushing them" {
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const rows = [_]types.Row{
        .{ .id = "g.1", .provider_id = "google-agy", .label = "Gemini Weekly", .value_text = "9% left", .detail_text = "resets in 1d 2h" },
        .{ .id = "g.2", .provider_id = "google-agy", .label = "Claude/GPT Weekly", .value_text = "100% left", .detail_text = "resets in 2d 2h" },
    };
    const providers = [_]types.ProviderResult{.{ .id = "google-agy", .name = "Google AGY", .ok = true, .rows = &rows }};
    try snapshot(&out, .{ .generated_at_ms = 0, .providers = &providers });
    try std.testing.expectEqualStrings(
        "Google AGY\n  Gemini Weekly      9% left    resets in 1d 2h\n  Claude/GPT Weekly  100% left  resets in 2d 2h\n",
        out.buffered(),
    );
}

pub fn snapshot(out: *std.Io.Writer, value: types.Snapshot) !void {
    for (value.providers) |provider| {
        try out.print("{s}\n", .{provider.name});
        if (provider.error_text) |reason| try out.print("  error: {s}\n", .{reason});
        // Columns fit the longest label and value of the provider, whatever the
        // account, so "Claude/GPT Weekly" does not push the rest.
        var label_width: usize = 0;
        var value_width: usize = 0;
        for (provider.rows) |row| {
            label_width = @max(label_width, row.label.len);
            value_width = @max(value_width, row.value_text.len);
        }
        var previous_account: ?[]const u8 = null;
        for (provider.rows) |row| {
            // Rows of one login are adjacent: name the account when it changes.
            if (row.account) |account| {
                if (previous_account == null or !mem.eql(u8, previous_account.?, account)) {
                    try out.print("  {s}\n", .{account});
                }
            }
            previous_account = row.account;
            try out.writeAll(if (row.account == null) "  " else "    ");
            try out.writeAll(row.label);
            try out.splatByteAll(' ', label_width - row.label.len + 2);
            try out.writeAll(row.value_text);
            if (row.detail_text.len > 0) {
                try out.splatByteAll(' ', value_width - row.value_text.len + 2);
                try out.writeAll(row.detail_text);
            }
            try out.writeByte('\n');
        }
    }
}

pub fn allowance(out: *std.Io.Writer, value: types.AllowanceReport) !void {
    if (value.month_spend_text.len > 0) {
        const label = if (value.month_label.len > 0) value.month_label else "Month spend";
        try out.print("{s}: {s}\n", .{ label, value.month_spend_text });
    }
    if (value.pools.len == 0) {
        try out.writeAll("No subscription pools yet.\n");
        return;
    }
    for (value.pools) |pool| {
        try out.print("{s}", .{pool.label});
        if (pool.cap_text.len > 0) try out.print("  {s}", .{pool.cap_text});
        if (pool.spend_month_text.len > 0) try out.print("  ({s} this month)", .{pool.spend_month_text});
        try out.writeByte('\n');
        for (pool.models) |model| try allowanceModel(out, model);
    }
}

fn allowanceModel(out: *std.Io.Writer, model: types.ModelMultiplier) !void {
    try out.print("  {s:<32} {s}\n", .{ model.model_id, model.value_text });
}
