//! The few questions a lane has for `git`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const fs_path = std.fs.path;

/// Most output of one command that is read.
pub const MAX_OUTPUT_BYTES: usize = 1024 * 1024;

/// Variables that point `git` at one repository, whatever directory it runs in.
/// A git hook that starts a lane has them set.
pub const local_variables = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_PREFIX",
};

pub const Repo = struct {
    /// Top of the worktree.
    top: []const u8,
    /// Shared by all worktrees.
    common_dir: []const u8,

    /// The main worktree, from everywhere in the repo. The current one when
    /// there is no main one, as in a submodule.
    pub fn main(self: *const Repo) []const u8 {
        if (!std.mem.eql(u8, fs_path.basename(self.common_dir), ".git")) return self.top;
        return fs_path.dirname(self.common_dir) orelse self.top;
    }
};

pub const Result = struct {
    passed: bool,
    /// Without the line end.
    stdout: []const u8,
    stderr: []const u8,
};

pub const Git = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    /// Without `local_variables`.
    environ: *const Environ.Map,

    pub fn run(self: *const Git, dir: []const u8, args: []const []const u8) !Result {
        const result = std.process.run(self.gpa, self.io, .{
            .argv = try std.mem.concat(self.arena, []const u8, &.{ &.{ "git", "-C", dir }, args }),
            .environ_map = self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        }) catch |err| switch (err) {
            error.FileNotFound => return error.GitNotFound,
            else => return err,
        };
        defer self.gpa.free(result.stdout);
        defer self.gpa.free(result.stderr);
        return .{
            .passed = result.term.success(),
            .stdout = try self.arena.dupe(u8, std.mem.trimEnd(u8, result.stdout, "\r\n")),
            .stderr = try self.arena.dupe(u8, std.mem.trimEnd(u8, result.stderr, "\r\n")),
        };
    }

    /// The repo around `dir`, or null when there is none or `git` is missing.
    pub fn find(self: *const Git, dir: []const u8) !?Repo {
        const result = self.run(dir, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" }) catch |err| switch (err) {
            error.GitNotFound => return null,
            else => return err,
        };
        if (!result.passed) return null;
        var lines = std.mem.tokenizeAny(u8, result.stdout, "\r\n");
        const top = lines.next() orelse return null;
        const common_dir = lines.next() orelse return null;
        return .{ .top = try self.real(top), .common_dir = try self.real(common_dir) };
    }

    /// `git` writes paths with `/` on Windows too.
    fn real(self: *const Git, path: []const u8) ![]const u8 {
        return Io.Dir.cwd().realPathFileAlloc(self.io, path, self.arena);
    }

    /// The full hash of the commit that `name` stands for.
    pub fn commit(self: *const Git, dir: []const u8, name: []const u8) !?[]const u8 {
        if (name.len == 0 or name[0] == '-') return null;
        const result = try self.run(dir, &.{ "rev-parse", "--verify", "--quiet", try self.arena.print("{s}^{{commit}}", .{name}) });
        return if (result.passed and result.stdout.len > 0) result.stdout else null;
    }

    /// Whether files in `dir` differ from its last commit, or are in none. Null
    /// when `git` cannot tell.
    pub fn isDirty(self: *const Git, dir: []const u8) !?bool {
        const result = self.run(dir, &.{ "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none" }) catch |err| switch (err) {
            // Too many to list.
            error.StreamTooLong => return true,
            else => return err,
        };
        return if (result.passed) result.stdout.len > 0 else null;
    }

    /// Whether one of `commits` leads to work that would be lost with `branch`:
    /// a commit that no other branch, tag or remote has, wherever it was made.
    /// Null when `git` cannot tell.
    pub fn hasUnmerged(self: *const Git, common_dir: []const u8, commits: []const []const u8, branch: []const u8) !?bool {
        if (commits.len == 0) return false;
        // They can come from a file, and must not be taken for options.
        for (commits) |hash| for (hash) |c| if (!std.ascii.isHex(c)) return null;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(self.arena, &.{ "rev-list", "--max-count=1" });
        try args.appendSlice(self.arena, commits);
        // The exclusion counts for the next option only.
        try args.appendSlice(self.arena, &.{ "--not", try self.arena.print("--exclude={s}", .{branch}), "--branches", "--tags", "--remotes" });
        const result = try self.run(common_dir, args.items);
        return if (result.passed) result.stdout.len > 0 else null;
    }

    /// Makes `branch`, and fails when there is one already, even if it was made
    /// a moment ago.
    pub fn createBranch(self: *const Git, common_dir: []const u8, branch: []const u8, start: []const u8) !Result {
        return self.run(common_dir, &.{ "branch", "--no-track", branch, start });
    }

    /// Deletes `branch`, and fails when it is not at `tip`, so that no commit is
    /// lost that the caller does not know about. Fails as well when a worktree
    /// uses it, which `update-ref` does not look at.
    pub fn deleteBranch(self: *const Git, common_dir: []const u8, branch: []const u8, tip: []const u8) !Result {
        const all = try self.worktrees(common_dir) orelse return .{ .passed = false, .stdout = "", .stderr = "git cannot tell whether a worktree uses it" };
        if (try self.userOf(common_dir, all, branch, null)) |user| {
            return .{ .passed = false, .stdout = "", .stderr = try self.arena.print("it is in use in {s}", .{user}) };
        }
        const result = try self.run(common_dir, &.{ "update-ref", "--no-deref", "-d", try refOf(self.arena, branch), tip });
        if (!result.passed) return result;
        // `git` has no lock for this, so somebody can check it out in between.
        if (try self.userOf(common_dir, try self.worktrees(common_dir) orelse &.{}, branch, null)) |user| {
            const restored = try self.createBranch(common_dir, branch, tip);
            const state = if (restored.passed) "was put back" else "is gone";
            return .{ .passed = false, .stdout = "", .stderr = try self.arena.print("it was just taken into use in {s}, and {s}", .{ user, state }) };
        }
        // As `git branch -D` does. Most branches have no section.
        _ = try self.run(common_dir, &.{ "config", "--remove-section", try self.arena.print("branch.{s}", .{branch}) });
        return result;
    }

    /// All worktrees that `git` has on record, also those whose directory is
    /// gone. Null when `git` cannot tell.
    pub fn worktrees(self: *const Git, common_dir: []const u8) !?[]const Worktree {
        // Only this way, a line end in a path is not the end of it.
        const exact = try self.run(common_dir, &.{ "worktree", "list", "--porcelain", "-z" });
        if (exact.passed) return try parseWorktrees(self.arena, exact.stdout, 0);
        // Before Git 2.36.
        const result = try self.run(common_dir, &.{ "worktree", "list", "--porcelain" });
        return if (result.passed) try parseWorktrees(self.arena, result.stdout, '\n') else null;
    }

    /// Where `branch` is in use, other than in the worktree at `except`: it is
    /// checked out there, or a rebase or bisection will go back to it. For `git
    /// worktree list`, that one is on no branch.
    pub fn userOf(self: *const Git, common_dir: []const u8, all: []const Worktree, branch: []const u8, except: ?[]const u8) !?[]const u8 {
        for (all) |*worktree| {
            if (except != null and worktree.isAt(except.?)) continue;
            if (worktree.branch) |other| if (std.mem.eql(u8, other, branch)) return worktree.path;
        }
        if (try self.isPausedOn(common_dir, branch)) return common_dir;
        const parent = try fs_path.join(self.arena, &.{ common_dir, "worktrees" });
        var dir = Io.Dir.cwd().openDir(self.io, parent, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const git_dir = try fs_path.join(self.arena, &.{ parent, entry.name });
            if (!try self.isPausedOn(git_dir, branch)) continue;
            // Names the `.git` file of the worktree, from here if it is relative.
            const link = try self.readState(git_dir, "gitdir") orelse return git_dir;
            const file = try fs_path.resolve(self.arena, &.{ git_dir, std.mem.trimEnd(u8, link, "\r\n") });
            const worktree: Worktree = .{ .path = fs_path.dirname(file) orelse return git_dir };
            if (except == null or !worktree.isAt(except.?)) return worktree.path;
        }
        return null;
    }

    /// Whether what was begun in the worktree of `git_dir` ends on `branch`, or
    /// moves it.
    fn isPausedOn(self: *const Git, git_dir: []const u8, branch: []const u8) !bool {
        const ref = try refOf(self.arena, branch);
        for ([_][]const u8{ "rebase-merge/head-name", "rebase-merge/update-refs", "rebase-apply/head-name", "BISECT_START" }) |name| {
            var lines = std.mem.tokenizeAny(u8, try self.readState(git_dir, name) orelse continue, "\r\n");
            // A bisection leaves out the prefix.
            while (lines.next()) |line| if (std.mem.eql(u8, line, ref) or std.mem.eql(u8, line, branch)) return true;
        }
        return false;
    }

    fn readState(self: *const Git, git_dir: []const u8, name: []const u8) !?[]const u8 {
        const file = try fs_path.join(self.arena, &.{ git_dir, name });
        return Io.Dir.cwd().readFileAlloc(self.io, file, self.arena, .limited(MAX_OUTPUT_BYTES)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }
};

