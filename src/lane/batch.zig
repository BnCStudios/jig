//! Runs many lanes at once. Each is an ordinary `jig lane run` in a process of its
//! own, with its own receipt, and waits until its target has room.
//!
//! Nothing is retried, and no lane moves to another target.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
const config = @import("config.zig");
const contract = @import("contract.zig");
const place = @import("place.zig");
const process = @import("process.zig");
const receipt_ns = @import("receipt.zig");
const signals = @import("../wrap/signals.zig");
const target_ns = @import("target.zig");
const Target = target_ns.Target;

pub const manifest_name = "manifest.json";
pub const MAX_JOBS: usize = 256;
const POLL_MS = 50;

/// The contents of a batch file.
pub const Batch = struct {
    jobs: []const Job,

    /// Says what is wrong with the batch, or null.
    fn validate(self: *const Batch, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.jobs.len == 0 or self.jobs.len > MAX_JOBS) return try arena.print("a batch has 1 to {d} jobs", .{MAX_JOBS});
        for (self.jobs, 0..) |*job, index| {
            if (!config.isName(job.id) or std.ascii.eqlIgnoreCase(job.id, manifest_name)) return try arena.print("'{s}' cannot be the id of a job", .{job.id});
            // They become names of directories.
            for (self.jobs[0..index]) |*other| if (std.ascii.eqlIgnoreCase(other.id, job.id)) return try arena.print("two jobs are called {s}", .{job.id});
            if (job.problem()) |text| return try arena.print("job {s}: {s}", .{ job.id, text });
        }
        return null;
    }
};

/// What an option of `jig lane run` says for one lane. Null leaves it to the profile.
pub const Job = struct {
    /// Name of the lane.
    id: []const u8,
    command: []const []const u8,
    profile: ?[]const u8 = null,
    target: ?[]const u8 = null,
    /// Files to stage.
    files: []const []const u8 = &.{},
    timeout_s: ?u32 = null,
    idle_timeout_s: ?u32 = null,
    workspace_ref: ?[]const u8 = null,
    cache_ref: ?[]const u8 = null,

    fn problem(self: *const Job) ?[]const u8 {
        if (!config.isArgv(self.command)) return ".command names no program";
        for ([_]?u32{ self.timeout_s, self.idle_timeout_s }) |seconds| if (seconds != null and !config.isTimeout(seconds.?)) return "a timeout is out of range";
        for ([_]?[]const u8{ self.workspace_ref, self.cache_ref }) |ref| if (ref != null and !contract.isRef(ref.?)) return config.bad_ref;
        // They are arguments of `jig lane run`.
        for (self.files) |file| if (file.len == 0 or std.mem.startsWith(u8, file, "--")) return "a file to stage has no usable name";
        for ([_]?[]const u8{ self.workspace_ref, self.cache_ref }) |ref| if (ref != null and std.mem.startsWith(u8, ref.?, "--")) return config.bad_ref;
        return null;
    }
};

pub const Manifest = struct {
    version: u32 = 1,
    /// In the order of the batch.
    lanes: []const Lane,

    pub const Lane = struct {
        id: []const u8,
        run_id: ?[]const u8,
        target: ?[]const u8,
        /// `refused` also when the lane could not be made at all.
        outcome: receipt_ns.Outcome,
        exit_code: ?i32,
        /// Null when there is none. Relative to the manifest.
        receipt: ?[]const u8,
    };

    /// 0 when every lane passed, 125 when one was refused, and otherwise 1.
    pub fn exitCode(self: *const Manifest) u8 {
        var code: u8 = 0;
        for (self.lanes) |*lane| switch (lane.outcome) {
            .passed => {},
            .refused => return receipt_ns.EXIT_LANE,
            .failed, .cancelled, .timed_out, .lost => code = 1,
        };
        return code;
    }
};

const Task = struct {
    job: *const Job,
    argv: []const []const u8,
    /// Null when the lane will be refused, which needs no room.
    target: ?*const Target,
    workspace_ref: ?[]const u8,
    has_started: bool = false,
    child: ?std.process.Child.Id = null,
};

