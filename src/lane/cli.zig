//! The command line of `jig lane`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const batch_ns = @import("batch.zig");
const config = @import("config.zig");
const manage = @import("manage.zig");
const place = @import("place.zig");
const placement_repo = @import("../placement/repo.zig");
const process = @import("process.zig");
const proto = @import("proto.zig");
const receipt = @import("receipt.zig");
const run_ns = @import("run.zig");
const target_ns = @import("target.zig");
const worker = @import("worker.zig");

const EXIT_USAGE: u8 = 2;

pub const usage =
    \\usage: jig lane run [options] [workspace] [target] -- <command...>
    \\       jig lane batch --batch <file> --out <dir> [--config <file>] [target]
    \\       jig lane check [--profile <name>] [--config <file>] [target]
    \\       jig lane reap <run id> [--lease <id>] [target]
    \\       jig lane list [--config <file>] [--root <dir>]
    \\       jig lane remove <name> [--force] [--config <file>] [--root <dir>]
    \\       jig lane reveal --key <file>
    \\
    \\Runs a command in a workspace of its own, with a temp directory next to it, and
    \\leaves a receipt. Exits like the command, or with 125 when the lane could not be
    \\made, a hook failed, a time limit was over, or the target cannot give the lane
    \\what it needs.
    \\
    \\  --profile <name>  a profile of jig.zon (default: the one it names)
    \\  --config <file>   instead of the jig.zon in or above the working directory
    \\  --root <dir>      where lanes are kept (default: .jig-lanes/<repo>, next to
    \\                    the main checkout)
    \\  --name <name>     name of the lane (default: the profile and a random number)
    \\
    \\Workspace, unless the profile says it all:
    \\
    \\  --base <ref>          a new worktree and branch from this commit (default: HEAD)
    \\  --in-place <dir>      a directory that exists
    \\  --stage <file>...     copies of these files, outside of any git repository
    \\  --pair <a> <b>...     copies of two files as A and B, or of more such pairs
    \\
    \\Target, which is this machine without any of these and without .runs_on:
    \\
    \\  --target <name>       a target of the targets file
    \\  --targets <file>      instead of $JIG_TARGETS or ~/.config/jig/targets.zon
    \\  --driver <argv>...    a program that speaks JIG1
    \\  --ssh <host>          jig lane _worker on this host
    \\
    \\  --timeout <sec>          stop the command after this time
    \\  --idle-timeout <sec>     stop it after this time without output
    \\  --workspace-ref <id>     files that outlive the lane, for the target to attach
    \\  --cache-ref <id>         the same for a cache
    \\  --max-stage-bytes <n>    most bytes to send to a target (default: 16 MiB)
    \\  --logs-only              write the output to files in the lane, and nowhere else
    \\
    \\batch runs the jobs of a file, and exits with 0 when all passed, 125 when one was
    \\refused, and otherwise 1. check asks a target whether it would take a lane. reap
    \\has it give back what is left of a run.
    \\
    \\  --batch <file>    the jobs
    \\  --out <dir>       new or empty, for the lanes and manifest.json
    \\
    \\  --force           remove a lane although its changes or commits are lost
    \\  --key <file>      the file that `jig lane run` named, which says what A and B are
    \\
;

const Command = union(enum) {
    help,
    run: Run,
    list: place.Place.Options,
    remove: Remove,
    reveal: []const u8,
    check: Run,
    reap: Reap,
    batch: Batch,

    const Run = struct { place: place.Place.Options, request: run_ns.Request };
    const Remove = struct { place: place.Place.Options, name: []const u8, force: bool };
    const Reap = struct { selector: target_ns.Selector, run_id: []const u8, lease_id: ?[]const u8 };
    const Batch = struct { config: ?[]const u8, selector: target_ns.Selector, file: []const u8, out: []const u8 };
};

