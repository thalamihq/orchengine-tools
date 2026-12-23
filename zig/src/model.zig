const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Ast = std.zig.Ast;

pub const Gpa = Allocator;
pub const no_fn = std.math.maxInt(u32);

pub const Severity = enum {
    @"error",
    warning,
    note,
};

pub const FindingSource = enum {
    zlint,
    project,
};

pub const Finding = struct {
    rule_id: []const u8,
    severity: Severity,
    message: []const u8,
    path: []const u8,
    line: u32 = 0,
    end_line: u32 = 0,
    source: FindingSource,
    weight: u32 = 0,
    key: ?[]const u8 = null,
    suppressed: bool = false,
    suppression_reason: ?[]const u8 = null,
};

pub const Suppression = struct {
    rule_id: []const u8,
    key: []const u8,
    reason: []const u8,
};

pub const project_rule_ids = [_][]const u8{
    "import-cycle",
    "module-cycle",
    "call-cycle",
    "uncalled-private-function",
    "architecture",
    "test-only-import",
};

/// Test roots keep direct imports for discoverability, so their aliases are
/// allowed to be referenced only from tests. Projects can extend this list in
/// `zigdepends.json` with `test_roots`.
pub const default_test_roots = [_][]const u8{
    "src/unit_tests.zig",
    "src/integration_tests.zig",
};

pub const Settings = struct {
    max_call_nodes: usize = 80,
    min_debt: u32 = 0,
};

pub const Confidence = enum {
    same_file,
    alias,
    method,
    global,
    unresolved,
    external,
};

pub const CapSource = enum {
    none,
    param,
    field,
    local,
    global,
    inherited,
};

pub const AccessKind = enum {
    read,
    write,
    read_write,
};

pub const FieldInfo = struct {
    name: []const u8,
    type_text: []const u8,
    container: []const u8,
    file: u32,
    line: u32,
    default_text: ?[]const u8 = null,
    reads: u32 = 0,
    writes: u32 = 0,
    is_pointer: bool = false,
    is_slice: bool = false,
    is_allocator: bool = false,
    is_io: bool = false,
};

pub const TypeInfo = struct {
    name: []const u8,
    file: u32,
    line: u32,
    start: u32 = 0,
    end: u32 = 0,
    fields: std.ArrayList(u32) = .empty,
    has_init: bool = false,
    has_deinit: bool = false,
    is_pub: bool = false,
    /// Innermost enclosing named container; null when declared at file scope.
    /// Together with the name this is the type's qualified identity.
    parent: ?u32 = null,
    /// Declared inside a named test (for example a local struct in a test body).
    in_test: bool = false,
    /// Identifier references to this type name in its file, split by
    /// production/test reachability from `pub` and test declarations.
    /// References from decls reachable by neither count as neither, and
    /// references inside the type's own span never count.
    test_refs: u32 = 0,
    prod_refs: u32 = 0,

    /// Non-public type used only from tests. The report excludes these the
    /// way test-only imports are excluded from cycle checks: they are test
    /// scaffolding (capture/fake transports, case tables), not production
    /// structure. Public types are API and always shown.
    pub fn isTestOnly(self: TypeInfo) bool {
        if (self.is_pub) return false;
        if (self.in_test) return true;
        return self.test_refs > 0 and self.prod_refs == 0;
    }
};

pub const FieldAccess = struct {
    fn_idx: u32,
    type_id: u32,
    field_id: u32,
    line: u32,
    kind: AccessKind,
};

pub const Config = struct {
    exclude: std.ArrayList([]const u8) = .empty,
    graph_exclude: std.ArrayList([]const u8) = .empty,
    generated_paths: std.ArrayList([]const u8) = .empty,
    generated_markers: std.ArrayList([]const u8) = .empty,
    test_roots: std.ArrayList([]const u8) = .empty,
    include_generated_metrics: bool = false,
    debug_io: bool = false,
    track_capabilities: bool = true,
    track_fields: bool = true,
    rule_weights: std.StringHashMapUnmanaged(u32) = .empty,
    default_error_weight: u32 = 10,
    default_warning_weight: u32 = 1,
    default_note_weight: u32 = 0,
    /// Null means the rule is off.
    project_rule_severities: std.StringHashMapUnmanaged(?Severity) = .empty,
    suppressions: std.ArrayList(Suppression) = .empty,
    /// Layer import rules checked by the `architecture` project rule; null
    /// when `zigdepends.json` has no `architecture` section.
    architecture: ?Architecture = null,
};

