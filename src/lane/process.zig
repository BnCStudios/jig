//! Keeps hold of a command and of everything that it starts: a process group of
//! its own on POSIX systems, and a job object on Windows.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const output = @import("output.zig");
const Terminal = @import("terminal.zig").Terminal;
const Child = std.process.Child;

const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;

/// On Windows, what a command that was stopped exits with.
const EXIT_STOPPED: u8 = 124;
/// For a driver to clean up, once it was told to stop or has nothing left to do.
pub const GRACE_S = 5;
/// For `spawn`. The command leads a process group of its own.
pub const own_group: ?std.posix.pid_t = if (is_windows) null else 0;

pub const Ending = enum {
    exited,
    timeout,
    idle_timeout,
    /// Nobody waits for the result any more.
    canceled,
};

pub const Limits = struct {
    timeout_s: ?u32 = null,
    /// Longest time without any output.
    idle_timeout_s: ?u32 = null,

    pub fn isSet(self: Limits) bool {
        return self.timeout_s != null or self.idle_timeout_s != null;
    }
};

pub const Watch = struct {
    limits: Limits = .{},
    /// Absolute awake-clock deadline in milliseconds, overriding `limits.timeout_s`.
    deadline_ms: ?i64 = null,
    /// Takes the outputs that are pipes. `watch` closes them, also when it fails.
    sink: output.Sink,
    outputs: [2]?Io.File = .{ null, null },
    /// Set when nobody waits for the result any more.
    stop: ?*Io.Event = null,
    /// For a command that has the stdin of this process. It is taken back at the end.
    terminal: ?*Terminal = null,
};

/// Waits for the end of a command in a group of its own, or for a reason to stop
/// it. Then stops what is left of the group, and gives its output a while to arrive.
/// The command stays unreaped.
pub fn watch(io: Io, id: Child.Id, options: Watch) !Ending {
    const Event = union(enum) {
        exited: anyerror!void,
        expired: Io.Cancelable!Ending,
        stopped: Io.Cancelable!void,
        drained: anyerror!void,
        settled: Io.Cancelable!void,
    };
    // Those that no task takes care of yet.
    var pending = options.outputs;
    errdefer for (pending) |pipe| if (pipe) |file| file.close(io);
    defer if (options.terminal) |terminal| terminal.restore();
    var events: [6]Event = undefined;
    var select: Io.Select(Event) = .init(io, &events);
    // Also ends what still copies output after `settle`.
    defer select.cancelDiscard();
    const activity = options.sink.activity;
    activity.touch();
    var open: usize = 0;
    const ending: Ending = ending: {
        // Also lets `awaitExit` return, which nothing else can.
        defer terminate(id, .group);
        for (&pending, [_]output.Stream{ .stdout, .stderr }) |*pipe, stream| if (pipe.*) |file| {
            try select.concurrent(.drained, output.Sink.drain, .{ options.sink, file, stream });
            pipe.* = null;
            open += 1;
        };
        try select.concurrent(.exited, awaitExit, .{ io, id, options.terminal });
        if (options.limits.isSet() or options.deadline_ms != null) try select.concurrent(.expired, expire, .{ activity, options.limits, options.deadline_ms });
        if (options.stop) |stop| try select.concurrent(.stopped, Io.Event.wait, .{ stop, io });
        while (true) switch (try select.await()) {
            .exited => |result| {
                try result;
                break :ending .exited;
            },
            .expired => |result| break :ending try result,
            .stopped => |result| {
                try result;
                break :ending .canceled;
            },
            .drained => |result| {
                try result;
                open -= 1;
            },
            .settled => unreachable,
        };
    };
    if (open > 0) try select.concurrent(.settled, output.Activity.settle, .{activity});
    while (open > 0) switch (try select.await()) {
        .drained => |result| {
            try result;
            open -= 1;
        },
        .settled => |result| {
            try result;
            break;
        },
        .exited, .expired, .stopped => {},
    };
    return ending;
}

