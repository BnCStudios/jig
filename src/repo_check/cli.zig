//! Command line front end for `repo_check`.
//!
//! Exit codes: 0 when the repo passes, 1 when it does not, 2 when the arguments
//! or the input could not be used. Only 0 is a pass.

const std = @import("std");
const repo_check = @import("root.zig");
const rules = repo_check.check;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const usage =
    \\usage: repo-check [options] [DIR]
    \\
    \\Checks the files that git tracks in the repo around DIR (default: .): line ends,
    \\hooks, files that every public repo needs, sizes, links, dashes, workaround
    \\comments, and earned comments. It works for any language.
    \\
    \\Three line comments in a row are the header of a tuned kernel, and what they name
    \\has to be there, in tracked files:
    \\  // Kernel: <description>
    \\  // Reference: <path#symbol>
    \\  // Test: <path#test name>
    \\
    \\With a build.zig, the steps of zig build commands in README.md and AGENTS.md, in
    \\inline code and in sh blocks, have to be in the build script or in a file that it
    \\imports. What only a package or a run of the script could tell is noted on stderr.
    \\
    \\Names and modes come from the index, and contents from the working tree. So by
    \\default, text that is staged but no longer in the working tree is NOT seen. Use
    \\--staged in a pre-commit hook.
    \\
    \\  --staged             read contents from the index too, as a commit takes them
    \\  --no-oss             do not ask for LICENSE, SECURITY.md, .gitattributes and hooks
    \\  --allow-docs         allow docs/ and .ouroboros/
    \\  --allow-dashes       allow en and em dashes
    \\  --max-readme-bytes N largest README.md (default: 15360)
    \\  --max-agents-bytes N largest AGENTS.md (default: 6144)
    \\
    \\  --denylist PATH      fail for text files with a term of this file, in any case.
    \\                       One term on each line; # starts a comment. A file that is
    \\                       missing or has no terms is an error
    \\  --value-blind        never print a term of the denylist, nor a line that has one
    \\
    \\  --skip-zig           leave out the checks for a repo with a build.zig
    \\  --check-zig-fmt      also run zig fmt --check there
    \\  --zig ZIG            the compiler for that (default: zig)
    \\  --earned-comments-added  only check added lines in git diff for earned comments
    \\  --allow-unearned-comments  do not enforce the earned-comments rule
    \\
    \\  --format text|json   output format (default: text)
    \\  --help               show this message
    \\
;

const Format = enum { text, json };

