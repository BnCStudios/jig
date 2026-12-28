//! Builds a project twice, each time from nothing, and compares the outputs.
//!
//! Each build gets a new output directory and a new local cache, so the second one
//! cannot be answered from the first one's cache. By default both use the same
//! path, one after the other: the first output is copied away and its cache is
//! deleted before the second build starts. The global cache is shared unless
//! `fresh` is asked for, see `repro.GlobalCache`.
//!
//! Everything is made in `<work>/jig-repro`, which is deleted before and after. A
//! lock keeps a second check out of it, and a marker in it tells it from a directory
//! that only has the same name: without the marker, nothing is deleted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Environ = std.process.Environ;
const Io = std.Io;
const repro = @import("repro.zig");
const run = @import("run.zig");

const READ_BYTES: usize = 64 * 1024;
const work_name = "jig-repro";
const lock_name = "jig-repro.lock";
/// In `work_name`, from right after it is made until all else in it is gone.
const marker_name = ".jig-repro-owned";
const marker_text = "Made by `gate repro-check`, which deletes this directory with all that is in it.\n";
/// How often a directory is moved before giving up. On Windows, a virus scanner
/// can hold a new file open for a moment.
const MOVE_ATTEMPTS: usize = 50;
const MOVE_PAUSE_MS: i64 = 100;

pub const Request = struct {
    /// Path of the compiler, or a name to look up in `PATH`.
    zig: []const u8,
    /// Absolute path of the directory with `build.zig`.
    project: []const u8,
    environ: *const Environ.Map,
    target: ?[]const u8 = null,
    optimize: ?[]const u8 = null,
    /// More arguments for `zig build`, see `repro.refuseArg`.
    args: []const []const u8 = &.{},
    paths: repro.Paths = .same,
    global_cache: repro.GlobalCache = .shared,
    /// For each build.
    timeout: Io.Clock.Duration,
};

pub const Result = union(enum) {
    reproducible: []const repro.Artifact,
    different: []const repro.Difference,
    /// Both builds passed and installed nothing.
    no_artifacts,
    build_failed: struct {
        build: Which,
        term: std.process.Child.Term,
        /// The end of what it wrote to stderr.
        said: []const u8,
    },
};

pub const Which = enum { first, second };

