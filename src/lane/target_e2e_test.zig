//! Runs lanes of the built `jig` elsewhere: through the driver of `mock.zig`, and
//! over a stand-in for `ssh` that starts a real worker.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const path = std.fs.path;
const testing = std.testing;
const e2e = @import("e2e_test.zig");
const lane_ns = @import("jig").lane;
const proto = lane_ns.proto;
const Fixture = e2e.Fixture;
const Manifest = lane_ns.batch.Manifest;
const Outcome = lane_ns.receipt.Outcome;
const Receipt = lane_ns.receipt.Receipt;
const RunResult = std.process.RunResult;
const expectExit = e2e.expectExit;
const expectIn = e2e.expectIn;

const io = testing.io;
const has_posix = builtin.os.tag != .windows;

/// With a home of its own, and `ssh` in front of the real one.
fn init() !*Fixture {
    const fixture: *Fixture = try .init();
    errdefer fixture.deinit();
    const bin = try fixture.at("fake");
    try Io.Dir.cwd().createDirPath(io, bin);
    const ssh = try path.join(fixture.arena, &.{ bin, "ssh" ++ comptime builtin.target.exeFileExt() });
    try Io.Dir.cwd().copyFile(fixture.probe, Io.Dir.cwd(), ssh, io, .{});
    try fixture.environ.put("PATH", try fixture.arena.print("{s}{c}{s}", .{ bin, path.delimiter, fixture.environ.get("PATH").? }));
    try fixture.environ.put("LANE_TEST_JIG", fixture.jig);
    const home = try fixture.at("home");
    try Io.Dir.cwd().createDirPath(io, home);
    for ([_][]const u8{ "HOME", "USERPROFILE" }) |name| try fixture.environ.put(name, home);
    return fixture;
}

/// Everything that a driver can be asked for.
const strict =
    \\.{
    \\    .name = "strict",
    \\    .needs = .{
    \\        .guarantees = .{"isolated"},
    \\        .resources = .{ .cpu_milli = 1500, .memory_mib = 512 },
    \\        .egress = .{ "example.invalid:443", "[::1]:8443" },
    \\    },
    \\}
;

/// `jig lane run` through the driver of `mock.zig`.
fn drive(fixture: *Fixture, scenario: []const u8, options: []const []const u8) !RunResult {
    return fixture.lane(try std.mem.concat(fixture.arena, []const u8, &.{
        &.{ "run", "--name", scenario, "--driver", fixture.probe, "driver", scenario }, options, &.{ "--", "x", "a b" },
    }));
}

fn expectOutcome(fixture: *Fixture, name: []const u8, outcome: Outcome, reason: []const u8) !Receipt {
    const receipt = try fixture.receipt(name);
    errdefer std.debug.print("{s}: {any} {?s}\n", .{ name, receipt.outcome, receipt.reason });
    try testing.expectEqual(outcome, receipt.outcome);
    try testing.expectEqual(.finished, receipt.state);
    try testing.expectEqual(.done, receipt.checkpoint);
    if (reason.len > 0) try expectIn(receipt.reason.?, reason);
    if (outcome != .passed and outcome != .failed) try testing.expectEqual(null, receipt.exit_code);
    return receipt;
}

fn logOf(fixture: *Fixture) ![]const u8 {
    return fixture.read(try fixture.at("app/driver.log"));
}

fn expectNotIn(text: []const u8, unwanted: []const u8) !void {
    errdefer std.debug.print("not wanted: {s}\nin:\n{s}\n", .{ unwanted, text });
    try testing.expect(std.mem.find(u8, text, unwanted) == null);
}

test "a driver gets the whole lane, and its result is in the receipt" {
    const fixture = try init();
    defer fixture.deinit();
    try fixture.profiles(strict);
    try fixture.write("app/empty", "");
    // More than one frame.
    const large = try fixture.arena.alloc(u8, 150_000);
    for (large, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    try fixture.write("app/large.bin", large);
    var child = try std.process.spawn(io, .{
        .argv = &.{
            fixture.jig,       "lane", "run",       "--name", "good",           "--profile", "strict",   "--stage",     "src/a.zig", "empty", "large.bin",
            "--workspace-ref", "ws-1", "--timeout", "60",     "--idle-timeout", "30",        "--driver", fixture.probe, "driver",    "good",  "--",
            "x",               "a b",
        },
        .cwd = .{ .path = fixture.app },
        .environ_map = &fixture.environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, "in\x00\xff");
    child.stdin.?.close(io);
    child.stdin = null;
    var reader = child.stdout.?.readerStreaming(io, &.{});
    const stdout = try reader.interface.allocRemaining(fixture.arena, .limited(4096));
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    try testing.expectEqualStrings("a\x00\xff\xfe\nin\x00\xff", stdout);

    const receipt = try expectOutcome(fixture, "good", .passed, "");
    try testing.expectEqualStrings(receipt.lane.id, receipt.run_id);
    // Any word is written down as it is.
    try testing.expectEqualStrings("foobar", receipt.runtime_kind.?);
    try testing.expectEqualStrings("host-7", receipt.host_id.?);
    try testing.expectEqualStrings("lease-9", receipt.lease_id.?);
    const needs = [_][]const u8{ "egress:[::1]:8443", "egress:example.invalid:443", "guarantee:isolated", "resource:cpu_milli=1500", "resource:memory_mib=512" };
    try testing.expectEqualDeep(@as([]const []const u8, &needs), receipt.enforced);
    try testing.expectEqualDeep(receipt.needs, receipt.enforced);
    try testing.expectEqual(0, receipt.exit_code);
    try testing.expectEqual(null, receipt.signal);
    try testing.expectEqual(false, receipt.oom_killed);
    try testing.expectEqual(4096, receipt.memory_peak_bytes);
    try testing.expectEqualStrings("out.bin", receipt.artifacts[0].path);
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", receipt.artifact_sha256.?);
    // The files moved on.
    try testing.expectEqualStrings("ws-2", receipt.workspace_ref.?);
    try testing.expectEqualStrings("cache-2", receipt.cache_ref.?);
    try testing.expectEqualStrings(stdout, try fixture.read(receipt.stdout_log.?));
    try testing.expectEqualStrings("\xc3\x28\x00", try fixture.read(receipt.stderr_log.?));

    const log = try logOf(fixture);
    try expectIn(log, "file 65536\nfile 65536\n");
    try expectIn(log, "staged src/a.zig 13 ");
    try expectIn(log, "staged empty 0 ");
    try expectIn(log, "staged large.bin 150000 ");
    try expectIn(log, "\nstart\nstdin 4\nstdin 0\n");
    const request = (try proto.decode(proto.Request, fixture.arena, try fixture.read(try fixture.at("app/request.json")))).run;
    try testing.expectEqualStrings(receipt.run_id, request.run_id);
    try testing.expectEqualStrings("a b", request.argv[1]);
    try testing.expectEqualDeep(@as([]const []const u8, &needs), request.needs);
    try testing.expectEqualStrings("ws-1", request.workspace_ref.?);
    try testing.expectEqual(60, request.deadline_s);
    try expectNotIn(try fixture.read(try path.join(fixture.arena, &.{ fixture.lanes, "good", "receipt.json" })), "a b");
    try expectExit(0, try fixture.lane(&.{ "remove", "good" }));
}

test "a lane does not start before every need is acknowledged" {
    const fixture = try init();
    defer fixture.deinit();
    try fixture.profiles(strict);
    for ([_][]const u8{ "enforce_nothing", "enforce_less", "enforce_other", "refuse" }) |scenario| {
        const result = try drive(fixture, scenario, &.{ "--profile", "strict", "--stage", "src/a.zig" });
        try expectExit(125, result);
        try testing.expectEqualStrings("", result.stdout);
        const receipt = try expectOutcome(fixture, scenario, .refused, if (std.mem.eql(u8, scenario, "refuse")) "no room" else "not enforced: ");
        if (std.mem.eql(u8, scenario, "enforce_less")) {
            try testing.expectEqualStrings("not enforced: egress:[::1]:8443", receipt.reason.?);
            try testing.expectEqualStrings("lease-9", receipt.lease_id.?);
        }
        const log = try logOf(fixture);
        for ([_][]const u8{ "start", "file" }) |frame| try expectNotIn(log, frame);
    }
}

test "egress is not limited, denied or a list, and nothing else" {
    const fixture = try init();
    defer fixture.deinit();
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "", "\"needs\":[]" },
        .{ ".egress = .{},", "\"needs\":[\"egress:deny_all\"]" },
        .{ ".egress = .{ \"[::1]:8443\", \"example.invalid:443\" },", "\"needs\":[\"egress:[::1]:8443\",\"egress:example.invalid:443\"]" },
        // One limit does not bring another one with it.
        .{ ".resources = .{ .memory_mib = 512 },", "\"needs\":[\"resource:memory_mib=512\"]" },
        .{ ".resources = .{ .address_space_mib = 512 },", "\"needs\":[\"resource:address_space_mib=512\"]" },
    }) |case| {
        try fixture.profiles(try fixture.arena.print(".{{ .name = \"a\", .needs = .{{ {s} }} }}", .{case[0]}));
        try expectExit(0, try drive(fixture, "good", &.{ "--profile", "a" }));
        try expectIn(try fixture.read(try fixture.at("app/request.json")), case[1]);
        try expectExit(0, try fixture.lane(&.{ "remove", "good" }));
    }
    for ([_][]const u8{ "example.invalid", "example.invalid:0", "*:443", "*.example.invalid:443", "[::1]", "a b:1" }) |rule| {
        try fixture.profiles(try fixture.arena.print(".{{ .name = \"a\", .needs = .{{ .egress = .{{\"{s}\"}} }} }}", .{rule}));
        const result = try drive(fixture, "good", &.{ "--profile", "a" });
        try expectExit(125, result);
        try expectIn(result.stderr, try fixture.arena.print("egress rule '{s}'", .{rule}));
    }
}

