//! The side of `JIG1` that wants a lane: starts a driver, holds it to the protocol
//! and to the time limits, and writes down in the receipt what it says.
//!
//! Nothing starts before the driver has acknowledged every need, and nothing but a
//! valid `done` is a result.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const contract = @import("contract.zig");
const output = @import("output.zig");
const process = @import("process.zig");
const proto = @import("proto.zig");
const receipt_ns = @import("receipt.zig");
const signals = @import("../wrap/signals.zig");
const Child = std.process.Child;
const Request = proto.Request;
const Reply = proto.Reply;

/// For a driver to find room for a lane and to take the staged files.
const START_LIMIT_S = 10 * 60;
/// For the answer to a `check` or a `reap`.
const ANSWER_LIMIT_S = 60;
/// How often signals and the clock are looked at.
const POLL_MS = 50;

/// How to start the driver. Its stderr is that of this process.
pub const Program = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
};

const Connection = struct {
    program: *const Program,
    child: Child,
    input: ?Io.File,
    /// `cancel` and the input of the workload are sent by other tasks.
    mutex: Io.Mutex = .init,
    writer: Io.File.Writer,
    reader: Io.File.Reader,
    write_buffer: [4096]u8 = undefined,
    read_buffer: [16 * 1024]u8 = undefined,
    frame: [proto.MAX_CONTROL_BYTES]u8 = undefined,

    fn open(program: *const Program) !*Connection {
        const io = program.io;
        const self = try program.arena.create(Connection);
        // A key such as Ctrl-C ends us alone. The driver finds out from `cancel`.
        var child = try std.process.spawn(io, .{
            .argv = program.argv,
            .environ_map = program.environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .pgid = process.own_group,
        });
        self.* = .{ .program = program, .child = child, .input = child.stdin, .writer = undefined, .reader = undefined };
        self.child.stdin = null;
        self.writer = self.input.?.writerStreaming(io, &self.write_buffer);
        self.reader = child.stdout.?.readerStreaming(io, &self.read_buffer);
        return self;
    }

    /// Ends the input, which tells the driver to give everything back, and then the
    /// driver itself.
    fn close(self: *Connection, grace_s: u32) ?Child.Term {
        self.closeInput();
        return process.release(self.program.io, &self.child, grace_s);
    }

    fn closeInput(self: *Connection) void {
        self.mutex.lockUncancelable(self.program.io);
        defer self.mutex.unlock(self.program.io);
        if (self.input) |file| file.close(self.program.io);
        self.input = null;
    }

    /// A driver that does not read any more has said why, or will be found to be
    /// gone. Either way the next read tells.
    fn send(self: *Connection, tag: proto.Tag, parts: []const []const u8) Io.Cancelable!void {
        try self.mutex.lock(self.program.io);
        defer self.mutex.unlock(self.program.io);
        if (self.input == null) return;
        self.write(tag, parts) catch if (self.writer.err) |err| if (err == error.Canceled) return error.Canceled;
    }

    fn write(self: *Connection, tag: proto.Tag, parts: []const []const u8) Io.Writer.Error!void {
        try proto.writeFrame(&self.writer.interface, tag, parts);
        try self.writer.interface.flush();
    }

    fn tell(self: *Connection, request: Request) !void {
        try self.send(.control, &.{try proto.encode(self.program.arena, request)});
    }

    /// Sends the magic and the request, and checks the magic of the driver.
    fn greet(self: *Connection, request: Request) !void {
        self.writer.interface.writeAll(proto.magic) catch {};
        try self.tell(request);
        proto.readMagic(&self.reader.interface) catch |err| return self.readError(err);
    }

    fn next(self: *Connection) !?proto.Frame {
        return proto.readFrame(&self.reader.interface, &self.frame) catch |err| self.readError(err);
    }

    fn readError(self: *Connection, err: proto.FrameError) (proto.FrameError || Io.File.Reader.Error) {
        return if (err == error.ReadFailed) self.reader.err orelse err else err;
    }

    /// The next control message that is no heartbeat.
    fn reply(self: *Connection) !Reply {
        while (true) {
            const frame = try self.next() orelse return error.EndedEarly;
            if (frame.tag != .control) return error.DataBeforeStart;
            const message = try proto.decode(Reply, self.program.arena, frame.payload);
            if (message != .heartbeat) return message;
        }
    }
};

/// How the conversation ended.
const End = union(enum) {
    refused: []const u8,
    lost: []const u8,
    done: Reply.Done,
};

