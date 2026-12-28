//! Command line front end for `env`.
//!
//! Exit codes: 0 when all is well, 1 when a tool is not, 2 when the arguments or the
//! manifest could not be used. `run` ends with the code of its command, or with 127
//! when that could not be started.

const std = @import("std");
const builtin = @import("builtin");
const env = @import("root.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const is_windows = builtin.os.tag == .windows;
const EXIT_NOT_STARTED: u8 = 127;
const EXIT_SIGNAL_BASE: u8 = 128;

const usage =
    \\usage: jig-env [--file PATH] sync [--data-dir DIR]
    \\       jig-env [--file PATH] path
    \\       jig-env [--file PATH] run -- COMMAND [ARGS...]
    \\       jig-env [--file PATH] doctor
    \\
    \\Gives a project the exact tools that its env.zon pins, for any language.
    \\
    \\  sync    fetch what is missing, check every file against its SHA-256, repair what
    \\          is damaged, and write the launchers to .jig-env/bin next to the manifest
    \\  path    print the directory of the launchers
    \\  run     run COMMAND with that directory first in PATH
    \\  doctor  check that every tool is there, unchanged, and not in a .cache
    \\
    \\  --file PATH     the manifest (default: env.zon)
    \\  --data-dir DIR  where tools go. By default, that is jig/toolchains in LOCALAPPDATA
    \\                  on Windows, and in XDG_DATA_HOME or ~/.local/share elsewhere
    \\  --help          show this message
    \\
    \\env.zon:
    \\  .{
    \\      .version = 1,
    \\      .tools = .{
    \\          .{ .name = "rg", .version = "14.1.1", .platforms = .{
    \\              .{
    \\                  .platform = "x86_64-windows",
    \\                  .url = "https://example.com/rg.zip", // or .path = "vendor/rg.zip"
    \\                  .sha256 = "<64 hex digits>",
    \\                  .format = .zip, // or .raw, .@"tar.gz", .@"tar.xz"
    \\                  .bin = .{"ripgrep/rg.exe"},
    \\              },
    \\          } },
    \\      },
    \\  }
    \\
;

const Command = enum { sync, path, run, doctor };

const Arguments = struct {
    command: ?Command = null,
    file: []const u8 = env.manifest.default_path,
    data_dir: ?[]const u8 = null,
    /// What `run` runs.
    argv: []const []const u8 = &.{},
    is_help: bool = false,

    fn parse(args: []const []const u8) error{Usage}!Arguments {
        var self: Arguments = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--help")) {
                self.is_help = true;
                return self;
            } else if (std.mem.eql(u8, arg, "--file")) {
                self.file = try value(args, &i);
            } else if (std.mem.eql(u8, arg, "--data-dir")) {
                self.data_dir = try value(args, &i);
            } else if (std.mem.eql(u8, arg, "--") and self.command == .run) {
                self.argv = args[i + 1 ..];
                break;
            } else {
                if (self.command != null) return error.Usage;
                self.command = std.meta.stringToEnum(Command, arg) orelse return error.Usage;
            }
        }
        const command = self.command orelse return error.Usage;
        if ((command == .run) != (self.argv.len > 0)) return error.Usage;
        // The others go by where the last `sync` put the tools.
        if (self.data_dir != null and command != .sync) return error.Usage;
        return self;
    }

    fn value(args: []const []const u8, i: *usize) error{Usage}![]const u8 {
        i.* += 1;
        if (i.* == args.len or args[i.*].len == 0) return error.Usage;
        return args[i.*];
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const log = &stderr.interface;
    if (is_windows) {
        const self_exe = try std.process.executablePathAlloc(io, arena);
        const target = env.hydrate.findTarget(io, arena, self_exe) catch |err| {
            try log.print("jig-env: {s} leads nowhere: {t}; run jig-env sync\n", .{ self_exe, err });
            return EXIT_NOT_STARTED;
        };
        if (target) |path| {
            const argv = try arena.alloc([]const u8, @max(args.len, 1));
            argv[0] = path;
            for (argv[1..], args[1..]) |*to, from| to.* = from;
            return execute(io, argv, init.environ_map, log);
        }
    }

    const arguments = Arguments.parse(if (args.len > 0) args[1..] else args) catch {
        try log.writeAll(usage);
        return 2;
    };
    if (arguments.is_help) {
        try Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    }
    const cwd = try std.process.currentPathAlloc(io, arena);
    const file = try std.fs.path.resolve(arena, &.{ cwd, arguments.file });
    const project = std.fs.path.dirname(file) orelse return 2;
    const bin_dir = try std.fs.path.resolve(arena, &.{ project, env.hydrate.bin_dir });
    if (arguments.command.? == .path) {
        try Io.File.stdout().writeStreamingAll(io, try arena.print("{s}\n", .{bin_dir}));
        return 0;
    }

    const source = Io.Dir.cwd().readFileAllocOptions(io, file, arena, .limited(env.manifest.MAX_MANIFEST_BYTES), .of(u8), 0) catch |err| {
        try log.print("jig-env: cannot read {s}: {t}\n", .{ file, err });
        return 2;
    };
    const manifest = env.manifest.parse(init.gpa, arena, source, arguments.file, log) catch |err| switch (err) {
        error.InvalidManifest => return 2,
        else => return err,
    };
    const ctx: env.hydrate.Context = .{
        .gpa = init.gpa,
        .io = io,
        .arena = arena,
        .environ = init.environ_map,
        .project = project,
        .log = log,
    };
    switch (arguments.command.?) {
        .path => unreachable,
        .sync => {
            const data_dir = if (arguments.data_dir) |dir| try std.fs.path.resolve(arena, &.{ cwd, dir }) else env.hydrate.defaultDataDir(arena, init.environ_map, builtin.os.tag) catch |err| switch (err) {
                error.NoDataDir => {
                    try log.writeAll("jig-env: the environment does not say where data goes; use --data-dir\n");
                    return 2;
                },
                else => return err,
            };
            env.hydrate.sync(&ctx, &manifest, data_dir, try std.process.executablePathAlloc(io, arena)) catch |err| {
                try log.print("jig-env: sync failed: {t}\n", .{err});
                return 1;
            };
            return 0;
        },
        .doctor => {
            const findings = try env.hydrate.check(&ctx, &manifest, .contents);
            var buffer: [4096]u8 = undefined;
            var stdout = Io.File.stdout().writerStreaming(io, &buffer);
            for (findings.items.items) |finding| try stdout.interface.print("{s}\n", .{finding});
            try stdout.interface.print("jig-env: {d} tools, {d} findings\n", .{ manifest.tools.len, findings.items.items.len });
            try stdout.interface.flush();
            return if (findings.items.items.len == 0) 0 else 1;
        },
        .run => {
            // Other tools than those of the manifest would be worse than none.
            const findings = try env.hydrate.check(&ctx, &manifest, .launchers);
            for (findings.items.items) |finding| try log.print("jig-env: {s}\n", .{finding});
            if (findings.items.items.len > 0) return EXIT_NOT_STARTED;
            var environ = try init.environ_map.clone(arena);
            try prependPath(arena, &environ, bin_dir);
            const argv = try arena.dupe([]const u8, arguments.argv);
            argv[0] = try findCommand(io, arena, project, argv[0]);
            return execute(io, argv, &environ, log);
        },
    }
}

