//! A backend runs a request until exit or I/O cancellation. Deadlines and
//! capture limits apply to every backend, including the in-memory test worker.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");

pub const MAX_STREAM_BYTES = 4 * 1024 * 1024;
pub const MAX_PROBE_BYTES = 4096;

pub const Request = struct {
    target: *const config.Target,
    /// Null for a probe, which returns a JSON Probe on stdout.
    job: ?*const config.Job = null,
    stdin: []const u8 = "",
};

pub const Probe = struct { os: config.Os, zig: bool, git: bool };
pub const Status = enum { passed, failed, timeout, idle_timeout, transport_error, invalid_probe, os_mismatch };
pub const Result = struct {
    status: Status,
    exit_code: ?u8 = null,
    reason: ?[]const u8 = null,
};

pub const Stream = enum { stdout, stderr };

pub const Capture = struct {
    io: Io,
    gpa: Allocator,
    limit: usize,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    last_ms: std.atomic.Value(i64) = .init(0),

    pub fn deinit(self: *Capture) void {
        self.stdout.deinit(self.gpa);
        self.stderr.deinit(self.gpa);
    }

    /// One writer per stream. Neither a quiet stderr nor a blocked stdin
    /// gets in the way of the other pipe.
    pub fn write(self: *Capture, stream: Stream, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const list = switch (stream) {
            .stdout => &self.stdout,
            .stderr => &self.stderr,
        };
        if (bytes.len > self.limit - list.items.len) return error.OutputLimit;
        try list.appendSlice(self.gpa, bytes);
        self.last_ms.store(now(self.io), .release);
    }
};

pub const Transport = struct {
    context: ?*anyopaque = null,
    /// Must honor cancellation, terminate outstanding work and join its
    /// writers before returning. Called concurrently for distinct requests.
    execute: *const fn (?*anyopaque, Request, *Capture) anyerror!u8,

    const Event = union(enum) { done: anyerror!u8, expired: Io.Cancelable!Status };

    fn dispatch(self: Transport, req: Request, capture: *Capture) anyerror!u8 {
        return self.execute(self.context, req, capture);
    }

    pub fn run(self: Transport, req: Request, capture: *Capture) !Result {
        const wall: i64 = if (req.job) |job| job.timeout_s else 20;
        const idle: i64 = if (req.job) |job| job.idle_timeout_s else 15;
        const start = now(capture.io);
        capture.last_ms.store(start, .release);
        var events: [2]Event = undefined;
        var select: Io.Select(Event) = .init(capture.io, &events);
        defer select.cancelDiscard();
        try select.concurrent(.expired, watch, .{ capture, start + wall * 1000, idle * 1000 });
        try select.concurrent(.done, dispatch, .{ self, req, capture });
        switch (try select.await()) {
            .expired => |status| return .{ .status = try status },
            .done => |result| {
                const code = result catch |err| return .{ .status = .transport_error, .reason = @errorName(err) };
                return .{ .status = if (code == 0) .passed else .failed, .exit_code = code };
            },
        }
    }
};

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

fn watch(capture: *Capture, end_ms: i64, idle_ms: i64) Io.Cancelable!Status {
    while (true) {
        const current = now(capture.io);
        const quiet = capture.last_ms.load(.acquire) + idle_ms;
        const deadline = @min(end_ms, quiet);
        if (current >= deadline) return if (end_ms <= quiet) .timeout else .idle_timeout;
        try capture.io.sleep(.fromMilliseconds(deadline - current), .awake);
    }
}

test "stdout and stderr have independent hard byte limits" {
    const testing = std.testing;
    var capture: Capture = .{ .io = testing.io, .gpa = testing.allocator, .limit = 3 };
    defer capture.deinit();
    try capture.write(.stdout, "abc");
    try capture.write(.stderr, "def");
    try testing.expectError(error.OutputLimit, capture.write(.stdout, "d"));
    try testing.expectError(error.OutputLimit, capture.write(.stderr, "g"));
    try testing.expectEqualStrings("abc", capture.stdout.items);
    try testing.expectEqualStrings("def", capture.stderr.items);
}
