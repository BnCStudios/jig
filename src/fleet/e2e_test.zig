//! Exercise the CLI through receipt publication, without an SSH server.

const std = @import("std");
const testing = std.testing;
const io = testing.io;
const cli = @import("cli.zig");
const wire = @import("transport.zig");
const receipt = @import("receipt.zig");
const Runner = @import("run.zig").Runner;

const fleet =
    \\.{ .targets = .{
    \\    .{ .name = "worker-a", .ssh_host = "worker-a", .os = .linux, .remote_dir = ".", .max_jobs = 2, .tags = .{"build"} },
    \\    .{ .name = "worker-b", .ssh_host = "worker-b", .os = .windows, .remote_dir = ".", .tags = .{"gpu"} },
    \\} }
;

const Mock = struct {
    mutex: std.Io.Mutex = .init,
    active: [2]usize = @splat(0),
    peak: [2]usize = @splat(0),
    calls: usize = 0,
    gate: std.Io.Event = .unset,
    /// Require this many simultaneous requests before allowing any to exit.
    together: usize = 1,
    wrong_os: bool = false,

    fn enter(self: *Mock, slot: usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.calls += 1;
        self.active[slot] += 1;
        self.peak[slot] = @max(self.peak[slot], self.active[slot]);
        if (self.active[0] + self.active[1] >= self.together) self.gate.set(io);
    }

    fn leave(self: *Mock, slot: usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.active[slot] -= 1;
    }

    fn execute(context: ?*anyopaque, req: wire.Request, capture: *wire.Capture) anyerror!u8 {
        const self: *Mock = @ptrCast(@alignCast(context.?));
        const slot: usize = if (std.mem.eql(u8, req.target.name, "worker-a")) 0 else 1;
        self.enter(slot);
        defer self.leave(slot);
        try self.gate.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
        const job = req.job orelse {
            const probe: wire.Probe = .{ .os = if (self.wrong_os) .macos else req.target.os, .zig = slot == 0, .git = true };
            const text = try std.json.Stringify.valueAlloc(testing.allocator, probe, .{});
            defer testing.allocator.free(text);
            try capture.write(.stdout, text);
            return 0;
        };
        const name = job.command[0];
        if (std.mem.eql(u8, name, "silent")) try io.sleep(.fromSeconds(10), .awake);
        if (std.mem.eql(u8, name, "busy")) {
            for (0..40) |_| {
                try capture.write(.stderr, ".");
                try io.sleep(.fromMilliseconds(100), .awake);
            }
        }
        if (std.mem.eql(u8, name, "offline")) return error.Unreachable;
        if (std.mem.eql(u8, name, "fail")) {
            try capture.write(.stderr, "failure");
            return 7;
        }
        if (job.mode == .inline_review) {
            try capture.write(.stdout, req.stdin);
        } else {
            if (req.stdin.len != 0) return error.UnexpectedStdin;
            try capture.write(.stdout, "abc");
        }
        return 0;
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    mock: Mock = .{},
    log: std.Io.Writer.Allocating,
    out: std.Io.Writer.Allocating,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "fleet.zon", .data = fleet });
        return .{
            .tmp = tmp,
            .memory = .init(testing.allocator),
            .log = .init(testing.allocator),
            .out = .init(testing.allocator),
        };
    }

    fn deinit(self: *Fixture) void {
        self.log.deinit();
        self.out.deinit();
        self.memory.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, file: []const u8) ![]const u8 {
        const arena = self.memory.allocator();
        const root = try self.tmp.dir.realPathFileAlloc(io, ".", arena);
        return std.fs.path.join(arena, &.{ root, file });
    }

    fn runner(self: *Fixture) Runner {
        return .{
            .gpa = testing.allocator,
            .arena = self.memory.allocator(),
            .io = io,
            .transport = .{ .context = &self.mock, .execute = Mock.execute },
            .log = &self.log.writer,
        };
    }

    fn run(self: *Fixture, source: []const u8, dir: []const u8) !u8 {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "batch.zon", .data = source });
        self.out.writer.end = 0;
        return cli.perform(self.runner(), &.{
            "run", "--fleet", try self.path("fleet.zon"), "--batch", try self.path("batch.zon"), "--out", try self.path(dir), "--json",
        }, &self.out.writer);
    }

    fn read(self: *Fixture, file: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(io, file, self.memory.allocator(), .limited(receipt.MAX_BYTES));
    }

    fn report(self: *Fixture) !receipt.Receipt {
        return std.json.parseFromSliceLeaky(receipt.Receipt, self.memory.allocator(), self.out.written(), .{ .allocate = .alloc_always });
    }
};

