//! Starts the compiler for the gates, with bounds on time and output.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const leak = @import("leak.zig");
const reply_ns = @import("reply.zig");

/// Most output read from one command, for each of stdout and stderr.
pub const MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;
/// Longest part of a command's stderr that is repeated.
const MAX_REPEATED_BYTES: usize = 4 * 1024;
const RESERVE_BYTES: usize = 4 * 1024;

pub const Command = struct {
    argv: []const []const u8,
    /// Null for the current one.
    cwd: ?[]const u8 = null,
    environ: *const Environ.Map,
    /// Written to stdin, which is then closed. Has to fit into a pipe.
    input: []const u8 = "",
    timeout: Io.Clock.Duration,
};

pub const Ended = struct {
    term: std.process.Child.Term,
    stdout: []const u8,
    stderr: []const u8,
};

/// Runs a command to its end, or ends it after an error such as `error.Timeout`
/// or `error.StreamTooLong`. What happens to programs that it started itself:
///
/// Windows: they are in one job object with it, and end with it in every case, also
///          when this process is killed.
/// POSIX: they are not touched. Those of `zig build` can run on until they are done
///        or notice that nobody reads their output. This does not wait for them.
pub fn execute(arena: Allocator, io: Io, command: *const Command) !Ended {
    std.debug.assert(command.input.len <= 512);
    const deadline = (Io.Timeout{ .duration = command.timeout }).toDeadline(io);
    const job: Job = try .init();
    defer job.deinit();
    var child = try std.process.spawn(io, .{
        .argv = command.argv,
        .cwd = if (command.cwd) |path| .{ .path = path } else .inherit,
        .environ_map = command.environ,
        .stdin = if (command.input.len > 0) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
        .start_suspended = Job.is_supported,
    });
    // Also ends one that never got to run.
    defer child.kill(io);
    try job.start(&child);
    if (child.stdin) |stdin| {
        // A command that ends at once does not read it, and its exit code says more.
        stdin.writeStreamingAll(io, command.input) catch {};
        stdin.close(io);
        child.stdin = null;
    }
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var readers: Io.File.MultiReader = undefined;
    readers.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();
    // Before `deinit`, which on Windows waits for a pending read to end: only a
    // pipe without writers does that. `kill` has to come after it, because it also
    // closes the pipes.
    errdefer job.terminate();
    while (readers.fill(RESERVE_BYTES, deadline)) |_| {
        for (0..2) |index| if (readers.reader(index).bufferedLen() > MAX_OUTPUT_BYTES) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try readers.checkAnyError();
    const term = try child.wait(io);
    return .{ .term = term, .stdout = try readers.toOwnedSlice(0), .stderr = try readers.toOwnedSlice(1) };
}

/// Holds a command and everything it starts on Windows, and does nothing elsewhere.
const Job = struct {
    handle: if (is_supported) windows.HANDLE else void,

    const is_supported = builtin.os.tag == .windows;
    const windows = std.os.windows;

    fn init() error{NoJobObject}!Job {
        if (!is_supported) return .{ .handle = {} };
        const job: Job = .{ .handle = api.CreateJobObjectW(null, null) orelse return error.NoJobObject };
        errdefer job.deinit();
        const limits: api.Limits = .{ .flags = api.KILL_ON_JOB_CLOSE };
        if (!api.SetInformationJobObject(job.handle, api.EXTENDED_LIMITS, &limits, @sizeOf(api.Limits)).toBool()) return error.NoJobObject;
        return job;
    }

    /// Ends whatever is left in it.
    fn deinit(self: Job) void {
        if (is_supported) windows.CloseHandle(self.handle);
    }

    /// Lets a suspended command run, once nothing it starts can get away.
    fn start(self: Job, child: *const std.process.Child) error{ NoJobObject, NotResumed }!void {
        if (!is_supported) return;
        if (!api.AssignProcessToJobObject(self.handle, child.id.?).toBool()) return error.NoJobObject;
        if (api.ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.NotResumed;
    }

    fn terminate(self: Job) void {
        if (is_supported) _ = api.TerminateJobObject(self.handle, 1);
    }

    const api = struct {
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

        extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
        extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const Limits, len: u32) callconv(.winapi) windows.BOOL;
        extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;
        extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, exit_code: u32) callconv(.winapi) windows.BOOL;
        extern "kernel32" fn ResumeThread(thread: windows.HANDLE) callconv(.winapi) u32;
    };
};

