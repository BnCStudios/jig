//! Feeds a hasher so that different inputs cannot give it the same bytes: every
//! field goes in behind its length, and every list behind its count.

const std = @import("std");
const Io = std.Io;

const READ_BUFFER_BYTES: usize = 64 * 1024;

pub fn hashCount(hasher: anytype, count: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, count, .little);
    hasher.update(&bytes);
}

/// Length-prefixed, so adjacent fields cannot be confused.
pub fn hashField(hasher: anytype, bytes: []const u8) void {
    hashCount(hasher, bytes.len);
    hasher.update(bytes);
}

pub fn hashList(hasher: anytype, items: []const []const u8) void {
    hashCount(hasher, items.len);
    for (items) |item| hashField(hasher, item);
}

/// Adds the rest of `file` without a length, which is not known before the end. Only
/// for a hasher that takes nothing of variable length after it.
pub fn hashContents(hasher: anytype, io: Io, file: Io.File) !void {
    var reader = file.reader(io, &.{});
    var buffer: [READ_BUFFER_BYTES]u8 = undefined;
    while (true) {
        const len = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
        hasher.update(buffer[0..len]);
        if (len < buffer.len) return;
    }
}

const testing = std.testing;

test "fields and lists that join to the same bytes differ" {
    const Blake3 = std.crypto.hash.Blake3;
    const splits = [_][]const []const u8{ &.{ "ab", "c" }, &.{ "a", "bc" }, &.{"abc"}, &.{ "abc", "" }, &.{} };
    var digests: [splits.len][Blake3.digest_length]u8 = undefined;
    for (splits, &digests, 0..) |items, *digest, i| {
        var hasher: Blake3 = .init(.{});
        hashList(&hasher, items);
        hasher.final(digest);
        for (digests[0..i]) |*other| try testing.expect(!std.mem.eql(u8, other, digest));
    }
}
