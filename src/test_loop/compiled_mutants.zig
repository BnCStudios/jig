//! Mutants that the compiler puts into a single test binary, for `ztest witness`.
//!
//! A compiler with `--emit-mutants=` compiles every mutant at once, writes a manifest of
//! them, and lets an environment variable pick the one that is live. So there is one
//! compile for all mutants, and no source file changes.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const probe = @import("../effects/probe.zig");
const zon = @import("../effects/zon.zig");
const runner = @import("runner.zig");
const witness = @import("witness.zig");

const MAX_HELP_BYTES: usize = 1024 * 1024;
const MAX_MANIFEST_BYTES: usize = 64 * 1024 * 1024;
const manifest_version: u32 = 1;
/// Version 1 has no other. Under another name the tests would run with whatever mutant
/// the caller has set.
const manifest_env_var = "ZIG_MUTANT_ID";
/// Where the compiler puts what it makes, so projects ignore it already.
const tmp_parent = ".zig-cache/tmp";

pub const Mutant = struct {
    id: u32,
    file: []const u8,
    line: u32,
    col: u32,
    fn_name: []const u8,
    kind: []const u8,
    original: []const u8,
    mutated: []const u8,
};

const Manifest = struct {
    version: u32,
    env_var: []const u8,
    mutants: []const Mutant,
};

