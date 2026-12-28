//! Runs the built `gate` around the real compiler, on projects made for it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const paths = @import("paths");

const MAX_OUTPUT_BYTES: usize = 1024 * 1024;
/// How long `gate` may take to end after a timeout. Enough for a slow machine, and
/// far less than what it would wait for otherwise.
const MAX_LATE_S: i64 = 60;

/// Installs one program for a fixed target, so that the outputs are the same kind
/// of file on every host. `-Dstamp` adds a file that a tool fills with random
/// bytes, and `-Dnothing` leaves out everything.
const build_source =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    if (b.option(bool, "nothing", "") orelse false) return;
    \\    b.installArtifact(b.addExecutable(.{ .name = "tiny", .root_module = b.createModule(.{
    \\        .root_source_file = b.path("main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\    }) }));
    \\    if (!(b.option(bool, "stamp", "") orelse false)) return;
    \\    const tool = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{
    \\        .root_source_file = b.path("tool.zig"),
    \\        .target = b.graph.host,
    \\    }) });
    \\    const run = b.addRunArtifact(tool);
    \\    b.getInstallStep().dependOn(&b.addInstallFile(run.captureStdOut(.{}), "share/stamp").step);
    \\}
    \\
;
const main_source =
    \\pub fn main() void {}
    \\
;
/// Only the first eight bytes are always the same.
const tool_source =
    \\const std = @import("std");
    \\
    \\pub fn main(init: std.process.Init) !void {
    \\    var bytes: [40]u8 = @splat('=');
    \\    try init.io.randomSecure(bytes[8..]);
    \\    try std.Io.File.stdout().writeStreamingAll(init.io, &bytes);
    \\}
    \\
;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    gate: []const u8,
    environ: std.process.Environ.Map,

    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        errdefer {
            self.arena.deinit();
            self.tmp.cleanup();
        }
        const arena = self.arena.allocator();
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        self.gate = try Io.Dir.cwd().realPathFileAlloc(testing.io, paths.gate, arena);
        self.environ = try testing.environ.createMap(arena);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Fixture, path: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(testing.io, path, self.arena.allocator(), .limited(MAX_OUTPUT_BYTES));
    }

    /// Runs `gate`, checks its exit code and returns what it prints.
    fn run(self: *Fixture, code: u8, command: []const u8, args: []const []const u8) ![]const u8 {
        return self.runWith(paths.zig, code, command, args);
    }

    fn runWith(self: *Fixture, zig: []const u8, code: u8, command: []const u8, args: []const []const u8) ![]const u8 {
        const arena = self.arena.allocator();
        const result = try std.process.run(arena, testing.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{ self.gate, command, "--zig", zig }, args }),
            .cwd = .{ .path = self.root },
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
        errdefer std.debug.print("{f}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
        try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
        return std.mem.concat(arena, u8, &.{ result.stdout, result.stderr });
    }

    fn expectNoReceipt(self: *Fixture) !void {
        try testing.expectError(error.FileNotFound, self.tmp.dir.access(testing.io, "receipt.json", .{}));
    }
};

fn secondsSince(start: Io.Timestamp) i64 {
    return @divFloor(start.durationTo(Io.Clock.awake.now(testing.io)).toMilliseconds(), 1000);
}

