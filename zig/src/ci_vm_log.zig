//! Guest output is untrusted text. This module bounds it and removes terminal
//! control sequences before it reaches a terminal or a log file.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const sys = @import("ci_vm_sys.zig");
const linux = std.os.linux;

/// Writes `line` without control characters or escape sequences: no cursor
/// moves, no title changes, no clipboard writes. Tabs stay; everything else
/// below 0x20, DEL, whole `ESC` sequences (CSI, OSC, DCS, ...), the C1 controls
/// (U+0080 to U+009F, which some terminals read as 8-bit escapes) and bytes
/// that are not valid UTF-8 are dropped. `line` is one line: an escape sequence
/// that never ends stops at its end, so it cannot swallow what follows.
pub fn writeSanitized(w: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    var run_start: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '\t' or (c >= 0x20 and c < 0x7f)) {
            i += 1;
            continue;
        }
        if (c >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (n >= 2 and i + n <= line.len) {
                if (decode(line[i..][0..n])) |cp| {
                    if (cp > 0x9f) {
                        i += n;
                        continue;
                    }
                    try w.writeAll(line[run_start..i]);
                    i += n;
                    run_start = i;
                    continue;
                } else |_| {}
            }
            try w.writeAll(line[run_start..i]);
            i += 1;
            run_start = i;
            continue;
        }
        try w.writeAll(line[run_start..i]);
        i += 1;
        if (c == 0x1b) i = skipEscape(line, i);
        run_start = i;
    }
    try w.writeAll(line[run_start..]);
}

fn decode(seq: []const u8) error{InvalidUtf8}!u21 {
    return switch (seq.len) {
        2 => std.unicode.utf8Decode2(seq[0..2].*),
        3 => std.unicode.utf8Decode3(seq[0..3].*),
        4 => std.unicode.utf8Decode4(seq[0..4].*),
        else => error.InvalidUtf8,
    } catch error.InvalidUtf8;
}

/// Sanitizes `text` one line at a time and keeps its line breaks: an escape
/// sequence left open on one line cannot hide the lines after it. A final line
/// without a newline gets one.
pub fn writeSanitizedLines(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var lines = mem.splitScalar(u8, mem.trimEnd(u8, text, "\r\n"), '\n');
    while (lines.next()) |raw| {
        try writeSanitized(w, mem.trimEnd(u8, raw, "\r"));
        try w.writeByte('\n');
    }
}

/// `i` is just past an ESC. Returns the index after the whole sequence.
fn skipEscape(line: []const u8, start: usize) usize {
    var i = start;
    if (i >= line.len) return i;
    const kind = line[i];
    i += 1;
    switch (kind) {
        '[' => {
            while (i < line.len) : (i += 1) {
                if (line[i] >= 0x40 and line[i] <= 0x7e) return i + 1;
            }
        },
        ']', 'P', 'X', '^', '_' => {
            while (i < line.len) : (i += 1) {
                if (line[i] == 0x07) return i + 1;
                if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '\\') return i + 2;
            }
        },
        // ESC ( B and friends: intermediates, then one final byte.
        0x20...0x2f => {
            while (i < line.len and line[i] >= 0x20 and line[i] <= 0x2f) i += 1;
            if (i < line.len) i += 1;
        },
        else => {},
    }
    return i;
}

/// `writeSanitizedLines` into memory owned by `arena`, without the final newline.
pub fn sanitizedLines(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    writeSanitizedLines(&aw.writer, text) catch return error.OutOfMemory;
    return mem.trimEnd(u8, aw.written(), "\n");
}

