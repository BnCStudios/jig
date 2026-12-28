//! Uses everything the other fixtures use, except for what is forbidden.

const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    return pure.render(bytes[0..len], 7);
}