/// A test binary with mutants. `deinit` deletes it.
pub const Program = struct {
    dir: Io.Dir,
    tmp: []const u8,
    exe: []const u8,
    environ: Environ.Map,
    env_var: []const u8,
    /// Those on the changed lines, by id. Each `file` is spelled as in the ranges.
    mutants: []const Mutant = &.{},

    pub fn deinit(program: *Program, io: Io) void {
        program.dir.deleteTree(io, program.tmp) catch {};
        program.environ.deinit();
        program.* = undefined;
    }

    /// Runs the tests with the mutant `id`, or with none for 0. Null when out of time.
    pub fn run(program: *Program, gpa: Allocator, io: Io, options: *const witness.Options, id: u32) !?std.process.Child.Term {
        var buffer: [16]u8 = undefined;
        try program.environ.put(program.env_var, std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
        var captures: [2]runner.Capture = .{ .{}, .{} };
        defer for (&captures) |*capture| capture.deinit(gpa);
        return witness.execute(gpa, io, options, &.{program.exe}, &program.environ, &captures);
    }
};

/// Compiles the tests once with all mutants. Null when the source has to be rewritten
/// instead: the command is more than a plain `zig test`, the compiler has no
/// `--emit-mutants=`, or it left out a file with changed operators, as it does for code
/// that no test reaches.
pub fn compile(gpa: Allocator, arena: Allocator, io: Io, options: *const witness.Options, files: []const witness.SourceFile) !?Program {
    const environ = options.environ orelse return null;
    const command = try directCommand(arena, options.command) orelse return null;
    if (!try hasMutants(arena, io, options, command[0])) return null;

    try options.dir.createDirPath(io, tmp_parent);
    var token: [8]u8 = undefined;
    try io.randomSecure(&token);
    const tmp = try arena.print(tmp_parent ++ "/ztest-mutants-{x}", .{&token});
    var program: Program = .{
        .dir = options.dir,
        .tmp = tmp,
        .exe = try arena.print("{s}/test", .{tmp}),
        .environ = try environ.clone(gpa),
        .env_var = "",
    };
    var is_kept = false;
    defer if (!is_kept) program.deinit(io);
    try options.dir.createDirPath(io, tmp);

    const manifest_path = try arena.print("{s}/mutants.zon", .{tmp});
    const argv = try std.mem.concat(arena, []const u8, &.{ command, &.{
        try arena.print("--emit-mutants={s}", .{manifest_path}),
        try arena.print("-femit-bin={s}", .{program.exe}),
        "--test-no-exec",
    } });
    var captures: [2]runner.Capture = .{ .{}, .{} };
    defer for (&captures) |*capture| capture.deinit(gpa);
    const term = try witness.execute(gpa, io, options, argv, environ, &captures) orelse return error.BaselineTimeout;
    if (!term.success()) {
        if (options.command_failure) |failure| failure.record(term, &captures);
        return error.MutantCompileFailed;
    }

    const source = options.dir.readFileAllocOptions(io, manifest_path, arena, .limited(MAX_MANIFEST_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return error.InvalidManifest,
        else => |e| return e,
    };
    const manifest = try parseManifest(gpa, arena, source);
    program.env_var = manifest.env_var;
    program.mutants = try select(arena, try options.dir.realPathFileAlloc(io, ".", arena), manifest.mutants, options.ranges);
    for (files) |file| {
        if (file.found > 0 and !hasFile(program.mutants, file.path)) return null;
    }
    is_kept = true;
    return program;
}

fn hasFile(mutants: []const Mutant, path: []const u8) bool {
    for (mutants) |mutant| if (std.mem.eql(u8, mutant.file, path)) return true;
    return false;
}

/// A compiler that cannot be asked is one without mutants. Running the command says why.
fn hasMutants(arena: Allocator, io: Io, options: *const witness.Options, zig: []const u8) !bool {
    const result = std.process.run(arena, io, .{
        .argv = &.{ zig, "test", "--help" },
        .cwd = .{ .dir = options.dir },
        .environ_map = options.environ,
        .stdout_limit = .limited(MAX_HELP_BYTES),
        .stderr_limit = .limited(MAX_HELP_BYTES),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return false,
    };
    return result.term.success() and probe.Features.parse(result.stdout).mutants;
}

fn parseManifest(gpa: Allocator, arena: Allocator, source: [:0]const u8) !Manifest {
    zon.check(source) catch return error.InvalidManifest;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(Manifest, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => return error.InvalidManifest,
    };
    if (manifest.version != manifest_version) return error.UnsupportedManifestVersion;
    if (!std.mem.eql(u8, manifest.env_var, manifest_env_var)) return error.InvalidManifest;
    var ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (manifest.mutants) |mutant| {
        // INVARIANT: 0 is the baseline, and a shared id would give one verdict to two mutants.
        if (mutant.id == 0 or (try ids.getOrPut(arena, mutant.id)).found_existing) return error.InvalidManifest;
    }
    return manifest;
}

/// The mutants on lines of `ranges`, by id. The compiler may spell paths from the root
/// of the file system, and the ranges from `root`.
fn select(arena: Allocator, root: []const u8, mutants: []const Mutant, ranges: []const witness.LineRange) ![]const Mutant {
    const range_paths = try arena.alloc([]const u8, ranges.len);
    for (range_paths, ranges) |*path, range| path.* = try std.fs.path.resolveAlloc(arena, &.{ root, range.path });
    var selected: std.ArrayList(Mutant) = .empty;
    for (mutants) |mutant| {
        const path = try std.fs.path.resolveAlloc(arena, &.{ root, mutant.file });
        for (range_paths, ranges) |range_path, range| {
            if (mutant.line < range.start or mutant.line > range.end or !std.mem.eql(u8, path, range_path)) continue;
            var found = mutant;
            found.file = range.path;
            try selected.append(arena, found);
            break;
        }
    }
    std.mem.sort(Mutant, selected.items, {}, struct {
        fn lessThan(_: void, a: Mutant, b: Mutant) bool {
            return a.id < b.id;
        }
    }.lessThan);
    return selected.items;
}

/// Arguments that decide what happens to the binary, or can hide such arguments.
const declined = [_][]const u8{ "@", "-femit-bin", "-fno-emit-bin", "-ffuzz", "--test-no-exec", "--test-cmd", "--listen", "--emit-mutants" };

/// The words of a command that is `zig test` itself, without anything left to a shell.
fn directCommand(arena: Allocator, command: []const u8) Allocator.Error!?[]const []const u8 {
    const words = try plainWords(arena, command) orelse return null;
    if (words.len < 3 or !std.mem.eql(u8, words[1], "test")) return null;
    if (!std.mem.startsWith(u8, std.fs.path.basename(words[0]), "zig")) return null;
    for (words[2..]) |word| {
        if (std.mem.eql(u8, word, "--")) return null;
        for (declined) |start| if (std.mem.startsWith(u8, word, start)) return null;
    }
    return words;
}

/// Splits a shell command. Null when a shell would do more than split it.
fn plainWords(arena: Allocator, command: []const u8) Allocator.Error!?[]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var quote: u8 = 0;
    const text = std.mem.trim(u8, command, " \t\n");
    for (text) |byte| {
        if (quote != 0) {
            if (byte == quote) {
                quote = 0;
                continue;
            }
            if (quote == '"' and std.mem.findScalar(u8, "$`\\", byte) != null) return null;
        } else switch (byte) {
            ' ', '\t' => {
                if (in_word) try words.append(arena, try word.toOwnedSlice(arena));
                in_word = false;
                continue;
            },
            '\'', '"' => {
                quote = byte;
                in_word = true;
                continue;
            },
            '\n', '$', '`', '\\', ';', '&', '|', '<', '>', '(', ')', '*', '?', '[', '{', '~', '#', '!' => return null,
            else => {},
        }
        in_word = true;
        try word.append(arena, byte);
    }
    if (quote != 0) return null;
    if (in_word) try words.append(arena, try word.toOwnedSlice(arena));
    return words.items;
}

const testing = std.testing;

test "only a plain zig test is compiled with mutants" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualDeep(
        @as(?[]const []const u8, &.{ "/opt/zig-bnc", "test", "a b.zig", "--test-filter", "it's $1", "" }),
        try directCommand(arena, " /opt/zig-bnc  test 'a b'.zig --test-filter \"it's \"'$1' ''\n"),
    );
    for ([_][]const u8{
        "",                               "zig test",              "zig build test",
        "A=b zig test a.zig",             "env zig test a.zig",    "sh test a.zig",
        "zig test a.zig | cat",           "zig test a.zig; true",  "zig test a.zig\ntrue",
        "zig test $FILE",                 "zig test \"$FILE\"",    "zig test a\\ b.zig",
        "zig test *.zig",                 "zig test 'a.zig",       "zig test @args.rsp",
        "zig test a.zig -fno-emit-bin",   "zig test a.zig -- --x", "zig test a.zig --test-no-exec",
        "zig test a.zig --test-cmd qemu", "zig test a.zig > log",
    }) |command| {
        errdefer std.debug.print("{s}\n", .{command});
        try testing.expectEqual(null, try directCommand(arena, command));
    }
}

fn manifestSource(comptime version: []const u8, comptime env_var: []const u8, comptime ids: []const []const u8) [:0]const u8 {
    comptime var text: [:0]const u8 = ".{ .version = " ++ version ++ ", .env_var = \"" ++ env_var ++ "\", .mutants = .{";
    inline for (ids) |id| text = text ++ ".{ .id = " ++ id ++ ", .file = \"a.zig\", .line = 1, .col = 2, .fn_name = \"f\", .kind = \"k\", .original = \"<\", .mutated = \"<=\" },";
    return text ++ "} }";
}

test "a manifest needs a known version, the variable of that version and ids of its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try parseManifest(testing.allocator, arena, manifestSource("1", "ZIG_MUTANT_ID", &.{ "1", "2" }));
    try testing.expectEqual(2, good.mutants.len);
    try testing.expectEqualDeep(Mutant{ .id = 2, .file = "a.zig", .line = 1, .col = 2, .fn_name = "f", .kind = "k", .original = "<", .mutated = "<=" }, good.mutants[1]);
    try testing.expectEqual(0, (try parseManifest(testing.allocator, arena, manifestSource("1", "ZIG_MUTANT_ID", &.{}))).mutants.len);
    const Case = struct { anyerror, [:0]const u8 };
    for ([_]Case{
        .{ error.UnsupportedManifestVersion, manifestSource("2", "X", &.{"1"}) },
        .{ error.InvalidManifest, manifestSource("1", "", &.{"1"}) },
        .{ error.InvalidManifest, manifestSource("1", "A=B", &.{"1"}) },
        .{ error.InvalidManifest, manifestSource("1", "CI", &.{"1"}) },
        .{ error.InvalidManifest, manifestSource("1", "zig_mutant_id", &.{"1"}) },
        .{ error.InvalidManifest, manifestSource("1", "ZIG_MUTANT_ID", &.{"0"}) },
        .{ error.InvalidManifest, manifestSource("1", "ZIG_MUTANT_ID", &.{ "3", "3" }) },
        .{ error.InvalidManifest, ".{ .version = 1 }" },
        .{ error.InvalidManifest, "" },
    }) |case| try testing.expectError(case[0], parseManifest(testing.allocator, arena, case[1]));
}

