//! Runs the built `repo-check` on git repos made for it.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const paths = @import("paths");
const repo = @import("repo_check_main").repo_check.repo;

const MAX_OUTPUT_BYTES: usize = 1024 * 1024;

const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    program: []const u8,
    environ: std.process.Environ.Map,
    /// Written, and not added yet. One `git add` for all is much faster.
    pending: std.ArrayList([]const u8) = .empty,

    /// A repo in `repo` that passes, with room for other files next to it.
    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.pending = .empty;
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        errdefer {
            self.arena.deinit();
            self.tmp.cleanup();
        }
        const arena = self.arena.allocator();
        self.program = try Io.Dir.cwd().realPathFileAlloc(testing.io, paths.repo_check, arena);
        self.environ = try testing.environ.createMap(arena);
        // These tests can run in a hook, and must not touch the repo of that.
        for (repo.local_variables) |name| _ = self.environ.swapRemove(name);
        try self.tmp.dir.createDirPath(testing.io, "repo");
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, "repo", arena);
        // A drive can have no owners of files, and then git wants to be told.
        const safe = try arena.dupe(u8, self.root);
        std.mem.replaceScalar(u8, safe, '\\', '/');
        // The settings of the user must not matter.
        const settings = [_][2][]const u8{ .{ "core.autocrlf", "false" }, .{ "core.safecrlf", "false" }, .{ "core.fileMode", "false" }, .{ "safe.directory", safe } };
        try self.environ.put("GIT_CONFIG_COUNT", try arena.print("{d}", .{settings.len}));
        for (settings, 0..) |setting, i| {
            try self.environ.put(try arena.print("GIT_CONFIG_KEY_{d}", .{i}), setting[0]);
            try self.environ.put(try arena.print("GIT_CONFIG_VALUE_{d}", .{i}), setting[1]);
        }
        try self.git(&.{ "init", "-q" });
        try self.write("LICENSE", "MIT\n");
        try self.write("SECURITY.md", "Write to us.\n");
        try self.write(".gitattributes", "* text=auto eol=lf\n");
        try self.write("README.md", "# App\n\nSee [the source](src/main.py).\n");
        try self.write("src/main.py", "print(1)\n");
        const hooks = [_][]const u8{ ".githooks/pre-commit", ".githooks/pre-push" };
        for (hooks) |path| try self.write(path, "#!/bin/sh\n");
        try self.git(&(.{ "update-index", "--chmod=+x" } ++ hooks));
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn spawn(self: *Fixture, argv: []const []const u8) !Result {
        const result = try std.process.run(self.arena.allocator(), testing.io, .{
            .argv = argv,
            .cwd = .{ .path = self.root },
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
        return switch (result.term) {
            .exited => |code| .{ .code = code, .stdout = result.stdout, .stderr = result.stderr },
            else => error.Crashed,
        };
    }

    fn git(self: *Fixture, args: []const []const u8) !void {
        try self.track();
        try self.runGit(args);
    }

    fn track(self: *Fixture) !void {
        if (self.pending.items.len == 0) return;
        var at: usize = 0;
        while (at < self.pending.items.len) : (at += 50) {
            const end = @min(at + 50, self.pending.items.len);
            try self.runGit(try std.mem.concat(self.arena.allocator(), []const u8, &.{ &.{ "add", "--" }, self.pending.items[at..end] }));
        }
        self.pending.clearRetainingCapacity();
    }

    fn runGit(self: *Fixture, args: []const []const u8) !void {
        const result = try self.spawn(try std.mem.concat(self.arena.allocator(), []const u8, &.{ &.{"git"}, args }));
        errdefer std.debug.print("git: {s}\n", .{result.stderr});
        try testing.expectEqual(0, result.code);
    }

    /// Writes a file of the repo, which is tracked from the next command on.
    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.writeOutside(try std.mem.concat(self.arena.allocator(), u8, &.{ "repo/", path }), data);
        try self.pending.append(self.arena.allocator(), path);
    }

    fn writeOutside(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, std.fs.path.dirnamePosix(path) orelse ".");
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn check(self: *Fixture, args: []const []const u8) !Result {
        try self.track();
        return self.spawn(try std.mem.concat(self.arena.allocator(), []const u8, &.{ &.{self.program}, args }));
    }

    fn expect(self: *Fixture, code: u8, args: []const []const u8, stdout: []const u8) !void {
        const result = try self.check(args);
        errdefer std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ result.stdout, result.stderr });
        try testing.expectEqualStrings(stdout, result.stdout);
        try testing.expectEqual(code, result.code);
    }
};

