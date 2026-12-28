//! The program `gate`, see `root.zig`.
//!
//! Exit codes: 0 when the claim is proved, 1 when it is not, 2 when the arguments
//! could not be used or the compiler gave no answer. Only 0 is a pass.

const std = @import("std");
const builtin = @import("builtin");
const compiler_ns = @import("compiler");
const gate = @import("root.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Environ = std.process.Environ;
const Io = std.Io;
const leak = gate.leak;
const repro = gate.repro;

const DEFAULT_TIMEOUT_S: u32 = 900;
const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const usage =
    \\usage: gate leak-control [--zig ZIG] [--timeout S] BOUNDARY...
    \\       gate repro-check --receipt FILE [options] [-- ZIG_BUILD_ARG...]
    \\
    \\leak-control compiles fixtures that must fail, each with the error it names.
    \\A BOUNDARY is
    \\
    \\  --boundary NAME         starts it
    \\  --target TRIPLE         default: wasm32-freestanding; `native` for this machine
    \\  --import NAME FILE      a module that the control and the cases can import
    \\  --control FILE          the module without the forbidden use; must compile
    \\  --case NAME FILE ERROR  must fail with an error whose message contains ERROR
    \\
    \\repro-check runs `zig build` twice from nothing and compares every output.
    \\
    \\  --receipt FILE          written after a pass, and deleted before anything else
    \\  --project DIR           default: .
    \\  --work DIR              for the builds (default: .zig-cache/gate of the project)
    \\  --target TRIPLE         passed on as -Dtarget
    \\  --optimize MODE         passed on as -Doptimize
    \\  --paths same|different  whether both builds use the same path (default: same)
    \\  --global-cache shared|fresh
    \\                          fresh also builds compiler_rt and fetches packages twice
    \\
    \\  --zig ZIG               default: zig
    \\  --timeout S             seconds for each run of the compiler (default: 900)
    \\  --help                  show this message
    \\
;

const LeakArguments = struct { boundaries: []const leak.Boundary };

const ReproArguments = struct {
    receipt: []const u8,
    project: []const u8 = ".",
    work: ?[]const u8 = null,
    target: ?[]const u8 = null,
    optimize: ?[]const u8 = null,
    paths: repro.Paths = .same,
    global_cache: repro.GlobalCache = .shared,
    args: []const []const u8 = &.{},
};

const Arguments = struct {
    zig: []const u8 = "zig",
    timeout_s: u32 = DEFAULT_TIMEOUT_S,
    command: union(enum) { help, leak_control: LeakArguments, repro_check: ReproArguments } = .help,
};

const Parser = struct {
    arena: Allocator,
    args: []const []const u8,
    index: usize = 0,
    result: Arguments = .{},
    /// What is wrong, once `error.Usage` was returned.
    problem: []const u8 = "",

    const Error = Allocator.Error || error{Usage};

    fn fail(self: *Parser, comptime format: []const u8, args: anytype) Error {
        self.problem = try self.arena.print(format, args);
        return error.Usage;
    }

    fn next(self: *Parser) ?[]const u8 {
        if (self.index == self.args.len) return null;
        defer self.index += 1;
        return self.args[self.index];
    }

    fn value(self: *Parser, option: []const u8) Error![]const u8 {
        const arg = self.next() orelse return self.fail("{s} needs a value", .{option});
        if (arg.len == 0) return self.fail("a value of {s} is empty", .{option});
        return arg;
    }

    fn choice(self: *Parser, comptime T: type, option: []const u8) Error!T {
        const text = try self.value(option);
        return std.meta.stringToEnum(T, text) orelse self.fail("{s} cannot be '{s}'", .{ option, text });
    }

    fn parse(self: *Parser) Error!Arguments {
        const command = self.next() orelse return self.fail("name a command", .{});
        for (self.args) |arg| {
            if (std.mem.eql(u8, arg, "--")) break;
            if (std.mem.eql(u8, arg, "--help")) return self.result;
        }
        if (std.mem.eql(u8, command, "leak-control")) {
            self.result.command = .{ .leak_control = try self.leakControl() };
        } else if (std.mem.eql(u8, command, "repro-check")) {
            self.result.command = .{ .repro_check = try self.reproCheck() };
        } else return self.fail("there is no command '{s}'", .{command});
        return self.result;
    }

    fn common(self: *Parser, arg: []const u8) Error!void {
        if (std.mem.eql(u8, arg, "--zig")) {
            self.result.zig = try self.value(arg);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const text = try self.value(arg);
            self.result.timeout_s = std.fmt.parseInt(u32, text, 10) catch 0;
            if (self.result.timeout_s == 0) return self.fail("--timeout cannot be '{s}'", .{text});
        } else return self.fail("'{s}' is not expected here", .{arg});
    }

    fn leakControl(self: *Parser) Error!LeakArguments {
        const Draft = struct {
            name: []const u8,
            target: ?[]const u8 = null,
            control: ?[]const u8 = null,
            imports: std.ArrayList(leak.Import) = .empty,
            cases: std.ArrayList(leak.Case) = .empty,
        };
        var drafts: std.ArrayList(Draft) = .empty;
        while (self.next()) |arg| {
            if (std.mem.eql(u8, arg, "--boundary")) {
                try drafts.append(self.arena, .{ .name = try self.value(arg) });
                continue;
            }
            const known = for ([_][]const u8{ "--target", "--import", "--control", "--case" }) |option| {
                if (std.mem.eql(u8, arg, option)) break true;
            } else false;
            if (!known) {
                try self.common(arg);
                continue;
            }
            if (drafts.items.len == 0) return self.fail("{s} comes after a --boundary", .{arg});
            const draft = &drafts.items[drafts.items.len - 1];
            if (std.mem.eql(u8, arg, "--target")) {
                if (draft.target != null) return self.fail("{s} has two targets", .{draft.name});
                draft.target = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--control")) {
                if (draft.control != null) return self.fail("{s} has two controls", .{draft.name});
                draft.control = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--import")) {
                try draft.imports.append(self.arena, .{ .name = try self.value(arg), .path = try self.value(arg) });
            } else {
                try draft.cases.append(self.arena, .{ .name = try self.value(arg), .path = try self.value(arg), .expect = try self.value(arg) });
            }
        }
        const boundaries = try self.arena.alloc(leak.Boundary, drafts.items.len);
        for (boundaries, drafts.items) |*boundary, *draft| boundary.* = .{
            .name = draft.name,
            .target = draft.target orelse leak.pure_target,
            .imports = draft.imports.items,
            .control = draft.control orelse "",
            .cases = draft.cases.items,
        };
        if (try leak.validate(self.arena, boundaries)) |problem| return self.fail("{s}", .{problem});
        return .{ .boundaries = boundaries };
    }

    fn reproCheck(self: *Parser) Error!ReproArguments {
        var receipt: ?[]const u8 = null;
        var result: ReproArguments = .{ .receipt = "" };
        while (self.next()) |arg| {
            if (std.mem.eql(u8, arg, "--")) {
                result.args = self.args[self.index..];
                break;
            } else if (std.mem.eql(u8, arg, "--receipt")) {
                receipt = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--project")) {
                result.project = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--work")) {
                result.work = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--target")) {
                result.target = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--optimize")) {
                result.optimize = try self.value(arg);
            } else if (std.mem.eql(u8, arg, "--paths")) {
                result.paths = try self.choice(repro.Paths, arg);
            } else if (std.mem.eql(u8, arg, "--global-cache")) {
                result.global_cache = try self.choice(repro.GlobalCache, arg);
            } else try self.common(arg);
        }
        result.receipt = receipt orelse return self.fail("name the --receipt", .{});
        for (result.args) |arg| if (repro.refuseArg(arg)) |reason| return self.fail("'{s}' cannot be passed on: {s}", .{ arg, reason });
        return result;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const own = if (args.len > 0) args[1..] else args;
    var parser: Parser = .{ .arena = arena, .args = own };
    const arguments = parser.parse() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => {
            // Whoever looks only at the file must not see an older pass.
            if (receiptOf(own)) |path| gate.rebuild.dropUnheld(init.io, path) catch |drop| {
                std.debug.print("gate: cannot delete {s}: {t}\n", .{ path, drop });
            };
            std.debug.print("gate: {s}; see gate --help\n", .{parser.problem});
            return 2;
        },
    };
    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const environ = init.environ_map;
    // Its file descriptor belongs to the build that started this program.
    _ = environ.swapRemove("ZIG_PROGRESS");
    const code = run(arena, init.io, environ, &arguments, &stdout.interface) catch |err| {
        try stdout.interface.flush();
        std.debug.print("gate: {t}{s}\n", .{ err, explain(err) });
        return 2;
    };
    try stdout.interface.flush();
    return code;
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.OtherCheckRuns => ": another check runs in the same --work, and the receipt was left alone",
        error.WorkHoldsProject => ": the project is in jig-repro below --work, which the check would delete; name another --work",
        error.WorkNotOwned => ": there is a jig-repro below --work that no check has made; delete it yourself, or name another --work",
        else => "",
    };
}

