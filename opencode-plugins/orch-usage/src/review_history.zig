//! Saved report snapshots (`history/<key>.json`) and their comparison.
//!
//! New snapshots are `{"version":2,"key":...,"report":<ReviewReport>}` with
//! snake_case keys. Snapshots written by the TypeScript review (`version: 1`,
//! camelCase) still list and compare, through `Digest`, but cannot be shown as a
//! full report.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const review_render_cost = @import("review_render_cost.zig");
const review_state = @import("review_state.zig");
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");

pub const Error = error{ SnapshotNotFound, UnsupportedSnapshot, LegacySnapshot, NoSnapshots, NoEarlierSnapshot } ||
    Allocator.Error || review_state.Error || Io.Writer.Error;

/// The numbers `list` and `compare` need, from either snapshot format.
pub const Digest = struct {
    key: []const u8 = "",
    label: []const u8,
    from_ms: i64,
    to_ms: i64,
    generated_at_ms: i64,
    sessions: u32 = 0,
    list_usd: f64 = 0,
    active_ms: i64 = 0,
    user_turns: u32 = 0,
    steps: u32 = 0,
    free_model_calls: u32 = 0,
    understanding_share: f64 = 0,
    writing_share: f64 = 0,
    repair_share: f64 = 0,
    planning_share: f64 = 0,
    read_amplification: f64 = 0,
    full_file_share: f64 = 0,
    exact_repeats: u32 = 0,
    redundant_repeats: u32 = 0,
    post_compaction_repeats: u32 = 0,
    pre_edit_share: f64 = 0,
};

// --- keys and files ------------------------------------------------------------

fn slug(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            try out.append(arena, std.ascii.toLower(byte));
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') {
            try out.append(arena, '-');
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    return out.toOwnedSlice(arena);
}

fn isDayLabel(label: []const u8) bool {
    if (label.len != 10 or label[4] != '-' or label[7] != '-') return false;
    for (label, 0..) |byte, i| {
        if (i != 4 and i != 7 and !std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// `day-YYYY-MM-DD` for a single day, else `range-<label slug>-<last day>`.
pub fn snapshotKey(arena: Allocator, report: review_types.ReviewReport) Allocator.Error![]const u8 {
    if (isDayLabel(report.day)) return arena.print("day-{s}", .{report.day});
    const end = try review_time.localDayKey(arena, @max(report.from_ms, report.to_ms - 1));
    return arena.print("range-{s}-{s}", .{ try slug(arena, report.day), end });
}

pub const Saved = struct { key: []const u8, path: []const u8 };

pub fn save(arena: Allocator, io: Io, dir: []const u8, report: review_types.ReviewReport) Error!Saved {
    const key = try snapshotKey(arena, report);
    const path = try Io.Dir.path.join(arena, &.{ dir, try arena.print("{s}.json", .{key}) });
    var out: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .version = @as(u32, 2), .key = key, .report = report }, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try review_state.writeAtomic(io, path, out.written());
    return .{ .key = key, .path = path };
}

// --- reading ---------------------------------------------------------------------

const Header = struct { version: u32 = 0, key: []const u8 = "" };

const SnapshotV2 = struct { version: u32, key: []const u8, report: review_types.ReviewReport };

const LegacyActivity = struct { key: []const u8 = "", listCost: f64 = 0 };
const LegacySession = struct { hasEdit: bool = false, listCost: f64 = 0 };
const LegacyTotals = struct {
    sessions: u32 = 0,
    listCost: f64 = 0,
    activeMs: i64 = 0,
    userTurns: u32 = 0,
    steps: u32 = 0,
    freeModelCalls: u32 = 0,
    preEditCost: f64 = 0,
};
const LegacyExploration = struct {
    readCalls: u32 = 0,
    fullFileReads: u32 = 0,
    readAmplification: f64 = 0,
    exactRepeats: u32 = 0,
    redundantRepeats: u32 = 0,
    postCompactionRepeats: u32 = 0,
};
const LegacyReport = struct {
    day: ?[]const u8 = null,
    from: i64 = 0,
    to: i64 = 0,
    generatedAt: i64 = 0,
    totals: LegacyTotals = .{},
    activities: []const LegacyActivity = &.{},
    sessions: []const LegacySession = &.{},
    exploration: LegacyExploration = .{},
};
const SnapshotV1 = struct { version: u32, key: []const u8, report: LegacyReport };

fn ratio(numerator: anytype, denominator: anytype) f64 {
    if (denominator == 0) return 0;
    return @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator));
}

