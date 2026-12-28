//! What two clean builds have to agree on, and the receipt for it.
//!
//! The receipt is one line of JSON. It holds no time and no absolute path, and the
//! artifacts are sorted, so the same project, compiler and settings give the same
//! receipt again. It exists only after a pass.
//!
//! What a pass proves: on this machine, from this source directory, the build gave
//! the same bytes twice. It does not prove that another machine or a checkout at
//! another path gives them too, because debug info can hold the path of the
//! source. `paths` and `global_cache` say how much the two builds had in common.
//! File modes, times and empty directories are not compared.
//!
//! Zig 0.17.1 itself does not pass in every mode. With `debug` for x86_64-linux,
//! its own backend lays out even an empty program differently from build to build.
//! `safe`, `small`, and `debug` with `.use_llvm = true` gave the same bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Changes when a field gets another meaning or goes away.
pub const SCHEMA_VERSION: u32 = 1;
pub const MAX_ARTIFACTS: usize = 64 * 1024;
/// Most differences printed.
const MAX_SHOWN: usize = 20;

pub const Digest = [Sha256.digest_length]u8;

pub const Paths = enum {
    /// Both builds use the same path for output and cache, one after the other. A
    /// path in the output is then the same in both.
    same,
    /// Each build has a path of its own. Also finds output that depends on where
    /// the cache or the output is.
    different,
};

pub const GlobalCache = enum {
    /// Both builds use the global cache of the user. It holds `compiler_rt`, libc
    /// and packages, and these are not built twice.
    shared,
    /// Each build has an empty one and an empty package directory, and builds or
    /// fetches everything again. `zig-pkg` of the project is not used.
    fresh,
};

pub const Kind = enum { file, link };

pub const Artifact = struct {
    /// From the output directory, with `/`.
    path: []const u8,
    kind: Kind = .file,
    size: u64,
    /// Of the contents, or of the target of a link. In hexadecimal digits.
    sha256: []const u8,
};

pub const Compiler = struct {
    version: []const u8,
    /// Of the contents of the executable, in hexadecimal digits.
    sha256: []const u8,
};

pub const Receipt = struct {
    schema: u32 = SCHEMA_VERSION,
    /// There is no other: a failure leaves no receipt.
    verdict: enum { reproducible } = .reproducible,
    compiler: Compiler,
    /// Architecture and system of the machine that built it.
    host: []const u8,
    /// Null when the build script chose it.
    target: ?[]const u8,
    optimize: ?[]const u8,
    paths: Paths,
    global_cache: GlobalCache,
    /// Further arguments of the build. Only a digest, because they can hold paths.
    args: ?Args,
    artifacts: []const Artifact,

    pub const Args = struct { count: usize, sha256: []const u8 };

    pub fn write(self: *const Receipt, out: *Io.Writer) Io.Writer.Error!void {
        try std.json.Stringify.value(self, .{}, out);
        try out.writeByte('\n');
    }
};

pub fn hex(arena: Allocator, digest: *const Digest) Allocator.Error![]const u8 {
    return arena.print("{x}", .{digest});
}

pub fn digestArgs(arena: Allocator, args: []const []const u8) Allocator.Error!?Receipt.Args {
    if (args.len == 0) return null;
    var hasher: Sha256 = .init(.{});
    for (args) |arg| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, arg.len, .little);
        hasher.update(&length);
        hasher.update(arg);
    }
    return .{ .count = args.len, .sha256 = try hex(arena, &hasher.finalResult()) };
}