test "check probes in parallel, reports tools as JSON and fails on an OS mismatch" {
    var f = try Fixture.init();
    defer f.deinit();
    f.mock.together = 2;
    const args = [_][]const u8{ "check", "--fleet", try f.path("fleet.zon"), "--json" };
    try testing.expectEqual(0, try cli.perform(f.runner(), &args, &f.out.writer));
    const checks = try std.json.parseFromSliceLeaky(struct { targets: []const @import("run.zig").Check }, f.memory.allocator(), f.out.written(), .{});
    try testing.expectEqual(2, checks.targets.len);
    try testing.expect(checks.targets[0].probe.?.zig);
    try testing.expect(!checks.targets[1].probe.?.zig);
    try testing.expectEqual(.windows, checks.targets[1].probe.?.os);
    f.mock.wrong_os = true;
    f.out.writer.end = 0;
    try testing.expectEqual(1, try cli.perform(f.runner(), &args, &f.out.writer));
    try testing.expect(std.mem.find(u8, f.out.written(), "os_mismatch") != null);
}

test "a full target does not block another, and neither exceeds max_jobs" {
    var f = try Fixture.init();
    defer f.deinit();
    f.mock.together = 3;
    const batch =
        \\.{ .jobs = .{
        \\    .{ .id = "x", .host = "worker-a", .mode = .command, .command = .{"print"} },
        \\    .{ .id = "y", .tag = "build", .mode = .command, .command = .{"print"} },
        \\    .{ .id = "z", .host = "worker-a", .mode = .command, .command = .{"print"} },
        \\    .{ .id = "g", .tag = "gpu", .mode = .command, .command = .{"print"} },
        \\    .{ .id = "h", .host = "worker-b", .mode = .command, .command = .{"print"} },
        \\} }
    ;
    try testing.expectEqual(0, try f.run(batch, "results"));
    try testing.expectEqual(5, f.mock.calls);
    try testing.expectEqualSlices(usize, &.{ 2, 1 }, &f.mock.peak);
    const jobs = (try f.report()).jobs;
    try testing.expectEqualStrings("worker-a", jobs[1].host);
    try testing.expectEqualStrings("worker-b", jobs[3].host);
    try testing.expect(std.mem.find(u8, f.log.written(), "g on worker-b: passed\n") != null);
    try testing.expectEqualStrings("abc", try f.read("results/x.stdout"));
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &jobs[0].stdout.sha256);
    const first = try f.read("results/receipt.json");
    try testing.expectEqualStrings(first, f.out.written());
    try testing.expectEqual(0, try f.run(batch, "again"));
    try testing.expectEqualStrings(first, try f.read("again/receipt.json"));
    try testing.expectError(error.OutputDirectoryNotEmpty, f.run(batch, "again"));
    try testing.expectEqual(10, f.mock.calls);
}

test "review stdin is one framed document with exact read-only file contents" {
    var f = try Fixture.init();
    defer f.deinit();
    const batch =
        \\.{ .jobs = .{
        \\    .{ .id = "read", .tag = "build", .mode = .inline_review, .command = .{"review", "private-arg"},
        \\       .prompt_file = "prompt", .inputs = .{ "first", "second" } },
        \\} }
    ;
    const first = "line\n\"}]\n{\"prompt\":\"different\"}\n\x00";
    try f.tmp.dir.writeFile(io, .{ .sub_path = "prompt", .data = "Review this.\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "first", .data = first });
    try testing.expectError(error.FileNotFound, f.run(batch, "results"));
    try testing.expectEqual(0, f.mock.calls);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "second", .data = "" });
    try testing.expectEqual(0, try f.run(batch, "results"));
    const data = try f.read("results/read.stdout");
    try testing.expectEqual(1, std.mem.countScalar(u8, data, '\n'));
    const bundle = try std.json.parseFromSliceLeaky(@import("bundle.zig").Bundle, f.memory.allocator(), data, .{});
    try testing.expectEqualStrings("Review this.\n", bundle.prompt);
    try testing.expectEqualStrings("first", bundle.inputs[0].path);
    try testing.expectEqualStrings(first, bundle.inputs[0].content);
    try testing.expectEqualStrings("", bundle.inputs[1].content);
    try testing.expectEqualStrings(first, try f.read("first"));
    try testing.expectEqual(receipt.digest(data), (try f.report()).jobs[0].stdin_sha256);
    for ([_][]const u8{ "Review this.", "private-arg" }) |secret| try testing.expect(std.mem.find(u8, f.out.written(), secret) == null);
}

