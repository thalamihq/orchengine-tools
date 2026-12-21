//! Pure parser for the PR worker's dependency-report lookup: no I/O, no
//! allocation, fail closed (null) on malformed input. The trusted publisher in
//! `thalamihq/orchengine` (`deploy/reports`) stores the report and links it
//! from a commit status; this accepts that link only when it is exactly the
//! report address of the given pull request and commit.
//! Integration: `worker.zig` imports this; `unit_tests.zig` registers it.

const std = @import("std");
const mem = std.mem;

const status_context = "Dependency report";
const address_prefix = "https://reports.thalamihq.com/dependencyReport/pr-";
const address_suffix = "/report.html";

/// The report link in GitHub's combined status of `head_sha`. Null while there
/// is no status, when the publisher refused the report (a status without a
/// link), and for any other address: whoever can set a status must not be able
/// to put a link of their choice on the card. The result borrows from `value`.
pub fn reportUrl(value: std.json.Value, number: i64, head_sha: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const reported_sha = stringField(value, "sha") orelse return null;
    if (!mem.eql(u8, reported_sha, head_sha)) return null;
    const statuses = value.object.get("statuses") orelse return null;
    if (statuses != .array) return null;
    for (statuses.array.items) |status| {
        const context = stringField(status, "context") orelse continue;
        if (!mem.eql(u8, context, status_context)) continue;
        // The combined status holds one entry per context.
        const url = stringField(status, "target_url") orelse return null;
        return if (isReportUrl(url, number, head_sha)) url else null;
    }
    return null;
}

/// Whether `url` is `<prefix><number>/<head_sha><suffix>` exactly.
pub fn isReportUrl(url: []const u8, number: i64, head_sha: []const u8) bool {
    if (number <= 0 or head_sha.len == 0) return false;
    const path = mem.cutPrefix(u8, url, address_prefix) orelse return false;
    const middle = mem.cutSuffix(u8, path, address_suffix) orelse return false;
    var number_buf: [20]u8 = undefined;
    const number_text = mem.print(&number_buf, "{d}", .{number}) catch return false;
    const after_number = mem.cutPrefix(u8, middle, number_text) orelse return false;
    const sha = mem.cutPrefix(u8, after_number, "/") orelse return false;
    return mem.eql(u8, sha, head_sha);
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

const test_sha = "0123456789abcdef0123456789abcdef01234567";
const test_url = address_prefix ++ "132/" ++ test_sha ++ address_suffix;

fn expectReportUrl(want: ?[]const u8, body: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const got = reportUrl(parsed.value, 132, test_sha);
    if (want) |url| {
        try std.testing.expectEqualStrings(url, got orelse return error.MissingUrl);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
}

test "reportUrl reads the link of the dependency report status" {
    try expectReportUrl(test_url,
        \\{"state":"success","sha":"
    ++ test_sha ++
        \\","statuses":[
        \\{"context":"local-review","state":"success","target_url":null},
        \\{"context":"Dependency report","state":"success","target_url":"
    ++ test_url ++
        \\"}]}
    );
}

test "reportUrl has no link without a published report for this commit" {
    const other_sha = "89abcdef0123456789abcdef0123456789abcdef";
    const bodies = [_][]const u8{
        // No status yet, and statuses of other contexts only.
        "{\"sha\":\"" ++ test_sha ++ "\",\"statuses\":[]}",
        "{\"sha\":\"" ++ test_sha ++ "\",\"statuses\":[{\"context\":\"Other\",\"target_url\":\"" ++ test_url ++ "\"}]}",
        // A refused report.
        "{\"sha\":\"" ++ test_sha ++ "\",\"statuses\":[{\"context\":\"Dependency report\",\"target_url\":null}]}",
        "{\"sha\":\"" ++ test_sha ++ "\",\"statuses\":[{\"context\":\"Dependency report\",\"target_url\":\"\"}]}",
        // The statuses of another commit.
        "{\"sha\":\"" ++ other_sha ++ "\",\"statuses\":[{\"context\":\"Dependency report\",\"target_url\":\"" ++ test_url ++ "\"}]}",
        // Malformed replies.
        "null",
        "[]",
        "{}",
        "{\"sha\":\"" ++ test_sha ++ "\"}",
        "{\"sha\":\"" ++ test_sha ++ "\",\"statuses\":{}}",
        "{\"sha\":\"" ++ test_sha ++ "\",\"statuses\":[null,7,{\"context\":7}]}",
    };
    for (bodies) |body| try expectReportUrl(null, body);
}

test "reportUrl refuses every address but the report of this pull request and commit" {
    const urls = [_][]const u8{
        "http://reports.thalamihq.com/dependencyReport/pr-132/" ++ test_sha ++ "/report.html",
        "https://reports.thalamihq.com.evil.test/dependencyReport/pr-132/" ++ test_sha ++ "/report.html",
        "https://evil.test/dependencyReport/pr-132/" ++ test_sha ++ "/report.html",
        address_prefix ++ "13/" ++ test_sha ++ address_suffix,
        address_prefix ++ "1322/" ++ test_sha ++ address_suffix,
        address_prefix ++ "132/89abcdef0123456789abcdef0123456789abcdef" ++ address_suffix,
        address_prefix ++ "132/../132/" ++ test_sha ++ address_suffix,
        address_prefix ++ "132/" ++ test_sha ++ "/index.html",
        test_url ++ "?x=1",
        test_url ++ ") [other](https://evil.test",
        address_prefix ++ address_suffix,
        "https://reports.thalamihq.com/dependencyReport/pr-/report.html",
    };
    for (urls) |url| {
        try std.testing.expect(!isReportUrl(url, 132, test_sha));
    }
    try std.testing.expect(isReportUrl(test_url, 132, test_sha));
    try std.testing.expect(!isReportUrl(address_prefix ++ "0/" ++ test_sha ++ address_suffix, 0, test_sha));
    try std.testing.expect(!isReportUrl(address_prefix ++ "132/" ++ address_suffix, 132, ""));
}
