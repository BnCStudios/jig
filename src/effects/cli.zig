//! Command line front end for `effects`.
//!
//! Exit codes: 0 when all is well, 1 when there are findings or the compiler rejects
//! the code, 2 when the arguments, the compiler or a lockfile could not be used.

const std = @import("std");
const jig = @import("jig");
const static_check_cli = @import("static_check_cli");
const lockfile = jig.effects.lockfile;
const probe = jig.effects.probe;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Where the compiler puts what it makes, so projects ignore it already.
const TMP_DIR = ".zig-cache/tmp";
const MAX_HELP_BYTES: usize = 1024 * 1024;

const usage =
    \\usage: jig-effects probe [--zig PATH]
    \\       jig-effects check [--zig PATH] [--lockfile PATH] [--constraints PATH]
    \\                         [--src-dir DIR] [--strict] [--deny-new-effects]
    \\                         [-- ZIG-TEST-ARGS...]
    \\       jig-effects update [--zig PATH] [--lockfile PATH] -- ZIG-TEST-ARGS...
    \\
    \\Holds the effects of each function, such as alloc or net, to a lockfile. Only
    \\zig-bnc can find effects. With another compiler, check runs static-check.
    \\
    \\  probe   print backend=zig-bnc or backend=stock
    \\  check   fail when a function has an effect that the lockfile does not list
    \\  update  write the lockfile again
    \\
    \\  --zig PATH          the compiler (default: zig-bnc, or else zig)
    \\  --lockfile PATH     the lockfile (default: effects.lock.zon)
    \\  --constraints PATH  also give this file to --check-constraints of zig-bnc
    \\  --src-dir DIR       what static-check reads (default: src)
    \\  --strict            fail for every difference to the lockfile
    \\  --deny-new-effects  fail for new functions with effects too
    \\  --help              show this message
    \\
;

const Command = enum { probe, check, update };

const Arguments = struct {
    command: Command = .probe,
    zig: ?[]const u8 = null,
    lockfile: []const u8 = lockfile.default_path,
    constraints: ?[]const u8 = null,
    src_dir: []const u8 = "src",
    diff: lockfile.DiffOptions = .{},
    zig_args: []const []const u8 = &.{},
    is_help: bool = false,

    fn parse(args: []const []const u8) error{Usage}!Arguments {
        if (args.len == 0) return error.Usage;
        if (std.mem.eql(u8, args[0], "--help")) return .{ .is_help = true };
        var self: Arguments = .{ .command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage };
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--help")) {
                self.is_help = true;
                return self;
            } else if (std.mem.eql(u8, arg, "--zig")) {
                self.zig = try value(args, &i);
            } else if (self.command == .probe) {
                return error.Usage;
            } else if (std.mem.eql(u8, arg, "--lockfile")) {
                self.lockfile = try value(args, &i);
            } else if (std.mem.eql(u8, arg, "--")) {
                self.zig_args = args[i + 1 ..];
                break;
            } else if (self.command == .update) {
                return error.Usage;
            } else if (std.mem.eql(u8, arg, "--constraints")) {
                self.constraints = try value(args, &i);
            } else if (std.mem.eql(u8, arg, "--src-dir")) {
                self.src_dir = try value(args, &i);
            } else if (std.mem.eql(u8, arg, "--strict")) {
                self.diff.strict = true;
            } else if (std.mem.eql(u8, arg, "--deny-new-effects")) {
                self.diff.deny_new_effects = true;
            } else return error.Usage;
        }
        if (self.command == .update and self.zig_args.len == 0) return error.Usage;
        return self;
    }

    fn value(args: []const []const u8, i: *usize) error{Usage}![]const u8 {
        i.* += 1;
        if (i.* == args.len or args[i.*].len == 0) return error.Usage;
        return args[i.*];
    }
};

const Context = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    log: *Io.Writer,
};

const Compiler = struct { path: []const u8, backend: probe.Backend };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var stderr = Io.File.stderr().writerStreaming(init.io, &.{});
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const ctx: Context = .{ .gpa = init.gpa, .arena = arena, .io = init.io, .out = &stdout.interface, .log = &stderr.interface };

    const args = try init.minimal.args.toSlice(arena);
    const arguments = Arguments.parse(if (args.len > 0) args[1..] else args) catch {
        try ctx.log.writeAll(usage);
        return 2;
    };
    const code = run(&ctx, &arguments) catch |err| switch (err) {
        // The reason is in the log already.
        error.Reported, error.InvalidLockfile => 2,
        error.CompileFailed => 1,
        else => return err,
    };
    try ctx.out.flush();
    return code;
}

