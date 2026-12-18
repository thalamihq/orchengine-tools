//! ## What This Rule Does
//!
//! Flags `//`, `///`, and `//!` comments that record ticket numbers, review
//! finding IDs, or change history.
//!
//! ## Rule Details
//!
//! A comment describes the code as it is. Git holds how the code got here and
//! the ticket holds why, so a comment that cites either goes stale the moment
//! the next change lands.
//!
//! Only comment text is inspected. String literals, character literals, and
//! multiline (`\\`) string lines are skipped, so a `#` or a phrase inside one
//! is never reported. At most one diagnostic is reported per comment line, at
//! the earliest match.
//!
//! ### Issue and PR references
//!
//! - `#<n>` with 2 to 5 digits, as a standalone token: not preceded by a letter,
//!   digit, `_`, `&`, or `#`, and not followed by a letter, digit, or `_`. A hex
//!   color such as `#0f0f0f`, `#abc123`, `#ffffff`, or `#123456` is never
//!   matched: it has a letter after the digits, no digits at all, or six or more
//!   digits. `#1` to `#9` read as numbering ("step #2") and are not matched.
//!   Three- and four-digit all-number colors such as `#000` are
//!   indistinguishable from ticket numbers and are matched.
//! - `owner/repo#<n>` and `repo-name#<n>` (a hyphenated repository name), with
//!   the same digit rule.
//! - A URL that contains `github.com` and ends in `/issues/<n>` or `/pull/<n>`.
//!   An issue or merge-request link to any other site is not matched.
//! - A commit URL on any host: `/commit/` followed by 7 to 40 hex digits, such
//!   as `https://codeberg.org/ziglang/zig/commit/25b282d6`.
//!
//! ### Review finding IDs
//!
//! An ID is an uppercase `R` or `F` followed by one to three digits (`R7`,
//! `F12`). An ID is matched only in review form, so that `R2` as a register
//! name or `F1` as a key name is not reported:
//!
//! - in parentheses, alone or in a list: `(R7)`, `(F3, F4)`;
//! - after the word `review` or `finding` (case-insensitive): `review R7`,
//!   `finding F3`, `review finding F3`;
//! - at the start of the comment text, followed by a colon: `R7:`, `F3:`.
//!
//! ### History phrases
//!
//! A phrase matches case-insensitively at word boundaries, so "used to" does
//! not match inside "unused to". The `phrases` option replaces the default list
//! rather than extending it, and an empty list turns phrase checking off. The
//! default list is:
//!
//! - `split out of`, `split from`
//! - `moved from`, `moved here`
//! - `renamed from`
//! - `previously`
//! - `the fix`
//! - `callers are unchanged`
//! - `it used to`, `this used to`, `that used to`, `which used to`,
//!   `they used to`
//! - `pre-existing`
//!
//! A bare "used to" is not in the list: "a store used to check an owner" is a
//! passive participle describing what the code does, and is far more common
//! than the habitual "used to" that records history. The pronoun forms catch
//! the history reading ("a path that used to strand the candidate").
//!
//! Words such as "previous" and "prior" are not in the list: "the previous
//! value" describes the code as it is. Neither are "no longer" and "moved to":
//! on a real codebase they mostly describe the present state ("a claimed row is
//! no longer parked") or a data move ("ownership moved to the queue"). Add them
//! to `phrases` to flag them.
//!
//! A phrase is matched within one comment line, so a phrase wrapped across two
//! lines is not reported.
//!
//! ### Configuration
//!
//! ```json
//! "comment-history": ["error", {
//!   "issue_references": true,
//!   "finding_ids": true,
//!   "phrases": ["split out of", "moved from"]
//! }]
//! ```
//!
//! ### Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! //! Pack layout validation (#490).
//!
//! // Split out of `dispatch.zig`.
//! // Fixed in the review (R7).
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! //! Pack layout validation.
//!
//! // The previous value is kept until the swap completes.
//! const label = "ticket #490"; // strings are not inspected
//! ```
//!
//! Off by default; enabled by `zlint.json`.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Span = zlint.span.Span;
const LabeledSpan = zlint.span.LabeledSpan;

const CommentHistory = @This();

