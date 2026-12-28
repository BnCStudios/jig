//! Runs `jig govern` in several processes that meet in one directory. There is no
//! shell in it, and the amount of memory is made up, so it runs the same everywhere.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Child = std.process.Child;
const path = std.fs.path;
const testing = std.testing;
const paths = @import("paths");

const MAX_OUTPUT_BYTES: usize = 1024 * 1024;
const gib: u64 = 1024 * 1024 * 1024;
const io = testing.io;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    arena: Allocator,
    root: []const u8,
    jig: []const u8,
    probe: []const u8,
    environ: std.process.Environ.Map,

    /// Two jobs in all.
    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.arena = self.arena_state.allocator();
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", self.arena);
        self.jig = try Io.Dir.cwd().realPathFileAlloc(io, paths.jig, self.arena);
        self.probe = try Io.Dir.cwd().realPathFileAlloc(io, paths.probe, self.arena);
        self.environ = try testing.environ.createMap(self.arena);
        // This test can itself run under a governor.
        for ([_][]const u8{ "JIG_GOVERN_GRANT", "JIG_GOVERN_JOBS", "JIG_GOVERN_MEMORY" }) |name| _ = self.environ.swapRemove(name);
        try self.environ.put("JIG_GOVERN_DIR", try self.at("govern"));
        try self.tmp.dir.createDirPath(io, "govern");
        try self.limits(".{ .jobs = 2 }");
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn at(self: *Fixture, sub_path: []const u8) ![]const u8 {
        return path.join(self.arena, &.{ self.root, sub_path });
    }

    fn limits(self: *Fixture, text: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "govern/govern.zon", .data = text });
    }

    /// `used` is what each running build has of what it reserved.
    fn memory(self: *Fixture, available: u64, total: u64, used: u64) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "memory", .data = try self.arena.print("{d} {d} {d}", .{ available, total, used }) });
        try self.environ.put("GOVERN_PROBE_MEMORY", try self.at("memory"));
    }

    fn exists(self: *Fixture, name: []const u8) bool {
        self.tmp.dir.access(io, name, .{}) catch return false;
        return true;
    }

    fn exec(self: *Fixture, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(self.arena, io, .{
            .argv = argv,
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
    }

    /// `jig govern <options> -- <probe> <command>`.
    fn argvOf(self: *Fixture, options: []const []const u8, command: []const []const u8) ![]const []const u8 {
        return std.mem.concat(self.arena, []const u8, &.{ &.{ self.probe, "govern" }, options, &.{ "--", self.probe }, command });
    }

    fn run(self: *Fixture, options: []const []const u8, command: []const []const u8) !std.process.RunResult {
        return self.exec(try self.argvOf(options, command));
    }

    /// Runs `wait` under a governor, and returns once it runs.
    fn holder(self: *Fixture, options: []const []const u8) !Holder {
        return self.holderOf(options, &.{"wait"});
    }

    /// The same for a command that writes the number of a process.
    fn holderOf(self: *Fixture, options: []const []const u8, command: []const []const u8) !Holder {
        var child = try std.process.spawn(io, .{
            .argv = try self.argvOf(options, command),
            .environ_map = &self.environ,
            .stdin = .pipe,
            .stdout = .pipe,
            // Of its own, as a shell or a timeout starts it.
            .pgid = if (builtin.os.tag == .windows) null else 0,
        });
        errdefer child.kill(io);
        var buffer: [32]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &buffer);
        const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
        return .{ .child = child, .pid = try std.fmt.parseInt(u32, line, 10) };
    }
};

const Holder = struct {
    /// The governor.
    child: Child,
    /// Of the command.
    pid: u32,

    /// Lets the command end.
    fn finish(self: *Holder) !void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        try testing.expectEqual(Child.Term{ .exited = 0 }, try self.child.wait(io));
    }

    /// Ends the governor without giving it a chance to do anything. Keeps the input
    /// of the command open, which therefore does not end by itself.
    fn killGovernor(self: *Holder) !void {
        if (builtin.os.tag == .windows) {
            if (!TerminateProcess(self.child.id.?, 1).toBool()) return error.NotKilled;
        } else try std.posix.kill(self.child.id.?, .KILL);
    }
};

