//! Passes the checks that the other fixtures of layouts fail.

const layout = @import("layout");

comptime {
    layout.assertFitsCacheLine([64]u8);
    layout.assertFits([8]u8, 8);
    layout.assertTight(extern struct { b: u32, a: u8, c: u8 });
}
