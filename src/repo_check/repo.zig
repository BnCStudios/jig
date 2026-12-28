//! Asks `git` which files a repo tracks, and reads them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const rules = @import("check.zig");

/// Largest text file read. A larger one is an error, since a file that is not read
/// could hold anything.
pub const MAX_FILE_BYTES: usize = 256 * 1024 * 1024;
pub const MAX_DENYLIST_BYTES: usize = 1024 * 1024;
const MAX_LISTING_BYTES: usize = 256 * 1024 * 1024;
const MAX_FMT_OUTPUT_BYTES: usize = 16 * 1024 * 1024;
/// Most bytes of paths for one run of `zig fmt`. Windows allows 32 KiB in all.
const MAX_FMT_PATH_BYTES: usize = 16 * 1024;

/// Variables that point `git` at one repository, whatever directory it runs in.
/// A git hook has them set.
pub const local_variables = [_][]const u8{
    "GIT_DIR",              "GIT_WORK_TREE",                    "GIT_INDEX_FILE", "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",  "GIT_PREFIX",
};

pub const Settings = struct {
    /// A directory in the repo. All of the repo is checked.
    dir: []const u8 = ".",
    rules: rules.Options = .{},
    /// The compiler to run `fmt --check` with, or null to leave that out.
    fmt_zig: ?[]const u8 = null,
    environ: *const Environ.Map,
};

pub const Report = struct {
    files: usize,
    findings: []const rules.Finding,
};

/// The terms in the file at `path`. An error when there are none, because a check
/// against nothing passes always.
pub fn readDenylist(io: Io, arena: Allocator, path: []const u8) ![]const []const u8 {
    const source = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_DENYLIST_BYTES));
    const terms = try rules.parseTerms(arena, source);
    return if (terms.len > 0) terms else error.NoActiveTerms;
}

/// Checks the repo around `settings.dir`. Writes to `log` why it could not.
pub fn checkRepo(gpa: Allocator, io: Io, arena: Allocator, settings: *const Settings, log: *Io.Writer) !Report {
    const top_line = try git(gpa, io, arena, settings, settings.dir, &.{ "rev-parse", "--show-toplevel" }, log);
    const top = std.mem.cutSuffix(u8, top_line, "\n") orelse top_line;
    const tracked = try parseListing(arena, try git(gpa, io, arena, settings, top, &.{ "ls-files", "-s", "-z" }, log));
    var root = try Io.Dir.cwd().openDir(io, top, .{});
    defer root.close(io);

    const files = try arena.alloc(rules.File, tracked.len);
    for (files, tracked) |*file, entry| file.* = entry.file;
    var checker: rules.Checker = try .init(arena, files, settings.rules);
    try checker.checkPaths();
    for (tracked) |entry| {
        if (entry.file.mode == .link or entry.file.mode == .submodule) continue;
        const bytes = readFile(gpa, io, root, entry.file.path) catch |err| switch (err) {
            // Deleted, but not for `git`, which would still publish it.
            error.FileNotFound, error.NotDir, error.IsDir => try git(gpa, io, gpa, settings, top, &.{ "cat-file", "blob", entry.oid }, log),
            else => {
                try log.print("repo-check: cannot read {s}\n", .{try checker.hide(entry.file.path)});
                return err;
            },
        };
        defer gpa.free(bytes);
        try checker.checkFile(entry.file.path, bytes);
    }
    if (settings.fmt_zig) |zig| if (checker.hasZig()) try checkFormat(gpa, io, arena, zig, top, &checker);
    return .{ .files = files.len, .findings = checker.findings.items };
}

/// The whole file, or only its start when that shows that it is binary and no rule
/// about its size applies.
fn readFile(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8) ![]u8 {
    if (!std.mem.eql(u8, path, "README.md") and !std.mem.eql(u8, path, "AGENTS.md")) {
        var file = try root.openFile(io, path, .{});
        defer file.close(io);
        var start: [rules.SNIFF_BYTES]u8 = undefined;
        const bytes = start[0..try file.readPositionalAll(io, &start, 0)];
        if (rules.isBinary(bytes)) return gpa.dupe(u8, bytes);
    }
    return root.readFileAlloc(io, path, gpa, .limited(MAX_FILE_BYTES));
}

const Tracked = struct { file: rules.File, oid: []const u8 };