/// The directory to work in, held by one check. Its receipt is deleted and written
/// while it is held. So a check that passed cannot write its receipt after a later one
/// has failed.
pub const Work = struct {
    /// Absolute.
    path: []const u8,
    dir: Dir,
    lock: Io.File,

    /// Fails with `error.OtherCheckRuns` when another check holds it.
    pub fn open(io: Io, path: []const u8) !Work {
        try Dir.cwd().createDirPath(io, path);
        var dir = try Dir.cwd().openDir(io, path, .{});
        errdefer dir.close(io);
        const lock = dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => return error.OtherCheckRuns,
            else => |e| return e,
        };
        return .{ .path = path, .dir = dir, .lock = lock };
    }

    pub fn close(self: *Work, io: Io) void {
        self.lock.close(io);
        self.dir.close(io);
        self.* = undefined;
    }

    /// Makes an empty `jig-repro`, in place of one that an earlier check left.
    fn claim(self: *const Work, arena: Allocator, io: Io, project: []const u8) !Dir {
        if (self.dir.realPathFileAlloc(io, work_name, arena)) |found| {
            const real_project = try Dir.cwd().realPathFileAlloc(io, project, arena);
            if (isInside(found, real_project)) return error.WorkHoldsProject;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
        try self.clear(io);
        try self.dir.createDir(io, work_name, .default_dir);
        var made = try self.dir.openDir(io, work_name, .{});
        errdefer made.close(io);
        try made.writeFile(io, .{ .sub_path = marker_name, .data = marker_text });
        return made;
    }

    /// Deletes `jig-repro` if a check has made it, or if it is empty. The marker goes
    /// last, so that one that was cut short can be done again.
    fn clear(self: *const Work, io: Io) !void {
        if (self.dir.deleteDir(io, work_name)) |_| return else |err| switch (err) {
            error.FileNotFound => return,
            error.DirNotEmpty => {},
            // A file, or a link to who knows where.
            error.NotDir => return error.WorkNotOwned,
            else => |e| return e,
        }
        {
            var dir = try self.dir.openDir(io, work_name, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(io);
            var buffer: [marker_text.len + 1]u8 = undefined;
            const marker = dir.readFile(io, marker_name, &buffer) catch |err| switch (err) {
                error.FileNotFound => return error.WorkNotOwned,
                else => |e| return e,
            };
            if (!std.mem.eql(u8, marker, marker_text)) return error.WorkNotOwned;
            // Some systems leave entries out of a list that gets shorter.
            var is_empty = false;
            while (!is_empty) {
                is_empty = true;
                var it = dir.iterate();
                while (try it.next(io)) |entry| {
                    if (std.mem.eql(u8, entry.name, marker_name)) continue;
                    is_empty = false;
                    try dir.deleteTree(io, entry.name);
                }
            }
            try dir.deleteFile(io, marker_name);
        }
        try self.dir.deleteDir(io, work_name);
    }

    /// Has to come before anything that can fail, so that an old pass is not taken
    /// for a new one.
    pub fn dropReceipt(_: *const Work, io: Io, path: []const u8) !void {
        return dropUnheld(io, path);
    }

    pub fn writeReceipt(_: *const Work, arena: Allocator, io: Io, path: []const u8, receipt: *const repro.Receipt) !void {
        var text: Io.Writer.Allocating = .init(arena);
        try receipt.write(&text.writer);
        if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
        var file = try Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, text.written());
        try file.replace(io);
    }
};

/// Whether `path` is `parent` or below it. Both are absolute and without links.
fn isInside(parent: []const u8, path: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, path, std.mem.trimEnd(u8, parent, std.fs.path.sep_str)) orelse return false;
    return rest.len == 0 or std.fs.path.isSep(rest[0]);
}

/// Builds twice and compares. The result is allocated in `arena`.
pub fn check(arena: Allocator, io: Io, work: *const Work, request: *const Request) !Result {
    var base_dir = try work.claim(arena, io, request.project);
    defer {
        base_dir.close(io);
        work.clear(io) catch {};
    }
    const base = try std.fs.path.join(arena, &.{ work.path, work_name });

    for ([_]Which{ .first, .second }) |which| {
        const name = switch (request.paths) {
            .same => "build",
            .different => @tagName(which),
        };
        // Fails when it exists, so no build starts from something left behind.
        try base_dir.createDir(io, name, .default_dir);
        const root = try std.fs.path.join(arena, &.{ base, name });
        var environ = try environment(arena, request, root);
        const ended = try run.execute(arena, io, &.{
            .argv = try arguments(arena, request, root),
            .cwd = request.project,
            .environ = &environ,
            .timeout = request.timeout,
        });
        if (!ended.term.success()) return .{ .build_failed = .{ .build = which, .term = ended.term, .said = run.tail(ended.stderr) } };
        // A build without output does not make the directory.
        const out = try std.fs.path.join(arena, &.{ name, "out" });
        try base_dir.createDirPath(io, out);
        try move(io, base_dir, out, if (which == .first) "out-moved" else "out-second");
        try base_dir.deleteTree(io, name);
        if (which == .first) try copyOutput(arena, io, base_dir, "out-moved", "out-first");
    }
    var first = try base_dir.openDir(io, "out-first", .{ .iterate = true });
    defer first.close(io);
    var second = try base_dir.openDir(io, "out-second", .{ .iterate = true });
    defer second.close(io);
    return compare(arena, io, first, second);
}

