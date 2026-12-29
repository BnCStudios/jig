//! `JIG1`, the protocol between `jig lane` and whatever runs a lane elsewhere.
//!
//! Both sides write the four bytes `JIG1` first, and check those of the other side
//! before they read anything else. Then come frames: a tag, the length as a
//! little-endian `u32`, and that many bytes. Control frames are JSON objects whose
//! field `t` says what they are. All other frames are raw bytes of the workload.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const magic = "JIG1";
pub const MAX_CONTROL_BYTES: usize = 256 * 1024;
pub const MAX_DATA_BYTES: usize = 64 * 1024;
/// The index in front of the bytes of a file.
pub const FILE_INDEX_BYTES: usize = 4;
/// Most bytes of all staged files together, unless an option says otherwise.
pub const DEFAULT_STAGE_BYTES: u64 = 16 * 1024 * 1024;
const HEADER_BYTES = 5;

pub const Tag = enum(u8) {
    control = 0x01,
    stdout = 0x02,
    stderr = 0x03,
    /// Without any bytes, it is the end of the input.
    stdin = 0x04,
    file = 0x05,

    pub fn limit(self: Tag) usize {
        return if (self == .control) MAX_CONTROL_BYTES else MAX_DATA_BYTES;
    }
};

pub const Frame = struct {
    tag: Tag,
    /// Valid until the next frame is read.
    payload: []const u8,
};

pub const FrameError = error{ BadMagic, UnknownTag, FrameTooLarge, Truncated, ReadFailed };

/// Fails on the first byte that is wrong, so that a banner is not waited for.
pub fn readMagic(input: *Io.Reader) FrameError!void {
    for (magic) |expected| {
        const byte = input.takeByte() catch |err| return switch (err) {
            error.EndOfStream => error.Truncated,
            error.ReadFailed => |e| e,
        };
        if (byte != expected) return error.BadMagic;
    }
}

/// Reads one frame into `buffer`, which has room for the largest one. Null at an
/// end between two frames.
pub fn readFrame(input: *Io.Reader, buffer: *[MAX_CONTROL_BYTES]u8) FrameError!?Frame {
    var header: [HEADER_BYTES]u8 = undefined;
    const len = input.readSliceShort(&header) catch return error.ReadFailed;
    if (len == 0) return null;
    // Before the length counts, also when that is cut off.
    const tag = std.enums.fromInt(Tag, header[0]) orelse return error.UnknownTag;
    if (len < header.len) return error.Truncated;
    const size = std.mem.readInt(u32, header[1..], .little);
    if (size > tag.limit()) return error.FrameTooLarge;
    const payload = buffer[0..size];
    input.readSliceAll(payload) catch |err| return switch (err) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => |e| e,
    };
    return .{ .tag = tag, .payload = payload };
}

/// Writes one frame and does not flush.
pub fn writeFrame(out: *Io.Writer, tag: Tag, parts: []const []const u8) Io.Writer.Error!void {
    var size: usize = 0;
    for (parts) |part| size += part.len;
    std.debug.assert(size <= tag.limit());
    try out.writeByte(@backingInt(tag));
    try out.writeInt(u32, @intCast(size), .little);
    for (parts) |part| try out.writeAll(part);
}

pub const File = struct { idx: u32, bytes: []const u8 };

/// Takes the payload of a file frame apart.
pub fn fileOf(payload: []const u8) error{Truncated}!File {
    if (payload.len < FILE_INDEX_BYTES) return error.Truncated;
    return .{ .idx = std.mem.readInt(u32, payload[0..FILE_INDEX_BYTES], .little), .bytes = payload[FILE_INDEX_BYTES..] };
}

pub const Hook = @import("config.zig").Hook;
pub const Env = std.json.ArrayHashMap([]const u8);

pub const StagedFile = struct {
    idx: u32,
    /// Relative to the workspace, with `/`.
    path: []const u8,
    /// Permission bits.
    mode: u32,
    size: u64,
    sha256: []const u8,
};

pub const Artifact = struct {
    path: []const u8,
    size: ?u64 = null,
    sha256: ?[]const u8 = null,
};

/// What `jig` sends.
pub const Request = union(enum) {
    run: Run,
    check: Check,
    reap: Reap,
    file_end: struct {},
    start: struct {},
    cancel: struct { reason: CancelReason },

    pub const Run = struct {
        run_id: []const u8,
        argv: []const []const u8,
        env: Env = .{},
        before: []const Hook = &.{},
        after: []const Hook = &.{},
        /// The tokens of `contract.Needs.flatten`.
        needs: []const []const u8 = &.{},
        runs_on: []const []const u8 = &.{},
        stage: []const StagedFile = &.{},
        workspace_ref: ?[]const u8 = null,
        cache_ref: ?[]const u8 = null,
        /// For the driver to hold by its own clock, when nobody can cancel.
        deadline_s: ?u32 = null,
    };
    pub const Check = struct {
        run_id: []const u8,
        needs: []const []const u8 = &.{},
        runs_on: []const []const u8 = &.{},
        workspace_ref: ?[]const u8 = null,
        cache_ref: ?[]const u8 = null,
    };
    pub const Reap = struct { run_id: []const u8, lease_id: ?[]const u8 = null };
};

