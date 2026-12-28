const std = @import("std");
const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    // No instance of `std.Io` is needed to fail: there is no current directory.
    const dir: std.Io.Dir = .cwd();
    _ = dir;
    return pure.render(bytes[0..len], 7);
}
