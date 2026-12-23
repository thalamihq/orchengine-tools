//! The `architecture` project rule: checks every `@import` of every checked
//! file against the layers in `zigdepends.json`, and reports a file that
//! belongs to no layer.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const model = @import("model.zig");

const Model = model.Model;
const Architecture = model.Architecture;
const pathMatches = model.pathMatches;
const matchesAnyPath = model.matchesAnyPath;

const rule_id = "architecture";

pub fn addFindings(model_ptr: *Model) !void {
    const gpa = model_ptr.gpa;
    const severity = model_ptr.projectSeverity(rule_id) orelse return;
    const weight = model_ptr.findingWeight(rule_id, severity);
    const arch = model_ptr.config.architecture orelse {
        // A project that enforces the rule but lost its section, for example
        // to a misspelled key, must not pass unchecked.
        if (severity == .@"error") try model_ptr.findings.append(gpa, .{
            .rule_id = rule_id,
            .severity = severity,
            .message = "the architecture rule is an error, but there is no architecture section to check",
            .path = "zigdepends.json",
            .source = .project,
            .weight = weight,
            .key = "zigdepends.json",
        });
        return;
    };

    var covered: usize = 0;
    for (model_ptr.files.items, 0..) |file, file_idx| {
        const label = model_ptr.fileLabel(@intCast(file_idx));
        if (!arch.coversFile(label)) continue;
        covered += 1;
        if (file.parse_errors > 0) try model_ptr.findings.append(gpa, .{
            .rule_id = rule_id,
            .severity = severity,
            .message = "file does not parse, so its imports cannot all be checked",
            .path = label,
            .line = 1,
            .source = .project,
            .weight = weight,
            .key = try gpa.print("{s}:<parse>", .{label}),
        });
        const layer = arch.layerOf(label) orelse {
            try model_ptr.findings.append(gpa, .{
                .rule_id = rule_id,
                .severity = severity,
                .message = "file is in no architecture layer; add it to a layer's paths or to architecture.exclude",
                .path = label,
                .line = 1,
                .source = .project,
                .weight = weight,
                .key = label,
            });
            continue;
        };
        for (file.imports.items, 0..) |imp, i| {
            // A file can hold the same import in production code and in a
            // test, or bound and used directly; report it once, at its first
            // line.
            if (seenBefore(file.imports.items[0..i], imp.raw)) continue;
            const line = firstLine(file.imports.items[i..], imp.raw);
            const why = try checkImport(gpa, arch, label, layer, imp.raw) orelse continue;
            try model_ptr.findings.append(gpa, .{
                .rule_id = rule_id,
                .severity = severity,
                .message = try gpa.print("layer '{s}' may not import \"{s}\": {s}", .{
                    arch.layers[layer].name,
                    imp.raw,
                    why,
                }),
                .path = label,
                .line = line,
                .source = .project,
                .weight = weight,
                .key = try gpa.print("{s}:{s}", .{ label, imp.raw }),
            });
        }
    }
    // An `include` that matches nothing would otherwise pass silently.
    if (covered == 0 and model_ptr.files.items.len > 0) {
        try model_ptr.findings.append(gpa, .{
            .rule_id = rule_id,
            .severity = severity,
            .message = "architecture.include and architecture.exclude leave no analysed file to check",
            .path = "zigdepends.json",
            .source = .project,
            .weight = weight,
            .key = "zigdepends.json",
        });
    }
}

fn firstLine(imports: []const model.Import, raw: []const u8) u32 {
    var line: u32 = std.math.maxInt(u32);
    for (imports) |imp| {
        if (mem.eql(u8, imp.raw, raw)) line = @min(line, imp.first_line);
    }
    return line;
}

fn seenBefore(earlier: []const model.Import, raw: []const u8) bool {
    for (earlier) |imp| {
        if (mem.eql(u8, imp.raw, raw)) return true;
    }
    return false;
}

/// An import names a file when it ends in `.zig` or `.zon`, or has a path
/// separator; otherwise it names a module.
fn isPathImport(raw: []const u8) bool {
    return mem.endsWith(u8, raw, ".zig") or mem.endsWith(u8, raw, ".zon") or
        mem.findScalar(u8, raw, '/') != null;
}

