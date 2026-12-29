//! Takes what a program writes on to files, to the streams of this process or to
//! the other end of a connection, and notes when there was something last.

const std = @import("std");
const Io = std.Io;

/// How long a pipe may stay silent once its program is gone. One that was left
/// running outside of the process group can hold the pipe open forever.
const QUIET_MS: i64 = 200;
/// How long output may take in all once its program is gone, whether something still
/// writes or nobody reads.
pub const DRAIN_LIMIT_MS: i64 = 5000;

pub const Stream = enum { stdout, stderr };

pub fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

pub const Activity = struct {
    io: Io,
    last_ms: std.atomic.Value(i64),
    /// Writes that a slow reader holds up. That is no silence.
    blocked: std.atomic.Value(u32) = .init(0),

    pub fn init(io: Io) Activity {
        return .{ .io = io, .last_ms = .init(now(io)) };
    }

    pub fn touch(self: *Activity) void {
        self.last_ms.store(now(self.io), .release);
    }

    pub fn hold(self: *Activity) void {
        _ = self.blocked.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *Activity) void {
        self.touch();
        _ = self.blocked.fetchSub(1, .acq_rel);
    }

    /// When there was something last. That is now while a write is held up.
    pub fn last(self: *const Activity) i64 {
        return if (self.blocked.load(.acquire) > 0) now(self.io) else self.last_ms.load(.acquire);
    }

    /// Returns once nothing comes any more, or after `DRAIN_LIMIT_MS`.
    pub fn settle(self: *const Activity) Io.Cancelable!void {
        const end = now(self.io) + DRAIN_LIMIT_MS;
        while (now(self.io) < end) {
            const seen = self.last_ms.load(.acquire);
            try self.io.sleep(.fromMilliseconds(QUIET_MS), .awake);
            if (self.blocked.load(.acquire) == 0 and self.last_ms.load(.acquire) == seen) return;
        }
    }
};

/// Where output goes. There is one writer for each stream.
pub const Sink = struct {
    context: *anyopaque,
    activity: *Activity,
    writeFn: *const fn (*anyopaque, Stream, []const u8) anyerror!void,

    pub fn write(self: Sink, stream: Stream, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        self.activity.hold();
        defer self.activity.release();
        try self.writeFn(self.context, stream, bytes);
    }

    /// Copies `file` to its end and closes it. When nobody reads this stream, the
    /// program finds that out from its own pipe.
    pub fn drain(self: Sink, file: Io.File, stream: Stream) anyerror!void {
        defer file.close(self.activity.io);
        var buffer: [16 * 1024]u8 = undefined;
        while (true) {
            const len = file.readStreaming(self.activity.io, &.{&buffer}) catch |err| return if (err == error.EndOfStream) {} else err;
            self.write(stream, buffer[0..len]) catch |err| return if (err == error.NobodyReads) {} else err;
        }
    }
};

/// Writes to the files of a lane, to the streams of this process, or to both.
pub const Tee = struct {
    activity: Activity,
    logs: [2]?Io.File = .{ null, null },
    echoes: [2]bool = .{ true, true },

    pub fn sink(self: *Tee) Sink {
        return .{ .context = self, .activity = &self.activity, .writeFn = write };
    }

    fn write(context: *anyopaque, stream: Stream, bytes: []const u8) anyerror!void {
        const self: *Tee = @ptrCast(@alignCast(context));
        const index = @backingInt(stream);
        if (self.logs[index]) |log| try log.writeStreamingAll(self.activity.io, bytes);
        if (self.echoes[index]) pass(self.activity.io, if (stream == .stdout) .stdout() else .stderr(), bytes) catch |err| {
            // With a log, the output still has a reader.
            if (err != error.NobodyReads or self.logs[index] == null) return err;
            self.echoes[index] = false;
        };
    }
};

fn pass(io: Io, file: Io.File, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const len = file.writeStreaming(io, "", &.{rest}, 1) catch |err| switch (err) {
            // Someone else made the shared file nonblocking.
            error.WouldBlock => {
                try io.sleep(.fromMilliseconds(1), .awake);
                continue;
            },
            error.Canceled => |e| return e,
            else => return error.NobodyReads,
        };
        rest = rest[len..];
    }
}

const testing = std.testing;

test "a log has every byte of its own stream" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var tee: Tee = .{ .activity = .init(io), .echoes = .{ false, false } };
    for (&tee.logs, [_][]const u8{ "out", "err" }) |*log, name| log.* = try tmp.dir.createFile(io, name, .{});
    const sink = tee.sink();
    try sink.write(.stdout, "a\x00\xff");
    try sink.write(.stderr, "e");
    try sink.write(.stdout, "b");
    for (tee.logs) |log| log.?.close(io);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("a\x00\xffb", try tmp.dir.readFile(io, "out", &buffer));
    try testing.expectEqualStrings("e", try tmp.dir.readFile(io, "err", &buffer));
}

test "a write that is held up is no silence" {
    var activity: Activity = .init(testing.io);
    activity.last_ms.store(0, .release);
    try testing.expectEqual(0, activity.last());
    activity.hold();
    try testing.expect(activity.last() > 0);
}
