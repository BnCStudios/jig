//! Measures how much memory is available, and how much of it the running builds already
//! use, see `Tree.used`. It is an error when that is not known, and never a guess.
//!
//! Linux:   `MemAvailable`, or less where a control group around this process has less
//!          left. Swap does not count.
//! macOS:   free, purgeable, and inactive pages that are backed by files. Inactive pages
//!          of programs would have to be compressed first, so they do not count.
//! Windows: available physical memory, or what is left of the commit limit when that is
//!          less. The limits of a job object around this process are not seen.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Memory = @import("policy.zig").Memory;

/// Most processes that are looked at. With more, the use of builds is not known.
const MAX_PROCESSES: usize = 32 * 1024;
/// Most steps from a process up to the governor.
const MAX_DEPTH: usize = 64;
/// Most control groups around a process.
const MAX_GROUPS: usize = 32;
const MAX_FILE_BYTES: usize = 64 * 1024;

/// The processes below one governor.
pub const Tree = struct {
    pid: u32,
    /// As in `policy.Record`. 0 is not known.
    started: u64,
    /// Bytes, filled in by the probe. Only measured on Linux: the anonymous memory of
    /// all processes below the governor. A page that several processes share after a
    /// fork is there once, so each counts with its share, see `linux.Use`. Too much
    /// would be taken for memory that the build has already got, and let others in too
    /// early. Elsewhere, and for a process that left the tree, it is zero, so a build
    /// counts with its whole reservation on top of what it uses.
    used: u64 = 0,
};

/// Takes the place of the host in tests.
pub const Probe = struct {
    context: ?*anyopaque = null,
    read: *const fn (context: ?*anyopaque, gpa: Allocator, io: Io, trees: []Tree) anyerror!Memory = readSystem,
};

fn readSystem(_: ?*anyopaque, gpa: Allocator, io: Io, trees: []Tree) anyerror!Memory {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (builtin.os.tag) {
        .linux => {
            // Memory that a build takes or gives back between two readings must not
            // count twice, so what is available is read on both sides.
            const before = try linux.read(arena, io);
            if (trees.len > 0) linux.measure(arena, io, trees) catch for (trees) |*tree| {
                tree.used = 0;
            };
            const after = try linux.read(arena, io);
            return .{ .available = @min(before.available, after.available), .total = @min(before.total, after.total) };
        },
        .macos => return macos.read(),
        .windows => return windows.read(),
        else => return error.UnknownMemory,
    }
}

/// When this process started, as other processes will see it. 0 when not known.
pub fn ownStart(io: Io) u64 {
    if (builtin.os.tag != .linux) return 0;
    var buffer: [1024]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "/proc/self/stat", &buffer) catch return 0;
    return (linux.Stat.parse(text) orelse return 0).started;
}

pub fn ownPid() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.posix.system.getpid());
}

