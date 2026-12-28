//! Decides who may start. Nothing in here reads a clock, a file or the memory of
//! the host: all of that is passed in.
//!
//! Order: whoever took the lower ticket goes first, and nobody overtakes, also not
//! a small request that would fit. So a large one waits at most for those before
//! it. The price is that jobs can stay idle while the first in line needs more.
//!
//! Memory: a build that was just admitted has not allocated yet, so the memory that
//! is available now says too much. Every build therefore names what it will need,
//! and the part of it that it does not use yet is taken off:
//!
//!     available - sum(reserved - used, of each build) - request >= keep_free
//!
//! Where the use of a build is not known, it counts as zero. That can only make
//! others wait longer. A build that uses more than it reserved is seen through
//! what is available.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Most commands that wait or run at the same time.
pub const MAX_SEATS: usize = 128;
/// Largest record of a seat.
pub const MAX_RECORD_BYTES: usize = 1024;
/// Most bytes that `Record.parse` takes from its allocator.
pub const MAX_PARSE_BYTES: usize = 8 * 1024;
/// Kept free for builds that name their memory where no limit is configured.
pub const DEFAULT_KEEP_FREE: u64 = gib;
/// A waiting command that was not seen for this long does not hold up the ones
/// behind it. It was stopped, for example with Ctrl-Z.
pub const STALE_WAITER_MS: i64 = 10_000;
/// Longest time to wait that can be asked for.
pub const MAX_WAIT_MS: u64 = 7 * 24 * std.time.ms_per_hour;
/// Most seats that one line of text names.
const MAX_NAMED: usize = 8;

const record_version: u32 = 1;
const gib: u64 = 1024 * 1024 * 1024;

pub const Limits = struct {
    max_jobs: u32,
    /// Bytes. 0 leaves memory alone.
    keep_free: u64 = 0,
};

pub const Request = struct {
    jobs: u32,
    /// Bytes that the command is going to need, or 0.
    memory: u64 = 0,
};

pub const Memory = struct {
    available: u64,
    total: u64,
};

pub const State = enum { waiting, holding };

/// What the owner of a seat says about itself.
pub const Record = struct {
    version: u32 = record_version,
    state: State,
    ticket: u64,
    /// Tells this owner of the seat from the ones before and after it.
    token: u64,
    pid: u32,
    /// When that process started, in a unit of the system, or 0. Tells it from
    /// another one with the same number.
    pid_started: u64,
    jobs: u32,
    memory: u64,
    max_jobs: u32,
    keep_free: u64,
    /// Seconds since 1970, for people.
    since: i64,
    /// When a waiting owner was last there, on the clock of the host.
    seen_ms: i64,

    pub fn parse(arena: Allocator, text: []const u8) error{Malformed}!Record {
        if (text.len > MAX_RECORD_BYTES) return error.Malformed;
        const record = std.json.parseFromSliceLeaky(Record, arena, text, .{}) catch return error.Malformed;
        if (record.version != record_version or record.jobs == 0 or record.max_jobs == 0) return error.Malformed;
        return record;
    }
};

/// A seat whose lock is held.
pub const Seat = struct {
    index: usize,
    /// Null when it cannot be read. Such an owner could hold everything.
    record: ?Record,
    /// Bytes that its processes use, as far as that is known.
    used: u64 = 0,
};

/// Why a command does not start yet.
pub const Reason = enum {
    /// Someone else holds the admission lock.
    admission,
    no_seat,
    unreadable,
    behind,
    jobs,
    memory,

    pub fn text(reason: Reason) []const u8 {
        return switch (reason) {
            .admission => "another jig govern does not let go of the admission lock",
            .no_seat => "all seats are taken",
            .unreadable => "a seat is held, and what it holds cannot be read",
            .behind => "others are first",
            .jobs => "not enough free jobs",
            .memory => "not enough free memory",
        };
    }
};

pub const Decision = union(enum) {
    admit,
    /// It depends on the memory, and none was passed in.
    needs_memory,
    wait: Reason,
};

pub const Question = struct {
    request: Request,
    limits: Limits,
    ticket: u64,
    /// The own seat, which is one of `seats`.
    index: usize,
    seats: []const Seat,
    now_ms: i64,
    memory: ?Memory = null,
};

