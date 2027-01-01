//! Writes a set of changed files, all of them or none.
//!
//! Every new text is first written to a temporary file next to its target and
//! flushed to disk. Only then are the files renamed into place, one after the
//! other. Each file is compared once more right before its own rename. When that
//! shows a change, or a rename fails, the files before it get their old text back.
//! The ones where that fails too, or that changed again, are in `Failure.stuck`.
//!
//! No common file system renames several files at once. A crash of the machine or
//! a kill between two renames therefore leaves some files new and the rest old.
//! Each file on its own is always whole, and temporary files with 16 hex digits
//! as their name can stay behind. Another process that looks in that moment sees
//! the same mix.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("paths.zig");
const plan = @import("plan.zig");
const Change = plan.Change;

pub const Failure = struct {
    /// Index of the change that failed.
    index: usize,
    cause: Cause,
    /// Files that do not have their old text although the commit failed, because it
    /// could not be written back, or would undo a later edit. Almost always empty.
    stuck: []const usize = &.{},

    pub const Cause = enum { changed_meanwhile, not_writable, not_renamed };
};

/// Returns null when every change is in place. Allocates before the first rename
/// only, so running out of memory changes nothing.
pub fn commit(arena: Allocator, io: Io, root: Io.Dir, changes: []const Change) Allocator.Error!?Failure {
    const pending = try arena.alloc(Pending, changes.len);
    const stuck = try arena.alloc(usize, changes.len);
    // A cancellation in the middle would cancel the way back too.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);

    var ready: usize = 0;
    defer for (pending[0..ready]) |*own| own.file.deinit(io);
    for (changes, pending, 0..) |*change, *own, index| {
        std.debug.assert(change.before.len <= plan.MAX_FILE_BYTES);
        const stat = paths.statPlain(io, root, change.path) catch return .{ .index = index, .cause = .not_writable };
        own.stat = stat;
        own.file = prepare(io, root, change.path, change.after, stat.permissions) catch return .{ .index = index, .cause = .not_writable };
        ready += 1;
    }
    // As late as possible, so that nobody's work in the meantime is lost.
    for (changes, pending, 0..) |*change, *own, index| {
        if (!holds(io, root, change.path, change.before, &own.stat)) return .{ .index = index, .cause = .changed_meanwhile };
    }
    for (changes, pending, 0..) |*change, *own, index| {
        const cause: Failure.Cause = if (!holds(io, root, change.path, change.before, &own.stat))
            .changed_meanwhile
        else if (own.file.replace(io)) |_| {
            // Stat after replace: Windows opens Atomic temp files write-only, so handle.stat returns AccessDenied.
            own.written = paths.statPlain(io, root, change.path) catch own.stat;
            continue;
        } else |_| .not_renamed;
        var count: usize = 0;
        for (changes[0..index], pending[0..index], 0..) |*earlier, *done, at| {
            restore(io, root, earlier, done) catch {
                stuck[count] = at;
                count += 1;
            };
        }
        return .{ .index = index, .cause = cause, .stuck = stuck[0..count] };
    }
    return null;
}

/// `stat` is that of the file that is replaced, and `written` that of the new one, which
/// a rename keeps.
const Pending = struct { file: Io.File.Atomic, stat: Io.File.Stat, written: Io.File.Stat };

fn prepare(io: Io, root: Io.Dir, path: []const u8, text: []const u8, permissions: Io.File.Permissions) !Io.File.Atomic {
    var file = try root.createFileAtomic(io, path, .{ .replace = true, .permissions = permissions });
    errdefer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    // INVARIANT: the umask cuts the mode of a new file, so it is set again on the open one.
    if (@hasDecl(Io.File.Permissions, "fromMode")) try file.file.setPermissions(io, permissions);
    try file.file.sync(io);
    return file;
}

fn restore(io: Io, root: Io.Dir, change: *const Change, done: *const Pending) !void {
    var file = try prepare(io, root, change.path, change.before, done.stat.permissions);
    defer file.deinit(io);
    // INVARIANT: nothing slow comes after this, since an edit in between would be lost.
    if (!holds(io, root, change.path, change.after, &done.written)) return error.ChangedMeanwhile;
    try file.replace(io);
}

/// Whether the file at `path` has this text, and is still the one of `stat`. Needs no
/// memory, so that it cannot fail between two renames for want of it.
fn holds(io: Io, root: Io.Dir, path: []const u8, text: []const u8, stat: ?*const Io.File.Stat) bool {
    const now = paths.statPlain(io, root, path) catch return false;
    if (stat) |old| {
        if (now.inode != old.inode or now.mtime.nanoseconds != old.mtime.nanoseconds or !std.meta.eql(now.permissions, old.permissions)) return false;
    }
    if (now.size != text.len) return false;
    var file = root.openFile(io, path, .{ .follow_symlinks = false }) catch return false;
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var at: usize = 0;
    while (true) {
        const count = file.readPositionalAll(io, &buffer, at) catch return false;
        if (!std.mem.startsWith(u8, text[at..], buffer[0..count])) return false;
        at += count;
        if (count < buffer.len) return at == text.len;
    }
}