/// Sleeps until one of the limits is over.
fn expire(activity: *const output.Activity, limits: Limits, deadline_ms: ?i64) Io.Cancelable!Ending {
    const begin = output.now(activity.io);
    const end = deadline_ms orelse deadline(begin, limits.timeout_s);
    while (true) {
        const current = output.now(activity.io);
        const quiet = deadline(activity.last(), limits.idle_timeout_s);
        if (current >= @min(end, quiet)) return if (end <= quiet) .timeout else .idle_timeout;
        try activity.io.sleep(.fromMilliseconds(@min(end, quiet) - current), .awake);
    }
}

/// `seconds` after `begin`, or never.
pub fn deadline(begin: i64, seconds: ?u32) i64 {
    return if (seconds) |count| begin + @as(i64, count) * 1000 else std.math.maxInt(i64);
}

/// Gives a program without input `grace_s`, then ends its group, and reaps it.
pub fn release(io: Io, child: *Child, grace_s: u32) ?Child.Term {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const id = child.id orelse return null;
    {
        const Event = union(enum) { exited: anyerror!void, expired: Io.Cancelable!void };
        var events: [2]Event = undefined;
        var select: Io.Select(Event) = .init(io, &events);
        defer select.cancelDiscard();
        defer terminate(id, .group);
        const is_waiting = if (select.concurrent(.expired, Io.sleep, .{ io, .fromSeconds(grace_s), .awake })) true else |_| false;
        if (is_waiting) if (select.concurrent(.exited, awaitExit, .{ io, id, null })) {
            _ = select.await() catch {};
        } else |_| {};
    }
    return child.wait(io) catch null;
}

/// Ends a command that nobody will look after any more, and reaps it. Closes its pipes
/// too. Does nothing for one that was reaped already.
pub fn abandon(io: Io, child: *Child, scope: Scope) void {
    const id = child.id orelse return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    terminate(id, scope);
    _ = child.wait(io) catch {};
}

/// The name of this machine, or null.
pub fn hostName(arena: Allocator, environ: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    if (is_windows) return environ.get("COMPUTERNAME");
    var buffer: [std.posix.HOST_NAME_MAX]u8 = undefined;
    return try arena.dupe(u8, std.posix.gethostname(&buffer) catch return null);
}

pub const Ended = struct {
    exit_code: ?u8 = null,
    signal: ?std.posix.SIG = null,
    /// Of the largest process, as the system counted it. Null when it did not.
    memory_peak_bytes: ?u64 = null,
};

/// Waits for a child, which needs `request_resource_usage_statistics` for its peak.
pub fn reap(io: Io, child: *Child) !Ended {
    const code: ?u8 = if (is_windows) try windowsExitCode(child.id.?) else null;
    const term = try child.wait(io);
    var ended: Ended = .{ .memory_peak_bytes = peakOf(child) };
    switch (term) {
        .exited => |status| ended.exit_code = code orelse status,
        .signal => |signal| ended.signal = signal,
        .stopped, .unknown => return error.UnexpectedTermination,
    }
    return ended;
}

pub fn peakOf(child: *const Child) ?u64 {
    // There it would be the first process alone.
    if (is_windows) return null;
    const bytes = child.resource_usage_statistics.getMaxRss() orelse return null;
    return if (bytes == 0) null else bytes;
}

/// Leaves the process unreaped, so that its number and the one of its group
/// stay taken until `terminate` has used them.
fn awaitExit(io: Io, id: Child.Id, terminal: ?*Terminal) anyerror!void {
    if (is_windows) {
        if (windows.ntdll.NtWaitForSingleObject(id, .FALSE, null) != windows.NTSTATUS.WAIT_0) return error.WaitFailed;
        return;
    }
    const lender = terminal orelse {
        _ = try awaitChange(id, wait.EXITED | wait.NOWAIT);
        return;
    };
    while (try awaitChange(id, wait.EXITED | wait.STOPPED | wait.NOWAIT)) |signal| {
        // Now that it is no exit, this keeps the same stop from being seen again.
        _ = try awaitChange(id, wait.STOPPED | wait.NOHANG);
        try lender.onStop(io, id, signal);
    }
}