/// The strictest limits of all that run count, so nobody finds itself among more
/// jobs than it agreed to. Those who only wait have no say.
pub fn decide(question: *const Question) Decision {
    const request = question.request;
    var limits = question.limits;
    var jobs: u64 = 0;
    var unused: u64 = 0;
    var is_first = true;
    for (question.seats) |*seat| {
        if (seat.index == question.index) continue;
        const record = &(seat.record orelse return .{ .wait = .unreadable });
        switch (record.state) {
            .holding => {
                jobs += record.jobs;
                unused +|= record.memory -| seat.used;
                limits.max_jobs = @min(limits.max_jobs, record.max_jobs);
                limits.keep_free = @max(limits.keep_free, record.keep_free);
            },
            .waiting => {
                const is_before = record.ticket < question.ticket or (record.ticket == question.ticket and seat.index < question.index);
                if (is_before and question.now_ms -| record.seen_ms <= STALE_WAITER_MS) is_first = false;
            },
        }
    }
    if (!is_first) return .{ .wait = .behind };
    if (jobs + request.jobs > limits.max_jobs) return .{ .wait = .jobs };
    if (request.memory > 0 or limits.keep_free > 0) {
        const memory = question.memory orelse return .needs_memory;
        const needed = unused +| request.memory +| limits.keep_free;
        if (memory.available < needed) return .{ .wait = .memory };
    }
    return .admit;
}

/// The ticket of the next one in line. It starts again when nobody is there.
pub fn nextTicket(seats: []const Seat) u64 {
    var last: u64 = 0;
    for (seats) |*seat| if (seat.record) |*record| {
        last = @max(last, record.ticket);
    };
    return last +| 1;
}

/// A request that would wait forever, on a host with nothing else on it.
pub fn check(request: Request, limits: Limits, total: ?u64) error{ TooManyJobs, TooMuchMemory }!void {
    std.debug.assert(request.jobs > 0);
    if (request.jobs > limits.max_jobs) return error.TooManyJobs;
    if (total) |bytes| if (request.memory +| limits.keep_free > bytes) return error.TooMuchMemory;
}

/// What the file and the options say. Null is nothing.
pub const Wanted = struct {
    max_jobs: ?u32 = null,
    keep_free: ?u64 = null,
};

/// The file is what everybody agreed on, so options only make it stricter.
pub fn agree(file: Wanted, options: Wanted, cpus: u32, names_memory: bool) error{ LooserJobs, LooserMemory }!Limits {
    if (file.max_jobs) |agreed| if (options.max_jobs) |own| if (own > agreed) return error.LooserJobs;
    if (file.keep_free) |agreed| if (options.keep_free) |own| if (own < agreed) return error.LooserMemory;
    return .{
        .max_jobs = options.max_jobs orelse file.max_jobs orelse @max(1, cpus),
        .keep_free = options.keep_free orelse file.keep_free orelse if (names_memory) DEFAULT_KEEP_FREE else 0,
    };
}

/// Adds up how long it took so far. A step back of the clock counts as no time, and
/// not as time that is given back.
pub const Waited = struct {
    last_ms: i64,
    elapsed_ms: u64 = 0,

    pub fn observe(self: *Waited, now_ms: i64) void {
        self.elapsed_ms +|= @intCast(@max(0, now_ms -| self.last_ms));
        self.last_ms = now_ms;
    }

    pub fn left(self: *const Waited, limit_ms: u64) u64 {
        return limit_ms -| self.elapsed_ms;
    }
};

/// What a command passes on in its environment, to show that it has a grant.
pub const Marker = struct {
    index: usize,
    token: u64,

    pub fn parse(text: []const u8) ?Marker {
        const index, const token = std.mem.cutScalar(u8, text, '-') orelse return null;
        const marker: Marker = .{
            .index = std.fmt.parseInt(u8, index, 10) catch return null,
            .token = std.fmt.parseInt(u64, token, 16) catch return null,
        };
        return if (marker.index < MAX_SEATS) marker else null;
    }

    pub fn format(self: Marker, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{d}-{x}", .{ self.index, self.token });
    }

    /// Anyone can set a variable, and a program that was left running keeps it. So
    /// it counts only while the owner with that token still holds its seat.
    pub fn find(self: Marker, seats: []const Seat) ?*const Record {
        for (seats) |*seat| if (seat.index == self.index) {
            const record = &(seat.record orelse return null);
            return if (record.state == .holding and record.token == self.token) record else null;
        };
        return null;
    }
};

