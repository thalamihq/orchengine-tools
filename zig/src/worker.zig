//! PR status worker: polls GitHub and keeps one card per pull request in Zulip.
//!
//! The channel is a feed of work that needs a person, not a mirror of GitHub
//! activity. Each PR gets one topic and one card message that the worker edits
//! in place; CI results, bot reviews, pushes, and merges change the card
//! without writing a new message. A message is only sent when a human has to
//! act:
//!
//!   * a PR becomes ready for review (this posts its card), and
//!   * a human reviewer requests changes, or
//!   * a human is newly asked to review.
//!
//! Drafts have no card. Closed and merged PRs get a final card and a resolved
//! topic (`✔ ...`), again without a new message. When `--archive-channel`
//! is set, a resolved PR's whole topic is then moved to that channel, so
//! the main channel only ever lists PRs that still need a person; a PR
//! that reopens is moved back.
//!
//! State lives in a small JSON file so a restart does not repost, and every
//! cycle reloads it from disk. Old state files stay readable: unknown fields
//! are ignored and new fields fall back to their defaults.
//!
//! This is tooling, not an OrchEngine workflow: it talks to the GitHub and
//! Zulip HTTP APIs directly with `std.http`, so it needs no runtime.
//!
//! Configuration comes from the environment:
//!   GITHUB_TOKEN, ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//!   GITHUB_PREVIEW_TOKEN, GITHUB_PREVIEW_LOGIN (both or neither; opt-in
//!   writes to the worker-owned preview comment on thalamihq/orchengine)
//! Flags: --repo OWNER/NAME --channel NAME --state FILE --interval SECONDS
//!   --once --preview-dry-run --pr NUMBER (read-only preview smoke mode)

const std = @import("std");
const preview = @import("worker_preview.zig");
const mem = std.mem;
const Allocator = mem.Allocator;

/// Marker the dependency-preview workflow writes in its PR comment.
const report_marker = "<!-- zigdepends-preview -->";

/// Marker owned by this worker. Deliberately distinct from `report_marker`
/// so a worker-owned write never selects an old CI-authored comment.
const preview_marker = "<!-- orchengine-worker-preview -->";

const Config = struct {
    github_token: []const u8,
    zulip_server: []const u8,
    zulip_email: []const u8,
    zulip_api_key: []const u8,
    owner: []const u8,
    repo: []const u8,
    channel: []const u8,
    /// Channel resolved PR topics are moved to; empty disables archiving.
    archive_channel: []const u8 = "",
    state_path: []const u8,
    interval_s: u32 = 60,
    once: bool = false,
    /// Separately scoped credential for preview-comment writes; empty
    /// unless `preview_login` is also set. Never used for reads.
    preview_token: []const u8 = "",
    preview_login: []const u8 = "",
    preview_writes: bool = false,
    preview_dry_run: bool = false,
    preview_pr: i64 = 0,
};

const PrState = struct {
    number: i64,
    topic: []const u8 = "",
    status_message_id: ?i64 = null,
    /// Last card content written, so a cycle only edits real changes.
    card: []const u8 = "",
    /// Last review state (`draft`, `waiting`, `changes_requested`, `approved`).
    review: []const u8 = "",
    /// Comma-separated human reviewers asked to review, as of the last cycle.
    requested: []const u8 = "",
    resolved: bool = false,
    /// Topic has been moved to the archive channel.
    archived: bool = false,
    /// Positive preview cache: the deployed URL for `preview_sha`, fetched
    /// from job `preview_job_id`. Only shown while the PR head still equals
    /// `preview_sha`; a new head hides it until that head deploys.
    preview_sha: []const u8 = "",
    preview_job_id: i64 = 0,
    preview_url: []const u8 = "",
};

const State = struct {
    prs: []PrState = &.{},
};

const Ctx = struct {
    allocator: Allocator,
    http: *std.http.Client,
};

const Reply = struct {
    status: u16,
    body: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const config = try parseConfig(init);
    if (config.preview_dry_run) {
        var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
        defer client.deinit();
        try runPreviewDryRun(&client, config, init);
        return;
    }
    const dir = std.Io.Dir.cwd();
    if (std.Io.Dir.path.dirname(config.state_path)) |parent| try dir.createDirPath(init.io, parent);
    const lock_path = try mem.concat(init.gpa, u8, &.{ config.state_path, ".lock" });
    defer init.gpa.free(lock_path);
    var lock = try dir.createFile(init.io, lock_path, .{ .truncate = false });
    defer lock.close(init.io);
    if (!try lock.tryLock(init.io, .exclusive)) return error.StateAlreadyInUse;
    defer lock.unlock(init.io);

    while (true) {
        {
            // A fresh client per cycle: the GitHub and Zulip servers close idle
            // keep-alive connections between polls, and reusing one surfaces as
            // `error.HttpConnectionClosing` on the next request.
            var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
            defer client.deinit();
            syncOnce(&client, config, init) catch |err| {
                if (config.once) return err;
                std.log.err("sync failed: {t}", .{err});
            };
        }
        if (config.once) return;
        try std.Io.sleep(init.io, std.Io.Duration.fromMilliseconds(@as(i64, config.interval_s) * 1000), .awake);
    }
}

fn parseConfig(init: std.process.Init) !Config {
    const env = init.environ_map;
    var config = Config{
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
        .zulip_server = env.get("ZULIP_SERVER") orelse "",
        .zulip_email = env.get("ZULIP_EMAIL") orelse "",
        .zulip_api_key = env.get("ZULIP_API_KEY") orelse "",
        .preview_token = env.get("GITHUB_PREVIEW_TOKEN") orelse "",
        .preview_login = env.get("GITHUB_PREVIEW_LOGIN") orelse "",
        .owner = "thalamihq",
        .repo = "orchengine",
        .channel = "prs",
        .state_path = "worker-state.json",
    };
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--once")) {
            config.once = true;
        } else if (mem.eql(u8, arg, "--preview-dry-run")) {
            config.preview_dry_run = true;
        } else if (mem.eql(u8, arg, "--pr")) {
            config.preview_pr = try std.fmt.parseInt(i64, args.next() orelse return error.MissingFlagValue, 10);
        } else if (mem.eql(u8, arg, "--repo")) {
            try applyRepo(&config, args.next() orelse return error.MissingFlagValue);
        } else if (mem.eql(u8, arg, "--channel")) {
            config.channel = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--archive-channel")) {
            config.archive_channel = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--state")) {
            config.state_path = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--interval")) {
            const value = args.next() orelse return error.MissingFlagValue;
            config.interval_s = try std.fmt.parseInt(u32, value, 10);
        } else {
            return error.UnknownArgument;
        }
    }
    config.preview_writes = previewWritesEnabled(config.preview_token, config.preview_login) catch |err| {
        std.log.err("GITHUB_PREVIEW_TOKEN and GITHUB_PREVIEW_LOGIN must be set together to enable preview comment writes; set both (repo-scoped token whose login is GITHUB_PREVIEW_LOGIN) or unset both", .{});
        return err;
    };
    if (config.preview_pr < 0) {
        std.log.err("--pr must be a positive PR number", .{});
        return error.InvalidPreviewPr;
    }
    if (config.preview_pr != 0 and !config.preview_dry_run) {
        std.log.err("--pr is only valid together with --preview-dry-run", .{});
        return error.PreviewPrRequiresDryRun;
    }
    if (config.preview_dry_run) {
        if (config.preview_pr == 0) {
            std.log.err("--preview-dry-run requires --pr NUMBER", .{});
            return error.MissingPreviewPr;
        }
    } else {
        if (config.zulip_server.len == 0) return error.MissingZulipServer;
        if (config.zulip_email.len == 0) return error.MissingZulipEmail;
        if (config.zulip_api_key.len == 0) return error.MissingZulipApiKey;
    }
    return config;
}

/// Preview writes are opt-in and need both halves: the repo-scoped token
/// and the login it authenticates as (its comments are only recognized by
/// that login). Exactly one half is a configuration error, not a guess.
fn previewWritesEnabled(token: []const u8, login: []const u8) !bool {
    if (token.len == 0 and login.len == 0) return false;
    if (token.len == 0 or login.len == 0) return error.IncompletePreviewConfig;
    return true;
}

fn applyRepo(config: *Config, value: []const u8) !void {
    const slash = mem.findScalar(u8, value, '/') orelse return error.InvalidRepo;
    config.owner = value[0..slash];
    config.repo = value[slash + 1 ..];
}