/// Returns why the import breaks a rule, or null when it is allowed.
fn checkImport(gpa: Allocator, arch: Architecture, from: []const u8, layer_idx: u32, raw: []const u8) !?[]const u8 {
    // The compiler decodes escapes, so an escaped spelling could hide a path or
    // a module name from the rules.
    if (mem.findScalar(u8, raw, '\\') != null) return "write the import without escapes";
    if (isPathImport(raw)) {
        const dir = std.Io.Dir.path.dirnamePosix(from) orelse ".";
        const target = try std.Io.Dir.path.resolveAllocPosix(gpa, &.{ dir, raw });
        return checkPath(gpa, arch, from, layer_idx, target);
    }
    return checkModule(gpa, arch, from, layer_idx, raw);
}

fn checkPath(gpa: Allocator, arch: Architecture, from: []const u8, layer_idx: u32, target: []const u8) !?[]const u8 {
    for (arch.groups) |group| {
        if (!matchesAnyPath(group.files, from)) continue;
        if (matchesAnyPath(group.deny_paths, target)) {
            return try gpa.print("rule '{s}' denies {s}", .{ group.name, target });
        }
    }
    const layer = arch.layers[layer_idx];
    const allowed = layer.imports orelse return null;
    const target_idx = arch.layerOf(target) orelse {
        return try gpa.print("{s} is in no architecture layer", .{target});
    };
    for (allowed) |entry| {
        if (entry.layer != target_idx) continue;
        if (entry.only.len == 0 or matchesAnyPath(entry.only, target)) return null;
        return try gpa.print("{s} is not among the files of layer '{s}' it may import", .{
            target,
            arch.layers[target_idx].name,
        });
    }
    return try gpa.print("{s} is in layer '{s}', which layer '{s}' may not import", .{
        target,
        arch.layers[target_idx].name,
        layer.name,
    });
}

fn checkModule(gpa: Allocator, arch: Architecture, from: []const u8, layer_idx: u32, name: []const u8) !?[]const u8 {
    if (mem.eql(u8, name, "std") or mem.eql(u8, name, "builtin")) return null;
    for (arch.groups) |group| {
        if (!matchesAnyPath(group.files, from)) continue;
        if (matchesAnyName(group.deny_modules, name)) {
            return try gpa.print("rule '{s}' denies module \"{s}\"", .{ group.name, name });
        }
    }
    const allowed = switch (arch.layers[layer_idx].modules) {
        .any => true,
        .allow => |names| matchesAnyName(names, name),
        .deny => |names| !matchesAnyName(names, name),
    };
    if (allowed) return null;
    return try gpa.print("module \"{s}\" is not allowed in this layer", .{name});
}

fn matchesAnyName(patterns: []const []const u8, name: []const u8) bool {
    for (patterns) |pattern| {
        if (pathMatches(pattern, name)) return true;
    }
    return false;
}

const testing = std.testing;
const analyze = @import("analyze.zig");
const config = @import("config.zig");
const extract = @import("extract.zig");

/// A made-up project with one layer or group for each kind of rule.
const example_config = @embedFile("testdata/architecture/example.json");

const SourceFile = struct {
    path: []const u8,
    source: [:0]const u8,
};

/// Runs the whole analysis over `files` with `config_json` and returns the
/// findings of this rule.
fn findingsFor(arena: Allocator, config_json: []const u8, files: []const SourceFile) ![]const model.Finding {
    const m = try arena.create(Model);
    m.* = .{ .gpa = arena, .root = ".", .title = "test", .settings = .{} };
    try config.parse(m, config_json);
    try m.validateProjectConfig();
    for (files) |file| try extract.extractSource(m, file.path, file.path, file.source);
    try analyze.run(m);
    var findings: std.ArrayList(model.Finding) = .empty;
    for (m.findings.items) |finding| {
        if (mem.eql(u8, finding.rule_id, rule_id)) try findings.append(arena, finding);
    }
    return findings.items;
}