fn receiptOf(args: []const []const u8) ?[]const u8 {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "repro-check")) return null;
    for (args, 1..) |arg, next| {
        if (std.mem.eql(u8, arg, "--")) return null;
        if (std.mem.eql(u8, arg, "--receipt") and next < args.len and args[next].len > 0) return args[next];
    }
    return null;
}

fn run(arena: Allocator, io: Io, environ: *const Environ.Map, arguments: *const Arguments, out: *Io.Writer) !u8 {
    const timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(arguments.timeout_s), .clock = .awake };
    switch (arguments.command) {
        .help => {
            try out.writeAll(usage);
            return 0;
        },
        .leak_control => |own| {
            const compiler: gate.run.Compiler = .{ .zig = arguments.zig, .environ = environ, .timeout = timeout };
            return gate.run.leakControl(arena, io, &compiler, own.boundaries, out);
        },
        .repro_check => |*own| return reproCheck(arena, io, environ, arguments.zig, timeout, own, out),
    }
}

fn reproCheck(
    arena: Allocator,
    io: Io,
    environ: *const Environ.Map,
    zig: []const u8,
    timeout: Io.Clock.Duration,
    arguments: *const ReproArguments,
    out: *Io.Writer,
) !u8 {
    const project, var work = open(arena, io, arguments) catch |err| {
        // The other check can have the same receipt, and then deals with it.
        if (err != error.OtherCheckRuns) try gate.rebuild.dropUnheld(io, arguments.receipt);
        return err;
    };
    // Held until the receipt is written.
    defer work.close(io);
    try work.dropReceipt(io, arguments.receipt);
    var project_dir = try Dir.cwd().openDir(io, project, .{});
    defer project_dir.close(io);
    const identity: compiler_ns.Request = .{ .zig = zig, .dir = project_dir, .environ = environ };
    const compiler = try compiler_ns.locate(arena, io, identity);
    const sha256 = try gate.rebuild.hashFile(arena, io, compiler.exe);

    const result = try gate.rebuild.check(arena, io, &work, &.{
        // The one that was hashed, not what `PATH` finds next time.
        .zig = compiler.exe,
        .project = project,
        .environ = environ,
        .target = arguments.target,
        .optimize = arguments.optimize,
        .args = arguments.args,
        .paths = arguments.paths,
        .global_cache = arguments.global_cache,
        .timeout = timeout,
    });
    switch (result) {
        .reproducible => |artifacts| {
            const after = try compiler_ns.locate(arena, io, identity);
            if (!compiler.eql(&after)) return error.CompilerChanged;
            try work.writeReceipt(arena, io, arguments.receipt, &.{
                .compiler = .{ .version = compiler.version, .sha256 = sha256 },
                .host = @tagName(builtin.target.cpu.arch) ++ "-" ++ @tagName(builtin.target.os.tag),
                .target = arguments.target,
                .optimize = arguments.optimize,
                .paths = arguments.paths,
                .global_cache = arguments.global_cache,
                .args = try repro.digestArgs(arena, arguments.args),
                .artifacts = artifacts,
            });
            try out.print("repro-check: {d} artifacts are the same in both builds; receipt {s}\n", .{ artifacts.len, arguments.receipt });
            return 0;
        },
        .different => |differences| {
            try out.print("repro-check: FAILED, the builds differ in {d} artifacts\n", .{differences.len});
            try repro.writeDifferences(out, differences);
        },
        .no_artifacts => try out.writeAll("repro-check: FAILED, the build installs nothing, so there is nothing to compare\n"),
        .build_failed => |failure| try out.print("repro-check: FAILED, the {t} build failed ({f})\n{s}", .{ failure.build, failure.term, failure.said }),
    }
    return 1;
}

