//! Waits for a seat, runs the command on it, and says who has one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const child = @import("child.zig");
const policy = @import("policy.zig");
const probe_ns = @import("probe.zig");
const store_ns = @import("store.zig");
const Store = store_ns.Store;

/// The command was not started: it did not get its turn, or never can. Never the
/// word of the command.
pub const EXIT_GOVERN: u8 = 125;
pub const DEFAULT_WAIT_MS: u64 = 30 * std.time.ms_per_min;
/// How often a waiting command looks whether it is its turn.
const POLL_MS: u64 = 200;
/// How often it writes down that it is still there.
const SEEN_MS: i64 = 2000;

comptime {
    // Being slow once is not being stopped.
    std.debug.assert(policy.STALE_WAITER_MS >= 4 * SEEN_MS);
}

pub const variables = struct {
    /// Names the shared directory, like `--dir`. Also set for the command.
    pub const dir = "JIG_GOVERN_DIR";
    /// Set for the command: the number of jobs that it may start.
    pub const jobs = "JIG_GOVERN_JOBS";
    /// Set for the command: the bytes that are reserved for it, or 0.
    pub const memory = "JIG_GOVERN_MEMORY";
    /// Set for the command: shows an inner `jig govern` that there is a grant.
    pub const grant = "JIG_GOVERN_GRANT";
};

pub const Reported = error{Reported};

pub const Context = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ: *Environ.Map,
    log: *Io.Writer,
    probe: probe_ns.Probe,

    fn fail(self: *const Context, comptime format: []const u8, args: anytype) Reported {
        self.log.print("jig govern: " ++ format ++ "\n", args) catch {};
        return error.Reported;
    }

    fn cpus() u32 {
        return @intCast(@min(std.math.maxInt(u32), std.Thread.getCpuCount() catch 1));
    }

    /// Absolute, because the command can have another working directory.
    fn directory(self: *const Context, option: ?[]const u8) ![]const u8 {
        const value = self.environ.get(variables.dir) orelse "";
        const given = option orelse if (value.len > 0) value else {
            return try store_ns.defaultPath(self.arena, self.environ) orelse
                self.fail("the environment names no cache directory; name one with --dir or {s}", .{variables.dir});
        };
        return std.fs.path.resolve(self.arena, &.{ try std.process.currentPathAlloc(self.io, self.arena), given });
    }

    /// What everybody agreed on. A file that cannot be used is an error, because
    /// the others may be able to use it.
    fn agreed(self: *const Context, store: *const Store, dir: []const u8) !policy.Wanted {
        const File = struct { jobs: ?u32 = null, keep_free: ?[]const u8 = null };
        const file_path = try std.fs.path.join(self.arena, &.{ dir, store_ns.limits_name });
        const source = try store.readLimits(self.arena) orelse return .{};
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const file = std.zon.parse.fromSlice(File, .{ .gpa = self.gpa, .arena = self.arena, .source = source, .diagnostics = &diagnostics }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.ParseZon => return self.fail("cannot use the limits: {f}", .{diagnostics.fmt(file_path)}),
        };
        if (file.jobs) |jobs| if (jobs == 0) return self.fail("{s}: .jobs has to be at least 1", .{file_path});
        return .{
            .max_jobs = file.jobs,
            .keep_free = if (file.keep_free) |text| policy.parseSize(text) orelse
                return self.fail("{s}: .keep_free has to be a size such as 512M or 4G", .{file_path}) else null,
        };
    }

    fn readMemory(self: *const Context, trees: []probe_ns.Tree) !policy.Memory {
        return self.probe.read(self.probe.context, self.gpa, self.io, trees) catch |err|
            self.fail("not started: a limit on memory was asked for, and the available memory is unknown: {t}", .{err});
    }

    /// Fills in what each build uses, and returns what is available.
    fn measure(self: *const Context, seats: []policy.Seat) !policy.Memory {
        var trees: [policy.MAX_SEATS]probe_ns.Tree = undefined;
        var owners: [policy.MAX_SEATS]*policy.Seat = undefined;
        var len: usize = 0;
        for (seats) |*seat| if (seat.record) |*record| {
            if (record.state != .holding or record.memory == 0) continue;
            trees[len] = .{ .pid = record.pid, .started = record.pid_started };
            owners[len] = seat;
            len += 1;
        };
        const memory = try self.readMemory(trees[0..len]);
        for (trees[0..len], owners[0..len]) |*tree, seat| seat.used = tree.used;
        return memory;
    }
};

