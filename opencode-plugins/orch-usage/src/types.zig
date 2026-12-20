//! Shared data types for orch-usage. Every module produces or consumes these;
//! the JSON the CLI prints is exactly `std.json.Stringify` of them, so field
//! names are the wire contract (snake_case). Change a field here only together
//! with `DESIGN.md` and the JS consumers in `plugin/` and `rune/`.
//!
//! These are plain data: no allocator, `Io` or other capability is stored
//! (allocation rule 1). Slices are owned by whoever built the value, normally
//! a per-command arena.
const std = @import("std");

/// One OpenCode login, as the server plugin's integration API returns it, or
/// as the standalone CLI reads it from `opencode.db`. `id` is the credential
/// row id; messages carry the same id in `Message.credential_id`, which is how
/// burn is attributed to an account.
pub const Credential = struct {
    id: []const u8,
    integration_id: []const u8,
    label: []const u8 = "",
    active: bool = false,
    /// Provider-specific secret payload (OAuth tokens, API key, ...), passed
    /// through untouched. Never print it.
    value: std.json.Value = .null,
};

/// Quota window length. `other` covers balances and unknown cadences.
pub const Window = enum { five_hour, daily, weekly, monthly, other };

/// One quota line, display-ready: UIs draw `label`, `value_text` and
/// `detail_text` as they are and use the raw numbers only for meters/sorting.
pub const Row = struct {
    /// Unique within a snapshot and stable across runs and across adding or
    /// removing other logins: `<provider_id>[.<pool>].<key>`, plus
    /// `.<sanitized full credential id>` before `<key>` for providers with one
    /// row set per login (`openai.<credential>.weekly`). Never derive meaning
    /// from it; use `provider_id`, `pool`, `credential_id` and `window`.
    id: []const u8,
    provider_id: []const u8,
    /// Account name shown to the user, for example "Plus".
    account: ?[]const u8 = null,
    /// `Credential.id` of the login this row belongs to; null when the
    /// provider has a single shared quota.
    credential_id: ?[]const u8 = null,
    /// The quota pool inside the provider this row meters, set by the provider:
    /// `gemini` / `claude_gpt` (Antigravity), `weekly_fable`, `weekly_opus`,
    /// `weekly_sonnet` (Anthropic's per-model weekly limits), or "" when the row meters the provider's whole quota.
    /// The allowance estimator routes messages by this, never by parsing `id`.
    pool: []const u8 = "",
    /// The subscription plan behind this row, lower-case as the provider
    /// reports it (`plus`, `go`, `pro`, `max_5x`, ...), or "" when unknown.
    /// The allowance estimator prices the plan by `provider_id` + `plan`.
    plan: []const u8 = "",
    /// Short label: "5h", "Weekly", "Monthly", "Balance".
    label: []const u8,
    window: ?Window = null,
    /// Percent left, 0..100 (may be below 0 when over quota).
    percent_remaining: ?f64 = null,
    resets_at_ms: ?i64 = null,
    /// Ready to show: "42% left", "$3.10 left", "Unlimited".
    value_text: []const u8,
    /// Ready to show: "resets in 3h 12m" (relative to `generated_at_ms`), or "".
    detail_text: []const u8 = "",
    /// True when this is the last good reading served from the cache because
    /// the provider is rate limiting (`detail_text` says how old it is). A
    /// stale row is shown but never recorded as a new reading.
    stale: bool = false,
};

pub const ProviderResult = struct {
    /// `openai`, `anthropic`, `google-agy`, `opencode-go`.
    id: []const u8,
    name: []const u8,
    ok: bool,
    /// Scrubbed, user-facing reason when `ok` is false. Never contains secrets.
    error_text: ?[]const u8 = null,
    rows: []const Row = &.{},
};

/// Answer of `orch-usage quota`.
pub const Snapshot = struct {
    version: u32 = 1,
    generated_at_ms: i64,
    providers: []const ProviderResult,
};

/// One sampled quota reading, stored in the history database.
pub const Reading = struct {
    t_ms: i64,
    row_id: []const u8,
    provider_id: []const u8,
    credential_id: ?[]const u8 = null,
    /// `Row.pool` of the row this reading came from.
    pool: []const u8 = "",
    /// `Row.plan` of the row this reading came from.
    plan: []const u8 = "",
    /// `Row.account` of the row this reading came from: the name the user knows the login by
    /// ("Plus", "Work", "Max 5x"), or "" when the row had none.
    account: []const u8 = "",
    window: ?Window = null,
    percent_remaining: f64,
    resets_at_ms: ?i64 = null,
};