pub const Lane = struct {
    program: *const Program,
    request: Request.Run,
    /// Has the files of `request.stage`.
    stage_dir: []const u8,
    limits: process.Limits,
    sink: output.Sink,
    receipt: *receipt_ns.Receipt,
    receipt_file: []const u8,

    connection: *Connection = undefined,
    phase: std.atomic.Value(Phase) = .init(.starting),
    begin: i64 = 0,
    /// Why the lane had to stop already when its result came.
    late: ?proto.CancelReason = null,
    /// Why a stream was not written on to its end. The driver is still heard out,
    /// because its result says what is left of the lane.
    unwritten: [2]?anyerror = .{ null, null },

    const Phase = enum(u8) { starting, running, done };

    /// Runs the lane, and finishes the receipt without saving it.
    pub fn run(self: *Lane) !void {
        const io = self.program.io;
        const receipt = self.receipt;
        // Before there is anything to clean up.
        _ = proto.encode(self.program.arena, Request{ .run = self.request }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.ControlTooLarge => return receipt.finish(.refused, "the command, its variables and the names of its files are too long"),
        };
        signals.note();
        try process.enterJob();
        self.begin = output.now(io);
        self.connection = Connection.open(self.program) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return receipt.finish(.refused, try self.program.arena.print("cannot start the driver {s}: {t}", .{ self.program.argv[0], err })),
        };
        var grace_s: u32 = 0;
        var is_open = true;
        defer if (is_open) {
            _ = self.connection.close(grace_s);
        };
        const Event = union(enum) {
            ended: anyerror!End,
            expired: Io.Cancelable!proto.CancelReason,
            told: anyerror!void,
            over: Io.Cancelable!void,
        };
        var stopped: ?proto.CancelReason = null;
        const end: End = end: {
            var events: [4]Event = undefined;
            var select: Io.Select(Event) = .init(io, &events);
            defer select.cancelDiscard();
            try select.concurrent(.ended, converse, .{self});
            try select.concurrent(.expired, expire, .{self});
            while (true) switch (try select.await()) {
                .ended => |result| {
                    // One that did not end after its result had this time already.
                    grace_s = if (result == error.LingeredAfterDone) 0 else process.GRACE_S;
                    // The driver holds the time limit too, and can be the first to notice.
                    if (stopped == null) stopped = self.late orelse self.due();
                    break :end result catch |err| switch (err) {
                        error.OutOfMemory, error.Canceled => return err,
                        else => .{ .lost = explain(err) },
                    };
                },
                .expired => |reason| {
                    stopped = try reason;
                    // The driver may not read, so this cannot be waited for.
                    try select.concurrent(.told, Connection.tell, .{ self.connection, Request{ .cancel = .{ .reason = stopped.? } } });
                    try select.concurrent(.over, Io.sleep, .{ io, .fromSeconds(process.GRACE_S), .awake });
                },
                .told => {},
                .over => break :end .{ .lost = "the driver did not stop" },
            };
        };
        is_open = false;
        const term = self.connection.close(grace_s);

        if (end == .done) {
            const done = &end.done;
            receipt.signal = done.signal;
            receipt.oom_killed = done.oom_killed;
            receipt.memory_peak_bytes = done.memory_peak_bytes;
            receipt_ns.Moved.of(done).applyTo(receipt);
        }
        if (stopped) |reason| return receipt.finish(if (reason == .signal) .cancelled else .timed_out, @tagName(reason));
        switch (end) {
            .refused => |reason| receipt.finish(.refused, reason),
            .lost => |reason| receipt.finish(.lost, if (term) |how| try self.program.arena.print("{s}; the driver {f}", .{ reason, how }) else reason),
            .done => |*done| {
                for (self.unwritten) |failure| if (failure) |err| {
                    return receipt.finish(.lost, try self.program.arena.print("the output could not be written: {t}", .{err}));
                };
                receipt.exit_code = done.exit_code;
                const passed = done.exit_code == 0 and done.signal == null and done.oom_killed != true;
                receipt.finish(if (passed) .passed else .failed, if (done.oom_killed == true) "out of memory" else null);
            },
        }
    }

    fn save(self: *Lane, checkpoint: receipt_ns.Checkpoint) !void {
        self.receipt.checkpoint = checkpoint;
        try self.receipt.save(self.program.gpa, self.program.io, self.receipt_file);
    }

    /// Everything that is said, in the only order that is allowed.
    fn converse(self: *Lane) anyerror!End {
        const connection = self.connection;
        const arena = self.program.arena;
        const receipt = self.receipt;
        try connection.greet(.{ .run = self.request });

        var enforced: ?[]const []const u8 = null;
        var leased: ?Reply.Leased = null;
        while (enforced == null or leased == null) switch (try connection.reply()) {
            .accepted => |message| {
                if (enforced != null) return error.OutOfOrder;
                enforced = message.enforced;
            },
            .leased => |message| {
                if (leased != null) return error.OutOfOrder;
                leased = message;
            },
            .refused => |message| return .{ .refused = try refusal(arena, &message) },
            else => return error.OutOfOrder,
        };
        const lease = &leased.?;
        receipt.enforced = enforced.?;
        receipt.host_id = lease.host_id;
        receipt.lease_id = lease.lease_id;
        receipt.runtime_kind = lease.runtime_kind;
        if (lease.workspace_ref) |ref| receipt.workspace_ref = ref;
        if (lease.cache_ref) |ref| receipt.cache_ref = ref;
        const unmet = try contract.unmet(arena, self.request.needs, enforced.?);
        if (unmet.len > 0) return .{ .refused = try refusal(arena, &.{ .unmet = unmet }) };
        try self.save(.leased);

        if (self.request.stage.len > 0) {
            for (self.request.stage) |*file| try self.sendFile(file);
            try connection.tell(.{ .file_end = .{} });
        }
        try connection.tell(.{ .start = .{} });
        switch (try connection.reply()) {
            .started => {},
            // Such as for a staged file that did not arrive as it was.
            .refused => |message| return .{ .refused = try refusal(arena, &message) },
            else => return error.OutOfOrder,
        }
        try self.save(.started);
        self.sink.activity.touch();
        self.phase.store(.running, .release);
        return .{ .done = try self.follow() };
    }

    fn sendFile(self: *Lane, file: *const proto.StagedFile) !void {
        const io = self.program.io;
        var dir = try Io.Dir.cwd().openDir(io, self.stage_dir, .{});
        defer dir.close(io);
        const source = try dir.openFile(io, file.path, .{ .follow_symlinks = false });
        defer source.close(io);
        var reader = source.readerStreaming(io, &.{});
        var index: [proto.FILE_INDEX_BYTES]u8 = undefined;
        std.mem.writeInt(u32, &index, file.idx, .little);
        var buffer: [proto.MAX_DATA_BYTES - proto.FILE_INDEX_BYTES]u8 = undefined;
        // An empty file has one frame too.
        while (true) {
            const len = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
            try self.connection.send(.file, &.{ &index, buffer[0..len] });
            if (len < buffer.len) return;
        }
    }

    /// From `started` to `done`.
    fn follow(self: *Lane) !Reply.Done {
        const program = self.program;
        const done = done: {
            var group: Io.Group = .init;
            defer group.cancel(program.io);
            try group.concurrent(program.io, pump, .{self.connection});
            while (true) {
                const frame = try self.connection.next() orelse return error.EndedEarly;
                switch (frame.tag) {
                    .stdout => try self.publish(.stdout, frame.payload),
                    .stderr => try self.publish(.stderr, frame.payload),
                    .control => {
                        // There can be any number of heartbeats, and none is kept.
                        var scratch: std.heap.ArenaAllocator = .init(program.gpa);
                        defer scratch.deinit();
                        switch (try proto.decode(Reply, scratch.allocator(), frame.payload)) {
                            .heartbeat => {},
                            .done => break :done (try proto.decode(Reply, program.arena, frame.payload)).done,
                            else => return error.OutOfOrder,
                        }
                    },
                    .stdin, .file => return error.OutOfOrder,
                }
            }
        };
        if ((done.exit_code == null) == (done.signal == null)) return error.NoResult;
        self.late = self.due();
        self.phase.store(.done, .release);
        self.connection.closeInput();
        // Nothing may follow, and only the end of the stream says that nothing does.
        const Event = union(enum) { more: anyerror!?proto.Frame, quiet: Io.Cancelable!void };
        var events: [2]Event = undefined;
        var select: Io.Select(Event) = .init(program.io, &events);
        defer select.cancelDiscard();
        try select.concurrent(.more, nextFrame, .{self.connection});
        try select.concurrent(.quiet, Io.sleep, .{ program.io, .fromSeconds(process.GRACE_S), .awake });
        switch (try select.await()) {
            .more => |result| if (result) |frame| {
                if (frame != null) return error.WentOnAfterDone;
            } else |err| return if (err == error.Canceled) err else error.WentOnAfterDone,
            .quiet => |result| {
                try result;
                return error.LingeredAfterDone;
            },
        }
        return done;
    }

    /// Writes output on, until that fails once for its stream.
    fn publish(self: *Lane, stream: output.Stream, bytes: []const u8) Io.Cancelable!void {
        const failure = &self.unwritten[@backingInt(stream)];
        if (failure.* != null) return self.sink.activity.touch();
        self.sink.write(stream, bytes) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            failure.* = err;
        };
    }

    /// Waits for a reason to stop the lane.
    fn expire(self: *Lane) Io.Cancelable!proto.CancelReason {
        while (true) {
            if (self.due()) |reason| return reason;
            try self.program.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        }
    }

    /// Why the lane has to stop now, or null. Nothing stops it after its result.
    fn due(self: *Lane) ?proto.CancelReason {
        const phase = self.phase.load(.acquire);
        if (phase == .done) return null;
        if (signals.noted()) return .signal;
        const current = output.now(self.program.io);
        if (current >= process.deadline(self.begin, self.limits.timeout_s)) return .timeout;
        if (phase == .starting and current >= process.deadline(self.begin, START_LIMIT_S)) return .timeout;
        // A heartbeat is no output, so it does not count.
        if (phase == .running and current >= process.deadline(self.sink.activity.last(), self.limits.idle_timeout_s)) return .idle_timeout;
        return null;
    }
};