/// The end of a long text, from the start of a line.
pub fn tail(text: []const u8) []const u8 {
    if (text.len <= MAX_REPEATED_BYTES) return text;
    const end = text[text.len - MAX_REPEATED_BYTES ..];
    const line = std.mem.findScalar(u8, end, '\n') orelse return end;
    return end[line + 1 ..];
}

pub const Compiler = struct {
    zig: []const u8,
    environ: *const Environ.Map,
    timeout: Io.Clock.Duration,

    /// Analyzes `path` under the settings of `boundary`, and emits nothing.
    pub fn attempt(self: *const Compiler, arena: Allocator, io: Io, boundary: *const leak.Boundary, path: []const u8) (Allocator.Error || Io.Cancelable)!leak.Attempt {
        const argv = try arguments(arena, self.zig, boundary, path);
        const ended = execute(arena, io, &.{
            .argv = argv,
            .environ = self.environ,
            .input = &reply_ns.request,
            .timeout = self.timeout,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Canceled => |e| return e,
            error.Timeout => return .{ .broken = try arena.print("the compiler was stopped after {d} s", .{self.timeout.raw.toSeconds()}) },
            error.StreamTooLong => return .{ .broken = "the compiler prints too much" },
            else => return .{ .broken = try arena.print("cannot run {s}: {t}", .{ self.zig, err }) },
        };
        return judge(arena, &ended);
    }
};

fn arguments(arena: Allocator, zig: []const u8, boundary: *const leak.Boundary, path: []const u8) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ zig, "build-obj", "-fno-emit-bin", "--listen=-" });
    if (!std.mem.eql(u8, boundary.target, leak.native_target)) try argv.appendSlice(arena, &.{ "-target", boundary.target });
    for (boundary.imports) |import| try argv.appendSlice(arena, &.{ "--dep", import.name });
    try argv.append(arena, try arena.print("-Mroot={s}", .{path}));
    for (boundary.imports) |import| try argv.append(arena, try arena.print("-M{s}={s}", .{ import.name, import.path }));
    return argv.items;
}

/// A compiler that crashed or failed is never believed, whatever it said before. With
/// `--listen=-`, the exit code is 0 also after errors, which are part of the answer.
fn judge(arena: Allocator, ended: *const Ended) Allocator.Error!leak.Attempt {
    const said = tail(ended.stderr);
    if (ended.term != .exited) return .{ .broken = try arena.print("the compiler crashed or was killed ({f})\n{s}", .{ ended.term, said }) };
    const reply = reply_ns.parse(arena, ended.stdout) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.OtherVersion => return .{ .broken = "the compiler is not the version that `gate` was built with" },
        error.Truncated, error.TooManyErrors => return .{ .broken = try arena.print("the answer of the compiler cannot be read: {t}\n{s}", .{ err, said }) },
    };
    if (!reply.is_complete) return .{ .broken = try arena.print("the compiler ended without an answer ({f})\n{s}", .{ ended.term, said }) };
    if (!ended.term.success()) return .{ .broken = try arena.print("the compiler answered and then failed ({f})\n{s}", .{ ended.term, said }) };
    if (reply.errors.len > 0) return .{ .errors = reply.errors };
    return .compiled;
}

/// Checks all boundaries and writes what it finds. Returns the exit code: 1 when
/// one is not proved, and 2 when the compiler gave no answer somewhere.
pub fn leakControl(arena: Allocator, io: Io, compiler: *const Compiler, boundaries: []const leak.Boundary, out: *Io.Writer) !u8 {
    var cases: usize = 0;
    var problems: usize = 0;
    var code: u8 = 0;
    for (boundaries) |*boundary| {
        const control = try compiler.attempt(arena, io, boundary, boundary.control);
        try leak.writeControl(out, boundary, &control);
        const verdict = leak.judgeControl(&control);
        code = @max(code, exitCode(verdict));
        if (verdict != .ok) {
            problems += 1;
            continue;
        }
        for (boundary.cases) |*case| {
            const attempt = try compiler.attempt(arena, io, boundary, case.path);
            try leak.writeCase(out, case, &attempt);
            const result = leak.judgeCase(case, &attempt);
            code = @max(code, exitCode(result));
            cases += 1;
            if (result != .ok) problems += 1;
        }
    }
    try out.print("leak-control: {d} boundaries, {d} cases, {d} problems\n", .{ boundaries.len, cases, problems });
    std.debug.assert((code == 0) == (problems == 0));
    return code;
}