test "a driver that breaks the protocol never makes a lane pass" {
    const fixture = try init();
    defer fixture.deinit();
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ "http", "does not speak JIG1", false },
        .{ "banner", "does not speak JIG1", false },
        .{ "accept_only", "broke off", false },
        .{ "early_output", "output before the start", false },
        .{ "early_done", "out of order", false },
        .{ "cut_header", "broke off", false },
        .{ "cut_payload", "broke off", false },
        .{ "oversized", "invalid frame", false },
        .{ "unknown_tag", "invalid frame", false },
        .{ "bad_json", "invalid frame", false },
        .{ "vanish", "broke off", true },
        .{ "crash", "exited with code 9", true },
        .{ "twice", "went on after its result", true },
        .{ "late_output", "went on after its result", true },
        .{ "late_part", "went on after its result", true },
        .{ "linger", "did not end after its result", true },
        .{ "no_result", "neither an exit code nor a signal", true },
    }) |case| {
        const scenario, const reason, const has_started = case;
        errdefer std.debug.print("{s}\n", .{scenario});
        try expectExit(125, try drive(fixture, scenario, &.{}));
        const receipt = try expectOutcome(fixture, scenario, .lost, reason);
        try testing.expectEqual(has_started, receipt.lease_id != null);
        if (!has_started) try expectNotIn(try logOf(fixture), "start");
    }
    // There is nothing to say whether it would have kept to it.
    try expectExit(125, try fixture.lane(&.{ "run", "--name", "none", "--driver", "no-such-driver", "--", "x" }));
    _ = try expectOutcome(fixture, "none", .refused, "cannot start the driver");
}

test "a log that cannot be written does not lose what the driver says at the end" {
    if (!has_posix) return error.SkipZigTest;
    const fixture = try init();
    defer fixture.deinit();
    try expectExit(125, try fixture.runIn(fixture.app, &.{
        fixture.probe, "capped", "65536", fixture.jig, "lane", "run", "--name", "loud", "--driver", fixture.probe, "driver", "loud", "--", "x",
    }));
    const receipt = try expectOutcome(fixture, "loud", .lost, "the output could not be written");
    try testing.expectEqualStrings("ws-2", receipt.workspace_ref.?);
    try testing.expectEqualStrings("cache-3", receipt.cache_ref.?);
    try testing.expectEqualStrings("out.bin", receipt.artifacts[0].path);
}