test "a clean repo passes, also from a directory in it" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const passed = "repo-check: 7 files, 0 findings\n";
    try f.expect(0, &.{}, passed);
    try f.expect(0, &.{"src"}, passed);
    try f.expect(0, &.{ "--format", "json" }, "{\"summary\":{\"passed\":true,\"files\":7,\"findings\":0},\"findings\":[]}\n");
    // Files that are not tracked do not count.
    try f.writeOutside("repo/docs/a.md", "\r\n");
    try f.expect(0, &.{}, passed);
}

test "each broken rule fails, and its option turns it off" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.git(&.{ "rm", "-q", "--cached", "SECURITY.md" });
    try f.expect(1, &.{}, "SECURITY.md: required file is missing or not tracked\nrepo-check: 6 files, 1 findings\n");
    try f.expect(0, &.{"--no-oss"}, "repo-check: 6 files, 0 findings\n");
    try f.git(&.{ "add", "SECURITY.md" });

    try f.write("docs/a.md", "a\n");
    try f.expect(1, &.{}, "docs/a.md: nothing below docs/ may be tracked\nrepo-check: 8 files, 1 findings\n");
    try f.expect(0, &.{"--allow-docs"}, "repo-check: 8 files, 0 findings\n");
    try f.git(&.{ "rm", "-q", "-f", "docs/a.md" });

    try f.write("a.c", "a \xE2\x80\x94 b\n");
    try f.expect(1, &.{}, "a.c:1: em dash (U+2014); write - instead\nrepo-check: 8 files, 1 findings\n");
    try f.expect(0, &.{"--allow-dashes"}, "repo-check: 8 files, 0 findings\n");

    try f.write("a.c", "a();\n// workaround\n");
    try f.expect(1, &.{}, "a.c:2: comment announces a workaround; fix the cause\nrepo-check: 8 files, 1 findings\n");

    try f.write("a.c", "a();\n// plain narration\n");
    try f.expect(1, &.{}, "a.c:2: comment is not machine-consumed or tagged (SAFETY:/INVARIANT:/WIRE:/ABI:/SECURITY:); remove narration or tag the invariant\nrepo-check: 8 files, 1 findings\n");
    try f.expect(0, &.{"--allow-unearned-comments"}, "repo-check: 8 files, 0 findings\n");
}

test "line ends count as they are on disk" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("src/main.py", "a\nb\r\n");
    try f.write("run.bat", "a\r\n");
    try f.write("logo.png", "\x89PNG\r\n\x00");
    try f.expect(1, &.{}, "src/main.py:2: line ends with CRLF, and maybe others do\nrepo-check: 9 files, 1 findings\n");
}

test "a hook has to be executable for git" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.git(&.{ "update-index", "--chmod=-x", ".githooks/pre-push" });
    try f.expect(1, &.{}, ".githooks/pre-push: not executable; run git update-index --chmod=+x\nrepo-check: 7 files, 1 findings\n");
}

test "a required hook has to be a regular file for git" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    const blob = std.mem.trim(u8, (try f.spawn(&.{ "git", "hash-object", "LICENSE" })).stdout, "\r\n");
    for ([_][2][]const u8{ .{ "120000", "symlink" }, .{ "160000", "submodule" } }) |case| {
        try f.git(&.{ "update-index", "--cacheinfo", try arena.print("{s},{s},.githooks/pre-push", .{ case[0], blob }) });
        const wanted = try arena.print(".githooks/pre-push: a {s}; a required hook has to be a regular file\nrepo-check: 7 files, 1 findings\n", .{case[1]});
        try f.expect(1, &.{}, wanted);
        try f.expect(1, &.{"--staged"}, wanted);
    }
}