/// The import of the one unsuppressed finding for a single file of the example,
/// or null when it has none.
fn rejectedImport(arena: Allocator, path: []const u8, source: [:0]const u8) !?[]const u8 {
    const findings = try findingsFor(arena, example_config, &.{.{ .path = path, .source = source }});
    var rejected: ?[]const u8 = null;
    for (findings) |finding| {
        if (finding.suppressed) continue;
        try testing.expect(rejected == null);
        const key = finding.key.?;
        rejected = key[mem.findScalar(u8, key, ':').? + 1 ..];
    }
    return rejected;
}

test "rejects imports that break a rule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { file: []const u8, import: []const u8 };
    const cases = [_]Case{
        // A layer that is not listed, by path.
        .{ .file = "src/core/events.zig", .import = "../app/storage.zig" },
        .{ .file = "src/core.zig", .import = "app/storage.zig" },
        .{ .file = "src/app/run.zig", .import = "../ui/window.zig" },
        // `host` is matched before the wider `app`, so it has its own rules.
        .{ .file = "src/app/host/http.zig", .import = "../../plugins/remote.zig" },
        .{ .file = "src/app/host/http.zig", .import = "plugin_csv" },
        // Only one file of the target layer is allowed.
        .{ .file = "src/clients/github.zig", .import = "../core/events.zig" },
        // A path outside every layer.
        .{ .file = "src/app/run.zig", .import = "../../build/tool.zig" },
        .{ .file = "src/app/run.zig", .import = "../../../outside.zig" },
        // Modules missing from an allow list or named in a deny list.
        .{ .file = "src/core/events.zig", .import = "storage" },
        .{ .file = "src/clients/github.zig", .import = "clock" },
        .{ .file = "src/plugins/remote/pack.zig", .import = "clock" },
        .{ .file = "src/app/run.zig", .import = "assets" },
        // The layer allows these, and the group does not.
        .{ .file = "src/plugins/pure/add.zig", .import = "client_github" },
        .{ .file = "src/plugins/pure/add.zig", .import = "plugin_github" },
        .{ .file = "src/plugins/pure/add.zig", .import = "../../clients/github.zig" },
        .{ .file = "src/plugins/pure/add.zig", .import = "../remote.zig" },
        .{ .file = "src/plugins/pure/add.zig", .import = "../remote/pack.zig" },
        // Escapes would hide a path or a denied module from the rules.
        .{ .file = "src/core/events.zig", .import = "..\\x2fapp\\x2fstorage.zig" },
        .{ .file = "src/app/run.zig", .import = "asset\\x73" },
    };
    for (cases) |c| {
        const source = try arena.allocator().printSentinel("const x = @import(\"{s}\");", .{c.import}, 0);
        const got = try rejectedImport(arena.allocator(), c.file, source);
        testing.expectEqualStrings(c.import, got orelse "<allowed>") catch |err| {
            std.log.err("{s}: {s}", .{ c.file, source });
            return err;
        };
    }
}

test "allows imports that keep the rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { file: []const u8, import: []const u8 };
    const cases = [_]Case{
        .{ .file = "src/core/http.zig", .import = "std" },
        .{ .file = "src/core/http.zig", .import = "clock" },
        // A sibling file is a path, not a module, even without a separator.
        .{ .file = "src/core/http.zig", .import = "clock.zig" },
        .{ .file = "src/core/http.zig", .import = "table.zon" },
        .{ .file = "src/clients/github.zig", .import = "http" },
        .{ .file = "src/clients/github.zig", .import = "../core/http.zig" },
        .{ .file = "src/plugins/remote/pack.zig", .import = "client_github" },
        // The group's path limits stop at its own files.
        .{ .file = "src/plugins/remote/pack.zig", .import = "../../clients/github.zig" },
        .{ .file = "src/plugins/pure/add.zig", .import = "api" },
        .{ .file = "src/plugins/pure/add.zig", .import = "sub.zig" },
        .{ .file = "src/app/host/http.zig", .import = "../run.zig" },
        .{ .file = "src/app/run.zig", .import = "host/http.zig" },
        // Only denied modules are rejected.
        .{ .file = "src/app/run.zig", .import = "plugin_csv" },
        // An unrestricted layer may import anything, in a layer or not.
        .{ .file = "src/ui/window.zig", .import = "assets" },
        .{ .file = "src/ui/window.zig", .import = "../../build/tool.zig" },
    };
    for (cases) |c| {
        const source = try arena.allocator().printSentinel("const x = @import(\"{s}\");", .{c.import}, 0);
        const got = try rejectedImport(arena.allocator(), c.file, source);
        testing.expectEqual(@as(?[]const u8, null), got) catch |err| {
            std.log.err("{s}: {s}", .{ c.file, source });
            return err;
        };
    }
}