const linux = struct {
    /// Files of the kernel say that they are empty, which `readFileAlloc` believes.
    fn readKernel(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var reader = file.readerStreaming(io, &.{});
        return reader.interface.allocRemaining(arena, .limited(MAX_FILE_BYTES)) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            else => |e| return e,
        };
    }

    fn read(arena: Allocator, io: Io) !Memory {
        var memory = try parseMeminfo(try readKernel(arena, io, "/proc/meminfo"));
        const groups = readKernel(arena, io, "/proc/self/cgroup") catch |err| switch (err) {
            // A kernel without control groups.
            error.FileNotFound => return memory,
            else => |e| return e,
        };
        for ([_]*const Version{ &unified, &legacy }) |version| {
            var group = version.find(groups) orelse continue;
            // The limit of every group around it holds too. In a container, the path
            // can be one of the host, which leads nowhere here, but its root does not.
            for (0..MAX_GROUPS) |_| {
                if (try version.read(arena, io, group)) |own| memory = .{
                    .available = @min(memory.available, own.available),
                    .total = @min(memory.total, own.total),
                };
                if (group.len <= 1) break;
                group = std.fs.path.dirnamePosix(group) orelse "/";
            } else return error.UnknownMemory;
        }
        return memory;
    }

    fn parseMeminfo(text: []const u8) error{UnknownMemory}!Memory {
        return .{
            .available = kibibytes(text, "MemAvailable:") orelse return error.UnknownMemory,
            .total = kibibytes(text, "MemTotal:") orelse return error.UnknownMemory,
        };
    }

    /// The value of a line such as `MemTotal:   123 kB`, in bytes.
    fn kibibytes(text: []const u8, name: []const u8) ?u64 {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, name) orelse continue;
            const number = std.mem.cutSuffix(u8, std.mem.trim(u8, rest, " \t"), " kB") orelse return null;
            return (std.fmt.parseInt(u64, number, 10) catch return null) *| 1024;
        }
        return null;
    }

    /// The files of the two kinds of control groups.
    const Version = struct {
        root: []const u8,
        controller: []const u8,
        limits: []const []const u8,
        current: []const u8,
        /// The line of `memory.stat` with file pages that are easy to take back.
        reclaimable: []const u8,

        /// The path of the own group, from `/proc/self/cgroup`.
        fn find(version: *const Version, text: []const u8) ?[]const u8 {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| {
                _, const rest = std.mem.cutScalar(u8, line, ':') orelse continue;
                const controllers, const group = std.mem.cutScalar(u8, rest, ':') orelse continue;
                if (!std.mem.startsWith(u8, group, "/")) continue;
                // An empty list of controllers is the unified one.
                var names = std.mem.splitScalar(u8, controllers, ',');
                while (names.next()) |name| if (std.mem.eql(u8, name, version.controller)) return group;
            }
            return null;
        }

        /// Null when this group has no limit.
        fn read(version: *const Version, arena: Allocator, io: Io, group: []const u8) !?Memory {
            var lowest: ?u64 = null;
            for (version.limits) |name| {
                const text = try version.file(arena, io, group, name) orelse continue;
                const limit = try parseLimit(text) orelse continue;
                lowest = @min(lowest orelse limit, limit);
            }
            const limit = lowest orelse return null;
            const current = try version.file(arena, io, group, version.current) orelse return error.UnknownMemory;
            const stat = try version.file(arena, io, group, "memory.stat") orelse return error.UnknownMemory;
            return try left(limit, current, stat, version.reclaimable);
        }

        fn file(version: *const Version, arena: Allocator, io: Io, group: []const u8, name: []const u8) !?[]const u8 {
            const full = try std.fs.path.join(arena, &.{ version.root, std.mem.trimStart(u8, group, "/"), name });
            return readKernel(arena, io, full) catch |err| switch (err) {
                error.FileNotFound => null,
                else => |e| return e,
            };
        }
    };

    const unified: Version = .{
        .root = "/sys/fs/cgroup",
        .controller = "",
        // Above the lower one, processes are slowed down until they give up memory.
        .limits = &.{ "memory.max", "memory.high" },
        .current = "memory.current",
        .reclaimable = "inactive_file ",
    };
    const legacy: Version = .{
        .root = "/sys/fs/cgroup/memory",
        .controller = "memory",
        // No limit is a number that no host reaches.
        .limits = &.{"memory.limit_in_bytes"},
        .current = "memory.usage_in_bytes",
        .reclaimable = "total_inactive_file ",
    };

    fn parseLimit(text: []const u8) error{UnknownMemory}!?u64 {
        const word = std.mem.trimEnd(u8, text, "\n");
        if (std.mem.eql(u8, word, "max")) return null;
        return std.fmt.parseInt(u64, word, 10) catch error.UnknownMemory;
    }

    fn left(limit: u64, current: []const u8, stat: []const u8, reclaimable: []const u8) error{UnknownMemory}!Memory {
        const used = try parseLimit(current) orelse return error.UnknownMemory;
        var lines = std.mem.tokenizeScalar(u8, stat, '\n');
        const cached = while (lines.next()) |line| {
            const number = std.mem.cutPrefix(u8, line, reclaimable) orelse continue;
            break std.fmt.parseInt(u64, number, 10) catch return error.UnknownMemory;
        } else return error.UnknownMemory;
        return .{ .available = limit -| (used -| cached), .total = limit };
    }

    const Stat = struct {
        parent: u32,
        started: u64,

        /// The name of the program comes first, and can have spaces and parentheses.
        fn parse(text: []const u8) ?Stat {
            const end = std.mem.findScalarLast(u8, text, ')') orelse return null;
            var fields = std.mem.tokenizeAny(u8, text[end + 1 ..], " \n");
            var stat: Stat = undefined;
            // The state is field 3.
            for (3..23) |number| {
                const field = fields.next() orelse return null;
                switch (number) {
                    4 => stat.parent = std.fmt.parseInt(u32, field, 10) catch return null,
                    22 => stat.started = std.fmt.parseInt(u64, field, 10) catch return null,
                    else => {},
                }
            }
            return stat;
        }
    };

    const Processes = std.AutoArrayHashMapUnmanaged(u32, Stat);

    fn measure(arena: Allocator, io: Io, trees: []Tree) !void {
        var proc = try Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true });
        defer proc.close(io);
        var processes: Processes = .empty;
        var it = proc.iterate();
        while (try it.next(io)) |entry| {
            const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
            if (processes.count() == MAX_PROCESSES) return error.TooManyProcesses;
            var buffer: [1024]u8 = undefined;
            // It can have ended by now.
            const stat = Stat.parse(readOf(io, proc, pid, "stat", &buffer) orelse continue) orelse continue;
            try processes.put(arena, pid, stat);
        }
        const uses = try arena.alloc(Use, trees.len);
        @memset(uses, .{});
        for (processes.keys()) |pid| {
            const index = owner(&processes, trees, pid) orelse continue;
            var buffer: [16 * 1024]u8 = undefined;
            // Pages of files are shared, and can be dropped.
            if (readOf(io, proc, pid, "smaps_rollup", &buffer)) |text| if (kibibytes(text, "Pss_Anon:")) |share| {
                uses[index].addShare(share);
                continue;
            };
            uses[index].addWhole(kibibytes(readOf(io, proc, pid, "status", &buffer) orelse continue, "RssAnon:") orelse continue);
        }
        for (trees, uses) |*tree, *use| tree.used = use.total();
    }

    /// Adds up the processes of one build to no more than they use together.
    const Use = struct {
        shares: u64 = 0,
        largest: u64 = 0,

        /// Of a process whose shared pages are divided among those that have them.
        fn addShare(self: *Use, bytes: u64) void {
            self.shares +|= bytes;
        }

        /// Of a process where only the sum of all its pages is known, as with an older
        /// kernel. Any of them can be pages of another process too.
        fn addWhole(self: *Use, bytes: u64) void {
            self.largest = @max(self.largest, bytes);
        }

        fn total(self: *const Use) u64 {
            return @max(self.shares, self.largest);
        }
    };

    fn readOf(io: Io, proc: Io.Dir, pid: u32, name: []const u8, buffer: []u8) ?[]const u8 {
        var path_buffer: [32]u8 = undefined;
        const sub_path = std.mem.print(&path_buffer, "{d}/{s}", .{ pid, name }) catch return null;
        return proc.readFile(io, sub_path, buffer) catch null;
    }

    /// The index of the tree that `pid` is in. The number of a governor can be used again after
    /// it, or in another container, so the time of its start has to match.
    fn owner(processes: *const Processes, trees: []const Tree, pid: u32) ?usize {
        var next = pid;
        for (0..MAX_DEPTH) |_| {
            const stat = processes.get(next) orelse return null;
            for (trees, 0..) |*tree, index| if (tree.pid == next and tree.started != 0 and tree.started == stat.started) return index;
            next = stat.parent;
        }
        return null;
    }
};

