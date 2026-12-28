//! Fleet and batch files. Routes are decided before starting any worker.

const std = @import("std");
const isName = @import("../lane/config.zig").isName;
const eql = std.mem.eql;

pub const MAX_CONFIG_BYTES = 1024 * 1024;
pub const MAX_TARGETS = 64;
pub const MAX_JOBS = 256;
pub const MAX_PARALLEL = 16;
pub const MAX_TAGS = 32;
pub const MAX_HOST_BYTES = 255;
pub const MAX_PATH_BYTES = 1024;
pub const MAX_INPUTS = 64;
pub const MAX_ARGS = 128;
pub const MAX_COMMAND_BYTES = 16 * 1024;
pub const MAX_TIMEOUT_S = 24 * 60 * 60;

pub const Os = enum { linux, windows, macos };
pub const Mode = enum { inline_review, command };

pub const Target = struct {
    name: []const u8,
    ssh_host: []const u8,
    os: Os,
    tags: []const []const u8 = &.{},
    max_jobs: u8 = 1,
    remote_dir: []const u8,

    fn matches(self: Target, job: Job) bool {
        if (job.host) |host| return eql(u8, self.name, host);
        for (self.tags) |tag| if (eql(u8, tag, job.tag.?)) return true;
        return false;
    }
};

pub const Fleet = struct {
    targets: []const Target,

    pub fn validate(self: Fleet) !void {
        if (self.targets.len == 0 or self.targets.len > MAX_TARGETS) return error.InvalidTargetCount;
        for (self.targets, 0..) |target, i| {
            if (!isName(target.name)) return error.InvalidTargetName;
            if (!validHost(target.ssh_host)) return error.InvalidSshHost;
            if (!validPath(target.remote_dir)) return error.InvalidRemoteDir;
            if (target.max_jobs == 0 or target.max_jobs > MAX_PARALLEL) return error.InvalidMaxJobs;
            for (self.targets[0..i]) |other| {
                if (std.ascii.eqlIgnoreCase(other.name, target.name) or
                    std.ascii.eqlIgnoreCase(other.ssh_host, target.ssh_host)) return error.DuplicateTarget;
            }
            if (target.tags.len > MAX_TAGS) return error.TooManyTags;
            for (target.tags, 0..) |tag, j| {
                if (!isName(tag)) return error.InvalidTag;
                for (target.tags[0..j]) |other| if (eql(u8, tag, other)) return error.DuplicateTag;
            }
        }
    }
};

pub const Job = struct {
    id: []const u8,
    host: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    mode: Mode,
    prompt_file: ?[]const u8 = null,
    inputs: []const []const u8 = &.{},
    /// A program and its arguments, including the reader for inline reviews.
    command: []const []const u8,
    timeout_s: u32 = 600,
    idle_timeout_s: u32 = 120,

    fn validate(job: Job) !void {
        if (!isName(job.id)) return error.InvalidJobId;
        if ((job.host == null) == (job.tag == null)) return error.ExpectedHostOrTag;
        if (!isName(job.host orelse job.tag.?)) return error.InvalidSelector;
        for ([_]u32{ job.timeout_s, job.idle_timeout_s }) |seconds| {
            if (seconds == 0 or seconds > MAX_TIMEOUT_S) return error.InvalidTimeout;
        }
        if (job.command.len == 0 or job.command.len > MAX_ARGS or
            std.mem.trim(u8, job.command[0], " \t\r\n").len == 0) return error.InvalidCommand;
        var bytes: usize = 0;
        for (job.command) |arg| {
            if (arg.len > MAX_COMMAND_BYTES - bytes or std.mem.findScalar(u8, arg, 0) != null or
                !std.unicode.utf8ValidateSlice(arg)) return error.InvalidCommand;
            bytes += arg.len;
        }
        switch (job.mode) {
            .command => if (job.prompt_file != null or job.inputs.len != 0) return error.UnexpectedInputs,
            .inline_review => {
                if (!localFile(job.prompt_file orelse return error.MissingPrompt)) return error.InvalidPromptPath;
                if (job.inputs.len > MAX_INPUTS) return error.TooManyInputs;
                for (job.inputs, 0..) |input, i| {
                    if (!localFile(input)) return error.InvalidInputPath;
                    for (job.inputs[0..i]) |other| if (eql(u8, input, other)) return error.DuplicateInput;
                }
            },
        }
    }
};

pub const Batch = struct {
    jobs: []const Job,

    /// Charge each tag job to the least loaded matching target, in units
    /// of its capacity. Ties follow fleet order, never completion order.
    pub fn route(self: Batch, fleet: Fleet, indices: []usize) !void {
        try fleet.validate();
        if (self.jobs.len == 0 or self.jobs.len > MAX_JOBS) return error.InvalidJobCount;
        std.debug.assert(indices.len >= self.jobs.len);
        var assigned: [MAX_TARGETS]usize = @splat(0);
        for (self.jobs, 0..) |job, i| {
            try job.validate();
            for (self.jobs[0..i]) |other| if (std.ascii.eqlIgnoreCase(job.id, other.id)) return error.DuplicateJobId;
            var best: ?usize = null;
            for (fleet.targets, 0..) |target, j| {
                if (!target.matches(job)) continue;
                if (best) |k| {
                    if (assigned[j] * fleet.targets[k].max_jobs >= assigned[k] * target.max_jobs) continue;
                }
                best = j;
            }
            indices[i] = best orelse return error.NoMatchingTarget;
            assigned[indices[i]] += 1;
        }
    }
};

fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > MAX_HOST_BYTES) return false;
    var parts = std.mem.splitScalar(u8, host, '@');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 2 or part.len == 0 or part[0] == '-') return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-:", c) == null) return false;
    }
    return true;
}

fn validPath(path: []const u8) bool {
    if (path.len > MAX_PATH_BYTES or std.mem.trim(u8, path, " ").len == 0 or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn localFile(path: []const u8) bool {
    if (!validPath(path) or std.mem.findAny(u8, path, ":\\") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eql(u8, part, "..") or eql(u8, part, ".")) return false;
    }
    return true;
}

const testing = std.testing;
const worker: Target = .{ .name = "worker-a", .ssh_host = "worker-a", .os = .linux, .remote_dir = ".", .tags = &.{"build"} };
const command: Job = .{ .id = "compile", .host = "worker-a", .mode = .command, .command = &.{ "zig", "version" } };

test "ZON rejects unknown fields, bad types, missing commands and unknown enums" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][:0]const u8{
        \\.{ .jobs = .{}, .env = .{} }
        ,
        \\.{ .jobs = .{.{ .id = "x", .mode = .command, .command = "echo ok" }} }
        ,
        \\.{ .jobs = .{.{ .id = "x", .mode = .command }} }
        ,
        \\.{ .jobs = .{.{ .id = "x", .mode = .shell, .command = .{"echo"} }} }
        ,
        \\.{ .jobs = .{.{ .id = "x", .mode = .command, .command = .{"echo"}, .timeout_s = -1 }} }
        ,
    }) |source| {
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        try testing.expectError(error.ParseZon, std.zon.parse.fromSlice(Batch, .{
            .gpa = testing.allocator,
            .arena = arena.allocator(),
            .source = source,
            .diagnostics = &diagnostics,
        }));
    }
}

test "fleet rejects ambiguous targets, bad SSH aliases and capacity outside its bounds" {
    try testing.expectError(error.InvalidTargetCount, (Fleet{ .targets = &.{} }).validate());
    try testing.expectError(error.DuplicateTarget, (Fleet{ .targets = &.{ worker, worker } }).validate());
    var target = worker;
    const fleet: Fleet = .{ .targets = (&target)[0..1] };
    for ([_][]const u8{ "", "-V", "a\nb", "worker;echo", "@worker", "user@", "a@b@c" }) |host| {
        target.ssh_host = host;
        try testing.expectError(error.InvalidSshHost, fleet.validate());
    }
    target.ssh_host = "worker-a.example.invalid";
    try fleet.validate();
    target.tags = &.{ "build", "build" };
    try testing.expectError(error.DuplicateTag, fleet.validate());
    target.tags = &.{};
    for ([_]u8{ 0, MAX_PARALLEL + 1 }) |limit| {
        target.max_jobs = limit;
        try testing.expectError(error.InvalidMaxJobs, fleet.validate());
    }
}

test "a job has one route, a portable output name and inputs only in review mode" {
    var job = command;
    job.host = null;
    try testing.expectError(error.ExpectedHostOrTag, job.validate());
    job.host = worker.name;
    job.tag = "build";
    try testing.expectError(error.ExpectedHostOrTag, job.validate());
    job.tag = null;
    for ([_][]const u8{ "", "a/b", "..", "nul", "A\nb" }) |id| {
        job.id = id;
        try testing.expectError(error.InvalidJobId, job.validate());
    }
    job = command;
    job.command = &.{"x\x00y"};
    try testing.expectError(error.InvalidCommand, job.validate());
    job = command;
    job.timeout_s = 0;
    try testing.expectError(error.InvalidTimeout, job.validate());
    job = command;
    job.idle_timeout_s = MAX_TIMEOUT_S + 1;
    try testing.expectError(error.InvalidTimeout, job.validate());
    job = command;
    job.inputs = &.{"input"};
    try testing.expectError(error.UnexpectedInputs, job.validate());
    job.mode = .inline_review;
    try testing.expectError(error.MissingPrompt, job.validate());
    for ([_][]const u8{ "../prompt", "a/../b", "/absolute", "a\\b", "a//b" }) |path| {
        job.prompt_file = path;
        try testing.expectError(error.InvalidPromptPath, job.validate());
    }
    job.prompt_file = "notes/prompt";
    job.inputs = &.{ "a", "a" };
    try testing.expectError(error.DuplicateInput, job.validate());
}

test "host pinning and weighted tag routes are stable, unknown routes and duplicate ids fail" {
    var other = worker;
    other.name = "worker-b";
    other.ssh_host = "worker-b";
    other.max_jobs = 2;
    const fleet: Fleet = .{ .targets = &.{ worker, other } };
    var jobs: [4]Job = @splat(command);
    for (&jobs, [_][]const u8{ "a", "b", "c", "d" }) |*job, id| {
        job.id = id;
        job.host = null;
        job.tag = "build";
    }
    jobs[0].host = worker.name;
    jobs[0].tag = null;
    const batch: Batch = .{ .jobs = &jobs };
    var indices: [jobs.len]usize = undefined;
    try batch.route(fleet, &indices);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 1, 0 }, &indices);
    jobs[3].id = "A";
    try testing.expectError(error.DuplicateJobId, batch.route(fleet, &indices));
    jobs[3].id = "d";
    jobs[3].tag = "missing";
    try testing.expectError(error.NoMatchingTarget, batch.route(fleet, &indices));
    jobs[0].host = "missing";
    try testing.expectError(error.NoMatchingTarget, batch.route(fleet, &indices));
}
