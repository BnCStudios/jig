//! Runs the built `jig-env` on a project whose tool is a copy of `jig-env` itself: a
//! program that is there on every system, and needs no network.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const paths = @import("paths");

const MAX_OUTPUT_BYTES: usize = 1024 * 1024;
const MAX_PROGRAM_BYTES: usize = 256 * 1024 * 1024;
const platform = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag);
const extension = if (builtin.os.tag == .windows) ".exe" else "";

const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    program: []const u8,
    environ: std.process.Environ.Map,

    fn init() !*Fixture {
        const io = testing.io;
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.program = try Io.Dir.cwd().realPathFileAlloc(io, paths.jig_env, arena);
        // With a space, which a launcher has to cope with.
        try self.tmp.dir.createDirPath(io, "my project");
        self.root = try self.tmp.dir.realPathFileAlloc(io, "my project", arena);
        self.environ = try testing.environ.createMap(arena);
        const home = try self.tmp.dir.realPathFileAlloc(io, ".", arena);
        for ([_][]const u8{ "HOME", "LOCALAPPDATA", "XDG_DATA_HOME" }) |name| try self.environ.put(name, home);

        const bytes = try Io.Dir.cwd().readFileAlloc(io, self.program, arena, .limited(MAX_PROGRAM_BYTES));
        try self.tmp.dir.writeFile(io, .{ .sub_path = "my project/vendored", .data = bytes });
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try self.writeManifest(&std.fmt.bytesToHex(digest, .lower));
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn writeManifest(self: *Fixture, sha256: []const u8) !void {
        const text = try self.arena.allocator().print(
            \\.{{ .version = 1, .tools = .{{.{{ .name = "inner", .version = "1.0", .platforms = .{{.{{
            \\    .platform = "{s}",
            \\    .path = "vendored",
            \\    .sha256 = "{s}",
            \\    .format = .raw,
            \\    .bin = .{{"inner{s}"}},
            \\}}}} }}}} }}
            \\
        , .{ platform, sha256, extension });
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "my project/env.zon", .data = text });
    }

    fn run(self: *Fixture, args: []const []const u8) !Result {
        const arena = self.arena.allocator();
        const result = try std.process.run(arena, testing.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{self.program}, args }),
            .cwd = .{ .path = self.root },
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
        return switch (result.term) {
            .exited => |code| .{ .code = code, .stdout = result.stdout, .stderr = result.stderr },
            else => error.Crashed,
        };
    }

    fn expect(self: *Fixture, code: u8, args: []const []const u8, stdout: []const u8) !void {
        const result = try self.run(args);
        errdefer std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ result.stdout, result.stderr });
        try testing.expectEqual(code, result.code);
        try testing.expect(std.mem.find(u8, result.stdout, stdout) != null);
    }
};

test "sync, path, run and doctor work together" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.expect(127, &.{ "run", "--", "inner", "path" }, "");
    try f.expect(1, &.{"doctor"}, "run jig-env sync");
    try f.expect(0, &.{"sync"}, "");
    try f.expect(0, &.{"doctor"}, "jig-env: 1 tools, 0 findings\n");
    try f.tmp.dir.access(testing.io, "jig/toolchains/inner/1.0", .{});

    const bin = try std.fs.path.join(arena, &.{ f.root, ".jig-env", "bin" });
    try f.expect(0, &.{"path"}, try arena.print("{s}\n", .{bin}));

    // `inner` prints its arguments back as a path. It gets them as they are, and its
    // exit code is passed on.
    const file = try std.fs.path.join(arena, &.{ f.root, "a \"b\" %PATH% $HOME ^& c", "env.zon" });
    const expected = try std.fs.path.join(arena, &.{ std.fs.path.dirname(file).?, ".jig-env", "bin" });
    try f.expect(0, &.{ "run", "--", "inner", "--file", file, "path" }, try arena.print("{s}\n", .{expected}));
    try f.expect(2, &.{ "run", "--", "inner", "no-command" }, "");
    try f.expect(127, &.{ "run", "--", "jig-env-has-no-such-program" }, "");
    // The command finds the launchers in `PATH`, and not only `run` itself.
    try f.expect(0, &.{ "run", "--", f.program, "path" }, bin);
    if (builtin.os.tag != .windows) try f.expect(0, &.{ "run", "--", "sh", "-c", "inner path" }, bin);
    if (builtin.os.tag == .windows) try f.expect(0, &.{ "run", "--", "cmd.exe", "/c", "inner path" }, bin);
    try f.expect(0, &.{"sync"}, "");
}

test "a wrong SHA-256 installs nothing, and a changed manifest stops run" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const right = try f.tmp.dir.readFileAlloc(testing.io, "my project/env.zon", f.arena.allocator(), .limited(MAX_OUTPUT_BYTES));
    try f.writeManifest(&@as([64]u8, @splat('0')));
    try f.expect(1, &.{"sync"}, "");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "jig/toolchains/inner", .{}));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "my project/.jig-env", .{}));

    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "my project/env.zon", .data = right });
    try f.expect(0, &.{"sync"}, "");
    try f.writeManifest(&@as([64]u8, @splat('0')));
    try f.expect(127, &.{ "run", "--", "inner", "path" }, "");
    try f.expect(1, &.{"doctor"}, "env.zon does not pin");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "my project/env.zon", .data = right });
    const cache_res = try f.run(&.{ "sync", "--data-dir", ".cache/tools" });
    try testing.expectEqual(@as(u8, 1), cache_res.code);
    try testing.expect(std.mem.find(u8, cache_res.stderr, "in a cache") != null);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "my project/.cache/tools", .{}));
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "my project/env.zon", .data = ".{ .version = 1 }" });
    try f.expect(2, &.{"sync"}, "");
}