pub const Worktree = struct {
    /// As `git` writes it, so compare it with `isAt`.
    path: []const u8,
    /// Null on a branch without a commit. Zeros when `git` cannot read it, which
    /// no command takes for a commit.
    head: ?[]const u8 = null,
    /// Null when `head` is detached.
    branch: ?[]const u8 = null,

    pub fn isAt(self: *const Worktree, path: []const u8) bool {
        if (builtin.os.tag != .windows) return std.mem.eql(u8, self.path, path);
        if (self.path.len != path.len) return false;
        return for (self.path, path) |a, b| {
            if (std.ascii.toLower(a) != std.ascii.toLower(b) and !(fs_path.isSep(a) and fs_path.isSep(b))) break false;
        } else true;
    }
};

fn parseWorktrees(arena: Allocator, text: []const u8, line_end: u8) Allocator.Error![]const Worktree {
    var all: std.ArrayList(Worktree) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, line_end);
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "worktree ")) |path| try all.append(arena, .{ .path = path });
        if (all.items.len == 0) continue;
        const last = &all.items[all.items.len - 1];
        if (std.mem.cutPrefix(u8, line, "HEAD ")) |hash| last.head = hash;
        if (std.mem.cutPrefix(u8, line, "branch " ++ branch_prefix)) |name| {
            last.branch = name;
            if (last.head) |hash| if (std.mem.trim(u8, hash, "0").len == 0) {
                last.head = null;
            };
        }
    }
    return all.items;
}