const default_phrases = [_][]const u8{
    "split out of",
    "split from",
    "moved from",
    "moved here",
    "renamed from",
    "previously",
    "the fix",
    "callers are unchanged",
    "it used to",
    "this used to",
    "that used to",
    "which used to",
    "they used to",
    "pre-existing",
};

phrases: []const []const u8 = &default_phrases,
issue_references: bool = true,
finding_ids: bool = true,

pub const meta: Rule.Meta = .{
    .name = "comment-history",
    .category = .style,
    .default = .off,
};

const Kind = enum { issue_reference, finding_id, history_phrase };

/// A match inside one comment line, as byte offsets into that line.
const Match = struct {
    start: usize,
    end: usize,
    kind: Kind = .issue_reference,
};

pub fn runOnce(self: *const CommentHistory, ctx: *LinterContext) void {
    const source = ctx.source.text();
    var i: usize = 0;
    while (i < source.len) {
        switch (source[i]) {
            '"', '\'' => i = skipQuoted(source, i),
            '\\' => i = skipMultilineString(source, i),
            '/' => i = self.visitSlash(ctx, source, i),
            else => i += 1,
        }
    }
}

/// Handle a `/` at `at`: scan the comment if it starts one. Returns the index
/// to continue from.
fn visitSlash(self: *const CommentHistory, ctx: *LinterContext, source: []const u8, at: usize) usize {
    if (at + 1 >= source.len or source[at + 1] != '/') return at + 1;
    const end = lineEnd(source, at);
    // `//`, then at most one `/` or `!` marking a doc comment.
    var body_start = at + 2;
    if (body_start < end and (source[body_start] == '/' or source[body_start] == '!')) {
        body_start += 1;
    }
    const body = mem.trimEnd(u8, source[body_start..end], "\r");
    if (self.findMatch(body)) |match| {
        report(ctx, body, body_start, match);
    }
    return end;
}

fn report(ctx: *LinterContext, body: []const u8, offset: usize, match: Match) void {
    const text = body[match.start..match.end];
    const span = LabeledSpan.unlabeled(Span.new(
        @intCast(offset + match.start),
        @intCast(offset + match.end),
    ));
    switch (match.kind) {
        .issue_reference => ctx.report(ctx.diagnosticf(
            "comment references `{s}`; the ticket and git hold that, not the comment",
            .{text},
            .{span},
        )),
        .finding_id => ctx.report(ctx.diagnosticf(
            "comment cites review finding `{s}`; describe the code, not the review",
            .{text},
            .{span},
        )),
        .history_phrase => ctx.report(ctx.diagnosticf(
            "comment records history (`{s}`); describe the code as it is",
            .{text},
            .{span},
        )),
    }
}

/// The earliest match in a comment body, across every enabled pattern.
fn findMatch(self: *const CommentHistory, body: []const u8) ?Match {
    var best: ?Match = null;
    if (self.issue_references) {
        best = earliest(best, findIssueReference(body));
        best = earliest(best, findIssueUrl(body));
        best = earliest(best, findCommitUrl(body));
    }
    if (self.finding_ids) best = earliest(best, findFindingId(body));
    for (self.phrases) |phrase| {
        best = earliest(best, findPhrase(body, phrase));
    }
    return best;
}

fn earliest(a: ?Match, b: ?Match) ?Match {
    const left = a orelse return b;
    const right = b orelse return a;
    return if (right.start < left.start) right else left;
}

// ---------------------------------------------------------------------------
// Source scanning
// ---------------------------------------------------------------------------

fn lineEnd(source: []const u8, from: usize) usize {
    return mem.indexOfScalarPos(u8, source, from, '\n') orelse source.len;
}

/// Skip a string or character literal that opens at `at`. Both end at the
/// closing quote, or at the end of the line when unterminated.
fn skipQuoted(source: []const u8, at: usize) usize {
    const quote = source[at];
    var i = at + 1;
    while (i < source.len) {
        const c = source[i];
        if (c == '\n') return i;
        if (c == '\\') {
            i += 2;
            continue;
        }
        i += 1;
        if (c == quote) return i;
    }
    return source.len;
}

/// A `\\` outside a literal opens a multiline string line, which runs to the
/// end of the line. A lone backslash is skipped.
fn skipMultilineString(source: []const u8, at: usize) usize {
    if (at + 1 < source.len and source[at + 1] == '\\') return lineEnd(source, at);
    return at + 1;
}

