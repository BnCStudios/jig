//! Asks `git` which files a repo tracks, and reads them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const fixits = @import("../edit/fixits.zig");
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
    /// Read what is staged, as a commit would take it, and not the working tree.
    is_staged: bool = false,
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

/// Checks the repo around `settings.dir`. Names and modes are those of the index.
/// Contents come from the working tree, or from the index too when
/// `settings.is_staged`: the two differ after an edit that is not staged. Writes to `log` why it could not.
pub fn checkRepo(gpa: Allocator, io: Io, arena: Allocator, settings: *const Settings, log: *Io.Writer) !Report {
    const top_line = try git(gpa, io, arena, settings, settings.dir, &.{ "rev-parse", "--show-toplevel" }, log);
    const top = std.mem.cutSuffix(u8, top_line, "\n") orelse top_line;
    const tracked = try parseListing(arena, try git(gpa, io, arena, settings, top, &.{ "ls-files", "-s", "-z" }, log));
    // The rules would see only one side of a merge, and nobody can commit it yet.
    if (settings.is_staged) for (tracked) |entry| if (entry.is_unmerged) {
        try log.writeAll("repo-check: the index has unmerged paths\n");
        return error.UnmergedIndex;
    };
    var blobs: Blobs = undefined;
    if (settings.is_staged) try blobs.start(io, settings, top);
    defer if (settings.is_staged) blobs.stop();
    var root = try Io.Dir.cwd().openDir(io, top, .{});
    defer root.close(io);

    const files = try arena.alloc(rules.File, tracked.len);
    for (files, tracked) |*file, entry| file.* = entry.file;
    var options = settings.rules;
    const binary_paths = try binaryPaths(gpa, io, arena, settings, top, tracked, log);
    options.binary_paths = &binary_paths;
    if (options.origin_slug == null) {
        if (originSlug(gpa, io, arena, settings, top)) |slug| options.origin_slug = slug;
    }
    var added_map: std.StringHashMapUnmanaged([]const rules.LineRange) = .empty;
    if (options.earned_comments == .added) {
        var sink: Io.Writer.Discarding = .init(&.{});
        const diff_args: []const []const u8 = if (settings.is_staged)
            &.{ "-c", "core.quotepath=false", "diff", "--cached", "--unified=0", "--no-color", "--no-renames" }
        else
            &.{ "-c", "core.quotepath=false", "diff", "HEAD", "--unified=0", "--no-color", "--no-renames" };
        if (git(gpa, io, arena, settings, top, diff_args, &sink.writer)) |diff_out| {
            added_map = try parseAddedLines(arena, diff_out);
            options.added_lines = &added_map;
        } else |_| {
            // Initial commit (no HEAD yet): check all tracked lines.
            options.earned_comments = .all;
        }
    }
    var checker: rules.Checker = try .init(arena, files, options);
    try checker.checkPaths();
    const contents: Contents = .{
        .gpa = gpa,
        .io = io,
        .settings = settings,
        .top = top,
        .root = root,
        .blobs = if (settings.is_staged) &blobs else null,
        .log = log,
    };
    for (tracked) |*entry| {
        if (entry.file.mode == .link or entry.file.mode == .submodule) continue;
        const bytes = try contents.read(entry, &checker);
        defer gpa.free(bytes);
        try checker.checkFile(entry.file.path, bytes);
    }
    while (checker.nextLookup()) |lookup| {
        const entry = for (tracked) |*entry| {
            if (std.mem.eql(u8, entry.file.path, lookup.path)) break entry;
        } else unreachable;
        const bytes = try contents.read(entry, &checker);
        defer gpa.free(bytes);
        try checker.inspect(gpa, &lookup, bytes);
    }
    try checker.finish();
    for (checker.notes.items) |note| try log.print("repo-check: {s}\n", .{note});
    if (settings.fmt_zig) |zig| if (checker.hasZig()) {
        if (!settings.is_staged) {
            try checkFormat(gpa, io, arena, zig, top, &checker);
        } else for (tracked) |entry| if (isFormatted(&entry.file)) {
            const source = try blobs.read(gpa, entry.oid, true);
            defer gpa.free(source);
            try checkFormatOf(gpa, io, zig, entry.file.path, source, &checker);
        };
    };
    return .{ .files = files.len, .findings = checker.findings.items };
}