test "output that has no end does not hold up a lane whose command is over" {
    const fixture = try init();
    defer fixture.deinit();
    const begin = Io.Clock.awake.now(io);
    // What still writes is in no group of the lane.
    try expectExit(0, try fixture.run("chatter", &.{ "--idle-timeout", "60" }, &.{"chatter"}));
    // Nobody reads what this one writes.
    var child = try std.process.spawn(io, .{
        .argv = &.{ fixture.jig, "lane", "run", "--name", "flood", "--timeout", "1", "--idle-timeout", "60", "--", fixture.probe, "flood" },
        .cwd = .{ .path = fixture.app },
        .environ_map = &fixture.environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    // Its receipt says when it is done, as waiting for it closes the pipe.
    const file = try path.join(fixture.arena, &.{ fixture.lanes, "flood", "receipt.json" });
    for (0..2500) |_| {
        const text = fixture.read(file) catch "";
        if (std.mem.find(u8, text, "\"finished\"") != null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.StillRunning;
    try testing.expectEqual(std.process.Child.Term{ .exited = 125 }, try child.wait(io));
    _ = try expectOutcome(fixture, "flood", .timed_out, "timeout");
    try testing.expect(begin.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 30_000);
}

/// A terminal with a small shell on it that runs one lane.
const Session = struct {
    fixture: *Fixture,
    /// The side of whoever types.
    keys: Io.File,
    child: std.process.Child,
    reader: Io.File.Reader,
    buffer: [4096]u8 = undefined,

    fn start(fixture: *Fixture, name: []const u8, timeout: []const u8) !*Session {
        const linux = std.os.linux;
        const opened = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
        if (linux.errno(opened) != .SUCCESS) return error.SkipZigTest;
        const keys: Io.File = .{ .handle = @intCast(opened), .flags = .{ .nonblocking = false } };
        errdefer keys.close(io);
        var number: c_uint = 0;
        var is_locked: c_int = 0;
        if (linux.errno(linux.ioctl(keys.handle, linux.T.IOCSPTLCK, @intFromPtr(&is_locked))) != .SUCCESS or
            linux.errno(linux.ioctl(keys.handle, linux.T.IOCGPTN, @intFromPtr(&number))) != .SUCCESS) return error.SkipZigTest;
        const self = try fixture.arena.create(Session);
        self.* = .{
            .fixture = fixture,
            .keys = keys,
            .child = try std.process.spawn(io, .{
                .argv = &.{
                    fixture.probe, "shell",     try fixture.arena.print("/dev/pts/{d}", .{number}), fixture.jig, "lane",        "run",   "--name",
                    name,          "--timeout", timeout,                                            "--",        fixture.probe, "lines",
                },
                .cwd = .{ .path = fixture.app },
                .environ_map = &fixture.environ,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
            }),
            .reader = undefined,
        };
        self.reader = self.child.stdout.?.readerStreaming(io, &self.buffer);
        return self;
    }

    fn deinit(self: *Session) void {
        self.child.kill(io);
        self.keys.close(io);
    }

    fn press(self: *Session, keys: []const u8) !void {
        try self.keys.writeStreamingAll(io, keys);
    }

    /// Fails unless this line comes, whatever is in front of it.
    fn expectLine(self: *Session, wanted: []const u8) !void {
        while (try self.reader.interface.takeDelimiter('\n')) |line| if (std.mem.eql(u8, line, wanted)) return;
        std.debug.print("there was no line: {s}\n", .{wanted});
        return error.EndOfStream;
    }
};

test "a command with a time limit reads from the terminal, which is always given back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fixture = try init();
    defer fixture.deinit();
    {
        const session: *Session = try .start(fixture, "end", "60");
        defer session.deinit();
        try session.press("one\n");
        try session.expectLine("got one");
        // Ctrl-Z stops all of the lane, and the shell continues it.
        try session.press("\x1a");
        try session.expectLine("stopped TSTP");
        try session.press("two\n");
        try session.expectLine("got two");
        // Ctrl-D is the end of the input.
        try session.press("\x04");
        try session.expectLine("returned exit 0");
        _ = try expectOutcome(fixture, "end", .passed, "");
    }
    {
        const session: *Session = try .start(fixture, "key", "60");
        defer session.deinit();
        try session.press("one\n");
        try session.expectLine("got one");
        try session.press("\x03");
        try session.expectLine("returned exit 125");
        _ = try expectOutcome(fixture, "key", .cancelled, "signal");
    }
    {
        const session: *Session = try .start(fixture, "time", "2");
        defer session.deinit();
        try session.press("one\n");
        try session.expectLine("got one");
        try session.expectLine("returned exit 125");
        _ = try expectOutcome(fixture, "time", .timed_out, "timeout");
    }
}

test "silence stops a lane, and heartbeats are silence" {
    const fixture = try init();
    defer fixture.deinit();
    const Case = struct { []const u8, []const u8, []const u8, u8 };
    for ([_]Case{
        .{ "hang", "--idle-timeout", "idle_timeout", 1 },
        .{ "silent", "--timeout", "timeout", 1 },
        // This one has to be killed.
        .{ "stubborn", "--timeout", "timeout", 2 },
    }) |case| {
        const scenario, const option, const reason, const seconds = case;
        const begin = Io.Clock.awake.now(io);
        try expectExit(125, try drive(fixture, scenario, &.{ option, try fixture.arena.print("{d}", .{seconds}) }));
        const elapsed = begin.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        try testing.expect(elapsed >= @as(i64, seconds) * 1000 - 100 and elapsed < 20_000);
        const receipt = try expectOutcome(fixture, scenario, .timed_out, reason);
        try testing.expectEqualStrings(reason, receipt.reason.?);
        const log = try logOf(fixture);
        if (std.mem.eql(u8, scenario, "silent")) try expectIn(log, "cancel timeout") else {
            try expectIn(log, try fixture.arena.print("{{\"t\":\"cancel\",\"reason\":\"{s}\"}}", .{reason}));
        }
    }
}

test "a driver that stops the lane in time does not make it fail" {
    const fixture = try init();
    defer fixture.deinit();
    // Which of the two clocks is first depends on chance.
    for (0..4) |_| {
        try expectExit(125, try drive(fixture, "punctual", &.{ "--timeout", "1" }));
        _ = try expectOutcome(fixture, "punctual", .timed_out, "timeout");
        try expectExit(0, try fixture.lane(&.{ "remove", "punctual" }));
    }
}

test "a signal cancels the lane, and the driver is told" {
    if (!has_posix) return error.SkipZigTest;
    const fixture = try init();
    defer fixture.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ fixture.jig, "lane", "run", "--name", "hang", "--driver", fixture.probe, "driver", "hang", "--", "x" },
        .cwd = .{ .path = fixture.app },
        .environ_map = &fixture.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const file = try path.join(fixture.arena, &.{ fixture.lanes, "hang", "receipt.json" });
    const running: Receipt = for (0..500) |_| {
        // Whenever it is read, it is whole.
        if (fixture.read(file)) |text| {
            const receipt: Receipt = try .parse(fixture.arena, text);
            if (receipt.checkpoint == .started) break receipt;
        } else |err| if (err != error.FileNotFound) return err;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NotStarted;
    try testing.expectEqual(null, running.outcome);
    try testing.expectEqualStrings("lease-9", running.lease_id.?);
    try testing.expectEqualStrings("foobar", running.runtime_kind.?);
    try std.posix.kill(child.id.?, .TERM);
    try testing.expectEqual(std.process.Child.Term{ .exited = 125 }, try child.wait(io));
    _ = try expectOutcome(fixture, "hang", .cancelled, "signal");
    try expectIn(try logOf(fixture), "\"reason\":\"signal\"");
}

test "what the workload says is not what the lane says" {
    const fixture = try init();
    defer fixture.deinit();
    try expectExit(125, try drive(fixture, "exit_125", &.{}));
    try testing.expectEqual(125, (try expectOutcome(fixture, "exit_125", .failed, "")).exit_code);
    try expectExit(125, try drive(fixture, "refuse", &.{}));
    _ = try expectOutcome(fixture, "refuse", .refused, "no room");

    try expectExit(137, try drive(fixture, "exit_137", &.{}));
    try testing.expectEqual(null, (try expectOutcome(fixture, "exit_137", .failed, "")).oom_killed);
    try expectExit(137, try drive(fixture, "oom", &.{}));
    const oom = try expectOutcome(fixture, "oom", .failed, "out of memory");
    try testing.expectEqual(true, oom.oom_killed);
    try testing.expectEqual(137, oom.exit_code);

    // Diagnostics do not hold anything up, and are not the output of the workload.
    const flood = try drive(fixture, "flood", &.{});
    try expectExit(0, flood);
    try testing.expectEqualStrings("after the flood", flood.stdout);
    try testing.expect(flood.stderr.len > 1024 * 1024);
    try testing.expectEqualStrings("", try fixture.read((try fixture.receipt("flood")).stderr_log.?));
}

test "a check allocates nothing, and a reap can be repeated" {
    const fixture = try init();
    defer fixture.deinit();
    try fixture.profiles(strict);
    const good = try fixture.lane(&.{ "check", "--profile", "strict", "--driver", fixture.probe, "driver", "good" });
    try expectExit(0, good);
    try testing.expectEqualStrings("driver\taccepted\n", good.stdout);
    for ([_][]const u8{ "refuse", "enforce_nothing", "http" }) |scenario| {
        const bad = try fixture.lane(&.{ "check", "--profile", "strict", "--driver", fixture.probe, "driver", scenario });
        try expectExit(125, bad);
        try expectIn(bad.stdout, "driver\trefused\t");
    }
    const here = try fixture.lane(&.{ "check", "--profile", "strict" });
    try expectExit(125, here);
    try expectIn(here.stdout, "guarantee:isolated");
    try expectExit(0, try fixture.lane(&.{"check"}));
    try testing.expect(!try fixture.exists(".jig-lanes") and !try fixture.exists("app/lease"));

    try expectExit(125, try drive(fixture, "vanish", &.{}));
    const id = (try fixture.receipt("vanish")).run_id;
    for ([_][]const u8{ "reaped", "not found", "not found" }) |state| {
        const result = try fixture.lane(&.{ "reap", id, "--lease", "lease-9", "--driver", fixture.probe, "driver", "good" });
        try expectExit(0, result);
        try testing.expectEqualStrings(try fixture.arena.print("{s}\t{s}\n", .{ id, state }), result.stdout);
    }
}

test "what a reap moves is said, and written down in the receipt" {
    const fixture = try init();
    defer fixture.deinit();
    try expectExit(125, try drive(fixture, "vanish", &.{ "--workspace-ref", "ws-1" }));
    const before = try fixture.receipt("vanish");
    try testing.expectEqualStrings("ws-1", before.workspace_ref.?);
    const result = try fixture.lane(&.{ "reap", before.run_id, "--driver", fixture.probe, "driver", "moved" });
    try expectExit(0, result);
    try testing.expectEqualStrings(try fixture.arena.print("{s}\treaped\n{s}\n", .{
        before.run_id,
        "{\"artifacts\":[{\"path\":\"a\\nb\",\"size\":3}],\"workspace_ref\":\"ws-3\"}",
    }), result.stdout);
    const after = try expectOutcome(fixture, "vanish", .lost, "");
    try testing.expectEqualStrings("ws-3", after.workspace_ref.?);
    // It said nothing about this one.
    try testing.expectEqualStrings("cache-2", after.cache_ref.?);
    try testing.expectEqualStrings("a\nb", after.artifacts[0].path);
    // A run that has no receipt here is reaped as well.
    try fixture.write("app/lease", "elsewhere");
    const other = try fixture.lane(&.{ "reap", "elsewhere", "--driver", fixture.probe, "driver", "moved" });
    try expectExit(0, other);
    try expectIn(other.stdout, "\"workspace_ref\":\"ws-3\"");
}

test "this machine and ssh refuse every need, before a hook or the command" {
    const fixture = try init();
    defer fixture.deinit();
    const probe = path.basename(fixture.probe);
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ ".guarantees = .{\"isolated\"}", "guarantee:isolated" },
        .{ ".resources = .{ .memory_mib = 512 }", "resource:memory_mib=512" },
        .{ ".resources = .{ .address_space_mib = 512 }", "resource:address_space_mib=512" },
        .{ ".resources = .{ .pids_max = 9 }", "resource:pids_max=9" },
        .{ ".egress = .{}", "egress:deny_all" },
        .{ ".egress = .{\"example.invalid:443\"}", "egress:example.invalid:443" },
    }, 0..) |case, index| {
        try fixture.profiles(try fixture.arena.print(
            \\.{{ .name = "a", .needs = .{{ {s} }}, .before = .{{.{{ .argv = .{{ "{s}", "write", "{s}", "" }} }}}} }}
        , .{ case[0], probe, "hook.txt" }));
        for ([_][]const []const u8{ &.{}, &.{ "--in-place", "." }, &.{ "--ssh", "worker-a" } }, 0..) |options, way| {
            const name = try fixture.arena.print("lane-{d}-{d}", .{ index, way });
            const result = try fixture.run(name, try std.mem.concat(fixture.arena, []const u8, &.{ &.{ "--profile", "a" }, options }), &.{ "write", "ran.txt", "" });
            try expectExit(125, result);
            const receipt = try expectOutcome(fixture, name, .refused, case[1]);
            try testing.expectEqual(0, receipt.enforced.len);
            try testing.expectEqual(0, receipt.hooks.len);
            try testing.expect(!try fixture.exists(try fixture.arena.print(".jig-lanes/app/{s}/work", .{name})));
            try expectExit(0, try fixture.lane(&.{ "remove", name }));
        }
    }
    for ([_][]const u8{ "app/hook.txt", "app/ran.txt" }) |file| try testing.expect(!try fixture.exists(file));
    try testing.expectEqualStrings("", try fixture.git(fixture.app, &.{ "branch", "--list", "lane/*" }));
}

