//! `jig lane _worker`: the side of `JIG1` that runs a lane, as processes of this
//! machine. It serves one request for each connection.
//!
//! It holds no limits and says so: a lane that needs any is refused. The end of its
//! input means that nobody waits any more. The command, and what it started, never
//! outlives this process.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const config = @import("config.zig");
const contract = @import("contract.zig");
const git = @import("git.zig");
const output = @import("output.zig");
const place = @import("place.zig");
const process = @import("process.zig");
const proto = @import("proto.zig");
const receipt = @import("receipt.zig");
const shim = @import("shim.zig");
const signals = @import("../wrap/signals.zig");
const stage = @import("stage.zig");
const target = @import("target.zig");
const Reply = proto.Reply;
const Request = proto.Request;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const command = "_worker";
/// Input that waits for the command. This is more than what is on its way over `ssh`,
/// so that a `cancel` behind the input is seen although the command reads nothing.
const QUEUE_BYTES = 8 * 1024 * 1024;
const POLL_MS = 50;

const Worker = struct {
    arena: Allocator,
    io: Io,
    environ: *Environ.Map,
    reader: Io.File.Reader,
    frame: *[proto.MAX_CONTROL_BYTES]u8,
    writer: Io.File.Writer,
    /// Both streams of the command are written at the same time.
    mutex: Io.Mutex = .init,
    activity: output.Activity,
    /// Set when a frame may have been sent in part, after which no other can follow.
    is_cut: bool = false,
    stdin: Io.Queue(u8),
    /// Set when the command took something out of `stdin`.
    has_room: Io.Event = .unset,
    /// Set when the lane has to stop.
    stop: Io.Event = .unset,
    /// Stdout belongs to the command alone, so that of a hook goes to stderr.
    is_hook: bool = false,

    fn send(self: *Worker, tag: proto.Tag, bytes: []const u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.is_cut) return error.ConnectionCut;
        errdefer self.is_cut = true;
        try proto.writeFrame(&self.writer.interface, tag, &.{bytes});
        try self.writer.interface.flush();
    }

    fn reply(self: *Worker, message: Reply) !void {
        try self.send(.control, try proto.encode(self.arena, message));
    }

    fn refuse(self: *Worker, unmet: []const []const u8, message: []const u8) !void {
        try self.reply(.{ .refused = .{ .unmet = unmet, .message = message } });
    }

    /// Null once the other side is gone.
    fn next(self: *Worker) !?Request {
        const frame = try proto.readFrame(&self.reader.interface, self.frame) orelse return null;
        if (frame.tag != .control) return error.OutOfOrder;
        return try proto.decode(Request, self.arena, frame.payload);
    }

    /// Where runs and workspaces of this user are.
    fn root(self: *const Worker, kind: []const u8, name: []const u8) ![]const u8 {
        const home = target.homeOf(self.environ) orelse return error.NoHomeDirectory;
        return path.join(self.arena, &.{ home, ".jig-lanes", ".worker", kind, name });
    }

    fn serve(self: *Worker) !void {
        switch (try self.next() orelse return) {
            .check => |request| if (request.needs.len > 0) try self.refuse(request.needs, no_limits) else try self.reply(.{ .accepted = .{ .enforced = &.{} } }),
            .reap => |request| try self.reap(&request),
            .run => |request| try self.run(&request),
            .start, .file_end, .cancel => return error.OutOfOrder,
        }
    }

    /// A run cleans up after itself, unless it was killed.
    fn reap(self: *Worker, request: *const Request.Reap) !void {
        if (!config.isName(request.run_id)) return self.refuse(&.{}, "this is no id of a run");
        const dir = try self.root("runs", request.run_id);
        if (!try place.exists(self.io, dir)) return self.reply(.{ .reaped = .{ .found = false } });
        const lock = lockOf(self, dir) catch |err| return self.refuse(&.{}, if (err == error.WouldBlock) "the run is still active" else @errorName(err));
        lock.close(self.io);
        try Io.Dir.cwd().deleteTree(self.io, dir);
        try self.reply(.{ .done = .{} });
    }

    fn run(self: *Worker, request: *const Request.Run) !void {
        const io = self.io;
        const cwd = Io.Dir.cwd();
        if (problemOf(request)) |problem| return self.refuse(&.{}, problem);
        if (request.needs.len > 0) return self.refuse(request.needs, no_limits);

        const dir = try self.root("runs", request.run_id);
        if (try place.exists(io, dir)) return self.refuse(&.{}, "there is a run with this id already");
        try cwd.createDirPath(io, dir);
        const lock = try lockOf(self, dir);
        var is_held = true;
        // Windows deletes no open file, so the lock goes first.
        defer if (is_held) self.discard(dir, lock);
        const kept: ?struct { dir: []const u8, lock: Io.File } = if (request.workspace_ref) |ref| kept: {
            if (!config.isName(ref)) return self.refuse(&.{}, "a workspace needs a plain name here");
            const kept_dir = try self.root("workspaces", ref);
            try cwd.createDirPath(io, kept_dir);
            break :kept .{ .dir = kept_dir, .lock = lockOf(self, kept_dir) catch |err|
                return self.refuse(&.{}, if (err == error.WouldBlock) "the workspace is in use" else @errorName(err)) };
        } else null;
        defer if (kept) |own| own.lock.close(io);
        const work_path = try path.join(self.arena, &.{ if (kept) |own| own.dir else dir, "work" });
        const temp = try path.join(self.arena, &.{ dir, "tmp" });
        for ([_][]const u8{ work_path, temp }) |sub| try cwd.createDirPath(io, sub);

        try self.reply(.{ .accepted = .{ .enforced = &.{} } });
        try self.reply(.{ .leased = .{
            .lease_id = request.run_id,
            .host_id = try process.hostName(self.arena, self.environ),
            .runtime_kind = "process",
            .workspace_ref = request.workspace_ref,
        } });
        if (request.stage.len > 0) {
            self.fill(work_path, request.stage) catch |err| return if (err == error.Gone) {} else self.refuse(&.{}, try self.arena.print("the staged files did not arrive: {t}", .{err}));
        }
        switch (try self.next() orelse return) {
            .start => {},
            .cancel => return,
            else => return error.OutOfOrder,
        }

        for (git.local_variables) |name| _ = self.environ.swapRemove(name);
        for (request.env.map.keys(), request.env.map.values()) |name, value| try self.environ.put(name, value);
        for (config.temp_variables) |name| try self.environ.put(name, temp);
        try self.reply(.{ .started = .{} });
        const done = try self.perform(request, work_path);
        self.discard(dir, lock);
        is_held = false;
        try self.reply(.{ .done = done });
    }

    fn discard(self: *Worker, dir: []const u8, lock: Io.File) void {
        lock.close(self.io);
        Io.Dir.cwd().deleteTree(self.io, dir) catch |err| self.complain("{s} is left behind: {t}", .{ dir, err });
    }

    /// For people. What the command writes goes another way.
    fn complain(self: *Worker, comptime format: []const u8, args: anytype) void {
        var stderr = process.stdFile(Io.File.stderr()).writerStreaming(self.io, &.{});
        stderr.interface.print("jig lane " ++ command ++ ": " ++ format ++ "\n", args) catch {};
    }

    /// Puts the staged files into the workspace once all of them are here. A workspace
    /// that is kept stays as it was when they do not arrive.
    fn fill(self: *Worker, work_path: []const u8, files: []const proto.StagedFile) !void {
        const io = self.io;
        const cwd = Io.Dir.cwd();
        // Next to the workspace, so that they can be moved. Its lock guards this too.
        const dir_path = try path.join(self.arena, &.{ path.dirname(work_path).?, "incoming" });
        // A worker that was killed can have left one.
        try cwd.deleteTree(io, dir_path);
        defer cwd.deleteTree(io, dir_path) catch |err| self.complain("{s} is left behind: {t}", .{ dir_path, err });
        var dir = try cwd.createDirPathOpen(io, dir_path, .{});
        defer dir.close(io);
        const incoming: stage.Incoming = .{ .io = io, .dir = dir };
        try self.receive(incoming, files);
        const sub_paths = try self.arena.alloc([]const u8, files.len);
        for (sub_paths, files) |*sub_path, *file| sub_path.* = file.path;
        var work = try cwd.openDir(io, work_path, .{});
        defer work.close(io);
        try incoming.commit(work, sub_paths);
    }

    /// Takes the staged files in the order of the request, and checks them.
    fn receive(self: *Worker, incoming: stage.Incoming, files: []const proto.StagedFile) !void {
        const io = self.io;
        var current: ?struct { file: Io.File, idx: usize, size: u64 = 0, hash: Sha256 = .init(.{}) } = null;
        defer if (current) |*open| open.file.close(io);
        while (true) {
            const frame = try proto.readFrame(&self.reader.interface, self.frame) orelse return error.Gone;
            const part: ?proto.File = switch (frame.tag) {
                .file => try proto.fileOf(frame.payload),
                .control => switch (try proto.decode(Request, self.arena, frame.payload)) {
                    .file_end => null,
                    .cancel => return error.Gone,
                    else => return error.OutOfOrder,
                },
                else => return error.OutOfOrder,
            };
            if (current) |*open| if (part == null or part.?.idx != open.idx) {
                const wanted = &files[open.idx];
                if (open.size != wanted.size) return error.WrongSize;
                if (!std.mem.eql(u8, &std.fmt.bytesToHex(open.hash.finalResult(), .lower), wanted.sha256)) return error.WrongDigest;
            };
            const own = part orelse return if (current == null or current.?.idx + 1 != files.len) error.MissingFile;
            if (current == null or own.idx != current.?.idx) {
                const expected = if (current) |*open| open.idx + 1 else 0;
                if (own.idx != expected or expected == files.len) return error.OutOfOrder;
                const file = try incoming.create(expected, files[expected].mode);
                if (current) |*open| open.file.close(io);
                current = .{ .file = file, .idx = expected };
            }
            const open = &current.?;
            if (own.bytes.len > files[open.idx].size - open.size) return error.WrongSize;
            try open.file.writeStreamingAll(io, own.bytes);
            open.hash.update(own.bytes);
            open.size += own.bytes.len;
        }
    }

    /// Runs the hooks and the command.
    fn perform(self: *Worker, request: *const Request.Run, work: []const u8) !Reply.Done {
        const io = self.io;
        try process.enterJob();
        signals.note();
        var group: Io.Group = .init;
        defer group.cancel(io);
        try group.concurrent(io, listen, .{self});
        try group.concurrent(io, heed, .{self});

        const begin = output.now(io);
        var done: Reply.Done = .{ .exit_code = receipt.EXIT_LANE };
        var hooks_passed = true;
        for (request.before) |hook| {
            if (self.stop.isSet()) {
                hooks_passed = false;
                break;
            }
            hooks_passed = hooks_passed and (try self.execute(hook.argv, work, begin, request.deadline_s, true)).exit_code == 0;
            if (!hooks_passed) break;
        }
        if (hooks_passed and !self.stop.isSet()) done = try self.execute(request.argv, work, begin, request.deadline_s, false);
        self.stdin.close(io);
        // Nobody waits for them when the lane was stopped.
        for (request.after) |hook| if (!self.stop.isSet()) {
            if ((try self.execute(hook.argv, work, begin, request.deadline_s, true)).exit_code != 0) hooks_passed = false;
        };
        // The command keeps the last word when it failed itself.
        if (!hooks_passed and done.exit_code == 0) done.exit_code = receipt.EXIT_LANE;
        return done;
    }

    fn execute(self: *Worker, argv: []const []const u8, work: []const u8, begin: i64, deadline_s: ?u32, is_hook: bool) !Reply.Done {
        const io = self.io;
        const deadline_ms: ?i64 = if (deadline_s) |seconds| blk: {
            const end_ms = begin + @as(i64, seconds) * 1000;
            if (output.now(io) >= end_ms) {
                self.stop.set(io);
                return .{ .exit_code = receipt.EXIT_LANE };
            }
            break :blk end_ms;
        } else null;
        self.is_hook = is_hook;
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = work },
            .environ_map = self.environ,
            .stdin = if (is_hook) .ignore else .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = process.own_group,
            .request_resource_usage_statistics = true,
        }) catch |err| {
            try self.send(.stderr, try self.arena.print("jig lane: cannot start {s}: {t}\n", .{ path.basename(argv[0]), err }));
            return .{ .exit_code = if (err == error.FileNotFound) shim.EXIT_NOT_FOUND else shim.EXIT_DENIED };
        };
        // Also closes the pipes that nobody else has taken yet.
        errdefer process.abandon(io, &child, .group);
        var feeder: Io.Group = .init;
        defer feeder.cancel(io);
        if (child.stdin) |file| {
            try feeder.concurrent(io, feed, .{ self, file });
            child.stdin = null;
        }
        const outputs: [2]?Io.File = .{ child.stdout, child.stderr };
        child.stdout = null;
        child.stderr = null;
        const ending = try process.watch(io, child.id.?, .{
            .deadline_ms = deadline_ms,
            .sink = .{ .context = self, .activity = &self.activity, .writeFn = pass },
            .outputs = outputs,
            .stop = &self.stop,
        });
        if (ending != .exited) self.stop.set(io);
        const ended = try process.reap(io, &child);
        return .{
            .exit_code = if (ended.exit_code) |code| code else null,
            .signal = if (ended.signal) |signal| @intCast(@backingInt(signal)) else null,
            .memory_peak_bytes = ended.memory_peak_bytes,
        };
    }

    fn pass(context: *anyopaque, stream: output.Stream, bytes: []const u8) anyerror!void {
        const self: *Worker = @ptrCast(@alignCast(context));
        return self.send(if (stream == .stderr or self.is_hook) .stderr else .stdout, bytes);
    }

    /// Hands input on to the queue, until the other side cancels or is gone.
    fn listen(self: *Worker) Io.Cancelable!void {
        while (true) {
            const frame = proto.readFrame(&self.reader.interface, self.frame) catch null orelse break;
            if (frame.tag != .stdin) break;
            if (frame.payload.len == 0) self.stdin.close(self.io) else self.enqueue(frame.payload) catch |err| switch (err) {
                error.Canceled => |e| return e,
                // The command does not read any more.
                error.Closed => {},
                error.HungUp => break,
            };
        }
        self.stop.set(self.io);
    }

    /// Waits for room without losing sight of the other side, because the command may
    /// never read.
    fn enqueue(self: *Worker, bytes: []const u8) error{ Canceled, Closed, HungUp }!void {
        var rest = bytes;
        while (true) {
            self.has_room.reset();
            rest = rest[try self.stdin.put(self.io, rest, 0)..];
            if (rest.len == 0) return;
            if (isHungUp(self.reader.file)) return error.HungUp;
            self.has_room.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(POLL_MS), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => |e| return e,
            };
        }
    }

    fn feed(self: *Worker, file: Io.File) Io.Cancelable!void {
        defer file.close(self.io);
        var buffer: [16 * 1024]u8 = undefined;
        while (true) {
            const len = self.stdin.get(self.io, &buffer, 1) catch |err| return if (err == error.Canceled) error.Canceled;
            self.has_room.set(self.io);
            file.writeStreamingAll(self.io, buffer[0..len]) catch |err| {
                self.stdin.close(self.io);
                return if (err == error.Canceled) error.Canceled;
            };
        }
    }

    fn heed(self: *Worker) Io.Cancelable!void {
        while (!signals.noted()) try self.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        self.stop.set(self.io);
    }
};