fn expectContains(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("expected '{s}' in:\n{s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

const control_source =
    \\export fn run() void {}
    \\
;

test "a leak, a wrong reason and a quoted error are not passes" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("control.zig", control_source);
    // The forbidden use is there, but nothing calls it.
    try f.write("unused.zig",
        \\const std = @import("std");
        \\fn unused() void {
        \\    _ = std.Io.Dir.cwd();
        \\}
        \\export fn run() void {}
        \\
    );
    // Other errors, next to text that looks like the right one.
    try f.write("quoted.zig",
        \\export fn run() void {
        \\    missing(); // quoted.zig:1:1: error: struct 'x' has no member named 'AT'
        \\}
        \\
    );
    try f.write("right.zig",
        \\const std = @import("std");
        \\export fn run() void {
        \\    _ = std.Io.Dir.cwd();
        \\}
        \\
    );
    const expect = "has no member named 'AT'";
    const said = try f.run(1, "leak-control", &([_][]const u8{ "--boundary", "pure", "--control", "control.zig" } ++
        [_][]const u8{ "--case", "unused", "unused.zig", expect } ++
        [_][]const u8{ "--case", "quoted", "quoted.zig", expect } ++
        [_][]const u8{ "--case", "gone", "no-such-file.zig", expect } ++
        [_][]const u8{ "--case", "right", "right.zig", expect }));
    try expectContains(said, "LEAK    unused:");
    try expectContains(said, "WRONG   quoted:");
    try expectContains(said, "quoted.zig:2:5: error: use of undeclared identifier 'missing'");
    try expectContains(said, "WRONG   gone:");
    try expectContains(said, "ok      right:");
    try expectContains(said, "1 boundaries, 4 cases, 3 problems");
}

test "no case passes when the control fails or the compiler gives no answer" {
    const f: *Fixture = try .init();
    defer f.deinit();
    // Every compile fails with the expected error, because the setup is broken.
    try f.write("control.zig", "export fn run() void {\n    @import(\"host\").start();\n}\n");
    try f.write("host.zig", "pub fn start() void {}\n");
    const boundary = [_][]const u8{ "--boundary", "graph", "--control", "control.zig", "--case", "host", "control.zig", "no module named 'host'" };
    const broken = try f.run(1, "leak-control", &boundary);
    try expectContains(broken, "FAILED  control:");
    try expectContains(broken, "0 cases, 1 problems");
    // With the import, the control compiles, and so does the case.
    const leaking = try f.run(1, "leak-control", &(boundary ++ [_][]const u8{ "--import", "host", "host.zig" }));
    try expectContains(leaking, "ok      control:");
    try expectContains(leaking, "LEAK    host:");

    try expectContains(try f.runWith("./no-such-zig", 2, "leak-control", &boundary), "ERROR   control: cannot run");
    // `gate` itself is a program that does not answer like a compiler.
    try expectContains(try f.runWith(f.gate, 2, "leak-control", &boundary), "ERROR   control: the compiler ended without an answer");
    try expectContains(try f.run(2, "leak-control", &(boundary ++ [_][]const u8{ "--target", "no-such-target" })), "ERROR   control:");
    try expectContains(try f.run(2, "leak-control", &.{}), "there is no boundary");

    // The compiler would work on this for hours.
    try f.write("endless.zig",
        \\export fn run() void {
        \\    comptime {
        \\        @setEvalBranchQuota(4_000_000_000);
        \\        while (true) {}
        \\    }
        \\}
        \\
    );
    const start = Io.Clock.awake.now(testing.io);
    const stopped = try f.run(2, "leak-control", &.{ "--timeout", "2", "--boundary", "slow", "--control", "endless.zig", "--case", "a", "endless.zig", "no such member" });
    try expectContains(stopped, "ERROR   control: the compiler was stopped after 2 s");
    try testing.expect(secondsSince(start) < 2 + MAX_LATE_S);
}

/// Without `-Dtool`, it does nothing.
const waiting_build_source =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const seconds = b.option([]const u8, "seconds", "") orelse "0";
    \\    const run = b.addSystemCommand(&.{ b.option([]const u8, "tool", "") orelse return, seconds });
    \\    run.setCwd(b.path("."));
    \\    b.getInstallStep().dependOn(&run.step);
    \\}
    \\
;
/// Stays for some seconds, or until someone deletes the file that it makes.
const waiting_tool_source =
    \\const std = @import("std");
    \\
    \\pub fn main(init: std.process.Init) !void {
    \\    const io = init.io;
    \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
    \\    const cwd = std.Io.Dir.cwd();
    \\    try cwd.writeFile(io, .{ .sub_path = "started", .data = "" });
    \\    for (0..10 * try std.fmt.parseInt(u32, args[1], 10)) |_| {
    \\        cwd.access(io, "started", .{}) catch break;
    \\        try io.sleep(.fromMilliseconds(100), .awake);
    \\    }
    \\    try cwd.writeFile(io, .{ .sub_path = "ended", .data = "" });
    \\}
    \\
