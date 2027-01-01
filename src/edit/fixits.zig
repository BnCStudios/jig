//! Repairs the text problems that `fixit` finds in files on disk.
//!
//! `plan` reads and writes nothing. `commit` puts all files in place or none, and
//! leaves a file alone that changed since it was read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const commit_ns = @import("commit.zig");
const diff = @import("diff.zig");
const fixit = @import("../fixit.zig");
const paths = @import("paths.zig");
const plan_ns = @import("plan.zig");

pub const MAX_FILE_BYTES = plan_ns.MAX_FILE_BYTES;
/// Longest preview.
pub const MAX_DIFF_BYTES: usize = 1024 * 1024;

comptime {
    std.debug.assert(MAX_FILE_BYTES <= fixit.MAX_TEXT_BYTES);
}

pub const Skipped = struct { path: []const u8, reason: []const u8 };

pub const Plan = struct {
    changes: []const plan_ns.Change = &.{},
    edits: usize = 0,
    /// Files that were not looked at, which can still have something to repair.
    skipped: []const Skipped = &.{},

    /// Null when every change is on disk.
    pub fn commit(self: *const Plan, arena: Allocator, io: Io, root: Io.Dir) Allocator.Error!?commit_ns.Failure {
        return commit_ns.commit(arena, io, root, self.changes);
    }

    /// What `commit` would change, as a diff, and whether that was cut short. `prefix`
    /// leads from the reader to the root of the paths.
    pub fn preview(self: *const Plan, arena: Allocator, prefix: []const u8) Allocator.Error!struct { []const u8, bool } {
        var out: diff.Output = .{ .arena = arena, .max_bytes = MAX_DIFF_BYTES };
        for (self.changes) |*change| _ = try out.add(try std.mem.concat(arena, u8, &.{ prefix, change.path }), change.before, change.after);
        return .{ out.text.items, out.truncated };
    }
};

/// Looks at the files at `file_paths`, which are relative to `root`. One that is not
/// there or not reached without a link has nothing to repair in this tree.
pub fn plan(gpa: Allocator, arena: Allocator, io: Io, root: Io.Dir, file_paths: []const []const u8, options: fixit.Options) !Plan {
    var changes: std.ArrayList(plan_ns.Change) = .empty;
    var skipped: std.ArrayList(Skipped) = .empty;
    var edit_count: usize = 0;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (file_paths) |path| {
        defer _ = scratch.reset(.retain_capacity);
        const text = paths.load(io, scratch.allocator(), root, path, MAX_FILE_BYTES) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.LinkInPath, error.NotAFile => continue,
            error.StreamTooLong, error.InvalidPath => {
                try skipped.append(arena, .{ .path = path, .reason = if (err == error.StreamTooLong) "the file is too large" else "the path cannot be edited" });
                continue;
            },
            else => return err,
        };
        if (fixit.isBinary(text)) continue;
        const edits = try fixit.editsOf(scratch.allocator(), text, options.forPath(path));
        if (edits.len == 0) continue;
        if (!fixit.isRepairable(text)) {
            try skipped.append(arena, .{ .path = path, .reason = "the file is not UTF-8 text" });
            continue;
        }
        edit_count += edits.len;
        try changes.append(arena, .{
            .path = path,
            .before = try arena.dupeSentinel(u8, text, 0),
            .after = fixit.apply(arena, text, edits) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidEdit => unreachable,
            },
        });
    }
    return .{ .changes = changes.items, .edits = edit_count, .skipped = skipped.items };
}

const testing = std.testing;

test "a plan changes nothing until it is committed, and then only what it found" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const dirty = "a \u{2014} b\r\nc  \n";
    const names = [_][]const u8{ "bin", "clean", "dirty", "gone" };
    for (names[0..3], [_][]const u8{ "\x00 \r\n", "a\n", dirty }) |name, text| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });

    const found = try plan(testing.allocator, arena, io, tmp.dir, &names, .{});
    try testing.expectEqual(3, found.edits);
    try testing.expectEqual(1, found.changes.len);
    const text, const is_cut = try found.preview(arena, "sub/");
    try testing.expect(!is_cut);
    try testing.expect(std.mem.find(u8, text, "+++ b/sub/dirty\n") != null);
    try testing.expect(std.mem.find(u8, text, "+a - b\n") != null);
    try testing.expectEqualStrings(dirty, try tmp.dir.readFileAlloc(io, "dirty", arena, .limited(64)));

    try testing.expectEqual(null, try found.commit(arena, io, tmp.dir));
    try testing.expectEqualStrings("a - b\nc\n", try tmp.dir.readFileAlloc(io, "dirty", arena, .limited(64)));
    try testing.expectEqualStrings("\x00 \r\n", try tmp.dir.readFileAlloc(io, "bin", arena, .limited(64)));
    try testing.expectEqual(0, (try plan(testing.allocator, arena, io, tmp.dir, &names, .{})).changes.len);
}

test "bytes that are no text are left alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const names = [_][]const u8{ "a.ppm", "latin1.txt", "late.txt" };
    const late: [fixit.SNIFF_BYTES]u8 = @splat('a');
    const texts = [_][]const u8{ "P6 1 1 255\n\r\n ", "caf\xE9 \r\n", late ++ "\x00 \r\n" };
    for (names, texts) |name, text| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
    const found = try plan(testing.allocator, arena, io, tmp.dir, &names, .{});
    try testing.expectEqual(0, found.edits);
    try testing.expectEqual(2, found.skipped.len);
    try testing.expectEqualStrings("latin1.txt", found.skipped[0].path);
    try testing.expectEqual(null, try found.commit(arena, io, tmp.dir));
    for (names, texts) |name, text| try testing.expectEqualStrings(text, try tmp.dir.readFileAlloc(io, name, arena, .limited(16 * 1024)));
}

test "a file that changed after the plan is left alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "a \n" });
    const found = try plan(testing.allocator, arena, io, tmp.dir, &.{"a"}, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "newer \n" });
    try testing.expectEqual(.changed_meanwhile, (try found.commit(arena, io, tmp.dir)).?.cause);
    try testing.expectEqualStrings("newer \n", try tmp.dir.readFileAlloc(io, "a", arena, .limited(64)));
}