/// Keeps the last `N` bytes written, for diagnostics after a failure.
pub fn Tail(comptime N: usize) type {
    return struct {
        const Self = @This();
        buf: [N]u8 = @splat(0),
        len: usize = 0,

        pub fn push(self: *Self, bytes: []const u8) void {
            if (bytes.len >= N) {
                @memcpy(&self.buf, bytes[bytes.len - N ..]);
                self.len = N;
                return;
            }
            const keep = @min(self.len, N - bytes.len);
            @memmove(self.buf[0..keep], self.buf[self.len - keep .. self.len]);
            @memcpy(self.buf[keep..][0..bytes.len], bytes);
            self.len = keep + bytes.len;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// A terminal that is never waited for. Writes that would block are dropped and
/// counted, so a stopped or slow terminal cannot hold up the run's deadlines.
/// The flags of the descriptor handed in are never changed: its open file
/// description is shared with the user's shell and the other standard streams,
/// and would stay non-blocking if this process were killed. A regular file is
/// written through that descriptor itself, since a second description would have
/// its own offset and overwrite what stderr wrote to the same file. Anything
/// else gets a private non-blocking description, or when it cannot be reopened
/// (a socket) is polled before each small write.
pub const Terminal = struct {
    fd: sys.Fd,
    owned: bool,
    poll_first: bool,
    dropped_bytes: u64 = 0,
    notice_due: bool = false,
    interface: std.Io.Writer,

    const notice = "\n[ci-run: terminal output was dropped while the terminal was not accepting it; the log file has everything]\n";
    /// What one write may carry when the descriptor can only be polled; a pipe
    /// accepts this much whenever it reports writable.
    const polled_chunk = 512;

    pub fn init(fd: sys.Fd, buffer: []u8) Terminal {
        var self: Terminal = .{
            .fd = fd,
            .owned = false,
            .poll_first = false,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
        if (sys.isRegularFile(fd)) return self;
        if (sys.reopenNonblockWrite(fd)) |own| {
            self.fd = own;
            self.owned = true;
        } else |_| {
            self.poll_first = true;
        }
        return self;
    }

    pub fn deinit(self: *Terminal) void {
        if (self.owned) sys.close(self.fd);
        self.owned = false;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Terminal = @fieldParentPtr("interface", w);
        self.push(w.buffer[0..w.end]);
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            self.push(d);
            consumed += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.push(last);
            consumed += last.len;
        }
        return consumed;
    }

    fn writeSome(self: *Terminal, bytes: []const u8) usize {
        if (!self.poll_first) return sys.writeNoBlock(self.fd, bytes) catch 0;
        if (!sys.pollWritable(self.fd)) return 0;
        return sys.writeNoBlock(self.fd, bytes[0..@min(bytes.len, polled_chunk)]) catch 0;
    }

    fn push(self: *Terminal, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.notice_due) {
            const n = self.writeSome(notice);
            if (n == notice.len) self.notice_due = false;
        }
        var rest = bytes;
        while (rest.len > 0) {
            const n = self.writeSome(rest);
            if (n == 0) {
                self.dropped_bytes += rest.len;
                self.notice_due = true;
                return;
            }
            rest = rest[n..];
        }
    }
};

/// Destination for raw check output: a file and/or the terminal, with a total
/// byte budget so a runaway check cannot fill the disk or the scrollback.
pub const LogSink = struct {
    file: ?*std.Io.Writer = null,
    terminal: ?*std.Io.Writer = null,
    max_bytes: u64 = 64 << 20,
    written: u64 = 0,
    dropped_lines: u64 = 0,
    notice_written: bool = false,
    /// Writes that failed (a full disk, a closed pipe); the run goes on.
    write_errors: u64 = 0,

    pub fn line(self: *LogSink, text: []const u8) void {
        if (self.written + text.len + 1 > self.max_bytes) {
            self.dropped_lines += 1;
            if (!self.notice_written) {
                self.notice_written = true;
                self.emit("[ci-run: log limit reached, further output is dropped]");
            }
            return;
        }
        self.written += text.len + 1;
        self.emit(text);
    }

    pub fn tooLong(self: *LogSink) void {
        self.line("[ci-run: a line longer than the limit was dropped]");
    }

    /// Host diagnostics for the log file only; the terminal gets them through
    /// `std.log`. Sanitized line by line, outside the guest-output budget.
    pub fn note(self: *LogSink, title: []const u8, text: []const u8) void {
        const w = self.file orelse return;
        w.print("[ci-run: {s}]\n", .{title}) catch return self.failed();
        writeSanitizedLines(w, text) catch self.failed();
    }

    pub fn flush(self: *LogSink) void {
        if (self.file) |w| w.flush() catch self.failed();
        if (self.terminal) |w| w.flush() catch self.failed();
    }

    fn failed(self: *LogSink) void {
        self.write_errors +|= 1;
    }

    fn emit(self: *LogSink, text: []const u8) void {
        for ([_]?*std.Io.Writer{ self.file, self.terminal }) |maybe| {
            const w = maybe orelse continue;
            writeSanitized(w, text) catch self.failed();
            w.writeByte('\n') catch self.failed();
        }
    }
};

// ---- tests -------------------------------------------------------------

fn sanitize(input: []const u8, buf: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try writeSanitized(&w, input);
    return w.buffered();
}

test "plain text and tabs pass through" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("hello\tworld é", try sanitize("hello\tworld é", &buf));
}

test "colors, cursor moves, titles and clipboard writes are removed" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("red", try sanitize("\x1b[31mred\x1b[0m", &buf));
    try std.testing.expectEqualStrings("ab", try sanitize("a\x1b[2J\x1b[Hb", &buf));
    try std.testing.expectEqualStrings("x", try sanitize("\x1b]0;evil title\x07x", &buf));
    try std.testing.expectEqualStrings("x", try sanitize("\x1b]52;c;ZWNobyBoaQ==\x1b\\x", &buf));
    try std.testing.expectEqualStrings("x", try sanitize("\x1bPqpayload\x1b\\x", &buf));
    try std.testing.expectEqualStrings("x", try sanitize("\x1b(Bx", &buf));
}