fn isWord(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '_';
}

fn digitRun(body: []const u8, from: usize) usize {
    var i = from;
    while (i < body.len and ascii.isDigit(body[i])) i += 1;
    return i - from;
}

// ---------------------------------------------------------------------------
// Issue and PR references
// ---------------------------------------------------------------------------

const min_issue_digits = 2;
const max_issue_digits = 5;

fn findIssueReference(body: []const u8) ?Match {
    var from: usize = 0;
    while (mem.indexOfScalarPos(u8, body, from, '#')) |hash| {
        from = hash + 1;
        const digits = digitRun(body, hash + 1);
        if (digits < min_issue_digits or digits > max_issue_digits) continue;
        const end = hash + 1 + digits;
        if (end < body.len and isWord(body[end])) continue;
        if (hash == 0) return .{ .start = hash, .end = end };

        const prev = body[hash - 1];
        if (prev == '&' or prev == '#') continue;
        if (!isWord(prev)) return .{ .start = hash, .end = end };
        if (ownerRepoStart(body, hash)) |start| return .{ .start = start, .end = end };
    }
    return null;
}

/// The start of an `owner/repo` or `repo-name` token that ends right before
/// `hash`, if the text before `hash` has that shape.
fn ownerRepoStart(body: []const u8, hash: usize) ?usize {
    var start = hash;
    while (start > 0 and isRepoChar(body[start - 1])) start -= 1;
    const token = body[start..hash];
    const slash = mem.indexOfScalar(u8, token, '/') orelse {
        return if (mem.indexOfScalar(u8, token, '-') != null) start else null;
    };
    if (slash == 0 or slash + 1 == token.len) return null;
    if (mem.indexOfScalarPos(u8, token, slash + 1, '/') != null) return null;
    return start;
}

fn isRepoChar(c: u8) bool {
    return isWord(c) or c == '/' or c == '.' or c == '-';
}

const url_needles = [_][]const u8{ "/issues/", "/pull/" };

fn findIssueUrl(body: []const u8) ?Match {
    var best: ?Match = null;
    for (url_needles) |needle| {
        best = earliest(best, findUrlNeedle(body, needle));
    }
    return best;
}

fn findUrlNeedle(body: []const u8, needle: []const u8) ?Match {
    var from: usize = 0;
    while (mem.indexOfPos(u8, body, from, needle)) |at| {
        from = at + needle.len;
        const digits = digitRun(body, from);
        if (digits == 0) continue;
        const end = from + digits;
        if (end < body.len and isWord(body[end])) continue;

        var start = at;
        while (start > 0 and !isUrlBoundary(body[start - 1])) start -= 1;
        if (mem.indexOf(u8, body[start..at], "github.com") == null) continue;
        return .{ .start = start, .end = end };
    }
    return null;
}

const commit_needle = "/commit/";
const min_commit_digits = 7;
const max_commit_digits = 40;

/// A commit URL on any host: `/commit/` and 7 to 40 hex digits ending the URL.
fn findCommitUrl(body: []const u8) ?Match {
    var from: usize = 0;
    while (mem.indexOfPos(u8, body, from, commit_needle)) |at| {
        from = at + commit_needle.len;
        var end = from;
        while (end < body.len and ascii.isHex(body[end])) end += 1;
        const digits = end - from;
        if (digits < min_commit_digits or digits > max_commit_digits) continue;
        if (end < body.len and isWord(body[end])) continue;

        var start = at;
        while (start > 0 and !isUrlBoundary(body[start - 1])) start -= 1;
        if (mem.indexOf(u8, body[start..at], "://") == null) continue;
        return .{ .start = start, .end = end };
    }
    return null;
}

fn isUrlBoundary(c: u8) bool {
    return ascii.isWhitespace(c) or c == '(' or c == '<' or c == '[' or c == '`' or c == '"';
}

// ---------------------------------------------------------------------------
// Review finding IDs
// ---------------------------------------------------------------------------

fn findFindingId(body: []const u8) ?Match {
    var best: ?Match = null;
    best = earliest(best, findLeadingId(body));
    best = earliest(best, findParenthesizedIds(body));
    best = earliest(best, findKeywordId(body, "review"));
    best = earliest(best, findKeywordId(body, "finding"));
    best = earliest(best, findKeywordId(body, "findings"));
    return best;
}

