//! HTTP and JSON plumbing shared by the provider quota checks.
//!
//! `send` is the only place that touches the network: it performs one request
//! without following redirects (every request here carries a credential, and
//! Zig replays headers across redirects) and returns the status and a bounded
//! body. Everything else here is pure: JSON field access, text scrubbing and
//! the user-facing error words, so provider parsing stays testable on fixtures.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const rows = @import("rows.zig");

/// Largest reply body read. Quota replies are a few KiB; anything bigger is
/// not a quota reply and is refused instead of buffered.
pub const max_body_bytes = 256 * 1024;

pub const login_expired_text = "login expired — open OpenCode to refresh it";

pub const Request = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    headers: []const std.http.Header = &.{},
    payload: ?[]const u8 = null,
};

pub const Reply = struct {
    status: u16,
    body: []const u8,
    /// The raw `Retry-After` header, when the reply has one.
    retry_after: ?[]const u8 = null,

    pub fn ok(reply: Reply) bool {
        return reply.status >= 200 and reply.status < 300;
    }
};

pub const SendError = error{ Network, TooLarge, OutOfMemory };

/// One request on the shared `client` (its connection pool and CA bundle are
/// thread safe). `arena` owns the returned body and header text and must be
/// confined to the calling task. A non-2xx status is a normal `Reply`, not an
/// error. Redirects are never followed (every request carries a credential).
///
/// There is no per-request timeout here: `std.http.Client` takes none (only
/// the TCP connect has one internally). The deadline lives in
/// `providers.runAll`, which cancels stragglers.
pub fn send(arena: Allocator, client: *std.http.Client, request: Request) SendError!Reply {
    const uri = std.Uri.parse(request.url) catch return error.Network;
    var req = client.request(request.method, uri, .{
        .redirect_behavior = .not_allowed,
        .extra_headers = request.headers,
    }) catch |err| return mapError(err);
    defer req.deinit();

    if (request.payload) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var payload_writer = req.sendBodyUnflushed(&.{}) catch |err| return mapError(err);
        payload_writer.writer.writeAll(payload) catch |err| return mapError(err);
        payload_writer.end() catch |err| return mapError(err);
        req.connection.?.flush() catch |err| return mapError(err);
    } else {
        req.sendBodiless() catch |err| return mapError(err);
    }

    const redirect_buffer = try arena.alloc(u8, 8 * 1024);
    var response = req.receiveHead(redirect_buffer) catch |err| return mapError(err);
    const status: u16 = @backingInt(response.head.status);
    // The head's bytes are invalidated by reading the body, so copy what we keep.
    var retry_after: ?[]const u8 = null;
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) retry_after = try arena.dupe(u8, header.value);
    }

    const body = readBody(arena, &response) catch |err| {
        // A non-2xx reply is judged by its status and headers (a 429's
        // Retry-After), never by its body, so a body that is too large or
        // cannot be decoded is dropped instead of hiding the status.
        if (err == error.OutOfMemory or (status >= 200 and status < 300)) return err;
        return .{ .status = status, .body = "", .retry_after = retry_after };
    };
    return .{ .status = status, .body = body, .retry_after = retry_after };
}

/// The reply body, decompressed, up to `max_body_bytes`.
fn readBody(arena: Allocator, response: *std.http.Client.Response) SendError![]const u8 {
    const buffer = try arena.alloc(u8, max_body_bytes);
    var body: Io.Writer = .fixed(buffer);
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.Network,
    };
    var transfer_buffer: [64]u8 = undefined;
    // SAFETY: `readerDecompressing` initialises `decompress` before the reader uses it.
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    _ = reader.streamRemaining(&body) catch |err| switch (err) {
        // A fixed writer reports a full buffer as WriteFailed.
        error.WriteFailed => return error.TooLarge,
        else => return error.Network,
    };
    return body.buffered();
}

fn mapError(err: anyerror) SendError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Network;
}

