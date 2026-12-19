//! The check sets `ci-run vm` hands to the guest, as data.
//!
//! These mirror orchengine's `.github/workflows/ci.yml`, folded into one VM
//! session: the build runs once and later checks reuse `zig-out`. Commands run
//! in the guest through `bash -c` from the check's `cwd` inside the source tree.
//!
//! Two differences from ci.yml are deliberate. There is no release build
//! (`zig build -Doptimize=ReleaseSafe` and `orche check --release`): release
//! builds run nightly and before a release, not on every merge, so a per-merge
//! VM run does not repeat them. And there is no dependency preview
//! (`zigdepends-preview`), which only comments on pull requests and gates
//! nothing. A green run here is therefore not a green ci.yml run.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Tier = enum {
    push,
    premerge,

    pub fn parse(text: []const u8) ?Tier {
        return std.meta.stringToEnum(Tier, text);
    }
};

pub const Check = struct {
    name: []const u8,
    command: []const u8,
    timeout_seconds: u32,
    cwd: []const u8 = ".",
    /// The check reads git metadata (`git status`, `git ls-files`), so the
    /// source tree must carry a repository.
    needs_git: bool = false,
};

const editor_build = "zig build -Dcpu=baseline -Deditor-assets=disk editor runtime workflow_module system_tests " ++
    "-Dmodule-root=customworkflows/workflows.zig bench-check --summary all";

const generation = "./zig-out/bin/orchengine-editor check-generation " ++
    "--workflows customworkflows/definitions --committed customworkflows";

// The legs run side by side, as in the CI job. Each runs whatever the others do,
// its output is printed in one piece, and the check fails if any leg did.
const system_tests =
    "editor=$PWD/zig-out/bin/orchengine-editor; " ++
    "runner=$PWD/zig-out/bin/orchengine-run; " ++
    "harness=$PWD/zig-out/bin/orchengine-system-tests; " ++
    "module=$PWD/zig-out/workflow-module/bin/libworkflows.so; " ++
    "logs=$(mktemp -d) || exit 1; pids=(); names=(); rc=0; " ++
    "leg() { local name=$1; shift; \"$@\" >\"$logs/$name\" 2>&1 & pids+=($!); names+=(\"$name\"); }; " ++
    "leg generation " ++ generation ++ "; " ++
    "leg editor-smoke \"$harness\" editor-smoke \"$editor\" \"$runner\"; " ++
    "leg cli-payload \"$harness\" cli-payload \"$editor\" \"$runner\" \"$module\"; " ++
    "leg supervisor-acceptance \"$harness\" supervisor-acceptance \"$editor\" \"$runner\" \"$module\"; " ++
    "for i in \"${!pids[@]}\"; do " ++
    "wait \"${pids[$i]}\" || { rc=1; echo \"${names[$i]} failed:\"; }; cat \"$logs/${names[$i]}\"; done; " ++
    "rm -rf \"$logs\"; exit $rc";

/// Starts a throwaway server as the unprivileged user, runs the Postgres leg of
/// the suite against it on loopback, and always stops and deletes the server.
fn postgresCommand(comptime version: []const u8, comptime port: []const u8) []const u8 {
    return "set -eu; " ++
        "bin=/usr/lib/postgresql/" ++ version ++ "/bin; " ++
        "dir=$(mktemp -d); " ++
        "trap '\"$bin/pg_ctl\" -D \"$dir/data\" -m immediate stop >/dev/null 2>&1 || true; rm -rf \"$dir\"' EXIT; " ++
        "\"$bin/initdb\" -D \"$dir/data\" -U orche --auth=trust -E UTF8 >/dev/null; " ++
        "\"$bin/pg_ctl\" -D \"$dir/data\" -w -l \"$dir/server.log\" " ++
        "-o \"-c listen_addresses=127.0.0.1 -c port=" ++ port ++ " -c unix_socket_directories=$dir " ++
        "-c fsync=off -c synchronous_commit=off -c full_page_writes=off\" start >/dev/null; " ++
        "\"$bin/psql\" -h \"$dir\" -p " ++ port ++ " -U orche -d postgres -v ON_ERROR_STOP=1 " ++
        "-c 'CREATE DATABASE orche_test' >/dev/null; " ++
        "export ORCH_TEST_DATABASE_URL=postgresql://orche:orche@127.0.0.1:" ++ port ++ "/orche_test; " ++
        "zig build test -Dpostgres-tests --test-timeout 60s";
}