fn prependPath(arena: Allocator, environ: *Environ.Map, dir: []const u8) !void {
    const old = environ.get("PATH") orelse "";
    // An empty part of `PATH` means the current directory.
    try environ.put("PATH", if (old.len == 0) dir else try arena.print("{s}{c}{s}", .{ dir, std.fs.path.delimiter, old }));
}

/// The launcher called `name`, or `name` itself. The system looks that up in the `PATH`
/// of this process, which has no launchers.
fn findCommand(io: Io, arena: Allocator, project: []const u8, name: []const u8) ![]const u8 {
    if (std.mem.findAny(u8, name, if (is_windows) "/\\:" else "/") != null) return name;
    const has_extension = is_windows and std.ascii.endsWithIgnoreCase(name, ".exe");
    const stem = if (has_extension) name[0 .. name.len - ".exe".len] else name;
    const path = try std.fs.path.resolve(arena, &.{ project, try env.hydrate.launcherPath(arena, stem) });
    Io.Dir.cwd().access(io, path, .{}) catch return name;
    return path;
}

/// Becomes the command, or does the closest thing to it.
fn execute(io: Io, argv: []const []const u8, environ: *const Environ.Map, log: *Io.Writer) !u8 {
    if (std.process.can_replace) {
        const err = std.process.replace(io, .{ .argv = argv, .environ_map = environ });
        try log.print("jig-env: cannot run {s}: {t}\n", .{ argv[0], err });
        return EXIT_NOT_STARTED;
    }
    // Ctrl-C goes to the command too, which decides what it means.
    if (is_windows) _ = SetConsoleCtrlHandler(&ignoreKey, .TRUE);
    var child = std.process.spawn(io, .{ .argv = argv, .environ_map = environ }) catch |err| {
        try log.print("jig-env: cannot run {s}: {t}\n", .{ argv[0], err });
        return EXIT_NOT_STARTED;
    };
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => EXIT_SIGNAL_BASE,
    };
}

const windows = std.os.windows;

/// Unlike a null handler, this one is not inherited by the command.
fn ignoreKey(event: windows.DWORD) callconv(.winapi) windows.BOOL {
    const ctrl_c = 0;
    const ctrl_break = 1;
    return if (event == ctrl_c or event == ctrl_break) .TRUE else .FALSE;
}

extern "kernel32" fn SetConsoleCtrlHandler(
    handler: *const fn (windows.DWORD) callconv(.winapi) windows.BOOL,
    add: windows.BOOL,
) callconv(.winapi) windows.BOOL;

const testing = std.testing;

test {
    _ = env;
}

test "options are parsed, and anything else is an error" {
    try testing.expectEqualDeep(Arguments{ .command = .path }, try Arguments.parse(&.{"path"}));
    try testing.expectEqualDeep(Arguments{ .command = .sync, .file = "a/env.zon", .data_dir = "d" }, try Arguments.parse(&.{ "--file", "a/env.zon", "sync", "--data-dir", "d" }));
    const run = try Arguments.parse(&.{ "run", "--", "go", "--help", "--" });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "go", "--help", "--" }), run.argv);
    for ([_][]const []const u8{ &.{}, &.{"run"}, &.{ "run", "--" }, &.{ "run", "go" }, &.{ "path", "doctor" }, &.{"install"}, &.{ "doctor", "--data-dir", "d" }, &.{ "--file", "" }, &.{ "sync", "--file" } }) |args| {
        try testing.expectError(error.Usage, Arguments.parse(args));
    }
}

test "launchers come first in PATH" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(arena);
    try prependPath(arena, &environ, "bin");
    try testing.expectEqualStrings("bin", environ.get("PATH").?);
    try prependPath(arena, &environ, "first");
    try testing.expectEqualStrings("first" ++ .{std.fs.path.delimiter} ++ "bin", environ.get("PATH").?);
}
