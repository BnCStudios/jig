//! Has four bytes of padding that another order of its fields avoids.

const layout = @import("layout");

const Scattered = extern struct { a: u8, b: u32, c: u8 };

comptime {
    layout.assertTight(Scattered);
}