test "an exception for one file and one import is suppressed with its reason" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const findings = try findingsFor(arena.allocator(), example_config, &.{
        .{ .path = "src/plugins/entry.zig", .source = "const r = @import(\"registry\");" },
        .{ .path = "src/plugins/other.zig", .source = "const r = @import(\"registry\");" },
    });
    try testing.expectEqual(@as(usize, 2), findings.len);
    try testing.expect(findings[0].suppressed);
    try testing.expectEqualStrings("the entry point is compiled with the registry", findings[0].suppression_reason.?);
    try testing.expect(!findings[1].suppressed);
}

test "a finding names the file, line, import, layer, and broken rule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { file: SourceFile, line: u32, message: []const u8 };
    const cases = [_]Case{
        .{
            .file = .{ .path = "src/core/events.zig", .source = "const std = @import(\"std\");\n\nconst s = @import(\"../app/storage.zig\");\n" },
            .line = 3,
            .message = "layer 'core' may not import \"../app/storage.zig\": src/app/storage.zig is in layer 'app', which layer 'core' may not import",
        },
        .{
            .file = .{ .path = "src/plugins/pure/add.zig", .source = "const g = @import(\"client_github\");\n" },
            .line = 1,
            .message = "layer 'plugins' may not import \"client_github\": rule 'pure-plugins' denies module \"client_github\"",
        },
        .{
            .file = .{ .path = "src/plugins/pure/sub.zig", .source = "const g = @import(\"../../clients/github.zig\");\n" },
            .line = 1,
            .message = "layer 'plugins' may not import \"../../clients/github.zig\": rule 'pure-plugins' denies src/clients/github.zig",
        },
        .{
            .file = .{ .path = "src/clients/github.zig", .source = "const e = @import(\"../core/events.zig\");\n" },
            .line = 1,
            .message = "layer 'clients' may not import \"../core/events.zig\": src/core/events.zig is not among the files of layer 'core' it may import",
        },
        .{
            .file = .{ .path = "src/app/run.zig", .source = "const a = @import(\"assets\");\n" },
            .line = 1,
            .message = "layer 'app' may not import \"assets\": module \"assets\" is not allowed in this layer",
        },
        .{
            .file = .{ .path = "src/app/storage.zig", .source = "const t = @import(\"../../build/tool.zig\");\n" },
            .line = 1,
            .message = "layer 'app' may not import \"../../build/tool.zig\": build/tool.zig is in no architecture layer",
        },
    };
    for (cases) |c| {
        const findings = try findingsFor(arena.allocator(), example_config, &.{c.file});
        try testing.expectEqual(@as(usize, 1), findings.len);
        try testing.expectEqualStrings(c.file.path, findings[0].path);
        try testing.expectEqual(c.line, findings[0].line);
        try testing.expectEqualStrings(c.message, findings[0].message);
        try testing.expectEqual(model.Severity.@"error", findings[0].severity);
        try testing.expectEqual(model.FindingSource.project, findings[0].source);
        try testing.expectEqual(@as(u32, 10), findings[0].weight);
    }
}

test "an enforced rule without its section is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const files = [_]SourceFile{.{ .path = "src/a.zig", .source = "" }};
    const missing = "{\"project_rules\":{\"architecture\":\"error\"},\"architectur\":{}}";
    const findings = try findingsFor(arena.allocator(), missing, &files);
    try testing.expectEqual(@as(usize, 1), findings.len);
    try testing.expectEqualStrings("zigdepends.json", findings[0].path);
    // A project that lists the rule below error may not have moved to it yet.
    const advisory = "{\"project_rules\":{\"architecture\":\"note\"}}";
    try testing.expectEqual(@as(usize, 0), (try findingsFor(arena.allocator(), advisory, &files)).len);
}