test "what is staged is checked with --staged, whatever the working tree has" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.writeOutside("terms", "zebra\n");
    const args = [_][]const u8{ "--denylist", "../terms", "--value-blind" };
    const staged = args ++ .{"--staged"};
    try f.write("src/main.py", "a = 1\nb = 'zebra'\n");
    // Binary, and larger than what is searched for a zero byte.
    const image: [20_000]u8 = @splat(0);
    try f.write("logo.png", &image);
    try f.write("empty", "");
    try f.track();
    // Removed from the working tree only, where the default looks.
    try f.writeOutside("repo/src/main.py", "a = 1\n");
    try f.expect(0, &args, "repo-check: 9 files, 0 findings\n");
    try f.expect(1, &staged, "src/main.py:2: blocked term matched (value hidden)\nrepo-check: 9 files, 1 findings\n");
    // And the other way round.
    try f.git(&.{ "add", "src/main.py" });
    try f.writeOutside("repo/src/main.py", "zebra\n");
    try f.expect(1, &args, "src/main.py:1: blocked term matched (value hidden)\nrepo-check: 9 files, 1 findings\n");
    try f.expect(0, &staged, "repo-check: 9 files, 0 findings\n");
}

test "an unmerged index gives no result with --staged" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const identity = [_][]const u8{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgSign=false" };
    const commit = identity ++ .{ "commit", "-q", "--no-verify", "-a", "-m", "x" };
    try f.git(&commit);
    try f.git(&.{ "checkout", "-q", "-b", "other" });
    try f.write("src/main.py", "a = 1\n");
    try f.git(&commit);
    try f.git(&.{ "checkout", "-q", "-b", "third", "HEAD~1" });
    try f.write("src/main.py", "a = 2\n");
    try f.git(&commit);
    const merge = try f.spawn(&(.{"git"} ++ identity ++ .{ "merge", "-q", "other" }));
    try testing.expectEqual(1, merge.code);
    try f.expect(2, &.{"--staged"}, "");
}

test "README.md and AGENTS.md have a largest size" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const large: [15361]u8 = @splat('a');
    try f.write("README.md", large[0..15360]);
    try f.write("AGENTS.md", large[0..6144]);
    try f.expect(0, &.{}, "repo-check: 8 files, 0 findings\n");
    try f.write("README.md", &large);
    try f.write("AGENTS.md", large[0..6145]);
    try f.expect(1, &.{},
        \\AGENTS.md: 6145 bytes, but at most 6144 are allowed
        \\README.md: 15361 bytes, but at most 15360 are allowed
        \\repo-check: 8 files, 2 findings
        \\
    );
    try f.expect(0, &.{ "--max-readme-bytes", "15361", "--max-agents-bytes", "6145" }, "repo-check: 8 files, 0 findings\n");
}

test "a denylist that cannot be used is no pass" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.writeOutside("empty", "");
    try f.writeOutside("comments", "# zebra\n\n  \n");
    for ([_][]const u8{ "../gone", "../empty", "../comments", "src", "" }) |path| {
        try f.expect(2, &.{ "--denylist", path }, "");
        try f.expect(2, &.{ "--denylist", path, "--value-blind", "--format", "json" }, "");
    }
}

test "a denied term is found, and never printed when it is to be hidden" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.writeOutside("terms", "# private\nzebra\nunused\n");
    try f.expect(0, &.{ "--denylist", "../terms", "--value-blind" }, "repo-check: 7 files, 0 findings\n");
    try f.write("src/main.py", "a = 1\nb = 'my ZeBrA secret'\n");
    try f.write("README.md", "[a](zebra.md)\n");
    try f.write("zebra/a.txt", "x\r\n");
    // Still in the index, so it would be published.
    try f.write("deleted.txt", "Zebra\n");
    try f.track();
    try f.tmp.dir.deleteFile(testing.io, "repo/deleted.txt");

    const blind = [_][]const u8{ "--denylist", "../terms", "--value-blind" };
    try f.expect(1, &blind,
        \\README.md:1: blocked term matched (value hidden)
        \\README.md:1: link to a path that is not tracked: ***.md
        \\deleted.txt:1: blocked term matched (value hidden)
        \\src/main.py:2: blocked term matched (value hidden)
        \\***/a.txt:1: line ends with CRLF, and maybe others do
        \\repo-check: 9 files, 5 findings
        \\
    );
    for ([_][]const []const u8{ &blind, &(blind ++ .{ "--format", "json" }) }) |args| {
        const result = try f.check(args);
        try testing.expectEqual(1, result.code);
        for ([_][]const u8{ result.stdout, result.stderr }) |output| {
            for ([_][]const u8{ "zebra", "secret" }) |word| try testing.expectEqual(null, std.ascii.findIgnoreCase(output, word));
        }
    }
    const open = try f.check(blind[0..2]);
    try testing.expectEqual(1, open.code);
    try testing.expect(std.mem.find(u8, open.stdout, "src/main.py:2: blocked term matched: zebra\n") != null);
}

