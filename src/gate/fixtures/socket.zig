const std = @import("std");
const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    _ = std.posix.system.socket(2, 1, 0);
    return pure.render(bytes[0..len], 7);
}
