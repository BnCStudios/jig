//! Command line front end for `repo_check`.
//!
//! Exit codes: 0 when the repo passes, 1 when it does not, 2 when the arguments
//! or the input could not be used. Only 0 is a pass.

const std = @import("std");
const fixit = @import("../fixit.zig");
const repo_check = @import("root.zig");
const rules = repo_check.check;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const usage =
    \\usage: repo-check [options] [DIR]
    \\
    \\Checks the files that git tracks in the repo around DIR (default: .): line ends,
    \\hooks, files that every public repo needs, sizes, links, dashes, spaces at the end
    \\of a line, workaround comments, and earned comments. It works for any language.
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
    \\  --allow-trailing-whitespace  allow spaces and tabs at the end of a line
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
    \\  --fix                repair the working tree first, and then check it: en and em dashes
    \\                       become -, CRLF becomes LF, and spaces and tabs at the end of a line
    \\                       go, also in strings. Left as they are: CRLF in .bat, .cmd and .ps1,
    \\                       spaces in .md, .csv, .tsv, .patch, .diff and lines of Zig strings,
    \\                       binary files, and all that an --allow option allows
    \\  --fix-dry-run        only show these repairs, as places and as a diff
    \\
    \\  --format text|json   output format (default: text)
    \\  --diagnostics-format=json  print one JSON object on each line for each finding instead:
    \\                       file, line, col, rule, message, and fixit when it has a repair,
    \\                       which replaces the bytes from start up to end of the file. line and
    \\                       col are null when they are not known. The summary goes to stderr
    \\  --help               show this message
    \\
;

const Format = enum { text, json };

const Arguments = struct {
    dir: ?[]const u8 = null,
    format: Format = .text,
    denylist: ?[]const u8 = null,
    zig: []const u8 = "zig",
    /// One object for each finding, and nothing else on stdout.
    has_ndjson: bool = false,
    fix: enum { none, dry_run, apply } = .none,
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
            .{ "--allow-trailing-whitespace", &self.options.allow_trailing_whitespace, true },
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
            } else if (std.mem.eql(u8, arg, "--fix") or std.mem.eql(u8, arg, "--fix-dry-run")) {
                if (self.fix != .none) return error.Usage;
                self.fix = if (std.mem.eql(u8, arg, "--fix")) .apply else .dry_run;
            } else if (std.mem.eql(u8, arg, "--diagnostics-format")) {
                self.has_ndjson = try isJson(try value(args, &index));
            } else if (std.mem.cutPrefix(u8, arg, "--diagnostics-format=")) |format| {
                self.has_ndjson = try isJson(format);
            } else if (std.mem.eql(u8, arg, "--format")) {
                self.format = std.meta.stringToEnum(Format, try value(args, &index)) orelse return error.Usage;
            } else {
                if (self.dir != null or arg.len == 0 or arg[0] == '-') return error.Usage;
                self.dir = arg;
            }
        }
        if (self.has_ndjson and self.format == .json) return error.Usage;
        // INVARIANT: Repairs are for files on disk, and what is staged can differ from them.
        if (self.fix != .none and self.is_staged) return error.Usage;
        self.options.lists_fixits = self.has_ndjson or self.fix == .dry_run;
        // Somebody who asks for this expects a denylist to be read.
        if (self.options.is_value_blind and self.denylist == null and !self.is_help) return error.Usage;
        return self;
    }

    fn isJson(format: []const u8) error{Usage}!bool {
        return (std.meta.stringToEnum(Format, format) orelse return error.Usage) == .json;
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
    const settings: repo_check.repo.Settings = .{
        .dir = arguments.dir orelse ".",
        .is_staged = arguments.is_staged,
        .rules = options,
        .fmt_zig = if (arguments.has_fmt) arguments.zig else null,
        .environ = &environ,
    };
    const fixes: ?repo_check.repo.Fixes = if (arguments.fix == .none) null else repo_check.repo.fix(init.gpa, init.io, arena, &settings, arguments.fix == .dry_run, &stderr.interface) catch |err| {
        std.debug.print("repo-check: no result: {t}\n", .{err});
        return 2;
    };
    const report = repo_check.repo.checkRepo(init.gpa, init.io, arena, &settings, &stderr.interface) catch |err| {
        std.debug.print("repo-check: no result: {t}\n", .{err});
        return 2;
    };
    if (arguments.has_ndjson) {
        for (report.findings) |finding| try writeDiagnostic(&finding, &stdout.interface);
        try writeSummary(&report, if (fixes) |*done| done else null, arguments.fix == .dry_run, &stderr.interface);
    } else switch (arguments.format) {
        .text => try writeText(&report, if (fixes) |*done| done else null, arguments.fix == .dry_run, &stdout.interface),
        .json => {
            try writeJson(arena, &report, &stdout.interface);
            if (fixes) |*done| try writeFixes(done, arguments.fix == .dry_run, &stderr.interface);
        },
    }
    try stdout.interface.flush();
    return if (report.findings.len == 0) 0 else 1;
}

