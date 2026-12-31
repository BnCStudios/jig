//! Finds the names that somebody who misspelled one may have meant.

const std = @import("std");

/// Longest name that is compared. Nobody misspells a longer one by hand.
pub const MAX_WANTED_BYTES: usize = 128;
pub const MAX_NEAR: usize = 3;

pub const Nearest = struct {
    wanted: []const u8,
    extent: Extent,
    names: [MAX_NEAR][]const u8 = undefined,
    distances: [MAX_NEAR]usize = undefined,
    count: usize = 0,

    pub const Extent = enum {
        /// `wanted` stands for all of a name.
        whole,
        /// `wanted` stands for any part of a name, as a test filter does.
        part,
    };

    fn assertInvariants(self: *const Nearest) void {
        std.debug.assert(self.count <= MAX_NEAR);
        std.debug.assert(std.sort.isSorted(usize, self.distances[0..self.count], {}, std.sort.asc(usize)));
    }

    /// Takes `name`, which is borrowed, if it is near and nearer than those so far. Of
    /// names that are equally near, the first ones stay.
    pub fn add(self: *Nearest, name: []const u8) void {
        defer self.assertInvariants();
        if (self.wanted.len == 0 or self.wanted.len > MAX_WANTED_BYTES) return;
        const found = distance(self.wanted, name, self.extent);
        if (found >= self.wanted.len or found > @max(1, self.wanted.len / 3)) return;
        var at = self.count;
        while (at > 0 and self.distances[at - 1] > found) at -= 1;
        if (at == MAX_NEAR) return;
        self.count = @min(self.count + 1, MAX_NEAR);
        var i = self.count - 1;
        while (i > at) : (i -= 1) {
            self.names[i] = self.names[i - 1];
            self.distances[i] = self.distances[i - 1];
        }
        self.names[at] = name;
        self.distances[at] = found;
    }

    pub fn slice(self: *const Nearest) []const []const u8 {
        return self.names[0..self.count];
    }
};

/// How many letters have to be added, removed or replaced in `wanted` to get `name`,
/// or the part of `name` that is nearest to it. Case does not count.
fn distance(wanted: []const u8, name: []const u8, extent: Nearest.Extent) usize {
    var row_storage: [MAX_WANTED_BYTES + 1]usize = undefined;
    const row = row_storage[0 .. wanted.len + 1];
    for (row, 0..) |*cell, i| cell.* = i;
    var best = wanted.len;
    for (name, 1..) |letter, column| {
        var diagonal = row[0];
        row[0] = if (extent == .part) 0 else column;
        for (wanted, 1..) |other, i| {
            const is_other = std.ascii.toLower(letter) != std.ascii.toLower(other);
            const replaced = diagonal + @intFromBool(is_other);
            diagonal = row[i];
            row[i] = @min(replaced, @min(row[i], row[i - 1]) + 1);
        }
        best = @min(best, row[wanted.len]);
    }
    return if (extent == .part) best else row[wanted.len];
}

const testing = std.testing;

test "the distance counts edits, of the whole name or its nearest part" {
    const Case = struct { []const u8, []const u8, usize, usize };
    for ([_]Case{
        .{ "test", "test", 0, 0 },
        .{ "tset", "test", 2, 2 },
        .{ "tests", "Test", 1, 1 },
        .{ "adds", "math.test.adds two", 14, 0 },
        .{ "ads", "math.test.adds two", 15, 1 },
        .{ "abc", "", 3, 3 },
    }) |case| {
        try testing.expectEqual(case[2], distance(case[0], case[1], .whole));
        try testing.expectEqual(case[3], distance(case[0], case[1], .part));
    }
}

test "the nearest names come first, and far ones not at all" {
    var near: Nearest = .{ .wanted = "test-lnae", .extent = .whole };
    for ([_][]const u8{ "audit", "test-line", "test-lane", "test-lnae2", "install", "test-lane2", "test-lanes" }) |name| near.add(name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "test-lnae2", "test-line", "test-lane" }), near.slice());

    var one: Nearest = .{ .wanted = "x", .extent = .part };
    one.add("abc");
    try testing.expectEqual(0, one.slice().len);
    const long: [MAX_WANTED_BYTES + 1]u8 = @splat('a');
    var too_long: Nearest = .{ .wanted = &long, .extent = .whole };
    too_long.add(&long);
    try testing.expectEqual(0, too_long.slice().len);
}