/// Layer import rules from the `architecture` section of `zigdepends.json`.
/// Paths are `pathMatches` patterns relative to the project root.
pub const Architecture = struct {
    /// Files the rule checks; empty means every analysed file.
    include: []const []const u8 = &.{},
    /// Files the rule skips, even when `include` matches them.
    exclude: []const []const u8 = &.{},
    /// In order: a file belongs to the first layer whose paths match it.
    layers: []const Layer = &.{},
    /// Narrower rules that apply on top of the layer rules.
    groups: []const Group = &.{},

    pub const Layer = struct {
        name: []const u8,
        paths: []const []const u8,
        /// Layers this layer may import by relative path; null means any
        /// path, in a layer or not.
        imports: ?[]const LayerImport,
        modules: Modules,
    };

    pub const LayerImport = struct {
        /// Index into `layers`.
        layer: u32,
        /// When non-empty, only these paths of the target layer.
        only: []const []const u8 = &.{},
    };

    /// Named modules (`@import("name")`) a layer may use. `std` and
    /// `builtin` are always allowed. Entries are names or globs such as
    /// `client_*`.
    pub const Modules = union(enum) {
        any,
        allow: []const []const u8,
        deny: []const []const u8,
    };

    /// Files matching `files` may not import the denied modules or paths,
    /// whatever their layer allows.
    pub const Group = struct {
        name: []const u8,
        files: []const []const u8,
        deny_modules: []const []const u8 = &.{},
        deny_paths: []const []const u8 = &.{},
    };

    pub fn layerOf(self: Architecture, rel_path: []const u8) ?u32 {
        for (self.layers, 0..) |layer, i| {
            if (matchesAnyPath(layer.paths, rel_path)) return @intCast(i);
        }
        return null;
    }

    pub fn coversFile(self: Architecture, rel_path: []const u8) bool {
        if (self.include.len > 0 and !matchesAnyPath(self.include, rel_path)) return false;
        return !matchesAnyPath(self.exclude, rel_path);
    }
};

pub fn matchesAnyPath(patterns: []const []const u8, rel_path: []const u8) bool {
    for (patterns) |pattern| {
        if (pathMatches(pattern, rel_path)) return true;
    }
    return false;
}

pub const SkippedFile = struct {
    path: []const u8,
    reason: []const u8,
};

pub const Import = struct {
    raw: []const u8,
    alias: ?[]const u8 = null,
    /// Further aliases bound to the same file by additional declarations
    /// (`const a = @import("x.zig"); const b = @import("x.zig");`).
    extra_aliases: []const []const u8 = &.{},
    line: u32,
    /// Lowest line of every declaration merged into this import; `line`
    /// stays the line of the declaration that keeps the alias.
    first_line: u32 = std.math.maxInt(u32),
    /// Byte offset of the `@import` call, used to tell whether the declaration
    /// itself lives inside a test.
    offset: u32 = 0,
    /// Alias references inside and outside test declarations.
    test_refs: u32 = 0,
    prod_refs: u32 = 0,
    /// The import declaration is nested inside a named test.
    in_test: bool = false,
    /// The import is part of a public facade re-export.
    exported: bool = false,
    resolved: ?u32 = null,
    excluded: bool = false,

    /// True when `name` is the primary alias or one of the extra aliases.
    pub fn hasAlias(self: Import, name: []const u8) bool {
        if (self.alias) |a| {
            if (mem.eql(u8, a, name)) return true;
        }
        for (self.extra_aliases) |a| {
            if (mem.eql(u8, a, name)) return true;
        }
        return false;
    }

    /// The declaration is inside a named test, or it is only referenced from
    /// tests. Public re-exports are facade API, not test-only usage.
    pub fn isTestOnly(self: Import) bool {
        if (self.in_test) return true;
        if (self.exported) return false;
        return self.alias != null and self.test_refs > 0 and self.prod_refs == 0;
    }
};

pub const ParamInfo = struct {
    name: []const u8,
    type_text: []const u8,
    is_comptime: bool = false,
    is_mutable_ptr: bool = false,
    is_const_ptr: bool = false,
};

pub const Call = struct {
    name: []const u8,
    receiver: ?[]const u8,
    line: u32,
    caller: ?u32,
    resolved: ?u32 = null,
    confidence: Confidence = .unresolved,
    start: u32 = 0,
    end: u32 = 0,
    args: []const []const u8 = &.{},
    call_line_text: []const u8 = "",
    result_usage: []const u8 = "",
};

