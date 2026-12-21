//! Real-API prices for messages, from the embedded models.dev snapshot plus
//! local overrides. Owner: data-layer agent.
//!
//! The snapshot (`src/data/modelsdev-pricing.min.json`, USD per 1M tokens) is
//! the newer of the opencode-quota bundled list and its downloaded runtime list,
//! with models models.dev retired kept. Build a `PriceTable` once per command at
//! the boundary and pass it to `apiCostUsd`; `isFree` needs no table.
//!
//! Model resolution follows `opencode-quota/src/lib/pricing-key.ts`:
//! 1. A `vendor/model` id yields a provider hint and a model id.
//! 2. The model id is normalized (`antigravity-` prefix dropped, dotted Claude
//!    versions `4.5` → `4-5`, Zen's `big-pickle` → `glm-4.7`).
//! 3. Providers are tried in order: the source provider (after the aliases
//!    below), the `vendor/` hint, the one provider whose list has the model, and
//!    the official vendor guessed from the model name (`claude*` → anthropic,
//!    `gemini*` → google, `gpt*` → openai, ...). Subscription gateways such as
//!    `opencode-go`, `google-agy`, `antigravity` and `opencode` are in none of
//!    the lists, so they are priced at their underlying vendor's list price.
//! 4. Inside a provider the model id is tried as is, without a `-free` suffix,
//!    without `-thinking`, plus the Moonshot, Gemini (`-preview`) and Claude
//!    (previous minor version) fallbacks of the TypeScript resolver.
//! Overrides win over the snapshot: DeepSeek V4.1 Flash (peak and off-peak
//! rates, UTC weekdays 01-04 and 06-10), Claude Haiku 5.5 (long-prompt tier) and
//! Gemini 4 Argon, as in `allowance-report.ts`.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const types = @import("types.zig");

const snapshot_json = @embedFile("data/modelsdev-pricing.min.json");

/// USD per 1M tokens. A missing cache rate costs as input, a missing
/// reasoning rate as output (the models.dev convention).
pub const Rates = struct {
    input: ?f64 = null,
    output: ?f64 = null,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    reasoning: ?f64 = null,
};

const ModelRates = std.json.ArrayHashMap(Rates);

const Snapshot = struct {
    providers: std.json.ArrayHashMap(ModelRates),
};

/// The parsed price list: a view over the arena it was built in.
pub const PriceTable = struct {
    providers: std.json.ArrayHashMap(ModelRates),

    /// Parse the embedded snapshot into `arena`; nothing is freed separately.
    pub fn loadLeaky(arena: Allocator) !PriceTable {
        return fromJsonLeaky(arena, snapshot_json);
    }

    fn fromJsonLeaky(arena: Allocator, json: []const u8) !PriceTable {
        const parsed = try std.json.parseFromSliceLeaky(Snapshot, arena, json, .{ .ignore_unknown_fields = true });
        return .{ .providers = parsed.providers };
    }

    fn rates(self: *const PriceTable, provider: []const u8, model: []const u8) ?Rates {
        const models = self.providers.map.get(provider) orelse return null;
        return models.map.get(model);
    }

    fn hasProvider(self: *const PriceTable, provider: []const u8) bool {
        return self.providers.map.contains(provider);
    }

    /// The only provider whose list has `model`, when exactly one has it.
    fn uniqueProviderOf(self: *const PriceTable, model: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        var it = self.providers.map.iterator();
        while (it.next()) |entry| {
            if (!entry.value_ptr.map.contains(model)) continue;
            if (found != null) return null;
            found = entry.key_ptr.*;
        }
        return found;
    }

    fn anyProviderHas(self: *const PriceTable, model: []const u8) bool {
        var it = self.providers.map.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.map.contains(model)) return true;
        }
        return false;
    }
};

/// Claude subscription harnesses: their messages draw on the Anthropic quota and
/// are priced at Anthropic's list price.
const claude_harness_providers = [_][]const u8{ "claude-agent", "claude-code" };