fn run(ctx: *const Context, arguments: *const Arguments) !u8 {
    if (arguments.is_help) {
        try ctx.out.writeAll(usage);
        return 0;
    }
    const compiler = try findCompiler(ctx, arguments.zig);
    switch (arguments.command) {
        .probe => {
            try ctx.out.print("backend={s}\n", .{if (compiler.backend == .zig_bnc) "zig-bnc" else "stock"});
            return 0;
        },
        .check => return if (compiler.backend == .zig_bnc) checkEffects(ctx, compiler.path, arguments) else checkStatic(ctx, arguments),
        .update => {
            if (compiler.backend == .stock) {
                return fail(ctx, "{s} has no --emit-effects; a zig-bnc that has it is required to regenerate the lockfile", .{compiler.path});
            }
            const actual = try emitEffects(ctx, compiler.path, arguments);
            var text: Io.Writer.Allocating = .init(ctx.arena);
            try lockfile.writeCanonical(&text.writer, actual);
            if (text.written().len > lockfile.MAX_LOCKFILE_BYTES) {
                return fail(ctx, "{s} would exceed {d} bytes", .{ arguments.lockfile, lockfile.MAX_LOCKFILE_BYTES });
            }
            var file = Io.Dir.cwd().createFileAtomic(ctx.io, arguments.lockfile, .{ .replace = true }) catch |err| {
                return fail(ctx, "cannot write {s}: {t}", .{ arguments.lockfile, err });
            };
            defer file.deinit(ctx.io);
            file.file.writeStreamingAll(ctx.io, text.written()) catch |err| {
                return fail(ctx, "cannot write {s}: {t}", .{ arguments.lockfile, err });
            };
            file.replace(ctx.io) catch |err| {
                return fail(ctx, "cannot replace {s}: {t}", .{ arguments.lockfile, err });
            };
            return 0;
        },
    }
}

fn fail(ctx: *const Context, comptime format: []const u8, args: anytype) (Io.Writer.Error || error{Reported}) {
    ctx.log.print("jig-effects: " ++ format ++ "\n", args) catch |err| return err;
    return error.Reported;
}

fn findCompiler(ctx: *const Context, explicit: ?[]const u8) !Compiler {
    const candidates: []const []const u8 = if (explicit) |path| &.{path} else &.{ "zig-bnc", "zig" };
    for (candidates, 1..) |path, count| {
        const result = std.process.run(ctx.arena, ctx.io, .{
            .argv = &.{ path, "test", "--help" },
            .stdout_limit = .limited(MAX_HELP_BYTES),
            .stderr_limit = .limited(MAX_HELP_BYTES),
        }) catch |err| {
            if (err == error.FileNotFound and count < candidates.len) continue;
            return fail(ctx, "cannot run {s}: {t}", .{ path, err });
        };
        if (!isSuccess(result.term)) return fail(ctx, "{s} test --help failed: {s}", .{ path, result.stderr });
        return .{ .path = path, .backend = probe.classifyHelp(result.stdout) };
    }
    unreachable;
}