pub const Fixes = struct {
    places: usize,
    files: usize,
    /// What changes. Null when a term that may not be printed could be in it.
    diff: ?[]const u8,
    is_cut: bool,
};

/// Repairs what has a safe repair in the tracked files of the working tree, or only
/// says what it would do. A file that is not there is left out. Writes to `log` why it could not.
pub fn fix(gpa: Allocator, io: Io, arena: Allocator, settings: *const Settings, is_dry_run: bool, log: *Io.Writer) !Fixes {
    const top_line = try git(gpa, io, arena, settings, settings.dir, &.{ "rev-parse", "--show-toplevel" }, log);
    const top = std.mem.cutSuffix(u8, top_line, "\n") orelse top_line;
    const tracked = try parseListing(arena, try git(gpa, io, arena, settings, top, &.{ "ls-files", "-s", "-z" }, log));
    var root = try Io.Dir.cwd().openDir(io, top, .{});
    defer root.close(io);
    var file_paths: std.ArrayList([]const u8) = .empty;
    const binary_paths = try binaryPaths(gpa, io, arena, settings, top, tracked, log);
    for (tracked) |entry| {
        if (entry.file.mode != .regular and entry.file.mode != .executable) continue;
        if (!binary_paths.contains(entry.file.path)) try file_paths.append(arena, entry.file.path);
    }

    const is_blind = settings.rules.is_value_blind;
    const plan = try fixits.plan(gpa, arena, io, root, file_paths.items, settings.rules.fixits());
    for (plan.skipped) |skipped| try log.print("repo-check: not looked at for repairs: {s}: {s}\n", .{ if (is_blind) "a file" else skipped.path, skipped.reason });
    var result: Fixes = .{ .places = plan.edits, .files = plan.changes.len, .diff = null, .is_cut = false };
    if (is_dry_run) {
        if (!is_blind) result.diff, result.is_cut = try plan.preview(arena, "");
        return result;
    }
    const failure = try plan.commit(arena, io, root) orelse return result;
    try log.print("repo-check: cannot repair {s}: {t}; {d} files stay repaired\n", .{ if (is_blind) "a file" else plan.changes[failure.index].path, failure.cause, failure.stuck.len });
    return error.NotRepaired;
}