test "a checked file that does not parse is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const findings = try findingsFor(arena.allocator(), example_config, &.{
        .{ .path = "src/core/a.zig", .source = "const = ;" },
    });
    try testing.expectEqual(@as(usize, 1), findings.len);
    try testing.expectEqualStrings("src/core/a.zig:<parse>", findings[0].key.?);
}

test "a file in no layer is reported unless excluded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const files = [_]SourceFile{
        .{ .path = "src/unknown_module.zig", .source = "const std = @import(\"std\");" },
        .{ .path = "src/vendored/lib.zig", .source = "const std = @import(\"std\");" },
    };
    const config_json =
        \\{"project_rules":{"architecture":"warning"},"architecture":{"include":["src"],"exclude":["src/vendored"],
        \\"layers":[{"name":"core","paths":["src/core"],"imports":["core"],"modules":{"allow":[]}}]}}
    ;
    const findings = try findingsFor(arena.allocator(), config_json, &files);
    try testing.expectEqual(@as(usize, 1), findings.len);
    try testing.expectEqualStrings("src/unknown_module.zig", findings[0].path);
    try testing.expectEqual(@as(u32, 1), findings[0].line);
    try testing.expectEqualStrings("src/unknown_module.zig", findings[0].key.?);
    try testing.expectEqual(model.Severity.warning, findings[0].severity);
}

test "the rule is off unless project_rules turns it on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const section =
        \\"architecture":{"layers":[{"name":"a","paths":["src/a"],"imports":["a"],"modules":{"allow":[]}}]}}
    ;
    const files = [_]SourceFile{.{ .path = "src/b.zig", .source = "const std = @import(\"std\");" }};
    for ([_][]const u8{ "{", "{\"project_rules\":{\"architecture\":\"off\"}," }) |prefix| {
        const config_json = try mem.concat(arena.allocator(), u8, &.{ prefix, section });
        try testing.expectEqual(@as(usize, 0), (try findingsFor(arena.allocator(), config_json, &files)).len);
    }
    const on = try mem.concat(arena.allocator(), u8, &.{ "{\"project_rules\":{\"architecture\":\"warning\"},", section });
    try testing.expectEqual(@as(usize, 1), (try findingsFor(arena.allocator(), on, &files)).len);
}

test "files outside include are skipped, and an include that matches nothing is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outside: SourceFile = .{ .path = "build/tool.zig", .source = "const e = @import(\"../src/ui/window.zig\");" };
    const inside: SourceFile = .{ .path = "src/ui/window.zig", .source = "const std = @import(\"std\");" };
    try testing.expectEqual(@as(usize, 0), (try findingsFor(arena.allocator(), example_config, &.{ outside, inside })).len);

    const findings = try findingsFor(arena.allocator(), example_config, &.{outside});
    try testing.expectEqual(@as(usize, 1), findings.len);
    try testing.expectEqualStrings("zigdepends.json", findings[0].path);
    try testing.expectEqual(model.Severity.@"error", findings[0].severity);
}

test "an import is reported once, at its first line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { source: [:0]const u8, line: u32 };
    const cases = [_]Case{
        .{ .source = "comptime {\n    _ = @import(\"storage\");\n}\n", .line = 2 },
        .{ .source = "comptime {\n    _ = @import(\"storage\");\n}\nconst s = @import(\"storage\");\n", .line = 2 },
        .{ .source = "const s = @import(\"storage\");\ntest \"x\" {\n    const t = @import(\"storage\");\n    _ = t;\n}\n", .line = 1 },
        // The production import is extracted first but comes later.
        .{ .source = "test \"x\" {\n    _ = @import(\"storage\");\n}\nconst s = @import(\"storage\");\n", .line = 2 },
    };
    for (cases) |c| {
        const findings = try findingsFor(arena.allocator(), example_config, &.{.{ .path = "src/core/events.zig", .source = c.source }});
        try testing.expectEqual(@as(usize, 1), findings.len);
        try testing.expectEqual(c.line, findings[0].line);
    }
}

