const std = @import("std");
const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    // The implementation of `std.Io` that talks to the system. None of it compiles
    // here, so the first error is about random numbers and not about sockets.
    const io = std.Io.Threaded.global_single_threaded.io();
    const address = std.Io.net.IpAddress.parse("127.0.0.1", 80) catch return 0;
    const stream = address.connect(io, .{ .mode = .stream }) catch return 0;
    stream.close(io);
    return pure.render(bytes[0..len], 7);
}