;

test "a timeout does not wait for programs that the build started" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.write("build.zig", waiting_build_source);
    try f.write("tool.zig", waiting_tool_source);
    const tool = try std.fs.path.join(arena, &.{ f.root, if (builtin.os.tag == .windows) "tool.exe" else "tool" });
    const built = try std.process.run(arena, testing.io, .{
        .argv = &.{ paths.zig, "build-exe", "tool.zig", try arena.print("-femit-bin={s}", .{tool}) },
        .cwd = .{ .path = f.root },
        .environ_map = &f.environ,
    });
    errdefer std.debug.print("{s}\n", .{built.stderr});
    try testing.expect(built.term.success());

    // Two builds that only read the build script say how fast this machine is.
    var start = Io.Clock.awake.now(testing.io);
    try expectContains(try f.run(1, "repro-check", &.{ "--receipt", "receipt.json" }), "installs nothing");
    const timeout = secondsSince(start) + 5;

    start = Io.Clock.awake.now(testing.io);
    const stopped = try f.run(2, "repro-check", &.{
        "--receipt",                                                   "receipt.json",
        "--timeout",                                                   try arena.print("{d}", .{timeout}),
        "--",                                                          try arena.print("-Dtool={s}", .{tool}),
        // Longer than this test accepts, but not forever.
        try arena.print("-Dseconds={d}", .{timeout + 3 * MAX_LATE_S}),
    });
    const took = secondsSince(start);
    try expectContains(stopped, "gate: Timeout");
    try testing.expect(took >= timeout and took < timeout + MAX_LATE_S);
    try f.expectNoReceipt();
    // It got as far as the tool, which would still wait for its file to go.
    try f.tmp.dir.deleteFile(testing.io, "started");
    const has_ended = for (0..20) |_| {
        if (f.tmp.dir.access(testing.io, "ended", .{})) |_| break true else |_| {}
        try testing.io.sleep(.fromMilliseconds(100), .awake);
    } else false;
    // Elsewhere it may run on. The loop gives it time to end before its files go.
    if (builtin.os.tag == .windows) try testing.expect(!has_ended);
}

const Receipt = struct {
    schema: u32,
    verdict: []const u8,
    compiler: struct { version: []const u8, sha256: []const u8 },
    host: []const u8,
    target: ?[]const u8,
    optimize: ?[]const u8,
    paths: []const u8,
    global_cache: []const u8,
    args: ?struct { count: usize, sha256: []const u8 },
    artifacts: []const struct { path: []const u8, kind: []const u8, size: u64, sha256: []const u8 },
};