extern "kernel32" fn TerminateProcess(process: std.os.windows.HANDLE, code: u32) callconv(.winapi) std.os.windows.BOOL;

fn expectExit(code: u8, result: std.process.RunResult) !void {
    errdefer std.debug.print("{f}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
    try testing.expectEqual(Child.Term{ .exited = code }, result.term);
}

fn expectIn(text: []const u8, wanted: []const u8) !void {
    errdefer std.debug.print("wanted: {s}\nin:\n{s}\n", .{ wanted, text });
    try testing.expect(std.mem.find(u8, text, wanted) != null);
}

test "eight commands share two jobs, never more and not less" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(io, "log");
    const log = try fixture.at("log");
    var children: [8]Child = undefined;
    var started: usize = 0;
    defer for (children[0..started]) |*child| child.kill(io);
    for (&children, 0..) |*child, index| {
        child.* = try std.process.spawn(io, .{
            .argv = try fixture.argvOf(&.{ "--jobs", "1", "--wait", "60s" }, &.{ "hold", log, try fixture.arena.print("{d}", .{index}) }),
            .environ_map = &fixture.environ,
            .stderr = .ignore,
        });
        started += 1;
    }
    for (&children) |*child| try testing.expectEqual(Child.Term{ .exited = 0 }, try child.wait(io));

    var spans: [children.len][2]i64 = undefined;
    for (&spans, 0..) |*span, index| {
        var buffer: [64]u8 = undefined;
        const text = try fixture.tmp.dir.readFile(io, try fixture.arena.print("log/{d}.time", .{index}), &buffer);
        const start, const end = std.mem.cutScalar(u8, text, ' ').?;
        span.* = .{ try std.fmt.parseInt(i64, start, 10), try std.fmt.parseInt(i64, end, 10) };
    }
    // The most that ran at once did so when one of them started.
    var most: usize = 0;
    for (spans) |at| {
        var running: usize = 0;
        for (spans) |span| {
            // Ending and starting in the same millisecond is no overlap.
            if (span[0] <= at[0] and at[0] < span[1]) running += 1;
        }
        most = @max(most, running);
    }
    errdefer std.debug.print("{any}\n", .{spans});
    try testing.expectEqual(2, most);
}

test "a governor that is killed leaves neither its seat nor its command behind" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    var holder = try fixture.holder(&.{});
    defer holder.child.kill(io);
    try expectExit(125, try fixture.run(&.{ "--wait", "0s" }, &.{ "exit", "0" }));

    const begin = Io.Clock.awake.now(io);
    try holder.killGovernor();
    try expectExit(7, try fixture.run(&.{ "--wait", "20s" }, &.{ "exit", "7" }));
    const took = begin.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    errdefer std.debug.print("took {d} ms\n", .{took});
    // Less than it takes until the command is ended by force.
    try testing.expect(took < 4000);
    // On POSIX, the seat was not free before the command was gone.
    if (builtin.os.tag != .windows) try testing.expectError(error.ProcessNotFound, std.posix.kill(@intCast(holder.pid), @fromBackingInt(0)));
    // Nobody has the output open any more.
    var buffer: [16]u8 = undefined;
    var reader = holder.child.stdout.?.readerStreaming(io, &buffer);
    try testing.expectEqual(0, try reader.interface.discardRemaining());
}