const macos = struct {
    const HOST_VM_INFO64: c_int = 4;

    /// `struct vm_statistics64` of `mach/vm_statistics.h`, as far as every supported
    /// version fills it in.
    const Statistics = extern struct {
        free: u32,
        active: u32,
        inactive: u32,
        wired: u32,
        zero_fill: u64,
        reactivations: u64,
        pageins: u64,
        pageouts: u64,
        faults: u64,
        cow_faults: u64,
        lookups: u64,
        hits: u64,
        purges: u64,
        purgeable: u32,
        speculative: u32,
        decompressions: u64,
        compressions: u64,
        swapins: u64,
        swapouts: u64,
        compressor: u32,
        throttled: u32,
        external: u32,
        internal: u32,
        uncompressed_in_compressor: u64,

        /// `free` has the speculative pages in it, which are backed by files too.
        fn availablePages(self: *const Statistics) u64 {
            const files = @min(@as(u64, self.inactive) + self.speculative, self.external);
            return @as(u64, self.free -| self.speculative) + self.purgeable + files;
        }
    };

    extern "c" fn host_statistics64(host: std.c.mach_port_t, flavor: c_int, info: *Statistics, count: *u32) c_int;

    fn read() !Memory {
        const wanted = @sizeOf(Statistics) / @sizeOf(u32);
        comptime std.debug.assert(wanted == 38);
        var statistics: Statistics = undefined;
        var count: u32 = wanted;
        if (host_statistics64(std.c.mach_host_self(), HOST_VM_INFO64, &statistics, &count) != 0 or count < wanted) return error.UnknownMemory;
        var page_bytes: u64 = 0;
        var len: usize = @sizeOf(u64);
        if (std.c.sysctlbyname("hw.pagesize", &page_bytes, &len, null, 0) != 0 or page_bytes == 0) return error.UnknownMemory;
        return .{
            .available = statistics.availablePages() *| page_bytes,
            .total = std.process.totalSystemMemory() catch return error.UnknownMemory,
        };
    }
};