/// Says why an argument cannot be passed on to `zig build`, or null. Those would
/// let the builds share a cache, never end, or make the receipt wrong.
pub fn refuseArg(arg: []const u8) ?[]const u8 {
    const own = "the check sets it itself";
    const table = [_]struct { []const u8, []const u8 }{
        .{ "--prefix", own },
        .{ "--cache-dir", own },
        .{ "--global-cache-dir", "use --global-cache" },
        .{ "--pkg-dir", "use --global-cache" },
        // Also `--zig-lib=`.
        .{ "--zig-lib", "the receipt could not name the compiler" },
        .{ "--build-file", "use --project" },
        .{ "--watch", "it never ends" },
        .{ "--webui", "it never ends" },
        .{ "--fuzz", "it never ends" },
        .{ "--release", "use --optimize" },
        .{ "-Doptimize", "use --optimize" },
        .{ "-Dtarget", "use --target" },
    };
    if (std.mem.startsWith(u8, arg, "-p") or std.mem.eql(u8, arg, "--")) return own;
    for (table) |row| {
        // Also `--prefix-exe-dir` and the like.
        if (std.mem.startsWith(u8, arg, row[0])) return row[1];
    }
    return null;
}

/// A file or link below one of the output directories.
pub const Entry = struct {
    path: []const u8,
    kind: Kind,

    pub fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub const Pair = union(enum) {
    first: Entry,
    second: Entry,
    both: [2]Entry,
};

/// Walks two sorted lists side by side.
pub const Pairs = struct {
    first: []const Entry,
    second: []const Entry,

    pub fn next(self: *Pairs) ?Pair {
        if (self.first.len == 0 and self.second.len == 0) return null;
        const order: std.math.Order = if (self.first.len == 0) .gt else if (self.second.len == 0) .lt else std.mem.order(u8, self.first[0].path, self.second[0].path);
        const pair: Pair = switch (order) {
            .lt => .{ .first = self.first[0] },
            .gt => .{ .second = self.second[0] },
            .eq => .{ .both = .{ self.first[0], self.second[0] } },
        };
        if (order != .gt) self.first = self.first[1..];
        if (order != .lt) self.second = self.second[1..];
        return pair;
    }
};

pub const Difference = struct {
    path: []const u8,
    how: union(enum) {
        only_in_first,
        only_in_second,
        /// A file in one and a link in the other.
        kind,
        bytes: struct {
            /// Of the first byte that differs, or that only one of them has.
            offset: u64,
            sizes: [2]u64,
        },
    },

    pub fn write(self: *const Difference, out: *Io.Writer) Io.Writer.Error!void {
        try out.print("  {s}: ", .{self.path});
        switch (self.how) {
            .only_in_first => try out.writeAll("only the first build made it\n"),
            .only_in_second => try out.writeAll("only the second build made it\n"),
            .kind => try out.writeAll("a file in one build, and a link in the other\n"),
            .bytes => |bytes| try out.print("differs from byte offset {d} on ({d} and {d} bytes)\n", .{ bytes.offset, bytes.sizes[0], bytes.sizes[1] }),
        }
    }
};

pub fn writeDifferences(out: *Io.Writer, differences: []const Difference) Io.Writer.Error!void {
    for (differences[0..@min(differences.len, MAX_SHOWN)]) |*difference| try difference.write(out);
    if (differences.len > MAX_SHOWN) try out.print("  and {d} more\n", .{differences.len - MAX_SHOWN});
}

/// Hashes two streams, and finds the first place where they differ.
pub const Comparison = struct {
    hashers: [2]Sha256 = @splat(.init(.{})),
    sizes: [2]u64 = @splat(0),
    offset: ?u64 = null,

    fn assertInvariants(self: *const Comparison) void {
        if (self.offset) |offset| std.debug.assert(offset <= @min(self.sizes[0], self.sizes[1]));
    }

    /// Takes the next bytes of both. A shorter chunk is the end of its stream.
    pub fn update(self: *Comparison, first: []const u8, second: []const u8) void {
        defer self.assertInvariants();
        if (self.offset == null) {
            std.debug.assert(self.sizes[0] == self.sizes[1]);
            if (std.mem.findDiff(u8, first, second)) |index| self.offset = self.sizes[0] + index;
        }
        for (&self.hashers, &self.sizes, [_][]const u8{ first, second }) |*hasher, *size, chunk| {
            hasher.update(chunk);
            size.* += chunk.len;
        }
    }
};

const testing = std.testing;

test "the receipt is one line, and always the same" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const receipt: Receipt = .{
        .compiler = .{ .version = "0.17.1", .sha256 = "ab" },
        .host = "x86_64-linux",
        .target = null,
        .optimize = "safe",
        .paths = .same,
        .global_cache = .shared,
        .args = .{ .count = 1, .sha256 = "ef" },
        .artifacts = &.{.{ .path = "bin/a", .size = 3, .sha256 = "cd" }},
    };
    var out: Io.Writer.Allocating = .init(arena);
    try receipt.write(&out.writer);
    try testing.expectEqualStrings(
        \\{"schema":1,"verdict":"reproducible","compiler":{"version":"0.17.1","sha256":"ab"},"host":"x86_64-linux","target":null,"optimize":"safe","paths":"same","global_cache":"shared","args":{"count":1,"sha256":"ef"},"artifacts":[{"path":"bin/a","kind":"file","size":3,"sha256":"cd"}]}
        \\
    , out.written());
}