test "a deeply nested manifest is an error, and no stack overflow" {
    for ([_]usize{ 7_000, 20_000, 50_000 }) |levels| {
        const source = try zon.nested(testing.allocator, levels);
        defer testing.allocator.free(source);
        try testing.expectError(error.InvalidManifest, parseManifest(testing.failing_allocator, testing.failing_allocator, source));
    }
}

test "mutants are selected by line, for any spelling of a path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const base: Mutant = .{ .id = 0, .file = "", .line = 0, .col = 1, .fn_name = "f", .kind = "k", .original = "", .mutated = "" };
    const Spec = struct { u32, []const u8, u32 };
    var mutants: [7]Mutant = undefined;
    for (&mutants, [_]Spec{
        .{ 9, "src/a.zig", 3 },
        .{ 1, "/p/src/a.zig", 2 },
        .{ 2, "./src/../src/a.zig", 3 },
        .{ 3, "src/a.zig", 1 },
        .{ 4, "src/a.zig", 4 },
        .{ 5, "a.zig", 2 },
        .{ 6, "/q/src/a.zig", 2 },
    }) |*mutant, spec| {
        mutant.* = base;
        mutant.id, mutant.file, mutant.line = spec;
    }
    const selected = try select(arena_state.allocator(), "/p", &mutants, &.{
        .{ .path = "src/a.zig", .start = 2, .end = 3 },
        .{ .path = "src/a.zig", .start = 3, .end = 3 },
    });
    try testing.expectEqual(3, selected.len);
    for (selected, [_]u32{ 1, 2, 9 }) |mutant, id| {
        try testing.expectEqual(id, mutant.id);
        try testing.expectEqualStrings("src/a.zig", mutant.file);
    }
}