fn exitCode(verdict: leak.Verdict) u8 {
    return switch (verdict) {
        .ok => 0,
        .control_failed, .leak, .wrong_reason => 1,
        .broken => 2,
    };
}

const testing = std.testing;

test "all settings of a boundary reach the compiler" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var boundary: leak.Boundary = .{ .name = "p", .control = "c", .cases = &.{}, .imports = &.{ .{ .name = "x", .path = "x.zig" }, .{ .name = "y", .path = "y.zig" } } };
    const argv = try std.mem.join(arena, " ", try arguments(arena, "zig", &boundary, "a.zig"));
    try testing.expectEqualStrings("zig build-obj -fno-emit-bin --listen=- -target wasm32-freestanding --dep x --dep y -Mroot=a.zig -Mx=x.zig -My=y.zig", argv);
    boundary.target = leak.native_target;
    boundary.imports = &.{};
    const native = try std.mem.join(arena, " ", try arguments(arena, "zig", &boundary, "a.zig"));
    try testing.expectEqualStrings("zig build-obj -fno-emit-bin --listen=- -Mroot=a.zig", native);
}

test "a compiler without an answer is broken, never a result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const version = builtin.zig_version_string;
    var hello: [8 + version.len]u8 = @splat(0);
    hello[4] = version.len;
    hello[8..].* = version.*;
    const done = hello ++ [_]u8{ @backingInt(std.zig.Server.Message.Tag.emit_digest), 0, 0, 0, 0, 0, 0, 0 };
    try testing.expect(try judge(arena, &.{ .term = .{ .exited = 0 }, .stdout = &done, .stderr = "" }) == .compiled);
    for ([_]Ended{
        .{ .term = .{ .exited = 0 }, .stdout = "", .stderr = "" },
        .{ .term = .{ .exited = 1 }, .stdout = "", .stderr = "error: has no member named 'AT'" },
        .{ .term = .{ .exited = 1 }, .stdout = &done, .stderr = "" },
        .{ .term = .{ .unknown = 9 }, .stdout = &done, .stderr = "" },
        .{ .term = .{ .exited = 0 }, .stdout = &hello, .stderr = "" },
        .{ .term = .{ .exited = 0 }, .stdout = "junk", .stderr = "" },
    }) |ended| try testing.expect(try judge(arena, &ended) == .broken);
}

test "errors count only from a compiler that ended well" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wip: std.zig.ErrorBundle.Wip = try .init(arena);
    try wip.addRootErrorMessage(.{ .msg = try wip.addString("has no member named 'AT'") });
    const bundle = try wip.toOwnedBundle("");
    var out: Io.Writer.Allocating = .init(arena);
    var in: Io.Reader = .fixed("");
    var server: std.zig.Server = .{ .in = &in, .out = &out.writer };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);
    try server.serveErrorBundle(.error_bundle, bundle);
    var ended: Ended = .{ .term = .{ .exited = 0 }, .stdout = out.written(), .stderr = "" };
    try testing.expectEqualStrings("has no member named 'AT'", (try judge(arena, &ended)).errors[0].text);
    for ([_]u8{ 1, 3, 255 }) |code| {
        ended.term = .{ .exited = code };
        try testing.expect(try judge(arena, &ended) == .broken);
    }
}

test "the end of a long text starts with a line" {
    try testing.expectEqualStrings("short", tail("short"));
    const long: [MAX_REPEATED_BYTES]u8 = @splat('x');
    try testing.expectEqualStrings("end\n", tail("cut\n" ++ long[0 .. long.len - 4] ++ "\nend\n"));
}
