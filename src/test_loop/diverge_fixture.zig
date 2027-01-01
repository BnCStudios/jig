//! Passes in every optimization mode, but not with the same output.

const std = @import("std");

test "safety checks" {
    std.debug.print("safe {}\n", .{std.debug.runtime_safety});
}