test "a lane over ssh keeps arguments, streams, files and exit codes" {
    const fixture = try init();
    defer fixture.deinit();
    const probe = path.basename(fixture.probe);
    try fixture.profiles(try fixture.arena.print(
        \\.{{
        \\    .name = "work",
        \\    .env = .{{.{{ .name = "FROM_PROFILE", .value = "x y" }}}},
        \\    .before = .{{.{{ .argv = .{{ "{s}", "write", "before.txt", "1" }} }}}},
        \\    .after = .{{.{{ .argv = .{{ "{s}", "args", "after" }} }}}},
        \\}},
        \\.{{ .name = "bad", .before = .{{.{{ .argv = .{{ "{s}", "exit", "3" }} }}}} }},
        \\.{{ .name = "shims", .shims = .{{.{{ .name = "zig", .action = .wrap_zig }}}} }},
    , .{ probe, probe, probe }));
    const ssh = [_][]const u8{ "--ssh", "worker-a" };
    const args = try fixture.run("args", &ssh, &.{ "args", "a b", "$(id);`id`", "\"'\\", "", "*" });
    try expectExit(0, args);
    try testing.expectEqualStrings("a b|$(id);`id`|\"'\\||*|", args.stdout);
    const receipt = try expectOutcome(fixture, "args", .passed, "");
    try testing.expectEqualStrings("process", receipt.runtime_kind.?);
    try testing.expectEqualStrings(receipt.run_id, receipt.lease_id.?);
    try testing.expectEqualStrings("ssh", receipt.target.?);
    try testing.expectEqual(has_posix, receipt.memory_peak_bytes != null);

    const work = try fixture.run("work", &(ssh ++ .{ "--profile", "work", "--stage", "src/a.zig" }), &.{"files"});
    try expectExit(0, work);
    try testing.expectEqualStrings("before.txt=1\nsrc/a.zig=const a = 1;\n\n", try sorted(fixture, work.stdout));
    // Stdout is for the command alone.
    try testing.expectEqualStrings("after|", try fixture.read((try fixture.receipt("work")).stderr_log.?));
    const env = try fixture.run("env", &(ssh ++ .{ "--profile", "work" }), &.{ "env", "FROM_PROFILE", "TMPDIR" });
    try expectIn(env.stdout, "FROM_PROFILE=x y\n");
    try expectIn(env.stdout, (try fixture.receipt("env")).run_id);

    try expectExit(7, try fixture.run("seven", &ssh, &.{ "exit", "7" }));
    try testing.expectEqual(7, (try expectOutcome(fixture, "seven", .failed, "")).exit_code);
    try expectExit(125, try fixture.run("bad", &(ssh ++ .{ "--profile", "bad" }), &.{ "write", "ran.txt", "" }));
    const absent = try fixture.lane(&.{ "run", "--ssh", "worker-a", "--", "no-such-program" });
    try expectExit(127, absent);
    try expectIn(absent.stderr, "cannot start no-such-program");
    // What only works here is not left out without a word.
    for ([_][]const []const u8{ &.{ "--profile", "shims" }, &.{ "--base", "HEAD" }, &.{ "--in-place", "." } }) |options| {
        const result = try fixture.run("one", try std.mem.concat(fixture.arena, []const u8, &.{ &ssh, options }), &.{"cwd"});
        try expectExit(125, result);
        try expectIn(result.stderr, "only works on this machine");
    }
    try expectExit(125, try fixture.run("offline", &.{ "--ssh", "offline" }, &.{"cwd"}));
    _ = try expectOutcome(fixture, "offline", .lost, "exited with code 255");
    try expectEmpty(fixture, "home/.jig-lanes/.worker/runs");
}

