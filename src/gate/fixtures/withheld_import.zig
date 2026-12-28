const pure = @import("pure.zig");

export fn run(bytes: [*]u8, len: usize) usize {
    @import("host").start();
    return pure.render(bytes[0..len], 7);
}