const testing = std.testing;

/// Fails renames, to stand in for a disk that gives up half way. For tests.
pub const Faulty = struct {
    vtable: Io.VTable,
    renames: usize = 0,
    /// The renames that fail, counted from zero.
    first: usize,
    count: usize,
    /// What another process writes right before the rename `at`.
    intruder: ?struct { at: usize, change: Change, dir: Io.Dir } = null,
    syncs: usize = 0,
    /// What another process does to `path` while the file of the sync `at` is flushed.
    sync_intruder: ?struct { at: usize, path: []const u8, dir: Io.Dir, act: Act } = null,

    const Act = union(enum) { write: []const u8, replace: []const u8, chmod: Io.File.Permissions };

    var self: *Faulty = undefined;

    pub fn io(faulty: *Faulty) Io {
        faulty.vtable = testing.io.vtable.*;
        faulty.vtable.dirRename = rename;
        faulty.vtable.fileSync = sync;
        self = faulty;
        return .{ .userdata = testing.io.userdata, .vtable = &faulty.vtable };
    }

    fn rename(userdata: ?*anyopaque, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) Io.Dir.RenameError!void {
        defer self.renames += 1;
        if (self.intruder) |*own| if (own.at == self.renames) {
            own.dir.writeFile(testing.io, .{ .sub_path = own.change.path, .data = own.change.after }) catch return error.Unexpected;
        };
        if (self.renames >= self.first and self.renames - self.first < self.count) return error.HardwareFailure;
        return testing.io.vtable.dirRename(userdata, old_dir, old, new_dir, new);
    }

    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        defer self.syncs += 1;
        if (self.sync_intruder) |*own| if (own.at == self.syncs) {
            intrude(own.dir, own.path, own.act) catch return error.Unexpected;
        };
        return testing.io.vtable.fileSync(userdata, file);
    }

    fn intrude(dir: Io.Dir, path: []const u8, act: Act) !void {
        switch (act) {
            .write => |text| try dir.writeFile(testing.io, .{ .sub_path = path, .data = text }),
            .replace => |text| {
                var file = try dir.createFileAtomic(testing.io, path, .{ .replace = true });
                defer file.deinit(testing.io);
                try file.file.writeStreamingAll(testing.io, text);
                try file.replace(testing.io);
            },
            .chmod => |permissions| try dir.setFilePermissions(testing.io, path, permissions, .{}),
        }
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    const changes = [_]Change{
        .{ .path = "a", .before = "a0", .after = "a1" },
        .{ .path = "b", .before = "b0", .after = "b1" },
        .{ .path = "sub/c", .before = "c0", .after = "c1" },
    };

    fn init() !Fixture {
        var self: Fixture = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator) };
        errdefer self.deinit();
        try self.tmp.dir.createDirPath(testing.io, "sub");
        for (changes) |change| try self.tmp.dir.writeFile(testing.io, .{ .sub_path = change.path, .data = change.before });
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Also checks that no temporary file is left.
    fn expect(self: *Fixture, texts: [3][]const u8) !void {
        const arena = self.arena.allocator();
        for (changes, texts) |change, text| {
            try testing.expectEqualStrings(text, try self.tmp.dir.readFileAlloc(testing.io, change.path, arena, .limited(100)));
        }
        try testing.expectEqual(3, (try paths.expand(testing.io, arena, self.tmp.dir, "")).len);
    }
};

test "all files are written" {
    var f: Fixture = try .init();
    defer f.deinit();
    try testing.expectEqual(null, try commit(f.arena.allocator(), testing.io, f.tmp.dir, &Fixture.changes));
    try f.expect(.{ "a1", "b1", "c1" });
}

test "a rename that fails undoes the ones before it" {
    for (0..3) |first| {
        var f: Fixture = try .init();
        defer f.deinit();
        var faulty: Faulty = .{ .vtable = undefined, .first = first, .count = 1 };
        const failure = (try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes)).?;
        try testing.expectEqual(first, failure.index);
        try testing.expectEqual(.not_renamed, failure.cause);
        try testing.expectEqual(0, failure.stuck.len);
        try testing.expectEqual(first + 1 + first, faulty.renames);
        try f.expect(.{ "a0", "b0", "c0" });
    }
}

test "a file that cannot be put back is named" {
    var f: Fixture = try .init();
    defer f.deinit();
    var faulty: Faulty = .{ .vtable = undefined, .first = 2, .count = 2 };
    const failure = (try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes)).?;
    try testing.expectEqualDeep(@as([]const usize, &.{0}), failure.stuck);
    try f.expect(.{ "a1", "b0", "c0" });
}