pub const Options = struct {
    dir: ?[]const u8 = null,
    /// Null asks for all of them, since a command can use every processor.
    jobs: ?u32 = null,
    memory: ?u64 = null,
    limits: policy.Wanted = .{},
    wait_ms: u64 = DEFAULT_WAIT_MS,
    command: []const []const u8,
};

/// Returns the exit code of the command, or ends this process by the signal that
/// ended the command.
pub fn run(context: *const Context, options: *const Options) !u8 {
    const io = context.io;
    const dir = try context.directory(options.dir);
    var store = Store.create(io, dir) catch |err| return context.fail("cannot use {s}: {t}", .{ dir, err });
    defer store.close();
    // What is inside has to queue in the same place.
    try context.environ.put(variables.dir, dir);

    if (try outerGrant(context, &store)) |*outer| {
        const jobs = options.jobs orelse outer.jobs;
        const memory = options.memory orelse outer.memory;
        // It would wait for the command that waits for it.
        if (jobs > outer.jobs) return context.fail("not started: this runs inside of a grant of {d} job{s}, and asks for {d}", .{ outer.jobs, policy.plural(outer.jobs), jobs });
        if (memory > outer.memory) return context.fail("not started: this runs inside of a grant that reserves less memory; ask for it there", .{});
        return start(context, options.command, .{ .jobs = jobs, .memory = memory }, null);
    }
    _ = context.environ.swapRemove(variables.grant);

    const limits = policy.agree(try context.agreed(&store, dir), options.limits, Context.cpus(), options.memory != null) catch |err| return switch (err) {
        error.LooserJobs => context.fail("not started: --max-jobs is above the limit in {s} of {s}; options can only make it stricter", .{ store_ns.limits_name, dir }),
        error.LooserMemory => context.fail("not started: --keep-free is below the limit in {s} of {s}; options can only make it stricter", .{ store_ns.limits_name, dir }),
    };
    const request: policy.Request = .{ .jobs = options.jobs orelse limits.max_jobs, .memory = options.memory orelse 0 };
    const total: ?u64 = if (request.memory > 0 or limits.keep_free > 0) (try context.readMemory(&.{})).total else null;
    policy.check(request, limits, total) catch |err| return switch (err) {
        error.TooManyJobs => context.fail("not started: {d} jobs can never be granted, the limit is {d}", .{ request.jobs, limits.max_jobs }),
        error.TooMuchMemory => context.fail("not started: that much memory can never be granted: {f} and {f} to keep free, of {f}", .{ Size{ .bytes = request.memory }, Size{ .bytes = limits.keep_free }, Size{ .bytes = total.? } }),
    };

    var queue: Queue = .{ .context = context, .store = &store, .limits = limits, .request = request };
    defer if (queue.own) |*own| own.lock.close(io);
    if (!try queue.wait(options.wait_ms)) return EXIT_GOVERN;
    return start(context, options.command, request, &queue.own.?);
}

/// The grant that this process already runs on, if there is one.
fn outerGrant(context: *const Context, store: *const Store) !?policy.Record {
    const marker = policy.Marker.parse(context.environ.get(variables.grant) orelse return null) orelse return null;
    const lock = try store.lockAdmission() orelse return context.fail("not started: {s}", .{policy.Reason.admission.text()});
    defer lock.close(context.io);
    var snapshot: store_ns.Snapshot = .{};
    try store.look(&snapshot);
    return (marker.find(snapshot.seats()) orelse return null).*;
}

fn start(context: *const Context, command: []const []const u8, request: policy.Request, own: ?*const store_ns.Claim) !u8 {
    const arena = context.arena;
    try context.environ.put(variables.jobs, try arena.print("{d}", .{request.jobs}));
    try context.environ.put(variables.memory, try arena.print("{d}", .{request.memory}));
    if (own) |claim| {
        const marker: policy.Marker = .{ .index = claim.index, .token = claim.record.token };
        try context.environ.put(variables.grant, try arena.print("{f}", .{marker}));
    }
    if (policy.Advice.of(command, request.jobs, Context.cpus())) |advice| switch (advice) {
        .no_jobs => try context.log.print("jig govern: zig build has no -j and will use every processor; the grant is -j{d}\n", .{request.jobs}),
        .too_many => |count| try context.log.print("jig govern: zig build has -j{d}, and the grant is -j{d}\n", .{ count, request.jobs }),
    };
    return child.run(&.{
        .arena = arena,
        .io = context.io,
        .environ = context.environ,
        .command = command,
        .lock = if (own) |claim| claim.lock else null,
        .log = context.log,
    });
}