/// The end of the finding ID that starts at `at`, if one does: `R` or `F`,
/// then one to three digits, not followed by a letter, digit, or `_`.
fn idEnd(body: []const u8, at: usize) ?usize {
    if (at >= body.len) return null;
    if (body[at] != 'R' and body[at] != 'F') return null;
    const digits = digitRun(body, at + 1);
    if (digits == 0 or digits > 3) return null;
    const end = at + 1 + digits;
    if (end < body.len and isWord(body[end])) return null;
    return end;
}

fn skipBlanks(body: []const u8, from: usize) usize {
    var i = from;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
    return i;
}

/// `R7:` or `F3:` at the start of the comment text.
fn findLeadingId(body: []const u8) ?Match {
    const start = skipBlanks(body, 0);
    const end = idEnd(body, start) orelse return null;
    if (end >= body.len or body[end] != ':') return null;
    return .{ .start = start, .end = end + 1, .kind = .finding_id };
}

/// `(R7)` or `(F3, F4)`.
fn findParenthesizedIds(body: []const u8) ?Match {
    var from: usize = 0;
    while (mem.indexOfScalarPos(u8, body, from, '(')) |open| {
        from = open + 1;
        const end = idList(body, open + 1) orelse continue;
        if (end >= body.len or body[end] != ')') continue;
        return .{ .start = open, .end = end + 1, .kind = .finding_id };
    }
    return null;
}

/// The end of a comma- or slash-separated list of IDs that starts at `at`.
fn idList(body: []const u8, at: usize) ?usize {
    var end = idEnd(body, at) orelse return null;
    while (end < body.len and (body[end] == ',' or body[end] == '/')) {
        const next = skipBlanks(body, end + 1);
        end = idEnd(body, next) orelse return end;
    }
    return end;
}

/// An ID after the word `keyword`, as in `review R7` or `finding F3`.
fn findKeywordId(body: []const u8, keyword: []const u8) ?Match {
    var from: usize = 0;
    while (findPhraseFrom(body, keyword, from)) |word| {
        from = word.end;
        if (word.end >= body.len or body[word.end] != ' ') continue;
        const id_start = skipBlanks(body, word.end);
        const id_end = idEnd(body, id_start) orelse continue;
        return .{ .start = word.start, .end = id_end, .kind = .finding_id };
    }
    return null;
}

// ---------------------------------------------------------------------------
// History phrases
// ---------------------------------------------------------------------------

/// The first case-insensitive occurrence of `phrase` at word boundaries.
fn findPhrase(body: []const u8, phrase: []const u8) ?Match {
    return findPhraseFrom(body, phrase, 0);
}

fn findPhraseFrom(body: []const u8, phrase: []const u8, from: usize) ?Match {
    const len = phrase.len;
    if (len == 0) return null;
    var at = from;
    while (at + len <= body.len) : (at += 1) {
        if (at > 0 and isWord(body[at - 1])) continue;
        // A hyphen continues the word: "the fix-up" is not "the fix".
        if (at + len < body.len and (isWord(body[at + len]) or body[at + len] == '-')) continue;
        if (!ascii.eqlIgnoreCase(body[at .. at + len], phrase)) continue;
        return .{ .start = at, .end = at + len, .kind = .history_phrase };
    }
    return null;
}

pub fn rule(self: *CommentHistory) Rule {
    return Rule.init(self);
}

const support = @import("tests/comment_history_support.zig");