/// A project whose compiler and test binary are scripts. The compiler logs each compile.
const Mock = struct {
    tmp: testing.TmpDir,
    environ: Environ.Map,

    const source = "const a = 1;\nfn f(x: u8) bool {\n    return x == 1;\n}\nfn g(x: u8) bool {\n    return x < 1;\n}\nfn h(x: u8) bool {\n    return x > 1;\n}\n";
    const all: []const witness.LineRange = &.{.{ .path = "a.zig", .start = 1, .end = 10 }};
    const with_flag = "  --emit-mutants=[path]  Write mutants";
    const good_manifest =
        \\.{ .version = 1, .env_var = "ZIG_MUTANT_ID", .mutants = .{
        \\    .{ .id = 1, .file = "a.zig", .line = 3, .col = 14, .fn_name = "f", .kind = "cmp_eq_ne", .original = "==", .mutated = "!=" },
        \\    .{ .id = 2, .file = "a.zig", .line = 6, .col = 14, .fn_name = "g", .kind = "cmp_lt_le", .original = "<", .mutated = "<=" },
        \\    .{ .id = 3, .file = "a.zig", .line = 9, .col = 14, .fn_name = "h", .kind = "cmp_gt_ge", .original = ">", .mutated = ">=" },
        \\    .{ .id = 4, .file = "b.zig", .line = 1, .col = 1, .fn_name = "i", .kind = "cmp_eq_ne", .original = "==", .mutated = "!=" },
        \\} }
        \\
    ;
    /// Kills the first mutant, misses the second and hangs on the third.
    const good_tests = "case $ZIG_MUTANT_ID in 0|2) exit 0;; 1) exit 1;; 3) exec sleep 30;; esac; exit 1";

    fn init(mock: *Mock, help: []const u8, manifest: []const u8, tests: []const u8) !void {
        mock.* = .{ .tmp = testing.tmpDir(.{}), .environ = try testing.environ.createMap(testing.allocator) };
        errdefer mock.deinit();
        // INVARIANT: The tests have to see 0 for the baseline, and not what the caller has.
        try mock.environ.put("ZIG_MUTANT_ID", "77");
        const dir = mock.tmp.dir;
        try dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = source });
        try dir.writeFile(testing.io, .{ .sub_path = "manifest.zon", .data = manifest });
        try dir.writeFile(testing.io, .{ .sub_path = "help.txt", .data = help });
        var buffer: [512]u8 = undefined;
        try mock.script("tests", try std.fmt.bufPrint(&buffer, "echo \"$ZIG_MUTANT_ID\" >> runs\n{s}", .{tests}));
        try mock.script("zig",
            \\if [ "$2" = --help ]; then cat help.txt; exit 0; fi
            \\echo "$*" >> compiles
            \\[ ! -e broken ] || { echo "a.zig:1:1: error: broken" >&2; exit 1; }
            \\case "$*" in
            \\*--emit-mutants=*) ;;
            \\*) grep -q "x == 1" a.zig && grep -q "x > 1" a.zig; exit;;
            \\esac
            \\for arg; do case $arg in
            \\--emit-mutants=*) cp manifest.zon "${arg#*=}";;
            \\-femit-bin=*) cp tests "${arg#*=}";;
            \\esac; done
            \\
        );
    }

    fn deinit(mock: *Mock) void {
        mock.environ.deinit();
        mock.tmp.cleanup();
    }

    fn script(mock: *Mock, path: []const u8, body: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        try mock.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = try std.fmt.bufPrint(&buffer, "#!/bin/sh\n{s}\n", .{body}) });
        try mock.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0o755), .{});
    }

    fn run(mock: *Mock, options: witness.Options) !witness.Report {
        var all_options = options;
        all_options.dir = mock.tmp.dir;
        all_options.environ = &mock.environ;
        return witness.run(testing.allocator, testing.io, all_options);
    }

    fn expectFile(mock: *Mock, path: []const u8, wanted: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        try testing.expectEqualStrings(wanted, try mock.tmp.dir.readFile(testing.io, path, &buffer));
    }

    fn expectCompiles(mock: *Mock, wanted: usize) !void {
        var buffer: [4096]u8 = undefined;
        try testing.expectEqual(wanted, std.mem.countScalar(u8, try mock.tmp.dir.readFile(testing.io, "compiles", &buffer), '\n'));
    }

    /// The binary and the manifest are gone, whatever happened.
    fn expectClean(mock: *Mock) !void {
        var dir = mock.tmp.dir.openDir(testing.io, tmp_parent, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer dir.close(testing.io);
        var entries = dir.iterate();
        try testing.expectEqual(null, try entries.next(testing.io));
    }
};