pub const CancelReason = enum { idle_timeout, timeout, signal };

/// What a driver sends.
pub const Reply = union(enum) {
    /// The needs that are held from now on, before the workload runs.
    accepted: struct { enforced: []const []const u8 },
    leased: Leased,
    refused: Refused,
    started: struct {},
    heartbeat: struct {},
    done: Done,
    reaped: struct { found: bool },

    pub const Leased = struct {
        lease_id: ?[]const u8 = null,
        host_id: ?[]const u8 = null,
        /// Any word at all. It is written down, and nothing depends on it.
        runtime_kind: ?[]const u8 = null,
        workspace_ref: ?[]const u8 = null,
        cache_ref: ?[]const u8 = null,
    };
    pub const Refused = struct { unmet: []const []const u8 = &.{}, message: []const u8 = "" };
    pub const Done = struct {
        exit_code: ?i32 = null,
        signal: ?i32 = null,
        oom_killed: ?bool = null,
        memory_peak_bytes: ?u64 = null,
        artifact_sha256: ?[]const u8 = null,
        artifacts: []const Artifact = &.{},
        workspace_ref: ?[]const u8 = null,
        cache_ref: ?[]const u8 = null,
    };
};

pub const ControlError = Allocator.Error || error{ InvalidControl, UnknownMessage };

/// The JSON of a `Request` or a `Reply`.
pub fn encode(arena: Allocator, message: anytype) (Allocator.Error || error{ControlTooLarge})![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    stringify(message, &out.writer) catch return error.OutOfMemory;
    const text = out.written();
    return if (text.len > MAX_CONTROL_BYTES) error.ControlTooLarge else text;
}

fn stringify(message: anytype, out: *Io.Writer) Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = out };
    try json.beginObject();
    try json.objectField("t");
    try json.write(@tagName(message));
    switch (message) {
        inline else => |fields| inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
            try json.objectField(name);
            try json.write(@field(fields, name));
        },
    }
    try json.endObject();
}

/// Reads a `Request` strictly, because a field that is not known here can be a
/// limit. A `Reply` may have fields of a later version.
pub fn decode(Message: type, arena: Allocator, payload: []const u8) ControlError!Message {
    if (!std.unicode.utf8ValidateSlice(payload)) return error.InvalidControl;
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{ .allocate = .alloc_always }) catch |err| return invalid(err);
    if (value != .object) return error.InvalidControl;
    const kind = value.object.get("t") orelse return error.InvalidControl;
    if (kind != .string) return error.InvalidControl;
    _ = value.object.swapRemove("t");
    const tag = std.meta.stringToEnum(std.meta.Tag(Message), kind.string) orelse return error.UnknownMessage;
    switch (tag) {
        inline else => |known| {
            const Fields = @FieldType(Message, @tagName(known));
            const fields = std.json.parseFromValueLeaky(Fields, arena, value, .{ .ignore_unknown_fields = Message == Reply }) catch |err| return invalid(err);
            return @unionInit(Message, @tagName(known), fields);
        },
    }
}

fn invalid(err: anyerror) ControlError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidControl;
}

/// `jig lane _dump`: one line for each frame, with the JSON of control frames and
/// the size of all others.
pub fn dump(input: *Io.Reader, buffer: *[MAX_CONTROL_BYTES]u8, out: *Io.Writer) (FrameError || Io.Writer.Error)!void {
    try readMagic(input);
    try out.writeAll(magic ++ "\n");
    while (try readFrame(input, buffer)) |frame| switch (frame.tag) {
        .control => {
            // Escapes keep a hostile stream from moving the cursor.
            try out.writeAll("control ");
            for (frame.payload) |c| if (std.ascii.isControl(c)) try out.print("\\x{x:0>2}", .{c}) else try out.writeByte(c);
            try out.writeByte('\n');
        },
        .file => {
            const file = try fileOf(frame.payload);
            try out.print("file {d} {d}\n", .{ file.idx, file.bytes.len });
        },
        else => try out.print("{t} {d}\n", .{ frame.tag, frame.payload.len }),
    };
}

const testing = std.testing;

fn readOne(bytes: []const u8) FrameError!?Frame {
    const static = struct {
        var buffer: [MAX_CONTROL_BYTES]u8 = undefined;
    };
    var input: Io.Reader = .fixed(bytes);
    return readFrame(&input, &static.buffer);
}

test "the first wrong byte of the magic is enough" {
    for ([_][]const u8{ "HTTP/1.1 200", "Welcome", "\x00", "JIG2", "jig1" }) |bytes| {
        var input: Io.Reader = .fixed(bytes);
        try testing.expectError(error.BadMagic, readMagic(&input));
    }
    for ([_][]const u8{ "", "JIG" }) |bytes| {
        var input: Io.Reader = .fixed(bytes);
        try testing.expectError(error.Truncated, readMagic(&input));
    }
}