/// A `Retry-After` value as a delay in milliseconds from `now_ms`: whole
/// seconds, or an HTTP date (`Wed, 21 Oct 2026 07:28:00 GMT`). Null when it is
/// missing, unreadable, or not in the future.
pub fn parseRetryAfter(text: ?[]const u8, now_ms: i64) ?i64 {
    const value = mem.trim(u8, text orelse return null, " \t");
    if (value.len == 0) return null;
    if (std.fmt.parseInt(u32, value, 10)) |seconds| {
        return if (seconds == 0) null else @as(i64, seconds) * 1000;
    } else |_| {}
    const at_ms = parseHttpDate(value) orelse return null;
    const delay = at_ms - now_ms;
    return if (delay > 0) delay else null;
}

/// `Wed, 21 Oct 2026 07:28:00 GMT` (IMF-fixdate) to epoch milliseconds.
fn parseHttpDate(text: []const u8) ?i64 {
    var parts = mem.tokenizeAny(u8, text, " ,");
    _ = parts.next() orelse return null; // weekday
    const day = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    const month_name = parts.next() orelse return null;
    const year = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    // Bounded so the arithmetic below cannot overflow; no real delay is past year 9999.
    if (year < 1970 or year > 9999) return null;
    const clock = parts.next() orelse return null;
    const zone = parts.next() orelse return null;
    if (!mem.eql(u8, zone, "GMT") or parts.next() != null) return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const month: i64 = for (months, 1..) |name, number| {
        if (std.ascii.eqlIgnoreCase(name, month_name)) break @intCast(number);
    } else return null;
    var fields = mem.splitScalar(u8, clock, ':');
    const hour = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
    const minute = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
    const second = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
    if (day < 1 or day > 31 or hour < 0 or hour > 23 or minute < 0 or minute > 59 or second < 0 or second > 60) return null;
    const days = rows.daysFromCivil(year, month, day);
    return ((days * 24 + hour) * 60 + minute) * 60_000 + second * 1000;
}

/// Parse a reply body as JSON, or null when it is not JSON.
pub fn parseJson(arena: Allocator, body: []const u8) Allocator.Error!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// User-facing words for a failed request, never containing the reply body.
/// Only a 401 says "login expired": the credential's own expiry is checked
/// before any request, and a 403 on a token OpenCode just refreshed more likely
/// means the account has no access, so it keeps the status.
pub fn failureText(arena: Allocator, name: []const u8, status: u16) Allocator.Error![]const u8 {
    return switch (status) {
        401 => login_expired_text,
        403 => arena.print("{s} refused the quota request (403)", .{name}),
        429 => arena.print("{s} is rate limiting quota checks, try again later", .{name}),
        else => arena.print("{s} API error {d}", .{ name, status }),
    };
}

/// The outcome of a non-2xx reply: a rate limit (429, or 503 with `Retry-After`)
/// becomes `.rate_limited` so the caller can back off; anything else is a
/// `.failure` with words from `failureText`.
pub fn failureOutcome(arena: Allocator, name: []const u8, reply: Reply, now_ms: i64) Allocator.Error!rows.Outcome {
    const delay = parseRetryAfter(reply.retry_after, now_ms);
    if (reply.status == 429 or (reply.status == 503 and delay != null)) {
        return .{ .rate_limited = .{ .delay_ms = delay } };
    }
    return .{ .failure = try failureText(arena, name, reply.status) };
}

pub fn sendFailureText(err: SendError) []const u8 {
    return switch (err) {
        error.Network => "network error, could not reach the provider",
        error.TooLarge => "provider reply was too large",
        error.OutOfMemory => "out of memory",
    };
}

// ---------------------------------------------------------------------------
// JSON access. `std.json.Value` is dynamic; these helpers return null for
// anything that is not the expected shape, mirroring the TypeScript guards.
// ---------------------------------------------------------------------------

pub fn asObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

pub fn get(value: std.json.Value, key: []const u8) ?std.json.Value {
    const object = asObject(value) orelse return null;
    return object.get(key);
}

/// A trimmed, non-empty string field.
pub fn str(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = get(value, key) orelse return null;
    return nonEmpty(field);
}