test "json has a summary and every finding" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("a.c", "// hack\n");
    const result = try f.check(&.{ "--format", "json" });
    try testing.expectEqual(1, result.code);
    const Report = struct {
        summary: struct { passed: bool, files: usize, findings: usize },
        findings: []const struct { rule: []const u8, path: []const u8, line: ?usize, message: []const u8 },
    };
    const report = try std.json.parseFromSliceLeaky(Report, f.arena.allocator(), result.stdout, .{});
    try testing.expectEqualDeep(@FieldType(Report, "summary"){ .passed = false, .files = 8, .findings = 1 }, report.summary);
    try testing.expectEqualStrings("workaround", report.findings[0].rule);
    try testing.expectEqualStrings("a.c", report.findings[0].path);
    try testing.expectEqual(1, report.findings[0].line);
}

test "diagnostics are one JSON object on each line, with the bytes to replace" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const text = "a \u{2014} b\u{2013}\r\nc \nd\r\n";
    try f.write("a.txt", text);
    const result = try f.check(&.{ "--diagnostics-format=json", "--max-readme-bytes", "1" });
    try testing.expectEqual(1, result.code);
    try testing.expect(std.mem.endsWith(u8, result.stderr, "repo-check: 8 files, 6 findings\n"));
    const Diagnostic = struct {
        file: []const u8,
        line: ?usize,
        col: ?usize,
        rule: []const u8,
        message: []const u8,
        fixit: ?struct { start: usize, end: usize, replacement: []const u8 } = null,
    };
    const Wanted = struct { usize, usize, []const u8, usize, usize, []const u8 };
    const wanted = [_]Wanted{
        .{ 1, 3, "dash", 2, 5, "-" },                 .{ 1, 8, "dash", 7, 10, "-" }, .{ 1, 11, "crlf", 10, 11, "" },
        .{ 2, 2, "trailing_whitespace", 13, 14, "" }, .{ 3, 2, "crlf", 16, 17, "" },
    };
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    const whole = try std.json.parseFromSliceLeaky(Diagnostic, f.arena.allocator(), lines.next().?, .{});
    try testing.expectEqualStrings("README.md", whole.file);
    try testing.expectEqualStrings("readme_size", whole.rule);
    try testing.expect(whole.line == null and whole.col == null and whole.fixit == null);
    for (wanted) |want| {
        const have = try std.json.parseFromSliceLeaky(Diagnostic, f.arena.allocator(), lines.next().?, .{});
        errdefer std.debug.print("{s}", .{result.stdout});
        try testing.expectEqualStrings("a.txt", have.file);
        try testing.expectEqualDeep(want, Wanted{ have.line.?, have.col.?, have.rule, have.fixit.?.start, have.fixit.?.end, have.fixit.?.replacement });
        try testing.expect(have.message.len > 0);
    }
    try testing.expectEqual(null, lines.next());
}