fn nextFrame(connection: *Connection) anyerror!?proto.Frame {
    return connection.next();
}

/// Hands the input of this process on to the workload.
fn pump(connection: *Connection) Io.Cancelable!void {
    const io = connection.program.io;
    var buffer: [proto.MAX_DATA_BYTES]u8 = undefined;
    while (true) {
        const len = process.stdFile(Io.File.stdin()).readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            // Without an input there is nothing more to come either.
            else => 0,
        };
        try connection.send(.stdin, &.{buffer[0..len]});
        if (len == 0) return;
    }
}

pub fn refusal(arena: Allocator, refused: *const Reply.Refused) ![]const u8 {
    if (refused.unmet.len == 0) return if (refused.message.len > 0) refused.message else "the driver refused the lane";
    const unmet = try std.mem.join(arena, ", ", refused.unmet);
    return arena.print("not enforced: {s}{s}{s}", .{ unmet, if (refused.message.len > 0) "; " else "", refused.message });
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.BadMagic => "the driver does not speak " ++ proto.magic,
        error.EndedEarly, error.Truncated => "the driver broke off without a result",
        error.DataBeforeStart => "the driver sent output before the start",
        error.OutOfOrder => "the driver sent a message out of order",
        error.WentOnAfterDone => "the driver went on after its result",
        error.LingeredAfterDone => "the driver did not end after its result",
        error.NoResult => "the result has neither an exit code nor a signal, or both",
        error.UnknownTag, error.FrameTooLarge, error.InvalidControl, error.UnknownMessage => "the driver sent an invalid frame",
        else => @errorName(err),
    };
}

