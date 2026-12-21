//! Types of `orch-usage review`. `ReviewReport` is both what the metrics code
//! computes and what `review report --json` prints (snake_case, like
//! `types.zig`); `*_text` fields are display-ready strings a UI can show as they
//! are. Slices are owned by the per-command arena. No capability is stored here.
const std = @import("std");
const types = @import("types.zig");

pub const ActivityKey = enum {
    exploration,
    analysis,
    writing,
    fixing,
    verification,
    planning,
    interaction,
    other,
};

pub const activity_count = std.enums.values(ActivityKey).len;

pub fn activityLabel(key: ActivityKey) []const u8 {
    return switch (key) {
        .exploration => "Exploration (reading code)",
        .analysis => "Analysis / ad-hoc tooling",
        .writing => "Writing code",
        .fixing => "Fixing / failure handling",
        .verification => "Verification (tests/lint/build)",
        .planning => "Planning / reasoning-only",
        .interaction => "Interaction (questions)",
        .other => "Other tooling",
    };
}

/// A step's tokens split across its tool calls, so the parts are fractional.
pub const TokenShare = struct {
    input: f64 = 0,
    output: f64 = 0,
    reasoning: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,

    pub fn addScaled(self: *TokenShare, tokens: types.Tokens, fraction: f64) void {
        self.input += @as(f64, @floatFromInt(tokens.input)) * fraction;
        self.output += @as(f64, @floatFromInt(tokens.output)) * fraction;
        self.reasoning += @as(f64, @floatFromInt(tokens.reasoning)) * fraction;
        self.cache_read += @as(f64, @floatFromInt(tokens.cache_read)) * fraction;
        self.cache_write += @as(f64, @floatFromInt(tokens.cache_write)) * fraction;
    }

    pub fn addShare(self: *TokenShare, other: TokenShare) void {
        self.input += other.input;
        self.output += other.output;
        self.reasoning += other.reasoning;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
    }
};

pub const ActivityMetrics = struct {
    key: ActivityKey,
    label: []const u8,
    steps: f64 = 0,
    tool_calls: u32 = 0,
    tokens: TokenShare = .{},
    list_usd: f64 = 0,
    /// Share of the activities' total list value, 0..1.
    share: f64 = 0,
};

pub const ToolExpenditure = struct {
    /// Stable key such as `read` or `shell:test`.
    key: []const u8,
    /// Display name such as `shell (test)`.
    name: []const u8,
    category: ActivityKey,
    calls: u32 = 0,
    steps: f64 = 0,
    tokens: TokenShare = .{},
    list_usd: f64 = 0,
    share: f64 = 0,
};

pub const SessionMetrics = struct {
    session_id: []const u8,
    title: []const u8,
    directory: []const u8,
    is_subagent: bool,
    agent: ?[]const u8 = null,
    models: []const []const u8 = &.{},
    active_ms: i64 = 0,
    idle_ms: i64 = 0,
    span_ms: i64 = 0,
    user_turns: u32 = 0,
    steps: u32 = 0,
    free_model_calls: u32 = 0,
    tool_calls: u32 = 0,
    failed_tool_calls: u32 = 0,
    failed_commands: u32 = 0,
    compactions: u32 = 0,
    tokens: types.Tokens = .{},
    list_usd: f64 = 0,
    unpriced_steps: u32 = 0,
    context_p50: u64 = 0,
    context_p90: u64 = 0,
    context_max: u64 = 0,
    reasoning_share: f64 = 0,
    redundant_reads: u32 = 0,
    repeated_commands: u32 = 0,
    failed_command_retries: u32 = 0,
    edited_files: u32 = 0,
    most_edited_file: ?[]const u8 = null,
    most_edited_file_count: u32 = 0,
    largest_tool_output_bytes: u64 = 0,
    largest_tool_output_name: ?[]const u8 = null,
    inherited_messages: u32 = 0,
    last_activity_ms: ?i64 = null,
    outcome: ?[]const u8 = null,
    activities: []const ActivityMetrics = &.{},
    tools: []const ToolExpenditure = &.{},
    pre_edit_usd: f64 = 0,
    pre_edit_steps: u32 = 0,
    has_edit: bool = false,
    /// Ready to show: `1.5h`, `$0.42`.
    active_text: []const u8 = "",
    list_text: []const u8 = "",
    /// Short flags such as `3 redundant reads`.
    flags: []const []const u8 = &.{},
};