/// The project and the directory to work in.
fn open(arena: Allocator, io: Io, arguments: *const ReproArguments) !struct { []const u8, gate.rebuild.Work } {
    const project = try Dir.cwd().realPathFileAlloc(io, arguments.project, arena);
    const work = if (arguments.work) |path|
        try std.fs.path.resolve(arena, &.{ try Dir.cwd().realPathFileAlloc(io, ".", arena), path })
    else
        try std.fs.path.join(arena, &.{ project, ".zig-cache", "gate" });
    return .{ project, try .open(io, work) };
}

test {
    _ = gate;
}

const testing = std.testing;

test "boundaries are parsed with their settings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var parser: Parser = .{ .arena = arena_state.allocator(), .args = &.{
        "leak-control", "--zig", "z",     "--boundary",     "a",          "--control", "c.zig",    "--import", "x",         "x.zig",
        "--case",       "n",     "n.zig", "no such member", "--boundary", "b",         "--target", "native",   "--control", "d.zig",
        "--case",       "n",     "m.zig", "no such module",
    } };
    const arguments = try parser.parse();
    try testing.expectEqualStrings("z", arguments.zig);
    const boundaries = arguments.command.leak_control.boundaries;
    try testing.expectEqual(2, boundaries.len);
    try testing.expectEqualStrings(leak.pure_target, boundaries[0].target);
    try testing.expectEqualStrings("x.zig", boundaries[0].imports[0].path);
    try testing.expectEqualStrings("no such member", boundaries[0].cases[0].expect);
    try testing.expectEqualStrings("native", boundaries[1].target);
    try testing.expectEqual(0, boundaries[1].imports.len);
}