pub const FnInfo = struct {
    name: []const u8,
    parent: ?[]const u8 = null,
    /// Type id of the innermost enclosing named container (the qualified form
    /// of `parent`); null for file-scope functions.
    parent_type: ?u32 = null,
    /// Enclosed by some container, named or anonymous. False means the
    /// function is declared at file scope.
    in_container: bool = false,
    parent_allocator: bool = false,
    parent_io: bool = false,
    file: u32,
    line: u32,
    end_line: u32,
    start: u32,
    end: u32,
    params: u32,
    complexity: u32,
    nesting: u32,
    loc: u32,
    is_pub: bool,
    /// Reconstructed prototype text: `name(param types) return type`.
    sig_text: ?[]const u8 = null,
    /// Display signature including parameter names and visibility.
    display_sig: ?[]const u8 = null,
    /// Return type expression text.
    return_text: ?[]const u8 = null,
    /// Structured parameters in declaration order.
    param_list: []const ParamInfo = &.{},
    has_doc: bool,
    debt_min: u32 = 0,
    in_call_cycle: bool = false,
    cycle_id: ?u32 = null,
    sig_allocator: bool = false,
    sig_io: bool = false,
    direct_allocator: bool = false,
    direct_io: bool = false,
    inherited_allocator: bool = false,
    inherited_io: bool = false,
    needs_allocator: bool = false,
    needs_io: bool = false,
    debug_io: bool = false,
    logging: bool = false,
    alloc_source: CapSource = .none,
    io_source: CapSource = .none,
    /// Declared inside a test block (for example a local helper or method on a
    /// local struct inside a test body).
    in_test: bool = false,
    /// Non-public function (or member of a non-public container) reachable from
    /// tests and not reachable from production (`pub`) declarations.
    test_only: bool = false,
    /// Call-site indices owned by this function.
    call_sites: std.ArrayList(u32) = .empty,
    /// Caller function ids that resolve to this function.
    callers: std.ArrayList(u32) = .empty,

    /// Function declared inside a test block or non-public function/method only
    /// reachable from tests.
    pub fn isTestOnly(self: FnInfo) bool {
        return self.in_test or self.test_only;
    }
};

/// `const Self = @This();` declared directly in a container (or at file scope).
pub const ThisAlias = struct {
    name: []const u8,
    /// Type id of the container the alias names; null for the file root.
    scope: ?u32,
};

pub const FileInfo = struct {
    path: []const u8,
    dir: []const u8,
    source: []const u8,
    parse_errors: u32 = 0,
    generated: bool = false,
    generated_reason: ?[]const u8 = null,
    fns: std.ArrayList(u32) = .empty,
    imports: std.ArrayList(Import) = .empty,
    /// All functions by name, including methods of nested types.
    fn_names: std.StringHashMapUnmanaged(u32) = .empty,
    /// File-scope functions only: the members reachable as `alias.name()`
    /// through `@import`.
    root_fn_names: std.StringHashMapUnmanaged(u32) = .empty,
    /// Type ids declared in this file.
    types: std.ArrayList(u32) = .empty,
    /// The file is itself a struct: it declares top-level fields or
    /// `const Self = @This();` at file scope, so its file-scope functions are
    /// methods of the file's root type.
    root_is_struct: bool = false,
    this_aliases: std.ArrayList(ThisAlias) = .empty,
    type_names: std.StringHashMapUnmanaged(u32) = .empty,
    aliases: std.StringHashMapUnmanaged(u32) = .empty,
    todo_count: u32 = 0,
    debug_output_count: u32 = 0,
    unreachable_count: u32 = 0,
    swallow_count: u32 = 0,
    ptr_cast_count: u32 = 0,
    align_cast_count: u32 = 0,
    const_cast_count: u32 = 0,
    from_int_count: u32 = 0,
    debt_min: u32 = 0,
    in_import_cycle: bool = false,
    cycle_id: ?u32 = null,
};

pub const ModuleImport = struct {
    raw: []const u8,
    file: u32,
    line: u32,
};

pub const Cycle = struct {
    nodes: []u32,
};

pub const ModuleCycle = struct {
    /// Sorted module paths. A module is a top-level facade group.
    modules: []const []const u8,
    /// Representative file and import line for the finding location.
    path: []const u8,
    line: u32 = 0,
};