/// The tracked files that have the attribute `binary`, as `git` reads it from all its
/// sources, with `.gitattributes` from the index when `settings.is_staged`.
fn binaryPaths(gpa: Allocator, io: Io, arena: Allocator, settings: *const Settings, top: []const u8, tracked: []const Tracked, log: *Io.Writer) !std.StringHashMapUnmanaged(void) {
    // INVARIANT: no pathspec such as `:(attr:binary)`, since variables change what those mean.
    const command = [_][]const u8{ "git", "-C", top, "check-attr", "--stdin", "-z", "binary", "--cached" };
    var child = try std.process.spawn(io, .{
        .argv = command[0 .. command.len - @intFromBool(!settings.is_staged)],
        .environ_map = settings.environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    // INVARIANT: it answers while it reads, so writing everything first could block both.
    var feeding = try io.concurrent(writePaths, .{ io, child.stdin.?, tracked });
    child.stdin = null;
    defer feeding.cancel(io) catch {};
    var buffer: [16 * 1024]u8 = undefined;
    var stdout = child.stdout.?.readerStreaming(io, &buffer);
    const listing = try stdout.interface.allocRemaining(gpa, .limited(MAX_LISTING_BYTES));
    defer gpa.free(listing);
    const term = try child.wait(io);
    if (!term.success()) {
        try log.writeAll("repo-check: git check-attr failed\n");
        return error.GitFailed;
    }
    try feeding.await(io);

    var found: std.StringHashMapUnmanaged(void) = .empty;
    var fields = std.mem.splitScalar(u8, listing, 0);
    for (tracked) |entry| {
        const path = entry.file.path;
        if (!std.mem.eql(u8, fields.next() orelse "", path)) return error.UnexpectedGitOutput;
        if (!std.mem.eql(u8, fields.next() orelse "", "binary")) return error.UnexpectedGitOutput;
        const value = fields.next() orelse return error.UnexpectedGitOutput;
        if (std.mem.eql(u8, value, "set")) try found.put(arena, path, {});
    }
    return found;
}

/// Closes `file` at the end, which `git` waits for.
fn writePaths(io: Io, file: Io.File, tracked: []const Tracked) !void {
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    for (tracked) |entry| {
        try writer.interface.writeAll(entry.file.path);
        try writer.interface.writeByte(0);
    }
    try writer.interface.flush();
}

/// Where the contents of tracked files come from, which is the same for every rule.
const Contents = struct {
    gpa: Allocator,
    io: Io,
    settings: *const Settings,
    top: []const u8,
    root: Io.Dir,
    /// Null for the working tree.
    blobs: ?*Blobs,
    log: *Io.Writer,

    /// Allocated with `gpa`. `checker` hides what may not be in the log.
    fn read(self: *const Contents, entry: *const Tracked, checker: *const rules.Checker) ![]u8 {
        const path = entry.file.path;
        if (self.blobs) |blobs| return blobs.read(self.gpa, entry.oid, needsSize(path)) catch |err| {
            try self.log.print("repo-check: cannot read {s} from the index\n", .{try checker.hide(path)});
            return err;
        };
        return readFile(self.gpa, self.io, self.root, path) catch |err| switch (err) {
            // INVARIANT: a deleted file is still there for `git`, which would publish it.
            error.FileNotFound, error.NotDir, error.IsDir => git(self.gpa, self.io, self.gpa, self.settings, self.top, &.{ "cat-file", "blob", entry.oid }, self.log),
            else => {
                try self.log.print("repo-check: cannot read {s}\n", .{try checker.hide(path)});
                return err;
            },
        };
    }
};

/// Reads files from the index with one `git cat-file`, since a process for each
/// would take long.
const Blobs = struct {
    io: Io,
    child: std.process.Child,
    in: Io.File.Writer,
    out: Io.File.Reader,
    in_buffer: [256]u8,
    out_buffer: [16 * 1024]u8,

    /// `self` must not move after this.
    fn start(self: *Blobs, io: Io, settings: *const Settings, top: []const u8) !void {
        self.io = io;
        self.child = try std.process.spawn(io, .{
            .argv = &.{ "git", "-C", top, "cat-file", "--batch" },
            .environ_map = settings.environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
        });
        self.in = self.child.stdin.?.writerStreaming(io, &self.in_buffer);
        self.out = self.child.stdout.?.readerStreaming(io, &self.out_buffer);
    }

    fn stop(self: *Blobs) void {
        self.child.kill(self.io);
    }

    /// All of the blob, or only its start when it is binary and not `is_whole`.
    fn read(self: *Blobs, gpa: Allocator, oid: []const u8, is_whole: bool) ![]u8 {
        try self.in.interface.print("{s}\n", .{oid});
        try self.in.interface.flush();
        const out = &self.out.interface;
        const size = try blobSize(oid, try out.takeDelimiter('\n') orelse return error.UnexpectedGitOutput);
        const start_bytes = try out.peek(@min(size, rules.SNIFF_BYTES));
        if (!is_whole and rules.isBinary(start_bytes)) {
            const bytes = try gpa.dupe(u8, start_bytes);
            errdefer gpa.free(bytes);
            try out.discardAll64(@as(u64, size) + 1);
            return bytes;
        }
        if (size > MAX_FILE_BYTES) return error.StreamTooLong;
        const bytes = try out.readAlloc(gpa, size);
        errdefer gpa.free(bytes);
        if (try out.takeByte() != '\n') return error.UnexpectedGitOutput;
        return bytes;
    }

    /// Reads a line like `<oid> blob <size>`.
    fn blobSize(oid: []const u8, line: []const u8) error{UnexpectedGitOutput}!usize {
        const rest = std.mem.cutPrefix(u8, line, oid) orelse return error.UnexpectedGitOutput;
        const size = std.mem.cutPrefix(u8, rest, " blob ") orelse return error.UnexpectedGitOutput;
        return std.fmt.parseInt(usize, size, 10) catch error.UnexpectedGitOutput;
    }
};

/// Whether a rule about the size of the file applies.
fn needsSize(path: []const u8) bool {
    return std.mem.eql(u8, path, "README.md") or std.mem.eql(u8, path, "AGENTS.md");
}

/// The whole file, or only its start when that shows that it is binary and no rule
/// about its size applies.
fn readFile(gpa: Allocator, io: Io, root: Io.Dir, path: []const u8) ![]u8 {
    if (!needsSize(path)) {
        var file = try root.openFile(io, path, .{});
        defer file.close(io);
        var start: [rules.SNIFF_BYTES]u8 = undefined;
        const bytes = start[0..try file.readPositionalAll(io, &start, 0)];
        if (rules.isBinary(bytes)) return gpa.dupe(u8, bytes);
    }
    return root.readFileAlloc(io, path, gpa, .limited(MAX_FILE_BYTES));
}

const Tracked = struct { file: rules.File, oid: []const u8, is_unmerged: bool = false };

/// Reads the output of `git ls-files -s -z`.
fn parseListing(arena: Allocator, listing: []const u8) ![]const Tracked {
    var tracked: std.ArrayList(Tracked) = .empty;
    var records = std.mem.tokenizeScalar(u8, listing, 0);
    while (records.next()) |record| {
        const info, const path = std.mem.cutScalar(u8, record, '\t') orelse return error.UnexpectedGitOutput;
        var fields = std.mem.tokenizeScalar(u8, info, ' ');
        const mode = fields.next() orelse return error.UnexpectedGitOutput;
        const oid = fields.next() orelse return error.UnexpectedGitOutput;
        const stage = fields.next() orelse return error.UnexpectedGitOutput;
        // During a merge, a path is there once for each side.
        if (tracked.getLastOrNull()) |last| if (std.mem.eql(u8, last.file.path, path)) continue;
        try tracked.append(arena, .{ .oid = oid, .is_unmerged = !std.mem.eql(u8, stage, "0"), .file = .{
            .path = path,
            .mode = if (std.mem.eql(u8, mode, "100755")) .executable else if (std.mem.eql(u8, mode, "120000")) .link else if (std.mem.eql(u8, mode, "160000")) .submodule else .regular,
        } });
    }
    return tracked.items;
}

fn originSlug(gpa: Allocator, io: Io, arena: Allocator, settings: *const Settings, dir: []const u8) ?[]const u8 {
    var sink: Io.Writer.Discarding = .init(&.{});
    const out = git(gpa, io, arena, settings, dir, &.{ "remote", "get-url", "origin" }, &sink.writer) catch return null;
    const url = std.mem.trim(u8, out, " \t\r\n");
    return parseGitHubSlug(url);
}

/// Parses `git diff --unified=0` output into added line ranges per repo-relative path.
pub fn parseAddedLines(arena: Allocator, diff: []const u8) Allocator.Error!std.StringHashMapUnmanaged([]const rules.LineRange) {
    var lists: std.StringHashMapUnmanaged(std.ArrayList(rules.LineRange)) = .empty;
    var current_path: ?[]const u8 = null;
    var in_hunk = false;
    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            in_hunk = false;
            current_path = null;
            continue;
        }
        if (in_hunk) {
            if (std.mem.startsWith(u8, line, "@@ ")) {
                // Fall through to parse the next hunk header.
            } else {
                continue;
            }
        }
        if (std.mem.startsWith(u8, line, "+++ ")) {
            const target = unquoteGitPath(arena, line[4..]) catch line[4..];
            if (std.mem.eql(u8, target, "/dev/null")) {
                current_path = null;
            } else {
                current_path = std.mem.cutPrefix(u8, target, "b/") orelse target;
            }
            continue;
        }
        if (!std.mem.startsWith(u8, line, "@@ ")) continue;
        in_hunk = true;
        const path = current_path orelse continue;
        const plus = std.mem.findScalar(u8, line, '+') orelse continue;
        const rest = line[plus + 1 ..];
        const end_num = std.mem.findAny(u8, rest, " ,@") orelse rest.len;
        const start = std.fmt.parseInt(usize, rest[0..end_num], 10) catch continue;
        var count: usize = 1;
        if (end_num < rest.len and rest[end_num] == ',') {
            const count_rest = rest[end_num + 1 ..];
            const end_count = std.mem.findAny(u8, count_rest, " @") orelse count_rest.len;
            count = std.fmt.parseInt(usize, count_rest[0..end_count], 10) catch 1;
        }
        if (count == 0) continue;
        const gop = try lists.getOrPut(arena, path);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, .{ .start = start, .end = start + count - 1 });
    }
    var result: std.StringHashMapUnmanaged([]const rules.LineRange) = .empty;
    var it = lists.iterator();
    while (it.next()) |entry| {
        try result.put(arena, entry.key_ptr.*, entry.value_ptr.items);
    }
    return result;
}