test "arguments that prove nothing are a usage error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Row = struct { []const []const u8, []const u8 };
    for ([_]Row{
        .{ &.{}, "name a command" },
        .{ &.{"check"}, "no command" },
        .{ &.{"leak-control"}, "no boundary" },
        .{ &.{ "leak-control", "--case", "a", "b", "c" }, "after a --boundary" },
        .{ &.{ "leak-control", "--boundary", "a", "--control", "c" }, "no case" },
        .{ &.{ "leak-control", "--boundary", "a", "--case", "n", "f", "no such member" }, "no control" },
        .{ &.{ "leak-control", "--boundary", "a", "--control", "c", "--case", "n", "f", "" }, "empty" },
        .{ &.{ "leak-control", "--boundary", "a", "--control", "c", "--case", "n", "f", "error:" }, "match any error" },
        .{ &.{ "leak-control", "--timeout", "0" }, "--timeout" },
        .{ &.{"repro-check"}, "--receipt" },
        .{ &.{ "repro-check", "--receipt", "r", "--paths", "other" }, "'other'" },
        .{ &.{ "repro-check", "--receipt", "r", "--", "--cache-dir", "x" }, "cannot be passed on" },
        .{ &.{ "repro-check", "--receipt", "r", "--global-cache", "fresh", "--", "--pkg-dir", "x" }, "cannot be passed on" },
    }) |row| {
        var parser: Parser = .{ .arena = arena_state.allocator(), .args = row[0] };
        try testing.expectError(error.Usage, parser.parse());
        errdefer std.debug.print("{s}\n", .{parser.problem});
        try testing.expect(std.mem.find(u8, parser.problem, row[1]) != null);
    }
}

test "the options of a check are parsed, and the rest belongs to the build" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const args = [_][]const u8{ "repro-check", "--paths", "different", "--receipt", "r", "--global-cache", "fresh", "--optimize", "safe", "--", "install", "--help" };
    var parser: Parser = .{ .arena = arena_state.allocator(), .args = &args };
    const own = (try parser.parse()).command.repro_check;
    try testing.expectEqual(repro.Paths.different, own.paths);
    try testing.expectEqual(repro.GlobalCache.fresh, own.global_cache);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "install", "--help" }), own.args);
    try testing.expectEqualStrings("r", receiptOf(&args).?);
    try testing.expectEqual(null, receiptOf(&.{ "repro-check", "--", "--receipt", "x" }));
}