test "repairs are shown first, and made only with --fix" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const io = testing.io;
    const text = "a \u{2014} b\r\nc \n";
    const script = "echo \u{2013} \r\n";
    const image = "\x89PNG \r\n\x00\u{2014}";
    try f.write("a.txt", text);
    try f.write("run.bat", script);
    try f.write("logo.png", image);
    try f.write("a.md", "one  \ntwo\n");
    try f.write("b.c", "// hack \n");
    try f.track();
    try f.writeOutside("repo/untracked.txt", text);

    const preview = try f.check(&.{"--fix-dry-run"});
    try testing.expectEqual(1, preview.code);
    for ([_][]const u8{ "a.txt:1: em dash", "+++ b/a.txt\n", "+a - b\n", "would fix 6 places in 3 files\n" }) |part| {
        errdefer std.debug.print("{s}", .{preview.stdout});
        try testing.expect(std.mem.find(u8, preview.stdout, part) != null);
    }
    const Contents = [2][]const u8;
    const arena = f.arena.allocator();
    for ([_]Contents{ .{ "a.txt", text }, .{ "run.bat", script }, .{ "b.c", "// hack \n" } }) |file| {
        try testing.expectEqualStrings(file[1], try f.tmp.dir.readFileAlloc(io, try std.mem.concat(arena, u8, &.{ "repo/", file[0] }), arena, .limited(64)));
    }

    try f.expect(1, &.{"--fix"},
        \\b.c:1: comment announces a workaround; fix the cause
        \\repo-check: fixed 6 places in 3 files
        \\repo-check: 12 files, 1 findings
        \\
    );
    for ([_]Contents{
        .{ "a.txt", "a - b\nc\n" }, .{ "run.bat", "echo -\r\n" }, .{ "logo.png", image }, .{ "a.md", "one  \ntwo\n" }, .{ "b.c", "// hack\n" }, .{ "untracked.txt", text },
    }) |file| {
        errdefer std.debug.print("{s}\n", .{file[0]});
        try testing.expectEqualStrings(file[1], try f.tmp.dir.readFileAlloc(io, try std.mem.concat(arena, u8, &.{ "repo/", file[0] }), arena, .limited(64)));
    }
    const again = try f.check(&.{ "--fix", "--diagnostics-format=json" });
    try testing.expectEqual(1, again.code);
    try testing.expect(std.mem.find(u8, again.stderr, "fixed 0 places in 0 files\n") != null);
}

test "a file that is binary by attribute, name or content is never repaired" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.write(".gitattributes", "* text=auto eol=lf\n*.raw binary\n/data/** binary\n");
    const text = "P3 \r\n\u{2014} \n";
    const latin1 = "caf\xE9 \n";
    const files = [_][2][]const u8{ .{ "a.raw", text }, .{ "data/b c.txt", text }, .{ "a.ppm", text }, .{ "latin1.txt", latin1 } };
    for (files) |file| try f.write(file[0], file[1]);
    try f.write("a.txt", text);

    const listed = try f.check(&.{"--diagnostics-format=json"});
    try testing.expectEqual(1, listed.code);
    for (files) |file| {
        var lines = std.mem.tokenizeScalar(u8, listed.stdout, '\n');
        while (lines.next()) |line| if (std.mem.find(u8, line, file[0]) != null) {
            try testing.expectEqualStrings("latin1.txt", file[0]);
            try testing.expectEqual(null, std.mem.find(u8, line, "fixit"));
        };
    }
    const fixed = try f.check(&.{"--fix"});
    try testing.expectEqual(1, fixed.code);
    try testing.expectEqualStrings("latin1.txt:1: spaces or tabs at the end of the line\nrepo-check: fixed 4 places in 1 files\nrepo-check: 12 files, 1 findings\n", fixed.stdout);
    try testing.expect(std.mem.find(u8, fixed.stderr, "not looked at for repairs: latin1.txt: the file is not UTF-8 text\n") != null);
    for (files ++ .{[2][]const u8{ "a.txt", "P3\n-\n" }}) |file| {
        errdefer std.debug.print("{s}\n", .{file[0]});
        try testing.expectEqualStrings(file[1], try f.tmp.dir.readFileAlloc(testing.io, try std.mem.concat(arena, u8, &.{ "repo/", file[0] }), arena, .limited(64)));
    }
}

test "variables that change pathspecs do not make a binary file text" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.write(".gitattributes", "* text=auto eol=lf\n*.raw binary\n");
    try f.write("a b.raw", "one \n");
    try f.track();
    for ([_][]const u8{ "GIT_LITERAL_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try f.environ.put(name, "1");
        defer _ = f.environ.swapRemove(name);
        for ([_][]const []const u8{ &.{}, &.{"--staged"}, &.{"--fix"} }) |args| try testing.expectEqual(0, (try f.check(args)).code);
        try testing.expectEqualStrings("one \n", try f.tmp.dir.readFileAlloc(testing.io, "repo/a b.raw", arena, .limited(64)));
    }
}