const branch_prefix = "refs/heads/";

/// The full name of `branch`, which stands for nothing else.
pub fn refOf(arena: Allocator, branch: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ branch_prefix, branch });
}

const testing = std.testing;

test "worktrees are read with their branch, or their detached commit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const zeros = "0000000000000000000000000000000000000000";
    const found = try parseWorktrees(arena_state.allocator(), "worktree /r/my app\nHEAD 12ab\nbranch refs/heads/main\n\n" ++
        "worktree /w/gone\nHEAD 34cd\ndetached\nprunable gitdir file points to non-existent location\n\n" ++
        "worktree /w/new\nHEAD " ++ zeros ++ "\nbranch refs/heads/lane/new\n\n" ++
        "worktree /w/broken\nHEAD " ++ zeros ++ "\ndetached\n\nworktree /r/bare\nbare", '\n');
    try testing.expectEqualDeep(&[_]Worktree{
        .{ .path = "/r/my app", .head = "12ab", .branch = "main" },
        .{ .path = "/w/gone", .head = "34cd" },
        .{ .path = "/w/new", .branch = "lane/new" },
        .{ .path = "/w/broken", .head = zeros },
        .{ .path = "/r/bare" },
    }, found);
    const exact = try parseWorktrees(arena_state.allocator(), "worktree /w/two\nlines\x00HEAD 12ab\x00branch refs/heads/a\x00\x00worktree /w/b\x00HEAD 34cd\x00detached\x00\x00", 0);
    try testing.expectEqualDeep(&[_]Worktree{
        .{ .path = "/w/two\nlines", .head = "12ab", .branch = "a" },
        .{ .path = "/w/b", .head = "34cd" },
    }, exact);
    try testing.expect(found[1].isAt("/w/gone") and !found[1].isAt("/w/gon"));
    try testing.expectEqual(builtin.os.tag == .windows, found[1].isAt("\\W\\gone"));
}

test "the main worktree is found from the shared directory" {
    const linked: Repo = .{ .top = "/w/fix", .common_dir = "/r/app/.git" };
    try testing.expectEqualStrings("/r/app", linked.main());
    const submodule: Repo = .{ .top = "/r/app/lib", .common_dir = "/r/app/.git/modules/lib" };
    try testing.expectEqualStrings("/r/app/lib", submodule.main());
}