test "no seat is free while something that the command started still runs" {
    // On Windows, nothing outlives the job.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const Row = struct { signal: std.posix.SIG, is_group: bool, manner: []const u8 };
    for ([_]Row{
        .{ .signal = .KILL, .is_group = false, .manner = "stubborn" },
        // What a timeout does.
        .{ .signal = .KILL, .is_group = true, .manner = "tame" },
        .{ .signal = .TERM, .is_group = false, .manner = "stubborn" },
        .{ .signal = .TERM, .is_group = true, .manner = "tame" },
    }) |row| {
        errdefer std.debug.print("{t} to {s}, {s}\n", .{ row.signal, if (row.is_group) "a group" else "one process", row.manner });
        // The command itself ends at SIGTERM, and what it has started does not have to.
        var holder = try fixture.holderOf(&.{}, &.{ "tree", row.manner });
        defer holder.child.kill(io);
        defer std.posix.kill(@intCast(holder.pid), .KILL) catch {};
        const governor = holder.child.id.?;
        try std.posix.kill(if (row.is_group) -governor else governor, row.signal);
        try expectExit(7, try fixture.run(&.{ "--wait", "30s" }, &.{ "exit", "7" }));
        try testing.expectError(error.ProcessNotFound, std.posix.kill(@intCast(holder.pid), @fromBackingInt(0)));
    }
}

test "the keys of a terminal reach a command in its own process group" {
    // The test makes a terminal with system calls.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const Row = struct { []const u8, []const []const u8, u8 };
    for ([_]Row{
        .{ "\x03", &.{ "stay", "tame" }, 130 },
        // The end of the input, so the command has to be able to read from there.
        .{ "\x04", &.{"wait"}, 0 },
        .{ "\x03", &.{"wait"}, 130 },
    }) |row| {
        const result = try fixture.exec(try std.mem.concat(fixture.arena, []const u8, &.{ &.{ fixture.probe, "terminal", row[0] }, row[1] }));
        try expectExit(row[2], result);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, result.stdout, "\n"), 10);
        try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
        try expectExit(0, try fixture.run(&.{ "--wait", "0s" }, &.{ "exit", "0" }));
    }
}

test "a command that does not get its turn is not started" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    var holder = try fixture.holder(&.{ "--jobs", "2" });
    defer holder.child.kill(io);
    const result = try fixture.run(&.{ "--jobs", "1", "--wait", "1s" }, &.{ "touch", try fixture.at("ran") });
    try expectExit(125, result);
    try testing.expect(!fixture.exists("ran"));
    try expectIn(result.stderr, "jig govern: not started, waited 1s: not enough free jobs for 1 job; pid ");
    try expectIn(result.stderr, " holds 2 jobs for ");
    try holder.finish();
    try expectExit(0, try fixture.run(&.{ "--jobs", "1", "--wait", "0s" }, &.{ "touch", try fixture.at("ran") }));
    try testing.expect(fixture.exists("ran"));
}

test "a small command does not overtake a large one that waits" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const small = [_][]const u8{ "--jobs", "1", "--wait", "0s" };
    var holder = try fixture.holder(&.{ "--jobs", "1" });
    defer holder.child.kill(io);
    try expectExit(0, try fixture.run(&small, &.{ "exit", "0" }));
    var large = try std.process.spawn(io, .{
        .argv = try fixture.argvOf(&.{ "--jobs", "2", "--wait", "60s" }, &.{ "touch", try fixture.at("large") }),
        .environ_map = &fixture.environ,
        .stderr = .ignore,
    });
    defer large.kill(io);
    for (0..100) |_| {
        const result = try fixture.exec(&.{ fixture.probe, "govern", "status" });
        if (std.mem.find(u8, result.stdout, "\twaiting\t2 jobs\t") != null) break;
        try io.sleep(.fromMilliseconds(20), .awake);
    } else return error.NothingHappened;
    const refused = try fixture.run(&small, &.{ "exit", "0" });
    try expectExit(125, refused);
    try expectIn(refused.stderr, "others are first for 1 job; pid ");
    try testing.expect(!fixture.exists("large"));
    try holder.finish();
    try testing.expectEqual(Child.Term{ .exited = 0 }, try large.wait(io));
    try testing.expect(fixture.exists("large"));
}

