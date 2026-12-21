//! Monthly plan prices (USD) the allowance estimate converts quota percent with.
//!
//! The embedded `data/plans.json` holds prices per provider and plan plus a default per
//! provider; the user's own `$XDG_CONFIG_HOME/orch-usage/plans.json` (default `~/.config`)
//! overrides it key by key:
//! `{"plans": {"<provider_id>": {"<plan>": USD}}, "providers": {"<provider_id>": USD},
//! "pools": {"<provider_id>[.<pool>]": USD}, "credentials": {"<credential_id>": USD}}`.
//! A credential price beats a pool price, which beats the price of the pool's plan, which
//! beats the provider default. A pool without any price reports a percent-of-month rate
//! instead of a dollar multiplier.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

const embedded = @embedFile("data/plans.json");

const Table = std.array_hash_map.String(f64);

const Raw = struct {
    plans: std.json.ArrayHashMap(std.json.ArrayHashMap(f64)) = .{},
    providers: std.json.ArrayHashMap(f64) = .{},
    pools: std.json.ArrayHashMap(f64) = .{},
    credentials: std.json.ArrayHashMap(f64) = .{},
};

/// Where a price came from, so a pool note can say the plan was only assumed.
pub const Source = enum { credential, pool, plan, provider };

pub const Price = struct { usd: f64, source: Source };

/// A view over arena memory: the arena handed to `load` or `parse` must outlive it.
pub const Plans = struct {
    /// Keyed `<provider_id>/<plan>`.
    plans: Table = .empty,
    providers: Table = .empty,
    pools: Table = .empty,
    credentials: Table = .empty,

    /// `pool_base` is `provider_id` or `provider_id.pool`; `plan` is the pool's latest reported
    /// plan, or "" when unknown.
    pub fn lookup(self: Plans, key: Key) ?Price {
        if (key.credential_id) |id| {
            if (valid(self.credentials.get(id))) |usd| return .{ .usd = usd, .source = .credential };
        }
        if (valid(self.pools.get(key.pool_base))) |usd| return .{ .usd = usd, .source = .pool };
        if (self.planPrice(key)) |usd| return .{ .usd = usd, .source = .plan };
        if (valid(self.providers.get(key.provider_id))) |usd| return .{ .usd = usd, .source = .provider };
        return null;
    }

    fn planPrice(self: Plans, key: Key) ?f64 {
        if (key.plan.len == 0) return null;
        var buffer: [128]u8 = undefined;
        var writer: Io.Writer = .fixed(&buffer);
        writer.print("{s}/{s}", .{ key.provider_id, key.plan }) catch return null;
        return valid(self.plans.get(writer.buffered()));
    }
};

pub const Key = struct {
    provider_id: []const u8,
    pool_base: []const u8,
    credential_id: ?[]const u8,
    plan: []const u8 = "",
};

fn valid(price: ?f64) ?f64 {
    const usd = price orelse return null;
    if (!std.math.isFinite(usd) or usd <= 0) return null;
    return usd;
}

fn parseRaw(arena: Allocator, bytes: []const u8) !Raw {
    return std.json.parseFromSliceLeaky(Raw, arena, bytes, .{ .ignore_unknown_fields = true });
}

fn mergeTable(arena: Allocator, into: *Table, from: std.json.ArrayHashMap(f64)) !void {
    var it = from.map.iterator();
    while (it.next()) |entry| try into.put(arena, entry.key_ptr.*, entry.value_ptr.*);
}

/// Embedded defaults, then each entry of `override` (a plans.json document) on top.
pub fn parse(arena: Allocator, override: ?[]const u8) !Plans {
    var plans: Plans = .{};
    try layer(arena, &plans, try parseRaw(arena, embedded));
    if (override) |bytes| try layer(arena, &plans, try parseRaw(arena, bytes));
    return plans;
}

fn layer(arena: Allocator, plans: *Plans, raw: Raw) !void {
    var providers = raw.plans.map.iterator();
    while (providers.next()) |provider| {
        var named = provider.value_ptr.map.iterator();
        while (named.next()) |entry| {
            const key = try arena.print("{s}/{s}", .{ provider.key_ptr.*, entry.key_ptr.* });
            try plans.plans.put(arena, key, entry.value_ptr.*);
        }
    }
    try mergeTable(arena, &plans.providers, raw.providers);
    try mergeTable(arena, &plans.pools, raw.pools);
    try mergeTable(arena, &plans.credentials, raw.credentials);
}

/// `$XDG_CONFIG_HOME/orch-usage/plans.json`, falling back to `$HOME/.config`.
pub fn overridePath(arena: Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("XDG_CONFIG_HOME")) |dir| {
        if (dir.len > 0) return try arena.print("{s}/orch-usage/plans.json", .{dir});
    }
    const home = env.get("HOME") orelse return null;
    return try arena.print("{s}/.config/orch-usage/plans.json", .{home});
}

/// Embedded defaults plus the user's override file when it exists.
pub fn load(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Plans {
    const path = try overridePath(arena, env) orelse return parse(arena, null);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return parse(arena, null),
        else => return err,
    };
    return parse(arena, bytes);
}

test "embedded plans price Plus and Go apart, with provider defaults behind them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plans = try parse(arena.allocator(),
        \\{"plans":{"openai":{"go":8}}}
    );
    const plus = plans.lookup(.{ .provider_id = "openai", .pool_base = "openai", .credential_id = null, .plan = "plus" }).?;
    try std.testing.expectEqual(@as(f64, 20), plus.usd);
    try std.testing.expectEqual(Source.plan, plus.source);
    try std.testing.expectEqual(@as(f64, 8), plans.lookup(.{ .provider_id = "openai", .pool_base = "openai", .credential_id = null, .plan = "go" }).?.usd);
    const unknown = plans.lookup(.{ .provider_id = "openai", .pool_base = "openai", .credential_id = null, .plan = "edu" }).?;
    try std.testing.expectEqual(Source.provider, unknown.source);
    try std.testing.expect(plans.lookup(.{ .provider_id = "nobody", .pool_base = "nobody", .credential_id = null }) == null);
}

test "override beats plan and plan beats provider; credential beats pool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plans = try parse(arena.allocator(),
        \\{"plans":{"openai":{"plus":25}},"providers":{"openai":9},"pools":{"openai":7},"credentials":{"c1":42,"bad":-1}}
    );
    const key: Key = .{ .provider_id = "openai", .pool_base = "openai", .credential_id = "c1", .plan = "plus" };
    try std.testing.expectEqual(@as(f64, 42), plans.lookup(key).?.usd);
    var other = key;
    other.credential_id = "c2";
    try std.testing.expectEqual(Source.pool, plans.lookup(other).?.source);
    var no_pool = other;
    no_pool.pool_base = "openai.x";
    try std.testing.expectEqual(@as(f64, 25), plans.lookup(no_pool).?.usd);
    no_pool.plan = "";
    try std.testing.expectEqual(@as(f64, 9), plans.lookup(no_pool).?.usd);
    no_pool.credential_id = "bad";
    try std.testing.expectEqual(@as(f64, 9), plans.lookup(no_pool).?.usd);
}
