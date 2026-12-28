//! The directory that all `jig govern` of one user on one host share.
//!
//! All of it is read and changed under the admission lock, with one exception: a
//! seat is given up by closing its lock file, which needs nobody's permission and
//! which the kernel does for a process that dies.
//!
//! The default directory has the name of the host in its path, because a home
//! directory can be shared by hosts while their memory is not. One that is named by
//! the user is taken as it is, and must not be shared between hosts.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const policy = @import("policy.zig");
const Record = policy.Record;
const Seat = policy.Seat;

pub const limits_name = "govern.zon";
const admission_name = "admission.lock";
/// Longest time for one try to get the admission lock. Others hold it for as long
/// as it takes to look at all seats.
const ADMISSION_WAIT_MS: u64 = 2000;
const ADMISSION_POLL_MS: i64 = 5;
const MAX_LIMITS_BYTES: usize = 64 * 1024;

/// Nobody else needs to know what this user builds.
const private_dir: Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

/// `<cache>/jig/govern/<host>`. Null when the environment does not say where the
/// cache of the user is.
pub fn defaultPath(arena: Allocator, environ: *const Environ.Map) Allocator.Error!?[]const u8 {
    var name_buffer: if (builtin.os.tag == .windows) void else [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = if (builtin.os.tag == .windows)
        environ.get("COMPUTERNAME") orelse return null
    else
        std.posix.gethostname(&name_buffer) catch return null;
    const base: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{absolute(environ, "LOCALAPPDATA") orelse return null},
        .macos => &.{ absolute(environ, "HOME") orelse return null, "Library", "Caches" },
        else => if (absolute(environ, "XDG_CACHE_HOME")) |cache| &.{cache} else &.{ absolute(environ, "HOME") orelse return null, ".cache" },
    };
    const own = try arena.dupe(u8, host);
    // A name of dots only would be another directory.
    for (own) |*byte| if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '-') {
        byte.* = '_';
    };
    if (own.len == 0) return null;
    return try path.join(arena, &.{ try path.join(arena, base), "jig", "govern", own });
}

fn absolute(environ: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    return if (path.isAbsolute(value)) value else null;
}

/// All seats whose lock is held, at one moment.
pub const Snapshot = struct {
    buffer: [policy.MAX_SEATS]Seat = undefined,
    len: usize = 0,

    pub fn seats(self: *Snapshot) []Seat {
        return self.buffer[0..self.len];
    }
};

/// A seat of this process.
pub const Claim = struct {
    index: usize,
    /// Closing it gives up the seat. It must reach no other program, except the one
    /// that `child` makes responsible for it.
    lock: Io.File,
    record: Record,
};