test "attributes of a staged check are the staged ones" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("a.txt", "one \n");
    try f.track();
    try f.writeOutside("repo/.gitattributes", "* text=auto eol=lf\n*.txt binary\n");
    try testing.expectEqual(0, (try f.check(&.{})).code);
    const staged = try f.check(&.{"--staged"});
    try testing.expectEqual(1, staged.code);
    try testing.expect(std.mem.startsWith(u8, staged.stdout, "a.txt:1: spaces or tabs at the end of the line\n"));
    try f.git(&.{ "add", ".gitattributes" });
    try f.writeOutside("repo/.gitattributes", "* text=auto eol=lf\n");
    try testing.expectEqual(0, (try f.check(&.{"--staged"})).code);
    try testing.expectEqual(1, (try f.check(&.{})).code);
}

test "the attributes of more files than a pipe holds are read" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    const name: [100]u8 = @splat('n');
    for (0..2000) |i| try f.write(try arena.print("d/{s}{d}", .{ &name, i }), "");
    try testing.expectEqual(0, (try f.check(&.{})).code);
}

test "a preview does not print a line with a hidden term" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.writeOutside("terms", "zebra\n");
    try f.write("a.txt", "my zebra secret \n");
    const result = try f.check(&.{ "--fix-dry-run", "--denylist", "../terms", "--value-blind" });
    try testing.expectEqual(1, result.code);
    try testing.expect(std.mem.find(u8, result.stdout, "would fix 1 places in 1 files\n") != null);
    for ([_][]const u8{ result.stdout, result.stderr }) |output| {
        for ([_][]const u8{ "zebra", "secret" }) |word| try testing.expectEqual(null, std.mem.find(u8, output, word));
    }
}

test "a repo with a build.zig is held to more, unless that is turned off" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("build.zig", "const  a = 1;\n");
    try f.write("build.zig.zon", ".{ .name = .a }\n");
    const fmt = [_][]const u8{ "--check-zig-fmt", "--zig", paths.zig };
    try f.expect(1, &fmt,
        \\build.zig.zon: has no minimum_zig_version
        \\build.zig: not formatted; run zig fmt
        \\repo-check: 9 files, 2 findings
        \\
    );
    try f.expect(0, &(fmt ++ .{"--skip-zig"}), "repo-check: 9 files, 0 findings\n");
    try f.write("build.zig", "const a = 1;\n");
    try f.write("build.zig.zon", ".{ .name = .a, .minimum_zig_version = \"0.17.1\" }\n");
    try f.expect(0, &fmt, "repo-check: 9 files, 0 findings\n");
    // A compiler that is not there gives no answer.
    try f.expect(2, &.{ "--check-zig-fmt", "--zig", "./no-such-zig" }, "");
}

test "a source that does not parse is named, and not quoted when terms are hidden" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.writeOutside("terms", "zebra\n");
    try f.write("build.zig", "const a = 1;\n");
    try f.write("build.zig.zon", ".{ .name = .a, .minimum_zig_version = \"0.17.1\" }\n");
    try f.write("src/bad.zig", "const a = \"zebra\" private private;\n");
    try f.write("src/loose.zig", "const  a = 1;\n");
    const open = [_][]const u8{ "--check-zig-fmt", "--zig", paths.zig };
    const blind = open ++ .{ "--denylist", "../terms", "--value-blind" };
    for ([_][]const []const u8{ &blind, &(blind ++ .{"--staged"}) }, 0..) |args, i| {
        const result = try f.check(args);
        try testing.expectEqual(1, result.code);
        for ([_][]const u8{ "src/bad.zig: zig fmt failed (output hidden)\n", "src/loose.zig: not formatted; run zig fmt\n", "11 files, 3 findings\n" }) |line| {
            errdefer std.debug.print("{d}: {s}\n", .{ i, result.stdout });
            try testing.expect(std.mem.find(u8, result.stdout, line) != null);
        }
        for ([_][]const u8{ result.stdout, result.stderr }) |output| {
            for ([_][]const u8{ "zebra", "private" }) |word| try testing.expectEqual(null, std.mem.find(u8, output, word));
        }
    }
    for ([_][]const []const u8{ &open, &(open ++ .{"--staged"}) }) |args| {
        const result = try f.check(args);
        try testing.expectEqual(1, result.code);
        try testing.expect(std.mem.find(u8, result.stdout, "private") != null);
    }

    // The staged source counts, not the one on disk.
    try f.writeOutside("repo/src/bad.zig", "const a = 1;\n");
    try f.writeOutside("repo/src/loose.zig", "const a = 1;\n");
    try f.expect(0, &open, "repo-check: 11 files, 0 findings\n");
    try testing.expectEqual(1, (try f.check(&(open ++ .{"--staged"}))).code);
}