/// SINGLE PLACE TO UPDATE when OpenCode's Claude aliases move to new versions:
/// the short model ids the harnesses use, and the Anthropic ids they stand for
/// (OpenCode's catalog as of this snapshot). Explicit ids such as
/// `claude-opus-4-8` are not aliases and resolve through the normal Claude path.
const claude_aliases = [_]struct { alias: []const u8, model: []const u8 }{
    .{ .alias = "opus", .model = "claude-opus-5-5" },
    .{ .alias = "sonnet", .model = "claude-sonnet-5-5" },
    .{ .alias = "fable", .model = "claude-fable-5-2" },
    .{ .alias = "haiku", .model = "claude-haiku-5-5" },
};

/// The Anthropic id for a harness alias; `model` itself for anything else.
fn claudeAliasTarget(provider_id: []const u8, model: []const u8) []const u8 {
    for (claude_harness_providers) |harness| {
        if (!std.ascii.eqlIgnoreCase(provider_id, harness)) continue;
        for (claude_aliases) |entry| {
            if (std.ascii.eqlIgnoreCase(model, entry.alias)) return entry.model;
        }
    }
    return model;
}

/// Longest model id that is priced; longer ids are unknown.
const max_model_len = 160;
const Scratch = [max_model_len + 16]u8;

/// What the message would have cost at the provider's public API price, or
/// null when the model has no known price. `at_ms` (UTC epoch milliseconds,
/// normally `Message.time_ms`) selects time-dependent rates such as DeepSeek's
/// peak hours.
pub fn apiCostUsd(table: *const PriceTable, provider_id: []const u8, model_id: []const u8, tokens: types.Tokens, at_ms: i64) ?f64 {
    // SAFETY: normalizeModel writes the bytes it returns before they are read.
    var buf: Scratch = undefined;
    const model = splitModel(model_id);
    const normalized = normalizeModel(&buf, claudeAliasTarget(provider_id, model.name)) orelse return null;
    const rates = overrideRates(normalized, tokens, at_ms) orelse
        resolveRates(table, provider_id, model.hint, normalized) orelse return null;
    return costOf(rates, tokens);
}

/// Free or Zen models that never draw on a subscription pool
/// (`provider_id == "opencode"`, or a `-free` / `:free` model suffix).
pub fn isFree(provider_id: []const u8, model_id: []const u8) bool {
    if (mem.eql(u8, provider_id, "opencode")) return true;
    return endsWithIgnoreCase(model_id, "-free") or endsWithIgnoreCase(model_id, ":free");
}

/// Extra cost of cache writes that went to the 1-hour cache: Anthropic bills them at twice the
/// input rate, while the list carries the 5-minute rate (1.25x). Zero without a 1h split or a
/// cache write rate to correct.
fn longCacheSurcharge(rates: Rates, tokens: types.Tokens) f64 {
    const write_rate = rates.cache_write orelse return 0;
    const input_rate = rates.input orelse return 0;
    const extra_rate = @max(0, 2 * input_rate - write_rate);
    return @as(f64, @floatFromInt(@min(tokens.cache_write_1h, tokens.cache_write))) * extra_rate;
}

fn costOf(rates: Rates, tokens: types.Tokens) f64 {
    const input_rate = rates.input orelse 0;
    const output_rate = rates.output orelse 0;
    const total = longCacheSurcharge(rates, tokens) + @as(f64, @floatFromInt(tokens.input)) * input_rate +
        @as(f64, @floatFromInt(tokens.output)) * output_rate +
        @as(f64, @floatFromInt(tokens.reasoning)) * (rates.reasoning orelse output_rate) +
        @as(f64, @floatFromInt(tokens.cache_read)) * (rates.cache_read orelse input_rate) +
        @as(f64, @floatFromInt(tokens.cache_write)) * (rates.cache_write orelse input_rate);
    return total / 1_000_000.0;
}