/// Returns the signal that stopped the process, or null when it has ended.
fn awaitChange(id: std.posix.pid_t, options: u32) error{WaitFailed}!?std.posix.SIG {
    while (true) {
        var info: if (builtin.os.tag == .linux) std.os.linux.siginfo_t else std.c.siginfo_t = undefined;
        const result = if (builtin.os.tag == .linux)
            std.os.linux.errno(std.os.linux.waitid(.PID, id, &info, options, null))
        else
            std.posix.errno(wait.waitid(wait.P_PID, @intCast(id), &info, @intCast(options)));
        switch (result) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.WaitFailed,
        }
        if (options & wait.EXITED == 0 or info.code != wait.CLD_STOPPED) return null;
        const status = if (builtin.os.tag == .linux) info.fields.common.second.sigchld.status else info.status;
        return @fromBackingInt(@intCast(status));
    }
}

const wait = if (builtin.os.tag == .linux) struct {
    const EXITED = std.os.linux.W.EXITED;
    const STOPPED = std.os.linux.W.STOPPED;
    const NOWAIT = std.os.linux.W.NOWAIT;
    const NOHANG = std.os.linux.W.NOHANG;
    const CLD_STOPPED = @backingInt(std.os.linux.CLD.STOPPED);
} else struct {
    const P_PID = 1;
    const NOHANG = 0x01;
    const EXITED = 0x04;
    const STOPPED = 0x08;
    const NOWAIT = 0x20;
    const CLD_STOPPED = 5;
    extern "c" fn waitid(id_type: c_uint, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;
};

/// What ends with a command: the process group that it leads, or only itself.
pub const Scope = enum { group, process };

/// Detects whether an inherited Windows stdio handle (e.g. from OpenSSH) was opened
/// for asynchronous I/O so `std.Io.File` uses the overlapped APC path instead of
/// panicking on `STATUS_PENDING`.
pub fn stdFile(file: Io.File) Io.File {
    if (!is_windows) return file;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.MODE.INFORMATION = undefined;
    if (windows.ntdll.NtQueryInformationFile(
        file.handle,
        &iosb,
        &info,
        @sizeOf(windows.FILE.MODE.INFORMATION),
        .Mode,
    ) == .SUCCESS) {
        var out = file;
        out.flags.nonblocking = info.Mode.IO == .ASYNCHRONOUS;
        return out;
    }
    return file;
}

/// On Windows, the job object takes care of the rest of the tree once this process
/// exits.
fn terminate(id: Child.Id, scope: Scope) void {
    if (is_windows) {
        _ = windows.ntdll.NtTerminateProcess(id, @fromBackingInt(@intCast(EXIT_STOPPED)));
    } else {
        // Fails when nothing is left to stop.
        std.posix.kill(if (scope == .group) -id else id, .KILL) catch {};
    }
}

/// `Child.wait` keeps the low byte only, which can be 0 for a failure.
fn windowsExitCode(id: Child.Id) !u8 {
    var info: windows.PROCESS.BASIC_INFORMATION = undefined;
    const status = windows.ntdll.NtQueryInformationProcess(id, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null);
    if (status != .SUCCESS) return error.UnexpectedTermination;
    return std.math.cast(u8, @as(u32, @backingInt(info.ExitStatus))) orelse 1;
}

/// This process joins a job that ends with its last handle, which is never
/// closed before exit. What it starts is in the job from the beginning.
pub fn enterJob() !void {
    if (!is_windows) return;
    const job = job_object.CreateJobObjectW(null, null) orelse return error.JobObjectFailed;
    const limits: job_object.ExtendedLimits = .{ .flags = job_object.KILL_ON_JOB_CLOSE };
    if (job_object.SetInformationJobObject(job, job_object.EXTENDED_LIMIT_INFORMATION, &limits, @sizeOf(job_object.ExtendedLimits)) == 0) return error.JobObjectFailed;
    if (job_object.AssignProcessToJobObject(job, windows.GetCurrentProcess()) == 0) return error.JobObjectFailed;
}

const job_object = struct {
    const KILL_ON_JOB_CLOSE = 0x2000;
    const EXTENDED_LIMIT_INFORMATION = 9;

    const ExtendedLimits = extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: u32 = 0,
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        active_processes: u32 = 0,
        affinity: usize = 0,
        priority_class: u32 = 0,
        scheduling_class: u32 = 0,
        io_counters: [6]u64 = @splat(0),
        process_memory: usize = 0,
        job_memory: usize = 0,
        peak_process_memory: usize = 0,
        peak_job_memory: usize = 0,
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) c_int;
};
