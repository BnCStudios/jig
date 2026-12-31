//! Does the same in every optimization mode.

const std = @import("std");

test "wrapping addition" {
    var x: u8 = 255;
    _ = &x;
    std.debug.print("sum {d}\n", .{x +% 1});
    try std.testing.expectEqual(0, x +% 1);
}
