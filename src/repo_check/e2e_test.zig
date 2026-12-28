//! Runs the built `repo-check` on git repos made for it.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const paths = @import("paths");
const repo = @import("repo_check").repo;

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
        // The settings of the user must not matter.
        const settings = [_][2][]const u8{ .{ "core.autocrlf", "false" }, .{ "core.safecrlf", "false" }, .{ "core.fileMode", "false" } };
        try self.environ.put("GIT_CONFIG_COUNT", "3");
        for (settings, 0..) |setting, i| {
            try self.environ.put(try arena.print("GIT_CONFIG_KEY_{d}", .{i}), setting[0]);
            try self.environ.put(try arena.print("GIT_CONFIG_VALUE_{d}", .{i}), setting[1]);
        }
        try self.git(&.{ "init", "-q" });
        try self.write("LICENSE", "MIT\n");
        try self.write("SECURITY.md", "Write to us.\n");
        try self.write(".gitattributes", "* text=auto eol=lf\n");
        try self.write("README.md", "# App\n\nSee [the source](src/main.py).\n");
        try self.write("src/main.py", "print(1)  # says 1\n");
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
        try self.runGit(try std.mem.concat(self.arena.allocator(), []const u8, &.{ &.{ "add", "--" }, self.pending.items }));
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

test "without a repo there is no pass" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.environ.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(f.root).?);
    try f.tmp.dir.deleteTree(testing.io, "repo/.git");
    try f.expect(2, &.{}, "");
}
