//! ## What This Rule Does
//!
//! Flags a file whose leading `//!` module doc is longer than `max_lines`.
//!
//! ## Rule Details
//!
//! A module doc says what the module is for and where its boundaries are. A
//! long one usually holds material that belongs elsewhere: design notes,
//! history, or examples that a test or a doc under `docs/` would keep honest.
//!
//! The module doc is the run of `//!` lines at the top of the file, before the
//! first declaration. Blank lines and plain `//` comments around it, such as a
//! license header, do not end the run. Only non-blank `//!` lines count: a bare
//! `//!` separator is free. Lines inside a fenced code block count like any
//! other line.
//!
//! The diagnostic points at the first line over the limit.
//!
//! ### Configuration
//!
//! `max_lines` is the largest accepted number of non-blank lines; the default
//! is 10.
//!
//! ```json
//! "module-doc-length": ["error", { "max_lines": 10 }]
//! ```
//!
//! ### Examples
//!
//! Examples of **incorrect** code for this rule, with `max_lines` set to 2:
//! ```zig
//! //! Parses pack manifests.
//! //!
//! //! Validates the layout, then resolves every import.
//! //! Reports each problem with its path.
//!
//! const std = @import("std");
//! ```
//!
//! Examples of **correct** code for this rule, with `max_lines` set to 2:
//! ```zig
//! //! Parses pack manifests.
//! //!
//! //! Validates the layout, then resolves every import.
//!
//! const std = @import("std");
//! ```
//!
//! Off by default; enabled by `zlint.json`.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Span = zlint.span.Span;
const LabeledSpan = zlint.span.LabeledSpan;

const ModuleDocLength = @This();

max_lines: u32 = 10,

pub const meta: Rule.Meta = .{
    .name = "module-doc-length",
    .category = .style,
    .default = .off,
};

pub fn runOnce(self: *const ModuleDocLength, ctx: *LinterContext) void {
    const source = ctx.source.text();
    var count: u32 = 0;
    var first_excess: ?Span = null;

    var offset: usize = 0;
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| : (offset += raw.len + 1) {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or isPlainComment(line)) continue;
        if (!mem.startsWith(u8, line, "//!")) break;
        if (mem.trim(u8, line["//!".len..], " \t").len == 0) continue;

        count += 1;
        if (count == self.max_lines + 1) {
            const start = offset + (mem.indexOf(u8, raw, "//!") orelse 0);
            first_excess = Span.new(@intCast(start), @intCast(offset + mem.trimEnd(u8, raw, "\r").len));
        }
    }

    const span = first_excess orelse return;
    ctx.report(ctx.diagnosticf(
        "module doc has {d} non-blank lines (max {d})",
        .{ count, self.max_lines },
        .{LabeledSpan.unlabeled(span)},
    ));
}

/// A `//` comment that is not a doc comment.
fn isPlainComment(line: []const u8) bool {
    if (!mem.startsWith(u8, line, "//")) return false;
    return !mem.startsWith(u8, line, "//!") and !mem.startsWith(u8, line, "///");
}

pub fn rule(self: *ModuleDocLength) Rule {
    return Rule.init(self);
}

const support = @import("tests/module_doc_length_support.zig");

test ModuleDocLength {
    const testing = std.testing;
    var rule_impl = ModuleDocLength{ .max_lines = 3 };
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        // No module doc.
        \\const std = @import("std");
        \\
        ,
        // At the limit.
        \\//! One.
        \\//! Two.
        \\//! Three.
        \\const std = @import("std");
        \\
        ,
        // Blank `//!` separators do not count.
        \\//! One.
        \\//!
        \\//! Two.
        \\//!
        \\//! Three.
        \\//!
        \\//!
        \\const std = @import("std");
        \\
        ,
        // Container docs below the first declaration are not the module doc.
        \\//! One.
        \\const std = @import("std");
        \\const S = struct {
        \\    //! Two.
        \\    //! Three.
        \\    //! Four.
        \\    //! Five.
        \\    x: u8,
        \\};
        \\
        ,
        // Item doc comments are not the module doc.
        \\/// One.
        \\/// Two.
        \\/// Three.
        \\/// Four.
        \\pub fn f() void {}
        \\
        ,
        // A `//!` line inside a string is not a doc line.
        \\const text =
        \\    \\//! One
        \\    \\//! Two
        \\    \\//! Three
        \\    \\//! Four
        \\;
        \\
        ,
    };

    for (pass) |source| {
        try support.expectPass(testing.allocator, rule_value, source);
    }

    const fail = &[_]struct {
        source: [:0]const u8,
        count: usize,
    }{
        .{
            .source =
            \\//! One.
            \\//! Two.
            \\//! Three.
            \\//! Four.
            \\const std = @import("std");
            \\
            ,
            .count = 1,
        },
        .{
            // Blank separators and a plain comment header do not end the run.
            .source =
            \\// Header.
            \\//! One.
            \\//!
            \\//! Two.
            \\
            \\//! Three.
            \\// Aside.
            \\//! Four.
            \\//! Five.
            \\const std = @import("std");
            \\
            ,
            .count = 1,
        },
        .{
            // CRLF line endings.
            .source = "//! One.\r\n//! Two.\r\n//! Three.\r\n//! Four.\r\nconst std = @import(\"std\");\r\n",
            .count = 1,
        },
        .{
            // A doc with nothing after it.
            .source = "//! One.\n//! Two.\n//! Three.\n//! Four.\n",
            .count = 1,
        },
    };

    for (fail) |case| {
        try support.expectFailCount(testing.allocator, rule_value, case.source, case.count);
    }
}

test "ModuleDocLength default limit" {
    const testing = std.testing;
    var rule_impl = ModuleDocLength{};
    const rule_value = rule_impl.rule();

    const ten = "//! 1\n//! 2\n//! 3\n//! 4\n//! 5\n//! 6\n//! 7\n//! 8\n//! 9\n//! 10\n";
    try support.expectPass(testing.allocator, rule_value, ten);
    try support.expectFailCount(testing.allocator, rule_value, ten ++ "//! 11\n", 1);
}
