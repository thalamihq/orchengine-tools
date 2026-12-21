const std = @import("std");
const Clock = std.Io.Clock;

fn sleepHelper(io: std.Io) !void {
    try io.sleep(.fromMilliseconds(1), .awake);
}

test "real clock" {
    _ = Clock.now(.awake, std.testing.io);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    try sleepHelper(std.testing.io);
}