test CommentHistory {
    const testing = std.testing;
    var rule_impl = CommentHistory{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        // Ordinary comments.
        \\// Returns the next token, or null at the end of input.
        \\pub fn next() void {}
        \\
        ,
        // Present-tense uses of nearby words are not history.
        \\// The previous value is kept until the swap completes.
        \\// Runs the previous step first, then the next one.
        \\// A prior allocation is reused, so nothing is unused to start with.
        \\pub fn swap() void {}
        \\
        ,
        // Hex colors are not issue references.
        \\// Border color is #0f0f0f on dark themes and #abc123 on light ones.
        \\// Background #ffffff, text #123456, accent #00ff00ff.
        \\pub const color = 0;
        \\
        ,
        // A single digit is numbering.
        \\// Step #1 reads the header, step #2 reads the body.
        \\pub fn read() void {}
        \\
        ,
        // A `#` inside a string literal or a character literal.
        \\const issue = "tracked in #490";
        \\const label = "see owner/repo#123 and previously moved from here";
        \\const hash = '#';
        \\const escaped = "quote \" then #123 and // not a comment #123";
        \\
        ,
        // A `#` inside a multiline string, even when it looks like a comment.
        \\const text =
        \\    \\// Split out of dispatch.zig (#646)
        \\    \\#123 previously moved from here
        \\    \\review R7
        \\;
        \\
        ,
        // A `#` followed by a letter, and an identifier ending in digits.
        \\// The directive #pragma once is not a ticket, and C#12 is a language version.
        \\// Items &#123; are HTML entities.
        \\pub const x = 0;
        \\
        ,
        // URLs to other sites.
        \\// See https://ziglang.org/documentation/master/#Comments and
        \\// https://example.com/issues/123 for the format.
        \\// Docs at https://gitlab.com/group/project/-/merge_requests/123.
        \\// A commit path that is not a hash: https://example.com/commit/main and
        \\// a short one: https://example.com/commit/abc12.
        \\pub const x = 0;
        \\
        ,
        // "no longer" and "moved to" describe present state or data movement.
        \\// A claimed row is no longer parked, so the cancel leaves it to its worker.
        \\// Ownership moved to the queue; clear the locals against a double free.
        \\pub const x = 0;
        \\
        ,
        // Present-tense uses of words in the newer phrases.
        \\// Every random stream is split off the seed; the fixture keeps the fix-up table.
        \\// A caller's slice is unchanged by a retry, and the moved headers stay put.
        \\pub const x = 0;
        \\
        ,
        // "used to" as a passive participle, and "to" after other words.
        \\// A store used to check an owner when the file is present.
        \\// Wall-clock time used to decide whether a heartbeat has lapsed.
        \\// The queue is used to size one claim page.
        \\pub const x = 0;
        \\
        ,
        // A register name is not a review finding.
        \\// Loads the pointer into R2, then adds F1 to it.
        \\pub const reg = 2;
        \\const R2 = 2;
        \\
        ,
        // `R7` outside review form.
        \\// The review is done; the R7 board revision ships next.
        \\pub const x = 0;
        \\
        ,
        // The word "review" or "finding" without an ID.
        \\// A review of the queue finding the oldest entry.
        \\pub const x = 0;
        \\
        ,
        // The same text in code, not in a comment.
        \\const moved_from = 1;
        \\const used_to = moved_from;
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
        // Issue and PR references.
        .{ .source = "//! Pack layout validation (#490).\n", .count = 1 },
        .{ .source = "// Fixed in #1084\n", .count = 1 },
        .{ .source = "/// Tracked by #12.\npub const x = 0;\n", .count = 1 },
        .{ .source = "// #4321 covers this\n", .count = 1 },
        .{ .source = "// See [#99]\n", .count = 1 },
        .{ .source = "pub const x = 0; // see #490\n", .count = 1 },
        .{ .source = "// Fixed in OrchEngine/orchengine#1084\n", .count = 1 },
        .{ .source = "// See orchengine-tools#156 for details\n", .count = 1 },
        .{ .source = "// https://github.com/OrchEngine/orchengine/issues/1084\n", .count = 1 },
        .{ .source = "// (https://github.com/OrchEngine/orchengine/pull/12)\n", .count = 1 },
        .{ .source = "// https://codeberg.org/ziglang/zig/commit/25b282d6debb4729b501b7939b604266bb8d7f37\n", .count = 1 },
        .{ .source = "// Fixed upstream (https://github.com/o/r/commit/25b282d).\n", .count = 1 },
        // Review finding IDs.
        .{ .source = "// Guard the null case (R7).\n", .count = 1 },
        .{ .source = "// Guard the null case (F3, F4).\n", .count = 1 },
        .{ .source = "// Addresses review R7.\n", .count = 1 },
        .{ .source = "// Review finding F3 asked for this.\n", .count = 1 },
        .{ .source = "// Per finding R12, this is bounded.\n", .count = 1 },
        .{ .source = "// R7: the bound is checked here.\n", .count = 1 },
        .{ .source = "//! F3: the bound is checked here.\n", .count = 1 },
        // History phrases.
        .{ .source = "//! Split out of `dispatch.zig`.\n", .count = 1 },
        .{ .source = "// Moved from the loader.\n", .count = 1 },
        .{ .source = "// Renamed from `run`.\n", .count = 1 },
        .{ .source = "// Previously this returned an error.\n", .count = 1 },
        .{ .source = "// It used to allocate.\n", .count = 1 },
        .{ .source = "// The pre-existing exemption is preserved.\n", .count = 1 },
        .{ .source = "// A path that used to strand the candidate.\n", .count = 1 },
        .{ .source = "// This used to be a slice.\n", .count = 1 },
        .{ .source = "/// Split from the handler so the refusal reads as one statement.\npub const x = 0;\n", .count = 1 },
        .{ .source = "//! The validator's codes, from before the rule moved here.\n", .count = 1 },
        .{ .source = "// Before the fix, the scanner consumed the sign.\n", .count = 1 },
        .{ .source = "//! The facade re-exports these, so its callers are unchanged.\n", .count = 1 },
        // One diagnostic per comment line, one per line otherwise.
        .{ .source = "// Moved from a, moved to b, #123 and (R7).\n", .count = 1 },
        .{ .source = "// #123\n// #124\npub const x = 0;\n// previously\n", .count = 3 },
        // Comments after literals on the same line are still checked.
        .{ .source = "const a = \"#123\"; // #123\n", .count = 1 },
        .{ .source = "const a = '\"'; // #123\n", .count = 1 },
        .{ .source = "const a = \"\\\\\"; // #123\n", .count = 1 },
        // CRLF line endings.
        .{ .source = "// Fixed in #490\r\n// ok\r\n", .count = 1 },
    };

    for (fail) |case| {
        try support.expectFailCount(testing.allocator, rule_value, case.source, case.count);
    }
}