/// The comparison numbers of a full report.
pub fn digestOf(key: []const u8, report: review_types.ReviewReport) Digest {
    const cost = review_render_cost;
    const stats = report.exploration;
    return .{
        .key = key,
        .label = report.day,
        .from_ms = report.from_ms,
        .to_ms = report.to_ms,
        .generated_at_ms = report.generated_at_ms,
        .sessions = report.totals.sessions,
        .list_usd = report.totals.list_usd,
        .active_ms = report.totals.active_ms,
        .user_turns = report.totals.user_turns,
        .steps = report.totals.steps,
        .free_model_calls = report.totals.free_model_calls,
        .understanding_share = cost.share(report, .exploration) + cost.share(report, .analysis),
        .writing_share = cost.share(report, .writing),
        .repair_share = cost.share(report, .fixing) + cost.share(report, .verification),
        .planning_share = cost.share(report, .planning),
        .read_amplification = stats.read_amplification,
        .full_file_share = ratio(stats.full_file_reads, stats.read_calls),
        .exact_repeats = stats.exact_repeats,
        .redundant_repeats = stats.redundant_repeats,
        .post_compaction_repeats = stats.post_compaction_repeats,
        .pre_edit_share = cost.preEditShare(report),
    };
}

fn legacyUsd(report: LegacyReport, key: []const u8) f64 {
    for (report.activities) |item| {
        if (mem.eql(u8, item.key, key)) return item.listCost;
    }
    return 0;
}

fn legacyShare(report: LegacyReport, keys: []const []const u8) f64 {
    if (report.totals.listCost <= 0) return 0;
    var usd: f64 = 0;
    for (keys) |key| usd += legacyUsd(report, key);
    return usd / report.totals.listCost;
}

fn legacyDigest(key: []const u8, report: LegacyReport) Digest {
    var editing: f64 = 0;
    for (report.sessions) |session| {
        if (session.hasEdit) editing += session.listCost;
    }
    return .{
        .key = key,
        .label = report.day orelse "range",
        .from_ms = report.from,
        .to_ms = report.to,
        .generated_at_ms = report.generatedAt,
        .sessions = report.totals.sessions,
        .list_usd = report.totals.listCost,
        .active_ms = report.totals.activeMs,
        .user_turns = report.totals.userTurns,
        .steps = report.totals.steps,
        .free_model_calls = report.totals.freeModelCalls,
        .understanding_share = legacyShare(report, &.{ "exploration", "analysis" }),
        .writing_share = legacyShare(report, &.{"writing"}),
        .repair_share = legacyShare(report, &.{ "fixing", "verification" }),
        .planning_share = legacyShare(report, &.{"planning"}),
        .read_amplification = report.exploration.readAmplification,
        .full_file_share = ratio(report.exploration.fullFileReads, report.exploration.readCalls),
        .exact_repeats = report.exploration.exactRepeats,
        .redundant_repeats = report.exploration.redundantRepeats,
        .post_compaction_repeats = report.exploration.postCompactionRepeats,
        .pre_edit_share = if (editing > 0) report.totals.preEditCost / editing else 0,
    };
}

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

fn digestOfText(arena: Allocator, text: []const u8) ?Digest {
    const header = std.json.parseFromSliceLeaky(Header, arena, text, parse_options) catch return null;
    if (header.version == 2) {
        const snapshot = std.json.parseFromSliceLeaky(SnapshotV2, arena, text, parse_options) catch return null;
        return digestOf(snapshot.key, snapshot.report);
    }
    if (header.version == 1) {
        const snapshot = std.json.parseFromSliceLeaky(SnapshotV1, arena, text, parse_options) catch return null;
        return legacyDigest(snapshot.key, snapshot.report);
    }
    return null;
}

fn newestFirst(_: void, left: Digest, right: Digest) bool {
    if (left.to_ms != right.to_ms) return left.to_ms > right.to_ms;
    return left.generated_at_ms > right.generated_at_ms;
}