// Commits before the Bun migration have no `frontend/bun.lock` and use npm.
const javascript_command =
    "if [ -f bun.lock ]; then bun run check:js && bun run typecheck:js && bun run test:js; " ++
    "else npm run check:js && npm run typecheck:js && npm run test:js; fi";

const ui_command =
    "(cd .. && zig build ui) && export ORCHENGINE_EDITOR_ASSETS_DIR=frontend/static && " ++
    "if [ -f bun.lock ]; then bun --bun playwright test --config ui_test/playwright.config.mjs; " ++
    "else npx playwright test --config ui_test/playwright.config.mjs; fi";

pub const push = [_]Check{
    .{ .name = "orche-check", .command = "orche check --release .", .timeout_seconds = 900 },
    .{
        .name = "ci-tooling-tests",
        .command = "node --test .opencode/ci/*.test.mjs .opencode/hooks/*.test.mjs && " ++
            "bash .github/scripts/ci-tooling.test.sh && bash deploy/orchengine-service.test.sh",
        .timeout_seconds = 600,
    },
    .{ .name = "docs-check", .command = "node .opencode/ci/docs-check.mjs .", .timeout_seconds = 300 },
    .{ .name = "debug-build", .command = editor_build, .timeout_seconds = 1800 },
    .{ .name = "generation-check", .command = generation, .timeout_seconds = 300, .needs_git = true },
    .{ .name = "zig-test", .command = "zig build test -Dtest-shards=8 --test-timeout 60s", .timeout_seconds = 1500 },
    // Without -fincremental: this is a one-shot VM, so incremental state never pays off.
    .{ .name = "simulator", .command = "zig build simulator", .timeout_seconds = 900 },
    .{
        .name = "javascript",
        .command = javascript_command,
        .cwd = "frontend",
        .timeout_seconds = 900,
    },
    .{
        .name = "ui",
        .command = ui_command,
        .cwd = "frontend",
        .timeout_seconds = 900,
        .needs_git = true,
    },
};

pub const premerge_extra = [_]Check{
    .{ .name = "zig-tsan", .command = "zig build test -Dtsan=true -Dtest-shards=8 --test-timeout 60s", .timeout_seconds = 1500 },
    .{ .name = "system-tests", .command = system_tests, .timeout_seconds = 900, .needs_git = true },
    .{ .name = "postgres-16", .command = postgresCommand("16", "54016"), .timeout_seconds = 1500 },
    .{ .name = "postgres-19", .command = postgresCommand("19", "54019"), .timeout_seconds = 1500 },
};

pub const premerge = push ++ premerge_extra;

pub fn forTier(tier: Tier) []const Check {
    return switch (tier) {
        .push => &push,
        .premerge => &premerge,
    };
}

/// True when any selected check needs a git repository in the source tree.
pub fn anyNeedsGit(checks: []const Check) bool {
    for (checks) |c| if (c.needs_git) return true;
    return false;
}

/// Longest time any selected check may take, plus a fixed boot and shutdown
/// allowance, summed: the ceiling for the whole VM run.
pub fn totalTimeoutSeconds(checks: []const Check, overhead_seconds: u32) u64 {
    var total: u64 = overhead_seconds;
    for (checks) |c| total += c.timeout_seconds;
    return total;
}

