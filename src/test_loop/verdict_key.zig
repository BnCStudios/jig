//! The key under which the verdict of a check can be used again.
//!
//! A verdict holds only while everything that it was made from holds, which includes
//! the paths that were looked for and not found: a file that appears there can win a
//! search that went on to another one. So `Inputs` takes those as well, and its key
//! is all 256 bits of BLAKE3 over every field, each behind its name and length.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const Io = std.Io;
const compiler = @import("compiler.zig");
const framed = @import("framed.zig");

/// Most variables, and most lookups, of one verdict.
pub const MAX_INPUTS: usize = 64 * 1024;

pub const Digest = [Blake3.digest_length]u8;

/// Bump when the meaning of a verdict or the layout below changes.
const key_layout = "jig verdict key v1";

pub const Variable = struct {
    name: []const u8,
    /// Null when it is not set, which differs from an empty value.
    value: ?[]const u8,
};

/// What was at a path when the check looked there.
pub const Lookup = struct {
    path: []const u8,
    found: Found,

    pub const Found = union(enum) {
        absent,
        /// Only that it exists. Files that were read in it are lookups of their own.
        directory,
        file: Digest,
    };
};

pub const Inputs = struct {
    /// Of every source that the checked code can reach.
    cone: Digest,
    /// The manifest of the constraints, as it was read.
    constraints: []const u8,
    /// The settings of the search: bounds, seeds, strategy.
    search: []const u8,
    /// From `compiler.Compiler.digest`, since a version does not identify a compiler.
    toolchain: compiler.Digest,
    /// Each variable that the check declares to read, in any order.
    environ: []const Variable,
    /// Each path that the check looked for, found or not, in any order.
    lookups: []const Lookup,

    pub const Error = error{
        /// A variable or path is there twice, so one of the answers may be wrong.
        DuplicateInput,
        TooManyInputs,
    } || Allocator.Error;

    /// `gpa` is used only during the call.
    pub fn key(inputs: *const Inputs, gpa: Allocator) Error!Digest {
        const variables = try sorted(Variable, "name", gpa, inputs.environ);
        defer gpa.free(variables);
        const lookups = try sorted(Lookup, "path", gpa, inputs.lookups);
        defer gpa.free(lookups);

        var hasher: Blake3 = .init(.{});
        framed.hashField(&hasher, key_layout);
        for (std.enums.values(std.meta.FieldEnum(Inputs))) |field| {
            framed.hashField(&hasher, @tagName(field));
            switch (field) {
                .cone => framed.hashField(&hasher, &inputs.cone),
                .constraints => framed.hashField(&hasher, inputs.constraints),
                .search => framed.hashField(&hasher, inputs.search),
                .toolchain => framed.hashField(&hasher, &inputs.toolchain),
                .environ => {
                    framed.hashCount(&hasher, variables.len);
                    for (variables) |variable| {
                        framed.hashField(&hasher, variable.name);
                        framed.hashField(&hasher, if (variable.value == null) "unset" else "set");
                        framed.hashField(&hasher, variable.value orelse "");
                    }
                },
                .lookups => {
                    framed.hashCount(&hasher, lookups.len);
                    for (lookups) |lookup| {
                        framed.hashField(&hasher, lookup.path);
                        framed.hashField(&hasher, @tagName(lookup.found));
                        framed.hashField(&hasher, switch (lookup.found) {
                            .absent, .directory => "",
                            .file => |*digest| digest,
                        });
                    }
                },
            }
        }
        var digest: Digest = undefined;
        hasher.final(&digest);
        return digest;
    }
};

/// A copy in the order of the names in `field`, each of which may be there once.
fn sorted(comptime T: type, comptime field: []const u8, gpa: Allocator, items: []const T) Inputs.Error![]T {
    if (items.len > MAX_INPUTS) return error.TooManyInputs;
    const copy = try gpa.dupe(T, items);
    errdefer gpa.free(copy);
    std.mem.sort(T, copy, {}, struct {
        fn lessThan(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, @field(a, field), @field(b, field));
        }
    }.lessThan);
    for (copy, 0..) |item, i| {
        if (i > 0 and std.mem.eql(u8, @field(copy[i - 1], field), @field(item, field))) return error.DuplicateInput;
    }
    return copy;
}

/// Looks for `path` below `dir`. Only a path that certainly does not exist is absent:
/// any other failure is an error, because it says nothing about what is there.
pub fn probe(io: Io, dir: Io.Dir, path: []const u8) !Lookup {
    const stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .path = path, .found = .absent },
        else => |e| return e,
    };
    switch (stat.kind) {
        .directory => return .{ .path = path, .found = .directory },
        .file => {},
        else => return error.UnsupportedFileKind,
    }
    var file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var hasher: Blake3 = .init(.{});
    try framed.hashContents(&hasher, io, file);
    var digest: Digest = undefined;
    hasher.final(&digest);
    return .{ .path = path, .found = .{ .file = digest } };
}

const testing = std.testing;