// --- overrides -------------------------------------------------------------

const deepseek_flash_off_peak: Rates = .{ .input = 0.15, .output = 0.6, .cache_read = 0.003, .cache_write = 0, .reasoning = 0.6 };
const deepseek_flash_peak: Rates = .{ .input = 0.3, .output = 1.2, .cache_read = 0.006, .cache_write = 0, .reasoning = 1.2 };
const haiku_small: Rates = .{ .input = 0.1, .output = 0.5, .cache_read = 0.01, .cache_write = 0.125, .reasoning = 0.5 };
const haiku_large: Rates = .{ .input = 0.5, .output = 2.5, .cache_read = 0.05, .cache_write = 0.625, .reasoning = 2.5 };
const haiku_large_prompt_tokens = 100_000;
const gemini_argon: Rates = .{ .input = 2, .output = 10, .cache_read = 0.1, .cache_write = 0, .reasoning = 10 };

fn overrideRates(model: []const u8, tokens: types.Tokens, at_ms: i64) ?Rates {
    if (mem.eql(u8, model, "deepseek-v4.1-flash")) {
        return if (isDeepSeekPeak(at_ms)) deepseek_flash_peak else deepseek_flash_off_peak;
    }
    if (mem.eql(u8, model, "claude-haiku-5-5")) {
        const prompt_tokens = tokens.input +| tokens.cache_read +| tokens.cache_write;
        return if (prompt_tokens > haiku_large_prompt_tokens) haiku_large else haiku_small;
    }
    if (mem.eql(u8, model, "gemini-4-argon")) return gemini_argon;
    return null;
}

/// DeepSeek's peak hours: UTC weekdays, 01:00-04:00 and 06:00-10:00.
fn isDeepSeekPeak(at_ms: i64) bool {
    const days = @divFloor(at_ms, std.time.ms_per_day);
    // 1970-01-01 was a Thursday; 0 = Sunday.
    const weekday = @mod(days + 4, 7);
    if (weekday == 0 or weekday == 6) return false;
    const hour = @divFloor(@mod(at_ms, std.time.ms_per_day), std.time.ms_per_hour);
    return (hour >= 1 and hour < 4) or (hour >= 6 and hour < 10);
}

// --- resolution ------------------------------------------------------------

const ModelId = struct { hint: ?[]const u8, name: []const u8 };

/// `vendor/model` → hint and name; the last `/` splits (OpenRouter ids nest).
fn splitModel(raw: []const u8) ModelId {
    const trimmed = mem.trim(u8, raw, " ");
    const slash = mem.findLast(u8, trimmed, "/") orelse return .{ .hint = null, .name = trimmed };
    return .{ .hint = trimmed[0..slash], .name = trimmed[slash + 1 ..] };
}

/// Copy `raw` into `buf` with the id fixes applied; null when it does not fit.
fn normalizeModel(buf: *Scratch, raw: []const u8) ?[]const u8 {
    var name = mem.trim(u8, raw, " ");
    if (name.len > max_model_len) return null;
    if (name.len >= "antigravity-".len and std.ascii.eqlIgnoreCase(name[0.."antigravity-".len], "antigravity-")) {
        name = name["antigravity-".len..];
    }
    if (std.ascii.eqlIgnoreCase(name, "big-pickle")) name = "glm-4.7";
    if (name.len == 0) return null;
    const out = buf[0..name.len];
    @memcpy(out, name);
    if (mem.find(u8, out, "claude-") != null) dottedVersionsToDashes(out);
    return out;
}

/// `claude-opus-4.5` → `claude-opus-4-5`: a `.` between two digits becomes `-`.
fn dottedVersionsToDashes(text: []u8) void {
    if (text.len < 3) return;
    for (1..text.len - 1) |i| {
        if (text[i] == '.' and std.ascii.isDigit(text[i - 1]) and std.ascii.isDigit(text[i + 1])) text[i] = '-';
    }
}