test "requests and limits that cannot work are errors at once" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const command = [_][]const u8{ "touch", try fixture.at("ran") };
    const oversize = try fixture.run(&.{ "--jobs", "3" }, &command);
    try expectExit(125, oversize);
    try expectIn(oversize.stderr, "3 jobs can never be granted, the limit is 2");
    const looser = try fixture.run(&.{ "--max-jobs", "3" }, &command);
    try expectExit(125, looser);
    try expectIn(looser.stderr, "only make it stricter");
    const unknown = try fixture.run(&.{ "--memory", "1G" }, &command);
    try expectExit(125, unknown);
    try expectIn(unknown.stderr, "available memory is unknown");
    try fixture.memory(8 * gib, 8 * gib, 0);
    const large = try fixture.run(&.{ "--memory", "8G" }, &command);
    try expectExit(125, large);
    try expectIn(large.stderr, "can never be granted: 8.0G and 1.0G to keep free, of 8.0G");
    for ([_][]const u8{ ".{ .jobs = 0 }", ".{ .jobs = 2, .keep_free = \"lots\" }", ".{ .job = 2 }", ".{" }) |text| {
        try fixture.limits(text);
        const malformed = try fixture.run(&.{}, &command);
        try expectExit(125, malformed);
        try expectIn(malformed.stderr, "govern.zon");
    }
    try testing.expect(!fixture.exists("ran"));
}

test "a build that has not allocated yet counts with what it reserved" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.limits(".{ .jobs = 8, .keep_free = \"2G\" }");
    try fixture.memory(10 * gib, 32 * gib, 0);
    var holder = try fixture.holder(&.{ "--jobs", "1", "--memory", "4G" });
    defer holder.child.kill(io);
    // 10 are available, 4 of them are promised, and 2 stay free.
    const refused = try fixture.run(&.{ "--jobs", "1", "--memory", "5G", "--wait", "0s" }, &.{ "exit", "0" });
    try expectExit(125, refused);
    try expectIn(refused.stderr, "not enough free memory for 1 job and 5.0G (available 10.0G, to keep free 2.0G); pid ");
    try expectExit(0, try fixture.run(&.{ "--jobs", "1", "--memory", "4G", "--wait", "0s" }, &.{ "exit", "0" }));
    // Once it has allocated 3 of its 4, those are gone from what is available.
    try fixture.memory(7 * gib, 32 * gib, 3 * gib);
    try expectExit(0, try fixture.run(&.{ "--jobs", "1", "--memory", "4G", "--wait", "0s" }, &.{ "exit", "0" }));
    try expectExit(125, try fixture.run(&.{ "--jobs", "1", "--memory", "5G", "--wait", "0s" }, &.{ "exit", "0" }));
    // The limit holds for a command that names no memory.
    try fixture.memory(5 * gib, 32 * gib, 0);
    try expectExit(125, try fixture.run(&.{ "--jobs", "1", "--wait", "0s" }, &.{ "exit", "0" }));
    try holder.finish();
    try expectExit(0, try fixture.run(&.{ "--jobs", "1", "--wait", "0s" }, &.{ "exit", "0" }));
}

test "a governor inside of another one runs on the same grant" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const names = [_][]const u8{ "env", "JIG_GOVERN_JOBS", "JIG_GOVERN_MEMORY", "JIG_GOVERN_DIR" };
    const inner = [_][]const u8{ "govern", "--wait", "0s", "--jobs" };
    const result = try fixture.run(&.{}, try std.mem.concat(fixture.arena, []const u8, &.{ &inner, &.{ "1", "--", fixture.probe }, &names }));
    try expectExit(0, result);
    try expectIn(result.stdout, "JIG_GOVERN_JOBS=1");
    try expectIn(result.stdout, "JIG_GOVERN_MEMORY=0");
    try expectIn(result.stdout, try fixture.arena.print("JIG_GOVERN_DIR={s}", .{try fixture.at("govern")}));
    try expectIn((try fixture.run(&.{}, &names)).stdout, "JIG_GOVERN_JOBS=2");
    // More than the outer one has would never come.
    const more = try fixture.run(&.{ "--jobs", "1" }, try std.mem.concat(fixture.arena, []const u8, &.{ &inner, &.{ "2", "--", fixture.probe, "exit", "0" } }));
    try expectExit(125, more);
    try expectIn(more.stderr, "inside of a grant of 1 job, and asks for 2");

    // A marker that is made up, or left over, helps nobody past the others.
    var holder = try fixture.holder(&.{});
    defer holder.child.kill(io);
    for ([_][]const u8{ "0-1", "1-0", "junk" }) |marker| {
        try fixture.environ.put("JIG_GOVERN_GRANT", marker);
        try expectExit(125, try fixture.run(&.{ "--wait", "0s" }, &.{ "exit", "0" }));
    }
    _ = fixture.environ.swapRemove("JIG_GOVERN_GRANT");
    try holder.finish();
}

