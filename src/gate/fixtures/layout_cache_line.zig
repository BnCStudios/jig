//! Is one byte longer than a cache line.

const layout = @import("layout");

comptime {
    layout.assertFitsCacheLine([65]u8);
}