pub const Chain = struct {
    root: u32,
    nodes: []u32,
};

pub const Model = struct {
    gpa: Gpa,
    root: []const u8,
    title: []const u8,
    settings: Settings,
    config: Config = .{},
    excluded_files: std.ArrayList(SkippedFile) = .empty,
    excluded_by_path: std.StringHashMapUnmanaged([]const u8) = .empty,
    list_files: bool = false,
    files: std.ArrayList(FileInfo) = .empty,
    fns: std.ArrayList(FnInfo) = .empty,
    calls: std.ArrayList(Call) = .empty,
    types: std.ArrayList(TypeInfo) = .empty,
    fields: std.ArrayList(FieldInfo) = .empty,
    field_accesses: std.ArrayList(FieldAccess) = .empty,
    file_by_path: std.StringHashMapUnmanaged(u32) = .empty,
    global_fn: std.StringHashMapUnmanaged(u32) = .empty,
    module_imports: std.ArrayList(ModuleImport) = .empty,
    import_cycles: std.ArrayList(Cycle) = .empty,
    module_cycles: std.ArrayList(ModuleCycle) = .empty,
    call_cycles: std.ArrayList(Cycle) = .empty,
    chains: std.ArrayList(Chain) = .empty,
    unresolved_calls: u32 = 0,
    external_calls: u32 = 0,
    ambiguous_names: u32 = 0,
    resolved_calls: u32 = 0,
    mutual_call_cycles: u32 = 0,
    findings: std.ArrayList(Finding) = .empty,
    zlint_debt: u32 = 0,
    project_debt: u32 = 0,
    fn_debt: u32 = 0,
    file_debt: u32 = 0,
    structural_debt: u32 = 0,
    debug_debt: u32 = 0,
    cycle_debt: u32 = 0,
    total_debt: u32 = 0,

    pub fn lineOf(src: []const u8, off: u32) u32 {
        var line: u32 = 1;
        for (src[0..off]) |c| {
            if (c == '\n') line += 1;
        }
        return line;
    }

    pub fn addFile(self: *Model, path: []const u8, source: []const u8) !u32 {
        const id: u32 = @intCast(self.files.items.len);
        try self.files.append(self.gpa, .{
            .path = path,
            .dir = std.Io.Dir.path.dirname(path) orelse ".",
            .source = source,
        });
        try self.file_by_path.put(self.gpa, path, id);
        return id;
    }

    pub fn fileLabel(self: *const Model, file_idx: u32) []const u8 {
        const path = self.files.items[file_idx].path;
        if (mem.eql(u8, path, self.root)) return std.Io.Dir.path.basename(path);
        if (mem.startsWith(u8, path, self.root)) {
            if (path.len > self.root.len and path[self.root.len] == std.Io.Dir.path.sep) {
                return path[self.root.len + 1 ..];
            }
        }
        return path;
    }

    pub fn fileIndexByPath(self: *const Model, path: []const u8) ?u32 {
        if (self.file_by_path.get(path)) |file_idx| return file_idx;
        if (self.file_by_path.get(self.root)) |file_idx| {
            // The root is the only analysed file, so a relative path (file
            // label or project-relative zlint path) names it if it is a
            // trailing run of the root's components.
            if (std.Io.Dir.path.isAbsolute(path)) return null;
            const relative = std.Io.Dir.path.resolveAlloc(self.gpa, &.{path}) catch return null;
            defer self.gpa.free(relative);
            const head = mem.cutSuffix(u8, self.root, relative) orelse return null;
            return if (mem.endsWith(u8, head, std.Io.Dir.path.sep_str)) file_idx else null;
        }
        const resolved = std.Io.Dir.path.resolveAlloc(self.gpa, &.{ self.root, path }) catch return null;
        return self.file_by_path.get(resolved);
    }

    pub fn findingWeight(self: *const Model, rule_id: []const u8, severity: Severity) u32 {
        if (self.config.rule_weights.get(rule_id)) |weight| return weight;
        return switch (severity) {
            .@"error" => self.config.default_error_weight,
            .warning => self.config.default_warning_weight,
            .note => self.config.default_note_weight,
        };
    }

    /// The configured severity of a project rule, or null when it is off.
    pub fn projectSeverity(self: *const Model, rule_id: []const u8) ?Severity {
        if (self.config.project_rule_severities.get(rule_id)) |severity| return severity;
        // Added after `orchengine` started taking new versions on its own, so
        // it stays off until a project lists it.
        if (mem.eql(u8, rule_id, "architecture")) return null;
        return .warning;
    }

    pub fn isTestRoot(self: *const Model, rel_path: []const u8) bool {
        for (self.config.test_roots.items) |root| {
            if (pathMatches(root, rel_path)) return true;
        }
        for (default_test_roots) |root| {
            if (pathMatches(root, rel_path)) return true;
        }
        const basename = std.Io.Dir.path.basename(rel_path);
        return mem.eql(u8, basename, "unit_tests.zig") or
            mem.eql(u8, basename, "integration_tests.zig");
    }

    pub fn validateProjectConfig(self: *const Model) !void {
        var severities = self.config.project_rule_severities.iterator();
        while (severities.next()) |entry| {
            if (!isProjectRule(entry.key_ptr.*)) return error.UnknownProjectRule;
        }
        for (self.config.suppressions.items) |suppression| {
            if (!isProjectRule(suppression.rule_id)) return error.UnknownProjectRule;
            if (suppression.key.len == 0) return error.MissingSuppressionKey;
            if (suppression.reason.len == 0) return error.MissingSuppressionReason;
        }
    }

    pub fn applySuppressions(self: *Model) void {
        for (self.findings.items) |*finding| {
            if (finding.source != .project) continue;
            const key = finding.key orelse continue;
            for (self.config.suppressions.items) |suppression| {
                if (!mem.eql(u8, suppression.rule_id, finding.rule_id)) continue;
                if (!mem.eql(u8, suppression.key, key)) continue;
                finding.suppressed = true;
                finding.suppression_reason = suppression.reason;
                break;
            }
        }
    }

    pub fn fnLabel(self: *const Model, fn_idx: u32) []const u8 {
        const f = self.fns.items[fn_idx];
        return self.gpa.print("{s} {s}", .{
            self.fileLabel(f.file),
            f.name,
        }) catch f.name;
    }

    pub fn resolveImport(self: *Model, from: u32, raw: []const u8) ?u32 {
        const joined = self.resolveImportPath(from, raw) orelse return null;
        return self.file_by_path.get(joined);
    }

    pub fn resolveImportPath(self: *Model, from: u32, raw: []const u8) ?[]const u8 {
        if (mem.eql(u8, raw, "std") or
            mem.eql(u8, raw, "builtin") or
            mem.eql(u8, raw, "root")) return null;
        if (!mem.endsWith(u8, raw, ".zig")) return null;
        const f = self.files.items[from];
        return std.Io.Dir.path.resolveAlloc(self.gpa, &.{ f.dir, raw }) catch null;
    }

    pub fn isExternalImport(raw: []const u8) bool {
        return mem.eql(u8, raw, "std") or
            mem.eql(u8, raw, "builtin") or
            mem.eql(u8, raw, "root");
    }

    pub fn graphExcludes(self: *const Model, rel_path: []const u8) bool {
        for (self.config.graph_exclude.items) |pattern| {
            if (pathMatches(pattern, rel_path)) return true;
        }
        return false;
    }
};