fn normalizeProvider(raw: ?[]const u8, buf: *[64]u8) ?[]const u8 {
    const value = mem.trim(u8, raw orelse return null, " ");
    if (value.len == 0 or value.len > buf.len or std.ascii.eqlIgnoreCase(value, "unknown")) return null;
    const lowered = std.ascii.lowerString(buf, value);
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "github-copilot", "openai" },
        .{ "copilot-chat", "openai" },
        .{ "chatgpt", "openai" },
        .{ "codex", "openai" },
        .{ "claude-agent", "anthropic" },
        .{ "claude-code", "anthropic" },
        .{ "kimi-for-coding", "moonshotai" },
        .{ "kimi", "moonshotai" },
        .{ "kimi-code", "moonshotai" },
        .{ "kimi-code-plan-global", "moonshotai" },
        .{ "kimi-code-plan-cn", "moonshotai" },
        .{ "zai-coding-plan", "zai" },
        .{ "glm", "zai" },
    };
    for (aliases) |alias| {
        if (mem.eql(u8, lowered, alias[0])) return alias[1];
    }
    return lowered;
}

fn resolveRates(table: *const PriceTable, provider_id: []const u8, hint: ?[]const u8, model: []const u8) ?Rates {
    // SAFETY: each buffer is only read through the slice its writer returns.
    var source_buf: [64]u8 = undefined;
    // SAFETY: as above.
    var hint_buf: [64]u8 = undefined;
    // SAFETY: as above.
    var scratch: Scratch = undefined;

    if (normalizeProvider(provider_id, &source_buf)) |provider| {
        if (findInProvider(table, provider, model, &scratch)) |rates| return rates;
    }
    if (normalizeProvider(hint, &hint_buf)) |provider| {
        if (findInProvider(table, provider, model, &scratch)) |rates| return rates;
    }

    const candidates = freeSuffixCandidates(model);
    for (candidates.items()) |candidate| {
        if (table.uniqueProviderOf(candidate)) |provider| return table.rates(provider, candidate);
        // Listed by several vendors: prefer the official one.
        if (table.anyProviderHas(candidate)) {
            if (inferVendor(table, candidate)) |provider| {
                if (findInProvider(table, provider, candidate, &scratch)) |rates| return rates;
            }
        }
    }
    for (candidates.items()) |candidate| {
        const provider = inferVendor(table, candidate) orelse continue;
        if (findInProvider(table, provider, candidate, &scratch)) |rates| return rates;
    }
    return null;
}

/// `model` and, when it ends in `-free`, `model` without the suffix.
const Candidates = struct {
    names: [2][]const u8,
    len: usize,

    fn items(self: *const Candidates) []const []const u8 {
        return self.names[0..self.len];
    }
};

fn freeSuffixCandidates(model: []const u8) Candidates {
    if (endsWithIgnoreCase(model, "-free") and model.len > "-free".len) {
        return .{ .names = .{ model, model[0 .. model.len - "-free".len] }, .len = 2 };
    }
    return .{ .names = .{ model, model }, .len = 1 };
}

/// The official vendor for a model name, from the lists and name prefixes.
fn inferVendor(table: *const PriceTable, model: []const u8) ?[]const u8 {
    if (table.uniqueProviderOf(model)) |provider| return provider;
    const prefixes = [_]struct { []const u8, []const u8 }{
        .{ "claude", "anthropic" },
        .{ "gpt", "openai" },
        .{ "o", "openai" },
        .{ "gemini", "google" },
        .{ "kimi", "moonshotai" },
        .{ "glm", "zai" },
        .{ "grok", "xai" },
    };
    for (prefixes) |entry| {
        if (startsWithIgnoreCase(model, entry[0])) return entry[1];
    }
    const contains = [_]struct { []const u8, []const u8 }{
        .{ "claude", "anthropic" },
        .{ "gemini", "google" },
        .{ "gpt", "openai" },
        .{ "kimi", "moonshotai" },
        .{ "glm", "zai" },
        .{ "grok", "xai" },
    };
    for (contains) |entry| {
        if (std.ascii.findIgnoreCase(model, entry[0]) != null) return entry[1];
    }
    return null;
}

