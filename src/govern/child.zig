//! Runs the command of a governor, so that its seat is held for as long as the
//! command runs, and no longer.
//!
//! No command inherits the lock of a seat: a daemon that a build leaves running
//! would hold it forever. But a governor can be killed without notice, and its
//! command would go on without a seat. What happens then:
//!
//! POSIX: between the governor and the command is a guard, which is this program
//!        again, and holds the same lock. The command leads a process group, in which
//!        are the programs that it starts, such as the compilers of a `zig build`.
//!        When the governor is gone, the guard sends the group SIGTERM, and SIGKILL
//!        after `GRACE_MS`. The seat is free once the group is empty. The guard sees
//!        that the governor is gone within `WATCH_MS`.
//! Windows: the command is in a job object that the system ends together with the
//!        governor. The seat can be free an instant before the last process is gone.
//!
//! The same happens to what is left of the group when the command was ended by a
//! signal. What a command that ended by itself has left running is not touched.
//!
//! The guard has a process group of its own too, so that a signal to the whole group of
//! the governor, as a timeout sends it, does not end the guard with it. The keys of a
//! terminal go to the group of the governor alone, so they are passed on, see
//! `signals.Place`. A command that reads from the terminal gets it for that time, see
//! `Terminal`.
//!
//! Inside of another governor, a command stays in the group that is there already, so
//! that the outer guard reaches it.
//!
//! Not covered: on POSIX, programs that leave the group, and a guard that is killed
//! too. On Windows the job has them all.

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
/// How often a guard looks whether the group is empty by now.
const EMPTY_MS: i64 = 20;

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
    const is_apart = job.lock != null;
    signals.catchFrom(if (is_apart) .front else .beside);
    var spawned = try std.process.spawn(job.io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = self } },
        .argv = try std.mem.concat(arena, []const u8, &.{ &head, job.command }),
        .environ_map = job.environ,
        .inherit_files = if (job.lock) |*lock| lock[0..1] else &.{},
        .pgid = if (is_apart) 0 else null,
    });
    signals.follow(&spawned);
    return finish(term: {
        defer signals.unfollow();
        break :term try spawned.wait(job.io);
    });
}