fn arguments(arena: Allocator, request: *const Request, root: []const u8) Allocator.Error![]const []const u8 {
    const join = std.fs.path.join;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        request.zig,   "build",
        "--prefix",    try join(arena, &.{ root, "out" }),
        "--cache-dir", try join(arena, &.{ root, "cache" }),
    });
    // Zig unpacks packages into the project, and takes what it finds there unchecked.
    if (request.global_cache == .fresh) try argv.appendSlice(arena, &.{ "--pkg-dir", try join(arena, &.{ root, "packages" }) });
    if (request.target) |target| try argv.append(arena, try arena.print("-Dtarget={s}", .{target}));
    if (request.optimize) |optimize| try argv.append(arena, try arena.print("-Doptimize={s}", .{optimize}));
    try argv.appendSlice(arena, request.args);
    return argv.items;
}

fn environment(arena: Allocator, request: *const Request, root: []const u8) !Environ.Map {
    var environ = try request.environ.clone(arena);
    // `zig build` has no option for it.
    if (request.global_cache == .fresh) try environ.put("ZIG_GLOBAL_CACHE_DIR", try std.fs.path.join(arena, &.{ root, "global" }));
    return environ;
}

fn move(io: Io, dir: Dir, from: []const u8, to: []const u8) !void {
    for (0..MOVE_ATTEMPTS) |_| {
        return dir.rename(from, dir, to, io) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.FileBusy => {
                try io.sleep(.fromMilliseconds(MOVE_PAUSE_MS), .awake);
                continue;
            },
            else => |e| return e,
        };
    }
    return error.CannotMoveOutput;
}

/// Copies the contents of all files. A build can install a hard link to a file that the
/// next build writes again, and that would change an output that was only moved.
fn copyOutput(arena: Allocator, io: Io, base: Dir, from_name: []const u8, to_name: []const u8) !void {
    try base.createDir(io, to_name, .default_dir);
    var from = try base.openDir(io, from_name, .{ .iterate = true });
    defer from.close(io);
    var to = try base.openDir(io, to_name, .{});
    defer to.close(io);
    for (try list(arena, io, from)) |entry| switch (entry.kind) {
        .file => try from.copyFile(entry.path, to, entry.path, io, .{ .permissions = .default_file, .make_path = true }),
        // The target of a link cannot be changed in place.
        .link => {
            if (std.fs.path.dirnamePosix(entry.path)) |parent| try to.createDirPath(io, parent);
            try from.rename(entry.path, to, entry.path, io);
        },
    };
}

/// Compares two output directories, which must be open for iteration.
pub fn compare(arena: Allocator, io: Io, first: Dir, second: Dir) !Result {
    var artifacts: std.ArrayList(repro.Artifact) = .empty;
    var differences: std.ArrayList(repro.Difference) = .empty;
    var pairs: repro.Pairs = .{ .first = try list(arena, io, first), .second = try list(arena, io, second) };
    while (pairs.next()) |pair| switch (pair) {
        .first => |entry| try differences.append(arena, .{ .path = entry.path, .how = .only_in_first }),
        .second => |entry| try differences.append(arena, .{ .path = entry.path, .how = .only_in_second }),
        .both => |both| {
            const path = both[0].path;
            if (both[0].kind != both[1].kind) {
                try differences.append(arena, .{ .path = path, .how = .kind });
                continue;
            }
            var comparison: repro.Comparison = .{};
            switch (both[0].kind) {
                .file => try compareFiles(io, &comparison, first, second, path),
                .link => {
                    var buffers: [2][Dir.max_path_bytes]u8 = undefined;
                    const a = try first.readLink(io, path, &buffers[0]);
                    const b = try second.readLink(io, path, &buffers[1]);
                    comparison.update(buffers[0][0..a], buffers[1][0..b]);
                },
            }
            if (comparison.offset) |offset| {
                try differences.append(arena, .{ .path = path, .how = .{ .bytes = .{ .offset = offset, .sizes = comparison.sizes } } });
                continue;
            }
            const digests = [2]repro.Digest{ comparison.hashers[0].finalResult(), comparison.hashers[1].finalResult() };
            if (!std.mem.eql(u8, &digests[0], &digests[1])) return error.DigestMismatch;
            try artifacts.append(arena, .{
                .path = path,
                .kind = both[0].kind,
                .size = comparison.sizes[0],
                .sha256 = try repro.hex(arena, &digests[0]),
            });
        },
    };
    if (differences.items.len > 0) return .{ .different = differences.items };
    if (artifacts.items.len == 0) return .no_artifacts;
    return .{ .reproducible = artifacts.items };
}