/// The order of the files is that of the file system.
fn sorted(fixture: *Fixture, text: []const u8) ![]const u8 {
    const first = std.mem.find(u8, text, "before.txt").?;
    if (first == 0) return text;
    return std.mem.concat(fixture.arena, u8, &.{ text[first..], text[0..first] });
}

/// A worker leaves nothing of a run behind.
fn expectEmpty(fixture: *Fixture, sub_path: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, try fixture.at(sub_path), .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    try testing.expectEqual(null, try entries.next(io));
}

test "a workspace outlives the lanes over ssh that name it" {
    const fixture = try init();
    defer fixture.deinit();
    const options = [_][]const u8{ "--ssh", "worker-a", "--workspace-ref", "ws-1" };
    try expectExit(0, try fixture.run("one", &options, &.{ "write", "kept.txt", "x" }));
    const two = try fixture.run("two", &options, &.{"files"});
    try expectExit(0, two);
    try testing.expectEqualStrings("kept.txt=x\n", two.stdout);
    const other = try fixture.run("three", &.{ "--ssh", "worker-a" }, &.{"files"});
    try testing.expectEqualStrings("", other.stdout);
    try expectExit(125, try fixture.run("four", &.{ "--ssh", "worker-a", "--workspace-ref", "../ws" }, &.{"files"}));
    _ = try expectOutcome(fixture, "four", .refused, "plain name");
}

/// Fails unless `hold` had its lock in `dir`, and gave it up by ending.
fn expectGone(sub_path: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, sub_path, .{});
    defer dir.close(io);
    try dir.access(io, "up", .{});
    for (0..500) |_| {
        if (dir.openFile(io, "held", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true })) |file| {
            file.close(io);
            return dir.deleteFile(io, "up");
        } else |err| if (err != error.WouldBlock) return err;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.StillRunning;
}

test "limits of time stop the whole tree, here and over ssh" {
    const fixture = try init();
    defer fixture.deinit();
    const kept = try fixture.at("home/.jig-lanes/.worker/workspaces/ws-1/work");
    for ([_][]const u8{ "here", "far" }) |place| for ([_][]const u8{ "--timeout", "--idle-timeout" }) |option| {
        const is_here = place[0] == 'h';
        const name = try fixture.arena.print("{s}{s}", .{ place, option });
        const where: []const []const u8 = if (is_here) &.{} else &.{ "--ssh", "worker-a", "--workspace-ref", "ws-1" };
        const result = try fixture.run(name, try std.mem.concat(fixture.arena, []const u8, &.{ &.{ option, "2" }, where }), &.{"tree"});
        try expectExit(125, result);
        try testing.expectEqualStrings("ready\n", result.stdout);
        _ = try expectOutcome(fixture, name, .timed_out, if (option.len > 9) "idle_timeout" else "timeout");
        try expectGone(if (is_here) try path.join(fixture.arena, &.{ fixture.lanes, name, "work" }) else kept);
    };
    // Time that is not used changes nothing.
    const both = try fixture.run("quick", &.{ "--timeout", "60", "--idle-timeout", "50" }, &.{ "both", "out", "err" });
    try expectExit(0, both);
    try testing.expectEqualStrings("out", both.stdout);
    try expectIn(both.stderr, "err");
}

const Worker = struct {
    fixture: *Fixture,
    child: std.process.Child,
    reader: Io.File.Reader,
    buffer: [4096]u8 = undefined,
    frame: [proto.MAX_CONTROL_BYTES]u8 = undefined,

    fn start(fixture: *Fixture) !*Worker {
        const self = try fixture.arena.create(Worker);
        self.* = .{
            .fixture = fixture,
            .child = try std.process.spawn(io, .{ .argv = &.{ fixture.jig, "lane", "_worker" }, .environ_map = &fixture.environ, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }),
            .reader = undefined,
        };
        self.reader = self.child.stdout.?.readerStreaming(io, &self.buffer);
        // Without waiting for the other side.
        try proto.readMagic(&self.reader.interface);
        try self.child.stdin.?.writeStreamingAll(io, proto.magic);
        return self;
    }

    fn send(self: *Worker, tag: proto.Tag, parts: []const []const u8) !void {
        var out: Io.Writer.Allocating = .init(self.fixture.arena);
        try proto.writeFrame(&out.writer, tag, parts);
        try self.child.stdin.?.writeStreamingAll(io, out.written());
    }

    fn flood(self: *Worker, block: []const u8) anyerror!void {
        while (true) try self.send(.stdin, &.{block});
    }

    fn tell(self: *Worker, request: proto.Request) !void {
        try self.send(.control, &.{try proto.encode(self.fixture.arena, request)});
    }

    fn reply(self: *Worker) !proto.Reply {
        const frame = try proto.readFrame(&self.reader.interface, &self.frame) orelse return error.EndOfStream;
        try testing.expectEqual(.control, frame.tag);
        return proto.decode(proto.Reply, self.fixture.arena, frame.payload);
    }

    fn end(self: *Worker) !std.process.Child.Term {
        if (self.child.stdin) |file| file.close(io);
        self.child.stdin = null;
        return self.child.wait(io);
    }
};

const abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