pub const Tokens = struct {
    input: u64 = 0,
    output: u64 = 0,
    reasoning: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    /// Part of `cache_write` written to Anthropic's 1-hour cache (billed at twice the input
    /// rate instead of 1.25x); only the Claude Code logs report the split. 0 when unknown.
    cache_write_1h: u64 = 0,
};

/// One assistant message from `opencode.db`.
pub const Message = struct {
    id: []const u8,
    session_id: []const u8,
    time_ms: i64,
    provider_id: []const u8,
    model_id: []const u8,
    /// The login that served the message; null for old rows without one.
    credential_id: ?[]const u8 = null,
    tokens: Tokens = .{},
    /// What OpenCode recorded (0 for subscription providers).
    cost_usd: f64 = 0,
};

pub const Confidence = enum { low, medium, high };

/// One model's observed multiplier inside a quota pool.
pub const ModelMultiplier = struct {
    provider_id: []const u8,
    model_id: []const u8,
    /// Plan dollars consumed per real-API dollar; null until observed.
    multiplier: ?f64 = null,
    /// Relative to the pool's baseline model (baseline = 1.0).
    relative: ?f64 = null,
    samples: u32 = 0,
    confidence: Confidence = .low,
    /// API-priced spend in the report range.
    api_usd: f64 = 0,
    /// List-price dollars the plan buys per plan dollar for this model ("cap multiplier",
    /// `1 / multiplier`); null until observed or without a plan price.
    cap_multiplier: ?f64 = null,
    /// List-price dollars of this model the plan allows per month (`plan_usd_month / multiplier`;
    /// independent of the plan price); null until observed.
    cap_usd_month: ?f64 = null,
    /// Half-width of the 68% interval around `multiplier` as a fraction of it (0.08 is ±8%),
    /// from bootstrapping the joint fit; null when the multiplier did not come from it.
    range: ?f64 = null,
    /// `multiplier` from intervals dominated by this model alone (no joint fit), to cross-check
    /// the joint one; null without such intervals.
    clean_multiplier: ?f64 = null,
    /// Ready to show, e.g. "≈42× list ($4.2k/mo cap) ±8%".
    value_text: []const u8,
};

/// One subscription pool (a provider account, or a shared model family pool).
pub const AllowancePool = struct {
    /// For example `openai:<credential_id>`, `google-agy.claude_gpt`, `opencode-go`.
    id: []const u8,
    label: []const u8,
    plan_usd_month: ?f64 = null,
    baseline_model: ?[]const u8 = null,
    models: []const ModelMultiplier = &.{},
    /// Share of observed burn no clean interval could attribute, 0..1.
    unattributed_share: f64 = 0,
    /// Ready to show, e.g. "12% of burn unattributed"; "" when none.
    unattributed_text: []const u8 = "",
    /// List-price dollars per plan dollar and per month for the pool's own mix of models (each
    /// weighted by its API spend); null until some model has a multiplier.
    cap_multiplier: ?f64 = null,
    cap_usd_month: ?f64 = null,
    /// Ready to show overall blended result, e.g. "≈42× list ($4.2k/mo cap)"; "" until observed.
    cap_text: []const u8 = "",
    /// Calendar month-to-date API list-price spend attributed to this pool.
    spend_month_usd: f64 = 0,
    /// Ready to show, e.g. "$48.20".
    spend_month_text: []const u8 = "",
    /// Ready to show, e.g. "Plus · $20/mo · ≈14× list".
    summary_text: []const u8 = "",
    note: []const u8 = "",
};

/// Answer of `orch-usage allowance`.
pub const AllowanceReport = struct {
    version: u32 = 1,
    generated_at_ms: i64,
    /// Local calendar month key for the accumulated spend, e.g. "2026-12".
    month: []const u8 = "",
    /// Ready to show label, e.g. "December spend".
    month_label: []const u8 = "",
    /// Total calendar month-to-date API list-price spend across all sources (deduplicated).
    month_spend_usd: f64 = 0,
    /// Ready to show, e.g. "$123.45".
    month_spend_text: []const u8 = "",
    /// Total stored interval samples used to fit this report.
    sample_count: u32 = 0,
    pools: []const AllowancePool,
};