test "control characters and unterminated sequences are dropped" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("ab", try sanitize("a\x07\x08\r\x00\x7fb", &buf));
    try std.testing.expectEqualStrings("ok", try sanitize("ok\x1b[31", &buf));
    try std.testing.expectEqualStrings("ok", try sanitize("ok\x1b]0;never ends", &buf));
    try std.testing.expectEqualStrings("ok", try sanitize("ok\x1b", &buf));
}

test "tail keeps the last bytes across pushes" {
    var t: Tail(8) = .{};
    t.push("abc");
    t.push("def");
    try std.testing.expectEqualStrings("abcdef", t.slice());
    t.push("ghij");
    try std.testing.expectEqualStrings("cdefghij", t.slice());
    t.push("0123456789");
    try std.testing.expectEqualStrings("23456789", t.slice());
}

test "log sink stops at its budget and says so once" {
    var file_buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&file_buf);
    var sink: LogSink = .{ .file = &w, .max_bytes = 10 };
    sink.line("12345");
    sink.line("67890");
    sink.line("more");
    sink.line("again");
    try std.testing.expectEqual(@as(u64, 3), sink.dropped_lines);
    const out = w.buffered();
    try std.testing.expect(mem.startsWith(u8, out, "12345\n"));
    try std.testing.expectEqual(@as(usize, 1), mem.count(u8, out, "log limit reached"));
    try std.testing.expect(mem.find(u8, out, "67890") == null);
}

test "C1 controls and invalid UTF-8 are dropped, valid text stays" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("ab", try sanitize("a\u{9b}b", &buf));
    try std.testing.expectEqualStrings("a31mb", try sanitize("a\u{9b}31mb", &buf));
    try std.testing.expectEqualStrings("ab", try sanitize("a\xc2\x90b", &buf));
    try std.testing.expectEqualStrings("ab", try sanitize("a\x9bb", &buf));
    try std.testing.expectEqualStrings("ab", try sanitize("a\xffb", &buf));
    try std.testing.expectEqualStrings("ab", try sanitize("a\xc3b", &buf));
    try std.testing.expectEqualStrings("ab", try sanitize("a\xe2\x82b", &buf));
    try std.testing.expectEqualStrings("é€😀 ok", try sanitize("é€😀 ok", &buf));
    try std.testing.expectEqualStrings("\u{a0}\u{a1}", try sanitize("\u{a0}\u{a1}", &buf));
}

test "lines keep their breaks and an open escape cannot hide later lines" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeSanitizedLines(&w, "one\x1b]0;never closed\ntwo\x1b[31\r\nthree");
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", w.buffered());
}

fn drainedLength(fd: sys.Fd) !usize {
    var total: usize = 0;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try sys.readAvailable(fd, &chunk);
        if (n == 0) return total;
        total += n;
    }
}

const nonblock_flag: u32 = @bitCast(linux.O{ .NONBLOCK = true });

fn blockingPipe() !sys.Pipe {
    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    return .{ .read = fds[0], .write = fds[1] };
}

/// Pours far more than any terminal buffer holds into `term` and checks that
/// the call returns, drops, and keeps the log file whole.
fn floodUnread(term: *Terminal, tty_fd: sys.Fd) !void {
    var file: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer file.deinit();
    var sink: LogSink = .{ .file = &file.writer, .terminal = &term.interface, .max_bytes = 1 << 30 };
    const text: [1000]u8 = @splat('x');
    for (0..2000) |_| sink.line(&text);
    sink.flush();
    try std.testing.expect(term.dropped_bytes > 0);
    try std.testing.expectEqual(@as(usize, 2000 * 1001), file.written().len);
    try std.testing.expectEqual(@as(u32, 0), (try sys.statusFlags(tty_fd)) & nonblock_flag);
}

