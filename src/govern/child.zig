//! Runs the command of a governor, so that its seat is held for as long as the
//! command runs, and no longer.
//!
//! No command inherits the lock of a seat: a daemon that a build leaves running
//! would hold it forever. But a governor can be killed without notice, and its
//! command would go on without a seat. What happens then:
//!
//! POSIX: between the governor and the command is a guard, which is this program
//!        again, and holds the same lock. When the governor is gone, the guard sends
//!        the command SIGTERM, and SIGKILL after `GRACE_MS`. The seat is free once
//!        the command has ended. The guard sees that within `WATCH_MS`.
//! Windows: the command is in a job object that the system ends together with the
//!        governor. The seat can be free an instant before the last process is gone.
//!
//! Not covered: on POSIX, programs that the command itself started and that do not
//! end with it, and a guard that is killed too. On Windows the job has them all.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const signals = @import("../wrap/signals.zig");

/// What a shell reports for a command it cannot find, or not start.
pub const EXIT_NOT_FOUND: u8 = 127;
pub const EXIT_NOT_STARTED: u8 = 126;
/// The first argument of a guard. Not for people, but harmless in their hands.
pub const guard_option = "--guard";
/// How often a guard looks whether its governor is still there.
const WATCH_MS: i64 = 100;
/// Time for a command to end by itself after its governor was killed.
const GRACE_MS: i64 = 5000;

const is_windows = builtin.os.tag == .windows;

pub const Job = struct {
    arena: Allocator,
    io: Io,
    /// The environment of the command.
    environ: *const Environ.Map,
    command: []const []const u8,
    /// Of the seat. Null for a command that runs on the grant of another one.
    lock: ?Io.File,
    log: *Io.Writer,
};

/// Returns the exit code of the command, or ends this process by the signal that
/// ended the command.
pub fn run(job: *const Job) !u8 {
    std.debug.assert(job.command.len > 0);
    if (is_windows) return windows.run(job);
    const arena = job.arena;
    const head = [_][]const u8{
        "jig",
        "govern",
        guard_option,
        try arena.print("{d}", .{std.posix.system.getpid()}),
        if (job.lock) |lock| try arena.print("{d}", .{lock.handle}) else "none",
        "--",
    };
    // On Linux, this finds the running program even after a new one was installed.
    const self = if (builtin.os.tag == .linux) "/proc/self/exe" else try std.process.executablePathAlloc(job.io, arena);
    signals.catchAll();
    var spawned = try std.process.spawn(job.io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = self } },
        .argv = try std.mem.concat(arena, []const u8, &.{ &head, job.command }),
        .environ_map = job.environ,
        .inherit_files = if (job.lock) |*lock| lock[0..1] else &.{},
    });
    signals.follow(&spawned);
    return finish(term: {
        defer signals.unfollow();
        break :term try spawned.wait(job.io);
    });
}

fn start(io: Io, command: []const []const u8, environ: *const Environ.Map, start_suspended: bool, log: *Io.Writer) !union(enum) { child: std.process.Child, code: u8 } {
    return .{
        .child = std.process.spawn(io, .{
            .argv = command,
            .environ_map = environ,
            .start_suspended = start_suspended,
        }) catch |err| {
            // Its name only: arguments can be private.
            try log.print("jig govern: cannot start {s}: {t}\n", .{ std.fs.path.basename(command[0]), err });
            return .{ .code = if (err == error.FileNotFound) EXIT_NOT_FOUND else EXIT_NOT_STARTED };
        },
    };
}

fn finish(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |signal| signals.endBy(signal),
        .stopped, .unknown => EXIT_NOT_STARTED,
    };
}