test "check names are unique, path-safe and the premerge set extends push" {
    for (premerge, 0..) |a, i| {
        try std.testing.expect(a.name.len > 0 and a.name.len <= 64);
        for (a.name) |ch| {
            try std.testing.expect(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-');
        }
        for (premerge[i + 1 ..]) |b| try std.testing.expect(!mem.eql(u8, a.name, b.name));
        try std.testing.expect(a.timeout_seconds > 0);
        try std.testing.expect(a.command.len > 0);
    }
    try std.testing.expectEqual(push.len + premerge_extra.len, premerge.len);
    try std.testing.expectEqualStrings(push[0].name, premerge[0].name);
}

test "the build runs before the checks that consume zig-out" {
    const names = forTier(.premerge);
    var build_at: ?usize = null;
    var generation_at: ?usize = null;
    var system_at: ?usize = null;
    for (names, 0..) |c, i| {
        if (mem.eql(u8, c.name, "debug-build")) build_at = i;
        if (mem.eql(u8, c.name, "generation-check")) generation_at = i;
        if (mem.eql(u8, c.name, "system-tests")) system_at = i;
    }
    try std.testing.expect(build_at.? < generation_at.?);
    try std.testing.expect(build_at.? < system_at.?);
}

test "postgres commands name their version and a distinct port" {
    const p16 = premerge_extra[2].command;
    const p19 = premerge_extra[3].command;
    try std.testing.expect(mem.find(u8, p16, "/usr/lib/postgresql/16/bin") != null);
    try std.testing.expect(mem.find(u8, p19, "/usr/lib/postgresql/19/bin") != null);
    try std.testing.expect(mem.find(u8, p16, "54016") != null);
    try std.testing.expect(mem.find(u8, p19, "54019") != null);
}

fn findCheck(name: []const u8) Check {
    for (premerge) |c| if (mem.eql(u8, c.name, name)) return c;
    unreachable;
}

// Runs `command` in a scratch frontend directory whose `bun`, `npm`, `npx` and
// `zig` record how they were called, and returns that record.
fn runCommandWithFakeTools(arena: Allocator, command: []const u8, with_bun_lock: bool) ![]const u8 {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "frontend");
    for ([_][]const u8{ "bun", "npm", "npx", "zig" }) |tool| {
        const path = try arena.print("bin/{s}", .{tool});
        const script = try arena.print("#!/bin/sh\necho \"{s} $* assets=$ORCHENGINE_EDITOR_ASSETS_DIR\" >> \"$LOG\"\n", .{tool});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = script, .flags = .{ .permissions = .executable_file } });
    }
    if (with_bun_lock) try tmp.dir.writeFile(io, .{ .sub_path = "frontend/bun.lock", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", try arena.print("{s}/bin:/usr/bin:/bin", .{base}));
    try env.put("LOG", try arena.print("{s}/log", .{base}));
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "bash", "-c", command },
        .environ_map = &env,
        .cwd = .{ .path = try arena.print("{s}/frontend", .{base}) },
    });
    try std.testing.expect(result.term.success());
    return tmp.dir.readFileAlloc(io, "log", arena, .limited(4096));
}

test "javascript and ui use bun when the commit has bun.lock and npm otherwise" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const js = findCheck("javascript");
    try std.testing.expectEqualStrings("frontend", js.cwd);
    const js_bun = try runCommandWithFakeTools(a, js.command, true);
    try std.testing.expectEqualStrings("bun run check:js assets=\nbun run typecheck:js assets=\nbun run test:js assets=\n", js_bun);
    const js_npm = try runCommandWithFakeTools(a, js.command, false);
    try std.testing.expectEqualStrings("npm run check:js assets=\nnpm run typecheck:js assets=\nnpm run test:js assets=\n", js_npm);

    const ui = findCheck("ui");
    try std.testing.expectEqualStrings("frontend", ui.cwd);
    const ui_bun = try runCommandWithFakeTools(a, ui.command, true);
    try std.testing.expectEqualStrings("zig build ui assets=\nbun --bun playwright test --config ui_test/playwright.config.mjs assets=frontend/static\n", ui_bun);
    const ui_npm = try runCommandWithFakeTools(a, ui.command, false);
    try std.testing.expectEqualStrings("zig build ui assets=\nnpx playwright test --config ui_test/playwright.config.mjs assets=frontend/static\n", ui_npm);
}

const tools_ref_key = "ORCHENGINE_TOOLS_REF";

/// How many times `line` has the key as a YAML key: bare, quoted, or inside a
/// flow mapping. A comment line and a use such as `${{ env.KEY }}` have none.
fn keyOccurrences(line: []const u8) usize {
    if (mem.startsWith(u8, mem.trimStart(u8, line, " \t"), "#")) return 0;
    var count: usize = 0;
    var from: usize = 0;
    while (mem.find(u8, line[from..], tools_ref_key)) |rel| {
        const at = from + rel;
        from = at + tools_ref_key.len;
        if (at > 0 and (std.ascii.isAlphanumeric(line[at - 1]) or line[at - 1] == '_')) continue;
        var i = from;
        if (i < line.len and (line[i] == '"' or line[i] == '\'')) i += 1;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i < line.len and line[i] == ':') count += 1;
    }
    return count;
}

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

fn isBlankOrComment(line: []const u8) bool {
    const t = mem.trim(u8, line, " \t\r");
    return t.len == 0 or t[0] == '#';
}

