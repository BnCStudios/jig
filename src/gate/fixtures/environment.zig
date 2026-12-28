const std = @import("std");
const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    const environ: std.process.Environ = .{ .block = .global };
    if (environ.getPosix("HOME") == null) return 0;
    return pure.render(bytes[0..len], 7);
}