fn syncOnce(client: *std.http.Client, config: Config, init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ctx = Ctx{ .allocator = allocator, .http = client };

    const loaded = try loadState(allocator, init.io, config.state_path);
    var entries: std.ArrayList(PrState) = .empty;
    try entries.appendSlice(allocator, loaded.prs);
    const open = try listPullRequests(&ctx, config, "open");
    const closed = try listPullRequests(&ctx, config, "closed");
    var had_errors = false;
    for (open) |pr| {
        syncPr(&ctx, config, &entries, pr) catch |err| {
            had_errors = true;
            std.log.warn("syncing open PR #{d} failed ({t})", .{ integerField(pr, "number") orelse 0, err });
        };
        // Retain any successful send or edit even if the rest of this PR failed.
        try saveState(allocator, init.io, config.state_path, .{ .prs = entries.items });
    }
    for (entries.items) |*entry| {
        // A PR can change state between these two GitHub requests. Never
        // archive a topic that was handled as open in this same cycle.
        if (findPrValue(open, entry.number) != null) continue;
        const was_resolved = entry.resolved;
        const was_archived = entry.archived;
        settleClosed(&ctx, config, entry, closed) catch |err| {
            had_errors = true;
            std.log.warn("settling PR #{d} failed ({t})", .{ entry.number, err });
        };
        if (entry.resolved and !entry.archived) {
            archiveResolvedTopic(&ctx, config, entry) catch |err| {
                had_errors = true;
                std.log.warn("archiving PR #{d} failed ({t})", .{ entry.number, err });
            };
        }
        if (entry.resolved != was_resolved or entry.archived != was_archived) {
            try saveState(allocator, init.io, config.state_path, .{ .prs = entries.items });
        }
    }
    if (had_errors) return error.IncompleteSync;
}

// ---------------------------------------------------------------------------
// HTTP

const RequestOptions = struct {
    headers: std.http.Client.Request.Headers = .{},
    extra_headers: []const std.http.Header = &.{},
    payload: ?[]const u8 = null,
    redirect_behavior: std.http.Client.Request.RedirectBehavior = .not_allowed,
};

fn sendRequest(ctx: Ctx, method: std.http.Method, url: []const u8, options: RequestOptions) !Reply {
    const uri = try std.Uri.parse(url);
    var req = try ctx.http.request(method, uri, .{
        .redirect_behavior = options.redirect_behavior,
        .headers = options.headers,
        .extra_headers = options.extra_headers,
    });
    defer req.deinit();
    if (options.payload) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
    const redirect_buffer: []u8 = if (req.redirect_behavior == .unhandled) &.{} else try ctx.allocator.alloc(u8, 8 * 1024);
    defer if (req.redirect_behavior != .unhandled) ctx.allocator.free(redirect_buffer);
    var response = try req.receiveHead(redirect_buffer);
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    try readResponseBody(ctx, &response, &out);
    return .{ .status = @backingInt(response.head.status), .body = out.written() };
}

/// Avoid `http.Client.fetch`, which unwraps `response.bodyErr().?` on
/// `error.ReadFailed`. Fixed-length transport failures and decompressor
/// errors leave `body_err` null, so that unwrap aborts the worker.
fn readResponseBody(ctx: Ctx, response: *std.http.Client.Response, out: *std.Io.Writer.Allocating) !void {
    const encoding = response.head.content_encoding;
    const decompress_buffer = try ctx.allocator.alloc(u8, switch (encoding) {
        .zstd => std.compress.zstd.default_window_len,
        .deflate, .gzip => std.compress.flate.max_window_len,
        .compress => return error.UnsupportedCompressionMethod,
        .identity => 0,
    });
    defer ctx.allocator.free(decompress_buffer);
    // SAFETY: readerDecompressing fully initializes this storage before any read.
    var decompress: std.http.Decompress = undefined;
    var transfer_buffer: [64]u8 = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    _ = reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.HttpBodyReadFailed,
        else => |e| return e,
    };
}

fn request(
    ctx: Ctx,
    method: std.http.Method,
    url: []const u8,
    headers: []const std.http.Header,
    payload: ?[]const u8,
) !Reply {
    return sendRequest(ctx, method, url, .{
        .extra_headers = headers,
        .payload = payload,
    });
}

fn githubGet(ctx: Ctx, token: []const u8, url: []const u8) !Reply {
    if (token.len == 0) return error.MissingToken;
    const authorization = try mem.concat(ctx.allocator, u8, &.{ "Bearer ", token });
    // Authenticated JSON reads never follow redirects (the pattern in
    // benchmark_worker): Zig 0.17.1 replays extra_headers across hosts,
    // so a redirect could send the token to an unrelated host. The one
    // endpoint that legitimately redirects (job logs) is handled
    // manually in fetchJobLogText, without auth on the second hop.
    const reply = try request(ctx, .GET, url, &.{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Accept", .value = "application/vnd.github+json" },
        .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
        .{ .name = "User-Agent", .value = "orchengine-tools" },
    }, null);
    if (reply.status < 200 or reply.status >= 300) return error.GithubHttpStatus;
    return reply;
}

/// Authenticated GitHub write. Redirects are never followed: Zig 0.17.1
/// replays extra_headers across cross-host redirects, so following one
/// could replay the bearer token to an unrelated host.
fn githubWrite(ctx: Ctx, token: []const u8, method: std.http.Method, url: []const u8, payload: []const u8) !Reply {
    if (token.len == 0) return error.MissingToken;
    const authorization = try mem.concat(ctx.allocator, u8, &.{ "Bearer ", token });
    const reply = try request(ctx, method, url, &.{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Accept", .value = "application/vnd.github+json" },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
        .{ .name = "User-Agent", .value = "orchengine-tools" },
    }, payload);
    if (reply.status < 200 or reply.status >= 300) return error.GithubHttpStatus;
    return reply;
}

/// A signed job-log redirect target may be followed only over HTTPS, with
/// no userinfo, to a GitHub Actions log host: the productionresultssa*
/// blob stores that mint these URLs, or the pipelines actions host.
/// Anything else is refused. allow_http exists for the loopback mock in
/// tests (which also skips the host list); production passes false.
fn isSafeSignedLogRedirect(location: []const u8, allow_http: bool) bool {
    const uri = std.Uri.parse(location) catch return false;
    if (uri.user != null or uri.password != null) return false;
    const host_component = uri.host orelse return false;
    const host = switch (host_component) {
        .raw, .percent_encoded => |text| text,
    };
    if (host.len == 0) return false;
    if (allow_http and std.ascii.eqlIgnoreCase(uri.scheme, "http")) return true;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (std.ascii.eqlIgnoreCase(host, "pipelines.actions.githubusercontent.com")) return true;
    const blob_prefix = "productionresultssa";
    const blob_suffix = ".blob.core.windows.net";
    return host.len > blob_prefix.len + blob_suffix.len and
        std.ascii.eqlIgnoreCase(host[0..blob_prefix.len], blob_prefix) and
        std.ascii.eqlIgnoreCase(host[host.len - blob_suffix.len ..], blob_suffix);
}

/// Fetch a job log without ever sending the token to the redirect target.
/// Verified against Zig 0.17.1 std.http.Client: extra_headers are kept
/// across cross-domain redirects, .headers.authorization is not cleared
/// by redirect(), and privileged_headers are stripped cross-domain but
/// never emitted by sendHead. So the redirect is handled manually:
/// the authenticated hop uses .unhandled, the signed one is re-fetched
/// with no Authorization header at all.
fn fetchJobLogText(ctx: Ctx, token: []const u8, url: []const u8, allow_http_redirect: bool) ![]const u8 {
    if (token.len == 0) return error.MissingToken;
    const authorization = try mem.concat(ctx.allocator, u8, &.{ "Bearer ", token });
    const uri = try std.Uri.parse(url);
    var req = try ctx.http.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .extra_headers = &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
            .{ .name = "User-Agent", .value = "orchengine-tools" },
        },
    });
    defer req.deinit();
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    const status: u16 = @backingInt(response.head.status);
    if (status >= 300 and status < 400) {
        const location = response.head.location orelse return error.PreviewLogRedirectMissing;
        const target = try ctx.allocator.dupe(u8, location);
        if (!isSafeSignedLogRedirect(target, allow_http_redirect)) return error.PreviewLogRedirectUnsafe;
        const reply = try sendRequest(ctx, .GET, target, .{
            // Omit the default User-Agent too: std.http also emits the
            // extra one below, and the blob host rejects duplicate
            // User-Agent headers with a 400.
            .headers = .{ .authorization = .omit, .user_agent = .omit },
            .extra_headers = &.{.{ .name = "User-Agent", .value = "orchengine-tools" }},
        });
        if (reply.status != 200) {
            std.log.warn("signed job log fetch failed with HTTP status {d}", .{reply.status});
            return error.GithubHttpStatus;
        }
        return reply.body;
    }
    if (status != 200) {
        std.log.warn("job log fetch failed with HTTP status {d}", .{status});
        return error.GithubHttpStatus;
    }
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    try readResponseBody(ctx, &response, &out);
    return out.written();
}

const Field = struct { name: []const u8, value: []const u8 };

fn zulipCall(
    ctx: Ctx,
    config: Config,
    method: std.http.Method,
    path: []const u8,
    fields: []const Field,
) !Reply {
    const base = mem.trimEnd(u8, config.zulip_server, "/");
    if (base.len == 0) return error.MissingServerUrl;
    const url = try mem.concat(ctx.allocator, u8, &.{ base, "/api/v1/", path });
    const raw = try mem.concat(ctx.allocator, u8, &.{ config.zulip_email, ":", config.zulip_api_key });
    const encoded = try ctx.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    const authorization = try mem.concat(ctx.allocator, u8, &.{ "Basic ", std.base64.standard.Encoder.encode(encoded, raw) });
    const body = try encodeForm(ctx.allocator, fields);

    const reply = try request(ctx, method, url, &.{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    }, body);
    if (reply.status != 200) return error.ZulipHttpStatus;
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.ZulipInvalidJson;
    const result = stringField(parsed.value, "result") orelse return error.ZulipInvalidJson;
    if (!mem.eql(u8, result, "success")) return error.ZulipApiError;
    return reply;
}