const Options = struct {
    place: place.Place.Options = .{},
    profile: ?[]const u8 = null,
    name: ?[]const u8 = null,
    base: ?[]const u8 = null,
    in_place: ?[]const u8 = null,
    key: ?[]const u8 = null,
    selector: target_ns.Selector = .{},
    lease: ?[]const u8 = null,
    max_stage_bytes: ?[]const u8 = null,
    timeout: ?[]const u8 = null,
    idle_timeout: ?[]const u8 = null,
    workspace_ref: ?[]const u8 = null,
    cache_ref: ?[]const u8 = null,
    batch: ?[]const u8 = null,
    out: ?[]const u8 = null,
    logs_only: bool = false,
    force: bool = false,
    files: std.ArrayList([]const u8) = .empty,
    pairs: std.ArrayList([2][]const u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    command: ?[]const []const u8 = null,

    fn parse(arena: Allocator, args: []const []const u8) (Allocator.Error || error{Usage})!Options {
        var self: Options = .{};
        var rest = args;
        while (rest.len > 0) {
            const arg = rest[0];
            rest = rest[1..];
            if (std.mem.eql(u8, arg, "--")) {
                self.command = rest;
                break;
            } else if (std.mem.eql(u8, arg, "--force")) {
                self.force = true;
            } else if (std.mem.eql(u8, arg, "--logs-only")) {
                self.logs_only = true;
            } else if (std.mem.eql(u8, arg, "--driver")) {
                const start = rest;
                while (rest.len > 0 and !std.mem.startsWith(u8, rest[0], "--")) _ = try take(&rest);
                if (rest.len == start.len or self.selector.driver.len > 0) return error.Usage;
                self.selector.driver = start[0 .. start.len - rest.len];
            } else if (std.mem.eql(u8, arg, "--stage")) {
                const start = self.files.items.len;
                while (rest.len > 0 and !std.mem.startsWith(u8, rest[0], "--")) try self.files.append(arena, try take(&rest));
                if (self.files.items.len == start) return error.Usage;
            } else if (std.mem.eql(u8, arg, "--pair")) {
                // One option can have more than one pair.
                while (true) {
                    const first = try take(&rest);
                    const second = try take(&rest);
                    try self.pairs.append(arena, .{ first, second });
                    if (rest.len == 0 or std.mem.startsWith(u8, rest[0], "--")) break;
                }
            } else if (self.single(arg)) |to| {
                if (to.* != null) return error.Usage;
                to.* = try take(&rest);
            } else {
                if (std.mem.startsWith(u8, arg, "-")) return error.Usage;
                try self.names.append(arena, arg);
            }
        }
        return self;
    }

    fn single(self: *Options, arg: []const u8) ?*?[]const u8 {
        if (std.mem.eql(u8, arg, "--profile")) return &self.profile;
        if (std.mem.eql(u8, arg, "--config")) return &self.place.config;
        if (std.mem.eql(u8, arg, "--root")) return &self.place.root;
        if (std.mem.eql(u8, arg, "--name")) return &self.name;
        if (std.mem.eql(u8, arg, "--base")) return &self.base;
        if (std.mem.eql(u8, arg, "--in-place")) return &self.in_place;
        if (std.mem.eql(u8, arg, "--key")) return &self.key;
        if (std.mem.eql(u8, arg, "--target")) return &self.selector.name;
        if (std.mem.eql(u8, arg, "--targets")) return &self.selector.file;
        if (std.mem.eql(u8, arg, "--ssh")) return &self.selector.ssh;
        if (std.mem.eql(u8, arg, "--lease")) return &self.lease;
        if (std.mem.eql(u8, arg, "--max-stage-bytes")) return &self.max_stage_bytes;
        if (std.mem.eql(u8, arg, "--timeout")) return &self.timeout;
        if (std.mem.eql(u8, arg, "--idle-timeout")) return &self.idle_timeout;
        if (std.mem.eql(u8, arg, "--workspace-ref")) return &self.workspace_ref;
        if (std.mem.eql(u8, arg, "--cache-ref")) return &self.cache_ref;
        if (std.mem.eql(u8, arg, "--batch")) return &self.batch;
        if (std.mem.eql(u8, arg, "--out")) return &self.out;
        return null;
    }

    fn take(rest: *[]const []const u8) error{Usage}![]const u8 {
        if (rest.len == 0 or rest.*[0].len == 0 or std.mem.startsWith(u8, rest.*[0], "--")) return error.Usage;
        defer rest.* = rest.*[1..];
        return rest.*[0];
    }

    /// Whether an option was given that only `run` knows.
    fn isForRun(self: *const Options) bool {
        return self.name != null or self.base != null or self.in_place != null or
            self.files.items.len + self.pairs.items.len > 0 or self.command != null or self.logs_only or
            self.timeout != null or self.idle_timeout != null or self.max_stage_bytes != null;
    }

    fn isForBatch(self: *const Options) bool {
        return self.batch != null or self.out != null;
    }

    /// Whether an option was given that says something about a target.
    fn isForTarget(self: *const Options) bool {
        return self.selector.name != null or self.selector.file != null or self.selector.ssh != null or self.selector.driver.len > 0 or
            self.profile != null or self.lease != null or self.workspace_ref != null or self.cache_ref != null;
    }

    /// Whether more than one of them says which target it is.
    fn isAmbiguous(self: *const Options) bool {
        const direct = @as(u8, @intFromBool(self.selector.ssh != null)) + @intFromBool(self.selector.driver.len > 0);
        return direct > 1 or (direct == 1 and (self.selector.name != null or self.selector.file != null));
    }

    fn number(Int: type, text: ?[]const u8) error{Usage}!?Int {
        const digits = text orelse return null;
        for (digits) |c| if (!std.ascii.isDigit(c)) return error.Usage;
        return std.fmt.parseInt(Int, digits, 10) catch error.Usage;
    }

    fn seconds(text: ?[]const u8) error{Usage}!?u32 {
        const value = try number(u32, text) orelse return null;
        return if (config.isTimeout(value)) value else error.Usage;
    }

    fn isForPlace(self: *const Options) bool {
        return self.place.config != null or self.place.root != null;
    }
};

/// `args` start after `jig lane`.
fn parse(arena: Allocator, args: []const []const u8) (Allocator.Error || error{Usage})!Command {
    if (args.len == 0) return error.Usage;
    if (args.len <= 2) for ([_][]const u8{ "--help", "-h" }) |name| {
        if (std.mem.eql(u8, args[args.len - 1], name)) return .help;
    };
    // A lane can have this name, so it is no option of a command.
    if (args.len == 1 and std.mem.eql(u8, args[0], "help")) return .help;
    const options: Options = try .parse(arena, args[1..]);
    const names = options.names.items;
    if (options.isAmbiguous()) return error.Usage;
    if (std.mem.eql(u8, args[0], "run")) {
        const command = options.command orelse return error.Usage;
        if (command.len == 0 or command[0].len == 0 or names.len > 0 or options.key != null or options.force or options.lease != null or options.isForBatch()) return error.Usage;
        const has_files = options.files.items.len + options.pairs.items.len > 0;
        const kinds = @as(u8, @intFromBool(options.base != null)) + @intFromBool(options.in_place != null) + @intFromBool(has_files);
        if (kinds > 1) return error.Usage;
        return .{ .run = .{ .place = options.place, .request = .{
            .profile = options.profile,
            .name = options.name,
            .mode = if (options.base != null) .git_worktree else if (options.in_place != null) .in_place else if (has_files) .staged_files else null,
            .base = options.base,
            .in_place = options.in_place,
            .files = options.files.items,
            .pairs = options.pairs.items,
            .selector = options.selector,
            .limits = .{ .timeout_s = try Options.seconds(options.timeout), .idle_timeout_s = try Options.seconds(options.idle_timeout) },
            .workspace_ref = options.workspace_ref,
            .cache_ref = options.cache_ref,
            .max_stage_bytes = try Options.number(u64, options.max_stage_bytes) orelse proto.DEFAULT_STAGE_BYTES,
            .logs_only = options.logs_only,
            .command = command,
        } } };
    }
    if (options.isForRun()) return error.Usage;
    if (std.mem.eql(u8, args[0], "batch")) {
        if (names.len > 0 or options.key != null or options.force or options.place.root != null or options.lease != null or
            options.profile != null or options.workspace_ref != null or options.cache_ref != null) return error.Usage;
        return .{ .batch = .{
            .config = options.place.config,
            .selector = options.selector,
            .file = options.batch orelse return error.Usage,
            .out = options.out orelse return error.Usage,
        } };
    }
    if (options.isForBatch()) return error.Usage;
    if (std.mem.eql(u8, args[0], "check")) {
        if (names.len > 0 or options.key != null or options.force or options.lease != null) return error.Usage;
        return .{ .check = .{ .place = options.place, .request = .{
            .profile = options.profile,
            .selector = options.selector,
            .workspace_ref = options.workspace_ref,
            .cache_ref = options.cache_ref,
            .command = &.{},
        } } };
    }
    if (std.mem.eql(u8, args[0], "reap")) {
        if (names.len != 1 or options.key != null or options.force or options.isForPlace() or
            options.profile != null or options.workspace_ref != null or options.cache_ref != null) return error.Usage;
        return .{ .reap = .{ .selector = options.selector, .run_id = names[0], .lease_id = options.lease } };
    }
    if (options.isForTarget()) return error.Usage;
    if (std.mem.eql(u8, args[0], "list")) {
        if (names.len > 0 or options.key != null or options.force) return error.Usage;
        return .{ .list = options.place };
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (names.len != 1 or options.key != null) return error.Usage;
        return .{ .remove = .{ .place = options.place, .name = names[0], .force = options.force } };
    }
    if (std.mem.eql(u8, args[0], "reveal")) {
        if (names.len > 0 or options.force or options.isForPlace()) return error.Usage;
        return .{ .reveal = options.key orelse return error.Usage };
    }
    return error.Usage;
}

/// Not in the usage, because a driver starts the one, and the other is for whoever
/// writes a driver.
fn hidden(arena: Allocator, io: Io, environ: *Environ.Map, args: []const []const u8, log: *Io.Writer) !?u8 {
    if (args.len == 0) return null;
    const is_worker = args.len == 1 and std.mem.eql(u8, args[0], worker.command);
    if (!is_worker and !(args.len <= 2 and std.mem.eql(u8, args[0], "_dump"))) return null;
    const result = if (is_worker) worker.main(arena, io, environ) else dump(arena, io, if (args.len == 2) args[1] else null);
    return result catch |err| {
        try log.print("jig lane {s}: {t}\n", .{ args[0], err });
        return receipt.EXIT_LANE;
    };
}

/// Prints the frames of a `JIG1` stream from a file or from stdin.
fn dump(arena: Allocator, io: Io, name: ?[]const u8) !u8 {
    const file = if (name) |sub_path| try Io.Dir.cwd().openFile(io, sub_path, .{}) else Io.File.stdin();
    defer if (name != null) file.close(io);
    var input = file.readerStreaming(io, try arena.alloc(u8, 16 * 1024));
    var output = Io.File.stdout().writerStreaming(io, try arena.alloc(u8, 4096));
    const result = proto.dump(&input.interface, try arena.create([proto.MAX_CONTROL_BYTES]u8), &output.interface);
    // What came before a bad frame says where it is.
    try output.interface.flush();
    try result;
    return 0;
}

/// Runs `jig lane` and returns its exit code. `args` start after `lane`.
pub fn main(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, args: []const []const u8) !u8 {
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const log = &stderr.interface;
    if (try hidden(arena, io, environ, args, log)) |code| return code;
    var command = parse(arena, args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => {
            try log.writeAll(usage);
            return EXIT_USAGE;
        },
    };
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    const code = perform(gpa, arena, io, environ, &command, out, log) catch |err| code: {
        if (err != error.Reported) try log.print("jig lane: {t}\n", .{err});
        break :code receipt.EXIT_LANE;
    };
    try out.flush();
    return code;
}

fn perform(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, command: *const Command, out: *Io.Writer, log: *Io.Writer) !u8 {
    switch (command.*) {
        .help => try out.writeAll(usage),
        .run => |*request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, request.place);
            return run_ns.run(&owner, &request.request);
        },
        .list => |options| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, options);
            try manage.list(&owner, out);
        },
        .remove => |request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, request.place);
            try manage.remove(&owner, request.name, request.force, out);
        },
        .reveal => |file| try manage.reveal(arena, io, file, out, log),
        .check => |*request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, request.place);
            return run_ns.check(&owner, &request.request, out);
        },
        .reap => |*request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, .{});
            return run_ns.reap(&owner, &request.selector, request.run_id, request.lease_id, out);
        },
        .batch => |*request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, .{ .config = request.config, .root = request.out });
            return batch(&owner, request, out);
        },
    }
    return 0;
}