const Queue = struct {
    context: *const Context,
    store: *const Store,
    limits: policy.Limits,
    request: policy.Request,
    own: ?store_ns.Claim = null,
    snapshot: store_ns.Snapshot = .{},
    /// The last that was read.
    memory: ?policy.Memory = null,

    fn assertInvariants(self: *const Queue) void {
        std.debug.assert(self.request.jobs > 0 and self.request.jobs <= self.limits.max_jobs);
    }

    /// Whether the command got its turn. There is always one try, and one more
    /// at the end of the time.
    fn wait(self: *Queue, limit_ms: u64) !bool {
        defer self.assertInvariants();
        const io = self.context.io;
        const log = self.context.log;
        var waited: policy.Waited = .{ .last_ms = store_ns.nowMs(io) };
        var is_told = false;
        while (true) {
            const left = waited.left(limit_ms);
            const reason = try self.attempt() orelse return true;
            if (left == 0) {
                try log.print("jig govern: not started, waited {f}: ", .{Seconds{ .count = waited.elapsed_ms / std.time.ms_per_s }});
                try self.explain(reason);
                return false;
            }
            if (!is_told) {
                is_told = true;
                try log.print("jig govern: waiting up to {f}: ", .{Seconds{ .count = limit_ms / std.time.ms_per_s }});
                try self.explain(reason);
            }
            try io.sleep(.fromMilliseconds(@intCast(@min(left, POLL_MS))), .awake);
            waited.observe(store_ns.nowMs(io));
        }
    }

    /// Null when the seat is held from now on.
    fn attempt(self: *Queue) !?policy.Reason {
        const context = self.context;
        const store = self.store;
        const lock = try store.lockAdmission() orelse return .admission;
        defer lock.close(context.io);
        try store.look(&self.snapshot);
        const seats = self.snapshot.seats();
        const now = store_ns.nowMs(context.io);
        if (self.own == null) {
            var token: [8]u8 = undefined;
            try context.io.randomSecure(&token);
            self.own = try store.claim(&.{
                .state = .waiting,
                .ticket = policy.nextTicket(seats),
                .token = @bitCast(token),
                .pid = probe_ns.ownPid(),
                .pid_started = probe_ns.ownStart(context.io),
                .jobs = self.request.jobs,
                .memory = self.request.memory,
                .max_jobs = self.limits.max_jobs,
                .keep_free = self.limits.keep_free,
                .since = store_ns.wallSeconds(context.io),
                .seen_ms = now,
            });
        }
        const own = if (self.own) |*own| own else return .no_seat;

        var question: policy.Question = .{
            .request = self.request,
            .limits = self.limits,
            .ticket = own.record.ticket,
            .index = own.index,
            .seats = seats,
            .now_ms = now,
        };
        var decision = policy.decide(&question);
        if (decision == .needs_memory) {
            self.memory = try context.measure(seats);
            question.memory = self.memory;
            decision = policy.decide(&question);
        }
        switch (decision) {
            .needs_memory => unreachable,
            .wait => |reason| {
                if (now -| own.record.seen_ms >= SEEN_MS or now < own.record.seen_ms) {
                    own.record.seen_ms = now;
                    try store.write(own);
                }
                return reason;
            },
            .admit => {
                own.record.state = .holding;
                own.record.since = store_ns.wallSeconds(context.io);
                try store.write(own);
                return null;
            },
        }
    }

    /// Ends the line.
    fn explain(self: *Queue, reason: policy.Reason) !void {
        const log = self.context.log;
        const request = self.request;
        try log.print("{s} for {d} job{s}", .{ reason.text(), request.jobs, policy.plural(request.jobs) });
        if (request.memory > 0) try log.print(" and {f}", .{Size{ .bytes = request.memory }});
        if (reason == .memory) if (self.memory) |memory| {
            try log.print(" (available {f}, to keep free {f})", .{ Size{ .bytes = memory.available }, Size{ .bytes = self.limits.keep_free } });
        };
        try log.writeAll("; ");
        // The own seat is none of those who hold something.
        const seats = self.snapshot.seats();
        var others: store_ns.Snapshot = .{};
        for (seats) |seat| if (self.own == null or seat.index != self.own.?.index) {
            others.buffer[others.len] = seat;
            others.len += 1;
        };
        try policy.writeHolders(log, others.seats(), store_ns.wallSeconds(self.context.io));
        try log.writeAll("\n");
    }
};