/// Percent-encodes one form value. Keeps the unreserved characters of RFC 3986
/// and escapes everything else as `%XX`, with a space as `+`.
fn encodeForm(allocator: Allocator, fields: []const Field) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (fields, 0..) |field, index| {
        if (index > 0) try out.append(allocator, '&');
        try appendEncoded(allocator, &out, field.name);
        try out.append(allocator, '=');
        try appendEncoded(allocator, &out, field.value);
    }
    return out.toOwnedSlice(allocator);
}

fn appendEncoded(allocator: Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    for (value) |byte| {
        switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try out.append(allocator, byte),
            ' ' => try out.append(allocator, '+'),
            else => {
                const hex = "0123456789ABCDEF";
                try out.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
            },
        }
    }
}

// ---------------------------------------------------------------------------
// JSON replies are untrusted. An absent field or the wrong container type
// must not unwrap an optional or access an inactive union field.
fn jsonField(value: std.json.Value, name: []const u8) std.json.Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn jsonArray(value: std.json.Value) ?[]std.json.Value {
    return if (value == .array) value.array.items else null;
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = jsonField(value, name);
    return if (field == .string) field.string else null;
}

fn integerField(value: std.json.Value, name: []const u8) ?i64 {
    const field = jsonField(value, name);
    return if (field == .integer) field.integer else null;
}

// GitHub reads

fn listPullRequests(ctx: *Ctx, config: Config, state_name: []const u8) ![]std.json.Value {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/pulls?state={s}&sort=updated&direction=desc&per_page=100",
        .{ config.owner, config.repo, state_name },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return jsonArray(parsed.value) orelse error.GithubInvalidJson;
}

fn findPr(entries: *std.ArrayList(PrState), number: i64) ?usize {
    for (entries.items, 0..) |entry, index| {
        if (entry.number == number) return index;
    }
    return null;
}

const CheckSummary = struct { passed: i64 = 0, running: i64 = 0, failed: i64 = 0 };

fn checkSummary(ctx: *Ctx, config: Config, sha: []const u8) !CheckSummary {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/commits/{s}/check-runs?per_page=100",
        .{ config.owner, config.repo, sha },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return summarizeChecks(parsed.value);
}

fn summarizeChecks(value: std.json.Value) !CheckSummary {
    const runs = jsonArray(jsonField(value, "check_runs")) orelse return error.GithubInvalidJson;
    var summary = CheckSummary{};
    for (runs) |run| {
        const status = stringField(run, "status") orelse continue;
        if (!mem.eql(u8, status, "completed")) {
            summary.running += 1;
            continue;
        }
        const conclusion = stringField(run, "conclusion") orelse {
            summary.running += 1;
            continue;
        };
        if (mem.eql(u8, conclusion, "success") or mem.eql(u8, conclusion, "neutral") or
            mem.eql(u8, conclusion, "skipped"))
        {
            summary.passed += 1;
        } else {
            summary.failed += 1;
        }
    }
    return summary;
}

fn latestReportUrl(ctx: *Ctx, config: Config, number: i64) ![]const u8 {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/issues/{d}/comments?per_page=100",
        .{ config.owner, config.repo, number },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return latestReportFrom(jsonArray(parsed.value) orelse return error.GithubInvalidJson);
}

fn latestReportFrom(comments: []std.json.Value) []const u8 {
    var latest: []const u8 = "";
    for (comments) |comment| {
        const body = stringField(comment, "body") orelse continue;
        const marker = mem.find(u8, body, report_marker) orelse continue;
        const rest = body[marker + report_marker.len ..];
        const open = mem.find(u8, rest, "](") orelse continue;
        const after = rest[open + 2 ..];
        const close = mem.findScalar(u8, after, ')') orelse continue;
        latest = after[0..close];
    }
    return latest;
}

// ---------------------------------------------------------------------------
// Official-repo dependency preview (thalamihq/orchengine only).
//
// CI writes the deployment URL from the preview's summarize step (in the
// Changed files job since Dec 14, formerly the Dependency preview job); the
// companion module (worker_preview.zig) owns the strict parsing: which run
// belongs to this PR head, which job is the successful preview job, and
// which URL a log line may yield. This worker owns the queries, the cache,
// the GitHub comment upsert, and feeding the same URL to Zulip.

fn isOfficialRepo(owner: []const u8, repo: []const u8) bool {
    return std.ascii.eqlIgnoreCase(owner, "thalamihq") and std.ascii.eqlIgnoreCase(repo, "orchengine");
}

/// True when the PR head lives in the configured repo itself (not a fork).
fn isSameRepoHead(pr: std.json.Value, owner: []const u8, repo: []const u8) bool {
    const repo_value = jsonField(jsonField(pr, "head"), "repo");
    const full_name = stringField(repo_value, "full_name") orelse return false;
    const slash = mem.findScalar(u8, full_name, '/') orelse return false;
    return std.ascii.eqlIgnoreCase(full_name[0..slash], owner) and
        std.ascii.eqlIgnoreCase(full_name[slash + 1 ..], repo);
}

fn officialSameRepo(config: Config, pr: std.json.Value) bool {
    return isOfficialRepo(config.owner, config.repo) and isSameRepoHead(pr, config.owner, config.repo);
}

/// A GitHub head SHA is 40 hex digits; anything else is not interpolated
/// into a query URL at all.
fn isHexSha(sha: []const u8) bool {
    if (sha.len != 40) return false;
    for (sha) |char| {
        if (!std.ascii.isHex(char)) return false;
    }
    return true;
}

/// A positive cache entry matches only the exact (SHA, job ID) it came
/// from. A same-SHA rerun selects a new job ID and must not hit.
fn previewCacheMatches(entry: PrState, head_sha: []const u8, job_id: i64) bool {
    return job_id != 0 and entry.preview_job_id == job_id and
        entry.preview_url.len > 0 and mem.eql(u8, entry.preview_sha, head_sha);
}

/// The cached URL for this head, whatever job fetched it: the same-head
/// link a transient selection failure may keep showing.
fn cachedPreviewUrl(entry: PrState, current_sha: []const u8) []const u8 {
    if (previewCacheMatches(entry, current_sha, entry.preview_job_id)) return entry.preview_url;
    return "";
}

/// Select the successful preview job for the current head from the
/// latest runs/jobs. Null when there is no such job yet. This is
/// rechecked every cycle; only the log read below is cached.
fn selectPreviewJob(ctx: *Ctx, config: Config, number: i64, head_sha: []const u8) !?i64 {
    if (!isHexSha(head_sha)) return null;
    const runs_url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/actions/workflows/ci.yml/runs?event=pull_request&head_sha={s}&per_page=100",
        .{ config.owner, config.repo, head_sha },
    );
    const runs_reply = try githubGet(ctx.*, config.github_token, runs_url);
    const runs = std.json.parseFromSlice(std.json.Value, ctx.allocator, runs_reply.body, .{}) catch
        return error.GithubInvalidJson;
    const run_id = preview.runId(runs.value, number, head_sha) orelse return null;

    const jobs_url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/actions/runs/{d}/jobs?filter=latest&per_page=100",
        .{ config.owner, config.repo, run_id },
    );
    const jobs_reply = try githubGet(ctx.*, config.github_token, jobs_url);
    const jobs = std.json.parseFromSlice(std.json.Value, ctx.allocator, jobs_reply.body, .{}) catch
        return error.GithubInvalidJson;
    return preview.jobId(jobs.value);
}

fn fetchDeploymentUrlForJob(ctx: *Ctx, config: Config, job_id: i64) !?[]const u8 {
    const log_url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/actions/jobs/{d}/logs",
        .{ config.owner, config.repo, job_id },
    );
    const log = try fetchJobLogText(ctx.*, config.github_token, log_url, false);
    const url = preview.deploymentUrl(log) orelse return null;
    return if (url.len == 0) null else url;
}

fn resolvePreviewInner(ctx: *Ctx, config: Config, entry: *PrState, number: i64, head_sha: []const u8) ![]const u8 {
    // A prior successful deployment at this exact head stays current
    // until a newer same-head deployment is proven: no selected job
    // (latest missing/failed/running) or no URL in its log keeps it.
    // Exact-SHA gating in cachedPreviewUrl still suppresses it across
    // a head change.
    const job_id = (try selectPreviewJob(ctx, config, number, head_sha)) orelse return cachedPreviewUrl(entry.*, head_sha);
    if (previewCacheMatches(entry.*, head_sha, job_id)) return entry.preview_url;
    const url = (try fetchDeploymentUrlForJob(ctx, config, job_id)) orelse return cachedPreviewUrl(entry.*, head_sha);
    // Assign the cache only after every allocation succeeds, so a
    // failure cannot leave SHA/job/URL describing different attempts.
    const new_sha = try ctx.allocator.dupe(u8, head_sha);
    errdefer ctx.allocator.free(new_sha);
    const new_url = try ctx.allocator.dupe(u8, url);
    entry.preview_sha = new_sha;
    entry.preview_url = new_url;
    entry.preview_job_id = job_id;
    return entry.preview_url;
}