/// `owner` has the output directory as its root. `options` are for every lane.
pub fn run(owner: *const place.Place, batch: *const Batch, selector: *const target_ns.Selector, options: []const []const u8) !Manifest {
    const io = owner.io;
    const arena = owner.arena;
    if (try batch.validate(arena)) |problem| return owner.fail("{s}", .{problem});
    const targets = try selector.load(owner);
    const self = try std.process.executablePathAlloc(io, arena);
    const tasks = try arena.alloc(Task, batch.jobs.len);
    for (tasks, batch.jobs, 0..) |*task, *job, index| {
        const profile = owner.lanes.select(job.profile) catch return owner.fail("job {s}: there is no profile {s}", .{ job.id, job.profile orelse "" });
        if (job.target != null and (selector.driver.len > 0 or selector.ssh != null)) return owner.fail("job {s} names a target, and so do the options", .{job.id});
        const target: ?*const Target = switch (target_ns.choose(targets, job.target orelse selector.wanted(targets), profile.runs_on)) {
            .target => |target| target,
            .unknown => return owner.fail("job {s}: there is no target {s}", .{ job.id, job.target orelse selector.name orelse "" }),
            .unlabeled, .unmatched => null,
        };
        task.* = .{
            .job = job,
            .argv = try argvOf(arena, self, owner.root, job, selector, target, options),
            .target = target,
            .workspace_ref = (if (target) |found| found.workspace_ref else null) orelse job.workspace_ref orelse profile.workspace_ref,
        };
        for (tasks[0..index]) |*other| if (canCollide(other, task)) {
            return owner.fail("jobs {s} and {s} would use the workspace {s} at the same time", .{ other.job.id, job.id, task.workspace_ref.? });
        };
    }

    if (try place.checkoutOf(arena, io, owner.root)) |top| return owner.fail("{s} is inside of the git repository {s}", .{ owner.root, top });
    var dir = Io.Dir.cwd().createDirPathOpen(io, owner.root, .{
        .open_options = .{ .iterate = true },
        .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700),
    }) catch |err| return owner.fail("cannot use {s}: {t}", .{ owner.root, err });
    defer dir.close(io);
    var entries = dir.iterate();
    if (try entries.next(io) != null) return owner.fail("{s} is not empty", .{owner.root});

    try process.enterJob();
    signals.note();
    var pool: Pool = .{ .owner = owner, .tasks = tasks };
    try pool.run();

    const lanes = try arena.alloc(Manifest.Lane, tasks.len);
    for (lanes, tasks) |*lane, *task| lane.* = try resultOf(owner, dir, task);
    const manifest: Manifest = .{ .lanes = lanes };
    const text = try std.json.Stringify.valueAlloc(arena, manifest, .{ .whitespace = .indent_2 });
    try receipt_ns.replaceFile(io, try path.join(arena, &.{ owner.root, manifest_name }), try arena.print("{s}\n", .{text}));
    return manifest;
}

/// Whether both would write to one workspace at the same time.
fn canCollide(a: *const Task, b: *const Task) bool {
    if (a.workspace_ref == null or b.workspace_ref == null or a.target == null or b.target == null) return false;
    if (!std.mem.eql(u8, a.workspace_ref.?, b.workspace_ref.?)) return false;
    // One after the other, they can share it.
    return a.target != b.target or a.target.?.max_parallel > 1;
}

fn argvOf(arena: Allocator, self: []const u8, root: []const u8, job: *const Job, selector: *const target_ns.Selector, resolved_target: ?*const Target, options: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ self, "lane", "run", "--logs-only", "--root", root, "--name", job.id });
    try argv.appendSlice(arena, options);
    if (selector.driver.len > 0) {
        try argv.append(arena, "--driver");
        try argv.appendSlice(arena, selector.driver);
    }
    if (job.files.len > 0) {
        try argv.append(arena, "--stage");
        try argv.appendSlice(arena, job.files);
    }
    const target_name = if (selector.driver.len > 0 or selector.ssh != null)
        null
    else
        job.target orelse selector.name orelse if (resolved_target) |target| target.name else null;
    const named = [_]struct { []const u8, ?[]const u8 }{
        .{ "--ssh", selector.ssh },
        .{ "--targets", selector.file },
        .{ "--target", target_name },
        .{ "--profile", job.profile },
        .{ "--workspace-ref", job.workspace_ref },
        .{ "--cache-ref", job.cache_ref },
        .{ "--timeout", if (job.timeout_s) |seconds| try arena.print("{d}", .{seconds}) else null },
        .{ "--idle-timeout", if (job.idle_timeout_s) |seconds| try arena.print("{d}", .{seconds}) else null },
    };
    for (named) |option| if (option[1]) |value| try argv.appendSlice(arena, &.{ option[0], value });
    try argv.append(arena, "--");
    try argv.appendSlice(arena, job.command);
    return argv.items;
}

fn resultOf(owner: *const place.Place, dir: Io.Dir, task: *const Task) !Manifest.Lane {
    const arena = owner.arena;
    const file = try std.mem.concat(arena, u8, &.{ task.job.id, "/", receipt_ns.file_name });
    var lane: Manifest.Lane = .{
        .id = task.job.id,
        .run_id = null,
        .target = if (task.target) |target| target.name else null,
        .outcome = if (task.has_started or !signals.noted()) .refused else .cancelled,
        .exit_code = null,
        .receipt = null,
    };
    const source = dir.readFileAlloc(owner.io, file, arena, .limited(receipt_ns.MAX_BYTES)) catch |err| return if (err == error.FileNotFound) lane else err;
    const receipt: receipt_ns.Receipt = try .parse(arena, source);
    lane.run_id = receipt.run_id;
    lane.target = receipt.target orelse lane.target;
    // Without one, `jig` itself was killed.
    lane.outcome = receipt.outcome orelse .lost;
    lane.exit_code = receipt.exit_code;
    lane.receipt = file;
    return lane;
}

