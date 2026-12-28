//! A driver for the tests of `jig lane`. The first word of its command line says how
//! it behaves, which is mostly badly. It writes what it gets to `driver.log` in the
//! working directory, one line for each frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("proto.zig");
const Reply = proto.Reply;

pub const Scenario = enum {
    good,
    // Before the lane has started.
    http,
    banner,
    silent,
    enforce_nothing,
    enforce_less,
    enforce_other,
    refuse,
    accept_only,
    early_output,
    early_done,
    // Frames that are none.
    cut_header,
    cut_payload,
    oversized,
    unknown_tag,
    bad_json,
    // After it.
    vanish,
    crash,
    twice,
    late_output,
    /// Breaks off in a frame after the result.
    late_part,
    /// Does not end after the result.
    linger,
    /// More output than a small file can hold.
    loud,
    no_result,
    /// Sends heartbeats, and stops when it is told to.
    hang,
    /// Sends heartbeats, and does not stop.
    stubborn,
    /// Holds the time limit by its own clock.
    punctual,
    flood,
    exit_125,
    exit_137,
    oom,
    /// Takes a while, and counts how many others do.
    gate,
    /// Has other names for the files when it reaps.
    moved,
};

const Mock = struct {
    arena: Allocator,
    io: Io,
    log: Io.File,
    reader: Io.File.Reader,
    frame: *[proto.MAX_CONTROL_BYTES]u8,

    fn write(self: *Mock, bytes: []const u8) !void {
        try Io.File.stdout().writeStreamingAll(self.io, bytes);
    }

    fn send(self: *Mock, tag: proto.Tag, bytes: []const u8) !void {
        var out: Io.Writer.Allocating = .init(self.arena);
        try proto.writeFrame(&out.writer, tag, &.{bytes});
        try self.write(out.written());
    }

    fn say(self: *Mock, reply: Reply) !void {
        try self.send(.control, try proto.encode(self.arena, reply));
    }

    fn note(self: *Mock, comptime format: []const u8, args: anytype) !void {
        try self.log.writeStreamingAll(self.io, try self.arena.print(format ++ "\n", args));
    }

    fn next(self: *Mock) !?proto.Frame {
        const frame = try proto.readFrame(&self.reader.interface, self.frame) orelse {
            try self.note("eof", .{});
            return null;
        };
        if (frame.tag != .control) try self.note("{t} {d}", .{ frame.tag, frame.payload.len });
        return frame;
    }

    fn request(self: *Mock) !?proto.Request {
        const frame = try self.next() orelse return null;
        if (frame.tag != .control) return error.OutOfOrder;
        const message = try proto.decode(proto.Request, self.arena, frame.payload);
        if (message == .cancel) try self.note("cancel {t}", .{message.cancel.reason}) else try self.note("{t}", .{message});
        return message;
    }

    /// Checks the staged files as a driver should.
    fn receive(self: *Mock, files: []const proto.StagedFile) !void {
        const hashes = try self.arena.alloc(std.crypto.hash.sha2.Sha256, files.len);
        for (hashes) |*hash| hash.* = .init(.{});
        while (true) {
            const frame = try self.next() orelse return error.EndedEarly;
            if (frame.tag == .control) break;
            const part = try proto.fileOf(frame.payload);
            hashes[part.idx].update(part.bytes);
        }
        for (hashes, files) |*hash, file| {
            if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), file.sha256)) return error.WrongDigest;
            try self.note("staged {s} {d} {o}", .{ file.path, file.size, file.mode });
        }
    }

    /// The bytes of one frame.
    fn encode(self: *Mock, reply: Reply) ![]const u8 {
        var out: Io.Writer.Allocating = .init(self.arena);
        try proto.writeFrame(&out.writer, .control, &.{try proto.encode(self.arena, reply)});
        return out.written();
    }

    /// Runs next to the rest, so it must not allocate.
    fn heartbeats(self: *Mock, frame: []const u8) Io.Cancelable!void {
        while (true) {
            self.write(frame) catch return;
            try self.io.sleep(.fromMilliseconds(100), .awake);
        }
    }

    fn run(self: *Mock, scenario: Scenario, wanted: *const proto.Request.Run) !u8 {
        const io = self.io;
        const cwd = Io.Dir.cwd();
        try cwd.writeFile(io, .{ .sub_path = "request.json", .data = try proto.encode(self.arena, proto.Request{ .run = wanted.* }) });
        switch (scenario) {
            .silent => {
                _ = try self.request();
                return 0;
            },
            .refuse => {
                try self.say(.{ .refused = .{ .unmet = &.{}, .message = "no room" } });
                return 0;
            },
            .early_output => try self.send(.stdout, "too early"),
            .early_done => try self.say(.{ .done = .{ .exit_code = 0 } }),
            .cut_header => return self.leave("\x01\x05"),
            .cut_payload => return self.leave("\x01\x05\x00\x00\x00{"),
            .oversized => return self.leave("\x02\x01\x00\x01\x00"),
            .unknown_tag => return self.leave("\x09\x00\x00\x00\x00"),
            .bad_json => try self.send(.control, "{\"t\":"),
            else => {},
        }
        const enforced: []const []const u8 = switch (scenario) {
            .enforce_nothing => &.{},
            .enforce_less => wanted.needs[1..],
            .enforce_other => other: {
                const own = try self.arena.dupe([]const u8, wanted.needs);
                own[0] = try self.arena.print("{s}0", .{own[0]});
                break :other own;
            },
            else => wanted.needs,
        };
        try self.say(.{ .accepted = .{ .enforced = enforced } });
        if (scenario == .accept_only) return 0;
        try cwd.writeFile(io, .{ .sub_path = "lease", .data = wanted.run_id });
        try self.say(.{ .leased = .{ .lease_id = "lease-9", .host_id = "host-7", .runtime_kind = "foobar", .workspace_ref = wanted.workspace_ref, .cache_ref = "cache-2" } });
        if (wanted.stage.len > 0) try self.receive(wanted.stage);
        if (try self.request() == null) return 0;
        // The receipt on disk already has the lease.
        try self.say(.{ .started = .{} });
        var done: Reply.Done = .{ .exit_code = 0 };
        switch (scenario) {
            .vanish => return 0,
            .crash => return 9,
            .hang, .stubborn => {
                var group: Io.Group = .init;
                defer group.cancel(io);
                try group.concurrent(io, heartbeats, .{ self, try self.encode(.{ .heartbeat = .{} }) });
                while (try self.next()) |frame| {
                    if (frame.tag != .control) continue;
                    try self.note("{s}", .{frame.payload});
                    if (scenario == .hang) break;
                }
                if (scenario == .stubborn) try io.sleep(.fromSeconds(60), .awake);
                done = .{ .signal = 9 };
            },
            .punctual => {
                try io.sleep(.fromSeconds(wanted.deadline_s.?), .awake);
                done = .{ .signal = 9 };
            },
            .twice => try self.say(.{ .done = done }),
            .no_result => done = .{},
            .exit_125 => done.exit_code = 125,
            .exit_137 => done.exit_code = 137,
            .oom => done = .{ .exit_code = 137, .oom_killed = true },
            .flood => {
                const line: [1023:'\n']u8 = @splat('x');
                for (0..1024) |_| try Io.File.stderr().writeStreamingAll(io, line[0..1024]);
                try self.send(.stdout, "after the flood");
            },
            .gate => try self.gate(wanted.run_id),
            .loud => {
                const block: [4096]u8 = @splat('x');
                for (0..64) |_| try self.send(.stdout, &block);
                done.workspace_ref = "ws-2";
                done.cache_ref = "cache-3";
                done.artifacts = &.{.{ .path = "out.bin", .size = 3 }};
            },
            else => {
                try self.send(.stdout, "a\x00\xff\xfe\n");
                try self.send(.stderr, "\xc3\x28\x00");
                while (try self.next()) |frame| {
                    if (frame.tag != .stdin or frame.payload.len == 0) break;
                    try self.send(.stdout, frame.payload);
                }
                done = .{
                    .exit_code = 0,
                    .memory_peak_bytes = 4096,
                    .oom_killed = false,
                    .artifact_sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                    .artifacts = &.{.{ .path = "out.bin", .size = 3 }},
                    .workspace_ref = "ws-2",
                };
            },
        }
        try self.say(.{ .done = done });
        switch (scenario) {
            .late_output => try self.send(.stdout, "more"),
            .late_part => try self.write("\x01\x05"),
            .linger => try io.sleep(.fromSeconds(60), .awake),
            else => {},
        }
        return 0;
    }

    fn leave(self: *Mock, bytes: []const u8) !u8 {
        try self.write(bytes);
        return 0;
    }

    fn gate(self: *Mock, run_id: []const u8) !void {
        const io = self.io;
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, "active");
        try cwd.createDirPath(io, "peak");
        var dir = try cwd.openDir(io, "active", .{ .iterate = true });
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = run_id, .data = "" });
        var most: usize = 0;
        for (0..20) |_| {
            var count: usize = 0;
            var entries = dir.iterate();
            while (try entries.next(io)) |_| count += 1;
            most = @max(most, count);
            try io.sleep(.fromMilliseconds(25), .awake);
        }
        try dir.deleteFile(io, run_id);
        try cwd.writeFile(io, .{ .sub_path = try self.arena.print("peak/{s}", .{run_id}), .data = try self.arena.print("{d}", .{most}) });
    }

    /// The same answer however often it is asked, once there is nothing left.
    fn reap(self: *Mock, scenario: Scenario, wanted: *const proto.Request.Reap) !void {
        const cwd = Io.Dir.cwd();
        const lease = cwd.readFileAlloc(self.io, "lease", self.arena, .limited(1024)) catch "";
        if (!std.mem.eql(u8, lease, wanted.run_id)) return self.say(.{ .reaped = .{ .found = false } });
        try cwd.deleteFile(self.io, "lease");
        try self.say(.{ .done = if (scenario == .moved) .{ .workspace_ref = "ws-3", .artifacts = &.{.{ .path = "a\nb", .size = 3 }} } else .{} });
    }
};