test "a file that changed meanwhile, or is gone, stops everything" {
    var f: Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/c", .data = "mine" });
    try testing.expectEqualDeep(@as(?Failure, .{ .index = 2, .cause = .changed_meanwhile }), try commit(arena, testing.io, f.tmp.dir, &Fixture.changes));
    try f.expect(.{ "a0", "b0", "mine" });
    const gone = Fixture.changes ++ [_]Change{.{ .path = "d", .before = "", .after = "x" }};
    try testing.expectEqualDeep(@as(?Failure, .{ .index = 3, .cause = .not_writable }), try commit(arena, testing.io, f.tmp.dir, &gone));
    try f.expect(.{ "a0", "b0", "mine" });
}

test "an edit between two renames is kept, and the files before it are undone" {
    for (1..3) |edited| {
        var f: Fixture = try .init();
        defer f.deinit();
        const change = Fixture.changes[edited];
        var faulty: Faulty = .{ .vtable = undefined, .first = 0, .count = 0, .intruder = .{
            .at = edited - 1,
            .change = .{ .path = change.path, .before = change.before, .after = "me" },
            .dir = f.tmp.dir,
        } };
        const failure = try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes) orelse return error.EditLost;
        try testing.expectEqualDeep(Failure{ .index = edited, .cause = .changed_meanwhile }, failure);
        var wanted = [_][]const u8{ "a0", "b0", "c0" };
        wanted[edited] = "me";
        try f.expect(wanted);
    }
}

test "the way back keeps an edit of a file that was already replaced" {
    var f: Fixture = try .init();
    defer f.deinit();
    var faulty: Faulty = .{ .vtable = undefined, .first = 1, .count = 1, .intruder = .{
        .at = 1,
        .change = .{ .path = "a", .before = "a1", .after = "me" },
        .dir = f.tmp.dir,
    } };
    const failure = try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes) orelse return error.EditLost;
    try testing.expectEqualDeep(Failure{ .index = 1, .cause = .not_renamed, .stuck = &.{0} }, failure);
    try f.expect(.{ "me", "b0", "c0" });
}

test "the way back keeps what happens while the old text is flushed" {
    const Case = struct { act: Faulty.Act, text: []const u8 };
    const cases = [_]Case{ .{ .act = .{ .write = "me" }, .text = "me" }, .{ .act = .{ .replace = "a1" }, .text = "a1" } };
    for (cases) |case| {
        var f: Fixture = try .init();
        defer f.deinit();
        // INVARIANT: three files are flushed on the way there, so sync 3 is the first one back.
        var faulty: Faulty = .{ .vtable = undefined, .first = 1, .count = 1, .sync_intruder = .{
            .at = 3,
            .path = "a",
            .dir = f.tmp.dir,
            .act = case.act,
        } };
        const failure = try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes) orelse return error.EditLost;
        try testing.expectEqualDeep(Failure{ .index = 1, .cause = .not_renamed, .stuck = &.{0} }, failure);
        try f.expect(.{ case.text, "b0", "c0" });
    }
}

test "the way back keeps new permissions" {
    if (!@hasDecl(Io.File.Permissions, "fromMode")) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    var faulty: Faulty = .{ .vtable = undefined, .first = 1, .count = 1, .sync_intruder = .{
        .at = 3,
        .path = "a",
        .dir = f.tmp.dir,
        .act = .{ .chmod = .fromMode(0o700) },
    } };
    const failure = try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes) orelse return error.EditLost;
    try testing.expectEqualDeep(Failure{ .index = 1, .cause = .not_renamed, .stuck = &.{0} }, failure);
    try testing.expectEqual(0o700, (try f.tmp.dir.statFile(testing.io, "a", .{})).permissions.toMode() & 0o777);
    try f.expect(.{ "a1", "b0", "c0" });
}

test "a file that is longer than one read is compared as a whole" {
    var f: Fixture = try .init();
    defer f.deinit();
    var text: [40_000:0]u8 = @splat('x');
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = &text });
    try testing.expect(holds(testing.io, f.tmp.dir, "a", &text, null));
    text[39_999] = 'y';
    try testing.expect(!holds(testing.io, f.tmp.dir, "a", &text, null));
}

test "the umask takes no permissions away" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.tmp.dir.setFilePermissions(testing.io, "a", .fromMode(0o755), .{});
    const umask = std.os.linux.syscall1(.umask, 0o077);
    defer _ = std.os.linux.syscall1(.umask, umask);
    try testing.expectEqual(null, try commit(f.arena.allocator(), testing.io, f.tmp.dir, Fixture.changes[0..1]));
    try testing.expectEqual(0o755, (try f.tmp.dir.statFile(testing.io, "a", .{})).permissions.toMode() & 0o777);
}

test "permissions are kept" {
    if (!@hasDecl(Io.File.Permissions, "fromMode")) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.tmp.dir.setFilePermissions(testing.io, "a", .fromMode(0o750), .{});
    try testing.expectEqual(null, try commit(f.arena.allocator(), testing.io, f.tmp.dir, Fixture.changes[0..1]));
    try testing.expectEqual(0o750, (try f.tmp.dir.statFile(testing.io, "a", .{})).permissions.toMode() & 0o777);
}