pub const Answer = union(enum) { reply: Reply, problem: []const u8 };

/// Sends a `check` or a `reap`, and waits for the one answer.
pub fn ask(program: *const Program, request: Request) !Answer {
    const connection = Connection.open(program) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return .{ .problem = try program.arena.print("cannot start the driver {s}: {t}", .{ program.argv[0], err }) },
    };
    defer _ = connection.close(process.GRACE_S);
    const Event = union(enum) { answered: anyerror!Reply, expired: Io.Cancelable!void };
    var events: [2]Event = undefined;
    var select: Io.Select(Event) = .init(program.io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.answered, exchange, .{ connection, request });
    try select.concurrent(.expired, Io.sleep, .{ program.io, .fromSeconds(ANSWER_LIMIT_S), .awake });
    switch (try select.await()) {
        .answered => |result| return if (result) |reply| .{ .reply = reply } else |err| switch (err) {
            error.OutOfMemory, error.Canceled => err,
            else => .{ .problem = explain(err) },
        },
        .expired => return .{ .problem = "the driver did not answer" },
    }
}

fn exchange(connection: *Connection, request: Request) anyerror!Reply {
    try connection.greet(request);
    return connection.reply();
}

const testing = std.testing;

test "a limit counts until the result is there, and only output is a sign of life" {
    const io = testing.io;
    var activity: output.Activity = .init(io);
    const program: Program = .{ .io = io, .gpa = testing.allocator, .arena = testing.allocator, .argv = &.{}, .environ = undefined };
    var lane: Lane = .{
        .program = &program,
        .request = undefined,
        .stage_dir = "",
        .limits = .{ .timeout_s = 60 },
        .sink = .{ .context = undefined, .activity = &activity, .writeFn = undefined },
        .receipt = undefined,
        .receipt_file = "",
        .begin = output.now(io),
        .phase = .init(.running),
    };
    try testing.expectEqual(null, lane.due());
    lane.begin -= 60_000;
    try testing.expectEqual(.timeout, lane.due());
    lane.phase.store(.done, .release);
    try testing.expectEqual(null, lane.due());

    lane.limits = .{ .idle_timeout_s = 5 };
    activity.last_ms.store(output.now(io) - 5_000, .release);
    // Finding room for a lane is no silence of the lane.
    lane.phase.store(.starting, .release);
    try testing.expectEqual(null, lane.due());
    lane.phase.store(.running, .release);
    try testing.expectEqual(.idle_timeout, lane.due());
    activity.touch();
    try testing.expectEqual(null, lane.due());
    // A driver that never starts the lane has a limit of its own.
    lane.limits = .{};
    lane.begin -= START_LIMIT_S * 1000;
    try testing.expectEqual(null, lane.due());
    lane.phase.store(.starting, .release);
    try testing.expectEqual(.timeout, lane.due());
}