/// Resolve the preview URL for this head. Never fails the caller:
/// preview problems must not block review cards. Job selection runs
/// every cycle; the log is fetched only when the selected (SHA, job ID)
/// is not the cached one, and the cache is replaced only by a proven
/// newer deployment. Any failure keeps the same-head link (and hides
/// the link entirely when there is no same-head cache).
fn resolvePreview(ctx: *Ctx, config: Config, entry: *PrState, number: i64, head_sha: []const u8) []const u8 {
    return resolvePreviewInner(ctx, config, entry, number, head_sha) catch |err| {
        std.log.warn("preview lookup for PR #{d} failed ({t})", .{ number, err });
        return cachedPreviewUrl(entry.*, head_sha);
    };
}
const OwnedComment = struct {
    id: i64,
    body: []const u8,
};

/// The worker-owned preview comment, if any: our marker AND the configured
/// preview login. Old CI comments (different marker, github-actions author)
/// and every other author are never selected. If duplicates ever exist the
/// newest (highest ID) is canonical; the rest are left untouched.
fn ownedPreviewComment(comments: []const std.json.Value, preview_login: []const u8) ?OwnedComment {
    if (preview_login.len == 0) return null;
    var best: ?OwnedComment = null;
    for (comments) |comment| {
        const body = stringField(comment, "body") orelse continue;
        if (!mem.startsWith(u8, body, preview_marker)) continue;
        const login = stringField(jsonField(comment, "user"), "login") orelse continue;
        if (!std.ascii.eqlIgnoreCase(login, preview_login)) continue;
        const id = integerField(comment, "id") orelse continue;
        if (best == null or id > best.?.id) best = .{ .id = id, .body = body };
    }
    return best;
}

/// All issue comments, paginated. A failure part-way must abort extra
/// pages rather than let the caller create a duplicate from page one.
fn listAllIssueComments(ctx: *Ctx, config: Config, number: i64) ![]std.json.Value {
    var all: std.ArrayList(std.json.Value) = .empty;
    errdefer all.deinit(ctx.allocator);
    var page: i64 = 1;
    while (true) {
        const url = try ctx.allocator.print(
            "https://api.github.com/repos/{s}/{s}/issues/{d}/comments?per_page=100&page={d}",
            .{ config.owner, config.repo, number, page },
        );
        const reply = try githubGet(ctx.*, config.github_token, url);
        const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
            return error.GithubInvalidJson;
        const items = jsonArray(parsed.value) orelse return error.GithubInvalidJson;
        try all.appendSlice(ctx.allocator, items);
        if (items.len < 100) break;
        // Refuse to act on a partial list past the cap: creating from it
        // could duplicate the owned comment.
        if (page >= 20) return error.PreviewCommentPaginationLimit;
        page += 1;
    }
    return all.toOwnedSlice(ctx.allocator);
}

fn shortSha(sha: []const u8) []const u8 {
    return sha[0..@min(7, sha.len)];
}

fn previewCommentBody(allocator: Allocator, head_sha: []const u8, url: []const u8) ![]const u8 {
    if (url.len > 0) {
        return allocator.print(
            "{s}\n### Dependency report\n\n[Open the interactive report]({s}) — sign in with GitHub.\n\n<sub>Updated for {s}.</sub>",
            .{ preview_marker, url, head_sha },
        );
    }
    return allocator.print(
        "{s}\n### Dependency report\n\nPreview pending for {s} — waiting for this commit's deployment to finish. This comment will update with the report link.",
        .{ preview_marker, shortSha(head_sha) },
    );
}

const PreviewPlanAction = enum { none, create, update };

const PreviewPlan = struct {
    action: PreviewPlanAction = .none,
    body: []const u8 = "",
    comment_id: i64 = 0,
};

/// True when a comment body is a ready link stamped for this head.
fn commentIsReadyForSha(body: []const u8, allocator: Allocator, head_sha: []const u8) !bool {
    const needle = try allocator.print("Updated for {s}.", .{head_sha});
    defer allocator.free(needle);
    return mem.find(u8, body, needle) != null;
}

/// Decide the comment write for this head. A fresh URL creates or updates;
/// no URL yet only turns an existing owned comment pending (the stale
/// link comes down) and never creates a new empty comment. An identical
/// body is a no-op, which keeps polls idempotent.
fn planPreviewComment(allocator: Allocator, head_sha: []const u8, url: []const u8, owned: ?OwnedComment) !PreviewPlan {
    if (url.len == 0 and owned == null) return .{};
    const desired = try previewCommentBody(allocator, head_sha, url);
    errdefer allocator.free(desired);
    if (owned) |existing| {
        if (mem.eql(u8, existing.body, desired)) {
            allocator.free(desired);
            return .{};
        }
        // No fresh URL at this same head (e.g. a transient lookup miss)
        // must not downgrade a ready comment for this head to pending;
        // pending is for when the head has actually moved.
        if (url.len == 0 and try commentIsReadyForSha(existing.body, allocator, head_sha)) {
            allocator.free(desired);
            return .{};
        }
        return .{ .action = .update, .body = desired, .comment_id = existing.id };
    }
    return .{ .action = .create, .body = desired };
}

fn liveHeadSha(ctx: *Ctx, config: Config, number: i64) ![]const u8 {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/pulls/{d}",
        .{ config.owner, config.repo, number },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return stringField(jsonField(parsed.value, "head"), "sha") orelse error.GithubInvalidJson;
}

const CommentPayload = struct { body: []const u8 };