pub fn nonEmpty(value: std.json.Value) ?[]const u8 {
    const text = switch (value) {
        .string => |s| s,
        else => return null,
    };
    const trimmed = mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// A finite number; JSON numbers of any representation count.
pub fn asNumber(value: std.json.Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

/// A JSON number as a whole `i64`, rounded; null when it is not finite or is
/// outside +-4.6e18 (leaving room to add to it). `@intFromFloat` on such a
/// value would panic, and reply and credential numbers are untrusted.
pub fn checkedInt(value: f64) ?i64 {
    if (!std.math.isFinite(value)) return null;
    const rounded = @round(value);
    const limit: f64 = 4.6e18;
    if (rounded > limit or rounded < -limit) return null;
    return @intFromFloat(rounded);
}

pub fn num(value: std.json.Value, key: []const u8) ?f64 {
    return asNumber(get(value, key) orelse return null);
}

/// A number, or a numeric string such as "35".
pub fn numOrNumericString(value: std.json.Value) ?f64 {
    if (asNumber(value)) |number| return number;
    const text = nonEmpty(value) orelse return null;
    const parsed = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(parsed)) parsed else null;
}

pub fn array(value: std.json.Value, key: []const u8) ?[]const std.json.Value {
    const field = get(value, key) orelse return null;
    return switch (field) {
        .array => |items| items.items,
        else => null,
    };
}

pub fn isNull(value: std.json.Value, key: []const u8) bool {
    const field = get(value, key) orelse return false;
    return field == .null;
}

/// JavaScript truthiness of a field, for guards such as `bucket.disabled`.
pub fn truthy(value: std.json.Value, key: []const u8) bool {
    const field = get(value, key) orelse return false;
    return switch (field) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .number_string => true,
        .string => |s| s.len > 0,
        .array, .object => true,
    };
}

/// A string field of the credential value, looked up at the top level first and
/// then under `metadata`, the way OpenCode flattens a login (metadata fields on
/// top, kept under `metadata` too).
pub fn credentialStr(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (str(value, key)) |text| return text;
    const metadata = get(value, "metadata") orelse return null;
    return str(metadata, key);
}

pub fn credentialNum(value: std.json.Value, key: []const u8) ?f64 {
    if (num(value, key)) |number| return number;
    const metadata = get(value, "metadata") orelse return null;
    return num(metadata, key);
}

pub const CredentialMethod = enum { oauth, key, other };

/// The login method of a credential value. OpenCode stores API keys as `key`;
/// the TypeScript reader maps them to `api`, so both spellings count.
pub fn credentialMethod(value: std.json.Value) CredentialMethod {
    const kind = str(value, "type") orelse return .other;
    if (mem.eql(u8, kind, "oauth")) return .oauth;
    if (mem.eql(u8, kind, "key") or mem.eql(u8, kind, "api")) return .key;
    return .other;
}

// ---------------------------------------------------------------------------
// Scrubbing
// ---------------------------------------------------------------------------

/// Make `text` safe to show: each secret replaced by `[redacted]`, every email
/// address by `[email]`, control characters dropped, whitespace collapsed, cut
/// to `max_len` bytes (on a UTF-8 boundary). Secrets shorter than 6 bytes are
/// not matched, to avoid mangling ordinary words.
pub fn scrub(arena: Allocator, text: []const u8, secrets: []const []const u8, max_len: usize) Allocator.Error![]const u8 {
    var current: []const u8 = text;
    for (secrets) |secret| {
        if (secret.len < 6) continue;
        if (mem.find(u8, current, secret) == null) continue;
        current = try mem.replaceOwned(u8, arena, current, secret, "[redacted]");
    }
    current = try rows.redactEmails(arena, current);

    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    var view = (std.unicode.Utf8View.init(current) catch return "unreadable text").iterator();
    while (view.nextCodepointSlice()) |slice| {
        const first = slice[0];
        const is_space = first == ' ' or first == '\t' or first == '\n' or first == '\r';
        if (is_space) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (first < 0x20 or first == 0x7f) continue;
        const needed = slice.len + @intFromBool(pending_space);
        if (out.items.len + needed > max_len) break;
        if (pending_space) try out.append(arena, ' ');
        pending_space = false;
        try out.appendSlice(arena, slice);
    }
    return out.toOwnedSlice(arena);
}