fn unquoteGitPath(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    const end = raw.len - 1;
    while (i < end) : (i += 1) {
        if (raw[i] != '\\' or i + 1 >= end) {
            try out.append(arena, raw[i]);
            continue;
        }
        i += 1;
        switch (raw[i]) {
            '\\' => try out.append(arena, '\\'),
            '"' => try out.append(arena, '"'),
            't' => try out.append(arena, '\t'),
            'n' => try out.append(arena, '\n'),
            'r' => try out.append(arena, '\r'),
            '0'...'7' => {
                if (i + 2 < end) {
                    const val = std.fmt.parseInt(u8, raw[i .. i + 3], 8) catch {
                        try out.append(arena, raw[i]);
                        continue;
                    };
                    try out.append(arena, val);
                    i += 2;
                } else {
                    try out.append(arena, raw[i]);
                }
            },
            else => try out.append(arena, raw[i]),
        }
    }
    return out.items;
}

pub fn parseGitHubSlug(url: []const u8) ?[]const u8 {
    // Strip scheme (`https://`, `ssh://`, etc.) and optional userinfo (`git@`) so the host matches exactly.
    const rest = if (std.mem.find(u8, url, "://")) |at| url[at + 3 ..] else url;
    const host_and_path = if (std.mem.findScalar(u8, rest, '@')) |at| rest[at + 1 ..] else rest;
    const after_host = if (std.ascii.startsWithIgnoreCase(host_and_path, "github.com/"))
        host_and_path["github.com/".len..]
    else if (std.ascii.startsWithIgnoreCase(host_and_path, "github.com:"))
        host_and_path["github.com:".len..]
    else
        return null;
    const trimmed = std.mem.trimEnd(u8, after_host, "/");
    const no_git = std.mem.cutSuffix(u8, trimmed, ".git") orelse trimmed;
    const slash = std.mem.findScalar(u8, no_git, '/') orelse return null;
    if (slash == 0 or slash + 1 >= no_git.len) return null;
    if (std.mem.findScalarPos(u8, no_git, slash + 1, '/') != null) return null;
    return no_git;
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

/// Whether `zig fmt` applies.
fn isFormatted(file: *const rules.File) bool {
    if (file.mode == .link or file.mode == .submodule) return false;
    return std.mem.endsWith(u8, file.path, ".zig") or std.mem.endsWith(u8, file.path, ".zon");
}

/// Holds `source`, the staged contents of `path`, to `zig fmt`.
fn checkFormatOf(gpa: Allocator, io: Io, zig: []const u8, path: []const u8, source: []const u8, checker: *rules.Checker) !void {
    const argv = [_][]const u8{ zig, "fmt", "--check", "--stdin", "--zon" };
    var child = try std.process.spawn(io, .{
        .argv = argv[0 .. argv.len - @intFromBool(!std.mem.endsWith(u8, path, ".zon"))],
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);
    // It reads everything before it writes, so neither waits for the other.
    try child.stdin.?.writeStreamingAll(io, source);
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: [4096]u8 = undefined;
    var stderr = child.stderr.?.readerStreaming(io, &buffer);
    const output = try stderr.interface.allocRemaining(gpa, .limited(MAX_FMT_OUTPUT_BYTES));
    defer gpa.free(output);
    const term = try child.wait(io);
    if (term != .exited) return error.ZigFmtCrashed;
    if (term.success()) return;
    const reason = std.mem.trim(u8, output, "\r\n");
    if (reason.len == 0) {
        try checker.add(.zig_fmt, path, null, not_formatted, .{});
    } else if (checker.options.is_value_blind) {
        try checker.add(.zig_fmt, path, null, fmt_failed_blind, .{});
    } else try checker.add(.zig_fmt, path, null, "zig fmt failed: {s}", .{reason});
}

const not_formatted = "not formatted; run zig fmt";
/// The compiler quotes whole lines of the source, and without the terms the rest
/// of such a line still says too much.
const fmt_failed_blind = "zig fmt failed (output hidden)";

fn checkFormat(gpa: Allocator, io: Io, arena: Allocator, zig: []const u8, top: []const u8, checker: *rules.Checker) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    const command = [_][]const u8{ zig, "fmt", "--check" };
    try argv.appendSlice(arena, &command);
    var size: usize = 0;
    for (checker.files, 0..) |file, i| {
        if (isFormatted(&file)) {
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
            while (lines.next()) |line| try checker.add(.zig_fmt, try arena.dupe(u8, std.mem.cutPrefix(u8, line, "./") orelse line), null, not_formatted, .{});
            const reason = std.mem.trim(u8, result.stderr, "\r\n");
            if (reason.len == 0 and result.stdout.len > 0) {
                // Only the list above.
            } else if (checker.options.is_value_blind) {
                try addBlindFailures(checker, argv.items[command.len..], reason);
            } else try checker.add(.zig_fmt, "build.zig", null, "zig fmt failed: {s}", .{reason});
        }
        argv.shrinkRetainingCapacity(command.len);
        size = 0;
    }
}

/// Names the files among `paths` that `reason` is about, and nothing else of it.
fn addBlindFailures(checker: *rules.Checker, paths: []const []const u8, reason: []const u8) !void {
    var has_path = false;
    for (paths) |path| {
        var lines = std.mem.tokenizeAny(u8, reason, "\r\n");
        const is_named = while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, path) orelse continue;
            if (std.mem.startsWith(u8, rest, ":")) break true;
        } else false;
        if (!is_named) continue;
        has_path = true;
        try checker.add(.zig_fmt, path["./".len..], null, fmt_failed_blind, .{});
    }
    if (!has_path) try checker.add(.zig_fmt, "build.zig", null, fmt_failed_blind, .{});
}