pub fn main(arena: Allocator, io: Io, name: []const u8) !u8 {
    const scenario = std.meta.stringToEnum(Scenario, name) orelse return 2;
    var self: Mock = .{
        .arena = arena,
        .io = io,
        .log = try Io.Dir.cwd().createFile(io, "driver.log", .{}),
        .reader = Io.File.stdin().readerStreaming(io, try arena.alloc(u8, 16 * 1024)),
        .frame = try arena.create([proto.MAX_CONTROL_BYTES]u8),
    };
    switch (scenario) {
        .http => return self.leave("HTTP/1.1 400 Bad Request\r\n\r\n"),
        .banner => return self.leave("Welcome!\n" ++ proto.magic),
        else => try self.write(proto.magic),
    }
    try proto.readMagic(&self.reader.interface);
    switch (try self.request() orelse return 0) {
        .check => |wanted| switch (scenario) {
            .refuse => try self.say(.{ .refused = .{ .unmet = wanted.needs, .message = "no room" } }),
            .enforce_nothing => try self.say(.{ .accepted = .{ .enforced = &.{} } }),
            else => try self.say(.{ .accepted = .{ .enforced = wanted.needs } }),
        },
        .reap => |wanted| try self.reap(scenario, &wanted),
        .run => |wanted| return self.run(scenario, &wanted),
        else => return 2,
    }
    return 0;
}
