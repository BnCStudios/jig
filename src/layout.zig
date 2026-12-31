//! layout: compile-time checks for structs whose size matters.
//!
//! Put them in a `comptime` block next to the struct:
//! `comptime { layout.assertFitsCacheLine(Slot); layout.assertTight(Slot); }`

const std = @import("std");

/// Bytes of the cache line that `assertFitsCacheLine` checks against. Some machines
/// have longer ones, on which such a type fits as well.
pub const CACHE_LINE_BYTES: usize = 64;

/// Fails the build when `T` takes more than one cache line of 64 bytes. It says
/// nothing about where a value starts, which takes `align(64)`.
pub fn assertFitsCacheLine(comptime T: type) void {
    comptime if (@sizeOf(T) > CACHE_LINE_BYTES) @compileError(std.fmt.comptimePrint(
        "{s} is {d} bytes, which is {d} more than a cache line of {d} bytes",
        .{ @typeName(T), @sizeOf(T), @sizeOf(T) - CACHE_LINE_BYTES, CACHE_LINE_BYTES },
    ));
}

/// Fails the build when `T` takes more than `max_bytes`.
pub fn assertFits(comptime T: type, comptime max_bytes: usize) void {
    comptime if (@sizeOf(T) > max_bytes) @compileError(std.fmt.comptimePrint(
        "{s} is {d} bytes, which is {d} more than the {d} that it may take",
        .{ @typeName(T), @sizeOf(T), @sizeOf(T) - max_bytes, max_bytes },
    ));
}

/// Fails the build when the struct `T` has padding that its alignment does not force:
/// when it is larger than its fields, rounded up to its alignment. Padding within the
/// type of a field belongs to that type, which can have a check of its own.
pub fn assertTight(comptime T: type) void {
    comptime {
        if (@typeInfo(T) != .@"struct") @compileError("assertTight takes a struct, and " ++ @typeName(T) ++ " is none");
        const wasted = wastedBytes(T);
        if (wasted > 0) @compileError(std.fmt.comptimePrint(
            "{s} wastes {d} of its {d} bytes on padding; order its fields from the largest alignment to the smallest",
            .{ @typeName(T), wasted, @sizeOf(T) },
        ));
    }
}

/// The bytes of the struct `T` that `assertTight` objects to. A packed one has none.
pub fn wastedBytes(comptime T: type) usize {
    return comptime wasted: {
        const info = @typeInfo(T).@"struct";
        if (info.layout == .@"packed") break :wasted 0;
        var used: usize = 0;
        for (info.field_types, info.field_attrs) |Field, attributes| {
            if (!attributes.@"comptime") used += @sizeOf(Field);
        }
        break :wasted @sizeOf(T) - std.mem.alignForward(usize, used, @alignOf(T));
    };
}

const testing = std.testing;

test "types at the limit pass" {
    comptime {
        assertFitsCacheLine([64]u8);
        assertFitsCacheLine(void);
        assertFits(u32, 4);
        assertFits([100]u8, 100);
    }
}

test "only padding that another order of the fields avoids is wasted" {
    const Scattered = extern struct { a: u8, b: u32, c: u8 };
    const Ordered = extern struct { b: u32, a: u8, c: u8 };
    const Gap = extern struct { a: u16, b: u64, c: u16, d: u64 };
    try testing.expectEqual(4, wastedBytes(Scattered));
    try testing.expectEqual(0, wastedBytes(Ordered));
    try testing.expectEqual(8, wastedBytes(Gap));
    try testing.expectEqual(0, wastedBytes(struct { a: u8, b: u32, c: u8 }));
    try testing.expectEqual(16, wastedBytes(struct { a: u8 align(16), b: u8 align(16) }));
    try testing.expectEqual(0, wastedBytes(packed struct { a: u1, b: u32, c: u7 }));
    try testing.expectEqual(0, wastedBytes(struct { a: u8, comptime b: u64 = 1 }));
    try testing.expectEqual(0, wastedBytes(struct {}));
    comptime {
        assertTight(Ordered);
        assertTight(packed struct { a: u1, b: u32 });
    }
}