test "a frame comes back as it was, whatever its bytes" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeFrame(&out.writer, .stdout, &.{ "a\x00", "\xff\xfe" });
    try testing.expectEqualStrings("\x02\x04\x00\x00\x00a\x00\xff\xfe", out.written());
    const frame = (try readOne(out.written())).?;
    try testing.expectEqual(.stdout, frame.tag);
    try testing.expectEqualStrings("a\x00\xff\xfe", frame.payload);
    try testing.expectEqual(0, (try readOne("\x04\x00\x00\x00\x00")).?.payload.len);
    try testing.expectEqual(null, try readOne(""));
}

test "a frame that is cut, too large or unknown is an error" {
    try testing.expectError(error.Truncated, readOne("\x01"));
    try testing.expectError(error.Truncated, readOne("\x01\x05\x00\x00"));
    try testing.expectError(error.Truncated, readOne("\x02\x05\x00\x00\x00abc"));
    try testing.expectError(error.UnknownTag, readOne("\x00\x00\x00\x00\x00"));
    try testing.expectError(error.UnknownTag, readOne("\x06\x00\x00\x00\x00"));
    // One byte over the limit of each kind, and the largest length there is.
    try testing.expectError(error.FrameTooLarge, readOne("\x01\x01\x00\x04\x00"));
    for ([_][]const u8{ "\x02", "\x03", "\x04", "\x05" }) |tag| {
        var bytes = "\x00\x01\x00\x01\x00".*;
        bytes[0] = tag[0];
        try testing.expectError(error.FrameTooLarge, readOne(&bytes));
    }
    try testing.expectError(error.FrameTooLarge, readOne("\x02\xff\xff\xff\xff"));
    try testing.expectError(error.Truncated, fileOf("\x00\x00\x00"));
}

test "messages are read back, and only replies may have more fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("{\"t\":\"start\"}", try encode(arena, Request{ .start = .{} }));
    try testing.expectEqualStrings("{\"t\":\"cancel\",\"reason\":\"idle_timeout\"}", try encode(arena, Request{ .cancel = .{ .reason = .idle_timeout } }));
    var env: Env = .{};
    try env.map.put(arena, "CI", "1");
    const run: Request = .{ .run = .{
        .run_id = "r",
        .argv = &.{ "x", "a \"b\"\n" },
        .env = env,
        .before = &.{.{ .argv = &.{"y"} }},
        .needs = &.{"guarantee:isolated"},
        .stage = &.{.{ .idx = 0, .path = "a/b", .mode = 420, .size = 3, .sha256 = "00" }},
        .deadline_s = 1800,
    } };
    const text = try encode(arena, run);
    const parsed = try decode(Request, arena, text);
    try testing.expectEqualStrings(text, try encode(arena, parsed));
    try testing.expectEqualStrings("1", parsed.run.env.map.get("CI").?);

    try testing.expectError(error.InvalidControl, decode(Request, arena, "{\"t\":\"start\",\"later\":1}"));
    const done = try decode(Reply, arena, "{\"t\":\"done\",\"exit_code\":3,\"later\":1}");
    try testing.expectEqual(3, done.done.exit_code);
    try testing.expectError(error.UnknownMessage, decode(Reply, arena, "{\"t\":\"start\"}"));
    for ([_][]const u8{
        "", "[]", "{}", "{\"t\":1}", "{\"t\":\"done\"", "{\"t\":\"accepted\"}", "{\"t\":\"done\",\"exit_code\":\"x\"}", "{\"t\":\"heartbeat\"}{}", "{\"t\":\"\xff\"}",
    }) |bad| try testing.expectError(error.InvalidControl, decode(Reply, arena, bad));
}

test "a control message that does not fit in a frame is not sent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const long = try arena_state.allocator().alloc(u8, MAX_CONTROL_BYTES);
    @memset(long, 'a');
    try testing.expectError(error.ControlTooLarge, encode(arena_state.allocator(), Request{ .reap = .{ .run_id = long } }));
}

test "a dump names the frames, and the bytes of the workload stay out of it" {
    const static = struct {
        var buffer: [MAX_CONTROL_BYTES]u8 = undefined;
    };
    var bytes: Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try bytes.writer.writeAll(magic);
    try writeFrame(&bytes.writer, .control, &.{"{\"t\":\"started\"}"});
    try writeFrame(&bytes.writer, .stdout, &.{"\x00\xff"});
    try writeFrame(&bytes.writer, .file, &.{ "\x07\x00\x00\x00", "abc" });
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var input: Io.Reader = .fixed(bytes.written());
    try dump(&input, &static.buffer, &out.writer);
    try testing.expectEqualStrings("JIG1\ncontrol {\"t\":\"started\"}\nstdout 2\nfile 7 3\n", out.written());
}