fn batch(owner: *const place.Place, request: *const Command.Batch, out: *Io.Writer) !u8 {
    const arena = owner.arena;
    const source = Io.Dir.cwd().readFileAllocOptions(owner.io, request.file, arena, .limited(placement_repo.MAX_TEXT_BYTES), .of(u8), 0) catch |err|
        return owner.fail("cannot read {s}: {t}", .{ request.file, err });
    const jobs = placement_repo.parseZon(batch_ns.Batch, owner.gpa, arena, source, request.file, owner.log) catch |err| return if (err == error.InvalidZon) error.Reported else err;
    const options: []const []const u8 = if (request.config) |file| &.{ "--config", file } else &.{};
    const manifest = try batch_ns.run(owner, &jobs, &request.selector, options);
    try out.print("{s}{s}{s}\n", .{ owner.root, std.fs.path.sep_str, batch_ns.manifest_name });
    return manifest.exitCode();
}

const testing = std.testing;

test "commands are parsed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = (try parse(arena, &.{ "run", "--", "zig", "build", "--base", "--" })).run.request;
    try testing.expectEqual(null, plain.mode);
    try testing.expectEqual(4, plain.command.len);
    const worktree = (try parse(arena, &.{ "run", "--profile", "p", "--config", "c", "--root", "r", "--name", "n", "--base", "main", "--", "x" })).run;
    try testing.expectEqual(.git_worktree, worktree.request.mode);
    try testing.expectEqualStrings("main", worktree.request.base.?);
    try testing.expectEqualStrings("r", worktree.place.root.?);
    try testing.expectEqual(.in_place, (try parse(arena, &.{ "run", "--in-place", ".", "--", "x" })).run.request.mode);
    const staged = (try parse(arena, &.{ "run", "--stage", "a", "b", "--pair", "c", "d", "e", "f", "--stage", "g", "--", "x" })).run.request;
    try testing.expectEqual(.staged_files, staged.mode);
    try testing.expectEqual(3, staged.files.len);
    try testing.expectEqualStrings("f", staged.pairs[1][1]);
    try testing.expectEqual(.list, std.meta.activeTag(try parse(arena, &.{"list"})));
    try testing.expect((try parse(arena, &.{ "remove", "n", "--force" })).remove.force);
    try testing.expect(!(try parse(arena, &.{ "remove", "n" })).remove.force);
    const far = (try parse(arena, &.{ "run", "--driver", "d", "-x", "--timeout", "5", "--idle-timeout", "2", "--workspace-ref", "w", "--cache-ref", "c", "--max-stage-bytes", "9", "--", "x" })).run.request;
    try testing.expectEqualStrings("-x", far.selector.driver[1]);
    try testing.expectEqual(process.Limits{ .timeout_s = 5, .idle_timeout_s = 2 }, far.limits);
    try testing.expectEqualStrings("w", far.workspace_ref.?);
    try testing.expectEqual(9, far.max_stage_bytes);
    try testing.expectEqualStrings("h", (try parse(arena, &.{ "check", "--ssh", "h" })).check.request.selector.ssh.?);
    try testing.expectEqualStrings("l", (try parse(arena, &.{ "reap", "r", "--target", "t", "--lease", "l" })).reap.lease_id.?);
    try testing.expectEqualStrings("o", (try parse(arena, &.{ "batch", "--out", "o", "--batch", "b", "--targets", "t" })).batch.out);
    try testing.expectEqualStrings("k", (try parse(arena, &.{ "reveal", "--key", "k" })).reveal);
    try testing.expectEqualStrings("help", (try parse(arena, &.{ "remove", "help" })).remove.name);
    try testing.expect((try parse(arena, &.{ "remove", "help", "--force" })).remove.force);
    for ([_][]const []const u8{ &.{"help"}, &.{"--help"}, &.{ "run", "--help" }, &.{ "remove", "-h" } }) |args| try testing.expectEqual(.help, std.meta.activeTag(try parse(arena, args)));
}

