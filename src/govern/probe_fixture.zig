//! A program for the tests of `jig govern`. Started with `govern`, it is the command
//! line of `jig govern` itself, on a host with as much memory as a file says. That
//! way the real `jig` has no way at all to be told a wrong amount. Started with
//! anything else, it is a command to run under it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const govern = @import("jig").govern;

/// Names the file. Without it, the memory of the host is unknown.
const memory_variable = "GOVERN_PROBE_MEMORY";
/// Longest time to wait for company.
const MEET_MS: i64 = 3000;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const given = try init.minimal.args.toSlice(arena);
    if (given.len < 2) return 2;
    const args = try arena.alloc([]const u8, given.len - 1);
    for (args, given[1..]) |*to, from| to.* = from;
    if (std.mem.eql(u8, args[0], "govern")) {
        var host: Host = .{ .file = init.environ_map.get(memory_variable) };
        return govern.cli.main(init.gpa, arena, io, init.environ_map, args[1..], .{ .context = &host, .read = Host.read });
    }

    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    const rest = args[1..];
    const code: u8 = switch (std.meta.stringToEnum(enum { env, exit, touch, wait, hold, leave, linger }, args[0]) orelse return 2) {
        .env => code: {
            for (rest) |name| try out.print("{s}={s}\n", .{ name, init.environ_map.get(name) orelse "(none)" });
            break :code 0;
        },
        .exit => try std.fmt.parseInt(u8, rest[0], 10),
        .touch => code: {
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = rest[0], .data = "" });
            break :code 0;
        },
        // Until the input ends.
        .wait => code: {
            try out.print("{d}\n", .{govern.probe.ownPid()});
            try out.flush();
            var input: [64]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(io, &input);
            _ = try stdin.interface.discardRemaining();
            break :code 0;
        },
        .hold => code: {
            try hold(arena, io, rest[0], rest[1]);
            break :code 0;
        },
        // Ends at once, and leaves a program behind, as a build with a daemon does.
        .leave => code: {
            _ = try std.process.spawn(io, .{
                .argv = &.{ try std.process.executablePathAlloc(io, arena), "linger", rest[0], rest[1] },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            break :code 0;
        },
        // Writes one file, waits for another one, and then writes `<first>.end`.
        .linger => code: {
            const cwd = Io.Dir.cwd();
            try cwd.writeFile(io, .{ .sub_path = rest[0], .data = "" });
            for (0..500) |_| {
                if (cwd.access(io, rest[1], .{})) break else |_| {}
                try io.sleep(.fromMilliseconds(20), .awake);
            }
            try cwd.writeFile(io, .{ .sub_path = try arena.print("{s}.end", .{rest[0]}), .data = "" });
            break :code 0;
        },
    };
    try out.flush();
    return code;
}

const Host = struct {
    file: ?[]const u8,

    /// The file has the available and the total number of bytes, and the number that
    /// each build uses.
    fn read(context: ?*anyopaque, _: Allocator, io: Io, trees: []govern.probe.Tree) anyerror!govern.policy.Memory {
        const self: *const Host = @ptrCast(@alignCast(context.?));
        var buffer: [64]u8 = undefined;
        const text = try Io.Dir.cwd().readFile(io, self.file orelse return error.UnknownMemory, &buffer);
        var numbers: [3]u64 = undefined;
        var fields = std.mem.tokenizeScalar(u8, text, ' ');
        for (&numbers) |*number| number.* = try std.fmt.parseInt(u64, fields.next() orelse return error.UnknownMemory, 10);
        for (trees) |*tree| {
            // The real one could not find such a build.
            if (tree.pid == 0 or (builtin.os.tag == .linux and tree.started == 0)) return error.UnknownMemory;
            tree.used = numbers[2];
        }
        return .{ .available = numbers[0], .total = numbers[1] };
    }
};

/// Writes down in `<dir>/<name>.time` from when to when it ran. Until two of them
/// have met once, each waits for another one, so that the overlap which has to be
/// there does not depend on how fast the host is.
fn hold(arena: Allocator, io: Io, dir_path: []const u8, name: []const u8) !void {
    const start = govern.store.nowMs(io);
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    const own = try arena.print("{s}.live", .{name});
    try dir.writeFile(io, .{ .sub_path = own, .data = "" });
    var waited: govern.policy.Waited = .{ .last_ms = start };
    while (waited.left(MEET_MS) > 0 and !try haveMet(io, dir)) {
        try io.sleep(.fromMilliseconds(10), .awake);
        waited.observe(govern.store.nowMs(io));
    }
    try io.sleep(.fromMilliseconds(50), .awake);
    try dir.deleteFile(io, own);
    const end = govern.store.nowMs(io);
    try dir.writeFile(io, .{ .sub_path = try arena.print("{s}.time", .{name}), .data = try arena.print("{d} {d}", .{ start, end }) });
}

fn haveMet(io: Io, dir: Io.Dir) !bool {
    if (dir.access(io, "met", .{})) return true else |_| {}
    var live: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".live")) live += 1;
    }
    if (live < 2) return false;
    dir.writeFile(io, .{ .sub_path = "met", .data = "" }) catch |err| switch (err) {
        // On macOS, that is also what it can say when another one creates it too.
        error.FileNotFound => {},
        else => |e| return e,
    };
    return true;
}