pub const Store = struct {
    io: Io,
    dir: Io.Dir,

    pub fn create(io: Io, dir_path: []const u8) !Store {
        return .{ .io = io, .dir = try Io.Dir.cwd().createDirPathOpen(io, dir_path, .{ .permissions = private_dir }) };
    }

    /// Null when nobody has used it yet.
    pub fn open(io: Io, dir_path: []const u8) !?Store {
        return .{ .io = io, .dir = Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        } };
    }

    pub fn close(self: *Store) void {
        self.dir.close(self.io);
    }

    /// The text of the limits, or null when there is no such file.
    pub fn readLimits(self: *const Store, arena: Allocator) !?[:0]const u8 {
        return self.dir.readFileAllocOptions(self.io, limits_name, arena, .limited(MAX_LIMITS_BYTES), .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
    }

    /// The only file that several processes can create at once. On macOS, that can
    /// fail with `FileNotFound` for one of them, although the directory is there. An
    /// exclusive create tells whether the file came from somebody else. If it did, it
    /// stays, since nobody deletes it.
    fn openAdmission(self: *const Store) !Io.File {
        const io = self.io;
        return self.dir.createFile(io, admission_name, .{ .truncate = false, .read = true }) catch |err| {
            if (!builtin.os.tag.isDarwin() or err != error.FileNotFound) return err;
            return self.dir.createFile(io, admission_name, .{ .exclusive = true, .read = true }) catch |again| switch (again) {
                error.PathAlreadyExists => self.dir.openFile(io, admission_name, .{ .mode = .read_write }),
                else => |e| return e,
            };
        };
    }

    /// Null when somebody else does not let go of it, for example because it was
    /// stopped at that moment. Closing the file releases it.
    pub fn lockAdmission(self: *const Store) !?Io.File {
        const io = self.io;
        const file = try self.openAdmission();
        errdefer file.close(io);
        var waited: policy.Waited = .{ .last_ms = nowMs(io) };
        while (!try file.tryLock(io, .exclusive)) {
            waited.observe(nowMs(io));
            if (waited.left(ADMISSION_WAIT_MS) == 0) {
                file.close(io);
                return null;
            }
            try io.sleep(.fromMilliseconds(ADMISSION_POLL_MS), .awake);
        }
        return file;
    }

    /// Needs the admission lock, since it takes every free lock for an instant. An
    /// error is one of the directory: a lock that cannot be tried is not free.
    pub fn look(self: *const Store, snapshot: *Snapshot) !void {
        const io = self.io;
        snapshot.len = 0;
        for (0..policy.MAX_SEATS) |index| {
            const file = self.dir.openFile(io, (Names.of(index)).lock(), .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            defer file.close(io);
            if (try file.tryLock(io, .exclusive)) continue;
            snapshot.buffer[snapshot.len] = .{ .index = index, .record = self.read(index) };
            snapshot.len += 1;
        }
    }

    fn read(self: *const Store, index: usize) ?Record {
        var text: [policy.MAX_RECORD_BYTES + 1]u8 = undefined;
        const bytes = self.dir.readFile(self.io, (Names.of(index)).record(), &text) catch return null;
        var memory: [policy.MAX_PARSE_BYTES]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        return Record.parse(fixed.allocator(), bytes) catch null;
    }

    /// Takes a free seat, or returns null when there is none. Needs the admission
    /// lock.
    pub fn claim(self: *const Store, record: *const Record) !?Claim {
        for (0..policy.MAX_SEATS) |index| {
            const lock = self.dir.createFile(self.io, (Names.of(index)).lock(), .{
                .truncate = false,
                .read = true,
                .lock = .exclusive,
                .lock_nonblocking = true,
            }) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => |e| return e,
            };
            errdefer lock.close(self.io);
            const own: Claim = .{ .index = index, .lock = lock, .record = record.* };
            try self.write(&own);
            return own;
        }
        return null;
    }

    /// Needs the admission lock. A record that was cut short belongs to a process
    /// that is gone, or that is about to give up.
    pub fn write(self: *const Store, own: *const Claim) !void {
        var buffer: [policy.MAX_RECORD_BYTES]u8 = undefined;
        var writer: Io.Writer = .fixed(&buffer);
        try std.json.Stringify.value(own.record, .{}, &writer);
        try self.dir.writeFile(self.io, .{ .sub_path = (Names.of(own.index)).record(), .data = writer.buffered() });
    }
};

const Names = struct {
    buffers: [2]["seat-000.lock".len]u8,

    fn of(index: usize) Names {
        std.debug.assert(index < policy.MAX_SEATS);
        var names: Names = undefined;
        _ = std.mem.print(&names.buffers[0], "seat-{d:0>3}.lock", .{index}) catch unreachable;
        _ = std.mem.print(&names.buffers[1], "seat-{d:0>3}.json", .{index}) catch unreachable;
        return names;
    }

    fn lock(names: *const Names) []const u8 {
        return &names.buffers[0];
    }

    fn record(names: *const Names) []const u8 {
        return &names.buffers[1];
    }
};

/// The same for all processes of a host, and only good for differences.
pub fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