/// Every readable snapshot, newest range first. Corrupt files are skipped.
pub fn list(arena: Allocator, io: Io, dir_path: []const u8) Allocator.Error![]Digest {
    var entries: std.ArrayList(Digest) = .empty;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (!mem.endsWith(u8, entry.name, ".json")) continue;
        const text = dir.readFileAlloc(io, entry.name, arena, .limited(64 * 1024 * 1024)) catch continue;
        if (digestOfText(arena, text)) |digest| try entries.append(arena, digest);
    }
    mem.sort(Digest, entries.items, {}, newestFirst);
    return entries.toOwnedSlice(arena);
}

fn readSnapshot(arena: Allocator, io: Io, dir_path: []const u8, key: []const u8) Error![]const u8 {
    const path = try Io.Dir.path.join(arena, &.{ dir_path, try arena.print("{s}.json", .{key}) });
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch error.SnapshotNotFound;
}

/// The snapshot `key` as comparison numbers (either format).
pub fn loadDigest(arena: Allocator, io: Io, dir_path: []const u8, key: []const u8) Error!Digest {
    return digestOfText(arena, try readSnapshot(arena, io, dir_path, key)) orelse error.UnsupportedSnapshot;
}

/// The full report of a version 2 snapshot; a TypeScript snapshot is `LegacySnapshot`.
pub fn loadReport(arena: Allocator, io: Io, dir_path: []const u8, key: []const u8) Error!review_types.ReviewReport {
    const text = try readSnapshot(arena, io, dir_path, key);
    const header = std.json.parseFromSliceLeaky(Header, arena, text, parse_options) catch return error.UnsupportedSnapshot;
    if (header.version == 1) return error.LegacySnapshot;
    if (header.version != 2) return error.UnsupportedSnapshot;
    const snapshot = std.json.parseFromSliceLeaky(SnapshotV2, arena, text, parse_options) catch return error.UnsupportedSnapshot;
    return snapshot.report;
}

pub const Pair = struct { current: []const u8, previous: []const u8 };

fn kindIsDay(key: []const u8) bool {
    return mem.startsWith(u8, key, "day-");
}

/// The keys to compare: the given ones, else the newest snapshot against the
/// newest earlier snapshot of the same kind (day or range).
pub fn resolvePair(entries: []const Digest, current_key: ?[]const u8, previous_key: ?[]const u8) Error!Pair {
    const current = current_key orelse (if (entries.len > 0) entries[0].key else return error.NoSnapshots);
    if (previous_key) |previous| return .{ .current = current, .previous = previous };
    var current_to: ?i64 = null;
    for (entries) |entry| {
        if (mem.eql(u8, entry.key, current)) current_to = entry.to_ms;
    }
    for (entries) |entry| {
        if (mem.eql(u8, entry.key, current) or kindIsDay(entry.key) != kindIsDay(current)) continue;
        if (current_to == null or entry.to_ms < current_to.?) return .{ .current = current, .previous = entry.key };
    }
    return error.NoEarlierSnapshot;
}

// --- rendering -------------------------------------------------------------------

pub fn renderList(arena: Allocator, w: *Io.Writer, entries: []const Digest) Error!void {
    if (entries.len == 0) return w.writeAll("No history snapshots yet.\n");
    try w.writeAll("KEY                                      RANGE                 GENERATED            SESSIONS  LIST $   ACTIVE\n");
    for (entries) |entry| {
        try w.print("{s:<40} {s:<20} {s:<20} {d:>8}  {s:>7}  {s:>6}\n", .{
            entry.key,
            entry.label,
            try review_time.formatStamp(arena, entry.generated_at_ms),
            entry.sessions,
            try review_time.formatMoney(arena, entry.list_usd),
            try review_time.formatDuration(arena, entry.active_ms),
        });
    }
}

const Unit = enum { money, duration, share, count, ratio };

const Row = struct { label: []const u8, current: f64, previous: f64, unit: Unit };

fn float(value: anytype) f64 {
    return @floatFromInt(value);
}