test "a group limits a layer that may import anything, but never std or builtin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const config_json =
        \\{"project_rules":{"architecture":"warning"},"architecture":{"layers":[{"name":"a","paths":["src"],"imports":"*","modules":"*"}],
        \\"groups":[{"name":"none","files":["src"],"deny_modules":["*"],"deny_paths":["src/secret"]}]}}
    ;
    const findings = try findingsFor(arena.allocator(), config_json, &.{.{
        .path = "src/a.zig",
        .source = "const std = @import(\"std\");\nconst b = @import(\"builtin\");\nconst x = @import(\"x\");\nconst y = @import(\"secret/y.zig\");\nconst z = @import(\"z.zig\");",
    }});
    try testing.expectEqual(@as(usize, 2), findings.len);
    try testing.expectEqualStrings("src/a.zig:x", findings[0].key.?);
    try testing.expectEqualStrings("src/a.zig:secret/y.zig", findings[1].key.?);
}

test "layers match in order and module globs match prefixes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const config_json =
        \\{"project_rules":{"architecture":"warning"},"architecture":{"layers":[
        \\{"name":"inner","paths":["src/outer/inner"],"imports":["inner"],"modules":{"deny":["ext_*"]}},
        \\{"name":"outer","paths":["src/outer"],"imports":["inner","outer"],"modules":"*"}]}}
    ;
    const findings = try findingsFor(arena.allocator(), config_json, &.{
        .{ .path = "src/outer/inner/a.zig", .source = "const o = @import(\"../b.zig\");\nconst e = @import(\"ext_x\");\nconst f = @import(\"extra\");" },
        .{ .path = "src/outer/b.zig", .source = "const i = @import(\"inner/a.zig\");\nconst e = @import(\"ext_x\");" },
    });
    try testing.expectEqual(@as(usize, 2), findings.len);
    try testing.expectEqualStrings("src/outer/inner/a.zig:../b.zig", findings[0].key.?);
    try testing.expectEqualStrings("src/outer/inner/a.zig:ext_x", findings[1].key.?);
}

test "architecture config errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { json: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .json = "{\"architecture\":{}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[]}}", .err = error.InvalidArchitecture },
        // Every layer field is required.
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\"}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"modules\":\"*\"}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[],\"imports\":\"*\",\"modules\":\"*\"}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":[\"b\"],\"modules\":\"*\"}]}}", .err = error.UnknownArchitectureLayer },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":{\"allow\":[],\"deny\":[]}}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":\"*\"},{\"name\":\"a\",\"paths\":[\"lib\"],\"imports\":\"*\",\"modules\":\"*\"}]}}", .err = error.DuplicateArchitectureLayer },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":\"*\"}],\"groups\":[{\"name\":\"g\",\"files\":[\"src\"]}]}}", .err = error.InvalidArchitecture },
        // A value of the wrong shape fails instead of widening the rule.
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":[{\"layer\":\"a\"}],\"modules\":\"*\"}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":[{\"layer\":\"a\",\"only\":[]}],\"modules\":\"*\"}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"all\",\"modules\":\"*\"}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":{}}]}}", .err = error.InvalidArchitecture },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":\"*\"}],\"groups\":[{\"name\":\"g\",\"files\":[\"src\"],\"deny_paths\":[\"x\"],\"deny_modules\":[1]}]}}", .err = error.InvalidArchitecture },
        // A misspelled key fails instead of dropping a restriction.
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":\"*\"}],\"group\":[]}}", .err = error.UnknownArchitectureKey },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"import\":[],\"imports\":\"*\",\"modules\":\"*\"}]}}", .err = error.UnknownArchitectureKey },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":\"*\"}],\"groups\":[{\"name\":\"g\",\"files\":[\"src\"],\"deny_paths\":[\"x\"],\"deny_module\":[\"y\"]}]}}", .err = error.UnknownArchitectureKey },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":\"*\",\"modules\":{\"allows\":[]}}]}}", .err = error.UnknownArchitectureKey },
        .{ .json = "{\"architecture\":{\"layers\":[{\"name\":\"a\",\"paths\":[\"src\"],\"imports\":[{\"layer\":\"a\",\"onyl\":[\"x\"]}],\"modules\":\"*\"}]}}", .err = error.UnknownArchitectureKey },
    };
    for (cases) |c| {
        var m: Model = .{ .gpa = arena.allocator(), .root = ".", .title = "test", .settings = .{} };
        testing.expectError(c.err, config.parse(&m, c.json)) catch |err| {
            std.log.err("{s}", .{c.json});
            return err;
        };
    }
}