fn commentPayloadJson(allocator: Allocator, body: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(CommentPayload{ .body = body }, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// Prove the write token really authenticates as the configured login.
/// If it authenticates as anyone else, owned-comment selection by that
/// login would never match what the token posts, and every cycle would
/// create another duplicate. Writes are refused on any mismatch.
fn validatePreviewIdentity(ctx: *Ctx, config: Config) !void {
    const reply = try githubGet(ctx.*, config.preview_token, "https://api.github.com/user");
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    const login = stringField(parsed.value, "login") orelse return error.PreviewIdentityInvalid;
    if (!std.ascii.eqlIgnoreCase(login, config.preview_login)) return error.PreviewLoginMismatch;
}

fn publishPreviewCommentInner(ctx: *Ctx, config: Config, number: i64, head_sha: []const u8, url: []const u8) !void {
    if (!config.preview_writes) return;
    try validatePreviewIdentity(ctx, config);
    const comments = try listAllIssueComments(ctx, config, number);
    const plan = try planPreviewComment(ctx.allocator, head_sha, url, ownedPreviewComment(comments, config.preview_login));
    if (plan.action == .none) return;
    const live_sha = try liveHeadSha(ctx, config, number);
    if (!mem.eql(u8, live_sha, head_sha)) {
        std.log.info("PR #{d} head moved during preview publish; skipping stale comment write", .{number});
        return;
    }
    const payload = try commentPayloadJson(ctx.allocator, plan.body);
    const comment_url = if (plan.action == .create)
        try ctx.allocator.print("https://api.github.com/repos/{s}/{s}/issues/{d}/comments", .{ config.owner, config.repo, number })
    else
        try ctx.allocator.print("https://api.github.com/repos/{s}/{s}/issues/comments/{d}", .{ config.owner, config.repo, plan.comment_id });
    const method: std.http.Method = if (plan.action == .create) .POST else .PATCH;
    _ = try githubWrite(ctx.*, config.preview_token, method, comment_url, payload);
    std.log.info("preview comment for PR #{d} updated ({s})", .{ number, @tagName(plan.action) });
}

/// Publish the worker-owned comment for the current head, fail-soft:
/// the single wrapper for the error-returning inner path. Only the
/// configured preview login's own marked comment is ever touched (see
/// ownedPreviewComment), pages are exhausted before any create, the
/// token identity is validated first, and the live head is rechecked
/// immediately before a write that would change the comment.
fn publishPreviewComment(ctx: *Ctx, config: Config, number: i64, head_sha: []const u8, url: []const u8) void {
    publishPreviewCommentInner(ctx, config, number, head_sha, url) catch |err| {
        std.log.warn("preview comment for PR #{d} failed ({t}); Zulip card unaffected", .{ number, err });
    };
}

const ReviewState = enum {
    waiting,
    changes_requested,
    approved,

    fn label(self: ReviewState) []const u8 {
        return switch (self) {
            .waiting => "waiting",
            .changes_requested => "changes_requested",
            .approved => "approved",
        };
    }
};

const ReviewSummary = struct {
    state: ReviewState = .waiting,
    /// Human whose latest review produced `state`.
    actor: []const u8 = "",
};

const Review = struct {
    login: []const u8,
    state: []const u8,
    id: i64,
};

fn isBotUser(login: []const u8, kind: ?[]const u8) bool {
    if (kind) |value| {
        if (mem.eql(u8, value, "Bot")) return true;
    }
    return mem.endsWith(u8, login, "[bot]");
}

/// Latest review per human reviewer. Bots are ignored: their findings belong on
/// the card or on GitHub, never in the channel as a separate message.
fn humanReviews(allocator: Allocator, reviews: []std.json.Value) ![]Review {
    var out: std.ArrayList(Review) = .empty;
    errdefer out.deinit(allocator);
    for (reviews) |value| {
        const user = jsonField(value, "user");
        const login = stringField(user, "login") orelse continue;
        if (isBotUser(login, stringField(user, "type"))) continue;
        const state = stringField(value, "state") orelse continue;
        if (!mem.eql(u8, state, "APPROVED") and
            !mem.eql(u8, state, "CHANGES_REQUESTED") and
            !mem.eql(u8, state, "COMMENTED") and
            !mem.eql(u8, state, "DISMISSED")) continue;
        const id = integerField(value, "id") orelse continue;
        var replaced = false;
        for (out.items) |*existing| {
            if (!mem.eql(u8, existing.login, login)) continue;
            if (id >= existing.id) existing.* = .{ .login = login, .state = state, .id = id };
            replaced = true;
            break;
        }
        if (!replaced) try out.append(allocator, .{ .login = login, .state = state, .id = id });
    }
    return out.toOwnedSlice(allocator);
}

fn reviewSummary(reviews: []const Review) ReviewSummary {
    var summary = ReviewSummary{};
    var best_id: i64 = -1;
    for (reviews) |review| {
        if (mem.eql(u8, review.state, "CHANGES_REQUESTED")) {
            if (summary.state != .changes_requested or review.id > best_id) {
                best_id = review.id;
                summary = .{ .state = .changes_requested, .actor = review.login };
            }
            continue;
        }
        if (mem.eql(u8, review.state, "APPROVED") and summary.state != .changes_requested) {
            if (review.id > best_id) {
                best_id = review.id;
                summary = .{ .state = .approved, .actor = review.login };
            }
        }
    }
    return summary;
}

fn fetchReviews(ctx: *Ctx, config: Config, number: i64) ![]Review {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/pulls/{d}/reviews?per_page=100",
        .{ config.owner, config.repo, number },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return humanReviews(ctx.allocator, jsonArray(parsed.value) orelse return error.GithubInvalidJson);
}

/// Comma-separated logins of the humans currently asked to review.
fn requestedReviewers(allocator: Allocator, pr: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const reviewers = jsonArray(jsonField(pr, "requested_reviewers")) orelse return out.toOwnedSlice(allocator);
    for (reviewers) |reviewer| {
        const login = stringField(reviewer, "login") orelse continue;
        if (isBotUser(login, stringField(reviewer, "type"))) continue;
        if (out.items.len > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, login);
    }
    return out.toOwnedSlice(allocator);
}

/// Logins in `current` that were not in `previous`, comma-separated.
fn newRequested(allocator: Allocator, current: []const u8, previous: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = mem.splitScalar(u8, current, ',');
    while (it.next()) |login| {
        if (login.len == 0) continue;
        if (containsLogin(previous, login)) continue;
        if (out.items.len > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, login);
    }
    return out.toOwnedSlice(allocator);
}

fn containsLogin(list: []const u8, login: []const u8) bool {
    var it = mem.splitScalar(u8, list, ',');
    while (it.next()) |candidate| {
        if (mem.eql(u8, candidate, login)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Sync

/// Read-only smoke mode (`--preview-dry-run --pr N`): resolve the preview
/// for one PR's live head and report the GitHub comment that would be
/// written. No state file, no Zulip calls, no GitHub writes.
fn runPreviewDryRun(client: *std.http.Client, config: Config, init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ctx = Ctx{ .allocator = allocator, .http = client };
    const number = config.preview_pr;
    const writeOutput = struct {
        fn write(io: std.Io, text: []const u8) !void {
            try std.Io.File.writeStreamingAll(.stdout(), io, text);
        }
    }.write;

    const pr_url = try allocator.print("https://api.github.com/repos/{s}/{s}/pulls/{d}", .{ config.owner, config.repo, number });
    const pr_reply = try githubGet(ctx, config.github_token, pr_url);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, pr_reply.body, .{}) catch
        return error.GithubInvalidJson;
    const head_sha = stringField(jsonField(parsed.value, "head"), "sha") orelse
        return error.InvalidPullRequestHead;
    try writeOutput(init.io, try allocator.print("PR #{d} head {s}\n", .{ number, head_sha }));

    if (!officialSameRepo(config, parsed.value)) {
        try writeOutput(init.io, "not a same-repo thalamihq/orchengine PR head; official preview does not apply\n");
        return;
    }

    const selected_job = try selectPreviewJob(&ctx, config, number, head_sha);
    const preview_url = if (selected_job) |job_id| (try fetchDeploymentUrlForJob(&ctx, config, job_id)) orelse "" else "";
    if (selected_job) |job_id| {
        if (preview_url.len > 0) {
            try writeOutput(init.io, try allocator.print("preview job {d}: {s}\n", .{ job_id, preview_url }));
        } else {
            try writeOutput(init.io, try allocator.print("preview job {d} finished without a deployment url in its log\n", .{job_id}));
        }
    } else {
        try writeOutput(init.io, "no finished preview deployment for this head yet\n");
    }

    if (!config.preview_writes) {
        try writeOutput(init.io, "preview writes not configured (GITHUB_PREVIEW_TOKEN + GITHUB_PREVIEW_LOGIN); no GitHub comment would be written\n");
        if (preview_url.len > 0) {
            try writeOutput(init.io, try allocator.print("Zulip card would link: Dependency report: [open]({s})\n", .{preview_url}));
        }
    } else if (validatePreviewIdentity(&ctx, config)) |_| {
        const comments = try listAllIssueComments(&ctx, config, number);
        const owned = ownedPreviewComment(comments, config.preview_login);
        const plan = try planPreviewComment(allocator, head_sha, preview_url, owned);
        switch (plan.action) {
            .none => try writeOutput(init.io, "GitHub comment is already up to date; no write would be made\n"),
            .create => try writeOutput(init.io, try allocator.print("would create the worker-owned comment:\n{s}\n", .{plan.body})),
            .update => try writeOutput(init.io, try allocator.print("would update owned comment {d}:\n{s}\n", .{ plan.comment_id, plan.body })),
        }
    } else |err| {
        try writeOutput(init.io, try allocator.print("write token identity check failed ({t}); no GitHub comment would be written\n", .{err}));
    }
    try writeOutput(init.io, "dry run: no GitHub writes and no Zulip calls made\n");
}

fn syncPr(ctx: *Ctx, config: Config, entries: *std.ArrayList(PrState), pr: std.json.Value) !void {
    const number = integerField(pr, "number") orelse return error.InvalidPullRequestNumber;
    const title = stringField(pr, "title") orelse return error.InvalidPullRequestTitle;
    const url = stringField(pr, "html_url") orelse return error.InvalidPullRequestUrl;
    const sha = stringField(jsonField(pr, "head"), "sha") orelse return error.InvalidPullRequestHead;

    const index = findPr(entries, number) orelse blk: {
        try entries.append(ctx.allocator, .{ .number = number });
        break :blk entries.items.len - 1;
    };
    const entry = &entries.items[index];

    const topic = try ctx.allocator.print("{s} / PR #{d} {s}", .{ config.repo, number, title });
    const previous_topic = entry.topic;
    const rename = !mem.eql(u8, previous_topic, topic);
    entry.topic = topic;
    var topic_applied = false;
    errdefer if (!topic_applied) {
        entry.topic = previous_topic;
    };

    if (entry.archived) {
        // The PR reopened after being archived: move its topic back to
        // the main channel before anything edits the card again.
        try moveTopic(ctx, config, entry, config.channel, entry.topic);
        entry.archived = false;
        entry.resolved = false;
        topic_applied = true;
    }

    if (entry.resolved) {
        try renameTopic(ctx, config, entry, entry.topic);
        entry.resolved = false;
        topic_applied = true;
    }

    const requested = try requestedReviewers(ctx.allocator, pr);
    const draft_value = jsonField(pr, "draft");
    const draft = draft_value == .bool and draft_value.bool;
    if (draft) {
        // Drafts stay card-less in Zulip, but a same-repo official draft
        // still gets its GitHub preview comment. Fail-soft inside both.
        if (officialSameRepo(config, pr) and config.preview_writes) {
            const preview_url = resolvePreview(ctx, config, entry, number, sha);
            publishPreviewComment(ctx, config, number, sha, preview_url);
        }
        if (entry.status_message_id != null) {
            const card = try ctx.allocator.print("**[#{d} · {s}]({s})**\nDraft", .{ number, title, url });
            try ensureCard(ctx, config, entry, card, rename);
        }
        entry.review = "draft";
        entry.requested = try ctx.allocator.dupe(u8, requested);
        return;
    }

    const checks = try checkSummary(ctx, config, sha);
    const reviews = try fetchReviews(ctx, config, number);
    const summary = reviewSummary(reviews);
    // Official same-repo PRs resolve the preview from CI directly (the
    // old CI comment no longer exists there, and any historical one is
    // stale). Other repos keep the legacy comment-reading behaviour.
    const official = officialSameRepo(config, pr);
    const report = if (official)
        resolvePreview(ctx, config, entry, number, sha)
    else if (isOfficialRepo(config.owner, config.repo))
        "" // Official-repo fork head: no legacy CI comment, it would be stale.
    else
        try latestReportUrl(ctx, config, number);
    const card = try buildCard(ctx.allocator, .{
        .number = number,
        .title = title,
        .url = url,
        .summary = summary,
        .checks = checks,
        .report = report,
    });

    const was_ready = entry.status_message_id != null and entry.review.len > 0;
    const previous_review = entry.review;

    try ensureCard(ctx, config, entry, card, rename);
    topic_applied = true;

    // The Zulip card is updated first; the routine GitHub comment
    // publish follows it and is fail-soft inside, so it cannot delay
    // or break the card.
    if (official) publishPreviewComment(ctx, config, number, sha, report);

    if (was_ready and summary.state == .changes_requested and
        !mem.eql(u8, previous_review, "changes_requested"))
    {
        const text = try ctx.allocator.print(
            "**@{s} requested changes** on [#{d}]({s}).",
            .{ summary.actor, number, url },
        );
        _ = try send(ctx, config, entry, text);
    }

    entry.review = summary.state.label();

    const added = try newRequested(ctx.allocator, requested, entry.requested);
    if (was_ready and added.len > 0) {
        const text = try ctx.allocator.print(
            "**Review requested from @{s}** on [#{d}]({s}).",
            .{ added, number, url },
        );
        _ = try send(ctx, config, entry, text);
    }

    entry.requested = requested;
}

const CardInput = struct {
    number: i64,
    title: []const u8,
    url: []const u8,
    summary: ReviewSummary,
    checks: CheckSummary,
    report: []const u8,
};

fn buildCard(allocator: Allocator, input: CardInput) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print("**[#{d} · {s}]({s})**\n", .{ input.number, input.title, input.url });
    switch (input.summary.state) {
        .waiting => try out.writer.writeAll("Needs review"),
        .changes_requested => try out.writer.print("Changes requested by @{s}", .{input.summary.actor}),
        .approved => try out.writer.print("Approved by @{s}", .{input.summary.actor}),
    }
    try out.writer.writeAll(" · ");
    if (input.checks.failed > 0) {
        try out.writer.print("CI failing ({d} failed, {d} passed", .{ input.checks.failed, input.checks.passed });
        if (input.checks.running > 0) try out.writer.print(", {d} running", .{input.checks.running});
        try out.writer.writeByte(')');
    } else if (input.checks.running > 0) {
        try out.writer.print("CI running ({d} passed, {d} running)", .{ input.checks.passed, input.checks.running });
    } else if (input.checks.passed > 0) {
        try out.writer.print("CI passing ({d} checks)", .{input.checks.passed});
    } else {
        try out.writer.writeAll("No CI yet");
    }
    if (input.report.len > 0) {
        try out.writer.print("\nDependency report: [open]({s})", .{input.report});
    }
    return out.toOwnedSlice();
}

fn ensureCard(ctx: *Ctx, config: Config, entry: *PrState, card: []const u8, rename: bool) !void {
    if (!rename and entry.status_message_id != null and mem.eql(u8, entry.card, card)) return;

    if (entry.status_message_id) |id| {
        var fields: [3]Field = undefined;
        var count: usize = 0;
        fields[count] = .{ .name = "content", .value = card };
        count += 1;
        if (rename) {
            fields[count] = .{ .name = "topic", .value = entry.topic };
            fields[count + 1] = .{ .name = "propagate_mode", .value = "change_all" };
            count += 2;
        }
        const path = try ctx.allocator.print("messages/{d}", .{id});
        if (zulipCall(ctx.*, config, .PATCH, path, fields[0..count])) |_| {
            entry.card = try ctx.allocator.dupe(u8, card);
            return;
        } else |err| switch (err) {
            // The edit window expired or the message is gone; the replacement
            // below becomes the current card.
            error.ZulipApiError, error.ZulipHttpStatus => {},
            else => return err,
        }
    }
    const sent = try send(ctx, config, entry, card);
    entry.status_message_id = sent;
    entry.card = try ctx.allocator.dupe(u8, card);
}

fn renameTopic(ctx: *Ctx, config: Config, entry: *PrState, topic: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const path = try ctx.allocator.print("messages/{d}", .{id});
    _ = try zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "topic", .value = topic },
        .{ .name = "propagate_mode", .value = "change_all" },
    });
}

