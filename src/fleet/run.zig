//! One bounded pool for checks and jobs. Workers claim an available target
//! under a lock. All transport and file I/O takes place outside that lock.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const bundle = @import("bundle.zig");
const receipt = @import("receipt.zig");
const wire = @import("transport.zig");

pub const Runner = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    transport: wire.Transport,
    log: *Io.Writer,

    pub fn check(self: Runner, fleet: config.Fleet) ![]const Check {
        try fleet.validate();
        const tasks = try self.arena.alloc(Task, fleet.targets.len);
        const checks = try self.arena.alloc(Check, tasks.len);
        for (tasks, fleet.targets, checks, 0..) |*task, *target, *result, i| {
            task.* = .{ .index = i, .request = .{ .target = target }, .output = .{ .check = result } };
        }
        var pool: Pool = .{ .runner = self, .tasks = tasks };
        try pool.run();
        return checks;
    }

    pub fn run(self: Runner, fleet: config.Fleet, batch: config.Batch, base: []const u8, path: []const u8) !receipt.Receipt {
        var routes: [config.MAX_JOBS]usize = undefined;
        try batch.route(fleet, &routes);
        const inputs = try bundle.prepare(self.gpa, self.arena, self.io, base, batch);
        const tasks = try self.arena.alloc(Task, batch.jobs.len);
        const entries = try self.arena.alloc(receipt.Entry, tasks.len);
        var dir = try Io.Dir.cwd().createDirPathOpen(self.io, path, .{
            .open_options = .{ .iterate = true, .follow_symlinks = false },
            .permissions = if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(0o700),
        });
        defer dir.close(self.io);
        var iter = dir.iterate();
        if (try iter.next(self.io) != null) return error.OutputDirectoryNotEmpty;
        for (tasks, batch.jobs, inputs, entries, routes[0..tasks.len]) |*task, *job, input, *entry, index| {
            task.* = .{
                .index = index,
                .request = .{ .target = &fleet.targets[index], .job = job, .stdin = input },
                .output = .{ .job = .{
                    .dir = dir,
                    .stdout = try self.arena.print("{s}.stdout", .{job.id}),
                    .stderr = try self.arena.print("{s}.stderr", .{job.id}),
                    .entry = entry,
                } },
            };
        }
        var pool: Pool = .{ .runner = self, .tasks = tasks };
        try pool.run();
        const report: receipt.Receipt = .{ .jobs = entries };
        var out: Io.Writer = .fixed(try self.arena.alloc(u8, receipt.MAX_BYTES));
        try report.write(&out);
        _ = try receipt.save(self.io, dir, receipt.file_name, out.buffered());
        return report;
    }
};

pub const Check = struct {
    host: []const u8,
    expected: config.Os,
    probe: ?wire.Probe,
    result: wire.Result,
};

const Task = struct {
    index: usize,
    request: wire.Request,
    output: union(enum) {
        check: *Check,
        job: struct { dir: Io.Dir, stdout: []const u8, stderr: []const u8, entry: *receipt.Entry },
    },
    started: bool = false,

    fn perform(self: *Task, runner: Runner) !wire.Result {
        const req = self.request;
        var capture: wire.Capture = .{
            .io = runner.io,
            .gpa = runner.gpa,
            .limit = if (req.job == null) wire.MAX_PROBE_BYTES else wire.MAX_STREAM_BYTES,
        };
        defer capture.deinit();
        var result = try runner.transport.run(req, &capture);
        switch (self.output) {
            .check => |check| {
                var probe: ?wire.Probe = null;
                if (result.status == .passed) {
                    if (std.json.parseFromSlice(wire.Probe, runner.gpa, capture.stdout.items, .{})) |parsed| {
                        defer parsed.deinit();
                        probe = parsed.value;
                        if (parsed.value.os != req.target.os) result.status = .os_mismatch;
                    } else |_| result.status = .invalid_probe;
                }
                check.* = .{ .host = req.target.name, .expected = req.target.os, .result = result, .probe = probe };
            },
            .job => |job| {
                job.entry.* = .{
                    .id = req.job.?.id,
                    .host = req.target.name,
                    .mode = req.job.?.mode,
                    .result = result,
                    .stdin_sha256 = receipt.digest(req.stdin),
                    .stdout = try receipt.save(runner.io, job.dir, job.stdout, capture.stdout.items),
                    .stderr = try receipt.save(runner.io, job.dir, job.stderr, capture.stderr.items),
                };
            },
        }
        return result;
    }
};

const Pool = struct {
    runner: Runner,
    tasks: []Task,
    mutex: Io.Mutex = .init,
    active: [config.MAX_TARGETS]usize = @splat(0),
    failure: ?anyerror = null,

    fn run(self: *Pool) !void {
        const io = self.runner.io;
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (0..@min(config.MAX_PARALLEL, self.tasks.len)) |_| try group.concurrent(io, work, .{self});
        try group.await(io);
        if (self.failure) |err| return err;
    }

    fn claim(self: *Pool) ?*Task {
        self.mutex.lockUncancelable(self.runner.io);
        defer self.mutex.unlock(self.runner.io);
        if (self.failure != null) return null;
        for (self.tasks) |*task| {
            if (task.started or self.active[task.index] >= task.request.target.max_jobs) continue;
            task.started = true;
            self.active[task.index] += 1;
            self.progress(task, "running") catch |err| {
                self.failure = err;
                return null;
            };
            return task;
        }
        // Every busy target still has a worker that will claim again.
        return null;
    }

    fn work(self: *Pool) void {
        while (self.claim()) |task| {
            const result = task.perform(self.runner);
            self.mutex.lockUncancelable(self.runner.io);
            defer self.mutex.unlock(self.runner.io);
            self.active[task.index] -= 1;
            const outcome = result catch |err| {
                self.failure = err;
                return;
            };
            self.progress(task, @tagName(outcome.status)) catch |err| {
                self.failure = err;
                return;
            };
        }
    }

    fn progress(self: *Pool, task: *const Task, state: []const u8) !void {
        const id = if (task.request.job) |job| job.id else "check";
        try self.runner.log.print("jig fleet: {s} on {s}: {s}\n", .{ id, task.request.target.name, state });
    }
};