/// The model in one provider's list, with the id fallbacks of the TypeScript resolver.
fn findInProvider(table: *const PriceTable, provider: []const u8, model: []const u8, scratch: *Scratch) ?Rates {
    if (!table.hasProvider(provider)) return null;
    const candidates = freeSuffixCandidates(model);
    for (candidates.items()) |candidate| {
        if (table.rates(provider, candidate)) |rates| return rates;
    }
    if (endsWithIgnoreCase(model, "-thinking")) {
        if (table.rates(provider, model[0 .. model.len - "-thinking".len])) |rates| return rates;
    }
    if (mem.eql(u8, provider, "moonshotai")) {
        if (mem.eql(u8, model, "kimi-k2")) {
            if (table.rates(provider, "kimi-k2-thinking")) |rates| return rates;
        }
        if (mem.eql(u8, model, "k3") or mem.eql(u8, model, "k3-256k")) {
            if (table.rates(provider, "kimi-k3")) |rates| return rates;
        }
        for (candidates.items()) |candidate| {
            const dashed = scratch[0..candidate.len];
            @memcpy(dashed, candidate);
            mem.replaceScalar(u8, dashed, '.', '-');
            if (table.rates(provider, dashed)) |rates| return rates;
        }
    }
    if (mem.eql(u8, provider, "google") and mem.startsWith(u8, model, "gemini-")) {
        if (model.len + "-preview".len <= scratch.len) {
            @memcpy(scratch[0..model.len], model);
            @memcpy(scratch[model.len..][0.."-preview".len], "-preview");
            if (table.rates(provider, scratch[0 .. model.len + "-preview".len])) |rates| return rates;
        }
    }
    if (mem.eql(u8, provider, "anthropic")) {
        if (previousMinorVersion(scratch, model)) |older| {
            if (table.rates(provider, older)) |rates| return rates;
        }
    }
    return null;
}

/// `claude-opus-4-6` → `claude-opus-4-5` (null when the id has no minor version above 0).
fn previousMinorVersion(buf: *Scratch, model: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, model, "claude-")) return null;
    const last_dash = mem.findLast(u8, model, "-") orelse return null;
    const minor = std.fmt.parseInt(u32, model[last_dash + 1 ..], 10) catch return null;
    if (minor == 0) return null;
    const prefix = model[0..last_dash];
    // The prefix must itself end in the major version: `claude-<family>-<digits>`.
    const major_dash = mem.findLast(u8, prefix, "-") orelse return null;
    _ = std.fmt.parseInt(u32, prefix[major_dash + 1 ..], 10) catch return null;
    return mem.print(buf, "{s}-{d}", .{ prefix, minor - 1 }) catch null;
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    return haystack.len >= suffix.len and std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

// --- tests -----------------------------------------------------------------

fn expectUsd(expected: f64, actual: ?f64) !void {
    try std.testing.expect(actual != null);
    try std.testing.expectApproxEqAbs(expected, actual.?, 1e-9);
}

const million: types.Tokens = .{ .input = 1_000_000 };

test "the embedded snapshot parses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try PriceTable.loadLeaky(arena_state.allocator());
    try std.testing.expect(table.hasProvider("anthropic"));
    try std.testing.expect(table.hasProvider("google"));
    try std.testing.expect(table.rates("openai", "gpt-6.2-sol") != null);
}