fn send(ctx: *Ctx, config: Config, entry: *PrState, content: []const u8) !i64 {
    const reply = try zulipCall(ctx.*, config, .POST, "messages", &.{
        .{ .name = "type", .value = "stream" },
        .{ .name = "to", .value = config.channel },
        .{ .name = "topic", .value = entry.topic },
        .{ .name = "content", .value = content },
    });
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.ZulipInvalidJson;
    return integerField(parsed.value, "id") orelse error.ZulipInvalidJson;
}

fn settleClosed(ctx: *Ctx, config: Config, entry: *PrState, closed: []std.json.Value) !void {
    const index = findPrValue(closed, entry.number) orelse return;
    const pr = closed[index];
    const merged = stringField(pr, "merged_at") != null;
    if (entry.resolved) return;
    if (entry.status_message_id == null) return;
    const final = if (merged) "Merged" else "Closed without merge";
    const card = try ctx.allocator.print("**[#{d}]({s})**\n{s}", .{
        entry.number,
        stringField(pr, "html_url") orelse return error.InvalidPullRequestUrl,
        final,
    });
    const resolved = try resolvedTopicName(ctx.allocator, entry.topic);
    try renameTopic(ctx, config, entry, resolved);
    editCard(ctx, config, entry, card) catch |err| switch (err) {
        // The final card is cosmetic; the resolved topic still says it merged.
        error.ZulipApiError, error.ZulipHttpStatus => {},
        else => return err,
    };
    entry.resolved = true;
    entry.review = "closed";
}

fn resolvedTopicName(allocator: Allocator, topic: []const u8) ![]const u8 {
    if (mem.startsWith(u8, topic, "✔ ")) return allocator.dupe(u8, topic);
    return allocator.print("✔ {s}", .{topic});
}

fn archiveResolvedTopic(ctx: *Ctx, config: Config, entry: *PrState) !void {
    if (config.archive_channel.len == 0 or entry.archived) return;
    const resolved = try resolvedTopicName(ctx.allocator, entry.topic);
    try moveTopic(ctx, config, entry, config.archive_channel, resolved);
    entry.archived = true;
}

/// Moves the entry's whole topic to another channel by resolving the
/// channel name to its ID through the bot's own subscriptions.
fn moveTopic(ctx: *Ctx, config: Config, entry: *PrState, target_channel: []const u8, topic: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const stream_id = try streamIdByName(ctx, config, target_channel);
    const path = try ctx.allocator.print("messages/{d}", .{id});
    const stream_field = try ctx.allocator.print("{d}", .{stream_id});
    _ = try zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "stream_id", .value = stream_field },
        .{ .name = "topic", .value = topic },
        .{ .name = "propagate_mode", .value = "change_all" },
    });
}

fn streamIdByName(ctx: *Ctx, config: Config, name: []const u8) !i64 {
    const reply = try zulipCall(ctx.*, config, .GET, "users/me/subscriptions", &.{});
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.ZulipInvalidJson;
    const subs = jsonArray(jsonField(parsed.value, "subscriptions")) orelse return error.ZulipInvalidJson;
    for (subs) |sub| {
        const sub_name = stringField(sub, "name") orelse continue;
        if (mem.eql(u8, sub_name, name)) {
            return integerField(sub, "stream_id") orelse error.ZulipInvalidJson;
        }
    }
    return error.ZulipApiError;
}

fn editCard(ctx: *Ctx, config: Config, entry: *PrState, card: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const path = try ctx.allocator.print("messages/{d}", .{id});
    _ = try zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "content", .value = card },
    });
    entry.card = try ctx.allocator.dupe(u8, card);
}

fn findPrValue(values: []std.json.Value, number: i64) ?usize {
    for (values, 0..) |value, index| {
        const candidate = integerField(value, "number") orelse continue;
        if (candidate == number) return index;
    }
    return null;
}

// ---------------------------------------------------------------------------
// State

fn loadState(allocator: Allocator, io: std.Io, path: []const u8) !State {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    const parsed = std.json.parseFromSlice(State, allocator, bytes, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidState;
    return parsed.value;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: State) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(state, .{}, &out.writer);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, out.written());
    try file.file.sync(io);
    try file.replace(io);
}

// ---------------------------------------------------------------------------
// Tests

test "percent-encodes every reserved byte" {
    const fields = [_]Field{.{ .name = "a b", .value = "ü&=" }};
    const encoded = try encodeForm(std.testing.allocator, &fields);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("a+b=%C3%BC%26%3D", encoded);
}

test "extracts the latest report link from marked comments" {
    const body =
        \\[{"body":"no marker https://x"},
        \\ {"body":"<!-- zigdepends-preview --> [Open](https://a.example/report.html)"},
        \\ {"body":"<!-- zigdepends-preview --> [Open](https://b.example/report.html) more"}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "https://b.example/report.html",
        latestReportFrom(parsed.value.array.items),
    );
}