const testing = std.testing;

test "the listing of git is read, with each path once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tracked = try parseListing(arena, "100644 aa 0\ta b\x00100755 bb 1\tc\x00100644 cc 2\tc\x00120000 dd 0\td\te\x00160000 ee 0\tf\x00");
    try testing.expectEqualDeep(@as([]const Tracked, &.{
        .{ .oid = "aa", .file = .{ .path = "a b" } },
        .{ .oid = "bb", .is_unmerged = true, .file = .{ .path = "c", .mode = .executable } },
        .{ .oid = "dd", .file = .{ .path = "d\te", .mode = .link } },
        .{ .oid = "ee", .file = .{ .path = "f", .mode = .submodule } },
    }), tracked);
    try testing.expectError(error.UnexpectedGitOutput, parseListing(arena, "100644 aa 0 a"));
}

test "parseGitHubSlug handles https and ssh remotes" {
    try testing.expectEqualStrings("BnCStudios/jig", parseGitHubSlug("https://github.com/BnCStudios/jig.git").?);
    try testing.expectEqualStrings("BnCStudios/jig", parseGitHubSlug("https://github.com/BnCStudios/jig/").?);
    try testing.expectEqualStrings("BnCStudios/jig", parseGitHubSlug("git@github.com:BnCStudios/jig.git").?);
    try testing.expectEqualStrings("BnCStudios/jig", parseGitHubSlug("ssh://git@github.com/BnCStudios/jig").?);
    try testing.expectEqual(null, parseGitHubSlug("https://notgithub.com/BnCStudios/jig.git"));
    try testing.expectEqual(null, parseGitHubSlug("https://example.com/github.com/org/repo.git"));
    try testing.expectEqual(null, parseGitHubSlug("https://example.com/org/repo.git"));
}