test "a program that the command leaves running does not keep the seat" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    // Without pipes: on Windows, every program below would keep them open.
    var child = try std.process.spawn(io, .{
        .argv = try fixture.argvOf(&.{}, &.{ "leave", try fixture.at("daemon"), try fixture.at("stop") }),
        .environ_map = &fixture.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    try testing.expectEqual(Child.Term{ .exited = 0 }, try child.wait(io));
    try waitFor(fixture, "daemon");
    try expectExit(0, try fixture.run(&.{ "--wait", "0s" }, &.{ "exit", "0" }));
    // It is still there, and was not ended with the command either.
    try testing.expect(!fixture.exists("daemon.end"));
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "stop", .data = "" });
    try waitFor(fixture, "daemon.end");
}

fn waitFor(fixture: *Fixture, name: []const u8) !void {
    for (0..250) |_| {
        if (fixture.exists(name)) return;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.NothingHappened;
}

test "a signal reaches the command, and the governor ends the same way" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    for ([_]std.posix.SIG{ .TERM, .INT }) |signal| {
        // A shell ignores SIGINT for what it starts in the background, and the
        // governor would inherit that from here.
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(signal, &.{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, &old);
        defer std.posix.sigaction(signal, &old, null);
        var holder = try fixture.holder(&.{});
        defer holder.child.kill(io);
        try std.posix.kill(holder.child.id.?, signal);
        try testing.expectEqual(Child.Term{ .signal = signal }, try holder.child.wait(io));
        try testing.expectError(error.ProcessNotFound, std.posix.kill(@intCast(holder.pid), @fromBackingInt(0)));
        try expectExit(0, try fixture.run(&.{ "--wait", "0s" }, &.{ "exit", "0" }));
    }
}

test "the status shows who holds what, and not what they run" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.memory(10 * gib, 32 * gib, 0);
    var holder = try fixture.holder(&.{ "--jobs", "1", "--memory", "3G" });
    defer holder.child.kill(io);
    const busy = try fixture.exec(&.{ fixture.probe, "govern", "status" });
    try expectExit(0, busy);
    for ([_][]const u8{ "\njobs\t1 of 2\n", "\nreserved\t3.0G\n", "\navailable\t10.0G of 32.0G\n", "\tholding\t1 job\t3.0G\tsince 2" }) |wanted| try expectIn(busy.stdout, wanted);
    try testing.expect(std.mem.find(u8, busy.stdout, "wait\n") == null);
    try testing.expect(std.mem.find(u8, busy.stdout, path.basename(fixture.probe)) == null);
    try holder.finish();
    const idle = try fixture.exec(&.{ fixture.probe, "govern", "status" });
    try expectIn(idle.stdout, "\njobs\t0 of 2\n");
    try testing.expect(std.mem.find(u8, idle.stdout, "\npid ") == null);
}

test "the real jig has the command, and reads the memory of the host" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    // It takes no made-up amount.
    try fixture.memory(1, 1, 0);
    try expectExit(9, try fixture.exec(&.{ fixture.jig, "govern", "--jobs", "1", "--", fixture.probe, "exit", "9" }));
    try expectExit(127, try fixture.exec(&.{ fixture.jig, "govern", "--", "no-such-program-here" }));
    try expectExit(2, try fixture.exec(&.{ fixture.jig, "govern", "--jobs", "many", "--", "x" }));
    const result = try fixture.exec(&.{ fixture.jig, "govern", "status" });
    try expectExit(0, result);
    try expectIn(result.stdout, "\navailable\t");
    try testing.expect(std.mem.find(u8, result.stdout, "unknown") == null);
    try testing.expect(std.mem.find(u8, result.stdout, "available\t0M of 0M") == null);
}