fn compareFiles(io: Io, comparison: *repro.Comparison, first: Dir, second: Dir, path: []const u8) !void {
    var file_a = try first.openFile(io, path, .{});
    defer file_a.close(io);
    var file_b = try second.openFile(io, path, .{});
    defer file_b.close(io);
    var reader_a = file_a.reader(io, &.{});
    var reader_b = file_b.reader(io, &.{});
    var buffers: [2][READ_BYTES]u8 = undefined;
    while (true) {
        const a = reader_a.interface.readSliceShort(&buffers[0]) catch return reader_a.err.?;
        const b = reader_b.interface.readSliceShort(&buffers[1]) catch return reader_b.err.?;
        comparison.update(buffers[0][0..a], buffers[1][0..b]);
        if (a < READ_BYTES and b < READ_BYTES) return;
    }
}

/// All files and links below `dir`, sorted, with `/` in their paths.
fn list(arena: Allocator, io: Io, dir: Dir) ![]const repro.Entry {
    var entries: std.ArrayList(repro.Entry) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const kind: repro.Kind = switch (entry.kind) {
            .directory => continue,
            .file => .file,
            .sym_link => .link,
            // It has no contents that could be compared.
            else => return error.UnsupportedFileKind,
        };
        if (entries.items.len == repro.MAX_ARTIFACTS) return error.TooManyArtifacts;
        const path = try arena.dupe(u8, entry.path);
        // Elsewhere, a backslash is a character like any other.
        if (std.fs.path.sep == '\\') std.mem.replaceScalar(u8, path, '\\', '/');
        try entries.append(arena, .{ .path = path, .kind = kind });
    }
    std.mem.sortUnstable(repro.Entry, entries.items, {}, repro.Entry.lessThan);
    return entries.items;
}

/// Only for a check that ends before it holds a directory to work in.
pub fn dropUnheld(io: Io, path: []const u8) !void {
    Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

/// SHA-256 of the contents of a file, in hexadecimal digits.
pub fn hashFile(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    var file = try Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buffer: [READ_BYTES]u8 = undefined;
    while (true) {
        const len = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
        hasher.update(buffer[0..len]);
        if (len < buffer.len) break;
    }
    return repro.hex(arena, &hasher.finalResult());
}

const testing = std.testing;

const Outputs = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() !Outputs {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "first/lib", "second/lib" }) |path| try tmp.dir.createDirPath(testing.io, path);
        return .{ .tmp = tmp, .arena = .init(testing.allocator) };
    }

    fn deinit(self: *Outputs) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Outputs, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn compared(self: *Outputs) !Result {
        var first = try self.tmp.dir.openDir(testing.io, "first", .{ .iterate = true });
        defer first.close(testing.io);
        var second = try self.tmp.dir.openDir(testing.io, "second", .{ .iterate = true });
        defer second.close(testing.io);
        return compare(self.arena.allocator(), testing.io, first, second);
    }
};