test "a worker takes only the files that were announced, below its workspace" {
    const fixture = try init();
    defer fixture.deinit();
    for ([_][]const u8{ "../escape", "/etc/passwd", "a/../../escape" }) |sub_path| {
        const worker: *Worker = try .start(fixture);
        defer worker.child.kill(io);
        try worker.tell(.{ .run = .{ .run_id = "r1", .argv = &.{ fixture.probe, "cwd" }, .stage = &.{.{ .idx = 0, .path = sub_path, .mode = 420, .size = 3, .sha256 = abc }} } });
        try expectIn((try worker.reply()).refused.message, "leads out of the workspace");
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try worker.end());
    }
    // A link that an earlier lane left in the workspace.
    const outside = try fixture.at("outside");
    try Io.Dir.cwd().createDirPath(io, outside);
    const kept = try fixture.at("home/.jig-lanes/.worker/workspaces/ws-1/work");
    try Io.Dir.cwd().createDirPath(io, kept);
    const has_links = if (Io.Dir.cwd().symLink(io, outside, try path.join(fixture.arena, &.{ kept, "link" }), .{ .is_directory = true })) true else |_| false;
    const Case = struct { sub_path: []const u8, data: []const u8, reason: []const u8 };
    for ([_]Case{
        .{ .sub_path = "a", .data = "abd", .reason = "WrongDigest" },
        .{ .sub_path = "a", .data = "ab", .reason = "WrongSize" },
        .{ .sub_path = "a", .data = "abcd", .reason = "WrongSize" },
        .{ .sub_path = "link/a", .data = "abc", .reason = "did not arrive" },
    }) |case| {
        if (case.sub_path.len > 1 and !has_links) continue;
        const worker: *Worker = try .start(fixture);
        defer worker.child.kill(io);
        try worker.tell(.{ .run = .{
            .run_id = "r1",
            .argv = &.{ fixture.probe, "cwd" },
            .stage = &.{.{ .idx = 0, .path = case.sub_path, .mode = 420, .size = 3, .sha256 = abc }},
            .workspace_ref = "ws-1",
        } });
        try testing.expect(try worker.reply() == .accepted);
        try testing.expect(try worker.reply() == .leased);
        try worker.send(.file, &.{ "\x00\x00\x00\x00", case.data });
        try worker.tell(.{ .file_end = .{} });
        try expectIn((try worker.reply()).refused.message, case.reason);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try worker.end());
    }
    try testing.expect(!try fixture.exists("outside/a") and !try fixture.exists("home/.jig-lanes/.worker/escape"));
    try expectEmpty(fixture, "home/.jig-lanes/.worker/runs");
}

test "a workspace that is kept stays as it was unless all files arrive" {
    const fixture = try init();
    defer fixture.deinit();
    const kept = "home/.jig-lanes/.worker/workspaces/ws-1";
    try fixture.write(kept ++ "/work/a", "old");
    try fixture.write(kept ++ "/work/dir/b", "old");
    // As a worker that was killed leaves it.
    try fixture.write(kept ++ "/incoming/0", "left");
    const Case = struct { second: []const u8 = "abc", path: []const u8 = "dir/b", end: enum { end, gone, cancel } = .end, reason: ?[]const u8 };
    for ([_]Case{
        .{ .second = "abd", .reason = "WrongDigest" },
        .{ .second = "ab", .reason = "WrongSize" },
        .{ .path = "dir", .reason = "IsDir" },
        .{ .end = .gone, .reason = "" },
        .{ .end = .cancel, .reason = "" },
        .{ .reason = null },
    }) |case| {
        const worker: *Worker = try .start(fixture);
        defer worker.child.kill(io);
        try worker.tell(.{ .run = .{
            .run_id = "r1",
            .argv = &.{ fixture.probe, "cwd" },
            .stage = &.{
                .{ .idx = 0, .path = "a", .mode = 420, .size = 3, .sha256 = abc },
                .{ .idx = 1, .path = case.path, .mode = 420, .size = 3, .sha256 = abc },
            },
            .workspace_ref = "ws-1",
        } });
        for (0..2) |_| _ = try worker.reply();
        try worker.send(.file, &.{ "\x00\x00\x00\x00", "abc" });
        try worker.send(.file, &.{ "\x01\x00\x00\x00", case.second });
        switch (case.end) {
            .end => try worker.tell(.{ .file_end = .{} }),
            .cancel => try worker.tell(.{ .cancel = .{ .reason = .signal } }),
            .gone => {},
        }
        if (case.reason) |reason| {
            if (reason.len > 0) try expectIn((try worker.reply()).refused.message, reason);
        } else {
            try worker.tell(.{ .start = .{} });
            while (try worker.reply() != .started) {}
        }
        _ = try worker.end();
        const contents = if (case.reason == null) "abc" else "old";
        for ([_][]const u8{ "a", "dir/b" }) |name| {
            try testing.expectEqualStrings(contents, try fixture.read(try fixture.at(try fixture.arena.print("{s}/work/{s}", .{ kept, name }))));
        }
        try testing.expect(!try fixture.exists(kept ++ "/incoming"));
    }
}

test "input that the command never reads does not hide that nobody waits any more" {
    const fixture = try init();
    defer fixture.deinit();
    const kept = try fixture.at("home/.jig-lanes/.worker/workspaces/ws-1/work");
    for (std.enums.values(enum { cancel, gone })) |reason| {
        // There, only the end of a pipe that was read empty can be seen.
        if (reason == .gone and !has_posix) continue;
        const worker: *Worker = try .start(fixture);
        defer worker.child.kill(io);
        try worker.tell(.{ .run = .{ .run_id = "r1", .argv = &.{ fixture.probe, "hold" }, .workspace_ref = "ws-1", .deadline_s = 60 } });
        for (0..2) |_| _ = try worker.reply();
        try worker.tell(.{ .start = .{} });
        try testing.expect(try worker.reply() == .started);
        try testing.expectEqualStrings("ready\n", (try proto.readFrame(&worker.reader.interface, &worker.frame)).?.payload);
        const up = try path.join(fixture.arena, &.{ kept, "up" });
        for (0..500) |_| if (try lane_ns.place.exists(io, up)) break else try io.sleep(.fromMilliseconds(10), .awake);
        const begin = Io.Clock.awake.now(io);
        const block = try fixture.arena.alloc(u8, proto.MAX_DATA_BYTES);
        @memset(block, 'x');
        switch (reason) {
            .cancel => {
                for (0..32) |_| try worker.send(.stdin, &.{block});
                try worker.tell(.{ .cancel = .{ .reason = .timeout } });
            },
            .gone => {
                // Until nothing more fits anywhere.
                var typing = try io.concurrent(Worker.flood, .{ worker, block });
                try io.sleep(.fromMilliseconds(1500), .awake);
                try testing.expectError(error.Canceled, typing.cancel(io));
                worker.child.stdin.?.close(io);
                worker.child.stdin = null;
            },
        }
        const done = (try worker.reply()).done;
        if (has_posix) try testing.expectEqual(9, done.signal);
        _ = try worker.end();
        try expectGone(kept);
        try testing.expect(begin.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 20_000);
    }
    try expectEmpty(fixture, "home/.jig-lanes/.worker/runs");
}