const no_limits = "this worker starts plain processes, and enforces nothing";

/// Whether the other end of a connection is closed, although there still is something
/// to read. Windows cannot tell, and has to wait for the deadline.
fn isHungUp(file: Io.File) bool {
    if (builtin.os.tag == .windows) return false;
    const POLL = std.posix.POLL;
    // For a socket, which `sshd` can use in place of a pipe.
    const RDHUP = if (builtin.os.tag == .linux) 0x2000 else 0;
    // macOS/BSD poll needs POLL.IN to report POLL.HUP while unread bytes remain buffered.
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = POLL.IN | RDHUP, .revents = 0 }};
    _ = std.posix.poll(&fds, 0) catch return false;
    return fds[0].revents & (POLL.HUP | POLL.ERR | RDHUP) != 0;
}

fn lockOf(self: *Worker, dir: []const u8) !Io.File {
    return Io.Dir.cwd().createFile(self.io, try path.join(self.arena, &.{ dir, "lock" }), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
}

/// Says why a request cannot be served by anyone, or null.
fn problemOf(request: *const Request.Run) ?[]const u8 {
    if (!config.isName(request.run_id)) return "this is no id of a run";
    if (!config.isArgv(request.argv)) return "the command names no program";
    for ([_][]const proto.Hook{ request.before, request.after }) |hooks| {
        for (hooks) |hook| if (!config.isArgv(hook.argv)) return "a hook names no program";
    }
    for (request.env.map.keys(), request.env.map.values()) |name, value| {
        if (name.len == 0 or std.mem.findAny(u8, name, "=\x00") != null or std.mem.findScalar(u8, value, 0) != null) return "a variable cannot be set";
    }
    if (request.stage.len > stage.MAX_FILES) return "too many staged files";
    for (request.stage, 0..) |*file, index| {
        if (file.idx != index) return "the staged files are out of order";
        if (!stage.isBelow(file.path)) return "the path of a staged file leads out of the workspace";
    }
    if (request.workspace_ref) |ref| if (!contract.isRef(ref)) return config.bad_ref;
    return null;
}

pub fn main(arena: Allocator, io: Io, environ: *Environ.Map) !u8 {
    const self = try arena.create(Worker);
    self.* = .{
        .arena = arena,
        .io = io,
        .environ = environ,
        .reader = process.stdFile(Io.File.stdin()).readerStreaming(io, try arena.alloc(u8, 16 * 1024)),
        .frame = try arena.create([proto.MAX_CONTROL_BYTES]u8),
        .writer = process.stdFile(Io.File.stdout()).writerStreaming(io, try arena.alloc(u8, 4096)),
        .activity = .init(io),
        .stdin = .init(try arena.alloc(u8, QUEUE_BYTES)),
    };
    try self.writer.interface.writeAll(proto.magic);
    try self.writer.interface.flush();
    try proto.readMagic(&self.reader.interface);
    try self.serve();
    return 0;
}

const testing = std.testing;

test "a request that leads out of its workspace is refused before it gets one" {
    const good: Request.Run = .{ .run_id = "r1", .argv = &.{"x"}, .stage = &.{.{ .idx = 0, .path = "a/b", .mode = 420, .size = 0, .sha256 = "" }} };
    try testing.expectEqual(null, problemOf(&good));
    for ([_][]const u8{ "../escape", "/etc/passwd", "a/../../b", "" }) |sub_path| {
        var bad = good;
        bad.stage = &.{.{ .idx = 0, .path = sub_path, .mode = 420, .size = 0, .sha256 = "" }};
        try testing.expect(problemOf(&bad) != null);
    }
    var bad: [4]Request.Run = @splat(good);
    bad[0].run_id = "../r";
    bad[1].argv = &.{};
    bad[2].before = &.{.{ .argv = &.{""} }};
    bad[3].stage = &.{.{ .idx = 1, .path = "a", .mode = 420, .size = 0, .sha256 = "" }};
    for (&bad) |*request| try testing.expect(problemOf(request) != null);
}

/// Lets only some tasks start.
const Scarce = struct {
    var left: usize = 0;

    fn groupConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
        if (left == 0) return error.ConcurrencyUnavailable;
        left -= 1;
        return testing.io.vtable.groupConcurrent(userdata, group, context, alignment, start);
    }

    fn openFiles() !usize {
        var dir = try Io.Dir.cwd().openDir(testing.io, "/proc/self/fd", .{ .iterate = true });
        defer dir.close(testing.io);
        var entries = dir.iterate();
        var count: usize = 0;
        while (try entries.next(testing.io)) |_| count += 1;
        return count;
    }

    /// Those of this process, with the ones that have ended and were not reaped.
    fn children() !usize {
        var dir = try Io.Dir.cwd().openDir(testing.io, "/proc", .{ .iterate = true });
        defer dir.close(testing.io);
        var entries = dir.iterate();
        var count: usize = 0;
        while (try entries.next(testing.io)) |entry| {
            if (!std.ascii.isDigit(entry.name[0])) continue;
            var buffer: [1024]u8 = undefined;
            var name: [64]u8 = undefined;
            // Others end at any time.
            const text = dir.readFile(testing.io, try std.fmt.bufPrint(&name, "{s}/stat", .{entry.name}), &buffer) catch continue;
            // After the name of the program, which can be anything: the state and the parent.
            var fields = std.mem.tokenizeScalar(u8, text[(std.mem.findScalarLast(u8, text, ')') orelse continue) + 1 ..], ' ');
            _ = fields.next();
            const parent = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
            count += @intFromBool(parent == std.os.linux.getpid());
        }
        return count;
    }
};

test "a command that cannot be looked after is ended, and its pipes are closed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try testing.environ.createMap(arena);
    var vtable = testing.io.vtable.*;
    vtable.groupConcurrent = Scarce.groupConcurrent;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var null_file = try Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io);
    const cwd = try std.process.currentPathAlloc(io, arena);
    const before = try Scarce.openFiles();
    const children = try Scarce.children();
    // For its input, both outputs, its end, the time limit and the signal to stop.
    for (0..6) |count| {
        Scarce.left = count;
        var worker: Worker = .{
            .arena = arena,
            .io = io,
            .environ = &environ,
            .reader = null_file.readerStreaming(io, &.{}),
            .frame = undefined,
            .writer = null_file.writerStreaming(io, &.{}),
            .activity = .init(io),
            .stdin = .init(try arena.alloc(u8, 64)),
        };
        const begin = output.now(io);
        try testing.expectError(error.ConcurrencyUnavailable, worker.execute(&.{ "sleep", "30" }, cwd, begin, 60, false));
        try testing.expectEqual(before, try Scarce.openFiles());
        try testing.expect(output.now(io) - begin < 20_000);
        try testing.expectEqual(children, try Scarce.children());
    }
}
