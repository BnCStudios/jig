//! A module that only computes. The fixtures around it import it, and all but
//! `control.zig` also reach for something that it must not have.

const std = @import("std");

/// Writes `value` into `buffer` and returns the length, or 0 without enough room.
pub fn render(buffer: []u8, value: u32) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    const text = std.fmt.allocPrint(fixed.allocator(), "{d}", .{value}) catch return 0;
    return text.len;
}