const windows = struct {
    const MemoryStatus = extern struct {
        length: u32 = @sizeOf(MemoryStatus),
        load: u32 = 0,
        total_physical: u64 = 0,
        available_physical: u64 = 0,
        /// The commit limit, which is more than the page file.
        total_commit: u64 = 0,
        available_commit: u64 = 0,
        total_virtual: u64 = 0,
        available_virtual: u64 = 0,
        available_extended: u64 = 0,
    };

    extern "kernel32" fn GlobalMemoryStatusEx(status: *MemoryStatus) callconv(.winapi) std.os.windows.BOOL;

    fn read() !Memory {
        var status: MemoryStatus = .{};
        if (!GlobalMemoryStatusEx(&status).toBool()) return error.UnknownMemory;
        return .{
            .available = @min(status.available_physical, status.available_commit),
            .total = @min(status.total_physical, status.total_commit),
        };
    }
};

const testing = std.testing;

test "this host says how much memory it has" {
    const memory = try readSystem(null, testing.allocator, testing.io, &.{});
    try testing.expect(memory.total > 0);
    try testing.expect(memory.available <= memory.total);
}

test "available memory comes from the kernel, and is unknown without it" {
    const memory = try linux.parseMeminfo("MemTotal:       32864256 kB\nMemFree:         100 kB\nMemAvailable:   14585856 kB\n");
    try testing.expectEqual(Memory{ .available = 14585856 * 1024, .total = 32864256 * 1024 }, memory);
    for ([_][]const u8{ "", "MemTotal: 1 kB\nMemFree: 1 kB\n", "MemTotal: 1 kB\nMemAvailable: 1\n", "MemTotal: 1 kB\nMemAvailable: x kB\n" }) |text| {
        try testing.expectError(error.UnknownMemory, linux.parseMeminfo(text));
    }
}

test "control groups are found and leave less" {
    const text = "12:cpu,memory:/docker/a\n1:name=systemd:/x\n0::/user.slice/a:b\n";
    try testing.expectEqualStrings("/user.slice/a:b", linux.unified.find(text).?);
    try testing.expectEqualStrings("/docker/a", linux.legacy.find(text).?);
    try testing.expectEqual(null, linux.legacy.find("0::/\n"));

    try testing.expectEqual(null, try linux.parseLimit("max\n"));
    try testing.expectEqual(4096, try linux.parseLimit("4096\n"));
    try testing.expectError(error.UnknownMemory, linux.parseLimit("lots\n"));
    const stat = "anon 700\nfile 300\ninactive_file 200\n";
    try testing.expectEqual(Memory{ .available = 200, .total = 1000 }, try linux.left(1000, "1000\n", stat, linux.unified.reclaimable));
    try testing.expectEqual(0, (try linux.left(500, "1000\n", stat, linux.unified.reclaimable)).available);
    try testing.expectError(error.UnknownMemory, linux.left(1000, "1000\n", "anon 1\n", linux.unified.reclaimable));
}