/// Reads the output of `git ls-files -s -z`.
fn parseListing(arena: Allocator, listing: []const u8) ![]const Tracked {
    var tracked: std.ArrayList(Tracked) = .empty;
    var records = std.mem.tokenizeScalar(u8, listing, 0);
    while (records.next()) |record| {
        const info, const path = std.mem.cutScalar(u8, record, '\t') orelse return error.UnexpectedGitOutput;
        var fields = std.mem.tokenizeScalar(u8, info, ' ');
        const mode = fields.next() orelse return error.UnexpectedGitOutput;
        const oid = fields.next() orelse return error.UnexpectedGitOutput;
        // During a merge, a path is there once for each side.
        if (tracked.getLastOrNull()) |last| if (std.mem.eql(u8, last.file.path, path)) continue;
        try tracked.append(arena, .{ .oid = oid, .file = .{
            .path = path,
            .mode = if (std.mem.eql(u8, mode, "100755")) .executable else if (std.mem.eql(u8, mode, "120000")) .link else if (std.mem.eql(u8, mode, "160000")) .submodule else .regular,
        } });
    }
    return tracked.items;
}

/// What `git` prints, allocated with `allocator`.
fn git(gpa: Allocator, io: Io, allocator: Allocator, settings: *const Settings, dir: []const u8, args: []const []const u8, log: *Io.Writer) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "git", "-C", dir });
    try argv.appendSlice(gpa, args);
    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .environ_map = settings.environ,
        .stdout_limit = .limited(MAX_LISTING_BYTES),
        .stderr_limit = .limited(MAX_LISTING_BYTES),
    }) catch |err| {
        try log.writeAll("repo-check: cannot run git\n");
        return err;
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        // Its message can quote a path, which may have to stay hidden.
        try log.print("repo-check: git {s} failed\n", .{args[0]});
        if (!settings.rules.is_value_blind) try log.writeAll(result.stderr);
        return error.GitFailed;
    }
    return allocator.dupe(u8, result.stdout);
}

fn checkFormat(gpa: Allocator, io: Io, arena: Allocator, zig: []const u8, top: []const u8, checker: *rules.Checker) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    const command = [_][]const u8{ zig, "fmt", "--check" };
    try argv.appendSlice(arena, &command);
    var size: usize = 0;
    for (checker.files, 0..) |file, i| {
        const is_zig = std.mem.endsWith(u8, file.path, ".zig") or std.mem.endsWith(u8, file.path, ".zon");
        if (is_zig and file.mode != .link and file.mode != .submodule) {
            // A path can start with a `-`.
            const path = try std.mem.concat(arena, u8, &.{ "./", file.path });
            try argv.append(arena, path);
            size += path.len + 3;
        }
        if (argv.items.len == command.len or (size < MAX_FMT_PATH_BYTES and i + 1 < checker.files.len)) continue;
        const result = try std.process.run(gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .path = top },
            .stdout_limit = .limited(MAX_FMT_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_FMT_OUTPUT_BYTES),
        });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        if (result.term != .exited) return error.ZigFmtCrashed;
        if (!result.term.success()) {
            var lines = std.mem.tokenizeAny(u8, result.stdout, "\r\n");
            while (lines.next()) |line| try checker.add(.zig_fmt, try arena.dupe(u8, std.mem.cutPrefix(u8, line, "./") orelse line), null, "not formatted; run zig fmt", .{});
            const reason = std.mem.trim(u8, result.stderr, "\r\n");
            if (reason.len > 0 or result.stdout.len == 0) try checker.add(.zig_fmt, "build.zig", null, "zig fmt failed: {s}", .{reason});
        }
        argv.shrinkRetainingCapacity(command.len);
        size = 0;
    }
}

const testing = std.testing;

test "the listing of git is read, with each path once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tracked = try parseListing(arena, "100644 aa 0\ta b\x00100755 bb 1\tc\x00100644 cc 2\tc\x00120000 dd 0\td\te\x00160000 ee 0\tf\x00");
    try testing.expectEqualDeep(@as([]const Tracked, &.{
        .{ .oid = "aa", .file = .{ .path = "a b" } },
        .{ .oid = "bb", .file = .{ .path = "c", .mode = .executable } },
        .{ .oid = "dd", .file = .{ .path = "d\te", .mode = .link } },
        .{ .oid = "ee", .file = .{ .path = "f", .mode = .submodule } },
    }), tracked);
    try testing.expectError(error.UnexpectedGitOutput, parseListing(arena, "100644 aa 0 a"));
}