test "scrub redacts secrets, controls and long text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const secrets = [_][]const u8{ "sk-secret-token", "ab" };
    const scrubbed = try scrub(arena, "bad\x1b[0m  token sk-secret-token\nand ab here", &secrets, 100);
    try std.testing.expectEqualStrings("bad[0m token [redacted] and ab here", scrubbed);

    const cut = try scrub(arena, "héllo wörld", &.{}, 5);
    try std.testing.expectEqualStrings("héll", cut);
}

test "scrub replaces email addresses, even ones that are not a known secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "token for [email] expired, ask [email]",
        try scrub(arena, "token for cli@example.com expired, ask admin@example.org", &.{}, 100),
    );
    // Redacted before the cut, so a long text never leaves half an address behind.
    const cut = try scrub(arena, "x me@example.com", &.{}, 5);
    try std.testing.expect(mem.find(u8, cut, "@") == null);
}

test "json helpers tolerate wrong shapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value = (try parseJson(arena,
        \\{"a":" x ","b":3,"c":"4","d":null,"metadata":{"e":"inner"},"f":[1],"type":"key"}
    )).?;
    try std.testing.expectEqualStrings("x", str(value, "a").?);
    try std.testing.expect(str(value, "b") == null);
    try std.testing.expectEqual(@as(f64, 3), num(value, "b").?);
    try std.testing.expect(num(value, "c") == null);
    try std.testing.expectEqual(@as(f64, 4), numOrNumericString(get(value, "c").?).?);
    try std.testing.expect(isNull(value, "d"));
    try std.testing.expectEqualStrings("inner", credentialStr(value, "e").?);
    try std.testing.expectEqual(@as(usize, 1), array(value, "f").?.len);
    try std.testing.expectEqual(CredentialMethod.key, credentialMethod(value));
    try std.testing.expect(truthy(value, "a"));
    try std.testing.expect(!truthy(value, "d"));
    try std.testing.expect((try parseJson(arena, "not json")) == null);
}

test "Retry-After as seconds or HTTP date" {
    const now: i64 = 1_796_995_200_000; // 2026-12-11T13:20:00Z
    try std.testing.expectEqual(@as(?i64, 120_000), parseRetryAfter("120", now));
    try std.testing.expectEqual(@as(?i64, 30_000), parseRetryAfter(" 30 ", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("0", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter(null, now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("soon", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("-5", now));
    // 2026-12-11T13:25:00Z is five minutes later.
    try std.testing.expectEqual(@as(?i64, 300_000), parseRetryAfter("Fri, 11 Dec 2026 13:25:00 GMT", now));
    // A date in the past gives no delay.
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Dec 2026 13:00:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Dec 2026 13:25:00 PST", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Foo 2026 13:25:00 GMT", now));
}

test "rate limits become outcomes with a delay, other statuses failures" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const limited = try failureOutcome(arena, "Anthropic", .{ .status = 429, .body = "", .retry_after = "90" }, 0);
    try std.testing.expectEqual(@as(?i64, 90_000), limited.rate_limited.delay_ms);
    const bare = try failureOutcome(arena, "Anthropic", .{ .status = 429, .body = "" }, 0);
    try std.testing.expectEqual(@as(?i64, null), bare.rate_limited.delay_ms);
    const unavailable = try failureOutcome(arena, "OpenAI", .{ .status = 503, .body = "", .retry_after = "10" }, 0);
    try std.testing.expectEqual(@as(?i64, 10_000), unavailable.rate_limited.delay_ms);
    // A 503 without Retry-After is an ordinary failure.
    const down = try failureOutcome(arena, "OpenAI", .{ .status = 503, .body = "" }, 0);
    try std.testing.expectEqualStrings("OpenAI API error 503", down.failure);
}

test "failure text never carries a body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(login_expired_text, try failureText(arena, "OpenAI", 401));
    try std.testing.expectEqualStrings("OpenAI refused the quota request (403)", try failureText(arena, "OpenAI", 403));
    try std.testing.expectEqualStrings("OpenAI API error 500", try failureText(arena, "OpenAI", 500));
}

