//! ## What This Rule Does
//!
//! Disallows reading the real clock or sleeping inside `test` blocks and in
//! helpers of `*_test.zig` files.
//!
//! ## Rule Details
//!
//! Tests that depend on the wall clock, monotonic clock, or real sleeps are
//! slow and sensitive to machine load. Use a fake clock instead.
//!
//! This rule checks calls inside:
//! - Any `test` block in any file.
//! - Any declaration in a file whose path ends with `_test.zig`.
//! - Any other function, when the call uses `std.testing.io`. Only tests have
//!   it, so the function is a test helper.
//!
//! Other code in ordinary files is not reported.
//!
//! It flags:
//! - `std.Io` clock reads and sleeps reached through `std`, directly or through
//!   local `const` aliases (`std.Io.sleep`, `Clock.now`, `Timestamp.now`, ...).
//! - `std.os.linux` and `std.c` clock reads and sleeps.
//! - Method calls recognised by name and an `io` operand:
//!   `io.sleep(duration, clock)`, `duration.sleep(io)`, `timeout.sleep(io)`,
//!   `clock.now(io)`, `.now(io, .awake)`, `start.untilNow(io)` and
//!   `deadline.durationFromNow(io)`.
//!   An `io` operand is
//!   `io`, `*_io`, `*.io` or `*.io()`.
//! - Calls to the project functions named in `clock_helpers` that are given an
//!   `io` operand and no fake.
//!
//! ### Fake clocks and limitations
//! zlint has no type checker, so a fake is recognised only by name: a call is
//! skipped when its method receiver or I/O operand mentions `fake`, `mock` or
//! `stub`, including through a local alias. Limitations:
//! - A fake `std.Io` under another name (reported as real).
//! - Method calls can be missed with unconventional I/O names.
//! - Ambiguous waits (`deadline.wait(io)`, `Event.waitTimeout`) are ignored.
//! - The rule does not follow calls into product code, so a wrapper around the
//!   clock is reported only when `clock_helpers` names it.
//!
//! Off by default; enabled by `zlint.json`.

const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;
const zlint = @import("zlint");

const Ast = zlint.Semantic.Ast;
const Node = Ast.Node;
const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const LinterContext = zlint.linter.lint_context;
const ast_utils = zlint.linter.ast_utils;

const NoRealClockInTests = @This();

allow_paths: []const []const u8 = &[_][]const u8{},
/// Project functions that read the clock or sleep through an `io` argument:
/// a function name (`nowMs`), or one with its owners (`history.nowMs`).
clock_helpers: []const []const u8 = &[_][]const u8{},

pub const meta: Rule.Meta = .{
    .name = "no-real-clock-in-tests",
    .category = .restriction,
    .default = .off,
};

const Kind = enum { read, sleep, helper };

const Operation = struct {
    kind: Kind,
    io_arg: ?usize = null,
};