test "the names in the header of a kernel are looked up, in what is staged too" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const header = "// Kernel: adds eight at a time\n// Reference: src/plain.zig#sum\n// Test: src/plain.zig#fast agrees\n";
    const plain = "pub fn sum() void {}\ntest \"fast agrees\" {}\n";
    try f.write("build.zig", "const a = 1;\n");
    try f.write("src/fast.zig", header ++ "pub fn fast() void {}\n");
    try f.write("src/plain.zig", plain);
    try f.expect(0, &.{}, "repo-check: 10 files, 0 findings\n");

    try f.write("src/plain.zig", "pub fn total() void {}\ntest \"fast agree\" {}\n");
    const broken =
        \\src/fast.zig:2: src/plain.zig has no symbol 'sum'
        \\src/fast.zig:3: src/plain.zig has no test 'fast agrees'
        \\repo-check: 10 files, 2 findings
        \\
    ;
    try f.expect(1, &.{}, broken);
    try f.writeOutside("repo/src/plain.zig", plain);
    try f.expect(0, &.{}, "repo-check: 10 files, 0 findings\n");
    try f.expect(1, &.{"--staged"}, broken);

    try f.git(&.{ "rm", "-q", "-f", "--cached", "src/plain.zig" });
    try f.expect(1, &.{},
        \\src/fast.zig:2: symbol of a kernel is in a file that is not tracked: src/plain.zig
        \\src/fast.zig:3: test of a kernel is in a file that is not tracked: src/plain.zig
        \\repo-check: 9 files, 2 findings
        \\
    );
}

test "a documented step that build.zig does not have fails" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const agents = "Run `zig build check`, `zig build <step>` or `zig build install`.\n";
    try f.write("AGENTS.md", agents);
    try f.write("tools/steps.zig", "pub fn add(b: anytype) void {\n    b.step(\"check\", \"\");\n}\n");
    try f.write("build.zig", "const steps = @import(\"tools/steps.zig\");\n");
    try f.expect(0, &.{}, "repo-check: 10 files, 0 findings\n");
    try f.write("AGENTS.md", agents ++ "Then `zig build nonexistent-step`.\n");
    const missing = "AGENTS.md:2: build.zig has no step 'nonexistent-step'\nrepo-check: 10 files, 1 findings\n";
    try f.expect(1, &.{}, missing);
    try f.expect(1, &.{"--staged"}, missing);
    try f.expect(0, &.{"--skip-zig"}, "repo-check: 10 files, 0 findings\n");

    try f.write("build.zig", "const steps = @import(\"steps\");\n");
    const open = try f.check(&.{});
    try testing.expectEqual(0, open.code);
    try testing.expect(std.mem.find(u8, open.stderr, "AGENTS.md:2: not checked: step 'nonexistent-step'") != null);

    try f.git(&.{ "rm", "-q", "-f", "build.zig" });
    try f.expect(0, &.{}, "repo-check: 9 files, 0 findings\n");
}

test "without a repo there is no pass" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.environ.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(f.root).?);
    // Not deleted, since some drives refuse that for the read-only files in it.
    try f.tmp.dir.rename("repo/.git", f.tmp.dir, "repo/no-git", testing.io);
    try f.expect(2, &.{}, "");
}