fn isSuccess(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn checkStatic(ctx: *const Context, arguments: *const Arguments) !u8 {
    try ctx.log.writeAll("jig-effects: backend=static-check (stock zig lacks --emit-effects; falling back to static-check)\n");
    if (arguments.constraints) |path| try ctx.log.print("jig-effects: {s} is not checked, which takes zig-bnc\n", .{path});
    var report: jig.static_check.Report = try .init(ctx.gpa);
    defer report.deinit(ctx.gpa);
    static_check_cli.checkRoot(ctx.gpa, ctx.io, arguments.src_dir, &.{}, &report) catch |err| {
        return fail(ctx, "cannot check {s}: {t}", .{ arguments.src_dir, err });
    };
    try report.writeText(ctx.out);
    return if (report.hasErrors()) 1 else 0;
}

fn checkEffects(ctx: *const Context, zig: []const u8, arguments: *const Arguments) !u8 {
    try ctx.log.writeAll("jig-effects: backend=zig-bnc (post-Sema/AIR)\n");
    if (arguments.zig_args.len == 0) return fail(ctx, "say what to compile, as in: check -- src/root.zig", .{});
    // First, as this takes no time.
    const baseline = try readLockfile(ctx, arguments.lockfile);
    const actual = try emitEffects(ctx, zig, arguments);
    const findings = try lockfile.diff(ctx.arena, baseline, actual, arguments.diff);
    for (findings) |*finding| try finding.write(ctx.out);
    try ctx.out.print("jig-effects: {d} functions, {d} findings\n", .{ actual.functions.len, findings.len });
    return if (findings.len == 0) 0 else 1;
}

/// Compiles without running anything, and reads what the compiler found.
fn emitEffects(ctx: *const Context, zig: []const u8, arguments: *const Arguments) !lockfile.Lockfile {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(ctx.io, TMP_DIR);
    var token: [8]u8 = undefined;
    try ctx.io.randomSecure(&token);
    const tmp = try ctx.arena.print(TMP_DIR ++ "/jig-effects-{x}.zon", .{&token});
    defer cwd.deleteFile(ctx.io, tmp) catch {};

    var child = std.process.spawn(ctx.io, .{ .argv = try compileArgv(ctx.arena, zig, arguments, tmp) }) catch |err| {
        return fail(ctx, "cannot run {s}: {t}", .{ zig, err });
    };
    if (!isSuccess(try child.wait(ctx.io))) {
        try ctx.log.print("jig-effects: {s} test failed\n", .{zig});
        return error.CompileFailed;
    }
    return readLockfile(ctx, tmp);
}

fn compileArgv(arena: Allocator, zig: []const u8, arguments: *const Arguments, tmp: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ zig, "test" });
    try argv.appendSlice(arena, arguments.zig_args);
    try argv.appendSlice(arena, &.{ "-fno-emit-bin", "--test-no-exec" });
    if (arguments.constraints) |path| try argv.append(arena, try arena.print("--check-constraints={s}", .{path}));
    try argv.append(arena, try arena.print("--emit-effects={s}", .{tmp}));
    return argv.items;
}

fn readLockfile(ctx: *const Context, path: []const u8) !lockfile.Lockfile {
    const source = Io.Dir.cwd().readFileAllocOptions(ctx.io, path, ctx.arena, .limited(lockfile.MAX_LOCKFILE_BYTES), .of(u8), 0) catch |err| {
        return fail(ctx, "cannot read {s}: {t}", .{ path, err });
    };
    return lockfile.parse(ctx.gpa, ctx.arena, source, path, ctx.log);
}

const testing = std.testing;

test "options are parsed, and anything else is an error" {
    try testing.expectEqualDeep(Arguments{ .command = .probe }, try Arguments.parse(&.{"probe"}));
    try testing.expectEqualDeep(Arguments{ .command = .probe, .zig = "z" }, try Arguments.parse(&.{ "probe", "--zig", "z" }));
    const plain = try Arguments.parse(&.{"check"});
    try testing.expectEqualDeep(Arguments{ .command = .check }, plain);
    try testing.expectEqualStrings("effects.lock.zon", plain.lockfile);
    try testing.expectEqualStrings("src", plain.src_dir);
    try testing.expectEqualDeep(Arguments{
        .command = .check,
        .zig = "z",
        .lockfile = "l",
        .constraints = "c",
        .src_dir = "d",
        .diff = .{ .strict = true, .deny_new_effects = true },
        .zig_args = &.{ "a.zig", "--help" },
    }, try Arguments.parse(&.{ "check", "--zig", "z", "--lockfile", "l", "--constraints", "c", "--src-dir", "d", "--strict", "--deny-new-effects", "--", "a.zig", "--help" }));
    try testing.expectEqualDeep(Arguments{ .command = .update, .lockfile = "l", .zig_args = &.{"a.zig"} }, try Arguments.parse(&.{ "update", "--lockfile", "l", "--", "a.zig" }));
    for ([_][]const []const u8{ &.{"--help"}, &.{ "check", "--help" }, &.{ "update", "--help" } }) |args| {
        try testing.expect((try Arguments.parse(args)).is_help);
    }
    for ([_][]const []const u8{ &.{}, &.{"solve"}, &.{ "probe", "--strict" }, &.{ "probe", "--", "a" }, &.{ "check", "a.zig" }, &.{ "check", "--zig" }, &.{ "check", "--lockfile", "" }, &.{"update"}, &.{ "update", "--" }, &.{ "update", "--strict", "--", "a" } }) |args| {
        try testing.expectError(error.Usage, Arguments.parse(args));
    }
}

test "the compiler gets the arguments of the caller first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arguments: Arguments = .{ .command = .check, .constraints = "c.zon", .zig_args = &.{ "a.zig", "-lc" } };
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "z", "test", "a.zig", "-lc", "-fno-emit-bin", "--test-no-exec", "--check-constraints=c.zon", "--emit-effects=t" }),
        try compileArgv(arena_state.allocator(), "z", &arguments, "t"),
    );
}