// Only the I/O operand can replace the clock. A duration from a fake
// clock passed to std.testing.io.sleep still causes a real sleep.
const std_map = std.StaticStringMap(Operation).initComptime(.{
    .{ "Io.sleep", Operation{ .kind = .sleep, .io_arg = 0 } },
    .{ "Io.Clock.now", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Clock.real.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.awake.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.boot.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.cpu_process.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.cpu_thread.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.Timestamp.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.Timestamp.fromNow", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Clock.Timestamp.untilNow", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Clock.Timestamp.durationFromNow", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Clock.Timestamp.wait", Operation{ .kind = .sleep, .io_arg = 1 } },
    .{ "Io.Clock.Timestamp.toClock", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Clock.Duration.sleep", Operation{ .kind = .sleep, .io_arg = 1 } },
    .{ "Io.Timestamp.now", Operation{ .kind = .read, .io_arg = 0 } },
    .{ "Io.Timestamp.untilNow", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Timeout.sleep", Operation{ .kind = .sleep, .io_arg = 1 } },
    .{ "Io.Timeout.toTimestamp", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Timeout.toDeadline", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "Io.Timeout.toDurationFromNow", Operation{ .kind = .read, .io_arg = 1 } },
    .{ "testing.io.sleep", Operation{ .kind = .sleep } },
    .{ "testing.io.vtable.now", Operation{ .kind = .read } },
    .{ "testing.io.vtable.sleep", Operation{ .kind = .sleep } },
    .{ "os.linux.clock_gettime", Operation{ .kind = .read } },
    .{ "os.linux.clock_nanosleep", Operation{ .kind = .sleep } },
    .{ "os.linux.gettimeofday", Operation{ .kind = .read } },
    .{ "os.linux.nanosleep", Operation{ .kind = .sleep } },
    .{ "c.clock_gettime", Operation{ .kind = .read } },
    .{ "c.gettimeofday", Operation{ .kind = .read } },
    .{ "c.nanosleep", Operation{ .kind = .sleep } },
    .{ "posix.system.clock_gettime", Operation{ .kind = .read } },
    .{ "posix.system.clock_nanosleep", Operation{ .kind = .sleep } },
    .{ "posix.system.gettimeofday", Operation{ .kind = .read } },
    .{ "posix.system.nanosleep", Operation{ .kind = .sleep } },
    .{ "c.clock_nanosleep", Operation{ .kind = .sleep } },
});

/// True when `pathname` names the file `allowed`: both are equal, or `allowed`
/// is a trailing run of whole path components. A leading `./` is ignored on
/// both sides, so `ok.zig` matches `src/ok.zig` but not `src/notok.zig`.
fn pathMatches(pathname: []const u8, allowed: []const u8) bool {
    const path = trimDotSlash(pathname);
    const want = trimDotSlash(allowed);
    if (want.len == 0) return false;
    if (mem.eql(u8, path, want)) return true;
    if (path.len <= want.len) return false;
    if (!mem.endsWith(u8, path, want)) return false;
    return path[path.len - want.len - 1] == '/';
}

fn trimDotSlash(path: []const u8) []const u8 {
    var rest = path;
    while (mem.startsWith(u8, rest, "./")) rest = rest["./".len..];
    return rest;
}

fn realSourcePath(ctx: *LinterContext) ?[:0]u8 {
    const pathname = ctx.source.pathname orelse return null;
    if (pathname.len == 0) return null;
    return std.Io.Dir.cwd().realPathFileAlloc(ctx.io, pathname, ctx.gpa) catch null;
}

fn pathAllowed(self: *const NoRealClockInTests, ctx: *LinterContext) bool {
    if (self.allow_paths.len == 0) return false;
    const pathname = ctx.source.pathname orelse "";
    for (self.allow_paths) |allowed| {
        if (pathMatches(pathname, allowed)) return true;
    }
    const real = realSourcePath(ctx) orelse return false;
    defer ctx.gpa.free(real);
    for (self.allow_paths) |allowed| {
        if (pathMatches(real, allowed)) return true;
    }
    return false;
}

fn isTestFile(ctx: *LinterContext) bool {
    const pathname = ctx.source.pathname orelse return false;
    return mem.endsWith(u8, pathname, "_test.zig");
}

pub fn runOnNode(self: *const NoRealClockInTests, wrapper: NodeWrapper, ctx: *LinterContext) void {
    switch (wrapper.node.tag) {
        .call, .call_comma, .call_one, .call_one_comma => {},
        else => return,
    }

    const ast = ctx.ast();
    var buf: [1]Node.Index = undefined;
    const call = ast.fullCall(&buf, wrapper.idx) orelse return;
    const callee = call.ast.fn_expr;

    const kind = self.classify(ctx, callee, call.ast.params) orelse return;
    if (!isTestFile(ctx) and !ast_utils.isInTest(ctx, wrapper.idx) and
        !usesTestingIo(ctx, callee, call.ast.params)) return;
    if (self.pathAllowed(ctx)) return;

    const callee_span = ctx.semantic.nodeSpan(callee);
    const callee_text = ctx.source.text()[callee_span.start..callee_span.end];
    switch (kind) {
        .read => ctx.report(ctx.diagnosticf(
            "`{s}` reads the real clock in tests; use a fake clock",
            .{callee_text},
            .{ctx.spanN(callee)},
        )),
        .sleep => ctx.report(ctx.diagnosticf(
            "`{s}` sleeps on the real clock in tests; use a fake clock",
            .{callee_text},
            .{ctx.spanN(callee)},
        )),
        .helper => ctx.report(ctx.diagnosticf(
            "`{s}` uses the real clock in tests; use a fake clock",
            .{callee_text},
            .{ctx.spanN(callee)},
        )),
    }
}

/// True when the call goes through `std.testing.io` or is given it.
fn usesTestingIo(ctx: *LinterContext, callee: Node.Index, params: []const Node.Index) bool {
    var buf: [128]u8 = undefined;
    if (stdPath(ctx, callee, &buf)) |path| {
        if (mem.startsWith(u8, path, "testing.io.")) return true;
    }
    for (params) |param| {
        const path = stdPath(ctx, param, &buf) orelse continue;
        if (mem.eql(u8, path, "testing.io")) return true;
    }
    return false;
}

fn classify(self: *const NoRealClockInTests, ctx: *LinterContext, callee: Node.Index, params: []const Node.Index) ?Kind {
    var buf: [128]u8 = undefined;
    if (stdPath(ctx, callee, &buf)) |path| {
        const op = std_map.get(path) orelse return null;
        if (op.io_arg) |i| {
            if (i < params.len and looksFake(ctx, params[i])) return null;
        }
        return op.kind;
    }
    for (self.clock_helpers) |helper| {
        if (namesHelper(ctx, callee, helper)) return if (usesRealIo(ctx, callee, params)) .helper else null;
    }
    return classifyMethod(ctx, callee, params);
}

/// True when `callee` ends in the dotted path `helper`, directly or through
/// local `const` aliases.
fn namesHelper(ctx: *LinterContext, callee: Node.Index, helper: []const u8) bool {
    const ast = ctx.ast();
    var parts = mem.splitBackwardsScalar(u8, helper, '.');
    var part = parts.first();
    var curr = callee;
    // Bound cyclic aliases.
    for (0..16) |_| {
        switch (ast.nodeTag(curr)) {
            .field_access => {
                const base, const field_tok = ast.nodeData(curr).node_and_token;
                if (!mem.eql(u8, ctx.semantic.tokenSlice(field_tok), part)) return false;
                part = parts.next() orelse return true;
                curr = base;
            },
            .identifier => {
                const is_match = mem.eql(u8, ctx.semantic.tokenSlice(ast.nodeMainToken(curr)), part);
                if (is_match and parts.index == null) return true;
                curr = ast_utils.resolveConstAlias(ctx, curr) orelse return false;
            },
            else => return false,
        }
    }
    return false;
}

/// True when a helper call passes an `io` and nothing in it is a test double.
fn usesRealIo(ctx: *LinterContext, callee: Node.Index, params: []const Node.Index) bool {
    if (looksFake(ctx, callee)) return false;
    var has_io = false;
    for (params) |param| {
        if (carriesFake(ctx, param, 0)) return false;
        if (isIoValue(ctx, param)) has_io = true;
    }
    return has_io;
}

/// `looksFake`, also through `&`, and through the fields of a struct literal
/// such as `.{ .clock = &fake }`.
fn carriesFake(ctx: *LinterContext, node: Node.Index, depth: usize) bool {
    if (depth == 8) return false;
    if (looksFake(ctx, node)) return true;
    const ast = ctx.ast();
    if (ast.nodeTag(node) == .address_of) return carriesFake(ctx, ast.nodeData(node).node, depth + 1);
    var buf: [2]Node.Index = undefined;
    if (ast.fullStructInit(&buf, node)) |init| {
        for (init.ast.fields) |field| {
            if (carriesFake(ctx, field, depth + 1)) return true;
        }
        return false;
    }
    const alias = ast_utils.resolveConstAlias(ctx, node) orelse return false;
    return carriesFake(ctx, alias, depth + 1);
}

/// Methods on a clock value, whose type cannot be seen: recognised by the method
/// name, the argument count and an `io` operand.
fn classifyMethod(ctx: *LinterContext, callee: Node.Index, params: []const Node.Index) ?Kind {
    const ast = ctx.ast();
    // Zig can infer the result type of a timestamp constructor.
    if (ast.nodeTag(callee) == .enum_literal and params.len == 2) {
        const name = ctx.semantic.tokenSlice(ast.nodeMainToken(callee));
        if (!mem.eql(u8, name, "now") and !mem.eql(u8, name, "fromNow")) return null;
        if (!isIoValue(ctx, params[0]) or looksFake(ctx, params[0])) return null;
        const call = ctx.links().getParent(callee) orelse return null;
        if (ctx.links().getParent(call)) |parent| {
            if (ast.fullVarDecl(parent)) |decl| {
                if (decl.ast.type_node.unwrap()) |ty| {
                    if (looksFakeName(ast.getNodeSource(ty))) return null;
                }
            }
        }
        return .read;
    }
    if (ast.nodeTag(callee) != .field_access) return null;
    const receiver, const field_tok = ast.nodeData(callee).node_and_token;
    const name = ctx.semantic.tokenSlice(field_tok);
    if (mem.eql(u8, name, "sleep")) {
        if (params.len == 2 and isIoValue(ctx, receiver) and !looksFake(ctx, receiver)) return .sleep;
        if (params.len == 1 and isIoValue(ctx, params[0]) and
            !looksFake(ctx, receiver) and !looksFake(ctx, params[0])) return .sleep;
        return null;
    }
    const read = switch (params.len) {
        1 => mem.eql(u8, name, "now") or mem.eql(u8, name, "untilNow") or
            mem.eql(u8, name, "durationFromNow") or mem.eql(u8, name, "toDurationFromNow") or
            mem.eql(u8, name, "toDeadline") or mem.eql(u8, name, "toTimestamp"),
        2 => mem.eql(u8, name, "untilNow") or mem.eql(u8, name, "toClock"),
        else => false,
    };
    if (read and isIoValue(ctx, params[0]) and !looksFake(ctx, receiver) and !looksFake(ctx, params[0])) return .read;
    return null;
}

/// Resolves a field-access/identifier expression through local `const` aliases
/// to a path relative to `std` (e.g. `Io.Clock.now`). Returns null when the
/// chain is not rooted at `std`.
fn stdPath(ctx: *LinterContext, node: Node.Index, buf: []u8) ?[]const u8 {
    const ast = ctx.ast();
    var start = buf.len;
    var curr = node;
    // Prepend fields as we walk towards the import. Bound cyclic aliases.
    for (0..16) |_| {
        switch (ast.nodeTag(curr)) {
            .field_access => {
                const base, const field_tok = ast.nodeData(curr).node_and_token;
                const field = ctx.semantic.tokenSlice(field_tok);
                if (start <= field.len) return null;
                if (start != buf.len) {
                    start -= 1;
                    buf[start] = '.';
                }
                start -= field.len;
                @memcpy(buf[start..][0..field.len], field);
                curr = base;
            },
            .grouped_expression => curr = ast.nodeData(curr).node_and_token[0],
            .identifier => curr = ast_utils.resolveConstAlias(ctx, curr) orelse return null,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (!isStdImport(ctx, curr)) return null;
                return buf[start..];
            },
            else => return null,
        }
    }

    return null;
}

fn isStdImport(ctx: *LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    if (!mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), "@import")) return false;
    var buf: [2]Node.Index = undefined;
    const args = ast.builtinCallParams(&buf, node) orelse return false;
    if (args.len != 1 or ast.nodeTag(args[0]) != .string_literal) return false;
    return mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(args[0])), "\"std\"");
}

