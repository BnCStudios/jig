const std = @import("std");
const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    // Compiles for `x86_64-freestanding`, which is why that is no boundary.
    _ = std.os.linux.getpid();
    return pure.render(bytes[0..len], 7);
}