test "known models are priced at their vendor list price" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try PriceTable.loadLeaky(arena_state.allocator());

    // gpt-6.2-sol: input 2, output 10, cache read 0.1, cache write 2.5 per 1M.
    try expectUsd(2.0, apiCostUsd(&table, "openai", "gpt-6.2-sol", million, 0));
    const mixed: types.Tokens = .{ .input = 500_000, .output = 100_000, .reasoning = 100_000, .cache_read = 1_000_000, .cache_write = 200_000 };
    try expectUsd(1.0 + 1.0 + 1.0 + 0.1 + 0.5, apiCostUsd(&table, "openai", "gpt-6.2-sol", mixed, 0));

    // Subscription gateways resolve to the underlying vendor.
    try expectUsd(2.0, apiCostUsd(&table, "antigravity", "claude-sonnet-5-5", million, 0));
    try expectUsd(1.5, apiCostUsd(&table, "antigravity", "gemini-4-hydrogen", million, 0));
    try expectUsd(1.5, apiCostUsd(&table, "opencode-go", "gemini-4-hydrogen", million, 0));
    try expectUsd(2.0, apiCostUsd(&table, "github-copilot", "gpt-6.2-sol", million, 0));

    // Dotted Claude versions and vendor hints.
    try expectUsd(4.0, apiCostUsd(&table, "openrouter", "anthropic/claude-opus-5.5", million, 0));
    try expectUsd(4.0, apiCostUsd(&table, "antigravity", "antigravity-claude-opus-5-5", million, 0));
    // A missing cache write rate costs as input (gemini-4-neon has none).
    try expectUsd(3.0, apiCostUsd(&table, "google", "gemini-4-neon", .{ .cache_write = 1_000_000 }, 0));
}

test "1h cache writes are billed at twice the input rate" {
    const rates: Rates = .{ .input = 3, .output = 15, .cache_write = 3.75 };
    try expectUsd(3.75, costOf(rates, .{ .cache_write = 1_000_000 }));
    try expectUsd(6.0, costOf(rates, .{ .cache_write = 1_000_000, .cache_write_1h = 1_000_000 }));
    try expectUsd(4.875, costOf(rates, .{ .cache_write = 1_000_000, .cache_write_1h = 500_000 }));
    // The split never exceeds the writes, and a list without a write rate is left alone.
    try expectUsd(6.0, costOf(rates, .{ .cache_write = 1_000_000, .cache_write_1h = 9_000_000 }));
    try expectUsd(3.0, costOf(.{ .input = 3 }, .{ .cache_write = 1_000_000, .cache_write_1h = 1_000_000 }));
}

test "id fallbacks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try PriceTable.loadLeaky(arena_state.allocator());
    // `-free` is stripped for a list price; `-thinking` falls back to the base id.
    try expectUsd(0.6, apiCostUsd(&table, "opencode", "glm-4.7-free", million, 0));
    try expectUsd(0.6, apiCostUsd(&table, "opencode", "big-pickle", million, 0));
    // The previous minor version prices a newer Claude that the list lacks.
    try expectUsd(5.0, apiCostUsd(&table, "anthropic", "claude-opus-4-6", million, 0));
    // Gemini ids that omit -preview.
    try expectUsd(2.0, apiCostUsd(&table, "google", "gemini-3-pro", million, 0));
}

