//! Is one byte longer than it says.

const layout = @import("layout");

comptime {
    layout.assertFits([9]u8, 8);
}
