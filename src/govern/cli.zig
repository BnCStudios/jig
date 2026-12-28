//! The command line of `jig govern`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const child = @import("child.zig");
const policy = @import("policy.zig");
const Probe = @import("probe.zig").Probe;
const run_ns = @import("run.zig");

const EXIT_USAGE: u8 = 2;

pub const usage =
    \\usage: jig govern [options] -- <command...>
    \\       jig govern status [--dir <dir>]
    \\
    \\Runs a command when it is its turn, so that all commands under jig govern
    \\together stay below one number of jobs and leave some memory free. Exits like the
    \\command, or with 125 when the command was not started.
    \\
    \\  --jobs <n>          jobs that the command will use (default: all of them). It
    \\                      finds them in JIG_GOVERN_JOBS, and has to keep to them
    \\  --memory <size>     memory that the command will need, such as 512M or 4G
    \\  --wait <time>       longest time to wait, such as 90s, 10m or 2h (default: 30m)
    \\  --max-jobs <n>      jobs of all commands together (default: the processors)
    \\  --keep-free <size>  memory that has to stay free (default: 1G with --memory,
    \\                      or else no limit)
    \\  --dir <dir>         where the commands meet, on this host only (default:
    \\                      JIG_GOVERN_DIR, or a directory in the cache of the user)
    \\
    \\Limits for everybody are in govern.zon in that directory, for example
    \\.{ .jobs = 8, .keep_free = "4G" }, and options can only make them stricter.
    \\
;

const Command = union(enum) {
    help,
    status: ?[]const u8,
    run: run_ns.Options,
};

/// `args` start after `jig govern`.
fn parse(args: []const []const u8) error{Usage}!Command {
    if (args.len == 0) return error.Usage;
    const is_status = std.mem.eql(u8, args[0], "status");
    var rest = if (is_status) args[1..] else args;
    var options: run_ns.Options = .{ .command = &.{} };
    var wait_ms: ?u64 = null;
    while (rest.len > 0) {
        const name = rest[0];
        if (std.mem.eql(u8, name, "--")) {
            options.command = rest[1..];
            if (is_status or options.command.len == 0 or options.command[0].len == 0) return error.Usage;
            options.wait_ms = wait_ms orelse options.wait_ms;
            return .{ .run = options };
        }
        if (rest.len == 1) {
            for ([_][]const u8{ "--help", "-h" }) |help| if (std.mem.eql(u8, name, help)) return .help;
            return error.Usage;
        }
        const value = rest[1];
        rest = rest[2..];
        if (std.mem.eql(u8, name, "--dir")) {
            if (value.len == 0) return error.Usage;
            try once([]const u8, &options.dir, value);
        } else if (is_status) {
            return error.Usage;
        } else if (std.mem.eql(u8, name, "--jobs")) {
            try once(u32, &options.jobs, policy.parseJobs(value));
        } else if (std.mem.eql(u8, name, "--memory")) {
            try once(u64, &options.memory, policy.parseSize(value));
        } else if (std.mem.eql(u8, name, "--max-jobs")) {
            try once(u32, &options.limits.max_jobs, policy.parseJobs(value));
        } else if (std.mem.eql(u8, name, "--keep-free")) {
            try once(u64, &options.limits.keep_free, policy.parseSize(value));
        } else if (std.mem.eql(u8, name, "--wait")) {
            try once(u64, &wait_ms, policy.parseDuration(value));
        } else return error.Usage;
    }
    return if (is_status) .{ .status = options.dir } else error.Usage;
}

fn once(comptime T: type, to: *?T, value: ?T) error{Usage}!void {
    if (to.* != null) return error.Usage;
    to.* = value orelse return error.Usage;
}

/// Runs `jig govern` and returns its exit code. `args` start after `govern`.
pub fn main(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, args: []const []const u8, probe: Probe) !u8 {
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const log = &stderr.interface;
    if (args.len > 0 and std.mem.eql(u8, args[0], child.guard_option)) {
        const code = child.guard(io, environ, args[1..], log) catch |err| code: {
            try log.print("jig govern: {t}\n", .{err});
            break :code run_ns.EXIT_GOVERN;
        };
        if (code) |own| return own;
    }
    const command = parse(args) catch {
        try log.writeAll(usage);
        return EXIT_USAGE;
    };
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    const context: run_ns.Context = .{ .gpa = gpa, .arena = arena, .io = io, .environ = environ, .log = log, .probe = probe };
    const code = perform(&context, &command, out) catch |err| code: {
        if (err != error.Reported) try log.print("jig govern: {t}\n", .{err});
        break :code run_ns.EXIT_GOVERN;
    };
    try out.flush();
    return code;
}

fn perform(context: *const run_ns.Context, command: *const Command, out: *Io.Writer) !u8 {
    switch (command.*) {
        .help => try out.writeAll(usage),
        .status => |dir| try run_ns.status(context, dir, out),
        .run => |*options| return run_ns.run(context, options),
    }
    return 0;
}

const testing = std.testing;

test "commands are parsed" {
    const plain = (try parse(&.{ "--", "zig", "build", "--jobs", "--" })).run;
    try testing.expectEqual(4, plain.command.len);
    try testing.expectEqual(null, plain.jobs);
    try testing.expectEqual(run_ns.DEFAULT_WAIT_MS, plain.wait_ms);
    const full = (try parse(&.{ "--jobs", "2", "--memory", "4G", "--wait", "90s", "--max-jobs", "8", "--keep-free", "512M", "--dir", "d", "--", "x" })).run;
    try testing.expectEqual(2, full.jobs);
    try testing.expectEqual(4 << 30, full.memory);
    try testing.expectEqual(90_000, full.wait_ms);
    try testing.expectEqual(8, full.limits.max_jobs);
    try testing.expectEqual(512 << 20, full.limits.keep_free);
    try testing.expectEqualStrings("d", full.dir.?);
    try testing.expectEqual(0, (try parse(&.{ "--wait", "0s", "--", "x" })).run.wait_ms);
    try testing.expectEqual(null, (try parse(&.{"status"})).status);
    try testing.expectEqualStrings("d", (try parse(&.{ "status", "--dir", "d" })).status.?);
    for ([_][]const []const u8{ &.{"--help"}, &.{"-h"}, &.{ "status", "--help" } }) |args| try testing.expectEqual(.help, std.meta.activeTag(try parse(args)));
    // After `--`, everything belongs to the command.
    try testing.expectEqualStrings("status", (try parse(&.{ "--", "status" })).run.command[0]);
}

test "anything else is an error" {
    for ([_][]const []const u8{
        &.{},                               &.{"--"},                                      &.{ "--", "" },
        &.{"zig"},                          &.{ "zig", "build" },                          &.{ "--jobs", "2" },
        &.{ "--jobs", "--", "x" },          &.{ "--jobs", "0", "--", "x" },                &.{ "--memory", "4", "--", "x" },
        &.{ "--wait", "169h", "--", "x" },  &.{ "--wait", "forever", "--", "x" },          &.{ "--dir", "", "--", "x" },
        &.{ "--other", "1", "--", "x" },    &.{ "--jobs", "1", "--jobs", "1", "--", "x" }, &.{ "status", "--jobs", "1" },
        &.{ "status", "x" },                &.{ "status", "--", "x" },                     &.{ "--wait", "1s", "--wait", "1s", "--", "x" },
        &.{ "--guard", "1", "none", "--" },
    }) |args| try testing.expectError(error.Usage, parse(args));
}