test "keeps the newest review per human and drops bots" {
    const body =
        \\[{"id":1,"state":"COMMENTED","user":{"login":"alice","type":"User"}},
        \\ {"id":2,"state":"CHANGES_REQUESTED","user":{"login":"alice","type":"User"}},
        \\ {"id":3,"state":"APPROVED","user":{"login":"bob","type":"User"}},
        \\ {"id":4,"state":"CHANGES_REQUESTED","user":{"login":"reviewer[bot]","type":"Bot"}},
        \\ {"id":5,"state":"CHANGES_REQUESTED","user":{"login":"ci","type":"Bot"}}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const reviews = try humanReviews(std.testing.allocator, parsed.value.array.items);
    defer std.testing.allocator.free(reviews);

    try std.testing.expectEqual(@as(usize, 2), reviews.len);
    const summary = reviewSummary(reviews);
    try std.testing.expectEqual(ReviewState.changes_requested, summary.state);
    try std.testing.expectEqualStrings("alice", summary.actor);
}

test "an approval wins when no human still requests changes" {
    const body =
        \\[{"id":3,"state":"APPROVED","user":{"login":"bob","type":"User"}},
        \\ {"id":4,"state":"DISMISSED","user":{"login":"alice","type":"User"}}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const reviews = try humanReviews(std.testing.allocator, parsed.value.array.items);
    defer std.testing.allocator.free(reviews);

    const summary = reviewSummary(reviews);
    try std.testing.expectEqual(ReviewState.approved, summary.state);
    try std.testing.expectEqualStrings("bob", summary.actor);
}

test "lists only newly requested human reviewers" {
    const added = try newRequested(std.testing.allocator, "alice,bob", "alice");
    defer std.testing.allocator.free(added);
    try std.testing.expectEqualStrings("bob", added);

    const none = try newRequested(std.testing.allocator, "alice", "alice");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("", none);
}

test "a card is one link line plus state and CI" {
    const card = try buildCard(std.testing.allocator, .{
        .number = 678,
        .title = "GitHub + Zulip integrations",
        .url = "https://github.com/thalamihq/orchengine/pull/678",
        .summary = .{ .state = .changes_requested, .actor = "alice" },
        .checks = .{ .passed = 3, .failed = 2 },
        .report = "",
    });
    defer std.testing.allocator.free(card);
    try std.testing.expectEqualStrings(
        "**[#678 · GitHub + Zulip integrations](https://github.com/thalamihq/orchengine/pull/678)**\n" ++
            "Changes requested by @alice · CI failing (2 failed, 3 passed)",
        card,
    );
}

test "an old state file still loads" {
    const old =
        \\{"prs":[{"number":7,"topic":"orchengine / PR #7 x","status_message_id":12,
        \\"last_status":"**PR #7** · open","last_report_url":"https://a.example","resolved":false}]}
    ;
    const parsed = try std.json.parseFromSlice(State, std.testing.allocator, old, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.prs.len);
    try std.testing.expectEqual(@as(i64, 12), parsed.value.prs[0].status_message_id.?);
    try std.testing.expectEqualStrings("", parsed.value.prs[0].card);
    try std.testing.expect(!parsed.value.prs[0].archived);
}

test "resolvedTopicName prefixes exactly once" {
    const plain = try resolvedTopicName(std.testing.allocator, "orchengine / PR #7 x");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("✔ orchengine / PR #7 x", plain);

    const already = try resolvedTopicName(std.testing.allocator, plain);
    defer std.testing.allocator.free(already);
    try std.testing.expectEqualStrings("✔ orchengine / PR #7 x", already);
}

test "invalid PR fields return errors before changing state" {
    const cases = .{
        .{ "null", error.InvalidPullRequestNumber },
        .{ "{\"number\":1}", error.InvalidPullRequestTitle },
        .{ "{\"number\":1,\"title\":\"PR\",\"html_url\":null}", error.InvalidPullRequestUrl },
        .{ "{\"number\":1,\"title\":\"PR\",\"html_url\":\"https://example.test\"}", error.InvalidPullRequestHead },
        .{ "{\"number\":1,\"title\":\"PR\",\"html_url\":\"https://example.test\",\"head\":null}", error.InvalidPullRequestHead },
        .{ "{\"number\":1,\"title\":\"PR\",\"html_url\":\"https://example.test\",\"head\":{}}", error.InvalidPullRequestHead },
    };
    var entries: std.ArrayList(PrState) = .empty;
    defer entries.deinit(std.testing.allocator);
    var ctx: Ctx = .{ .allocator = std.testing.allocator, .http = undefined };
    inline for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case[0], .{});
        defer parsed.deinit();
        try std.testing.expectError(case[1], syncPr(&ctx, undefined, &entries, parsed.value));
    }
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "checks tolerate null conclusions and reject invalid response envelopes" {
    const input =
        \\{"check_runs":[null,{"status":"completed","conclusion":null},
        \\{"status":"completed","conclusion":"failure"},{"status":"in_progress"}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, input, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(CheckSummary{ .running = 2, .failed = 1 }, try summarizeChecks(parsed.value));
    try std.testing.expectError(error.GithubInvalidJson, summarizeChecks(.null));
}

test "older changes request wins regardless of review order" {
    const reviews = [_]Review{
        .{ .id = 8, .login = "bob", .state = "APPROVED" },
        .{ .id = 7, .login = "alice", .state = "CHANGES_REQUESTED" },
    };
    try std.testing.expectEqual(ReviewState.changes_requested, reviewSummary(&reviews).state);
}

test "null review users and comment records do not mask valid results" {
    const input =
        \\[null,{"id":5,"state":"APPROVED","user":null},
        \\{"id":6,"state":"APPROVED","user":{"login":"alice"}},
        \\{"body":"<!-- zigdepends-preview --> [Open](https://a.example/report.html)"}]
    ;
    const parsed = try std.json.parseFromSlice([]std.json.Value, std.testing.allocator, input, .{});
    defer parsed.deinit();
    const reviews = try humanReviews(std.testing.allocator, parsed.value);
    defer std.testing.allocator.free(reviews);
    try std.testing.expectEqual(@as(usize, 1), reviews.len);
    try std.testing.expectEqualStrings("alice", reviews[0].login);
    try std.testing.expectEqualStrings("https://a.example/report.html", latestReportFrom(parsed.value));
}

test "state survives replacement and still rejects corrupt JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try allocator.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});

    var entries = [_]PrState{.{ .number = 12, .status_message_id = 47 }};
    try saveState(allocator, io, path, .{ .prs = &entries });
    entries[0].resolved = true;
    try saveState(allocator, io, path, .{ .prs = &entries });

    const loaded = try loadState(allocator, io, path);
    try std.testing.expectEqual(@as(?i64, 47), loaded.prs[0].status_message_id);
    try std.testing.expect(loaded.prs[0].resolved);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{" });
    try std.testing.expectError(error.InvalidState, loadState(allocator, io, path));
}
test "preview writes need token and login together" {
    try std.testing.expectEqual(false, try previewWritesEnabled("", ""));
    try std.testing.expectEqual(true, try previewWritesEnabled("tok", "worker-bot"));
    try std.testing.expectError(error.IncompletePreviewConfig, previewWritesEnabled("tok", ""));
    try std.testing.expectError(error.IncompletePreviewConfig, previewWritesEnabled("", "worker-bot"));
}

test "cached preview url hides when the head moves" {
    const entry = PrState{ .number = 1, .preview_sha = "abc1234", .preview_job_id = 9, .preview_url = "https://a.example/report.html" };
    try std.testing.expectEqualStrings("https://a.example/report.html", cachedPreviewUrl(entry, "abc1234"));
    try std.testing.expectEqualStrings("", cachedPreviewUrl(entry, "def5678"));
    const no_job = PrState{ .number = 1, .preview_sha = "abc1234", .preview_url = "https://a.example/report.html" };
    try std.testing.expectEqualStrings("", cachedPreviewUrl(no_job, "abc1234"));
    // The log-skip match is exact: a same-SHA rerun (new job) must miss.
    try std.testing.expect(previewCacheMatches(entry, "abc1234", 9));
    try std.testing.expect(!previewCacheMatches(entry, "abc1234", 10));
    try std.testing.expect(!previewCacheMatches(entry, "def5678", 9));
    try std.testing.expect(!previewCacheMatches(entry, "abc1234", 0));
}

test "only a 40-hex digest is interpolated as a head sha" {
    try std.testing.expect(isHexSha("0123456789abcdef0123456789abcdef01234567"));
    try std.testing.expect(!isHexSha("abc1234"));
    try std.testing.expect(!isHexSha("0123456789abcdef0123456789abcdef0123456z"));
    try std.testing.expect(!isHexSha(""));
}

test "official preview needs the official repo and a same-repo head" {
    const config = Config{ .github_token = "t", .zulip_server = "", .zulip_email = "", .zulip_api_key = "", .owner = "thalamihq", .repo = "orchengine", .channel = "", .state_path = "" };
    const same = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"head\":{\"repo\":{\"full_name\":\"thalamihq/orchengine\"}}}", .{});
    defer same.deinit();
    try std.testing.expect(officialSameRepo(config, same.value));

    const fork = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"head\":{\"repo\":{\"full_name\":\"someone/orchengine\"}}}", .{});
    defer fork.deinit();
    try std.testing.expect(!officialSameRepo(config, fork.value));

    const gone = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"head\":{\"repo\":null}}", .{});
    defer gone.deinit();
    try std.testing.expect(!officialSameRepo(config, gone.value));

    var other = config;
    other.repo = "orchengine-tools";
    try std.testing.expect(!officialSameRepo(other, same.value));
}