fn isIoName(name: []const u8) bool {
    return mem.eql(u8, name, "io") or mem.endsWith(u8, name, "_io");
}

/// True for `io`, `*_io`, `*.io` and `*.io()`.
fn isIoValue(ctx: *LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    var buf: [1]Node.Index = undefined;
    var curr = node;
    if (ast.fullCall(&buf, node)) |call| {
        if (call.ast.params.len != 0) return false;
        curr = call.ast.fn_expr;
    }
    return switch (ast.nodeTag(curr)) {
        .identifier => isIoName(ctx.semantic.tokenSlice(ast.nodeMainToken(curr))),
        .field_access => isIoName(ctx.semantic.tokenSlice(ast.nodeData(curr).node_and_token[1])),
        else => false,
    };
}

fn declaredType(ctx: *LinterContext, node: Node.Index) ?Node.Index {
    const scope = ctx.links().scopes.items[@backingInt(node)];
    const name = ctx.semantic.tokenSlice(ctx.ast().nodeMainToken(node));
    const id = ctx.semantic.resolveBinding(scope, name, .decls) orelse return null;
    const symbols = ctx.symbols().symbols;
    const decl = symbols.items(.decl)[id.int()];
    if (decl == .root) return null;
    // zlint records a parameter's type expression as its declaration.
    if (symbols.items(.flags)[id.int()].s_fn_param) return decl;
    const variable = ctx.ast().fullVarDecl(decl) orelse return null;
    return variable.ast.type_node.unwrap();
}