const Size = struct {
    bytes: u64,

    pub fn format(self: Size, writer: *Io.Writer) Io.Writer.Error!void {
        try policy.writeSize(writer, self.bytes);
    }
};

const Seconds = struct {
    count: u64,

    pub fn format(self: Seconds, writer: *Io.Writer) Io.Writer.Error!void {
        try policy.writeDuration(writer, self.count);
    }
};

/// Prints the limits, what is available, and one line for each seat. The command of
/// a seat is not known here, because its arguments can be private.
pub fn status(context: *const Context, dir_option: ?[]const u8, out: *Io.Writer) !void {
    const io = context.io;
    const dir = try context.directory(dir_option);
    var snapshot: store_ns.Snapshot = .{};
    var limits: policy.Limits = try policy.agree(.{}, .{}, Context.cpus(), false);
    if (Store.open(io, dir) catch |err| return context.fail("cannot use {s}: {t}", .{ dir, err })) |opened| {
        var store = opened;
        defer store.close();
        limits = policy.agree(try context.agreed(&store, dir), .{}, Context.cpus(), false) catch unreachable;
        const lock = try store.lockAdmission() orelse return context.fail("{s}", .{policy.Reason.admission.text()});
        defer lock.close(io);
        try store.look(&snapshot);
    }
    const seats = snapshot.seats();
    var jobs: u64 = 0;
    var reserved: u64 = 0;
    for (seats) |*seat| if (seat.record) |*record| if (record.state == .holding) {
        jobs += record.jobs;
        reserved +|= record.memory;
    };
    try out.print("directory\t{s}\n", .{dir});
    try out.print("jobs\t{d} of {d}\n", .{ jobs, limits.max_jobs });
    try out.print("reserved\t{f}\n", .{Size{ .bytes = reserved }});
    if (limits.keep_free > 0) {
        try out.print("keep free\t{f}\n", .{Size{ .bytes = limits.keep_free }});
    } else try out.writeAll("keep free\tno limit\n");
    if (context.probe.read(context.probe.context, context.gpa, io, &.{})) |memory| {
        try out.print("available\t{f} of {f}\n", .{ Size{ .bytes = memory.available }, Size{ .bytes = memory.total } });
    } else |err| try out.print("available\tunknown: {t}\n", .{err});

    const now = store_ns.wallSeconds(io);
    for (seats) |*seat| {
        const record = &(seat.record orelse {
            try out.print("seat {d}\tunreadable, holds up everybody\n", .{seat.index});
            continue;
        });
        try out.print("pid {d}\t{t}\t{d} job{s}\t{f}\tsince {f}, for {f}\n", .{
            record.pid,
            record.state,
            record.jobs,
            policy.plural(record.jobs),
            Size{ .bytes = record.memory },
            Date{ .seconds = record.since },
            Seconds{ .count = policy.age(record.since, now) },
        });
    }
}

const Date = struct {
    /// Since 1970.
    seconds: i64,

    /// UTC.
    pub fn format(self: Date, writer: *Io.Writer) Io.Writer.Error!void {
        // The end of the year 9999. A record can say anything.
        const bounded = std.math.clamp(self.seconds, 0, 253402300799);
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(bounded) };
        const year = epoch.getEpochDay().calculateYearDay();
        const month = year.calculateMonthDay();
        const time = epoch.getDaySeconds();
        try writer.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year.year,              month.month.numeric(),     @as(u32, month.day_index) + 1,
            time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
        });
    }
};

const testing = std.testing;

test "dates are written in UTC, whatever a record says" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("2026-12-28T10:00:05Z", try std.mem.print(&buffer, "{f}", .{Date{ .seconds = 1798452005 }}));
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", try std.mem.print(&buffer, "{f}", .{Date{ .seconds = std.math.minInt(i64) }}));
    try testing.expectEqualStrings("9999-12-31T23:59:59Z", try std.mem.print(&buffer, "{f}", .{Date{ .seconds = std.math.maxInt(i64) }}));
}