/// Seconds since 1970.
pub fn wallSeconds(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

const testing = std.testing;

fn testRecord(token: u64) Record {
    return .{
        .state = .holding,
        .ticket = 1,
        .token = token,
        .pid = 1,
        .pid_started = 0,
        .jobs = 1,
        .memory = 0,
        .max_jobs = 1,
        .keep_free = 0,
        .since = 0,
        .seen_ms = 0,
    };
}

test "a record counts only while its lock is held" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = io, .dir = tmp.dir };
    var snapshot: Snapshot = .{};
    try store.look(&snapshot);
    try testing.expectEqual(0, snapshot.len);

    const first = (try store.claim(&testRecord(11))).?;
    const second = (try store.claim(&testRecord(22))).?;
    try testing.expectEqual(1, second.index);
    try store.look(&snapshot);
    try testing.expectEqual(2, snapshot.len);
    try testing.expectEqual(22, snapshot.seats()[1].record.?.token);

    first.lock.close(io);
    try store.look(&snapshot);
    try testing.expectEqual(1, snapshot.len);
    try testing.expectEqual(1, snapshot.seats()[0].index);
    // The files stay, and the seat is used again.
    try testing.expect((try tmp.dir.statFile(io, "seat-000.json", .{})).size > 0);
    const third = (try store.claim(&testRecord(33))).?;
    defer third.lock.close(io);
    try testing.expectEqual(0, third.index);

    try tmp.dir.writeFile(io, .{ .sub_path = "seat-001.json", .data = "{\"version\":1," });
    try store.look(&snapshot);
    try testing.expectEqual(null, snapshot.seats()[1].record);
    second.lock.close(io);
    try store.look(&snapshot);
    try testing.expectEqual(1, snapshot.len);
}

test "seats run out, and one that is given up is free again" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = io, .dir = tmp.dir };
    var claims: [policy.MAX_SEATS]Claim = undefined;
    for (&claims) |*own| own.* = (try store.claim(&testRecord(1))).?;
    try testing.expectEqual(null, try store.claim(&testRecord(1)));
    claims[77].lock.close(io);
    claims[77] = (try store.claim(&testRecord(1))).?;
    try testing.expectEqual(77, claims[77].index);
    for (&claims) |*own| own.lock.close(io);
}

test "one at a time is admitted" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = io, .dir = tmp.dir };
    const lock = (try store.lockAdmission()).?;
    const other = try tmp.dir.createFile(io, admission_name, .{ .truncate = false, .read = true });
    defer other.close(io);
    try testing.expect(!try other.tryLock(io, .exclusive));
    lock.close(io);
    try testing.expect(try other.tryLock(io, .exclusive));
}

test "all who are the first at the same moment get in" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Racer = struct {
        fn open(store: *const Store, ready: *std.atomic.Value(usize), all: usize) anyerror!void {
            _ = ready.fetchAdd(1, .acq_rel);
            while (ready.load(.acquire) < all) std.atomic.spinLoopHint();
            (try store.openAdmission()).close(store.io);
        }
    };
    const RACERS = 4;
    for (0..500) |round| {
        var name: [8]u8 = undefined;
        const dir = try tmp.dir.createDirPathOpen(io, try std.mem.print(&name, "{d}", .{round}), .{});
        const store: Store = .{ .io = io, .dir = dir };
        defer dir.close(io);
        var ready: std.atomic.Value(usize) = .init(0);
        var threads: [RACERS]Io.Future(anyerror!void) = undefined;
        var started: usize = 0;
        errdefer {
            // Nobody waits for those who never came.
            ready.store(RACERS, .release);
            for (threads[0..started]) |*thread| thread.cancel(io) catch {};
        }
        while (started < RACERS) : (started += 1) threads[started] = try io.concurrent(Racer.open, .{ &store, &ready, RACERS });
        for (&threads) |*thread| try thread.await(io);
    }
}

test "the default directory belongs to one user and one host" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(arena);
    try testing.expectEqual(null, try defaultPath(arena, &environ));
    const home = if (builtin.os.tag == .windows) "C:\\home" else "/home/u";
    try environ.put(if (builtin.os.tag == .windows) "LOCALAPPDATA" else "HOME", home);
    try environ.put("COMPUTERNAME", "host");
    const found = (try defaultPath(arena, &environ)).?;
    try testing.expect(std.mem.startsWith(u8, found, home));
    try testing.expectEqualStrings("govern", path.basename(path.dirname(found).?));
    try testing.expect(path.basename(found).len > 0);
    // A relative one would depend on the working directory.
    try environ.put(if (builtin.os.tag == .windows) "LOCALAPPDATA" else "HOME", "home");
    try testing.expectEqual(null, try defaultPath(arena, &environ));
}