const Pool = struct {
    owner: *const place.Place,
    tasks: []Task,
    /// Guards everything below, and `has_started` and `child` of the tasks.
    mutex: Io.Mutex = .init,
    failure: ?anyerror = null,

    fn run(self: *Pool) !void {
        const io = self.owner.io;
        var watcher: Io.Group = .init;
        defer watcher.cancel(io);
        try watcher.concurrent(io, heed, .{self});
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (0..@min(target_ns.MAX_PARALLEL, self.tasks.len)) |_| try group.concurrent(io, work, .{self});
        try group.await(io);
        if (self.failure) |err| return err;
    }

    /// The next lane whose target has room.
    fn claim(self: *Pool) ?*Task {
        if (self.failure != null or signals.noted()) return null;
        for (self.tasks) |*task| {
            if (task.has_started) continue;
            if (task.target) |target| {
                var active: usize = 0;
                for (self.tasks) |*other| active += @intFromBool(other.child != null and other.target == target);
                if (active >= target.max_parallel) continue;
            }
            return task;
        }
        // Every target without room still has a worker that will claim again.
        return null;
    }

    fn work(self: *Pool) void {
        while (self.start()) |started| {
            const task, var child = started;
            const term = child.wait(self.owner.io);
            self.mutex.lockUncancelable(self.owner.io);
            defer self.mutex.unlock(self.owner.io);
            task.child = null;
            _ = term catch |err| self.fail(err);
        }
    }

    /// Lets no more lanes start. Only for a holder of the mutex.
    fn fail(self: *Pool, err: anyerror) void {
        if (self.failure == null) self.failure = err;
    }

    /// Null when there is nothing more to start, or something went wrong.
    fn start(self: *Pool) ?struct { *Task, std.process.Child } {
        const io = self.owner.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const task = self.claim() orelse return null;
        task.has_started = true;
        const child = std.process.spawn(io, .{ .argv = task.argv, .environ_map = self.owner.environ, .stdin = .ignore, .stdout = .ignore }) catch |err| {
            // Before another worker can claim a lane.
            self.fail(err);
            return null;
        };
        task.child = child.id;
        return .{ task, child };
    }

    /// Hands a signal on to the lanes, which then stop by themselves.
    fn heed(self: *Pool) Io.Cancelable!void {
        const io = self.owner.io;
        while (!signals.noted()) try io.sleep(.fromMilliseconds(POLL_MS), .awake);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (builtin.os.tag != .windows) for (self.tasks) |*task| if (task.child) |id| std.posix.kill(id, .TERM) catch {};
    }
};

const testing = std.testing;

test "jobs that cannot work are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const job: Job = .{ .id = "a", .command = &.{"x"} };
    try testing.expectEqual(null, try (Batch{ .jobs = &.{job} }).validate(arena));
    var bad: [7]Job = @splat(job);
    bad[0].id = "a/b";
    bad[1].id = manifest_name;
    bad[2].command = &.{};
    bad[3].timeout_s = 0;
    bad[4].idle_timeout_s = config.MAX_TIMEOUT_S + 1;
    bad[5].workspace_ref = "a b";
    bad[6].files = &.{"--force"};
    for (bad) |entry| try testing.expect(try (Batch{ .jobs = &.{entry} }).validate(arena) != null);
    var twin = job;
    twin.id = "A";
    try testing.expect(try (Batch{ .jobs = &.{ job, twin } }).validate(arena) != null);
    try testing.expect(try (Batch{ .jobs = &.{} }).validate(arena) != null);
}

test "a workspace is shared only by lanes that cannot overlap" {
    const job: Job = .{ .id = "a", .command = &.{"x"} };
    const one: Target = .{ .name = "one", .kind = .local };
    const two: Target = .{ .name = "two", .kind = .local, .max_parallel = 2 };
    const a: Task = .{ .job = &job, .argv = &.{}, .target = &one, .workspace_ref = "w" };
    var b = a;
    try testing.expect(!canCollide(&a, &b));
    b.target = &two;
    try testing.expect(canCollide(&a, &b));
    try testing.expect(canCollide(&b, &b));
    b.workspace_ref = "v";
    try testing.expect(!canCollide(&a, &b));
    b.workspace_ref = null;
    try testing.expect(!canCollide(&a, &b));
}

test "after a lane that could not be started, no other one is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try testing.environ.createMap(arena);
    var owner: place.Place = undefined;
    // No program is really started, as std does not reap one that it cannot find.
    var vtable = testing.io.vtable.*;
    vtable.processSpawn = Io.failingProcessSpawn;
    owner.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    owner.environ = &environ;
    const job: Job = .{ .id = "a", .command = &.{"x"} };
    for (0..20) |_| {
        var tasks: [32]Task = @splat(.{ .job = &job, .argv = &.{"x"}, .target = null, .workspace_ref = null });
        var pool: Pool = .{ .owner = &owner, .tasks = &tasks };
        try testing.expectError(error.OperationUnsupported, pool.run());
        var started: usize = 0;
        for (tasks) |task| started += @intFromBool(task.has_started);
        try testing.expectEqual(1, started);
    }
}
