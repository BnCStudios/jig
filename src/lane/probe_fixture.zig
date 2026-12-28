//! A program for the tests of `jig lane` to run in a lane. It says what it sees,
//! the same way on every system. Under the name `ssh` it runs the worker of the
//! `jig` in `LANE_TEST_JIG`, and as `driver` it is the one of `mock.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mock = @import("mock.zig");

const ssh_options = [_][]const u8{ "-T", "-o", "BatchMode=yes" };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    if (args.len < 2) return 2;
    if (std.mem.eql(u8, std.fs.path.stem(args[0]), "ssh")) return ssh(io, args[1..], init.environ_map.get("LANE_TEST_JIG") orelse return 2);
    const rest = args[2..];
    const cwd = Io.Dir.cwd();
    const code: u8 = switch (std.meta.stringToEnum(enum { env, cwd, args, exit, write, files, start, wait, both, hold, tree, leave, grow, copy, driver, lines, die, block, chat, chatter, flood, capped, shell }, args[1]) orelse return 2) {
        .env => code: {
            for (rest) |name| try out.print("{s}={s}\n", .{ name, init.environ_map.get(name) orelse "(none)" });
            break :code 0;
        },
        .cwd => code: {
            try out.print("{s}\n", .{try cwd.realPathFileAlloc(io, ".", arena)});
            break :code 0;
        },
        .args => code: {
            for (rest) |arg| try out.print("{s}|", .{arg});
            break :code 0;
        },
        .exit => try std.fmt.parseInt(u8, rest[0], 10),
        .write => code: {
            try cwd.writeFile(io, .{ .sub_path = rest[0], .data = rest[1] });
            break :code 0;
        },
        // Each file below the working directory, with its contents.
        .files => code: {
            var dir = try cwd.openDir(io, ".", .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(arena);
            while (try walker.next(io)) |entry| if (entry.kind != .directory) {
                const name = try arena.dupe(u8, entry.path);
                std.mem.replaceScalar(u8, name, '\\', '/');
                try out.print("{s}={s}\n", .{ name, try dir.readFileAlloc(io, entry.path, arena, .limited(4096)) });
            };
            break :code 0;
        },
        // Starts another program by its name, as a build tool does.
        .start => code: {
            const argv = try arena.alloc([]const u8, rest.len);
            for (argv, rest) |*to, from| to.* = from;
            var child = try std.process.spawn(io, .{ .argv = argv });
            break :code switch (try child.wait(io)) {
                .exited => |code| code,
                else => 99,
            };
        },
        // Until the input ends.
        .wait => code: {
            try out.writeAll("ready\n");
            try out.flush();
            var input: [64]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(io, &input);
            _ = try stdin.interface.discardRemaining();
            break :code 0;
        },
        .both => code: {
            try out.writeAll(rest[0]);
            try Io.File.stderr().writeStreamingAll(io, rest[1]);
            break :code 0;
        },
        // The lock is free again once this process is gone.
        .hold => code: {
            const file = try cwd.createFile(io, "held", .{ .lock = .exclusive });
            defer file.close(io);
            try out.writeAll("ready\n");
            try out.flush();
            try cwd.writeFile(io, .{ .sub_path = "up", .data = "" });
            try io.sleep(.fromSeconds(60), .awake);
            break :code 0;
        },
        .tree => code: {
            var child = try std.process.spawn(io, .{ .argv = &.{ args[0], "hold" } });
            _ = try child.wait(io);
            break :code 99;
        },
        // Ends while its child is still running.
        .leave => code: {
            _ = try std.process.spawn(io, .{ .argv = &.{ args[0], "hold" }, .stdin = .ignore });
            for (0..1000) |_| {
                if (cwd.access(io, "up", .{})) break :code 0 else |_| try io.sleep(.fromMilliseconds(10), .awake);
            }
            break :code 3;
        },
        // Uses this many MiB of memory.
        .grow => code: {
            const bytes = try std.heap.page_allocator.alloc(u8, try std.fmt.parseInt(usize, rest[0], 10) << 20);
            for (bytes, 0..) |*byte, index| byte.* = @truncate(index);
            std.mem.doNotOptimizeAway(bytes[bytes.len / 3]);
            break :code 0;
        },
        // Input to output, until it ends.
        .copy => code: {
            var stdin = Io.File.stdin().readerStreaming(io, &.{});
            var bytes: [4096]u8 = undefined;
            while (true) {
                const len = try stdin.interface.readSliceShort(&bytes);
                try out.writeAll(bytes[0..len]);
                if (len < bytes.len) break :code 0;
            }
        },
        // Says each line again at once.
        .lines => code: {
            var bytes: [256]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(io, &bytes);
            while (try stdin.interface.takeDelimiter('\n')) |line| {
                try out.print("got {s}\n", .{line});
                try out.flush();
            }
            break :code 0;
        },
        .die => code: {
            if (builtin.os.tag != .windows) try std.posix.raise(.TERM);
            break :code 99;
        },
        // From the workspace, makes it impossible to write the receipt.
        .block => code: {
            try cwd.deleteFile(io, "../receipt.json");
            try cwd.createDirPath(io, "../receipt.json/in-the-way");
            break :code 0;
        },
        // Never silent for long, until nobody reads any more.
        .chat => code: {
            for (0..1200) |_| {
                Io.File.stdout().writeStreamingAll(io, ".") catch break;
                try io.sleep(.fromMilliseconds(50), .awake);
            }
            break :code 0;
        },
        // Ends at once, and leaves such a one behind that is in no group of a lane.
        .chatter => code: {
            _ = try std.process.spawn(io, .{ .argv = &.{ args[0], "chat" }, .stdin = .ignore, .stderr = .ignore, .pgid = if (builtin.os.tag == .windows) null else 0 });
            break :code 0;
        },
        .flood => code: {
            const block: [4096]u8 = @splat('x');
            while (true) Io.File.stdout().writeStreamingAll(io, &block) catch break :code 0;
        },
        // Runs a program that can make no large files.
        .capped => code: {
            if (builtin.os.tag == .windows) return 2;
            const limit = try std.fmt.parseInt(u32, rest[0], 10);
            try std.posix.setrlimit(.FSIZE, .{ .cur = limit, .max = limit });
            // An error of the write is wanted, and not the signal.
            std.posix.sigaction(.XFSZ, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
            const argv = try arena.alloc([]const u8, rest.len - 1);
            for (argv, rest[1..]) |*to, from| to.* = from;
            var child = try std.process.spawn(io, .{ .argv = argv });
            break :code switch (try child.wait(io)) {
                .exited => |code| code,
                else => 99,
            };
        },
        .shell => if (builtin.os.tag == .linux) try shell(arena, io, rest[0], rest[1..], out) else 2,
        .driver => return mock.main(arena, io, rest[0]),
    };
    try out.flush();
    return code;
}

/// Runs one program on a terminal of its own, the way that a shell with job control
/// does: in a process group that has the terminal. One that stops is continued.
fn shell(arena: std.mem.Allocator, io: Io, terminal: [:0]const u8, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const linux = std.os.linux;
    if (linux.errno(linux.setsid()) != .SUCCESS) return 2;
    // The first terminal that the leader of a session opens becomes that of the session.
    const opened = linux.open(terminal, .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(opened) != .SUCCESS) return 2;
    const own = linux.getpid();
    const argv = try arena.alloc([]const u8, args.len);
    for (argv, args) |*to, from| to.* = from;
    const child = try std.process.spawn(io, .{ .argv = argv, .stdin = .{ .file = .{ .handle = @intCast(opened), .flags = .{ .nonblocking = false } } }, .pgid = 0 });
    const group = child.id.?;
    // Not before the program is started, which would inherit it.
    std.posix.sigaction(.TTOU, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    _ = linux.tcsetpgrp(@intCast(opened), &group);
    while (true) {
        var raw: i32 = 0;
        const result = linux.wait4(group, &raw, linux.W.UNTRACED, null);
        const status: u32 = @bitCast(raw);
        if (linux.errno(result) == .INTR) continue;
        if (linux.errno(result) != .SUCCESS) return 2;
        if (!linux.W.IFSTOPPED(status)) {
            var owner: linux.pid_t = 0;
            _ = linux.tcgetpgrp(@intCast(opened), &owner);
            try out.print("{s} exit {d}\n", .{ if (owner == group) "returned" else "kept", linux.W.EXITSTATUS(status) });
            return 0;
        }
        _ = linux.tcsetpgrp(@intCast(opened), &own);
        try out.print("stopped {t}\n", .{linux.W.STOPSIG(status)});
        try out.flush();
        _ = linux.tcsetpgrp(@intCast(opened), &group);
        try std.posix.kill(-group, .CONT);
    }
}

fn ssh(io: Io, args: []const [:0]const u8, jig: []const u8) !u8 {
    // The whole command line is constant, except for the host and `jig_bin`.
    if (args.len != ssh_options.len + 4) return 2;
    for (ssh_options, args[0..ssh_options.len]) |expected, arg| if (!std.mem.eql(u8, expected, arg)) return 2;
    const host = args[ssh_options.len];
    const remote = args[ssh_options.len + 1 ..];
    if (!std.mem.eql(u8, remote[1], "lane") or !std.mem.eql(u8, remote[2], "_worker")) return 2;
    if (std.mem.eql(u8, host, "offline")) {
        try Io.File.stderr().writeStreamingAll(io, "ssh: connect to host offline: refused\n");
        return 255;
    }
    // As a shell does for a program that is not there.
    if (!std.mem.eql(u8, remote[0], "jig")) return 127;
    // Not `replace`: killing `ssh` cuts the connection, and leaves the worker.
    var child = try std.process.spawn(io, .{ .argv = &.{ jig, remote[1], remote[2] } });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 99,
    };
}