/// What to say about a `zig build` that will not keep to its grant. Null when there
/// is nothing to say, or it is another command.
pub const Advice = union(enum) {
    no_jobs,
    too_many: u32,

    pub fn of(command: []const []const u8, jobs: u32, cpus: u32) ?Advice {
        // It can be behind another command, such as `jig lane run --`.
        const build = for (command, 0..) |arg, index| {
            const name = std.fs.path.basename(arg);
            if (!std.mem.eql(u8, name, "zig") and !std.ascii.eqlIgnoreCase(name, "zig.exe")) continue;
            if (index + 1 < command.len and std.mem.eql(u8, command[index + 1], "build")) break index + 2;
        } else return null;
        for (command[build..]) |arg| {
            if (std.mem.eql(u8, arg, "--")) break;
            const digits = std.mem.cutPrefix(u8, arg, "-j") orelse continue;
            const count = std.fmt.parseInt(u32, digits, 10) catch continue;
            return if (count > jobs) .{ .too_many = count } else null;
        }
        return if (jobs < cpus) .no_jobs else null;
    }
};

/// Reads an amount of memory such as `6G` or `512M`. Null when it is none.
pub fn parseSize(text: []const u8) ?u64 {
    if (text.len < 2) return null;
    const unit: u64 = switch (text[text.len - 1]) {
        'M' => 1024 * 1024,
        'G' => 1024 * 1024 * 1024,
        else => return null,
    };
    const count = parseDigits(text[0 .. text.len - 1]) orelse return null;
    return if (count == 0) null else count * unit;
}

/// Reads a time such as `90s`, `10m` or `2h`, in milliseconds. Null when it is none,
/// or longer than `MAX_WAIT_MS`.
pub fn parseDuration(text: []const u8) ?u64 {
    if (text.len < 2) return null;
    const unit: u64 = switch (text[text.len - 1]) {
        's' => std.time.ms_per_s,
        'm' => std.time.ms_per_min,
        'h' => std.time.ms_per_hour,
        else => return null,
    };
    const total = (parseDigits(text[0 .. text.len - 1]) orelse return null) * unit;
    return if (total > MAX_WAIT_MS) null else total;
}

pub fn parseJobs(text: []const u8) ?u32 {
    const count = parseDigits(text) orelse return null;
    return if (count == 0) null else @intCast(count);
}

/// Without the signs and separators that `parseInt` takes. Fits in 32 bits.
fn parseDigits(text: []const u8) ?u64 {
    for (text) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseInt(u32, text, 10) catch null;
}

pub fn writeSize(writer: *Io.Writer, bytes: u64) Io.Writer.Error!void {
    if (bytes < gib) return writer.print("{d}M", .{bytes / (1024 * 1024)});
    // Rounded down, because more than there is would be misleading.
    try writer.print("{d}.{d}G", .{ bytes / gib, bytes % gib * 10 / gib });
}