fn writeText(report: *const repo_check.repo.Report, fixes: ?*const repo_check.repo.Fixes, is_dry_run: bool, out: *Io.Writer) !void {
    for (report.findings) |finding| try finding.write(out);
    if (fixes) |done| if (done.diff) |diff| {
        try out.writeAll(diff);
        if (done.is_cut) try out.writeAll("repo-check: the diff goes on\n");
    };
    try writeSummary(report, fixes, is_dry_run, out);
}

fn writeSummary(report: *const repo_check.repo.Report, fixes: ?*const repo_check.repo.Fixes, is_dry_run: bool, out: *Io.Writer) !void {
    if (fixes) |done| try writeFixes(done, is_dry_run, out);
    try out.print("repo-check: {d} files, {d} findings\n", .{ report.files, report.findings.len });
}

fn writeFixes(fixes: *const repo_check.repo.Fixes, is_dry_run: bool, out: *Io.Writer) !void {
    try out.print("repo-check: {s} {d} places in {d} files\n", .{ if (is_dry_run) "would fix" else "fixed", fixes.places, fixes.files });
}

fn writeDiagnostic(finding: *const rules.Finding, out: *Io.Writer) !void {
    try (fixit.Diagnostic{
        .file = finding.path,
        .line = finding.line,
        .col = finding.col,
        .rule = @tagName(finding.rule),
        .message = finding.message,
        .fixit = finding.fixit,
    }).write(out);
}

fn writeJson(arena: Allocator, report: *const repo_check.repo.Report, out: *Io.Writer) !void {
    const Listed = struct { rule: rules.Rule, path: []const u8, line: ?usize, message: []const u8 };
    const listed = try arena.alloc(Listed, report.findings.len);
    for (listed, report.findings) |*to, from| to.* = .{ .rule = from.rule, .path = from.path, .line = from.line, .message = from.message };
    try std.json.Stringify.value(.{
        .summary = .{ .passed = report.findings.len == 0, .files = report.files, .findings = report.findings.len },
        .findings = listed,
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

test "options for repairs and diagnostics" {
    for ([_][]const []const u8{ &.{"--diagnostics-format=json"}, &.{ "--diagnostics-format", "json" } }) |args| {
        const parsed = try Arguments.parse(args);
        try testing.expect(parsed.has_ndjson and parsed.options.lists_fixits);
    }
    const plain = try Arguments.parse(&.{ "--diagnostics-format=text", "--fix" });
    try testing.expect(!plain.has_ndjson and !plain.options.lists_fixits);
    try testing.expectEqual(.apply, plain.fix);
    const preview = try Arguments.parse(&.{ "--fix-dry-run", "--allow-trailing-whitespace" });
    try testing.expectEqual(.dry_run, preview.fix);
    try testing.expect(preview.options.lists_fixits and preview.options.allow_trailing_whitespace);
    for ([_][]const []const u8{ &.{ "--fix", "--fix-dry-run" }, &.{ "--fix", "--staged" }, &.{ "--staged", "--fix-dry-run" }, &.{"--diagnostics-format"}, &.{"--diagnostics-format=xml"}, &.{ "--diagnostics-format=json", "--format", "json" } }) |args| {
        try testing.expectError(error.Usage, Arguments.parse(args));
    }
}