const Arguments = struct {
    dir: ?[]const u8 = null,
    format: Format = .text,
    denylist: ?[]const u8 = null,
    zig: []const u8 = "zig",
    has_fmt: bool = false,
    is_staged: bool = false,
    is_help: bool = false,
    options: rules.Options = .{},

    fn parse(args: []const []const u8) error{Usage}!Arguments {
        var self: Arguments = .{};
        const flags = [_]struct { []const u8, *bool, bool }{
            .{ "--help", &self.is_help, true },
            .{ "--staged", &self.is_staged, true },
            .{ "--no-oss", &self.options.has_oss, false },
            .{ "--allow-docs", &self.options.allow_docs, true },
            .{ "--allow-dashes", &self.options.allow_dashes, true },
            .{ "--value-blind", &self.options.is_value_blind, true },
            .{ "--skip-zig", &self.options.skip_zig, true },
            .{ "--check-zig-fmt", &self.has_fmt, true },
        };
        var index: usize = 0;
        next: while (index < args.len) : (index += 1) {
            const arg = args[index];
            for (flags) |flag| if (std.mem.eql(u8, arg, flag[0])) {
                flag[1].* = flag[2];
                continue :next;
            };
            if (std.mem.eql(u8, arg, "--earned-comments-added")) {
                self.options.earned_comments = .added;
            } else if (std.mem.eql(u8, arg, "--allow-unearned-comments")) {
                self.options.earned_comments = .off;
            } else if (std.mem.eql(u8, arg, "--max-readme-bytes")) {
                self.options.max_readme_bytes = try number(args, &index);
            } else if (std.mem.eql(u8, arg, "--max-agents-bytes")) {
                self.options.max_agents_bytes = try number(args, &index);
            } else if (std.mem.eql(u8, arg, "--denylist")) {
                self.denylist = try value(args, &index);
            } else if (std.mem.eql(u8, arg, "--zig")) {
                self.zig = try value(args, &index);
            } else if (std.mem.eql(u8, arg, "--format")) {
                self.format = std.meta.stringToEnum(Format, try value(args, &index)) orelse return error.Usage;
            } else {
                if (self.dir != null or arg.len == 0 or arg[0] == '-') return error.Usage;
                self.dir = arg;
            }
        }
        // Somebody who asks for this expects a denylist to be read.
        if (self.options.is_value_blind and self.denylist == null and !self.is_help) return error.Usage;
        return self;
    }

    fn value(args: []const []const u8, index: *usize) error{Usage}![]const u8 {
        index.* += 1;
        if (index.* == args.len or args[index.*].len == 0) return error.Usage;
        return args[index.*];
    }

    fn number(args: []const []const u8, index: *usize) error{Usage}!usize {
        return std.fmt.parseInt(usize, try value(args, index), 10) catch error.Usage;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const arguments = Arguments.parse(if (args.len > 0) args[1..] else args) catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    var stderr = Io.File.stderr().writerStreaming(init.io, &.{});
    if (arguments.is_help) {
        try stdout.interface.writeAll(usage);
        try stdout.interface.flush();
        return 0;
    }
    var options = arguments.options;
    if (arguments.denylist) |path| options.denied = repo_check.repo.readDenylist(init.io, arena, path) catch |err| {
        std.debug.print("repo-check: cannot use the denylist: {t}\n", .{err});
        return 2;
    };
    var environ = try init.environ_map.clone(arena);
    // In a hook, these name the repo of the hook, and not the one around DIR.
    if (arguments.dir != null) for (repo_check.repo.local_variables) |name| {
        _ = environ.swapRemove(name);
    };
    const report = repo_check.repo.checkRepo(init.gpa, init.io, arena, &.{
        .dir = arguments.dir orelse ".",
        .is_staged = arguments.is_staged,
        .rules = options,
        .fmt_zig = if (arguments.has_fmt) arguments.zig else null,
        .environ = &environ,
    }, &stderr.interface) catch |err| {
        std.debug.print("repo-check: no result: {t}\n", .{err});
        return 2;
    };
    switch (arguments.format) {
        .text => try writeText(&report, &stdout.interface),
        .json => try writeJson(&report, &stdout.interface),
    }
    try stdout.interface.flush();
    return if (report.findings.len == 0) 0 else 1;
}

fn writeText(report: *const repo_check.repo.Report, out: *Io.Writer) !void {
    for (report.findings) |finding| try finding.write(out);
    try out.print("repo-check: {d} files, {d} findings\n", .{ report.files, report.findings.len });
}

fn writeJson(report: *const repo_check.repo.Report, out: *Io.Writer) !void {
    try std.json.Stringify.value(.{
        .summary = .{ .passed = report.findings.len == 0, .files = report.files, .findings = report.findings.len },
        .findings = report.findings,
    }, .{}, out);
    try out.writeByte('\n');
}

const testing = std.testing;

test "options are parsed, and anything else is an error" {
    const plain = try Arguments.parse(&.{});
    try testing.expectEqualDeep(Arguments{}, plain);

    const full = try Arguments.parse(&.{
        "--no-oss",        "--allow-docs", "--allow-dashes", "--max-readme-bytes", "7",    "app",
        "--value-blind",   "--denylist",   "terms",          "--format",           "json", "--skip-zig",
        "--check-zig-fmt", "--zig",        "zig2",           "--max-agents-bytes", "8",    "--staged",
    });
    try testing.expectEqualDeep(Arguments{
        .dir = "app",
        .format = .json,
        .denylist = "terms",
        .zig = "zig2",
        .has_fmt = true,
        .is_staged = true,
        .options = .{ .has_oss = false, .allow_docs = true, .allow_dashes = true, .skip_zig = true, .max_readme_bytes = 7, .max_agents_bytes = 8, .is_value_blind = true },
    }, full);

    for ([_][]const []const u8{ &.{"--denylist"}, &.{ "--denylist", "" }, &.{"--value-blind"}, &.{ "--format", "xml" }, &.{ "--max-readme-bytes", "-1" }, &.{"--strict"}, &.{ "a", "b" }, &.{""} }) |args| {
        try testing.expectError(error.Usage, Arguments.parse(args));
    }
}