test "overrides: DeepSeek peak, Haiku tiers, Gemini Argon" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try PriceTable.loadLeaky(arena_state.allocator());

    // 2026-12-15 (Tuesday) 02:00 UTC is peak; 05:00 UTC is not; Sunday 02:00 is not.
    const tuesday_2am: i64 = 1_797_300_000_000 - @mod(1_797_300_000_000, std.time.ms_per_day) + 2 * std.time.ms_per_hour;
    try std.testing.expectEqual(@as(i64, 2), @mod(@divFloor(tuesday_2am, std.time.ms_per_day) + 4, 7));
    try expectUsd(0.3, apiCostUsd(&table, "opencode-go", "deepseek-v4.1-flash", million, tuesday_2am));
    try expectUsd(0.15, apiCostUsd(&table, "opencode-go", "deepseek-v4.1-flash", million, tuesday_2am + 3 * std.time.ms_per_hour));
    try expectUsd(0.15, apiCostUsd(&table, "opencode-go", "deepseek-v4.1-flash", million, tuesday_2am - 2 * std.time.ms_per_day));
    // Reasoning is billed as output.
    try expectUsd(0.6, apiCostUsd(&table, "opencode-go", "deepseek-v4.1-flash", .{ .reasoning = 1_000_000 }, tuesday_2am + 3 * std.time.ms_per_hour));

    // Haiku 5.5: long prompts (input + cache) use the large tier.
    try expectUsd(0.1 * 0.05, apiCostUsd(&table, "anthropic", "claude-haiku-5-5", .{ .input = 50_000 }, 0));
    try expectUsd(0.5, apiCostUsd(&table, "anthropic", "claude-haiku-5-5", million, 0));
    try expectUsd(0.5 * 0.1001, apiCostUsd(&table, "anthropic", "claude-haiku-5-5", .{ .input = 100_100 }, 0));
    try expectUsd(0.05, apiCostUsd(&table, "anthropic", "claude-haiku-5-5", .{ .cache_read = 1_000_000 }, 0));

    try expectUsd(10.0, apiCostUsd(&table, "opencode-go", "gemini-4-argon", .{ .output = 1_000_000 }, 0));
}

test "Claude harness aliases price at the Anthropic list price" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try PriceTable.loadLeaky(arena_state.allocator());
    for ([_][]const u8{ "claude-agent", "claude-code" }) |harness| {
        try expectUsd(4.0, apiCostUsd(&table, harness, "opus", million, 0));
        try expectUsd(2.0, apiCostUsd(&table, harness, "sonnet", million, 0));
        try expectUsd(8.0, apiCostUsd(&table, harness, "fable", million, 0));
        // `haiku` gets the Haiku 5.5 tier override (50k prompt tokens: small tier).
        try expectUsd(0.1 * 0.05, apiCostUsd(&table, harness, "haiku", .{ .input = 50_000 }, 0));
        try expectUsd(0.5, apiCostUsd(&table, harness, "haiku", million, 0));
    }
    // Explicit ids are not aliases.
    try expectUsd(1.0, apiCostUsd(&table, "claude-agent", "claude-haiku-4-5-20251001", million, 0));
    try expectUsd(5.0, apiCostUsd(&table, "claude-agent", "claude-opus-4-6", million, 0));
    // The alias only applies to the harness providers.
    try std.testing.expectEqual(@as(?f64, null), apiCostUsd(&table, "opencode-go", "opus", million, 0));
}

test "unknown models have no price" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try PriceTable.loadLeaky(arena_state.allocator());
    try std.testing.expectEqual(@as(?f64, null), apiCostUsd(&table, "opencode-go", "muse-ember-1.1", million, 0));
    try std.testing.expectEqual(@as(?f64, null), apiCostUsd(&table, "opencode-go", "minimax-m4", million, 0));
    try std.testing.expectEqual(@as(?f64, null), apiCostUsd(&table, "x", "", million, 0));
    const long: [300]u8 = @splat('a');
    try std.testing.expectEqual(@as(?f64, null), apiCostUsd(&table, "x", &long, million, 0));
}

test "free detection" {
    try std.testing.expect(isFree("opencode", "muse-ember-1.1-free"));
    try std.testing.expect(isFree("opencode", "anything"));
    try std.testing.expect(isFree("opencode-go", "subq-savant-1.4-free"));
    try std.testing.expect(isFree("openrouter", "meta/muse-ember-1.1:free"));
    try std.testing.expect(isFree("opencode-go", "DeepSeek-V4.1-Flash-FREE"));
    try std.testing.expect(!isFree("opencode-go", "deepseek-v4.1-flash"));
    try std.testing.expect(!isFree("openai", "gpt-6.2-sol"));
    try std.testing.expect(!isFree("opencode-go", "freeform-1"));
}
