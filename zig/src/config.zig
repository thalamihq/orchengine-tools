const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const model = @import("model.zig");

const Model = model.Model;

pub fn load(model_ptr: *Model, io: Io, path: []const u8) !void {
    const source = try Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        model_ptr.gpa,
        .limited(1024 * 1024),
        .of(u8),
        0,
    );
    try parse(model_ptr, source);
    try model_ptr.validateProjectConfig();
}

pub fn parse(model_ptr: *Model, source: []const u8) !void {
    const gpa = model_ptr.gpa;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, gpa, source, .{});
    const obj = switch (root) {
        .object => |o| o,
        else => return error.InvalidConfig,
    };

    if (obj.get("exclude")) |value| try appendStrings(gpa, &model_ptr.config.exclude, value);
    if (obj.get("test_roots")) |value| try appendStrings(gpa, &model_ptr.config.test_roots, value);

    if (obj.get("graph")) |graph_value| {
        switch (graph_value) {
            .object => |graph_cfg| {
                if (graph_cfg.get("exclude")) |v| try appendStrings(gpa, &model_ptr.config.graph_exclude, v);
            },
            else => {},
        }
    }

    if (obj.get("generated")) |gen_value| {
        switch (gen_value) {
            .object => |gen| {
                if (gen.get("markers")) |v| try appendStrings(gpa, &model_ptr.config.generated_markers, v);
                if (gen.get("paths")) |v| try appendStrings(gpa, &model_ptr.config.generated_paths, v);
                if (gen.get("include_in_metrics")) |v| {
                    switch (v) {
                        .bool => |b| model_ptr.config.include_generated_metrics = b,
                        .string => |s| model_ptr.config.include_generated_metrics = mem.eql(u8, s, "true"),
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    if (obj.get("capabilities")) |cap_value| {
        switch (cap_value) {
            .object => |cap| {
                if (cap.get("debug_io")) |v| {
                    switch (v) {
                        .bool => |b| model_ptr.config.debug_io = b,
                        else => {},
                    }
                }
                if (cap.get("track")) |v| {
                    switch (v) {
                        .bool => |b| model_ptr.config.track_capabilities = b,
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    if (obj.get("fields")) |fields_value| {
        switch (fields_value) {
            .object => |fields| {
                if (fields.get("track")) |v| {
                    switch (v) {
                        .bool => |b| model_ptr.config.track_fields = b,
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    if (obj.get("findings")) |findings_value| {
        switch (findings_value) {
            .object => |findings| {
                if (asU32(findings.get("error"))) |n| model_ptr.config.default_error_weight = n;
                if (asU32(findings.get("warning"))) |n| model_ptr.config.default_warning_weight = n;
                if (asU32(findings.get("note"))) |n| model_ptr.config.default_note_weight = n;
            },
            else => {},
        }
    }

    if (obj.get("weights")) |weights_value| {
        switch (weights_value) {
            .object => |weights| {
                var it = weights.iterator();
                while (it.next()) |entry| {
                    if (asU32(entry.value_ptr.*)) |weight| {
                        try model_ptr.config.rule_weights.put(gpa, entry.key_ptr.*, weight);
                    }
                }
            },
            else => {},
        }
    }

    if (obj.get("project_rules")) |rules_value| {
        switch (rules_value) {
            .object => |rules| {
                var it = rules.iterator();
                while (it.next()) |entry| {
                    const severity = try severityOf(entry.value_ptr.*);
                    try model_ptr.config.project_rule_severities.put(gpa, entry.key_ptr.*, severity);
                }
            },
            else => {},
        }
    }

    if (obj.get("suppressions")) |suppressions_value| {
        switch (suppressions_value) {
            .array => |items| {
                for (items.items) |item| {
                    const entry = switch (item) {
                        .object => |o| o,
                        else => continue,
                    };
                    try model_ptr.config.suppressions.append(gpa, .{
                        .rule_id = stringOf(entry.get("rule")) orelse "",
                        .key = stringOf(entry.get("key")) orelse "",
                        .reason = stringOf(entry.get("reason")) orelse "",
                    });
                }
            },
            else => {},
        }
    }

    if (obj.get("architecture")) |value| {
        model_ptr.config.architecture = try parseArchitecture(gpa, value);
    }
}

const Architecture = model.Architecture;

/// Parses the `architecture` section. Every layer needs `name`, `paths`,
/// `imports` (a list or `"*"`), and `modules` (`{"allow": [...]}`,
/// `{"deny": [...]}`, or `"*"`), so a forgotten field fails instead of
/// allowing everything.
fn parseArchitecture(gpa: model.Gpa, value: std.json.Value) !Architecture {
    const obj = objectOf(value) orelse return error.InvalidArchitecture;
    try onlyKeys(obj, &.{ "include", "exclude", "layers", "groups" });
    const layer_values = arrayOf(obj.get("layers")) orelse return error.InvalidArchitecture;
    if (layer_values.len == 0) return error.InvalidArchitecture;

    // Names first, so a layer may import a layer declared after it.
    const names = try gpa.alloc([]const u8, layer_values.len);
    for (layer_values, 0..) |layer_value, i| {
        const layer_obj = objectOf(layer_value) orelse return error.InvalidArchitecture;
        const name = stringOf(layer_obj.get("name")) orelse return error.InvalidArchitecture;
        if (name.len == 0) return error.InvalidArchitecture;
        for (names[0..i]) |earlier| {
            if (mem.eql(u8, earlier, name)) return error.DuplicateArchitectureLayer;
        }
        names[i] = name;
    }

    const layers = try gpa.alloc(Architecture.Layer, layer_values.len);
    for (layer_values, layers, names) |layer_value, *layer, name| {
        errdefer std.log.warn("architecture: in layer '{s}'", .{name});
        const layer_obj = objectOf(layer_value).?;
        try onlyKeys(layer_obj, &.{ "name", "paths", "imports", "modules" });
        layer.* = .{
            .name = name,
            .paths = try requiredStrings(gpa, layer_obj.get("paths")),
            .imports = try parseLayerImports(gpa, names, layer_obj.get("imports") orelse return error.InvalidArchitecture),
            .modules = try parseModules(gpa, layer_obj.get("modules") orelse return error.InvalidArchitecture),
        };
    }

    var groups: []Architecture.Group = &.{};
    if (obj.get("groups")) |groups_value| {
        const group_values = arrayOf(groups_value) orelse return error.InvalidArchitecture;
        groups = try gpa.alloc(Architecture.Group, group_values.len);
        for (group_values, groups) |group_value, *group| {
            const group_obj = objectOf(group_value) orelse return error.InvalidArchitecture;
            errdefer std.log.warn("architecture: in group '{s}'", .{stringOf(group_obj.get("name")) orelse "?"});
            try onlyKeys(group_obj, &.{ "name", "files", "deny_modules", "deny_paths" });
            group.* = .{
                .name = stringOf(group_obj.get("name")) orelse return error.InvalidArchitecture,
                .files = try requiredStrings(gpa, group_obj.get("files")),
                .deny_modules = try optionalStrings(gpa, group_obj.get("deny_modules")),
                .deny_paths = try optionalStrings(gpa, group_obj.get("deny_paths")),
            };
            if (group.deny_modules.len == 0 and group.deny_paths.len == 0) return error.InvalidArchitecture;
        }
    }

    return .{
        .include = try optionalStrings(gpa, obj.get("include")),
        .exclude = try optionalStrings(gpa, obj.get("exclude")),
        .layers = layers,
        .groups = groups,
    };
}

fn parseLayerImports(gpa: model.Gpa, names: []const []const u8, value: std.json.Value) !?[]const Architecture.LayerImport {
    if (isWildcard(value)) return null;
    const items = arrayOf(value) orelse return error.InvalidArchitecture;
    const imports = try gpa.alloc(Architecture.LayerImport, items.len);
    for (items, imports) |item, *imp| {
        switch (item) {
            .string => |name| imp.* = .{ .layer = try layerIndex(names, name) },
            .object => |o| {
                try onlyKeys(o, &.{ "layer", "only" });
                const name = stringOf(o.get("layer")) orelse return error.InvalidArchitecture;
                imp.* = .{
                    .layer = try layerIndex(names, name),
                    .only = try requiredStrings(gpa, o.get("only")),
                };
            },
            else => return error.InvalidArchitecture,
        }
    }
    return imports;
}

/// Rejects a key the architecture section does not know, so a misspelled key
/// cannot silently drop a restriction.
fn onlyKeys(obj: std.json.ObjectMap, known: []const []const u8) !void {
    for (obj.keys()) |key| {
        for (known) |name| {
            if (mem.eql(u8, key, name)) break;
        } else {
            std.log.warn("architecture: unknown key \"{s}\"", .{key});
            return error.UnknownArchitectureKey;
        }
    }
}

fn layerIndex(names: []const []const u8, name: []const u8) !u32 {
    for (names, 0..) |candidate, i| {
        if (mem.eql(u8, candidate, name)) return @intCast(i);
    }
    std.log.warn("architecture: unknown layer '{s}'", .{name});
    return error.UnknownArchitectureLayer;
}

fn parseModules(gpa: model.Gpa, value: std.json.Value) !Architecture.Modules {
    if (isWildcard(value)) return .any;
    const obj = objectOf(value) orelse return error.InvalidArchitecture;
    try onlyKeys(obj, &.{ "allow", "deny" });
    const allow = obj.get("allow");
    const deny = obj.get("deny");
    if ((allow == null) == (deny == null)) return error.InvalidArchitecture;
    if (allow) |v| return .{ .allow = try stringList(gpa, v) };
    return .{ .deny = try stringList(gpa, deny.?) };
}

fn isWildcard(value: std.json.Value) bool {
    return switch (value) {
        .string => |s| mem.eql(u8, s, "*"),
        else => false,
    };
}

fn objectOf(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |o| o,
        else => null,
    };
}

fn arrayOf(value: ?std.json.Value) ?[]const std.json.Value {
    const v = value orelse return null;
    return switch (v) {
        .array => |a| a.items,
        else => null,
    };
}

/// A list of strings; anything else in it is a config error.
fn stringList(gpa: model.Gpa, value: std.json.Value) ![]const []const u8 {
    const items = arrayOf(value) orelse return error.InvalidArchitecture;
    const out = try gpa.alloc([]const u8, items.len);
    for (items, out) |item, *s| {
        s.* = switch (item) {
            .string => |text| text,
            else => return error.InvalidArchitecture,
        };
    }
    return out;
}

fn requiredStrings(gpa: model.Gpa, value: ?std.json.Value) ![]const []const u8 {
    const list = try stringList(gpa, value orelse return error.InvalidArchitecture);
    if (list.len == 0) return error.InvalidArchitecture;
    return list;
}

fn optionalStrings(gpa: model.Gpa, value: ?std.json.Value) ![]const []const u8 {
    return stringList(gpa, value orelse return &.{});
}

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Null means `"off"`.
fn severityOf(value: std.json.Value) error{InvalidSeverity}!?model.Severity {
    const s = switch (value) {
        .string => |text| text,
        else => return error.InvalidSeverity,
    };
    if (mem.eql(u8, s, "off")) return null;
    if (mem.eql(u8, s, "error")) return .@"error";
    if (mem.eql(u8, s, "warning") or mem.eql(u8, s, "warn")) return .warning;
    if (mem.eql(u8, s, "note") or mem.eql(u8, s, "info")) return .note;
    return error.InvalidSeverity;
}

fn appendStrings(gpa: model.Gpa, list: *std.ArrayList([]const u8), value: std.json.Value) !void {
    switch (value) {
        .array => |arr| {
            for (arr.items) |item| {
                switch (item) {
                    .string => |s| try list.append(gpa, s),
                    else => {},
                }
            }
        },
        .string => |s| try list.append(gpa, s),
        else => {},
    }
}

fn asU32(value: ?std.json.Value) ?u32 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        .float => |f| if (f >= 0 and f <= @as(f64, @floatFromInt(std.math.maxInt(u32)))) @intFromFloat(f) else null,
        else => null,
    };
}

fn testModel(alloc: Allocator) Model {
    return .{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
}

test "parse project rules and suppressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m,
        \\{"project_rules":{"import-cycle":"error","call-cycle":"warning"},"suppressions":[{"rule":"import-cycle","key":"a.zig,b.zig","reason":"legacy"}]}
    );
    try m.validateProjectConfig();

    try std.testing.expectEqual(model.Severity.@"error", m.projectSeverity("import-cycle"));
    try std.testing.expectEqual(model.Severity.warning, m.projectSeverity("call-cycle"));
    try std.testing.expectEqual(@as(usize, 1), m.config.suppressions.items.len);
    try std.testing.expectEqualStrings("a.zig,b.zig", m.config.suppressions.items[0].key);
}

test "parse project rule switched off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m, "{\"project_rules\":{\"import-cycle\":\"off\"}}");
    try m.validateProjectConfig();

    try std.testing.expectEqual(@as(?model.Severity, null), m.projectSeverity("import-cycle"));
    try std.testing.expectEqual(model.Severity.warning, m.projectSeverity("call-cycle"));
}

test "reject unknown project rule" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m, "{\"project_rules\":{\"not-a-rule\":\"error\"}}");
    try std.testing.expectError(error.UnknownProjectRule, m.validateProjectConfig());
}

test "reject suppression without reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m, "{\"suppressions\":[{\"rule\":\"import-cycle\",\"key\":\"a.zig\"}]}");
    try std.testing.expectError(error.MissingSuppressionReason, m.validateProjectConfig());
}

test "reject suppression without key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m, "{\"suppressions\":[{\"rule\":\"import-cycle\",\"reason\":\"legacy\"}]}");
    try std.testing.expectError(error.MissingSuppressionKey, m.validateProjectConfig());
}

test "reject invalid project severity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try std.testing.expectError(error.InvalidSeverity, parse(&m, "{\"project_rules\":{\"import-cycle\":\"loud\"}}"));
}

test "parse test roots and test-only severity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m,
        \\{"test_roots":["src/unit_tests.zig","customworkflows/generated_tests.zig"],"project_rules":{"test-only-import":"error"}}
    );
    try m.validateProjectConfig();

    try std.testing.expectEqual(@as(usize, 2), m.config.test_roots.items.len);
    try std.testing.expectEqualStrings("src/unit_tests.zig", m.config.test_roots.items[0]);
    try std.testing.expectEqual(model.Severity.@"error", m.projectSeverity("test-only-import"));
}

test "parse graph exclusions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = testModel(arena.allocator());

    try parse(&m,
        \\{"graph":{"exclude":["src/unit_tests.zig","src/integration_tests.zig"]}}
    );

    try std.testing.expectEqual(@as(usize, 2), m.config.graph_exclude.items.len);
    try std.testing.expect(m.graphExcludes("src/unit_tests.zig"));
    try std.testing.expect(m.graphExcludes("src/integration_tests.zig"));
    try std.testing.expect(!m.graphExcludes("src/main.zig"));
}