test "outputs are compared by name and by every byte" {
    var outputs: Outputs = try .init();
    defer outputs.deinit();
    // Empty directories are no output.
    try testing.expect(try outputs.compared() == .no_artifacts);

    const big = try testing.allocator.alloc(u8, READ_BYTES + 10);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    for ([_][]const u8{ "first/lib/z", "second/lib/z" }) |path| try outputs.write(path, big);
    for ([_][]const u8{ "first/a", "second/a" }) |path| try outputs.write(path, "abc");
    const same = (try outputs.compared()).reproducible;
    try testing.expectEqual(2, same.len);
    try testing.expectEqualStrings("a", same[0].path);
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", same[0].sha256);
    try testing.expectEqualStrings("lib/z", same[1].path);
    try testing.expectEqual(big.len, same[1].size);

    big[READ_BYTES + 3] = 'y';
    try outputs.write("second/lib/z", big);
    try outputs.write("second/only", "");
    try outputs.write("first/mine", "");
    const differences = (try outputs.compared()).different;
    try testing.expectEqual(3, differences.len);
    try testing.expectEqualStrings("lib/z", differences[0].path);
    try testing.expectEqual(READ_BYTES + 3, differences[0].how.bytes.offset);
    try testing.expect(differences[1].how == .only_in_first);
    try testing.expect(differences[2].how == .only_in_second);
}

test "links are compared by their target" {
    // Making one needs a privilege there.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var outputs: Outputs = try .init();
    defer outputs.deinit();
    const dir = outputs.tmp.dir;
    for ([_][]const u8{ "first/a", "second/a" }) |path| try dir.symLink(testing.io, "gone", path, .{});
    const same = (try outputs.compared()).reproducible;
    try testing.expectEqual(repro.Kind.link, same[0].kind);
    try testing.expectEqual(4, same[0].size);

    try dir.deleteFile(testing.io, "second/a");
    try dir.symLink(testing.io, "gone-too", "second/a", .{});
    try testing.expectEqual(4, (try outputs.compared()).different[0].how.bytes.offset);
    try dir.deleteFile(testing.io, "second/a");
    try outputs.write("second/a", "gone");
    try testing.expect((try outputs.compared()).different[0].how == .kind);
}

test "both builds are clean, and have a path in common only when asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(arena);
    var request: Request = .{ .zig = "zig", .project = "p", .environ = &environ, .timeout = .{ .raw = .fromSeconds(1), .clock = .awake } };
    const plain = try arguments(arena, &request, "r");
    try testing.expectEqual(6, plain.len);
    request.global_cache = .fresh;
    request.target = "wasm32-freestanding";
    request.optimize = "safe";
    request.args = &.{"-Dx"};
    const full = try arguments(arena, &request, "r");
    const sep = std.fs.path.sep_str;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "--pkg-dir", "r" ++ sep ++ "packages" }), full[6..8]);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-Dtarget=wasm32-freestanding", "-Doptimize=safe", "-Dx" }), full[8..]);

    try environ.put("ZIG_GLOBAL_CACHE_DIR", "of the user");
    const fresh = try environment(arena, &request, "r");
    try testing.expectEqualStrings("r" ++ sep ++ "global", fresh.get("ZIG_GLOBAL_CACHE_DIR").?);
    request.global_cache = .shared;
    const shared = try environment(arena, &request, "r");
    try testing.expectEqualStrings("of the user", shared.get("ZIG_GLOBAL_CACHE_DIR").?);
}

test "a check that runs already keeps the next one out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var work: Work = try .open(testing.io, path);
    try testing.expectError(error.OtherCheckRuns, Work.open(testing.io, path));
    work.close(testing.io);
    var next: Work = try .open(testing.io, path);
    next.close(testing.io);
}