/// The value of a plain scalar or a quoted one with matching quotes, without a
/// trailing comment; null for anything else.
fn scalarValue(text: []const u8) ?[]const u8 {
    const t = mem.trim(u8, text, " \t");
    if (t.len == 0) return null;
    if (t[0] == '"' or t[0] == '\'') {
        const close = mem.findScalarPos(u8, t, 1, t[0]) orelse return null;
        const rest = mem.trim(u8, t[close + 1 ..], " \t");
        if (rest.len != 0 and rest[0] != '#') return null;
        return t[1..close];
    }
    var end = t.len;
    for (t, 0..) |c, i| {
        if (c == '#' and i > 0 and (t[i - 1] == ' ' or t[i - 1] == '\t')) {
            end = i;
            break;
        }
    }
    return mem.trimEnd(u8, t[0..end], " \t");
}

/// The commit of orchengine-tools that a commit's CI builds `orche` from: the
/// value of `ORCHENGINE_TOOLS_REF` in its `.github/workflows/ci.yml`. Null
/// unless the key occurs exactly once in the file, as a plain key that is a
/// direct child of the top-level `env:` block, with a 40-digit hex value. Any
/// other occurrence (a block scalar, a job or step `env:`, a flow mapping, a
/// quoted key) could make CI use a different ref than the one found here. A
/// spelling that hides the name, such as a YAML escape, is not looked for.
pub fn pinnedToolsRef(workflow: []const u8) ?[]const u8 {
    var total: usize = 0;
    var counting = mem.splitScalar(u8, workflow, '\n');
    while (counting.next()) |raw| total += keyOccurrences(raw);
    if (total != 1) return null;

    const Frame = struct { indent: usize, line: []const u8 };
    var stack: [64]Frame = @splat(.{ .indent = 0, .line = "" });
    var depth: usize = 0;
    var lines = mem.splitScalar(u8, workflow, '\n');
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (isBlankOrComment(line)) continue;
        const indent = indentOf(line);
        if (mem.findScalar(u8, line[0..indent], '\t') != null) return null;
        while (depth > 0 and stack[depth - 1].indent >= indent) depth -= 1;
        if (keyOccurrences(line) == 1) {
            const rest = line[indent..];
            if (!mem.startsWith(u8, rest, tools_ref_key ++ ":")) return null;
            if (depth == 0) return null;
            const parent = stack[depth - 1];
            if (parent.indent != 0 or !isTopLevelEnv(parent.line)) return null;
            const value = scalarValue(rest[tools_ref_key.len + 1 ..]) orelse return null;
            if (value.len != 40) return null;
            for (value) |c| if (!std.ascii.isHex(c)) return null;
            return value;
        }
        if (depth == stack.len) return null;
        stack[depth] = .{ .indent = indent, .line = line };
        depth += 1;
    }
    return null;
}

fn isTopLevelEnv(line: []const u8) bool {
    if (!mem.startsWith(u8, line, "env:")) return false;
    const tail = mem.trim(u8, line["env:".len..], " \t");
    return tail.len == 0 or tail[0] == '#';
}