test "arguments are told apart by their borders, and none is null" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try digestArgs(arena, &.{}));
    const a = (try digestArgs(arena, &.{ "ab", "c" })).?;
    const b = (try digestArgs(arena, &.{ "a", "bc" })).?;
    try testing.expect(!std.mem.eql(u8, a.sha256, b.sha256));
}

test "arguments that would undo the check are refused" {
    for ([_][]const u8{ "-p", "-pout", "--prefix", "--prefix-exe-dir", "--cache-dir", "--cache-dir=x", "--global-cache-dir", "--pkg-dir", "--pkg-dir=x", "--zig-lib=x", "--watch", "--release=fast", "-Dtarget=native", "-Doptimize=safe", "--zig-lib-dir", "--" }) |arg| {
        try testing.expect(refuseArg(arg) != null);
    }
    for ([_][]const u8{ "install", "-Dcpu=baseline", "-j2", "-Dstrip", "--summary" }) |arg| try testing.expectEqual(null, refuseArg(arg));
}

test "a comparison finds the first different byte across chunks and lengths" {
    const Row = struct { [2][]const u8, [2][]const u8, ?u64 };
    for ([_]Row{
        .{ .{ "abcd", "ef" }, .{ "abcd", "ef" }, null },
        .{ .{ "abcd", "ef" }, .{ "abcd", "eg" }, 5 },
        .{ .{ "abcd", "ef" }, .{ "abcd", "" }, 4 },
        .{ .{ "abcd", "ef" }, .{ "abcd", "e" }, 5 },
        .{ .{ "abcd", "ef" }, .{ "xbcd", "eg" }, 0 },
    }) |row| {
        var comparison: Comparison = .{};
        for (row[0], row[1]) |first, second| comparison.update(first, second);
        try testing.expectEqual(row[2], comparison.offset);
        const same = std.mem.eql(u8, &comparison.hashers[0].finalResult(), &comparison.hashers[1].finalResult());
        try testing.expectEqual(row[2] == null, same);
    }
}

test "files that only one build made are found at both ends and in between" {
    const e = struct {
        fn e(path: []const u8) Entry {
            return .{ .path = path, .kind = .file };
        }
    }.e;
    var pairs: Pairs = .{ .first = &.{ e("a"), e("c"), e("d") }, .second = &.{ e("b"), e("c"), e("d"), e("e") } };
    for ([_][]const u8{ "first a", "second b", "both c", "both d", "second e" }) |expected| {
        var buffer: [32]u8 = undefined;
        const pair = pairs.next().?;
        const path = switch (pair) {
            .first, .second => |entry| entry.path,
            .both => |both| both[0].path,
        };
        try testing.expectEqualStrings(expected, try std.mem.print(&buffer, "{t} {s}", .{ pair, path }));
    }
    try testing.expectEqual(null, pairs.next());
}