test "only a directory that a check has made is deleted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: Environ.Map = .init(arena);
    var request: Request = .{ .zig = "./no-such-zig", .project = root, .environ = &environ, .timeout = .{ .raw = .fromSeconds(1), .clock = .awake } };
    var work: Work = try .open(testing.io, root);
    defer work.close(testing.io);

    // The project itself, or a project in it, as with `--work ..`.
    try tmp.dir.createDirPath(testing.io, "jig-repro/inner");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig-repro/build.zig", .data = "source" });
    for ([_][]const u8{ "jig-repro", "jig-repro/inner" }) |project| {
        request.project = try std.fs.path.join(arena, &.{ root, project });
        try testing.expectError(error.WorkHoldsProject, check(arena, testing.io, &work, &request));
    }
    // Something else that has the name, also with another file in place of the marker.
    request.project = root;
    try testing.expectError(error.WorkNotOwned, check(arena, testing.io, &work, &request));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig-repro/" ++ marker_name, .data = "" });
    try testing.expectError(error.WorkNotOwned, check(arena, testing.io, &work, &request));
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("source", try tmp.dir.readFile(testing.io, "jig-repro/build.zig", &buffer));
    try tmp.dir.access(testing.io, "jig-repro/inner", .{});

    // Left behind by a check.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig-repro/" ++ marker_name, .data = marker_text });
    var made = try work.claim(arena, testing.io, root);
    try testing.expectError(error.FileNotFound, made.access(testing.io, "build.zig", .{}));
    try made.createDirPath(testing.io, "build/out");
    made.close(testing.io);
    try work.clear(testing.io);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "jig-repro", .{}));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jig-repro", .data = "a file" });
    try testing.expectError(error.WorkNotOwned, check(arena, testing.io, &work, &request));
}

test "a path is inside of itself and its parents, and not of a longer name" {
    const sep = std.fs.path.sep_str;
    for ([_][]const u8{ sep ++ "a", sep ++ "a" ++ sep ++ "b", sep }) |parent| try testing.expect(isInside(parent, sep ++ "a" ++ sep ++ "b"));
    for ([_][]const u8{ sep ++ "a" ++ sep ++ "b" ++ sep ++ "c", sep ++ "a" ++ sep ++ "bb", sep ++ "b" }) |parent| try testing.expect(!isInside(parent, sep ++ "a" ++ sep ++ "b"));
    try testing.expect(!isInside(sep ++ "a", sep ++ "ab"));
}

test "the second build cannot change what the first one gave" {
    // The stand-in for the compiler is a shell script.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // Both outputs are links to one file, which each build writes in place.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data =
        \\#!/bin/sh
        \\echo build >> builds
        \\cp builds shared
        \\mkdir -p "$3/bin"
        \\ln shared "$3/bin/linked"
        \\ln -s target "$3/bin/symbolic"
        \\
    });
    try tmp.dir.setFilePermissions(testing.io, "zig", .fromMode(0o755), .{});
    var environ = try testing.environ.createMap(arena);
    const request: Request = .{ .zig = "./zig", .project = root, .environ = &environ, .timeout = .{ .raw = .fromSeconds(60), .clock = .awake } };
    var work: Work = try .open(testing.io, root);
    defer work.close(testing.io);
    const differences = (try check(arena, testing.io, &work, &request)).different;
    try testing.expectEqual(1, differences.len);
    try testing.expectEqualStrings("bin/linked", differences[0].path);
    try testing.expectEqual([2]u64{ 6, 12 }, differences[0].how.bytes.sizes);
}

test "an old receipt is dropped, and a new one replaces it whole" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, "deep", "receipt.json" });
    var work: Work = try .open(testing.io, root);
    defer work.close(testing.io);
    try work.dropReceipt(testing.io, path);
    const receipt: repro.Receipt = .{
        .compiler = .{ .version = "1", .sha256 = "ab" },
        .host = "h",
        .target = null,
        .optimize = null,
        .paths = .same,
        .global_cache = .shared,
        .args = null,
        .artifacts = &.{},
    };
    try work.writeReceipt(arena, testing.io, path, &receipt);
    try testing.expectEqual(64, (try hashFile(arena, testing.io, path)).len);
    try work.dropReceipt(testing.io, path);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "deep/receipt.json", .{}));
}