test "parseAddedLines extracts hunk ranges and skips deletions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const diff =
        \\diff --git a/src/a.zig b/src/a.zig
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -1,2 +1,0 @@
        \\@@ -5,0 +6 @@
        \\+++ counter;
        \\@@ -10 +11,3 @@
        \\diff --git a/src/q.zig b/src/q.zig
        \\+++ "b/src/\303\251.zig"
        \\@@ -0,0 +1,2 @@
        \\diff --git a/src/gone.zig b/src/gone.zig
        \\+++ /dev/null
        \\@@ -1,3 +0,0 @@
        \\
    ;
    const map = try parseAddedLines(arena, diff);
    const a_ranges = map.get("src/a.zig").?;
    try testing.expectEqual(2, a_ranges.len);
    try testing.expectEqual(rules.LineRange{ .start = 6, .end = 6 }, a_ranges[0]);
    try testing.expectEqual(rules.LineRange{ .start = 11, .end = 13 }, a_ranges[1]);
    const q_ranges = map.get("src/\xc3\xa9.zig").?;
    try testing.expectEqual(1, q_ranges.len);
    try testing.expectEqual(rules.LineRange{ .start = 1, .end = 2 }, q_ranges[0]);
    try testing.expectEqual(null, map.get("src/gone.zig"));
}