fn start(io: Io, command: []const []const u8, environ: *const Environ.Map, is_apart: bool, log: *Io.Writer) !union(enum) { child: std.process.Child, code: u8 } {
    return .{
        .child = std.process.spawn(io, .{
            .argv = command,
            .environ_map = environ,
            // On Windows, it does nothing before it is in the job.
            .start_suspended = is_windows,
            .pgid = if (is_windows) null else if (is_apart) 0 else null,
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
    const is_apart = !std.mem.eql(u8, args[1], "none");
    if (is_apart) {
        const lock = std.fmt.parseInt(std.posix.fd_t, args[1], 10) catch return null;
        // From here on the seat is held until this process ends, and the command
        // does not get it.
        switch (std.posix.errno(std.posix.system.fcntl(lock, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC)))) {
            .SUCCESS => {},
            else => return null,
        }
    }
    signals.catchFrom(if (is_apart) .between else .beside);
    var target: std.atomic.Value(std.posix.pid_t) = .init(0);
    // Before the command, which must not run unwatched.
    var watching = try io.concurrent(watch, .{ io, parent, &target });
    defer watching.cancel(io);
    var child = switch (try start(io, args[3..], environ, is_apart, log)) {
        .child => |child| child,
        .code => |code| return code,
    };
    const pid = child.id.?;
    target.store(if (is_apart) -pid else pid, .release);
    if (is_apart) signals.followGroup(&child) else signals.follow(&child);
    const term = term: {
        defer signals.unfollow();
        // Its number can be used again after it was waited for.
        defer target.store(0, .release);
        break :term if (is_apart) waitForLeader(io, pid, parent) else try child.wait(io);
    };
    watching.cancel(io);
    // A command that was told to end, and says that it did well, has decided itself
    // what goes on running.
    const was_ended = std.posix.getppid() != parent or term == .signal or (signals.isEnding() and !term.success());
    if (is_apart and was_ended) endGroup(io, pid);
    return finish(term);
}

/// Returns once nobody is in the group, so that the seat is not free before. Gives up
/// after twice `GRACE_MS`: where nobody takes note of the end of orphans, as in some
/// containers, a group does not get empty.
fn endGroup(io: Io, group: std.posix.pid_t) void {
    for ([_]std.posix.SIG{ .TERM, .KILL }) |signal| {
        endBy(-group, signal) catch return;
        var waited: i64 = 0;
        while (waited < GRACE_MS) : (waited += EMPTY_MS) {
            std.posix.kill(-group, @fromBackingInt(0)) catch return;
            io.sleep(.fromMilliseconds(EMPTY_MS), .awake) catch return;
        }
    }
}

fn endBy(target: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
    try std.posix.kill(target, signal);
    // One that is stopped does not see a signal before it goes on.
    try std.posix.kill(target, .CONT);
}

/// Waits for a command that leads a process group. When it is stopped, that is either
/// because it needs the terminal, or it is up to the governor what to do.
fn waitForLeader(io: Io, pid: std.posix.pid_t, parent: std.posix.pid_t) std.process.Child.Term {
    const posix = std.posix;
    var lent: ?Terminal = null;
    defer if (lent) |*terminal| terminal.takeBack(io);
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        const code = posix.errno(posix.system.wait4(pid, &status, posix.W.UNTRACED, null));
        if (code == .INTR) continue;
        // There is no such child, which cannot be.
        if (code != .SUCCESS) return .{ .unknown = @backingInt(code) };
        const term = Io.Threaded.statusToTerm(@bitCast(status));
        const signal = if (term == .stopped) term.stopped else return term;
        // The other thread takes care of it.
        if (posix.getppid() != parent) continue;
        if (signal == .TTIN or signal == .TTOU) {
            if (lent == null) lent = Terminal.lend(io, parent, pid);
            if (lent != null) {
                posix.kill(-pid, .CONT) catch {};
            } else {
                // It runs in the background of a shell, which then says so. When it comes
                // to the front, the governor passes on SIGCONT.
                posix.kill(parent, signal) catch {};
            }
        } else if (lent) |*terminal| {
            // Ctrl-Z did not reach the governor.
            terminal.takeBack(io);
            lent = null;
            posix.kill(parent, .TSTP) catch {};
        }
    }
}

/// The terminal while the command has it. Only one process group can read from it. It is
/// not given to every command from the start, because the governor can be one of several
/// programs in a pipeline, and another one may need it.
const Terminal = struct {
    file: Io.File,
    /// The group of the governor.
    owner: std.posix.pid_t,
    /// The group of the command.
    borrower: std.posix.pid_t,

    /// Null when there is no terminal, or another group has it.
    fn lend(io: Io, governor: std.posix.pid_t, group: std.posix.pid_t) ?Terminal {
        const file = Io.Dir.cwd().openFile(io, "/dev/tty", .{ .mode = .read_write }) catch return null;
        const owner = groupOf(governor);
        if (owner > 0 and foreground(file.handle) == owner) {
            setForeground(file.handle, group);
            if (foreground(file.handle) == group) return .{ .file = file, .owner = owner, .borrower = group };
        }
        file.close(io);
        return null;
    }

    fn takeBack(self: *Terminal, io: Io) void {
        // A shell takes it for itself when the governor was killed.
        if (foreground(self.file.handle) == self.borrower) setForeground(self.file.handle, self.owner);
        self.file.close(io);
        self.* = undefined;
    }

    const libc = struct {
        extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;
        extern "c" fn tcgetpgrp(fd: std.posix.fd_t) std.posix.pid_t;
        extern "c" fn tcsetpgrp(fd: std.posix.fd_t, group: std.posix.pid_t) c_int;
    };

    /// 0 or less when there is none.
    fn groupOf(pid: std.posix.pid_t) std.posix.pid_t {
        if (builtin.link_libc) return libc.getpgid(pid);
        const group = std.os.linux.getpgid(pid);
        return if (std.os.linux.errno(group) == .SUCCESS) @intCast(group) else -1;
    }

    /// 0 or less when it is not known.
    fn foreground(fd: std.posix.fd_t) std.posix.pid_t {
        if (builtin.link_libc) return libc.tcgetpgrp(fd);
        var group: std.posix.pid_t = undefined;
        return if (std.os.linux.errno(std.os.linux.tcgetpgrp(fd, &group)) == .SUCCESS) group else -1;
    }

    /// The caller looks whether it worked.
    fn setForeground(fd: std.posix.fd_t, group: std.posix.pid_t) void {
        // A process in the background is stopped for this unless it blocks the signal.
        var set = std.posix.sigemptyset();
        std.posix.sigaddset(&set, .TTOU);
        var old: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &set, &old);
        defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &old, null);
        if (builtin.link_libc) {
            _ = libc.tcsetpgrp(fd, group);
        } else _ = std.os.linux.tcsetpgrp(fd, &group);
    }
};

/// A process whose parent is gone gets another one. `target` is the command, or minus
/// its process group.
fn watch(io: Io, parent: std.posix.pid_t, target: *std.atomic.Value(std.posix.pid_t)) void {
    // The command may not have been started yet.
    while (std.posix.getppid() == parent or target.load(.acquire) == 0) {
        io.sleep(.fromMilliseconds(WATCH_MS), .awake) catch return;
    }
    for ([_]std.posix.SIG{ .TERM, .KILL }) |signal| {
        const to = target.load(.acquire);
        if (to == 0) return;
        endBy(to, signal) catch return;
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
        var child = switch (try start(io, job.command, job.environ, false, job.log)) {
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