test "anything else is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const []const u8{
        &.{},                                                     &.{"other"},                                            &.{"run"},
        &.{ "run", "zig" },                                       &.{ "run", "--" },                                      &.{ "run", "x", "--", "y" },
        &.{ "run", "--stage", "--", "x" },                        &.{ "run", "--pair", "a", "b", "c", "--", "x" },        &.{ "run", "--name", "--", "x" },
        &.{ "run", "--name", "a", "--name", "b", "--" },          &.{ "run", "--force", "--", "x" },                      &.{ "run", "--shell", "x", "--", "y" },
        &.{ "run", "--base", "a", "--in-place", "b", "--", "x" }, &.{ "run", "--base", "a", "--stage", "b", "--", "x" },  &.{ "list", "a" },
        &.{ "list", "--force" },                                  &.{"remove"},                                           &.{ "remove", "a", "b" },
        &.{ "remove", "a", "--profile", "b" },                    &.{"reveal"},                                           &.{ "reveal", "k" },
        &.{ "reveal", "--key", "k", "--root", "r" },              &.{ "run", "--runtime", "vm", "--", "x" },              &.{ "run", "--timeout", "0", "--", "x" },
        &.{ "run", "--timeout", "+5", "--", "x" },                &.{ "run", "--driver", "--", "x" },                     &.{ "run", "--ssh", "a", "--target", "b", "--", "x" },
        &.{ "run", "--ssh", "a", "--driver", "b", "--", "x" },    &.{ "run", "--max-stage-bytes", "x", "--", "x" },       &.{ "run", "--lease", "a", "--", "x" },
        &.{ "list", "--target", "a" },                            &.{ "check", "--batch", "b" },                          &.{ "check", "x" },
        &.{"reap"},                                               &.{ "reap", "a", "--profile", "b" },                    &.{ "batch", "--batch", "b" },
        &.{ "batch", "--out", "o" },                              &.{ "batch", "--batch", "b", "--out", "o", "--", "x" }, &.{ "_worker", "x" },
    }) |args| try testing.expectError(error.Usage, parse(arena_state.allocator(), args));
}