const base: Inputs = .{
    .cone = @splat(1),
    .constraints = "max_depth = 3",
    .search = "seed = 7",
    .toolchain = @splat(2),
    .environ = &.{ .{ .name = "CI", .value = "1" }, .{ .name = "MODE", .value = null } },
    .lookups = &.{ .{ .path = "a/x.zig", .found = .absent }, .{ .path = "b/x.zig", .found = .{ .file = @splat(3) } } },
};

test "a change of any field changes the key" {
    var flipped = base.cone;
    flipped[flipped.len - 1] ^= 1;
    var other_toolchain = base.toolchain;
    other_toolchain[0] ^= 0x80;
    const mutations: std.enums.EnumFieldStruct(std.meta.FieldEnum(Inputs), []const Inputs, null) = .{
        .cone = &.{with("cone", flipped)},
        .constraints = &.{ with("constraints", "max_depth = 4"), with("constraints", "") },
        .search = &.{ with("search", "seed = 8"), with("search", "") },
        .toolchain = &.{with("toolchain", other_toolchain)},
        .environ = &.{
            with("environ", &.{}),
            with("environ", &.{ .{ .name = "CI", .value = "2" }, .{ .name = "MODE", .value = null } }),
            with("environ", &.{ .{ .name = "CI", .value = "1" }, .{ .name = "MODE", .value = "" } }),
            with("environ", &.{ .{ .name = "CJ", .value = "1" }, .{ .name = "MODE", .value = null } }),
        },
        .lookups = &.{
            with("lookups", &.{}),
            with("lookups", base.lookups[1..]),
            with("lookups", &.{ .{ .path = "a/x.zig", .found = .directory }, base.lookups[1] }),
            with("lookups", &.{ .{ .path = "a/x.zig", .found = .{ .file = @splat(3) } }, base.lookups[1] }),
            with("lookups", &.{ base.lookups[0], .{ .path = "b/x.zig", .found = .{ .file = @splat(4) } } }),
            with("lookups", &.{ .{ .path = "a/y.zig", .found = .absent }, base.lookups[1] }),
        },
    };
    var seen: std.AutoHashMapUnmanaged(Digest, void) = .empty;
    defer seen.deinit(testing.allocator);
    try seen.put(testing.allocator, try base.key(testing.allocator), {});
    inline for (comptime std.meta.fieldNames(Inputs)) |name| {
        errdefer std.debug.print("field: {s}\n", .{name});
        try testing.expect(@field(mutations, name).len > 0);
        for (@field(mutations, name)) |*mutation| {
            const entry = try seen.getOrPut(testing.allocator, try mutation.key(testing.allocator));
            try testing.expect(!entry.found_existing);
        }
    }
}

fn with(comptime field: []const u8, value: @FieldType(Inputs, field)) Inputs {
    var inputs = base;
    @field(inputs, field) = value;
    return inputs;
}

test "bytes that move between fields change the key" {
    var left = with("constraints", "ab");
    left.search = "c";
    var right = with("constraints", "a");
    right.search = "bc";
    try testing.expect(!std.mem.eql(u8, &try left.key(testing.allocator), &try right.key(testing.allocator)));
}

test "order does not matter, and a name that is there twice has no key" {
    const wanted = try base.key(testing.allocator);
    const reordered = with("environ", &.{ base.environ[1], base.environ[0] });
    try testing.expectEqual(wanted, try reordered.key(testing.allocator));
    const swapped = with("lookups", &.{ base.lookups[1], base.lookups[0] });
    try testing.expectEqual(wanted, try swapped.key(testing.allocator));

    const twice = with("lookups", &.{ base.lookups[0], .{ .path = "a/x.zig", .found = .directory } });
    try testing.expectError(error.DuplicateInput, twice.key(testing.allocator));
    const again = with("environ", &.{ base.environ[0], base.environ[0] });
    try testing.expectError(error.DuplicateInput, again.key(testing.allocator));

    const many: [MAX_INPUTS + 1]Lookup = @splat(base.lookups[0]);
    try testing.expectError(error.TooManyInputs, with("lookups", &many).key(testing.allocator));
}

test "a file that appears where none was found changes the key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "a/x.zig";
    const Step = enum { nothing, parent, empty, written, removed };
    var keys: std.EnumArray(Step, Digest) = .initUndefined();
    for (std.enums.values(Step)) |step| {
        switch (step) {
            .nothing => {},
            .parent => try tmp.dir.createDirPath(testing.io, "a"),
            .empty => try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" }),
            .written => try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "x" }),
            .removed => try tmp.dir.deleteFile(testing.io, path),
        }
        const inputs = with("lookups", &.{try probe(testing.io, tmp.dir, path)});
        keys.set(step, try inputs.key(testing.allocator));
    }
    const absent = keys.get(.nothing);
    try testing.expectEqual(absent, keys.get(.parent));
    try testing.expectEqual(absent, keys.get(.removed));
    try testing.expect(!std.mem.eql(u8, &absent, &keys.get(.empty)));
    try testing.expect(!std.mem.eql(u8, &absent, &keys.get(.written)));
    try testing.expect(!std.mem.eql(u8, &keys.get(.empty), &keys.get(.written)));
}