test "the pinned tools ref is read from ci.yml, and anything else is no ref" {
    const sha = "9e641d042982f060908512c30fd0f5e130588388";
    const ok = "env:\n  # comment\n  ORCHENGINE_TOOLS_REF: " ++ sha ++ "\n  OTHER: 1\n";
    try std.testing.expectEqualStrings(sha, pinnedToolsRef(ok).?);
    try std.testing.expectEqualStrings(sha, pinnedToolsRef("env:\n  ORCHENGINE_TOOLS_REF: \"" ++ sha ++ "\"  # pinned\n").?);
    try std.testing.expect(pinnedToolsRef("") == null);
    try std.testing.expect(pinnedToolsRef("env:\n  " ++ "ORCHENGINE_TOOLS_REF: main\n") == null);
    try std.testing.expect(pinnedToolsRef("env:\n  " ++ "ORCHENGINE_TOOLS_REF: " ++ sha[0..39] ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef("env:\n  " ++ "ORCHENGINE_TOOLS_REF: " ++ sha[0..39] ++ "g\n") == null);
    try std.testing.expect(pinnedToolsRef("# ORCHENGINE_TOOLS_REF: " ++ sha ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef("ref: ${{ env.ORCHENGINE_TOOLS_REF }}\n") == null);
}

test "a workflow that could pin the tools ref twice, or elsewhere, has no ref" {
    const sha = "9e641d042982f060908512c30fd0f5e130588388";
    const other = "0123456789abcdef0123456789abcdef01234567";
    const top = "env:\n  ORCHENGINE_TOOLS_REF: " ++ sha ++ "\n";
    try std.testing.expectEqualStrings(sha, pinnedToolsRef(top).?);
    // CRLF line ends.
    try std.testing.expectEqualStrings(sha, pinnedToolsRef("name: x\r\nenv:\r\n  ORCHENGINE_TOOLS_REF: " ++ sha ++ "\r\n").?);
    // A second key, whatever its place or form.
    try std.testing.expect(pinnedToolsRef(top ++ "jobs:\n  a:\n    env:\n      ORCHENGINE_TOOLS_REF: " ++ other ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef("jobs:\n  a:\n    env:\n      ORCHENGINE_TOOLS_REF: " ++ other ++ "\n" ++ top) == null);
    try std.testing.expect(pinnedToolsRef(top ++ "    run: |\n      ORCHENGINE_TOOLS_REF: " ++ other ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef(top ++ "x:\n  env: { ORCHENGINE_TOOLS_REF: " ++ other ++ " }\n") == null);
    try std.testing.expect(pinnedToolsRef(top ++ "x:\n  \"ORCHENGINE_TOOLS_REF\" : " ++ other ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef(top ++ "x:\n  'ORCHENGINE_TOOLS_REF': " ++ other ++ "\n") == null);
    // The only occurrence must be a plain key directly under the top-level env.
    try std.testing.expect(pinnedToolsRef("jobs:\n  a:\n    env:\n      ORCHENGINE_TOOLS_REF: " ++ sha ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef("env: { ORCHENGINE_TOOLS_REF: " ++ sha ++ " }\n") == null);
    try std.testing.expect(pinnedToolsRef("env:\n  \"ORCHENGINE_TOOLS_REF\": " ++ sha ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef("env:\n  A:\n    ORCHENGINE_TOOLS_REF: " ++ sha ++ "\n") == null);
    try std.testing.expect(pinnedToolsRef("ORCHENGINE_TOOLS_REF: " ++ sha ++ "\n") == null);
    // Quotes must match; comments and uses of the variable are no occurrences.
    try std.testing.expect(pinnedToolsRef("env:\n  ORCHENGINE_TOOLS_REF: \"" ++ sha ++ "'\n") == null);
    try std.testing.expect(pinnedToolsRef("env:\n  ORCHENGINE_TOOLS_REF: '\"" ++ sha ++ "\n") == null);
    try std.testing.expectEqualStrings(sha, pinnedToolsRef("# ORCHENGINE_TOOLS_REF: " ++ other ++ "\nenv:\n  ORCHENGINE_TOOLS_REF: '" ++ sha ++ "' # c\nx: ${{ env.ORCHENGINE_TOOLS_REF }}\ny: \"${ORCHENGINE_TOOLS_REF}-z\"\n").?);
}

test "every system test leg runs, and one that fails fails the check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "zig-out/bin");
    const stub = "#!/bin/sh\necho \"ran $1\"\n[ \"$1\" != \"$FAILING_LEG\" ]\n";
    for ([_][]const u8{ "orchengine-editor", "orchengine-system-tests" }) |name| {
        try tmp.dir.writeFile(io, .{
            .sub_path = try a.print("zig-out/bin/{s}", .{name}),
            .data = stub,
            .flags = .{ .permissions = .executable_file },
        });
    }
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const legs = [_][]const u8{ "check-generation", "editor-smoke", "cli-payload", "supervisor-acceptance" };
    for ([_][]const u8{"none"} ++ legs) |failing| {
        try env.put("FAILING_LEG", failing);
        const r = try std.process.run(a, io, .{
            .argv = &.{ "bash", "-c", system_tests },
            .cwd = .{ .dir = tmp.dir },
            .environ_map = &env,
        });
        const want: u8 = if (mem.eql(u8, failing, "none")) 0 else 1;
        try std.testing.expectEqual(want, r.term.exited);
        for (legs) |leg| try std.testing.expect(mem.find(u8, r.stdout, try a.print("ran {s}\n", .{leg})) != null);
    }
}
