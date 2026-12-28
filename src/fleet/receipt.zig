//! In batch order, without timestamps, local paths, arguments or prompts.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const wire = @import("transport.zig");

pub const file_name = "receipt.json";
pub const MAX_BYTES = 1024 * 1024;
const Digest = [64]u8;

pub const Receipt = struct {
    version: u32 = 1,
    jobs: []const Entry,

    pub fn write(self: Receipt, out: *Io.Writer) !void {
        try std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    }
};

pub const Entry = struct {
    id: []const u8,
    host: []const u8,
    mode: config.Mode,
    result: wire.Result,
    stdin_sha256: Digest,
    stdout: File,
    stderr: File,
};

pub const File = struct {
    path: []const u8,
    bytes: usize,
    sha256: Digest,
};

pub fn digest(bytes: []const u8) Digest {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

/// Publish atomically without overwriting another run's files. Reopen and
/// compare the stored bytes before including their digest in the receipt.
pub fn save(io: Io, dir: Io.Dir, path: []const u8, data: []const u8) !File {
    var file = try dir.createFileAtomic(io, path, .{});
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.link(io);
    const input = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer input.close(io);
    if (try input.length(io) != data.len) return error.VerificationFailed;
    var reader = input.readerStreaming(io, &.{});
    var buffer: [16 * 1024]u8 = undefined;
    var offset: usize = 0;
    while (offset < data.len) {
        const n = @min(buffer.len, data.len - offset);
        try reader.interface.readSliceAll(buffer[0..n]);
        if (!std.mem.eql(u8, buffer[0..n], data[offset..][0..n])) return error.VerificationFailed;
        offset += n;
    }
    return .{ .path = path, .bytes = data.len, .sha256 = digest(data) };
}
