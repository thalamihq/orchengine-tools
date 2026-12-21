//! Classifies a shell command into an activity and a stable tool key, such as
//! `go test ./...` -> verification / `shell:test`. The rules are ordered; the
//! first whose needle occurs in the lower-cased command wins.
const std = @import("std");
const mem = std.mem;
const review_types = @import("review_types.zig");

pub const ToolClass = struct {
    category: review_types.ActivityKey,
    /// Stable key such as `shell:test`.
    key: []const u8,
    /// Display name such as `shell (test)`.
    name: []const u8,
};

const Rule = struct {
    needles: []const []const u8,
    category: review_types.ActivityKey,
    key: []const u8,
    name: []const u8,
};

fn rule(category: review_types.ActivityKey, key: []const u8, name: []const u8, needles: []const []const u8) Rule {
    return .{ .needles = needles, .category = category, .key = key, .name = name };
}

/// Rules checked before the git-write special case.
const first_rules = [_]Rule{
    rule(.verification, "shell:test", "shell (test)", &.{
        "go test",  "make test", "npm test",    "npm run test",           "pnpm test",
        "bun test", "yarn test", "pytest",      "cargo test",             "playwright test",
        "vitest",   "jest",      "node --test", "go run ./cmd/testaudit", "make check",
    }),
    rule(.verification, "shell:lint", "shell (lint/format)", &.{
        "golangci-lint", "go vet",         "staticcheck",  "gofmt",       "goimports",
        "eslint",        "prettier",       "make lint",    "make verify", "make fmt",
        "make format",   "make typecheck", "npm run lint", "pnpm lint",   "yarn lint",
        "typecheck",     "tsc --noemit",   "tsc -p",       "npx tsc",
    }),
    rule(.verification, "shell:build", "shell (build)", &.{
        "go build", "make build", "npm run build", "pnpm build", "yarn build", "bun run build", "cargo build", "go generate",
    }),
    rule(.analysis, "shell:git-read", "shell (git read)", &.{
        "git status", "git diff", "git log", "git show", "git branch", "git rev-parse", "git ls-files", "git remote", "git blame",
    }),
};

/// Rules checked after it, in order.
const last_rules = [_]Rule{
    rule(.analysis, "shell:python", "shell (python)", &.{"python"}),
    rule(.analysis, "shell:sqlite3", "shell (sqlite3)", &.{"sqlite3"}),
    rule(.analysis, "shell:jq", "shell (jq)", &.{"jq "}),
    rule(.analysis, "shell:curl", "shell (curl)", &.{"curl "}),
    rule(.analysis, "shell:wget", "shell (wget)", &.{"wget "}),
    rule(.analysis, "shell:node", "shell (node)", &.{"node "}),
    rule(.analysis, "shell:rg", "shell (rg)", &.{"rg "}),
    rule(.analysis, "shell:grep", "shell (grep)", &.{"grep "}),
    rule(.analysis, "shell:find", "shell (find)", &.{"find "}),
    rule(.analysis, "shell:ls", "shell (ls)", &.{"ls "}),
    rule(.analysis, "shell:cat", "shell (cat)", &.{"cat "}),
    rule(.analysis, "shell:head", "shell (head)", &.{"head "}),
    rule(.analysis, "shell:tail", "shell (tail)", &.{"tail "}),
    rule(.analysis, "shell:sed", "shell (sed)", &.{"sed "}),
    rule(.analysis, "shell:awk", "shell (awk)", &.{"awk "}),
    rule(.analysis, "shell:wc", "shell (wc)", &.{"wc "}),
    rule(.analysis, "shell:diff", "shell (diff)", &.{"diff "}),
    rule(.other, "shell:install", "shell (install/setup)", &.{
        "npm install", "npm ci",      "pnpm install", "yarn install", "go mod tidy",
        "go get",      "pip install", "cargo fetch",  "apt install",  "apt-get install",
    }),
};

fn matches(text: []const u8, r: Rule) bool {
    for (r.needles) |needle| {
        if (mem.find(u8, text, needle) != null) return true;
    }
    return false;
}

fn toClass(r: Rule) ToolClass {
    return .{ .category = r.category, .key = r.key, .name = r.name };
}

/// `git ...` at the start (after whitespace), or chained with `&&` / `;`.
fn isGitWrite(text: []const u8) bool {
    const start = mem.trimStart(u8, text, " \t\r\n\x0b\x0c");
    if (mem.startsWith(u8, start, "git") and start.len > 3 and std.ascii.isWhitespace(start[3])) return true;
    return mem.find(u8, text, "&& git ") != null or mem.find(u8, text, "; git ") != null;
}

/// Longest command text the classifier looks at (the rest cannot change the
/// outcome of a needle that appears earlier, and keeps the work bounded).
const max_command_bytes = 4096;

pub fn classify(command: []const u8) ToolClass {
    var buffer: [max_command_bytes]u8 = undefined;
    const text = std.ascii.lowerString(&buffer, command[0..@min(command.len, max_command_bytes)]);
    for (first_rules) |r| {
        if (matches(text, r)) return toClass(r);
    }
    if (isGitWrite(text)) return .{ .category = .other, .key = "shell:git", .name = "shell (git write)" };
    for (last_rules) |r| {
        if (matches(text, r)) return toClass(r);
    }
    return .{ .category = .other, .key = "shell", .name = "shell (other)" };
}

test "shell commands are classified like the TypeScript review" {
    const cases = [_]struct { command: []const u8, key: []const u8 }{
        .{ .command = "cd x && go test ./...", .key = "shell:test" },
        .{ .command = "gofmt -l .", .key = "shell:lint" },
        .{ .command = "make build", .key = "shell:build" },
        .{ .command = "git status --short", .key = "shell:git-read" },
        .{ .command = "  git commit -m x", .key = "shell:git" },
        .{ .command = "ls && git push", .key = "shell:git" },
        .{ .command = "python3 x.py", .key = "shell:python" },
        .{ .command = "rg foo src", .key = "shell:rg" },
        .{ .command = "echo hi", .key = "shell" },
        .{ .command = "npm install left-pad", .key = "shell:install" },
        .{ .command = "", .key = "shell" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.key, classify(case.command).key);
    try std.testing.expectEqual(review_types.ActivityKey.verification, classify("PYTEST -q").category);
}
