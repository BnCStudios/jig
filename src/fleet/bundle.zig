//! One JSON document on stdin. File contents cannot introduce new frames.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const stage = @import("../lane/stage.zig");

pub const MAX_BUNDLE_BYTES = 4 * 1024 * 1024;
pub const MAX_BATCH_BYTES = 64 * 1024 * 1024;

pub const Bundle = struct {
    prompt: []const u8,
    inputs: []const Input,

    pub const Input = struct { path: []const u8, content: []const u8 };
};

/// Snapshot every input before dispatch. A missing file fails the batch
/// before any command can have side effects.
pub fn prepare(gpa: Allocator, arena: Allocator, io: Io, base: []const u8, batch: config.Batch) ![]const []const u8 {
    const payloads = try arena.alloc([]const u8, batch.jobs.len);
    var left: usize = MAX_BATCH_BYTES;
    for (batch.jobs, payloads) |job, *payload| {
        payload.* = "";
        if (job.mode == .command) continue;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var remaining: usize = @min(left, MAX_BUNDLE_BYTES);
        const prompt = try read(tmp, io, base, job.prompt_file.?, &remaining);
        if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return error.EmptyPrompt;
        const inputs = try tmp.alloc(Bundle.Input, job.inputs.len);
        for (inputs, job.inputs) |*input, path| {
            input.* = .{ .path = path, .content = try read(tmp, io, base, path, &remaining) };
        }
        const data: Bundle = .{ .prompt = prompt, .inputs = inputs };
        var out: Io.Writer = .fixed(try tmp.alloc(u8, @min(left, MAX_BUNDLE_BYTES)));
        std.json.Stringify.value(data, .{}, &out) catch return error.BundleTooLarge;
        out.writeByte('\n') catch return error.BundleTooLarge;
        payload.* = try arena.dupe(u8, out.buffered());
        left -= payload.len;
    }
    return payloads;
}

fn read(arena: Allocator, io: Io, base: []const u8, path: []const u8, remaining: *usize) ![]const u8 {
    try stage.refuseLinks(arena, io, base, path);
    const file_path = try std.fs.path.join(arena, &.{ base, path });
    const cwd = Io.Dir.cwd();
    const stat = try cwd.statFile(io, file_path, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > remaining.*) return error.BundleTooLarge;
    const file = try cwd.openFile(io, file_path, .{ .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    var reader = file.readerStreaming(io, &.{});
    const bytes = try reader.interface.allocRemaining(arena, .limited(remaining.*));
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    remaining.* -= bytes.len;
    return bytes;
}
