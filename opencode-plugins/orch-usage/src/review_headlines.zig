//! The headline lines of a review as display-ready strings: the token split and
//! the per-prompt rates, stored in the totals (`tokens_text`, `rates_text`) so
//! the Markdown and the UIs show the same text. The activity split
//! (`categories_text`) is `review_render_cost.categoriesText`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_experiments = @import("review_experiments.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");
const types = @import("types.zig");

/// `13.04M input · 3075K output · 454.8M cache read` (output includes reasoning).
pub fn tokensText(arena: Allocator, tokens: types.Tokens) Allocator.Error![]const u8 {
    return arena.print("{d}M input · {d}K output · {d}M cache read", .{
        rounded(@as(f64, @floatFromInt(tokens.input)) / 1_000_000, 100),
        rounded(@as(f64, @floatFromInt(tokens.output + tokens.reasoning)) / 1_000, 1),
        rounded(@as(f64, @floatFromInt(tokens.cache_read)) / 1_000_000, 10),
    });
}

/// `17.0 steps/prompt · 1.3 tool calls/step · 49% reasoning`.
pub fn ratesText(arena: Allocator, totals: review_types.Totals) Allocator.Error![]const u8 {
    return arena.print("{d:.1} steps/prompt · {d:.1} tool calls/step · {s} reasoning", .{
        ratio(totals.steps, totals.user_turns),
        ratio(totals.tool_calls, totals.steps),
        try review_time.formatPercent(arena, review_experiments.reasoningShare(totals)),
    });
}

/// JavaScript `Math.round(value * scale) / scale`.
fn rounded(value: f64, scale: f64) f64 {
    return review_time.jsRound(value * scale) / scale;
}

fn ratio(numerator: anytype, denominator: anytype) f64 {
    if (denominator == 0) return 0;
    return @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator));
}