test "owned preview comment selection ignores old CI and other authors" {
    const input =
        \\[{"id":1,"body":"<!-- zigdepends-preview --> [Open](https://old.example/report.html)","user":{"login":"github-actions[bot]","type":"Bot"}},
        \\ {"id":2,"body":"<!-- orchengine-worker-preview --> mine","user":{"login":"other-person"}},
        \\ {"id":3,"body":"<!-- orchengine-worker-preview --> first","user":{"login":"preview-bot"}},
        \\ {"id":4,"body":"<!-- orchengine-worker-preview --> newest","user":{"login":"Preview-Bot"}},
        \\ {"id":5,"body":"no marker","user":{"login":"preview-bot"}},
        \\ {"id":6,"body":"<!-- orchengine-worker-preview --> no user","user":null},
        \\ {"id":7,"body":"see <!-- orchengine-worker-preview --> quoted, not owned","user":{"login":"preview-bot"}},
        \\ null]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, input, .{});
    defer parsed.deinit();
    const owned = ownedPreviewComment(parsed.value.array.items, "preview-bot").?;
    try std.testing.expectEqual(@as(i64, 4), owned.id);
    try std.testing.expectEqualStrings("<!-- orchengine-worker-preview --> newest", owned.body);
    try std.testing.expect(ownedPreviewComment(parsed.value.array.items, "") == null);
    try std.testing.expect(ownedPreviewComment(parsed.value.array.items, "nobody") == null);
}

test "preview comment plan creates fresh, updates pending, and stays idempotent" {
    const allocator = std.testing.allocator;
    const sha = "abc1234deadbeef";
    const url = "https://a.example/report.html";

    const pending_none = try planPreviewComment(allocator, sha, "", null);
    defer allocator.free(pending_none.body);
    try std.testing.expectEqual(PreviewPlanAction.none, pending_none.action);

    const stale = try previewCommentBody(allocator, "old9999x", url);
    defer allocator.free(stale);
    const pending = try planPreviewComment(allocator, sha, "", .{ .id = 7, .body = stale });
    defer allocator.free(pending.body);
    try std.testing.expectEqual(PreviewPlanAction.update, pending.action);
    try std.testing.expectEqual(@as(i64, 7), pending.comment_id);
    try std.testing.expect(mem.find(u8, pending.body, "pending") != null);
    try std.testing.expect(mem.find(u8, pending.body, url) == null);

    // No fresh URL but the owned comment is already ready for this head:
    // keep it (a transient miss must not flip it back to pending).
    const ready_same_head = try previewCommentBody(allocator, sha, url);
    defer allocator.free(ready_same_head);
    const keep = try planPreviewComment(allocator, sha, "", .{ .id = 11, .body = ready_same_head });
    defer allocator.free(keep.body);
    try std.testing.expectEqual(PreviewPlanAction.none, keep.action);

    const create = try planPreviewComment(allocator, sha, url, null);
    defer allocator.free(create.body);
    try std.testing.expectEqual(PreviewPlanAction.create, create.action);
    try std.testing.expect(mem.find(u8, create.body, url) != null);
    // The ready stamp carries the full SHA, not a 7-char prefix.
    try std.testing.expect(mem.find(u8, create.body, sha) != null);

    const steady = try planPreviewComment(allocator, sha, url, .{ .id = 9, .body = create.body });
    defer allocator.free(steady.body);
    try std.testing.expectEqual(PreviewPlanAction.none, steady.action);

    const moved = try planPreviewComment(allocator, sha, "https://b.example/report.html", .{ .id = 9, .body = create.body });
    defer allocator.free(moved.body);
    try std.testing.expectEqual(PreviewPlanAction.update, moved.action);
    try std.testing.expectEqual(@as(i64, 9), moved.comment_id);
}

test "signed log redirect targets are https GitHub Actions blob hosts only" {
    try std.testing.expect(isSafeSignedLogRedirect("https://productionresultssa18.blob.core.windows.net/logs?sig=x", false));
    try std.testing.expect(isSafeSignedLogRedirect("https://pipelines.actions.githubusercontent.com/dl", false));
    try std.testing.expect(!isSafeSignedLogRedirect("http://productionresultssa18.blob.core.windows.net/logs", false));
    try std.testing.expect(!isSafeSignedLogRedirect("https://evil.example/logs", false));
    try std.testing.expect(!isSafeSignedLogRedirect("https://user@productionresultssa18.blob.core.windows.net/logs", false));
    try std.testing.expect(!isSafeSignedLogRedirect("/relative/logs", false));
    try std.testing.expect(isSafeSignedLogRedirect("http://127.0.0.1:9999/blob/log.txt", true));
}

// Loopback mock for fetchJobLogText: the first (authenticated) request
// must carry the bearer token, the signed redirect follow-up must not.
const MockLogServer = struct {
    server: std.Io.net.Server,
    redirect_response: []const u8,
    log_response: []const u8,
    first_buf: [8192]u8 = @splat(0),
    first_len: usize = 0,
    second_buf: [8192]u8 = @splat(0),
    second_len: usize = 0,
    count: usize = 0,
};

fn mockReadRequest(io: std.Io, stream: std.Io.net.Stream, buf: []u8) usize {
    var total: usize = 0;
    while (total < buf.len) {
        var data = [_][]u8{buf[total..]};
        const n = stream.read(io, data[0..]) catch break;
        if (n == 0) break;
        total += n;
        if (mem.find(u8, buf[0..total], "\r\n\r\n") != null) break;
    }
    return total;
}

fn mockLogServe(mock: *MockLogServer) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var stream = mock.server.accept(io) catch return;
    defer stream.close(io);
    mock.count = 1;
    mock.first_len = mockReadRequest(io, stream, &mock.first_buf);
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(mock.redirect_response) catch return;
    writer.interface.flush() catch return;
    // The redirect response was already flushed above, so a failed
    // shutdown only means the peer left early. Log it and fall through
    // to the bounded poll for the second request instead of abandoning
    // the mock (which would leave the client waiting on a dead server).
    stream.shutdown(io, .send) catch |err| {
        std.log.warn("mock redirect shutdown failed: {t}", .{err});
    };
    var fds = [_]std.posix.pollfd{.{ .fd = mock.server.socket.handle, .events = 1, .revents = 0 }};
    const ready = std.posix.poll(&fds, 2000) catch 0;
    if (ready == 0 or fds[0].revents & 1 == 0) return;
    var stream2 = mock.server.accept(io) catch return;
    defer stream2.close(io);
    mock.count = 2;
    mock.second_len = mockReadRequest(io, stream2, &mock.second_buf);
    var writer2 = stream2.writer(io, &.{});
    writer2.interface.writeAll(mock.log_response) catch return;
    writer2.interface.flush() catch return;
}

test "job log fetch sends auth only to the API hop, never the blob host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const log_body = "2026-01-01T00:00:00Z Dependency preview deployed: https://a.example/report.html\n";
    const redirect_response = try allocator.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/blob/log.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{port});
    const log_response = try allocator.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ log_body.len, log_body });

    var mock: MockLogServer = .{ .server = server, .redirect_response = redirect_response, .log_response = log_response };
    var thread = try std.Thread.spawn(.{}, mockLogServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const ctx = Ctx{ .allocator = allocator, .http = &client };
    const url = try allocator.print("http://127.0.0.1:{d}/repos/o/r/actions/jobs/1/logs", .{port});
    const body = try fetchJobLogText(ctx, "mock-token-123", url, true);

    thread.join();
    joined = true;

    try std.testing.expectEqualStrings(log_body, body);
    try std.testing.expectEqual(@as(usize, 2), mock.count);
    const first = mock.first_buf[0..mock.first_len];
    const second = mock.second_buf[0..mock.second_len];
    try std.testing.expect(mem.find(u8, first, "Authorization: Bearer mock-token-123") != null);
    try std.testing.expect(mem.find(u8, second, "Authorization") == null);
    try std.testing.expect(mem.find(u8, second, "mock-token-123") == null);
}

const MockBrokenBodyServer = struct {
    server: std.Io.net.Server,
    response: []const u8,
    request_buf: [4096]u8 = @splat(0),
    request_len: usize = 0,
};

fn mockBrokenBodyServe(mock: *MockBrokenBodyServer) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var stream = mock.server.accept(io) catch return;
    defer stream.close(io);
    mock.request_len = mockReadRequest(io, stream, &mock.request_buf);
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(mock.response) catch return;
    writer.interface.flush() catch return;
}

test "a body read failure without body_err returns an error instead of panicking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    // Invalid gzip makes the decompressor return error.ReadFailed while the
    // HTTP reader leaves body_err null, which used to abort Client.fetch.
    const response = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\nConnection: close\r\n\r\nxxxx";
    var mock: MockBrokenBodyServer = .{ .server = server, .response = response };
    var thread = try std.Thread.spawn(.{}, mockBrokenBodyServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const ctx = Ctx{ .allocator = allocator, .http = &client };
    const url = try allocator.print("http://127.0.0.1:{d}/broken-body", .{port});
    try std.testing.expectError(error.HttpBodyReadFailed, request(ctx, .GET, url, &.{}, null));

    thread.join();
    joined = true;
    try std.testing.expect(mock.request_len > 0);
}