test "checkedInt rejects what an i64 cannot hold" {
    try std.testing.expectEqual(@as(?i64, 1500), checkedInt(1500.4));
    try std.testing.expectEqual(@as(?i64, -3), checkedInt(-3.0));
    try std.testing.expectEqual(@as(?i64, null), checkedInt(1e300));
    try std.testing.expectEqual(@as(?i64, null), checkedInt(-1e300));
    try std.testing.expectEqual(@as(?i64, null), checkedInt(9.3e18));
    try std.testing.expectEqual(@as(?i64, null), checkedInt(std.math.nan(f64)));
    try std.testing.expectEqual(@as(?i64, null), checkedInt(std.math.inf(f64)));
}

test "a Retry-After date with a huge year is ignored instead of overflowing" {
    const now: i64 = 1_796_995_200_000;
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Dec 9223372036854775 13:25:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Dec 10000 13:25:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Dec 1969 13:25:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Fri, 11 Dec 2026 -1:25:00 GMT", now));
    // The far end of the range is a large but harmless delay (the caller bounds it).
    try std.testing.expect(parseRetryAfter("Fri, 11 Dec 9999 13:25:00 GMT", now).? > 0);
}

/// A one-reply HTTP server on localhost: reads the request head, writes `head`
/// and `body` as they are, closes. `finish` joins it.
const Stub = struct {
    server: Io.net.Server,
    thread: std.Thread,
    url: []const u8,

    fn start(arena: Allocator, head: []const u8, body: []const u8) !*Stub {
        const stub = try arena.create(Stub);
        const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        stub.server = try address.listen(std.testing.io, .{});
        stub.url = try arena.print("http://127.0.0.1:{d}/usage", .{stub.server.socket.address.getPort()});
        stub.thread = try std.Thread.spawn(.{}, serveOnce, .{ &stub.server, head, body });
        return stub;
    }

    fn finish(stub: *Stub) void {
        stub.thread.join();
        stub.server.deinit(std.testing.io);
    }
};

fn serveOnce(server: *Io.net.Server, head: []const u8, body: []const u8) void {
    const io = std.testing.io;
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var in_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch return;
        if (line.len <= 2) break;
    }
    var out_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buf);
    writer.interface.writeAll(head) catch return;
    writer.interface.writeAll(body) catch return;
    writer.interface.flush() catch return;
}

fn fetchStub(arena: Allocator, head: []const u8, body: []const u8) !SendError!Reply {
    const stub = try Stub.start(arena, head, body);
    defer stub.finish();
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = std.testing.io };
    defer client.deinit();
    return send(arena, &client, .{ .url = stub.url });
}

test "a 429 whose body is too large or undecodable still carries its status and Retry-After" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const huge = try arena.alloc(u8, max_body_bytes + 50_000);
    @memset(huge, 'x');
    const oversized_head = try arena.print("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 90\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{huge.len});
    const big = try fetchStub(arena, oversized_head, huge);
    const big_reply = try big;
    try std.testing.expectEqual(@as(u16, 429), big_reply.status);
    try std.testing.expectEqualStrings("90", big_reply.retry_after.?);
    try std.testing.expectEqual(@as(usize, 0), big_reply.body.len);
    const limited = try failureOutcome(arena, "Anthropic", big_reply, 0);
    try std.testing.expectEqual(@as(?i64, 90_000), limited.rate_limited.delay_ms);

    const garbled = try fetchStub(arena, "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\nContent-Encoding: gzip\r\nContent-Length: 13\r\nConnection: close\r\n\r\n", "not gzip data");
    const garbled_reply = try garbled;
    try std.testing.expectEqual(@as(u16, 429), garbled_reply.status);
    try std.testing.expectEqualStrings("30", garbled_reply.retry_after.?);
    try std.testing.expect((try failureOutcome(arena, "Anthropic", garbled_reply, 0)) == .rate_limited);

    // Any other non-2xx keeps its status too, but a success with a bad body is still an error.
    const server_error_head = try arena.print("HTTP/1.1 500 Internal Server Error\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{huge.len});
    try std.testing.expectEqual(@as(u16, 500), (try fetchStub(arena, server_error_head, huge) catch unreachable).status);
    const ok_head = try arena.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{huge.len});
    try std.testing.expectError(error.TooLarge, try fetchStub(arena, ok_head, huge));
}