pub fn isProjectRule(rule_id: []const u8) bool {
    inline for (project_rule_ids) |id| {
        if (mem.eql(u8, rule_id, id)) return true;
    }
    return false;
}

pub fn countOccurrences(haystack: []const u8, needle: []const u8) u32 {
    var n: u32 = 0;
    var i: usize = 0;
    while (mem.findPos(u8, haystack, i, needle)) |found| {
        n += 1;
        i = found + needle.len;
    }
    return n;
}

pub fn spanStart(ast: *const Ast, node: Ast.Node.Index) u32 {
    return ast.tokenStart(ast.firstToken(node));
}

pub fn spanEnd(ast: *const Ast, node: Ast.Node.Index) u32 {
    const last = ast.lastToken(node);
    return ast.tokenStart(last) + @as(u32, @intCast(ast.tokenSlice(last).len));
}

pub fn tokenTextRange(ast: *const Ast, node: Ast.Node.Index, src: []const u8) []const u8 {
    return src[spanStart(ast, node)..spanEnd(ast, node)];
}

/// Simple glob matcher used by zigdepends.json and --exclude. `*` and `**`
/// both match across path separators, which is convenient for config rules.
/// Trailing slashes in the pattern are ignored.
pub fn pathMatches(pattern_raw: []const u8, path_raw: []const u8) bool {
    const pattern = mem.trimEnd(u8, stripDotSlash(pattern_raw), "/");
    const path = stripDotSlash(path_raw);
    if (mem.findAny(u8, pattern, "*?") == null) {
        if (mem.eql(u8, pattern, path)) return true;
        if (path.len > pattern.len and
            mem.startsWith(u8, path, pattern) and
            path[pattern.len] == '/') return true;
        return false;
    }
    return globMatch(pattern, path);
}