fn rows(current: Digest, previous: Digest) [16]Row {
    return .{
        .{ .label = "List value", .current = current.list_usd, .previous = previous.list_usd, .unit = .money },
        .{ .label = "Active time", .current = float(current.active_ms), .previous = float(previous.active_ms), .unit = .duration },
        .{ .label = "Sessions", .current = float(current.sessions), .previous = float(previous.sessions), .unit = .count },
        .{ .label = "Prompts", .current = float(current.user_turns), .previous = float(previous.user_turns), .unit = .count },
        .{ .label = "Steps", .current = float(current.steps), .previous = float(previous.steps), .unit = .count },
        .{ .label = "Free-model calls", .current = float(current.free_model_calls), .previous = float(previous.free_model_calls), .unit = .count },
        .{ .label = "Understanding share", .current = current.understanding_share, .previous = previous.understanding_share, .unit = .share },
        .{ .label = "Writing share", .current = current.writing_share, .previous = previous.writing_share, .unit = .share },
        .{ .label = "Fixing + verification share", .current = current.repair_share, .previous = previous.repair_share, .unit = .share },
        .{ .label = "Planning share", .current = current.planning_share, .previous = previous.planning_share, .unit = .share },
        .{ .label = "Read amplification", .current = current.read_amplification, .previous = previous.read_amplification, .unit = .ratio },
        .{ .label = "Full-file read share", .current = current.full_file_share, .previous = previous.full_file_share, .unit = .share },
        .{ .label = "Exact read repeats", .current = float(current.exact_repeats), .previous = float(previous.exact_repeats), .unit = .count },
        .{ .label = "Redundant read repeats", .current = float(current.redundant_repeats), .previous = float(previous.redundant_repeats), .unit = .count },
        .{ .label = "Post-compaction repeats", .current = float(current.post_compaction_repeats), .previous = float(previous.post_compaction_repeats), .unit = .count },
        .{ .label = "Pre-first-edit share", .current = current.pre_edit_share, .previous = previous.pre_edit_share, .unit = .share },
    };
}

fn formatValue(arena: Allocator, value: f64, unit: Unit) Allocator.Error![]const u8 {
    return switch (unit) {
        .money => review_time.formatMoney(arena, value),
        .duration => review_time.formatDuration(arena, @intFromFloat(value)),
        .share => review_time.formatPercent(arena, value),
        .ratio => arena.print("{d:.1}x", .{value}),
        .count => arena.print("{d}", .{@as(i64, @intFromFloat(review_time.jsRound(value)))}),
    };
}

fn sign(value: f64) []const u8 {
    return if (value >= 0) "+" else "-";
}

fn formatDelta(arena: Allocator, current: f64, previous: f64, unit: Unit) Allocator.Error![]const u8 {
    const delta = current - previous;
    const percent = if (previous > 0) delta / previous * 100 else 0;
    return switch (unit) {
        .share => arena.print("{s}{d}pp", .{ if (review_time.jsRound(delta * 100) >= 0) "+" else "", @as(i64, @intFromFloat(review_time.jsRound(delta * 100))) }),
        .ratio => if (@abs(delta) < 0.05) "0.0x" else arena.print("{s}{d:.1}x", .{ sign(delta), @abs(delta) }),
        .count => arena.print("{s}{d}", .{ if (delta >= 0) "+" else "", @as(i64, @intFromFloat(review_time.jsRound(delta))) }),
        .money => arena.print("{s}{s} ({s}{d:.1}%)", .{ sign(delta), try review_time.formatMoney(arena, @abs(delta)), if (percent >= 0) "+" else "", percent }),
        .duration => arena.print("{s}{s} ({s}{d:.1}%)", .{ sign(delta), try review_time.formatDuration(arena, @intFromFloat(@abs(delta))), if (percent >= 0) "+" else "", percent }),
    };
}

pub fn renderComparison(arena: Allocator, w: *Io.Writer, current: Digest, previous: Digest) Error!void {
    try w.writeAll("# Usage comparison\n\n");
    try w.print("Current: **{s}** ({s})\n", .{ current.label, try review_time.localDayKey(arena, current.to_ms - 1) });
    try w.print("Previous: **{s}** ({s})\n\n", .{ previous.label, try review_time.localDayKey(arena, previous.to_ms - 1) });
    try w.writeAll("| Metric | Current | Previous | Delta |\n| --- | ---: | ---: | ---: |\n");
    for (rows(current, previous)) |row| {
        try w.print("| {s} | {s} | {s} | {s} |\n", .{
            row.label,
            try formatValue(arena, row.current, row.unit),
            try formatValue(arena, row.previous, row.unit),
            try formatDelta(arena, row.current, row.previous, row.unit),
        });
    }
    if (current.to_ms > current.generated_at_ms) {
        try w.writeAll("\n_Current snapshot covers a partial range; compare with the previous full period cautiously._\n");
    }
    try w.writeByte('\n');
}