pub fn writeDuration(writer: *Io.Writer, seconds: u64) Io.Writer.Error!void {
    if (seconds < 60) return writer.print("{d}s", .{seconds});
    if (seconds < 3600) return writer.print("{d}m{d:0>2}s", .{ seconds / 60, seconds % 60 });
    try writer.print("{d}h{d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 });
}

/// Who holds what, in one line without an end.
pub fn writeHolders(writer: *Io.Writer, seats: []const Seat, now: i64) Io.Writer.Error!void {
    var named: usize = 0;
    var left_out: usize = 0;
    var waiting: usize = 0;
    for (seats) |*seat| {
        if (seat.record) |*record| if (record.state == .waiting) {
            waiting += 1;
            continue;
        };
        if (named == MAX_NAMED) {
            left_out += 1;
            continue;
        }
        if (named > 0) try writer.writeAll("; ");
        named += 1;
        const record = &(seat.record orelse {
            try writer.print("seat {d} is held by an unknown process", .{seat.index});
            continue;
        });
        try writer.print("pid {d} holds {d} job{s}", .{ record.pid, record.jobs, plural(record.jobs) });
        if (record.memory > 0) {
            try writer.writeAll(" and ");
            try writeSize(writer, record.memory);
        }
        try writer.writeAll(" for ");
        try writeDuration(writer, age(record.since, now));
    }
    if (named == 0) try writer.writeAll("nobody holds anything");
    if (left_out > 0) try writer.print("; and {d} more", .{left_out});
    if (waiting > 0) try writer.print("; {d} waiting", .{waiting});
}

pub fn plural(count: u64) []const u8 {
    return if (count == 1) "" else "s";
}

pub fn age(since: i64, now: i64) u64 {
    return @intCast(@max(0, now -| since));
}

const testing = std.testing;

fn testRecord(state: State, ticket: u64, jobs: u32, memory: u64) Record {
    return .{
        .state = state,
        .ticket = ticket,
        .token = ticket + 100,
        .pid = 7,
        .pid_started = 0,
        .jobs = jobs,
        .memory = memory,
        .max_jobs = 4,
        .keep_free = 0,
        .since = 0,
        .seen_ms = 1000,
    };
}

/// Seat 9, with ticket 9, four jobs in all, and 1 GiB to keep free.
fn ask(request: Request, seats: []const Seat, available: ?u64) Decision {
    return decide(&.{
        .request = request,
        .limits = .{ .max_jobs = 4, .keep_free = if (available == null) 0 else gib },
        .ticket = 9,
        .index = 9,
        .seats = seats,
        .now_ms = 1000,
        .memory = if (available) |bytes| .{ .available = bytes, .total = 64 * gib } else null,
    });
}

test "jobs are granted up to the ceiling and not above" {
    const seats = [_]Seat{
        .{ .index = 0, .record = testRecord(.holding, 1, 1, 0) },
        .{ .index = 1, .record = testRecord(.holding, 2, 1, 0) },
        // The own one does not count.
        .{ .index = 9, .record = testRecord(.waiting, 9, 4, 0) },
    };
    try testing.expectEqual(.admit, ask(.{ .jobs = 2 }, &seats, null));
    try testing.expectEqual(Decision{ .wait = .jobs }, ask(.{ .jobs = 3 }, &seats, null));
    try testing.expectEqual(.admit, ask(.{ .jobs = 4 }, seats[2..], null));
    var huge = seats;
    for (huge[0..2]) |*seat| seat.record.?.jobs = std.math.maxInt(u32);
    try testing.expectEqual(Decision{ .wait = .jobs }, ask(.{ .jobs = 1 }, &huge, null));
}

test "the strictest limits of those that run count" {
    var seats = [_]Seat{.{ .index = 0, .record = testRecord(.holding, 1, 1, 0) }};
    seats[0].record.?.max_jobs = 2;
    try testing.expectEqual(.admit, ask(.{ .jobs = 1 }, &seats, null));
    try testing.expectEqual(Decision{ .wait = .jobs }, ask(.{ .jobs = 2 }, &seats, null));
    // Its floor counts for a command that has none of its own.
    seats[0].record.?.keep_free = 3 * gib;
    try testing.expectEqual(.needs_memory, ask(.{ .jobs = 1 }, &seats, null));
    try testing.expectEqual(Decision{ .wait = .memory }, ask(.{ .jobs = 1 }, &seats, 3 * gib - 1));
    try testing.expectEqual(.admit, ask(.{ .jobs = 1 }, &seats, 3 * gib));
    // One that waits has no say.
    seats[0].record = testRecord(.waiting, 10, 1, 0);
    seats[0].record.?.max_jobs = 1;
    try testing.expectEqual(.admit, ask(.{ .jobs = 2 }, &seats, null));
}

test "the floor stays free, to the byte" {
    try testing.expectEqual(.admit, ask(.{ .jobs = 1, .memory = 2 * gib }, &.{}, 3 * gib));
    try testing.expectEqual(Decision{ .wait = .memory }, ask(.{ .jobs = 1, .memory = 2 * gib }, &.{}, 3 * gib - 1));
    try testing.expectEqual(Decision{ .wait = .memory }, ask(.{ .jobs = 1 }, &.{}, gib - 1));
    try testing.expectEqual(Decision{ .wait = .memory }, ask(.{ .jobs = 1, .memory = std.math.maxInt(u64) }, &.{}, 60 * gib));
    try testing.expectEqual(.needs_memory, decide(&.{
        .request = .{ .jobs = 1, .memory = 1 },
        .limits = .{ .max_jobs = 1 },
        .ticket = 1,
        .index = 0,
        .seats = &.{},
        .now_ms = 0,
    }));
}

test "what a build reserved and does not use yet is not available" {
    var seats = [_]Seat{
        .{ .index = 0, .record = testRecord(.holding, 1, 1, 4 * gib) },
        .{ .index = 1, .record = testRecord(.holding, 2, 1, 2 * gib) },
    };
    const request: Request = .{ .jobs = 1, .memory = 2 * gib };
    try testing.expectEqual(Decision{ .wait = .memory }, ask(request, &seats, 9 * gib - 1));
    try testing.expectEqual(.admit, ask(request, &seats, 9 * gib));
    // What it uses has left the available memory already.
    seats[0].used = 3 * gib;
    try testing.expectEqual(.admit, ask(request, &seats, 6 * gib));
    try testing.expectEqual(Decision{ .wait = .memory }, ask(request, &seats, 6 * gib - 1));
    // Using more than it reserved is no credit for the others.
    seats[0].used = 40 * gib;
    try testing.expectEqual(.admit, ask(request, &seats, 5 * gib));
    try testing.expectEqual(Decision{ .wait = .memory }, ask(request, &seats, 5 * gib - 1));
}

test "nobody overtakes, and a stopped one holds up nobody" {
    var seats = [_]Seat{.{ .index = 3, .record = testRecord(.waiting, 8, 4, 0) }};
    try testing.expectEqual(Decision{ .wait = .behind }, ask(.{ .jobs = 1 }, &seats, null));
    seats[0].record.?.ticket = 10;
    try testing.expectEqual(.admit, ask(.{ .jobs = 1 }, &seats, null));
    // The same ticket: the lower seat goes first.
    seats[0].record.?.ticket = 9;
    try testing.expectEqual(Decision{ .wait = .behind }, ask(.{ .jobs = 1 }, &seats, null));
    seats[0].index = 10;
    try testing.expectEqual(.admit, ask(.{ .jobs = 1 }, &seats, null));

    seats[0] = .{ .index = 3, .record = testRecord(.waiting, 8, 4, 0) };
    seats[0].record.?.seen_ms = 1000 - STALE_WAITER_MS;
    try testing.expectEqual(Decision{ .wait = .behind }, ask(.{ .jobs = 1 }, &seats, null));
    seats[0].record.?.seen_ms -= 1;
    try testing.expectEqual(.admit, ask(.{ .jobs = 1 }, &seats, null));
    // From a clock that went back since.
    seats[0].record.?.seen_ms = std.math.maxInt(i64);
    try testing.expectEqual(Decision{ .wait = .behind }, ask(.{ .jobs = 1 }, &seats, null));
}

test "tickets go up, also behind an owner that cannot be read" {
    try testing.expectEqual(1, nextTicket(&.{}));
    var seats = [_]Seat{
        .{ .index = 0, .record = testRecord(.waiting, 8, 4, 0) },
        .{ .index = 1, .record = testRecord(.holding, 3, 4, 0) },
        .{ .index = 2, .record = null },
    };
    try testing.expectEqual(9, nextTicket(&seats));
    seats[0].record.?.ticket = std.math.maxInt(u64);
    try testing.expectEqual(std.math.maxInt(u64), nextTicket(&seats));
}

test "a request that can never be granted is an error" {
    const limits: Limits = .{ .max_jobs = 4, .keep_free = gib };
    try check(.{ .jobs = 4, .memory = 3 * gib }, limits, 4 * gib);
    try testing.expectError(error.TooManyJobs, check(.{ .jobs = 5 }, limits, null));
    try testing.expectError(error.TooMuchMemory, check(.{ .jobs = 1, .memory = 3 * gib + 1 }, limits, 4 * gib));
    try testing.expectError(error.TooMuchMemory, check(.{ .jobs = 1, .memory = std.math.maxInt(u64) }, limits, 4 * gib));
}

test "options make the agreed limits stricter, never looser" {
    try testing.expectEqual(Limits{ .max_jobs = 12 }, try agree(.{}, .{}, 12, false));
    try testing.expectEqual(Limits{ .max_jobs = 1, .keep_free = DEFAULT_KEEP_FREE }, try agree(.{}, .{}, 0, true));
    const file: Wanted = .{ .max_jobs = 4, .keep_free = 2 * gib };
    try testing.expectEqual(Limits{ .max_jobs = 4, .keep_free = 2 * gib }, try agree(file, .{}, 12, true));
    try testing.expectEqual(Limits{ .max_jobs = 3, .keep_free = 3 * gib }, try agree(file, .{ .max_jobs = 3, .keep_free = 3 * gib }, 12, true));
    try testing.expectError(error.LooserJobs, agree(file, .{ .max_jobs = 5 }, 12, false));
    try testing.expectError(error.LooserMemory, agree(file, .{ .keep_free = gib }, 12, false));
    // With nothing agreed, there is nothing to keep to.
    try testing.expectEqual(20, (try agree(.{}, .{ .max_jobs = 20 }, 12, false)).max_jobs);
}

test "waiting ends, also when the clock goes back" {
    var waited: Waited = .{ .last_ms = 1000 };
    waited.observe(1400);
    try testing.expectEqual(600, waited.left(1000));
    waited.observe(-5000);
    try testing.expectEqual(600, waited.left(1000));
    waited.observe(-4500);
    try testing.expectEqual(100, waited.left(1000));
    waited.observe(-4400);
    try testing.expectEqual(0, waited.left(1000));
    waited.observe(std.math.maxInt(i64));
    try testing.expectEqual(0, waited.left(1000));
}

test "a malformed record holds everything up" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = testRecord(.holding, 1, 2, 3);
    const text = try std.json.Stringify.valueAlloc(arena, good, .{});
    try testing.expectEqual(good, try Record.parse(arena, text));
    for (0..text.len) |len| try testing.expectError(error.Malformed, Record.parse(arena, text[0..len]));
    for ([_][2][]const u8{
        .{ "\"version\":1", "\"version\":2" },
        .{ "\"jobs\":2", "\"jobs\":0" },
        .{ "\"jobs\":2", "\"jobs\":-1" },
        .{ "\"max_jobs\":4", "\"max_jobs\":0" },
        .{ "\"holding\"", "\"done\"" },
        .{ "\"ticket\"", "\"tickets\"" },
    }) |change| {
        const broken = try std.mem.replaceOwned(u8, arena, text, change[0], change[1]);
        try testing.expect(!std.mem.eql(u8, text, broken));
        try testing.expectError(error.Malformed, Record.parse(arena, broken));
    }
    const long = try std.mem.concat(arena, u8, &.{ text, &@as([MAX_RECORD_BYTES]u8, @splat(' ')) });
    try testing.expectError(error.Malformed, Record.parse(arena, long));

    try testing.expectEqual(Decision{ .wait = .unreadable }, ask(.{ .jobs = 1 }, &.{.{ .index = 0, .record = null }}, null));
}