/// True when a name along the expression, or along the local `const` it was
/// bound from, marks a test double.
fn looksFake(ctx: *LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    var path_buf: [128]u8 = undefined;
    if (stdPath(ctx, node, &path_buf)) |path| return mem.eql(u8, path, "Io.failing");
    var buf: [1]Node.Index = undefined;
    var init_buf: [2]Node.Index = undefined;
    var curr = node;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        if (ast.fullCall(&buf, curr)) |call| {
            curr = call.ast.fn_expr;
            continue;
        }
        if (ast.fullStructInit(&init_buf, curr)) |init| {
            curr = init.ast.type_expr.unwrap() orelse return false;
            continue;
        }
        switch (ast.nodeTag(curr)) {
            .grouped_expression => curr = ast.nodeData(curr).node_and_token[0],
            .enum_literal => return mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(curr)), "failing"),
            .identifier => {
                if (looksFakeName(ctx.semantic.tokenSlice(ast.nodeMainToken(curr)))) return true;
                if (declaredType(ctx, curr)) |ty| {
                    if (looksFakeName(ast.getNodeSource(ty))) return true;
                }
                curr = ast_utils.resolveConstAlias(ctx, curr) orelse return false;
            },
            .field_access => {
                const base, const field_tok = ast.nodeData(curr).node_and_token;
                if (looksFakeName(ctx.semantic.tokenSlice(field_tok))) return true;
                curr = base;
            },
            else => return false,
        }
    }
    return false;
}