test "wall clock stops an active job, idle stops a silent one and both are joined" {
    var f = try Fixture.init();
    defer f.deinit();
    const batch =
        \\.{ .jobs = .{
        \\    .{ .id = "active", .tag = "build", .mode = .command, .command = .{"busy"}, .timeout_s = 2, .idle_timeout_s = 1 },
        \\    .{ .id = "stuck", .tag = "build", .mode = .command, .command = .{"silent"}, .timeout_s = 8, .idle_timeout_s = 1 },
        \\} }
    ;
    const start = std.Io.Clock.awake.now(io);
    try testing.expectEqual(1, try f.run(batch, "results"));
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(elapsed >= 1900 and elapsed < 6000);
    const jobs = (try f.report()).jobs;
    try testing.expectEqual(.timeout, jobs[0].result.status);
    try testing.expect(jobs[0].stderr.bytes > 0);
    try testing.expectEqual(.idle_timeout, jobs[1].result.status);
    try testing.expectEqual(0, f.mock.active[0]);
}

test "failed and unreachable jobs keep their evidence and do not suppress later jobs" {
    var f = try Fixture.init();
    defer f.deinit();
    const batch =
        \\.{ .jobs = .{
        \\    .{ .id = "a", .tag = "gpu", .mode = .command, .command = .{"fail"} },
        \\    .{ .id = "b", .tag = "gpu", .mode = .command, .command = .{"offline"} },
        \\    .{ .id = "c", .tag = "gpu", .mode = .command, .command = .{"ok"} },
        \\} }
    ;
    try testing.expectEqual(1, try f.run(batch, "results"));
    const jobs = (try f.report()).jobs;
    try testing.expectEqual(.failed, jobs[0].result.status);
    try testing.expectEqual(7, jobs[0].result.exit_code);
    try testing.expectEqualStrings("failure", try f.read("results/a.stderr"));
    try testing.expectEqual(.transport_error, jobs[1].result.status);
    try testing.expectEqualStrings("Unreachable", jobs[1].result.reason.?);
    try testing.expectEqual(.passed, jobs[2].result.status);
}

test "preflight rejects malformed and oversized inputs before the first command" {
    var f = try Fixture.init();
    defer f.deinit();
    const batch =
        \\.{ .jobs = .{
        \\    .{ .id = "a", .tag = "gpu", .mode = .command, .command = .{"ok"} },
        \\    .{ .id = "b", .tag = "gpu", .mode = .inline_review, .command = .{"read"}, .prompt_file = "data" },
        \\} }
    ;
    try f.tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "\xff" });
    try testing.expectError(error.InvalidUtf8, f.run(batch, "results"));
    try f.tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "  \n" });
    try testing.expectError(error.EmptyPrompt, f.run(batch, "results"));
    {
        const file = try f.tmp.dir.createFile(io, "data", .{});
        defer file.close(io);
        try file.setLength(io, @import("bundle.zig").MAX_BUNDLE_BYTES + 1);
    }
    try testing.expectError(error.BundleTooLarge, f.run(batch, "results"));
    try testing.expectEqual(0, f.mock.calls);
}

test "an inline review never follows an input symlink" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(io, .{ .sub_path = "prompt", .data = "Review" });
    f.tmp.dir.symLink(io, "prompt", "link", .{}) catch return error.SkipZigTest;
    const batch =
        \\.{ .jobs = .{
        \\    .{ .id = "read", .tag = "gpu", .mode = .inline_review, .command = .{"read"}, .prompt_file = "prompt", .inputs = .{"link"} },
        \\} }
    ;
    try testing.expectError(error.NotRegularFile, f.run(batch, "results"));
    try testing.expectEqual(0, f.mock.calls);
}