test "the largest record can be read back" {
    const max = std.math.maxInt(u64);
    const record: Record = .{
        .state = .waiting,
        .ticket = max,
        .token = max,
        .pid = std.math.maxInt(u32),
        .pid_started = max,
        .jobs = std.math.maxInt(u32),
        .memory = max,
        .max_jobs = std.math.maxInt(u32),
        .keep_free = max,
        .since = std.math.minInt(i64),
        .seen_ms = std.math.minInt(i64),
    };
    var buffer: [MAX_RECORD_BYTES]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(record, .{}, &writer);
    var memory: [MAX_PARSE_BYTES]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    try testing.expectEqual(record, try Record.parse(fixed.allocator(), writer.buffered()));
}

test "a marker counts only for the one who holds that seat now" {
    var buffer: [64]u8 = undefined;
    const text = try std.mem.print(&buffer, "{f}", .{Marker{ .index = 5, .token = 0xabc }});
    const marker = Marker.parse(text).?;
    try testing.expectEqual(Marker{ .index = 5, .token = 0xabc }, marker);
    for ([_][]const u8{ "", "5", "5-", "-5", "5-xyz", "128-1", "999-1" }) |bad| try testing.expectEqual(null, Marker.parse(bad));

    var seats = [_]Seat{
        .{ .index = 4, .record = testRecord(.holding, 1, 1, 0) },
        .{ .index = 5, .record = testRecord(.holding, 2, 3, 0) },
    };
    try testing.expectEqual(null, marker.find(&seats));
    seats[1].record.?.token = 0xabc;
    try testing.expectEqual(3, marker.find(&seats).?.jobs);
    try testing.expectEqual(null, marker.find(seats[0..1]));
    seats[1].record.?.state = .waiting;
    try testing.expectEqual(null, marker.find(&seats));
    seats[1].record = null;
    try testing.expectEqual(null, marker.find(&seats));
}

