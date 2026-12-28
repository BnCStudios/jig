//! Builds a project twice, each time from nothing, and compares the outputs.
//!
//! Each build gets a new output directory and a new local cache, so the second one
//! cannot be answered from the first one's cache. By default both use the same
//! path, one after the other: the first output is moved away and its cache is
//! deleted before the second build starts. The global cache is shared unless
//! `fresh` is asked for, see `repro.GlobalCache`.
//!
//! Everything is made in `<work>/jig-repro`, which is deleted before and after. A
//! lock keeps a second check out of it.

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
/// How often a directory is moved before giving up. On Windows, a virus scanner
/// can hold a new file open for a moment.
const MOVE_ATTEMPTS: usize = 50;
const MOVE_PAUSE_MS: i64 = 100;

pub const Request = struct {
    /// Path of the compiler, or a name to look up in `PATH`.
    zig: []const u8,
    /// Absolute path of the directory with `build.zig`.
    project: []const u8,
    /// Absolute path of the directory to work in.
    work: []const u8,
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

/// Builds twice and compares. The result is allocated in `arena`.
pub fn check(arena: Allocator, io: Io, request: *const Request) !Result {
    try Dir.cwd().createDirPath(io, request.work);
    var work = try Dir.cwd().openDir(io, request.work, .{});
    defer work.close(io);
    const lock = work.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => return error.OtherCheckRuns,
        else => |e| return e,
    };
    defer lock.close(io);
    try work.deleteTree(io, work_name);
    defer work.deleteTree(io, work_name) catch {};
    try work.createDir(io, work_name, .default_dir);
    const base = try std.fs.path.join(arena, &.{ request.work, work_name });
    var base_dir = try work.openDir(io, work_name, .{});
    defer base_dir.close(io);

    for ([_]Which{ .first, .second }) |which| {
        const name = switch (request.paths) {
            .same => "build",
            .different => @tagName(which),
        };
        // Fails when it exists, so no build starts from something left behind.
        try base_dir.createDir(io, name, .default_dir);
        const root = try std.fs.path.join(arena, &.{ base, name });
        const ended = try run.execute(arena, io, &.{
            .argv = try arguments(arena, request, root),
            .cwd = request.project,
            .environ = request.environ,
            .timeout = request.timeout,
        });
        if (!ended.term.success()) return .{ .build_failed = .{ .build = which, .term = ended.term, .said = run.tail(ended.stderr) } };
        // A build without output does not make the directory.
        const out = try std.fs.path.join(arena, &.{ name, "out" });
        try base_dir.createDirPath(io, out);
        try move(io, base_dir, out, if (which == .first) "out-first" else "out-second");
        try base_dir.deleteTree(io, name);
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
    if (request.global_cache == .fresh) try argv.appendSlice(arena, &.{ "--global-cache-dir", try join(arena, &.{ root, "global" }) });
    if (request.target) |target| try argv.append(arena, try arena.print("-Dtarget={s}", .{target}));
    if (request.optimize) |optimize| try argv.append(arena, try arena.print("-Doptimize={s}", .{optimize}));
    try argv.appendSlice(arena, request.args);
    return argv.items;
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

/// Has to come before anything that can fail, so that an old pass is not taken for
/// a new one.
pub fn dropReceipt(io: Io, path: []const u8) !void {
    Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

pub fn writeReceipt(arena: Allocator, io: Io, path: []const u8, receipt: *const repro.Receipt) !void {
    var text: Io.Writer.Allocating = .init(arena);
    try receipt.write(&text.writer);
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    var file = try Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text.written());
    try file.replace(io);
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
    var request: Request = .{ .zig = "zig", .project = "p", .work = "w", .environ = &environ, .timeout = .{ .raw = .fromSeconds(1), .clock = .awake } };
    const plain = try arguments(arena, &request, "r");
    try testing.expectEqual(6, plain.len);
    request.global_cache = .fresh;
    request.target = "wasm32-freestanding";
    request.optimize = "safe";
    request.args = &.{"-Dx"};
    const full = try arguments(arena, &request, "r");
    try testing.expectEqualStrings("--global-cache-dir", full[6]);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-Dtarget=wasm32-freestanding", "-Doptimize=safe", "-Dx" }), full[8..]);
}

test "a check that runs already keeps the next one out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const work = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var environ: Environ.Map = .init(arena);
    const request: Request = .{ .zig = "./no-such-zig", .project = work, .work = work, .environ = &environ, .timeout = .{ .raw = .fromSeconds(1), .clock = .awake } };
    const lock = try tmp.dir.createFile(testing.io, lock_name, .{ .lock = .exclusive });
    defer lock.close(testing.io);
    try testing.expectError(error.OtherCheckRuns, check(arena, testing.io, &request));
}

test "an old receipt is dropped, and a new one replaces it whole" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "deep", "receipt.json" });
    try dropReceipt(testing.io, path);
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
    try writeReceipt(arena, testing.io, path, &receipt);
    try testing.expectEqual(64, (try hashFile(arena, testing.io, path)).len);
    try dropReceipt(testing.io, path);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "deep/receipt.json", .{}));
}