test "a build that gives the same bytes gets a receipt, and one that does not loses it" {
    const f: *Fixture = try .init();
    defer f.deinit();
    for ([_][2][]const u8{ .{ "build.zig", build_source }, .{ "main.zig", main_source }, .{ "tool.zig", tool_source } }) |file| try f.write(file[0], file[1]);
    // The backend behind `debug` does not give the same bytes twice, see `repro.zig`.
    const options = [_][]const u8{ "--receipt", "receipt.json", "--target", "x86_64-linux", "--optimize", "small" };

    try expectContains(try f.run(0, "repro-check", &options), "1 artifacts are the same in both builds");
    const text = try f.read("receipt.json");
    try testing.expectEqual(text.len - 1, std.mem.findScalar(u8, text, '\n').?);
    try testing.expectEqual(null, std.mem.find(u8, text, f.root));
    const receipt = try std.json.parseFromSliceLeaky(Receipt, f.arena.allocator(), text, .{});
    try testing.expectEqualStrings("reproducible", receipt.verdict);
    try testing.expectEqualStrings(builtin.zig_version_string, receipt.compiler.version);
    try testing.expectEqual(64, receipt.compiler.sha256.len);
    try testing.expectEqualStrings("x86_64-linux", receipt.target.?);
    try testing.expectEqualStrings("small", receipt.optimize.?);
    try testing.expectEqualStrings("same", receipt.paths);
    try testing.expectEqual(1, receipt.artifacts.len);
    try testing.expectEqualStrings("bin/tiny", receipt.artifacts[0].path);
    try testing.expect(receipt.artifacts[0].size > 0);
    // Nothing is left behind but the lock.
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, ".zig-cache/gate/jig-repro", .{}));

    // An old pass must not outlive a failure, whatever kind it is.
    const different = try f.run(1, "repro-check", &(options ++ [_][]const u8{ "--", "-Dstamp" }));
    try expectContains(different, "the builds differ in 1 artifacts");
    try expectContains(different, "share/stamp: differs from byte offset ");
    try expectContains(different, " on (40 and 40 bytes)");
    try f.expectNoReceipt();

    try f.write("receipt.json", text);
    try expectContains(try f.run(1, "repro-check", &(options ++ [_][]const u8{ "--", "-Dnothing" })), "installs nothing");
    try f.expectNoReceipt();

    try f.write("receipt.json", text);
    try expectContains(try f.run(2, "repro-check", &(options ++ [_][]const u8{ "--", "--cache-dir", "shared" })), "cannot be passed on");
    try f.expectNoReceipt();

    try f.write("receipt.json", text);
    try f.write("main.zig", "pub fn main() void { missing(); }\n");
    const failed = try f.run(1, "repro-check", &options);
    try expectContains(failed, "the first build failed");
    try expectContains(failed, "use of undeclared identifier 'missing'");
    try f.expectNoReceipt();
}

/// A stand-in for the compiler. When it is asked who it is for the second time, the
/// builds are done, and it starts a check of its own in the same directory.
const nesting_compiler =
    \\#!/bin/sh
    \\if [ "$1" = build ]; then
    \\    mkdir -p "$3"
    \\    echo same > "$3/out"
    \\    : > built
    \\    exit 0
    \\fi
    \\if [ -e built ] && [ -z "$GATE_TEST_NESTED" ]; then
    \\    GATE_TEST_NESTED=1 "$GATE_TEST_PROGRAM" repro-check --zig ./zig --receipt old.json > nested 2>&1
    \\    echo "exit $?" >> nested
    \\fi
    \\echo '.{ .version = "1.0.0", .zig_exe = "zig", .lib_dir = "." }'
    \\
;

test "a receipt is written and deleted only by the check that holds the directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("zig", nesting_compiler);
    try f.tmp.dir.setFilePermissions(testing.io, "zig", .fromMode(0o755), .{});
    try f.write("old.json", "from the check that runs");
    try f.environ.put("GATE_TEST_PROGRAM", f.gate);
    try expectContains(try f.runWith("./zig", 0, "repro-check", &.{ "--receipt", "receipt.json" }), "1 artifacts are the same");
    try expectContains(try f.read("receipt.json"), "\"reproducible\"");
    const nested = try f.read("nested");
    try expectContains(nested, "gate: OtherCheckRuns");
    try expectContains(nested, "exit 2\n");
    try testing.expectEqualStrings("from the check that runs", try f.read("old.json"));
    // Without a directory to work in, there is no other check that could own it.
    try expectContains(try f.runWith("./zig", 2, "repro-check", &.{ "--receipt", "old.json", "--project", "no-such-directory" }), "gate: FileNotFound");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "old.json", .{}));
}