test "CommentHistory configuration" {
    const testing = std.testing;

    var phrases_only = CommentHistory{
        .phrases = &.{"retired"},
        .issue_references = false,
        .finding_ids = false,
    };
    const phrases_rule = phrases_only.rule();
    try support.expectPass(testing.allocator, phrases_rule, "// Fixed in #490 (R7), moved from a.\n");
    try support.expectFailCount(testing.allocator, phrases_rule, "// The Retired API.\n", 1);

    var opt_in = CommentHistory{ .phrases = &.{ "no longer", "moved to" } };
    const opt_in_rule = opt_in.rule();
    try support.expectFailCount(testing.allocator, opt_in_rule, "// This is NO LONGER needed.\n", 1);
    try support.expectFailCount(testing.allocator, opt_in_rule, "// Moved to `pack.zig`.\n", 1);
    try support.expectPass(testing.allocator, opt_in_rule, "// Moved from the loader, previously.\n");

    var no_phrases = CommentHistory{ .phrases = &.{} };
    const no_phrases_rule = no_phrases.rule();
    try support.expectPass(testing.allocator, no_phrases_rule, "// Moved from the loader, previously.\n");
    try support.expectFailCount(testing.allocator, no_phrases_rule, "// Fixed in #490\n", 1);
}

test "CommentHistory reports the match, not the line" {
    const testing = std.testing;
    const line = "// Fixed in #490, as before.";
    const match = (CommentHistory{}).findMatch(line[2..]).?;
    try testing.expectEqualStrings("#490", line[2..][match.start..match.end]);
    try testing.expectEqual(Kind.issue_reference, match.kind);

    const phrase = (CommentHistory{}).findMatch(" It was Moved From here.").?;
    try testing.expectEqual(Kind.history_phrase, phrase.kind);
    try testing.expectEqual(@as(usize, 8), phrase.start);

    const url = "see https://github.com/OrchEngine/orchengine/issues/1084.";
    const url_match = (CommentHistory{}).findMatch(url).?;
    try testing.expectEqualStrings(
        "https://github.com/OrchEngine/orchengine/issues/1084",
        url[url_match.start..url_match.end],
    );

    const repo = "in OrchEngine/orchengine#12 only";
    const repo_match = (CommentHistory{}).findMatch(repo).?;
    try testing.expectEqualStrings("OrchEngine/orchengine#12", repo[repo_match.start..repo_match.end]);
}