test "a worker stops the tree when its input ends, its time is up or it is told to" {
    const fixture = try init();
    defer fixture.deinit();
    const kept = try fixture.at("home/.jig-lanes/.worker/workspaces/ws-1/work");
    for (std.enums.values(enum { input, cancel, time, signal })) |reason| {
        if (reason == .signal and !has_posix) continue;
        const worker: *Worker = try .start(fixture);
        defer worker.child.kill(io);
        try worker.tell(.{ .run = .{ .run_id = "r1", .argv = &.{ fixture.probe, "tree" }, .workspace_ref = "ws-1", .deadline_s = if (reason == .time) 1 else 50 } });
        try testing.expect(try worker.reply() == .accepted);
        const lease = (try worker.reply()).leased;
        try testing.expectEqualStrings("process", lease.runtime_kind.?);
        try worker.tell(.{ .start = .{} });
        try testing.expect(try worker.reply() == .started);
        try testing.expectEqualStrings("ready\n", (try proto.readFrame(&worker.reader.interface, &worker.frame)).?.payload);
        // It is there after `ready`.
        const up = try path.join(fixture.arena, &.{ kept, "up" });
        for (0..500) |_| if (try lane_ns.place.exists(io, up)) break else try io.sleep(.fromMilliseconds(10), .awake);
        // What is active is not reaped.
        if (reason == .cancel) {
            const reaper: *Worker = try .start(fixture);
            defer reaper.child.kill(io);
            try reaper.tell(.{ .reap = .{ .run_id = "r1" } });
            try expectIn((try reaper.reply()).refused.message, "still active");
            _ = try reaper.end();
        }
        switch (reason) {
            .input => {
                worker.child.stdin.?.close(io);
                worker.child.stdin = null;
            },
            .cancel => try worker.tell(.{ .cancel = .{ .reason = .timeout } }),
            .time => {},
            .signal => if (has_posix) try std.posix.kill(worker.child.id.?, .TERM),
        }
        const done = (try worker.reply()).done;
        if (has_posix) try testing.expectEqual(9, done.signal);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try worker.end());
        try expectGone(kept);
    }
    try expectEmpty(fixture, "home/.jig-lanes/.worker/runs");
}

test "a worker hands input on, answers a check and reaps what was left" {
    const fixture = try init();
    defer fixture.deinit();
    const worker: *Worker = try .start(fixture);
    defer worker.child.kill(io);
    try worker.tell(.{ .run = .{ .run_id = "r1", .argv = &.{ fixture.probe, "copy" } } });
    for (0..2) |_| _ = try worker.reply();
    try worker.tell(.{ .start = .{} });
    _ = try worker.reply();
    try worker.send(.stdin, &.{"a\x00\xff"});
    try worker.send(.stdin, &.{""});
    try testing.expectEqualStrings("a\x00\xff", (try proto.readFrame(&worker.reader.interface, &worker.frame)).?.payload);
    try testing.expectEqual(0, (try worker.reply()).done.exit_code);
    _ = try worker.end();

    try fixture.write("home/.jig-lanes/.worker/runs/r2/work/file", "x");
    const Case = struct { proto.Request, std.meta.Tag(proto.Reply) };
    for ([_]Case{
        .{ .{ .check = .{ .run_id = "r2" } }, .accepted },
        .{ .{ .check = .{ .run_id = "r2", .needs = &.{"guarantee:isolated"} } }, .refused },
        .{ .{ .reap = .{ .run_id = "r2" } }, .done },
        .{ .{ .reap = .{ .run_id = "r2" } }, .reaped },
        .{ .{ .reap = .{ .run_id = "../runs" } }, .refused },
    }) |case| {
        const other: *Worker = try .start(fixture);
        defer other.child.kill(io);
        try other.tell(case[0]);
        try testing.expectEqual(case[1], std.meta.activeTag(try other.reply()));
        _ = try other.end();
    }
}

test "targets come from a file of the user, and labels hold for a named one too" {
    const fixture = try init();
    defer fixture.deinit();
    try fixture.profiles(".{ .name = \"gpu\", .runs_on = .{ \"linux\", \"gpu\" } }, .{ .name = \"none\", .runs_on = .{\"other\"} }");
    var probe: Io.Writer.Allocating = .init(fixture.arena);
    try std.zon.stringify.serialize(fixture.probe, .{}, &probe.writer);
    const text = try fixture.arena.print(
        \\.{{ .targets = .{{
        \\    .{{ .name = "plain", .labels = .{{"linux"}}, .kind = .{{ .driver = .{{ .argv = .{{ {s}, "driver", "good" }} }} }}, .workspace_ref = "ws-7" }},
        \\    .{{ .name = "worker-a", .labels = .{{ "linux", "gpu" }}, .kind = .{{ .ssh = .{{ .host = "worker-a" }} }} }},
        \\}} }}
    , .{probe.written()});
    try fixture.write("home/.config/jig/targets.zon", text);
    try expectExit(0, try fixture.run("routed", &.{ "--profile", "gpu" }, &.{"cwd"}));
    try testing.expectEqualStrings("worker-a", (try fixture.receipt("routed")).target.?);
    try expectExit(0, try fixture.run("named", &.{ "--target", "plain" }, &.{"cwd"}));
    try expectIn(try fixture.read(try fixture.at("app/request.json")), "\"workspace_ref\":\"ws-7\"");

    const Case = struct { []const u8, []const []const u8, []const u8 };
    for ([_]Case{
        .{ "mismatch", &.{ "--profile", "gpu", "--target", "plain" }, "does not have the label gpu" },
        .{ "local", &.{ "--profile", "gpu", "--target", "local" }, "does not have the label linux" },
        .{ "nowhere", &.{ "--profile", "none" }, "no target has all of the labels" },
    }) |case| {
        try expectExit(125, try fixture.run(case[0], case[1], &.{ "write", "ran.txt", "" }));
        _ = try expectOutcome(fixture, case[0], .refused, case[2]);
    }
    const missing = try fixture.run("missing", &.{ "--target", "absent" }, &.{"cwd"});
    try expectExit(125, missing);
    try expectIn(missing.stderr, "there is no target absent");

    // Another machine under the name of this one would get what has no target.
    try fixture.write("taken.zon", ".{ .targets = .{.{ .name = \"local\", .kind = .{ .ssh = .{ .host = \"worker-a\" } } }} }");
    const taken = try fixture.run("taken", &.{ "--targets", try fixture.at("taken.zon") }, &.{"cwd"});
    try expectExit(125, taken);
    try expectIn(taken.stderr, "only this machine can have that name");

    // An option goes before the variable, and that before the usual file.
    try fixture.write("other.zon", ".{ .targets = .{.{ .name = \"other\", .kind = .local }} }");
    try fixture.write("bad.zon", ".{ .targets = .{.{ .name = \"a/b\", .kind = .local }} }");
    try fixture.environ.put("JIG_TARGETS", try fixture.at("other.zon"));
    try expectExit(0, try fixture.run("variable", &.{ "--target", "other" }, &.{"cwd"}));
    try expectExit(125, try fixture.run("option", &.{ "--target", "other", "--targets", try fixture.at("bad.zon") }, &.{"cwd"}));
}