test "a zig build without its number of jobs is noticed" {
    try testing.expectEqual(.no_jobs, Advice.of(&.{ "zig", "build", "test" }, 2, 8).?);
    try testing.expectEqual(null, Advice.of(&.{ "zig", "build" }, 8, 8));
    try testing.expectEqual(null, Advice.of(&.{ "/opt/zig", "build", "-j2" }, 2, 8));
    try testing.expectEqual(Advice{ .too_many = 3 }, Advice.of(&.{ "zig", "build", "-j3" }, 2, 8).?);
    // The rest belongs to the program that is run.
    try testing.expectEqual(.no_jobs, Advice.of(&.{ "zig", "build", "run", "--", "-j2" }, 2, 8).?);
    try testing.expectEqual(null, Advice.of(&.{ "jig", "lane", "run", "--", "zig", "build", "-j2" }, 2, 8));
    try testing.expectEqual(.no_jobs, Advice.of(&.{ "jig", "lane", "run", "--", "zig", "build" }, 2, 8).?);
    for ([_][]const []const u8{ &.{"zig"}, &.{ "zig", "test", "build" }, &.{ "make", "build" } }) |other| {
        try testing.expectEqual(null, Advice.of(other, 1, 8));
    }
}

test "amounts are read exactly, or not at all" {
    try testing.expectEqual(512 * 1024 * 1024, parseSize("512M"));
    try testing.expectEqual(@as(u64, std.math.maxInt(u32)) * gib, parseSize("4294967295G"));
    for ([_][]const u8{ "", "G", "6", "0G", "+6G", "-6G", "6g", "6 G", "1_0G", "1.5G", "4294967296G" }) |text| try testing.expectEqual(null, parseSize(text));
    try testing.expectEqual(0, parseDuration("0s"));
    try testing.expectEqual(90_000, parseDuration("90s"));
    try testing.expectEqual(600_000, parseDuration("10m"));
    try testing.expectEqual(MAX_WAIT_MS, parseDuration("168h"));
    for ([_][]const u8{ "", "s", "10", "169h", "4294967295h", "-1s", "1.5h", "forever" }) |text| try testing.expectEqual(null, parseDuration(text));
    try testing.expectEqual(2, parseJobs("2"));
    for ([_][]const u8{ "", "0", "+1", "-1", "1_0", "4294967296" }) |text| try testing.expectEqual(null, parseJobs(text));
}

test "holders are named in one line" {
    var buffer: [2048]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try writeHolders(&writer, &.{
        .{ .index = 0, .record = testRecord(.holding, 1, 1, 0) },
        .{ .index = 1, .record = testRecord(.waiting, 2, 1, 0) },
        .{ .index = 2, .record = testRecord(.holding, 3, 2, gib * 5 / 2) },
        .{ .index = 3, .record = null },
    }, 65);
    try testing.expectEqualStrings("pid 7 holds 1 job for 1m05s; pid 7 holds 2 jobs and 2.5G for 1m05s; seat 3 is held by an unknown process; 1 waiting", writer.buffered());

    writer = .fixed(&buffer);
    var many: [MAX_SEATS]Seat = undefined;
    for (&many, 0..) |*seat, index| seat.* = .{ .index = index, .record = testRecord(.holding, 1, 1, 0) };
    // The clock went back.
    try writeHolders(&writer, &many, -5);
    try testing.expect(std.mem.endsWith(u8, writer.buffered(), "for 0s; and 120 more"));
}