/// Writes down which global cache a build is given and what is in it, and then runs the
/// real compiler with the usual one. In an empty one, Zig first compiles its own build
/// system, which takes minutes.
const recording_compiler =
    \\#!/bin/sh
    \\if [ "$1" != build ]; then
    \\    echo '.{ .version = "1.0.0", .zig_exe = "zig", .lib_dir = "." }'
    \\    exit 0
    \\fi
    \\echo "$ZIG_GLOBAL_CACHE_DIR" >> caches
    \\ls "$ZIG_GLOBAL_CACHE_DIR" >> caches 2> /dev/null
    \\mkdir -p "$ZIG_GLOBAL_CACHE_DIR/used"
    \\unset ZIG_GLOBAL_CACHE_DIR
    \\if [ -n "$GATE_TEST_CACHE" ]; then export ZIG_GLOBAL_CACHE_DIR="$GATE_TEST_CACHE"; fi
    \\exec "$GATE_TEST_ZIG" "$@"
    \\
;

test "a fresh check fetches packages, and does not take what lies in the project" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    var archive: Io.Writer.Allocating = .init(arena);
    var tar: std.tar.Writer = .{ .underlying_writer = &archive.writer };
    // Zig 0.17.1 gives an archive with one directory around all of it two hashes.
    try tar.writeFileBytes("text", "from the archive\n", .{});
    try tar.writeFileBytes("other", "", .{});
    try tar.finishPedantically();
    try f.write("dep.tar", archive.written());
    const url = try arena.print("file://{s}/dep.tar", .{f.root});
    const fetched = try std.process.run(arena, testing.io, .{
        .argv = &.{ paths.zig, "fetch", "--pkg-dir", "fetched", url },
        .cwd = .{ .path = f.root },
        .environ_map = &f.environ,
    });
    errdefer std.debug.print("{s}\n", .{fetched.stderr});
    try testing.expect(fetched.term.success());
    const hash = std.mem.trimEnd(u8, fetched.stdout, "\r\n");

    const name = "fetcher";
    try f.write("build.zig.zon", try arena.print(
        \\.{{
        \\    .name = .{s},
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x{x},
        \\    .paths = .{{""}},
        \\    .dependencies = .{{ .dep = .{{ .url = "{s}", .hash = "{s}" }} }},
        \\}}
        \\
    , .{ name, @as(u64, std.hash.Crc32.hash(name)) << 32 | 1, url, hash }));
    try f.write("build.zig",
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    b.getInstallStep().dependOn(&b.addInstallFile(b.dependency("dep", .{}).path("text"), "text").step);
        \\}
        \\
    );
    const local = try arena.print("zig-pkg/{s}", .{hash});
    try f.tmp.dir.createDirPath(testing.io, local);
    try f.write(try arena.print("{s}/text", .{local}), "edited\n");

    try f.write("zig", recording_compiler);
    try f.tmp.dir.setFilePermissions(testing.io, "zig", .fromMode(0o755), .{});
    try f.environ.put("GATE_TEST_ZIG", paths.zig);
    try f.environ.put("GATE_TEST_CACHE", f.environ.get("ZIG_GLOBAL_CACHE_DIR") orelse "");
    _ = try f.runWith("./zig", 0, "repro-check", &.{ "--receipt", "receipt.json", "--global-cache", "fresh" });
    const receipt = try std.json.parseFromSliceLeaky(Receipt, arena, try f.read("receipt.json"), .{});
    try testing.expectEqual(1, receipt.artifacts.len);
    try testing.expectEqual("from the archive\n".len, receipt.artifacts[0].size);
    // Both had the same path, and nothing was in it.
    const cache = try std.fs.path.join(arena, &.{ f.root, ".zig-cache/gate/jig-repro/build/global" });
    try testing.expectEqualStrings(try arena.print("{s}\n{s}\n", .{ cache, cache }), try f.read("caches"));

    // The real compiler goes by that variable.
    try f.environ.put("ZIG_GLOBAL_CACHE_DIR", cache);
    const env = try std.process.run(arena, testing.io, .{ .argv = &.{ paths.zig, "env" }, .cwd = .{ .path = f.root }, .environ_map = &f.environ });
    try expectContains(env.stdout, "jig-repro/build/global");
}