pub const Totals = struct {
    sessions: u32 = 0,
    subagent_sessions: u32 = 0,
    user_turns: u32 = 0,
    steps: u32 = 0,
    free_model_calls: u32 = 0,
    tool_calls: u32 = 0,
    failed_tool_calls: u32 = 0,
    failed_commands: u32 = 0,
    compactions: u32 = 0,
    active_ms: i64 = 0,
    idle_ms: i64 = 0,
    tokens: types.Tokens = .{},
    list_usd: f64 = 0,
    unpriced_steps: u32 = 0,
    pre_edit_usd: f64 = 0,
    pre_edit_steps: u32 = 0,
    sessions_with_edit: u32 = 0,
    active_text: []const u8 = "",
    idle_text: []const u8 = "",
    list_text: []const u8 = "",
    /// `13.04M input · 3075K output · 454.8M cache read`.
    tokens_text: []const u8 = "",
    /// `17.0 steps/prompt · 1.3 tool calls/step · 49% reasoning`.
    rates_text: []const u8 = "",
};

pub const ModelMetrics = struct {
    /// `provider/model#variant`.
    key: []const u8,
    provider_id: []const u8,
    model_id: []const u8,
    variant: ?[]const u8 = null,
    steps: u32 = 0,
    tokens: types.Tokens = .{},
    list_usd: f64 = 0,
    unpriced_steps: u32 = 0,
    list_text: []const u8 = "",
};

pub const RepeatedRead = struct { path: []const u8, reads: u32, exact_repeats: u32 };
pub const GrepRepeat = struct { pattern: []const u8, calls: u32 };

pub const ExplorationStats = struct {
    read_calls: u32 = 0,
    unique_read_paths: u32 = 0,
    full_file_reads: u32 = 0,
    range_reads: u32 = 0,
    truncated_reads: u32 = 0,
    read_output_bytes: u64 = 0,
    read_amplification: f64 = 0,
    exact_repeats: u32 = 0,
    redundant_repeats: u32 = 0,
    post_compaction_repeats: u32 = 0,
    edited_repeats: u32 = 0,
    grep_calls: u32 = 0,
    unique_grep_patterns: u32 = 0,
    repeated_grep_patterns: u32 = 0,
    edit_calls: u32 = 0,
    unique_edited_files: u32 = 0,
    files_read_then_edited: u32 = 0,
    files_read_never_edited: u32 = 0,
    top_repeated_reads: []const RepeatedRead = &.{},
    top_grep_patterns: []const GrepRepeat = &.{},
};

/// The latest stored quota reading of one row, from orch-usage's own history.
pub const QuotaLine = struct {
    provider_id: []const u8,
    row_id: []const u8,
    /// `Weekly`, `5h`, ... with the plan or pool in front when there is one.
    label: []const u8,
    /// Which login the line belongs to, when its provider has more than one
    /// (the account name, or `login 2`); "" otherwise. Never an id.
    account: []const u8 = "",
    window: ?types.Window = null,
    percent_remaining: f64,
    resets_at_ms: ?i64 = null,
    /// When the reading was taken.
    read_at_ms: i64,
    /// Ready to show: `42% left`.
    value_text: []const u8,
    /// Ready to show: `resets Dec 17, 15:04`, or "".
    detail_text: []const u8 = "",
    /// At or below 20% left.
    low: bool = false,
};

pub const LabelOutcome = enum { useful, rework, abandoned, explore };

pub const SessionLabel = struct {
    session_id: []const u8,
    outcome: LabelOutcome,
    note: ?[]const u8 = null,
    task_type: ?[]const u8 = null,
    updated_at_ms: i64 = 0,
};

pub const LabelSummary = struct {
    outcome: LabelOutcome,
    sessions: u32,
    list_usd: f64,
    list_text: []const u8 = "",
};

pub const DoneItem = struct {
    id: []const u8,
    created_at_ms: i64,
    text: []const u8,
    session_id: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
};

pub const ReviewReport = struct {
    version: u32 = 1,
    /// `YYYY-MM-DD` or `last N days`.
    day: []const u8,
    timezone: []const u8,
    from_ms: i64,
    to_ms: i64,
    generated_at_ms: i64,
    quota: []const QuotaLine = &.{},
    totals: Totals = .{},
    /// `Understanding 66% · Writing 2% · Fix+verify 2% · Planning 12% · Other 18%`
    /// (share of list value); "" when nothing was attributed.
    categories_text: []const u8 = "",
    sessions: []const SessionMetrics = &.{},
    models: []const ModelMetrics = &.{},
    activities: []const ActivityMetrics = &.{},
    tools: []const ToolExpenditure = &.{},
    exploration: ExplorationStats = .{},
    labels: []const SessionLabel = &.{},
    label_summary: []const LabelSummary = &.{},
    /// Sessions with list value that have no label yet.
    unlabeled_sessions: u32 = 0,
    done: []const DoneItem = &.{},
    experiments: []const []const u8 = &.{},
    /// Things the reader should know about the report itself, such as a state
    /// file that could not be read; empty when everything loaded.
    notes: []const []const u8 = &.{},
};
