//! The command line of `jig fleet`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const Runner = @import("run.zig").Runner;
const ssh = @import("ssh.zig");
const parseZon = @import("../placement/repo.zig").parseZon;

pub const usage =
    \\usage: jig fleet check --fleet fleet.zon [--json]
    \\       jig fleet run --fleet fleet.zon --batch batch.zon --out <dir> [--json]
    \\
    \\Check the OS and tools on each SSH target, or run a batch and wait for it.
    \\Use a new or empty output directory for the job files and receipt.json.
    \\Progress goes to stderr. --json writes the checks or the receipt to stdout.
    \\Exit 0 for success, 1 for failed checks or jobs, 2 for usage, 125 for errors.
    \\
;

const Options = struct {
    fleet: ?[]const u8 = null,
    batch: ?[]const u8 = null,
    out: ?[]const u8 = null,
    json: bool = false,
};

fn parse(args: []const []const u8) error{Usage}!?Options {
    const eql = std.mem.eql;
    if (args.len == 0) return error.Usage;
    if (args.len == 1 and eql(u8, args[0], "help")) return null;
    const run = eql(u8, args[0], "run");
    const check = eql(u8, args[0], "check");
    if (args.len == 1 or (args.len == 2 and (run or check))) {
        const last = args[args.len - 1];
        if (eql(u8, last, "-h") or eql(u8, last, "--help")) return null;
    }
    if (!run and !check) return error.Usage;
    var opts: Options = .{};
    var rest = args[1..];
    while (rest.len != 0) {
        const arg = rest[0];
        rest = rest[1..];
        if (eql(u8, arg, "--json")) {
            if (opts.json) return error.Usage;
            opts.json = true;
            continue;
        }
        const dest = if (eql(u8, arg, "--fleet")) &opts.fleet else if (run and eql(u8, arg, "--batch")) &opts.batch else if (run and eql(u8, arg, "--out")) &opts.out else return error.Usage;
        if (dest.* != null or rest.len == 0 or rest[0].len == 0 or std.mem.startsWith(u8, rest[0], "--")) return error.Usage;
        dest.* = rest[0];
        rest = rest[1..];
    }
    if (opts.fleet == null or (run and (opts.batch == null or opts.out == null))) return error.Usage;
    return opts;
}

pub fn main(gpa: Allocator, arena: Allocator, io: Io, args: []const []const u8) !u8 {
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const runner: Runner = .{ .gpa = gpa, .arena = arena, .io = io, .transport = ssh.transport, .log = &stderr.interface };
    const code = perform(runner, args, &stdout.interface) catch |err| {
        if (err != error.InvalidZon) try runner.log.print("jig fleet: {t}\n", .{err});
        return 125;
    };
    try stdout.interface.flush();
    return code;
}

fn read(comptime T: type, runner: Runner, path: []const u8) !T {
    const source = try Io.Dir.cwd().readFileAllocOptions(runner.io, path, runner.arena, .limited(config.MAX_CONFIG_BYTES), .of(u8), 0);
    return parseZon(T, runner.gpa, runner.arena, source, path, runner.log);
}

/// The same command path for SSH and for tests with an in-memory transport.
pub fn perform(runner: Runner, args: []const []const u8, out: *Io.Writer) !u8 {
    const options = parse(args) catch {
        try runner.log.writeAll(usage);
        return 2;
    } orelse {
        try out.writeAll(usage);
        return 0;
    };
    const fleet = try read(config.Fleet, runner, options.fleet.?);
    var code: u8 = 0;
    if (options.batch) |file| {
        const batch = try read(config.Batch, runner, file);
        const report = try runner.run(fleet, batch, std.fs.path.dirname(file) orelse ".", options.out.?);
        for (report.jobs) |job| if (job.result.status != .passed) {
            code = 1;
        };
        if (options.json) try report.write(out) else try out.print("receipt {s}{s}receipt.json\n", .{ options.out.?, std.fs.path.sep_str });
    } else {
        const checks = try runner.check(fleet);
        for (checks) |check| {
            if (check.result.status != .passed) code = 1;
            if (options.json) continue;
            try out.print("{s} {t}", .{ check.host, check.result.status });
            if (check.probe) |probe| try out.print(" {t} zig={} git={}", .{ probe.os, probe.zig, probe.git });
            try out.writeByte('\n');
        }
        if (options.json) {
            try std.json.Stringify.value(.{ .targets = checks }, .{}, out);
            try out.writeByte('\n');
        }
    }
    return code;
}

test "fleet options are explicit, unique and specific to a command" {
    const testing = std.testing;
    try testing.expectEqual(null, try parse(&.{"--help"}));
    try testing.expectEqual(null, try parse(&.{ "run", "-h" }));
    for ([_][]const []const u8{
        &.{},                                              &.{"check"},                                 &.{ "check", "--fleet", "f", "--batch", "b" },
        &.{ "check", "--fleet", "f", "--json", "--json" }, &.{ "run", "--fleet", "f", "--batch", "b" }, &.{ "check", "--fleet", "--json" },
        &.{ "check", "--fleet", "f", "--fleet", "g" },     &.{ "run", "--fleet", "f", "--out", "o" },   &.{ "unknown", "--fleet", "f" },
    }) |args| try testing.expectError(error.Usage, parse(args));
}