test "staged files have a limit together" {
    const fixture = try init();
    defer fixture.deinit();
    try expectExit(0, try drive(fixture, "good", &.{ "--stage", "src/a.zig", "--max-stage-bytes", "13" }));
    try fixture.write("app/driver.log", "");
    try expectExit(125, try drive(fixture, "refuse", &.{ "--stage", "src/a.zig", "--max-stage-bytes", "12" }));
    _ = try expectOutcome(fixture, "refuse", .refused, "more than 12 bytes");
    try testing.expectEqualStrings("", try logOf(fixture));
}

test "a dump shows the frames of a stream" {
    const fixture = try init();
    defer fixture.deinit();
    var out: Io.Writer.Allocating = .init(fixture.arena);
    try out.writer.writeAll(proto.magic);
    try proto.writeFrame(&out.writer, .control, &.{try proto.encode(fixture.arena, proto.Reply{ .reaped = .{ .found = false } })});
    try proto.writeFrame(&out.writer, .stderr, &.{"secret"});
    try fixture.write("app/stream", out.written());
    const good = try fixture.lane(&.{ "_dump", "stream" });
    try expectExit(0, good);
    try testing.expectEqualStrings("JIG1\ncontrol {\"t\":\"reaped\",\"found\":false}\nstderr 6\n", good.stdout);
    // What came before the bad frame is still shown.
    try fixture.write("app/stream", try fixture.arena.print("{s}\x09", .{out.written()}));
    const bad = try fixture.lane(&.{ "_dump", "stream" });
    try expectExit(125, bad);
    try testing.expectEqualStrings(good.stdout, bad.stdout);
    try expectIn(bad.stderr, "UnknownTag");
}

test "a batch is many lanes with a receipt each, and keeps to the size of a target" {
    const fixture = try init();
    defer fixture.deinit();
    try fixture.profiles(strict ++ ", .{ .name = \"here\", .mode = .in_place }");
    var probe: Io.Writer.Allocating = .init(fixture.arena);
    try std.zon.stringify.serialize(fixture.probe, .{}, &probe.writer);
    const program = probe.written();
    try fixture.write("home/.config/jig/targets.zon", try fixture.arena.print(
        \\.{{ .targets = .{{
        \\    .{{ .name = "pool", .max_parallel = 2, .kind = .{{ .driver = .{{ .argv = .{{ {s}, "driver", "gate" }} }} }} }},
        \\    .{{ .name = "one", .kind = .{{ .ssh = .{{ .host = "worker-a" }} }} }},
        \\}} }}
    , .{program}));
    try fixture.write("app/batch.zon", try fixture.arena.print(
        \\.{{ .jobs = .{{
        \\    .{{ .id = "p1", .target = "pool", .command = .{{"x"}} }},
        \\    .{{ .id = "p2", .target = "pool", .command = .{{"x"}} }},
        \\    .{{ .id = "p3", .target = "pool", .command = .{{"x"}} }},
        \\    .{{ .id = "p4", .target = "pool", .command = .{{"x"}} }},
        \\    .{{ .id = "near", .profile = "here", .command = .{{ {s}, "both", "abc", "e" }} }},
        \\    .{{ .id = "far", .target = "one", .command = .{{ {s}, "write", "a.txt", "x" }}, .workspace_ref = "ws-1" }},
        \\    .{{ .id = "next", .target = "one", .command = .{{ {s}, "exit", "3" }}, .workspace_ref = "ws-1" }},
        \\}} }}
    , .{ program, program, program }));
    const result = try fixture.lane(&.{ "batch", "--batch", "batch.zon", "--out", "../out" });
    try expectExit(1, result);
    const manifest = try std.json.parseFromSliceLeaky(Manifest, fixture.arena, try fixture.read(std.mem.trimEnd(u8, result.stdout, "\r\n")), .{});
    try testing.expectEqual(7, manifest.lanes.len);
    var most: usize = 0;
    for (manifest.lanes, 0..) |lane, index| {
        errdefer std.debug.print("{s}\n", .{lane.id});
        try testing.expectEqual(if (index == 6) Outcome.failed else .passed, lane.outcome);
        const receipt: Receipt = try .parse(fixture.arena, try fixture.read(try fixture.at(try fixture.arena.print("out/{s}", .{lane.receipt.?}))));
        try testing.expectEqualStrings(receipt.run_id, lane.run_id.?);
        try testing.expectEqualStrings(receipt.target.?, lane.target.?);
        try testing.expectEqual(receipt.exit_code, lane.exit_code);
        if (index < 4) {
            const peak = try fixture.read(try fixture.at(try fixture.arena.print("app/peak/{s}", .{receipt.run_id})));
            most = @max(most, try std.fmt.parseInt(usize, peak, 10));
        }
    }
    try testing.expectEqual(2, most);
    try testing.expectEqualStrings("abc", try fixture.read(try fixture.at("out/near/stdout.log")));
    try testing.expectEqualStrings("e", try fixture.read(try fixture.at("out/near/stderr.log")));
    // The files of the first batch stay.
    try expectExit(125, try fixture.lane(&.{ "batch", "--batch", "batch.zon", "--out", "../out" }));

    // Two lanes at once never write to one workspace.
    try fixture.write("app/shared.zon",
        \\.{ .jobs = .{
        \\    .{ .id = "a", .target = "pool", .command = .{"x"}, .workspace_ref = "ws-1" },
        \\    .{ .id = "b", .target = "pool", .command = .{"x"}, .workspace_ref = "ws-1" },
        \\} }
    );
    const shared = try fixture.lane(&.{ "batch", "--batch", "shared.zon", "--out", "../shared" });
    try expectExit(125, shared);
    try expectIn(shared.stderr, "would use the workspace ws-1 at the same time");
    try testing.expect(!try fixture.exists("shared"));

    // A lane that is refused has a receipt too.
    try fixture.write("app/refused.zon", ".{ .jobs = .{.{ .id = \"a\", .profile = \"strict\", .command = .{\"x\"} }} }");
    try expectExit(125, try fixture.lane(&.{ "batch", "--batch", "refused.zon", "--out", "../refused" }));
    const refused: Receipt = try .parse(fixture.arena, try fixture.read(try fixture.at("refused/a/receipt.json")));
    try testing.expectEqual(.refused, refused.outcome);
}

test "a git hook around the lane does not send another target to its repository" {
    const fixture = try init();
    defer fixture.deinit();
    try fixture.environ.put("GIT_DIR", try path.join(fixture.arena, &.{ fixture.app, ".git" }));
    const result = try fixture.run("one", &.{ "--ssh", "worker-a" }, &.{ "env", "GIT_DIR" });
    try expectExit(0, result);
    try testing.expectEqualStrings("GIT_DIR=(none)\n", result.stdout);
}

test "a receipt has the memory that was really used" {
    if (!has_posix) return error.SkipZigTest;
    const fixture = try init();
    defer fixture.deinit();
    for ([_][]const []const u8{ &.{}, &.{ "--timeout", "60" }, &.{ "--ssh", "worker-a" } }, [_][]const u8{ "a", "b", "c" }) |options, name| {
        try expectExit(0, try fixture.run(name, options, &.{ "grow", "64" }));
        const peak = (try fixture.receipt(name)).memory_peak_bytes.?;
        try testing.expect(peak >= 64 << 20 and peak < 1 << 30);
    }
}