fn looksFakeName(name: []const u8) bool {
    var lower_buf: [64]u8 = undefined;
    if (name.len > lower_buf.len) return false;
    const lower = ascii.lowerString(lower_buf[0..name.len], name);
    return mem.find(u8, lower, "fake") != null or
        mem.find(u8, lower, "mock") != null or
        mem.find(u8, lower, "stub") != null;
}

pub fn rule(self: *NoRealClockInTests) Rule {
    return Rule.init(self);
}

const support = @import("tests/no_real_clock_in_tests_support.zig");

test NoRealClockInTests {
    const t = std.testing;
    var rule_impl = NoRealClockInTests{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        // Production code in an ordinary file is allowed.
        \\const std = @import("std");
        \\fn run(io: std.Io) !void {
        \\    _ = std.Io.Clock.now(.awake, io);
        \\    _ = std.Io.Timestamp.now(io, .real);
        \\    try io.sleep(.fromMilliseconds(10), .awake);
        \\    try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        \\}
        \\
        ,
        // Fake clock calls are allowed inside tests.
        \\const std = @import("std");
        \\const FakeClock = struct {
        \\    now_ns: i64 = 0,
        \\    fn now(self: *FakeClock) i64 { return self.now_ns; }
        \\    fn sleep(self: *FakeClock, ns: i64) void { self.now_ns += ns; }
        \\};
        \\test "fake clock" {
        \\    var clock = FakeClock{};
        \\    var fake = FakeClock{};
        \\    _ = clock.now();
        \\    clock.sleep(10);
        \\    fake.sleep(20);
        \\}
        \\
        ,
        // Fake io receiver is allowed inside tests.
        \\const std = @import("std");
        \\const FakeIo = struct {
        \\    fn sleep(_: FakeIo, _: std.Io.Duration, _: std.Io.Clock) !void {}
        \\};
        \\test "fake io" {
        \\    const fake_io = FakeIo{};
        \\    try fake_io.sleep(.fromMilliseconds(1), .awake);
        \\    const mock = struct { io: FakeIo = .{} }{};
        \\    try mock.io.sleep(.fromMilliseconds(1), .awake);
        \\}
        \\
        ,
        // A fake io handed to std.Io, directly or through an alias, is allowed.
        \\const std = @import("std");
        \\test "fake io operand" {
        \\    var fake = FakeIo{};
        \\    const io = fake.io();
        \\    _ = std.Io.Clock.now(.awake, io);
        \\    _ = std.Io.Timestamp.now(fake.io(), .real);
        \\    try io.sleep(.fromMilliseconds(1), .awake);
        \\}
        \\
        ,
        \\const std = @import("std");
        \\test "fake types and no-op io" {
        \\    var a = FakeClock{};
        \\    var b: FakeClock = .{};
        \\    var c: FakeClock = .init();
        \\    const io = a.io();
        \\    try io.sleep(.fromMilliseconds(1), .awake);
        \\    _ = b.now(std.testing.io);
        \\    _ = std.Io.Clock.now(.awake, c.io());
        \\    const other_io = std.Io.failing;
        \\    try other_io.sleep(.fromMilliseconds(1), .awake);
        \\    _ = std.Io.Timestamp.now(.failing, .real);
        \\    const time: FakeTimestamp = .now(std.testing.io, .awake);
        \\    _ = time;
        \\}
        ,
        // Another module that mirrors std names is not std.
        \\const vclock = @import("vclock.zig");
        \\test "other module" {
        \\    _ = vclock.Io.Clock.now(.awake, {});
        \\}
        \\
        ,
        // Same method names without an io operand are allowed.
        \\test "no io operand" {
        \\    var clock: Clock = .{};
        \\    _ = clock.untilNow(5);
        \\    _ = clock.durationFromNow(5);
        \\    clock.sleep(5);
        \\}
        \\
        ,
        // Non-clock std.Io calls are allowed.
        \\const std = @import("std");
        \\test "other io" {
        \\    const dur = std.Io.Duration.fromMilliseconds(10);
        \\    _ = dur;
        \\}
        \\
        ,
    };

    for (pass) |source| {
        try support.expectPass(t.allocator, rule_value, source);
    }

    const fail = &[_]struct {
        source: [:0]const u8,
        count: usize,
    }{
        .{
            .source =
            \\const std = @import("std");
            \\test "clock value and real io with mock input" {
            \\    const clock: std.Io.Clock = .awake;
            \\    _ = clock.now(std.testing.io);
            \\    const ts: std.Io.Timestamp = .now(std.testing.io, .real);
            \\    const end: std.Io.Clock.Timestamp = .fromNow(std.testing.io, duration);
            \\    _ = ts;
            \\    _ = end;
            \\    try std.Io.sleep(std.testing.io, mock_delay, .awake);
            \\    try std.testing.io.sleep(mock_delay, .awake);
            \\    _ = std.posix.system.clock_gettime(.MONOTONIC, &buffer);
            \\}
            ,
            .count = 6,
        },
        .{
            // Direct std.Io.sleep in test.
            .source =
            \\const std = @import("std");
            \\test "sleep" {
            \\    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Method form io.sleep, testing.io.sleep, and task_io.sleep in test.
            .source =
            \\const std = @import("std");
            \\const testing = std.testing;
            \\test "method sleep" {
            \\    const io = testing.io;
            \\    const task_io = testing.io;
            \\    try io.sleep(.fromMilliseconds(1), .awake);
            \\    try testing.io.sleep(.fromMilliseconds(1), .awake);
            \\    try task_io.sleep(.fromMilliseconds(1), .awake);
            \\}
            \\
            ,
            .count = 3,
        },
        .{
            // Clock.now through local alias and enum-tag method form.
            .source =
            \\const std = @import("std");
            \\const Clock = std.Io.Clock;
            \\test "clock now" {
            \\    _ = Clock.now(.awake, std.testing.io);
            \\    _ = Clock.real.now(std.testing.io);
            \\    _ = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            \\    _ = std.Io.Timestamp.now(std.testing.io, .real);
            \\}
            \\
            ,
            .count = 4,
        },
        .{
            // Clock.Duration.sleep, Clock.Timestamp.wait, Timeout.sleep.
            .source =
            \\const std = @import("std");
            \\const Clock = std.Io.Clock;
            \\test "duration and timeout sleep" {
            \\    const d: Clock.Duration = .{ .raw = .fromMilliseconds(1), .clock = .awake };
            \\    try Clock.Duration.sleep(d, std.testing.io);
            \\    try std.Io.Timeout.sleep(.{ .duration = d }, std.testing.io);
            \\    const ts = Clock.Timestamp{ .raw = .zero, .clock = .awake };
            \\    try Clock.Timestamp.wait(ts, std.testing.io);
            \\}
            \\
            ,
            .count = 3,
        },
        .{
            // Low-level OS clock calls through aliases.
            .source =
            \\const std = @import("std");
            \\const linux = std.os.linux;
            \\const c = std.c;
            \\test "os clock" {
            \\    var ts: linux.timespec = undefined;
            \\    _ = linux.clock_gettime(.MONOTONIC, &ts);
            \\    _ = c.nanosleep(&ts, null);
            \\}
            \\
            ,
            .count = 2,
        },
        .{
            // Direct alias to a function.
            .source =
            \\const std = @import("std");
            \\const sleep = std.Io.sleep;
            \\const now = std.Io.Clock.now;
            \\test "fn alias" {
            \\    _ = now(.real, std.testing.io);
            \\    try sleep(std.testing.io, .fromMilliseconds(1), .awake);
            \\}
            \\
            ,
            .count = 2,
        },
    };

    // Methods on clock values.
    try support.expectFailCount(t.allocator, rule_value,
        \\const std = @import("std");
        \\test "clock methods" {
        \\    var threaded = std.Io.Threaded.init_single_threaded;
        \\    const io = std.testing.io;
        \\    _ = started.untilNow(io);
        \\    _ = first.untilNow(std.testing.io, .awake);
        \\    _ = deadline.durationFromNow(self.io);
        \\    _ = timeout.toDurationFromNow(threaded.io());
        \\    try delay.sleep(io);
        \\    try self.pool._io.sleep(.fromMilliseconds(1), .awake);
        \\}
        \\
    , 6);

    for (fail) |case| {
        try support.expectFailCount(t.allocator, rule_value, case.source, case.count);
    }

    // Helpers in *_test.zig files are checked even outside test blocks.
    try support.expectFailCountAt(
        t.allocator,
        rule_value,
        \\const std = @import("std");
        \\fn waitBriefly(io: std.Io) !void {
        \\    try io.sleep(.fromMilliseconds(1), .awake);
        \\}
        \\fn stamp(io: std.Io) std.Io.Timestamp {
        \\    return std.Io.Timestamp.now(io, .real);
        \\}
        \\fn read(clock: std.Io.Clock, io: std.Io) void {
        \\    _ = clock.now(io);
        \\}
        \\
    ,
        3,
        "src/helper_test.zig",
    );
    try support.expectPassAt(t.allocator, rule_value,
        \\const std = @import("std");
        \\fn advance(clock: *FakeClock, io: std.Io) void {
        \\    clock.sleep(io);
        \\    _ = clock.now(io);
        \\}
    , "src/helper_test.zig");
}

test "NoRealClockInTests treats a function that uses std.testing.io as test code" {
    const t = std.testing;
    const helpers = [_][]const u8{"nowMs"};
    var rule_impl = NoRealClockInTests{ .clock_helpers = &helpers };
    try support.expectFailCount(t.allocator, rule_impl.rule(),
        \\const std = @import("std");
        \\const testing = std.testing;
        \\const Fixture = struct {
        \\    fn status(self: *Fixture) !void {
        \\        _ = history.nowMs(testing.io);
        \\        try testing.io.sleep(.fromMilliseconds(1), .awake);
        \\        const io = testing.io;
        \\        _ = std.Io.Clock.now(.awake, io);
        \\        // Nothing here shows that this one is test code.
        \\        _ = history.nowMs(self.io);
        \\    }
        \\};
        \\
    , 3);
}

test "NoRealClockInTests allow_paths matches whole path components" {
    const t = std.testing;
    const source =
        \\const std = @import("std");
        \\test "clock" {
        \\    _ = std.Io.Clock.now(.awake, std.testing.io);
        \\}
        \\
    ;

    const allow = [_][]const u8{"ok.zig"};
    var rule_impl = NoRealClockInTests{ .allow_paths = &allow };
    const allowed = [_][]const u8{ "ok.zig", "./ok.zig", "src/ok.zig", "./src/ok.zig", "/abs/repo/src/ok.zig" };
    for (allowed) |path| {
        try support.expectPassAt(t.allocator, rule_impl.rule(), source, path);
    }

    const denied = [_][]const u8{ "notok.zig", "src/notok.zig", "src/ok.zig.bak", "" };
    for (denied) |path| {
        try support.expectFailCountAt(t.allocator, rule_impl.rule(), source, 1, path);
    }
}

test "NoRealClockInTests clock_helpers reports the named functions given a real io" {
    const t = std.testing;
    const helpers = [_][]const u8{ "nowMs", "clock.awakeNs", "" };
    var rule_impl = NoRealClockInTests{ .clock_helpers = &helpers };

    const source =
        \\const std = @import("std");
        \\const history = @import("history.zig");
        \\const runtime = @import("runtime.zig");
        \\const stamp = history.nowMs;
        \\const awakeNs = runtime.clock.awakeNs;
        \\test "helpers" {
        \\    _ = history.nowMs(std.testing.io);
        \\    _ = @import("history.zig").nowMs(self.io);
        \\    _ = stamp(std.testing.io);
        \\    _ = awakeNs(std.testing.io, null);
        \\    _ = runtime.clock.awakeNs(std.testing.io, .{ .clock = null });
        \\}
        \\
    ;
    try support.expectFailCount(t.allocator, rule_impl.rule(), source, 5);
    // The helpers are project names, so none is known by default.
    var plain = NoRealClockInTests{};
    try support.expectPass(t.allocator, plain.rule(), source);

    const pass = [_][:0]const u8{
        // Production code may use the helper.
        \\const history = @import("history.zig");
        \\fn run(io: std.Io) void {
        \\    _ = history.nowMs(io);
        \\}
        \\
        ,
        // A fake anywhere in the call replaces the real clock.
        \\const std = @import("std");
        \\const runtime = @import("runtime.zig");
        \\test "fakes" {
        \\    var fake: FakeClock = .{};
        \\    var time: FakeClock = .{};
        \\    const env: Env = .{ .clock = &time };
        \\    _ = runtime.clock.awakeNs(std.testing.io, &time);
        \\    _ = runtime.clock.awakeNs(std.testing.io, .{ .clock = &fake });
        \\    _ = runtime.clock.awakeNs(std.testing.io, env);
        \\    _ = fake.nowMs(std.testing.io);
        \\    _ = history.nowMs(fake.io());
        \\}
        \\
        ,
        // No `io` operand, another owner, or only part of the name.
        \\const std = @import("std");
        \\test "other calls" {
        \\    _ = clock.nowMs();
        \\    _ = recorder.awakeNs(std.testing.io);
        \\    _ = history.notNowMs(std.testing.io);
        \\    _ = history.nowMs.other(std.testing.io);
        \\}
        \\
        ,
    };
    for (pass) |text| try support.expectPass(t.allocator, rule_impl.rule(), text);

    const allow = [_][]const u8{"ok.zig"};
    rule_impl.allow_paths = &allow;
    try support.expectPassAt(t.allocator, rule_impl.rule(), source, "src/ok.zig");
}