/// The other side of `run`. `args` start after `guard_option`. Null when they are
/// not from there.
pub fn guard(io: Io, environ: *const Environ.Map, args: []const []const u8, log: *Io.Writer) !?u8 {
    if (is_windows or args.len < 4 or !std.mem.eql(u8, args[2], "--")) return null;
    const parent = std.fmt.parseInt(std.posix.pid_t, args[0], 10) catch return null;
    if (!std.mem.eql(u8, args[1], "none")) {
        const lock = std.fmt.parseInt(std.posix.fd_t, args[1], 10) catch return null;
        // From here on the seat is held until this process ends, and the command
        // does not get it.
        switch (std.posix.errno(std.posix.system.fcntl(lock, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC)))) {
            .SUCCESS => {},
            else => return null,
        }
    }
    signals.catchAll();
    var target: std.atomic.Value(std.posix.pid_t) = .init(0);
    // Before the command, which must not run unwatched.
    var watching = try io.concurrent(watch, .{ io, parent, &target });
    defer watching.cancel(io);
    var child = switch (try start(io, args[3..], environ, false, log)) {
        .child => |child| child,
        .code => |code| return code,
    };
    target.store(child.id.?, .release);
    signals.follow(&child);
    const term = term: {
        defer signals.unfollow();
        // Its number can be used again after it was waited for.
        defer target.store(0, .release);
        break :term try child.wait(io);
    };
    watching.cancel(io);
    return finish(term);
}

/// A process whose parent is gone gets another one.
fn watch(io: Io, parent: std.posix.pid_t, target: *std.atomic.Value(std.posix.pid_t)) void {
    // The command may not have been started yet.
    while (std.posix.getppid() == parent or target.load(.acquire) == 0) {
        io.sleep(.fromMilliseconds(WATCH_MS), .awake) catch return;
    }
    for ([_]std.posix.SIG{ .TERM, .KILL }) |signal| {
        const pid = target.load(.acquire);
        if (pid == 0) return;
        std.posix.kill(pid, signal) catch return;
        io.sleep(.fromMilliseconds(GRACE_MS), .awake) catch return;
    }
}

const windows = struct {
    const w = std.os.windows;

    const KILL_ON_JOB_CLOSE: u32 = 0x2000;
    /// `JobObjectExtendedLimitInformation`.
    const EXTENDED_LIMITS: c_int = 9;

    /// `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`.
    const Limits = extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: u32 = 0,
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        active_processes: u32 = 0,
        affinity: usize = 0,
        priority: u32 = 0,
        scheduling: u32 = 0,
        io_counters: [6]u64 = @splat(0),
        process_memory: usize = 0,
        job_memory: usize = 0,
        peak_process_memory: usize = 0,
        peak_job_memory: usize = 0,
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?w.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: w.HANDLE, class: c_int, info: *const Limits, len: u32) callconv(.winapi) w.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: w.HANDLE, process: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn ResumeThread(thread: w.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleCtrlHandler(handler: *const fn (event: u32) callconv(.winapi) w.BOOL, add: w.BOOL) callconv(.winapi) w.BOOL;

    /// Ctrl-C and Ctrl-Break go to every program of the console, so the command has
    /// got them. The governor stays to see how it ends.
    fn onControl(event: u32) callconv(.winapi) w.BOOL {
        return .fromBool(event <= 1);
    }

    fn setLimits(job: w.HANDLE, limits: *const Limits) error{NoJobObject}!void {
        if (!SetInformationJobObject(job, EXTENDED_LIMITS, limits, @sizeOf(Limits)).toBool()) return error.NoJobObject;
    }

    fn run(job: *const Job) !u8 {
        const io = job.io;
        const object = CreateJobObjectW(null, null) orelse return error.NoJobObject;
        defer w.CloseHandle(object);
        try setLimits(object, &.{ .flags = KILL_ON_JOB_CLOSE });
        // Without a console, no key can end it either.
        _ = SetConsoleCtrlHandler(onControl, .TRUE);
        // It does nothing before it is in the job.
        var child = switch (try start(io, job.command, job.environ, true, job.log)) {
            .child => |child| child,
            .code => |code| return code,
        };
        errdefer child.kill(io);
        if (!AssignProcessToJobObject(object, child.id.?).toBool()) return error.NoJobObject;
        if (ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.NotResumed;
        const term = try child.wait(io);
        // What the command left running on purpose is not ended.
        try setLimits(object, &.{});
        return finish(term);
    }
};