fn stripDotSlash(s: []const u8) []const u8 {
    var out = s;
    while (mem.startsWith(u8, out, "./")) out = out[2..];
    return out;
}

fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var star_text: usize = 0;

    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == text[t] or pattern[p] == '?')) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_text = t;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            star_text += 1;
            t = star_text;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

test "path matching" {
    try std.testing.expect(pathMatches("src/proto_gen", "src/proto_gen/a.zig"));
    try std.testing.expect(pathMatches("src/proto_gen/**", "src/proto_gen/a/b.zig"));
    try std.testing.expect(pathMatches("**/*_gen.zig", "customworkflows/a_gen.zig"));
    try std.testing.expect(!pathMatches("src/generated", "src/generated.zig"));
}

test "path matching ignores trailing slashes" {
    try std.testing.expect(pathMatches("vendor/", "vendor/a.zig"));
    try std.testing.expect(pathMatches("vendor/", "vendor"));
    try std.testing.expect(!pathMatches("vendor/", "vendorx/a.zig"));
    try std.testing.expect(pathMatches("./vendor/", "vendor/a.zig"));
    try std.testing.expect(pathMatches("vendor//", "./vendor/a.zig"));
    try std.testing.expect(pathMatches("vendor/**/", "vendor/sub/a.zig"));
    try std.testing.expect(!pathMatches("vendor/**/", "vendorx/a.zig"));
}

test "single-file mode resolves relative finding paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var m = Model{
        .gpa = arena.allocator(),
        .root = "/repo/src/a.zig",
        .title = "test",
        .settings = .{},
    };
    const file_idx = try m.addFile(m.root, "");
    // Lookups own their allocations; the testing allocator reports leaks.
    m.gpa = std.testing.allocator;

    for ([_][]const u8{ "/repo/src/a.zig", "a.zig", "src/a.zig", "./src/a.zig" }) |path| {
        try std.testing.expectEqual(file_idx, m.fileIndexByPath(path));
    }
    for ([_][]const u8{ "b.zig", "rc/a.zig", "other/a.zig", "/elsewhere/a.zig" }) |path| {
        try std.testing.expectEqual(null, m.fileIndexByPath(path));
    }
}

test "lineOf and countOccurrences" {
    const src = "a\nb\nc";
    try std.testing.expectEqual(@as(u32, 1), Model.lineOf(src, 0));
    try std.testing.expectEqual(@as(u32, 2), Model.lineOf(src, 2));
    try std.testing.expectEqual(@as(u32, 3), Model.lineOf(src, 4));
    try std.testing.expectEqual(@as(u32, 2), countOccurrences("TODO x TODO", "TODO"));
    try std.testing.expectEqual(@as(u32, 0), countOccurrences("nothing", "TODO"));
}

test "apply project suppressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };
    try m.findings.append(alloc, .{
        .rule_id = "import-cycle",
        .severity = .@"error",
        .message = "cycle",
        .path = "a.zig",
        .source = .project,
        .key = "a.zig,b.zig",
        .weight = 10,
    });
    try m.config.suppressions.append(alloc, .{
        .rule_id = "import-cycle",
        .key = "a.zig,b.zig",
        .reason = "legacy",
    });

    m.applySuppressions();

    try std.testing.expect(m.findings.items[0].suppressed);
    try std.testing.expectEqualStrings("legacy", m.findings.items[0].suppression_reason.?);
}

test "test roots honor defaults and configured globs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = ".",
        .title = "test",
        .settings = .{},
    };

    try std.testing.expect(m.isTestRoot("src/unit_tests.zig"));
    try std.testing.expect(m.isTestRoot("src/integration_tests.zig"));
    try std.testing.expect(m.isTestRoot("nested/integration_tests.zig"));
    try std.testing.expect(!m.isTestRoot("src/unit_test_helpers.zig"));
    try std.testing.expect(!m.isTestRoot("customworkflows/generated_tests.zig"));

    try m.config.test_roots.append(alloc, "src/test/**");
    try std.testing.expect(m.isTestRoot("src/test/helpers.zig"));
}