test "one compiled binary runs once for each mutant" {
    var mock: Mock = undefined;
    try mock.init(Mock.with_flag, Mock.good_manifest, Mock.good_tests);
    defer mock.deinit();
    var report = try mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig", .timeout_ms = 5_000 });
    defer report.deinit();
    try mock.expectCompiles(1);
    try mock.expectFile("runs", "0\n1\n2\n3\n");
    try mock.expectFile("a.zig", Mock.source);
    try mock.expectClean();

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report.write(&out.writer, .text);
    try testing.expectEqualStrings(
        \\KILLED a.zig:3:cmp_eq_ne: `==` -> `!=` (mutant 1, column 14, in f)
        \\SURVIVED a.zig:6:cmp_lt_le: `<` -> `<=` (mutant 2, column 14, in g)
        \\TIMED-OUT a.zig:9:cmp_gt_ge: `>` -> `>=` (mutant 3, column 14, in h)
        \\witness: 3 tested, 1 killed, 1 survived, 0 compile_error, 1 timeout, 0 not run; compiled once, no file changed
        \\
    , out.written());

    out.clearRetainingCapacity();
    try report.write(&out.writer, .json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("compiled", root.get("mode").?.string);
    try testing.expectEqual(1, root.get("survivors").?.array.items.len);
    try testing.expectEqualStrings("<=", root.get("survivors").?.array.items[0].object.get("mutated").?.string);
    const mutants = root.get("mutants").?.array.items;
    try testing.expectEqual(3, mutants.len);
    for (mutants, [_][]const u8{ "killed", "survived", "timeout" }) |mutant, verdict| {
        try testing.expectEqualStrings(verdict, mutant.object.get("verdict").?.string);
    }
    try testing.expectEqualStrings("cmp_eq_ne", mutants[0].object.get("kind").?.string);
}

test "the budget and the ranges limit the mutants that run" {
    var mock: Mock = undefined;
    try mock.init(Mock.with_flag, Mock.good_manifest, Mock.good_tests);
    defer mock.deinit();
    var report = try mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig", .max_mutations = 1 });
    defer report.deinit();
    try testing.expectEqual(1, report.tested());
    try testing.expectEqual(2, report.notRun());
    var second = try mock.run(.{ .ranges = &.{.{ .path = "a.zig", .start = 5, .end = 7 }}, .command = "./zig test a.zig" });
    defer second.deinit();
    try mock.expectFile("runs", "0\n1\n0\n2\n");
}

test "a mutant that ends the tests by a signal is killed" {
    var mock: Mock = undefined;
    try mock.init(Mock.with_flag, Mock.good_manifest, "[ $ZIG_MUTANT_ID = 0 ] || kill -KILL $$");
    defer mock.deinit();
    var report = try mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig" });
    defer report.deinit();
    try testing.expectEqual(3, report.counts.get(.killed));
}

test "a mutant that closes its output is still held to the time limit" {
    for ([_][]const u8{ "exec >/dev/null 2>&1", "exec >&- 2>&-" }) |close| {
        var mock: Mock = undefined;
        var buffer: [128]u8 = undefined;
        try mock.init(Mock.with_flag, Mock.good_manifest, try std.fmt.bufPrint(&buffer, "[ $ZIG_MUTANT_ID = 0 ] && exit 0; {s}; sleep 30; exit 1", .{close}));
        defer mock.deinit();
        const begin = Io.Clock.awake.now(testing.io);
        var report = try mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig", .timeout_ms = 1_000, .max_mutations = 1 });
        defer report.deinit();
        try testing.expectEqual(1, report.counts.get(.timeout));
        try testing.expect(begin.durationTo(Io.Clock.awake.now(testing.io)).toSeconds() < 20);
    }
}

test "a mutant that closes its output and ends in time has its own verdict" {
    var mock: Mock = undefined;
    try mock.init(Mock.with_flag, Mock.good_manifest, "[ $ZIG_MUTANT_ID = 0 ] && exit 0; exec >&- 2>&-; sleep 0.2; [ $ZIG_MUTANT_ID = 2 ]");
    defer mock.deinit();
    var report = try mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig" });
    defer report.deinit();
    try testing.expectEqual(2, report.counts.get(.killed));
    try testing.expectEqual(1, report.counts.get(.survived));
}

test "a manifest cannot leave a mutant of the caller live" {
    const manifest = comptime manifestSource("1", "CI", &.{"1"});
    var mock: Mock = undefined;
    try mock.init(Mock.with_flag, manifest, Mock.good_tests);
    defer mock.deinit();
    try mock.environ.put("ZIG_MUTANT_ID", "42");
    try testing.expectError(error.InvalidManifest, mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig" }));
    try testing.expectError(error.FileNotFound, mock.tmp.dir.access(testing.io, "runs", .{}));
    try mock.expectClean();
}

test "a binary that fails without a mutant proves nothing" {
    const Case = struct { anyerror, []const u8, u32 };
    for ([_]Case{
        .{ error.BaselineFailed, "exit 1", 30_000 },
        .{ error.BaselineFailed, "kill -KILL $$", 30_000 },
        .{ error.BaselineTimeout, "exec sleep 30", 3_000 },
    }) |case| {
        var mock: Mock = undefined;
        try mock.init(Mock.with_flag, Mock.good_manifest, case[1]);
        defer mock.deinit();
        try testing.expectError(case[0], mock.run(.{ .ranges = Mock.all, .command = "./zig test a.zig", .timeout_ms = case[2] }));
        try mock.expectFile("runs", "0\n");
        try mock.expectClean();
    }
}

test "a broken compile or manifest is an error" {
    var mock: Mock = undefined;
    try mock.init(Mock.with_flag, "not zon", Mock.good_tests);
    defer mock.deinit();
    const command = "./zig test a.zig";
    try testing.expectError(error.InvalidManifest, mock.run(.{ .ranges = Mock.all, .command = command }));
    try mock.tmp.dir.writeFile(testing.io, .{ .sub_path = "broken", .data = "" });
    var failure: witness.CommandFailure = .{};
    try testing.expectError(error.MutantCompileFailed, mock.run(.{ .ranges = Mock.all, .command = command, .command_failure = &failure }));
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try failure.writeOutput(&out.writer);
    try testing.expectEqualStrings("a.zig:1:1: error: broken\n", out.written());
    try mock.expectClean();
}

test "the source is rewritten when the compiler or the command does not allow mutants" {
    const other_file = ".{ .version = 1, .env_var = \"ZIG_MUTANT_ID\", .mutants = .{} }";
    const Case = struct { []const u8, []const u8, []const u8, usize };
    for ([_]Case{
        .{ "  --emit-mutants-summary\n  -femit-bin[=path]\n", Mock.good_manifest, "./zig test a.zig", 4 },
        .{ Mock.with_flag, Mock.good_manifest, "./zig test a.zig && true", 4 },
        .{ Mock.with_flag, other_file, "./zig test a.zig", 5 },
    }) |case| {
        var mock: Mock = undefined;
        try mock.init(case[0], case[1], Mock.good_tests);
        defer mock.deinit();
        var report = try mock.run(.{ .ranges = Mock.all, .command = case[2] });
        defer report.deinit();
        try testing.expectEqual(null, report.mutants);
        try testing.expectEqual(2, report.counts.get(.killed));
        try testing.expectEqual(1, report.counts.get(.survived));
        try testing.expectError(error.FileNotFound, mock.tmp.dir.access(testing.io, "runs", .{}));
        try mock.expectCompiles(case[3]);
        try mock.expectFile("a.zig", Mock.source);
        try mock.expectClean();
    }
}
