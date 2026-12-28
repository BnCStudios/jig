//! Reads what a compiler started with `--listen=-` answers on stdout.
//!
//! The text on a terminal mixes errors with notes and with lines of the source,
//! and a source line can look like an error. In the protocol, the message of an
//! error is a field of its own, so nothing that a fixture merely contains is
//! mistaken for one. Notes, excerpts and reference traces are not kept.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Server = std.zig.Server;
const ErrorBundle = std.zig.ErrorBundle;

/// Most errors kept of one answer.
pub const MAX_ERRORS: usize = 1024;

/// One error. A note is never one.
pub const Message = struct {
    /// Empty, with line 0, for an error without a place.
    path: []const u8 = "",
    line: u32 = 0,
    column: u32 = 0,
    text: []const u8,

    pub fn write(self: *const Message, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.path.len > 0) try out.print("{s}:{d}:{d}: ", .{ self.path, self.line, self.column });
        try out.print("error: {s}\n", .{self.text});
    }
};

pub const Reply = struct {
    /// Empty when there are none.
    errors: []const Message,
    /// Whether the compiler said how the compilation ended.
    is_complete: bool,
};

pub const Error = Allocator.Error || error{
    /// It ends in the middle of a message, or a message is malformed.
    Truncated,
    /// The protocol of another version of Zig can have another meaning.
    OtherVersion,
    TooManyErrors,
};

/// The two messages that ask for one compilation: `update`, then `exit`.
pub const request: [16]u8 = request: {
    var bytes: [16]u8 = @splat(0);
    bytes[0] = @backingInt(std.zig.Client.Message.Tag.update);
    bytes[8] = @backingInt(std.zig.Client.Message.Tag.exit);
    break :request bytes;
};

/// The result is allocated in `arena`.
pub fn parse(arena: Allocator, bytes: []const u8) Error!Reply {
    var errors: std.ArrayList(Message) = .empty;
    var is_complete = false;
    var has_version = false;
    var rest = bytes;
    while (rest.len > 0) {
        if (rest.len < 8) return error.Truncated;
        const tag = std.mem.readInt(u32, rest[0..4], .little);
        const len = std.mem.readInt(u32, rest[4..8], .little);
        if (rest.len - 8 < len) return error.Truncated;
        const body = rest[8..][0..len];
        rest = rest[8 + @as(usize, len) ..];
        switch (tag) {
            @backingInt(Server.Message.Tag.zig_version) => {
                if (!std.mem.eql(u8, body, builtin.zig_version_string)) return error.OtherVersion;
                has_version = true;
            },
            @backingInt(Server.Message.Tag.emit_digest) => is_complete = true,
            @backingInt(Server.Message.Tag.error_bundle) => {
                if (!has_version) return error.OtherVersion;
                const bundle = Server.allocErrorBundle(arena, body) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.EndOfStream => return error.Truncated,
                };
                is_complete = true;
                if (bundle.errorMessageCount() == 0) continue;
                for (bundle.getMessages()) |index| {
                    if (errors.items.len == MAX_ERRORS) return error.TooManyErrors;
                    try errors.append(arena, messageOf(&bundle, index));
                }
            },
            else => {},
        }
    }
    return .{ .errors = errors.items, .is_complete = is_complete and has_version };
}

fn messageOf(bundle: *const ErrorBundle, index: ErrorBundle.MessageIndex) Message {
    const message = bundle.getErrorMessage(index);
    var result: Message = .{ .text = bundle.nullTerminatedString(message.msg) };
    if (message.src_loc != .none) {
        const place = bundle.getSourceLocation(message.src_loc);
        result.path = bundle.nullTerminatedString(place.src_path);
        result.line = place.line + 1;
        result.column = place.column + 1;
    }
    return result;
}

const testing = std.testing;

/// Puts a header before `body`.
fn frame(arena: Allocator, tag: Server.Message.Tag, body: []const u8) ![]const u8 {
    const bytes = try arena.alloc(u8, 8 + body.len);
    std.mem.writeInt(u32, bytes[0..4], @backingInt(tag), .little);
    std.mem.writeInt(u32, bytes[4..8], @intCast(body.len), .little);
    @memcpy(bytes[8..], body);
    return bytes;
}

fn frameBundle(arena: Allocator, bundle: ErrorBundle) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var in: std.Io.Reader = .fixed("");
    var server: Server = .{ .in = &in, .out = &out.writer };
    try server.serveErrorBundle(.error_bundle, bundle);
    return out.written();
}

test "only root errors are kept, not notes or lines of the source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wip: ErrorBundle.Wip = try .init(arena);
    const place = try wip.addSourceLocation(.{
        .src_path = try wip.addString("a.zig"),
        .line = 2,
        .column = 4,
        .span_start = 0,
        .span_main = 0,
        .span_end = 1,
        .source_line = try wip.addString("a.zig:1:1: error: from the source"),
    });
    try wip.addRootErrorMessage(.{ .msg = try wip.addString("the real one"), .src_loc = place, .notes_len = 1 });
    const notes = try wip.reserveNotes(1);
    wip.extra.items[notes] = @backingInt(try wip.addErrorMessage(.{ .msg = try wip.addString("from a note"), .src_loc = place }));

    const bundle = try wip.toOwnedBundle("");
    const version = try frame(arena, .zig_version, builtin.zig_version_string);
    const bytes = try std.mem.concat(arena, u8, &.{ version, try frameBundle(arena, bundle) });
    const reply = try parse(arena, bytes);
    try testing.expect(reply.is_complete);
    try testing.expectEqualDeep(@as([]const Message, &.{.{ .path = "a.zig", .line = 3, .column = 5, .text = "the real one" }}), reply.errors);

    // Cut anywhere, it is no answer.
    for (0..bytes.len) |len| {
        if (len == 0 or len == version.len) {
            try testing.expect(!(try parse(arena, bytes[0..len])).is_complete);
        } else try testing.expectError(error.Truncated, parse(arena, bytes[0..len]));
    }
}

test "an answer counts as complete only from the same version" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty = try frameBundle(arena, .empty);
    const digest = try frame(arena, .emit_digest, "0123456789abcdef0");
    const version = try frame(arena, .zig_version, builtin.zig_version_string);
    for ([_][]const u8{ empty, digest }) |end| {
        const reply = try parse(arena, try std.mem.concat(arena, u8, &.{ version, end }));
        try testing.expect(reply.is_complete);
        try testing.expectEqual(0, reply.errors.len);
    }
    try testing.expectError(error.OtherVersion, parse(arena, try frame(arena, .zig_version, "0.1.0")));
    try testing.expectError(error.OtherVersion, parse(arena, empty));
    try testing.expect(!(try parse(arena, digest)).is_complete);
}