test "a pipe that is not read never blocks, its flags stay as they were, and the drop is announced" {
    const p = try blockingPipe();
    defer sys.close(p.read);
    defer sys.close(p.write);
    var tbuf: [1024]u8 = undefined;
    var term = Terminal.init(p.write, &tbuf);
    defer term.deinit();
    try std.testing.expect(term.owned and term.fd != p.write);
    try floodUnread(&term, p.write);

    // Once the reader catches up, output flows again and the drop is announced.
    try sys.setNonblock(p.read);
    _ = try drainedLength(p.read);
    var sink: LogSink = .{ .terminal = &term.interface };
    sink.line("after");
    sink.flush();
    var got: [4096]u8 = undefined;
    const n = try sys.readAvailable(p.read, &got);
    try std.testing.expect(mem.find(u8, got[0..n], "terminal output was dropped") != null);
    try std.testing.expect(mem.find(u8, got[0..n], "after") != null);
    try std.testing.expectEqual(@as(u32, 0), (try sys.statusFlags(p.write)) & nonblock_flag);
}

test "a pty that is not read never blocks and its flags stay as they were" {
    const master_rc = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (linux.errno(master_rc) != .SUCCESS) return error.SkipZigTest;
    const master: sys.Fd = @intCast(master_rc);
    defer sys.close(master);
    // TIOCSPTLCK and TIOCGPTN of the kernel's generic tty ioctls.
    var unlock: c_int = 0;
    if (linux.errno(linux.ioctl(master, 0x40045431, @intFromPtr(&unlock))) != .SUCCESS) return error.SkipZigTest;
    var number: c_uint = 0;
    if (linux.errno(linux.ioctl(master, 0x80045430, @intFromPtr(&number))) != .SUCCESS) return error.SkipZigTest;
    var path_buf: [32:0]u8 = @splat(0);
    var path_writer = std.Io.Writer.fixed(&path_buf);
    path_writer.print("/dev/pts/{d}", .{number}) catch return error.SkipZigTest;
    const path: [*:0]const u8 = &path_buf;
    const slave_rc = linux.open(path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (linux.errno(slave_rc) != .SUCCESS) return error.SkipZigTest;
    const slave: sys.Fd = @intCast(slave_rc);
    defer sys.close(slave);

    var tbuf: [1024]u8 = undefined;
    var term = Terminal.init(slave, &tbuf);
    defer term.deinit();
    try std.testing.expect(term.owned);
    try floodUnread(&term, slave);
}

test "a socket is polled before each small write, and its flags stay as they were" {
    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)));
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);
    var tbuf: [1024]u8 = undefined;
    var term = Terminal.init(fds[1], &tbuf);
    defer term.deinit();
    try std.testing.expect(term.poll_first and !term.owned);
    try floodUnread(&term, fds[1]);
}

test "a regular file is written through the descriptor itself, so shared offsets keep earlier output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var file = try tmp.dir.createFile(io, "out", .{});
    defer file.close(io);
    var tbuf: [64]u8 = undefined;
    var term = Terminal.init(file.handle, &tbuf);
    defer term.deinit();
    try std.testing.expect(!term.owned and !term.poll_first and term.fd == file.handle);

    try term.interface.writeAll("one ");
    try term.interface.flush();
    // What stderr does on the same description between two terminal writes.
    try file.writeStreamingAll(io, "two ");
    try term.interface.writeAll("three");
    try term.interface.flush();
    var buf: [32]u8 = undefined;
    const n = try tmp.dir.readFile(io, "out", &buf);
    try std.testing.expectEqualStrings("one two three", n);
}

test "a log file that cannot be written is counted, and the run's lines still reach the terminal" {
    var failing = std.Io.Writer.failing;
    var term: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer term.deinit();
    var sink: LogSink = .{ .file = &failing, .terminal = &term.writer };
    sink.line("one");
    sink.line("two");
    try std.testing.expect(sink.write_errors >= 2);
    try std.testing.expectEqualStrings("one\ntwo\n", term.written());
}

test "notes go to the log file only, sanitized by line" {
    var file: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer file.deinit();
    var term: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer term.deinit();
    var sink: LogSink = .{ .file = &file.writer, .terminal = &term.writer };
    sink.note("QEMU said", "boom\x1b]0;x\nsecond");
    try std.testing.expectEqualStrings("[ci-run: QEMU said]\nboom\nsecond\n", file.written());
    try std.testing.expectEqual(@as(usize, 0), term.written().len);
}