test "a process belongs to the governor above it" {
    const line = "4321 (a ) b (c) S 77 1 1 0 -1 4194304 1 2 3 4 5 6 7 8 20 0 1 0 987654 1 1\n";
    try testing.expectEqual(linux.Stat{ .parent = 77, .started = 987654 }, linux.Stat.parse(line).?);
    for ([_][]const u8{ "", "1 (a) S 1", "1 a S 1", "1 (a) S x 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1" }) |bad| try testing.expectEqual(null, linux.Stat.parse(bad));

    var processes: linux.Processes = .empty;
    defer processes.deinit(testing.allocator);
    for ([_][3]u32{ .{ 1, 0, 1 }, .{ 10, 1, 50 }, .{ 11, 10, 51 }, .{ 12, 11, 52 }, .{ 20, 1, 53 }, .{ 30, 31, 1 }, .{ 31, 30, 1 } }) |row| {
        try processes.put(testing.allocator, row[0], .{ .parent = row[1], .started = row[2] });
    }
    var trees = [_]Tree{ .{ .pid = 10, .started = 50 }, .{ .pid = 20, .started = 99 }, .{ .pid = 1, .started = 0 } };
    try testing.expectEqual(0, linux.owner(&processes, &trees, 12).?);
    // Another process has that number now, or its start is not known.
    try testing.expectEqual(null, linux.owner(&processes, &trees, 20));
    try testing.expectEqual(null, linux.owner(&processes, &trees, 1));
    // A list that was read while it changed can go in circles.
    try testing.expectEqual(null, linux.owner(&processes, &trees, 30));
}

test "the use of this process is measured where it can be" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const started = ownStart(testing.io);
    try testing.expect(started != 0);
    const bytes = try testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer testing.allocator.free(bytes);
    @memset(bytes, 1);
    var trees = [_]Tree{ .{ .pid = ownPid(), .started = started }, .{ .pid = ownPid(), .started = started + 1 } };
    _ = try readSystem(null, testing.allocator, testing.io, &trees);
    try testing.expect(trees[0].used >= bytes.len);
    try testing.expectEqual(0, trees[1].used);
}

test "memory that a fork shares counts once" {
    var use: linux.Use = .{};
    use.addShare(30);
    use.addShare(30);
    try testing.expectEqual(60, use.total());
    // These two can be the same pages, and those from above.
    use.addWhole(50);
    use.addWhole(70);
    try testing.expectEqual(70, use.total());

    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const system = std.os.linux;
    const bytes = try testing.allocator.alloc(u8, 64 * 1024 * 1024);
    defer testing.allocator.free(bytes);
    @memset(bytes, 1);
    var children: [3]std.posix.pid_t = undefined;
    var started: usize = 0;
    defer for (children[0..started]) |pid| {
        std.posix.kill(pid, .KILL) catch {};
        var status: i32 = undefined;
        _ = system.waitpid(pid, &status, 0);
    };
    for (&children) |*pid| {
        const result = system.fork();
        try testing.expectEqual(.SUCCESS, system.errno(result));
        // Only system calls: the other threads of this process are not there.
        if (result == 0) while (true) {
            _ = system.pause();
        };
        pid.* = @intCast(result);
        started += 1;
    }
    var trees = [_]Tree{.{ .pid = ownPid(), .started = ownStart(testing.io) }};
    _ = try readSystem(null, testing.allocator, testing.io, &trees);
    // On a kernel without shares, the largest process stands for all.
    try testing.expect(trees[0].used >= bytes.len);
    try testing.expect(trees[0].used < 2 * bytes.len);
}

test "macOS pages are counted once" {
    var statistics = std.mem.zeroes(macos.Statistics);
    statistics.free = 100;
    statistics.speculative = 30;
    statistics.purgeable = 5;
    statistics.inactive = 50;
    statistics.external = 60;
    try testing.expectEqual(70 + 5 + 60, statistics.availablePages());
    statistics.external = 1000;
    try testing.expectEqual(70 + 5 + 80, statistics.availablePages());
}
