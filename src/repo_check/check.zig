//! The rules, without access to files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const fixit = @import("../fixit.zig");
const kernel = @import("kernel.zig");
const steps_ns = @import("steps.zig");

pub const DEFAULT_MAX_README_BYTES: usize = 15360;
pub const DEFAULT_MAX_AGENTS_BYTES: usize = 6144;
pub const SNIFF_BYTES = fixit.SNIFF_BYTES;
pub const isBinary = fixit.isBinary;

const attributes_line = "* text=auto eol=lf";
const required_files = [_][]const u8{ "LICENSE", "SECURITY.md", ".gitattributes" } ++ required_hooks;
const required_hooks = [_][]const u8{ ".githooks/pre-commit", ".githooks/pre-push" };
const forbidden_dirs = [_][]const u8{ "docs/", ".ouroboros/" };

pub const Mode = enum { regular, executable, link, submodule };

pub const File = struct {
    /// Path from the root of the repo, with `/`.
    path: []const u8,
    mode: Mode = .regular,
};

pub const EarnedComments = enum { off, added, all };

pub const LineRange = struct {
    start: usize,
    end: usize,
};

pub const Options = struct {
    has_oss: bool = true,
    allow_docs: bool = false,
    allow_dashes: bool = false,
    allow_trailing_whitespace: bool = false,
    /// Report every place that has a repair, and not one for each line or file.
    lists_fixits: bool = false,
    /// Files with the attribute `binary`, whose dashes and line ends are only bytes.
    binary_paths: ?*const std.StringHashMapUnmanaged(void) = null,
    skip_zig: bool = false,
    max_readme_bytes: usize = DEFAULT_MAX_README_BYTES,
    max_agents_bytes: usize = DEFAULT_MAX_AGENTS_BYTES,
    /// Terms that no text file may contain, in any case.
    denied: []const []const u8 = &.{},
    /// Keep `denied` out of every finding.
    is_value_blind: bool = false,
    /// GitHub `owner/repo` slug of `origin` for checking stale owner URLs.
    origin_slug: ?[]const u8 = null,
    /// Enforce the earned-comments rule (`.all`, `.added`, or `.off`).
    earned_comments: EarnedComments = .all,
    /// Added line ranges per repo-relative path, used when `earned_comments == .added`.
    added_lines: ?*const std.StringHashMapUnmanaged([]const LineRange) = null,

    /// What may be repaired in any file.
    pub fn fixits(self: *const Options) fixit.Options {
        return .{ .has_dashes = !self.allow_dashes, .has_trailing_whitespace = !self.allow_trailing_whitespace };
    }
};

pub const Rule = enum {
    crlf,
    hook_mode,
    oss_baseline,
    forbidden_path,
    readme_size,
    readme_link,
    agents_size,
    dash,
    trailing_whitespace,
    workaround,
    unearned_comment,
    zig_version,
    zig_fmt,
    denylist,
    stale_release_tag,
    stale_repo_owner,
    kernel_reference,
    build_step,
};

pub const Finding = struct {
    rule: Rule,
    path: []const u8,
    /// Null when it is about the whole file.
    line: ?usize = null,
    /// In bytes from 1, when it is known.
    col: ?usize = null,
    message: []const u8,
    fixit: ?fixit.Edit = null,

    pub fn write(self: *const Finding, out: *Writer) Writer.Error!void {
        try out.writeAll(self.path);
        if (self.line) |line| try out.print(":{d}", .{line});
        try out.print(": {s}\n", .{self.message});
    }
};

/// The terms of a denylist: one on each line, without empty lines and `#` comments.
pub fn parseTerms(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    var terms: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, source, "\xEF\xBB\xBF") orelse source, '\n');
    while (lines.next()) |line| {
        const term = std.mem.trim(u8, line, " \t\r");
        if (term.len > 0 and term[0] != '#') try terms.append(arena, term);
    }
    return terms.items;
}

/// Collects findings. Everything lives in `arena`.
pub const Checker = struct {
    arena: Allocator,
    options: Options,
    files: []const File,
    /// Every file, and every directory that leads to one, which has no mode.
    paths: std.StringHashMapUnmanaged(?Mode) = .empty,
    findings: std.ArrayList(Finding) = .empty,
    manifest_version: ?[]const u8 = null,
    readme_refs: std.ArrayList(TagRef) = .empty,
    claims: std.ArrayList(kernel.Claim) = .empty,
    commands: std.ArrayList(steps_ns.Command) = .empty,
    steps: steps_ns.Steps,
    /// Files to read again, for each reason in the order in which they turned up.
    build_scripts: Queue = .{},
    claimed_files: Queue = .{},
    /// What could not be decided, and is no finding.
    notes: std.ArrayList([]const u8) = .empty,

    const TagRef = struct {
        line: usize,
        version: []const u8,
    };

    const Queue = struct {
        paths: std.StringArrayHashMapUnmanaged(void) = .empty,
        next: usize = 0,

        fn take(queue: *Queue) ?[]const u8 {
            if (queue.next == queue.paths.count()) return null;
            defer queue.next += 1;
            return queue.paths.keys()[queue.next];
        }
    };

    /// A tracked file that other files say something about.
    pub const Lookup = struct {
        path: []const u8,
        reason: enum { build_script, claims },
    };

    pub fn init(arena: Allocator, files: []const File, options: Options) Allocator.Error!Checker {
        var self: Checker = .{ .arena = arena, .options = options, .files = files, .steps = .{ .arena = arena } };
        for (files) |file| {
            var path = file.path;
            var mode: ?Mode = file.mode;
            while (true) {
                const entry = try self.paths.getOrPut(arena, path);
                if (entry.found_existing) break;
                entry.value_ptr.* = mode;
                mode = null;
                path = std.fs.path.dirnamePosix(path) orelse break;
            }
        }
        return self;
    }

    /// Whether the rules about Zig apply.
    pub fn hasZig(self: *const Checker) bool {
        return !self.options.skip_zig and self.paths.contains("build.zig");
    }

    /// Whether `path` is a tracked file with contents of its own.
    fn isFile(self: *const Checker, path: []const u8) bool {
        const mode = self.paths.get(path) orelse return false;
        return mode == .regular or mode == .executable;
    }

    pub fn add(self: *Checker, rule: Rule, path: []const u8, line: ?usize, comptime format: []const u8, args: anytype) Allocator.Error!void {
        const message = try self.arena.print(format, args);
        try self.findings.append(self.arena, .{
            .rule = rule,
            .path = try self.hide(path),
            .line = line,
            // The text of this rule is fixed, and names nothing.
            .message = if (rule == .denylist) message else try self.hide(message),
        });
    }

    /// `text` with every denied term replaced, when they are to be hidden.
    pub fn hide(self: *const Checker, text: []const u8) Allocator.Error![]const u8 {
        if (!self.options.is_value_blind) return text;
        // Terms can overlap, so all are found before any is replaced.
        const hidden = try self.arena.alloc(bool, text.len);
        @memset(hidden, false);
        for (self.options.denied) |term| {
            var start: usize = 0;
            while (std.ascii.findIgnoreCasePos(text, start, term)) |at| : (start = at + 1) @memset(hidden[at..][0..term.len], true);
        }
        var shown: std.ArrayList(u8) = .empty;
        for (text, hidden, 0..) |c, is_hidden, i| {
            if (!is_hidden) {
                try shown.append(self.arena, c);
            } else if (i == 0 or !hidden[i - 1]) try shown.appendSlice(self.arena, "***");
        }
        return shown.items;
    }

    /// The rules that need only names and modes.
    pub fn checkPaths(self: *Checker) Allocator.Error!void {
        if (self.options.has_oss) for (required_files) |path| {
            const is_tracked = for (self.files) |file| {
                if (std.mem.eql(u8, file.path, path)) break true;
            } else false;
            if (!is_tracked) try self.add(.oss_baseline, path, null, "required file is missing or not tracked", .{});
        };
        if (self.options.has_oss) for (required_hooks) |path| for (self.files) |file| {
            if (!std.mem.eql(u8, file.path, path)) continue;
            switch (file.mode) {
                .regular, .executable => {},
                // What it leads to is not checked, and can be outside the repo.
                .link => try self.add(.hook_mode, path, null, "a symlink; a required hook has to be a regular file", .{}),
                .submodule => try self.add(.hook_mode, path, null, "a submodule; a required hook has to be a regular file", .{}),
            }
        };
        if (!self.options.allow_docs) for (forbidden_dirs) |dir| {
            for (self.files) |file| {
                if (!std.mem.startsWith(u8, file.path, dir)) continue;
                try self.add(.forbidden_path, file.path, null, "nothing below {s} may be tracked", .{dir});
                break;
            }
        };
        for (self.files) |file| {
            if (file.mode == .regular and std.mem.startsWith(u8, file.path, ".githooks/"))
                try self.add(.hook_mode, file.path, null, "not executable; run git update-index --chmod=+x", .{});
        }
    }

    /// The rules about the contents of one tracked file.
    pub fn checkFile(self: *Checker, path: []const u8, bytes: []const u8) Allocator.Error!void {
        const is_readme = std.mem.eql(u8, path, "README.md");
        if (is_readme) try self.checkSize(.readme_size, path, bytes.len, self.options.max_readme_bytes);
        if (std.mem.eql(u8, path, "AGENTS.md")) try self.checkSize(.agents_size, path, bytes.len, self.options.max_agents_bytes);
        if (isBinary(bytes)) return;
        try self.checkFixable(path, bytes);
        try self.checkWorkarounds(path, bytes);
        try self.checkDenied(path, bytes);
        if (is_readme) {
            try self.checkLinks(path, bytes);
            try self.collectReadmeTags(bytes);
        }
        if (self.hasZig() and (is_readme or std.mem.eql(u8, path, "AGENTS.md"))) {
            try steps_ns.collectCommands(self.arena, path, bytes, &self.commands);
            if (self.commands.items.len > 0) try self.queueScript("build.zig");
        }
        if (self.options.origin_slug) |slug| try self.checkStaleOwner(path, bytes, slug);
        if (self.options.has_oss and std.mem.eql(u8, path, ".gitattributes")) try self.checkAttributes(path, bytes);
        if (self.hasZig() and std.mem.eql(u8, path, "build.zig.zon")) try self.checkZigVersion(path, bytes);
    }

    /// After every tracked file has been inspected, the next one to pass to `inspect`.
    pub fn nextLookup(self: *Checker) ?Lookup {
        if (self.build_scripts.take()) |path| return .{ .path = path, .reason = .build_script };
        if (self.claimed_files.take()) |path| return .{ .path = path, .reason = .claims };
        return null;
    }

    pub fn inspect(self: *Checker, gpa: Allocator, lookup: *const Lookup, bytes: []const u8) Allocator.Error!void {
        switch (lookup.reason) {
            .build_script => {
                var imports: std.ArrayList([]const u8) = .empty;
                try self.steps.addScript(lookup.path, bytes, &imports);
                for (imports.items) |path| try self.queueScript(path);
            },
            .claims => try self.checkClaims(gpa, lookup.path, bytes),
        }
    }

    fn queueScript(self: *Checker, path: []const u8) Allocator.Error!void {
        if (self.isFile(path)) {
            try self.build_scripts.paths.put(self.arena, path, {});
        } else self.steps.is_open = true;
    }

    fn addClaims(self: *Checker, path: []const u8, line: usize, claims: []const kernel.Claim) Allocator.Error!void {
        for (claims) |found| {
            var claim = found;
            claim.path = path;
            claim.line += line;
            claim.target_path = try self.arena.dupe(u8, found.target_path);
            claim.name = try self.arena.dupe(u8, found.name);
            if (!self.isFile(claim.target_path)) {
                try self.add(.kernel_reference, path, claim.line, "{t} of a kernel is in a file that is not tracked: {s}", .{ claim.kind, claim.target_path });
                continue;
            }
            try self.claims.append(self.arena, claim);
            try self.claimed_files.paths.put(self.arena, claim.target_path, {});
        }
    }

    fn checkClaims(self: *Checker, gpa: Allocator, path: []const u8, bytes: []const u8) Allocator.Error!void {
        const source: kernel.Source = if (self.hasZig() and std.mem.endsWith(u8, path, ".zig"))
            try .initZig(gpa, self.arena, path, bytes)
        else
            .{ .text = try codeOf(self.arena, path, bytes) };
        for (self.claims.items) |*claim| {
            if (!std.mem.eql(u8, claim.target_path, path)) continue;
            switch (source.find(claim)) {
                .found => {},
                .missing => try self.add(.kernel_reference, claim.path, claim.line, "{s} has no {t} '{s}'", .{ path, claim.kind, claim.name }),
                .unparsable => try self.add(.kernel_reference, claim.path, claim.line, "{s} cannot be parsed, so its {t} '{s}' is not proved", .{ path, claim.kind, claim.name }),
            }
        }
    }

    fn checkSteps(self: *Checker) Allocator.Error!void {
        if (self.commands.items.len > 0) try self.steps.resolve();
        for (self.commands.items) |*command| switch (self.steps.find(command.step)) {
            .found => {},
            .missing => {
                const near = self.steps.nearest(command.step);
                if (near.count > 0) {
                    try self.add(.build_step, command.path, command.line, "build.zig has no step '{s}'; did you mean '{s}'?", .{ command.step, near.slice()[0] });
                } else try self.add(.build_step, command.path, command.line, "build.zig has no step '{s}'", .{command.step});
            },
            .unknown => try self.notes.append(self.arena, try self.hide(try self.arena.print(
                "{s}:{d}: not checked: step '{s}' may come from a package or be named at run time",
                .{ command.path, command.line, command.step },
            ))),
        };
    }

    /// Runs cross-file rules after every tracked file and lookup has been inspected.
    pub fn finish(self: *Checker) Allocator.Error!void {
        try self.checkSteps();
        const version = self.manifest_version orelse return;
        for (self.readme_refs.items) |ref| {
            if (!std.mem.eql(u8, ref.version, version)) {
                try self.add(.stale_release_tag, "README.md", ref.line, "install tag v{s} does not match build.zig.zon version {s}", .{ ref.version, version });
            }
        }
    }

    fn collectReadmeTags(self: *Checker, text: []const u8) Allocator.Error!void {
        const slug = self.options.origin_slug orelse return;
        _, const repo_name = std.mem.cutScalar(u8, slug, '/') orelse return;
        const marker = "archive/refs/tags/v";
        var lines: Lines = .init(text);
        while (lines.next()) |line| {
            var pos: usize = 0;
            while (std.mem.findPos(u8, line, pos, marker)) |at| {
                const start = at + marker.len;
                const tar_end = std.mem.find(u8, line[start..], ".tar.gz");
                const zip_end = std.mem.find(u8, line[start..], ".zip");
                const end = if (tar_end != null and zip_end != null)
                    @min(tar_end.?, zip_end.?)
                else
                    tar_end orelse zip_end orelse {
                        pos = start;
                        continue;
                    };
                // Only check archive URLs whose preceding path segment matches this repo.
                const before = line[0..at];
                const has_slash = std.mem.endsWith(u8, before, "/");
                const trimmed = if (has_slash) before[0 .. before.len - 1] else before;
                if (!has_slash or trimmed.len < repo_name.len) {
                    pos = start + end;
                    continue;
                }
                const seg_start = trimmed.len - repo_name.len;
                const seg = trimmed[seg_start..];
                const boundary_ok = seg_start == 0 or trimmed[seg_start - 1] == '/';
                if (!boundary_ok or !std.ascii.eqlIgnoreCase(seg, repo_name)) {
                    pos = start + end;
                    continue;
                }
                const ver = line[start .. start + end];
                if (ver.len > 0) {
                    if (std.SemanticVersion.parse(ver)) |_| {
                        try self.readme_refs.append(self.arena, .{ .line = lines.number, .version = try self.arena.dupe(u8, ver) });
                    } else |_| {}
                }
                pos = start + end;
            }
        }
    }

    fn checkStaleOwner(self: *Checker, path: []const u8, text: []const u8, slug: []const u8) Allocator.Error!void {
        const expected_owner, const repo_name = std.mem.cutScalar(u8, slug, '/') orelse return;
        const marker = "github.com/";
        var lines: Lines = .init(text);
        while (lines.next()) |line| {
            var pos: usize = 0;
            while (std.ascii.findIgnoreCasePos(line, pos, marker)) |at| {
                const after_host = at + marker.len;
                pos = after_host;
                // Require a hostname boundary so lookalikes like `notgithub.com/` do not match.
                if (at > 0) {
                    const prev = line[at - 1];
                    if (std.ascii.isAlphanumeric(prev) or prev == '-' or prev == '.' or prev == '_') continue;
                }
                const slash = std.mem.findScalarPos(u8, line, after_host, '/') orelse continue;
                const owner = line[after_host..slash];
                if (owner.len == 0 or std.mem.findAny(u8, owner, " \t\"'<>()[]{}") != null) continue;
                const repo_start = slash + 1;
                if (line.len < repo_start + repo_name.len) continue;
                const candidate = line[repo_start .. repo_start + repo_name.len];
                if (!std.ascii.eqlIgnoreCase(candidate, repo_name)) continue;
                if (repo_start + repo_name.len < line.len) {
                    const next = line[repo_start + repo_name.len];
                    if (std.ascii.isAlphanumeric(next) or next == '-' or next == '_' or next == '.') {
                        // Allow explicit `.git` suffix after repo name.
                        const rest = line[repo_start + repo_name.len ..];
                        if (!std.ascii.startsWithIgnoreCase(rest, ".git") or
                            (rest.len > 4 and (std.ascii.isAlphanumeric(rest[4]) or rest[4] == '-' or rest[4] == '_')))
                        {
                            continue;
                        }
                    }
                }
                if (!std.ascii.eqlIgnoreCase(owner, expected_owner)) {
                    try self.add(.stale_repo_owner, path, lines.number, "stale GitHub owner '{s}/{s}'; origin is '{s}'", .{ owner, candidate, slug });
                }
            }
        }
    }

    fn checkSize(self: *Checker, rule: Rule, path: []const u8, size: usize, max: usize) Allocator.Error!void {
        if (size > max) try self.add(rule, path, null, "{d} bytes, but at most {d} are allowed", .{ size, max });
    }

    /// Problems with one safe repair. A person wants to hear of a line once, and of line
    /// ends once in a file, but a tool wants every place.
    fn checkFixable(self: *Checker, path: []const u8, text: []const u8) Allocator.Error!void {
        if (self.options.binary_paths) |binary| if (binary.contains(path)) return;
        const can_repair = fixit.isRepairable(text);
        const lists_all = self.options.lists_fixits;
        var last_lines: std.EnumArray(Rule, usize) = .initFill(0);
        var scanner: fixit.Scanner = .init(text, self.options.fixits().forPath(path));
        while (scanner.next()) |found| {
            const rule: Rule = switch (found.kind) {
                .en_dash, .em_dash => .dash,
                .crlf => .crlf,
                .trailing_whitespace => .trailing_whitespace,
            };
            const last_line = last_lines.getPtr(rule);
            if (!lists_all and last_line.* > 0 and (rule == .crlf or last_line.* == found.line)) continue;
            last_line.* = found.line;
            try self.add(rule, path, found.line, "{s}", .{switch (found.kind) {
                .en_dash => "en dash (U+2013); write - instead",
                .em_dash => "em dash (U+2014); write - instead",
                .crlf => if (lists_all) "line ends with CRLF; write LF" else "line ends with CRLF, and maybe others do",
                .trailing_whitespace => "spaces or tabs at the end of the line",
            }});
            const finding = &self.findings.items[self.findings.items.len - 1];
            finding.col = found.col;
            if (can_repair) finding.fixit = found.edit;
        }
    }

    fn checkWorkarounds(self: *Checker, path: []const u8, text: []const u8) Allocator.Error!void {
        const syntax = Syntax.of(path) orelse return;
        const is_zig = std.mem.endsWith(u8, path, ".zig");
        const enforce_earned = isCodePath(path) and self.options.earned_comments != .off;
        const added_ranges: ?[]const LineRange = if (self.options.earned_comments == .added)
            if (self.options.added_lines) |map| map.get(path) else null
        else
            null;
        var state: Syntax.State = .code;
        var in_earned_line_run = false;
        var in_earned_block = false;
        var in_file_header = true;
        var module_doc_lines: usize = 0;
        var lines: Lines = .init(text);
        while (lines.next()) |line| {
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (is_zig and std.mem.startsWith(u8, trimmed, "\\\\")) {
                in_file_header = false;
                in_earned_line_run = false;
                continue;
            }
            if (is_zig and std.mem.startsWith(u8, trimmed, "//!")) {
                if (Syntax.startsWithPhrase(trimmed[3..]))
                    try self.add(.workaround, path, lines.number, "comment announces a workaround; fix the cause", .{});
                if (in_file_header) {
                    module_doc_lines += 1;
                    if (enforce_earned and module_doc_lines > 12 and lineInRanges(lines.number, added_ranges, self.options.earned_comments)) {
                        try self.add(.unearned_comment, path, lines.number, "file-top //! header exceeds 12 lines", .{});
                    }
                }
                in_earned_line_run = false;
                continue;
            }
            if (trimmed.len > 0) in_file_header = false;
            if (state == .code) if (kernel.parse(syntax.line, line, lines.rest)) |parsed| switch (parsed) {
                .claims => |*claims| {
                    try self.addClaims(path, lines.number, claims);
                    for (1..kernel.LINE_COUNT) |_| _ = lines.next();
                    in_earned_line_run = false;
                    continue;
                },
                .incomplete => |line_count| if (enforce_earned and !in_earned_line_run) {
                    const is_in_scope = for (0..line_count) |offset| {
                        if (lineInRanges(lines.number + offset, added_ranges, self.options.earned_comments)) break true;
                    } else false;
                    if (is_in_scope) try self.add(.unearned_comment, path, lines.number, "incomplete header of a kernel; it takes 'Kernel: <description>', 'Reference: <path#symbol>' and 'Test: <path#test name>' on three lines", .{});
                    continue;
                },
            };
            const was_in_block = state == .block;
            const flags = syntax.scanComment(line, &state, lines.number, &in_earned_block, &in_earned_line_run, null);
            if (!was_in_block and !flags.saw_line_comment) in_earned_line_run = false;
            if (flags.workaround) {
                try self.add(.workaround, path, lines.number, "comment announces a workaround; fix the cause", .{});
            } else if (enforce_earned and flags.unearned_comment and lineInRanges(lines.number, added_ranges, self.options.earned_comments)) {
                try self.add(.unearned_comment, path, lines.number, "comment is not machine-consumed or tagged (SAFETY:/INVARIANT:/WIRE:/ABI:/SECURITY:); remove narration or tag the invariant", .{});
            }
        }
    }

    fn checkDenied(self: *Checker, path: []const u8, text: []const u8) Allocator.Error!void {
        const Match = struct {
            line: usize,
            term: []const u8,

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return a.line < b.line;
            }
        };
        var matches: std.ArrayList(Match) = .empty;
        for (self.options.denied) |term| {
            var start: usize = 0;
            var line: usize = 1;
            while (std.ascii.findIgnoreCasePos(text, start, term)) |at| {
                line += std.mem.countScalar(u8, text[start..at], '\n');
                try matches.append(self.arena, .{ .line = line, .term = term });
                start = (std.mem.findScalarPos(u8, text, at, '\n') orelse break) + 1;
                line += 1;
            }
        }
        std.mem.sort(Match, matches.items, {}, Match.lessThan);
        var last: usize = 0;
        for (matches.items) |match| {
            if (!self.options.is_value_blind) {
                try self.add(.denylist, path, match.line, "blocked term matched: {s}", .{match.term});
            } else if (match.line != last) try self.add(.denylist, path, match.line, "blocked term matched (value hidden)", .{});
            last = match.line;
        }
    }

    fn checkAttributes(self: *Checker, path: []const u8, text: []const u8) Allocator.Error!void {
        var lines: Lines = .init(text);
        next: while (lines.next()) |line| {
            var have = std.mem.tokenizeAny(u8, line, " \t\r");
            var want = std.mem.tokenizeScalar(u8, attributes_line, ' ');
            while (want.next()) |word| if (!std.mem.eql(u8, word, have.next() orelse continue :next)) continue :next;
            if (have.next() == null) return;
        }
        try self.add(.oss_baseline, path, null, "has no line '{s}'", .{attributes_line});
    }

    fn checkZigVersion(self: *Checker, path: []const u8, text: []const u8) Allocator.Error!void {
        const Manifest = struct {
            version: ?[]const u8 = null,
            minimum_zig_version: ?[]const u8 = null,
        };
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const manifest = std.zon.parse.fromSlice(Manifest, .{
            .gpa = self.arena,
            .arena = self.arena,
            .source = try self.arena.dupeSentinel(u8, text, 0),
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.ParseZon => return self.add(.zig_version, path, null, "cannot be parsed", .{}),
        };
        if (manifest.version) |pkg_ver| {
            if (std.SemanticVersion.parse(pkg_ver)) |_| {
                self.manifest_version = try self.arena.dupe(u8, pkg_ver);
            } else |_| {}
        }
        const version = manifest.minimum_zig_version orelse return self.add(.zig_version, path, null, "has no minimum_zig_version", .{});
        _ = std.SemanticVersion.parse(version) catch
            try self.add(.zig_version, path, null, "minimum_zig_version '{s}' is not a version", .{version});
    }

    fn checkLinks(self: *Checker, path: []const u8, text: []const u8) Allocator.Error!void {
        var lines: Lines = .init(text);
        var fence: ?[]const u8 = null;
        // Indented text is code after an empty line, except within a list.
        var is_after_gap = true;
        var is_in_list = false;
        var is_definition_open = false;
        // The last line ended with `](`.
        var is_link_open = false;
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (fence == null) {
                const is_indented = std.mem.startsWith(u8, raw, "    ") or std.mem.startsWith(u8, raw, "\t");
                if (line.len == 0) {
                    is_after_gap = true;
                    is_definition_open = false;
                    is_link_open = false;
                    continue;
                }
                if (is_indented and is_after_gap and !is_in_list) continue;
                if (isListItem(line)) {
                    is_in_list = true;
                } else if (is_after_gap and raw[0] != ' ' and raw[0] != '\t') is_in_list = false;
                is_after_gap = false;
            }
            const run = fenceOf(line);
            if (fence) |open| {
                if (run.len >= open.len and run[0] == open[0] and run.len == line.len) fence = null;
                continue;
            }
            if (run.len > 0) {
                fence = run;
                is_link_open = false;
                continue;
            }
            if (is_definition_open) {
                is_definition_open = false;
                if (destination(line)) |target| try self.checkLink(path, lines.number, target);
                continue;
            }
            if (!is_link_open) if (definitionTarget(line)) |target| {
                is_definition_open = target.len == 0;
                try self.checkLink(path, lines.number, target);
                continue;
            };
            const next_line = unquoted(lines.rest.peek() orelse "");
            var i: usize = 0;
            if (is_link_open) {
                is_link_open = false;
                i = line.len - unquoted(line).len;
                if (!isListItem(line)) if (linkTarget(line[i..], next_line)) |link| {
                    try self.checkLink(path, lines.number, link.target);
                    i += link.len;
                };
            }
            while (i < line.len) switch (line[i]) {
                '\\' => i += 2,
                '`' => i = endOfCode(line, i),
                ']' => {
                    i += 1;
                    if (i < line.len and line[i] == '(') {
                        is_link_open = i + 1 == line.len;
                        const link = linkTarget(line[i + 1 ..], next_line) orelse continue;
                        try self.checkLink(path, lines.number, link.target);
                        i += 1 + link.len;
                    }
                },
                else => i += 1,
            };
        }
    }

    fn checkLink(self: *Checker, path: []const u8, line: usize, target: []const u8) Allocator.Error!void {
        const end = std.mem.findAny(u8, target, "#?") orelse target.len;
        const plain = target[0..end];
        if (plain.len == 0 or std.mem.startsWith(u8, plain, "//")) return;
        // `https:`, `mailto:` and the like.
        if (std.mem.findAny(u8, plain, ":/")) |at| if (plain[at] == ':') return;
        const decoded = std.Uri.percentDecodeInPlace(try self.arena.dupe(u8, plain));
        // The README is at the root, so both kinds of path start there.
        var parts: std.ArrayList([]const u8) = .empty;
        var names = std.mem.tokenizeScalar(u8, decoded, '/');
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (!std.mem.eql(u8, name, "..")) {
                try parts.append(self.arena, name);
            } else if (parts.pop() == null) return self.add(.readme_link, path, line, "link leaves the repo: {s}", .{target});
        }
        if (parts.items.len == 0 or self.paths.contains(try std.mem.join(self.arena, "/", parts.items))) return;
        try self.add(.readme_link, path, line, "link to a path that is not tracked: {s}", .{target});
    }
};

pub const Lines = struct {
    rest: std.mem.SplitIterator(u8, .scalar),
    /// Of the line that `next` returned last, from 1.
    number: usize = 0,

    pub fn init(text: []const u8) Lines {
        return .{ .rest = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn next(self: *Lines) ?[]const u8 {
        const line = self.rest.next() orelse return null;
        self.number += 1;
        return line;
    }
};

/// The run of at least three backticks or tildes that `line` starts with, or "".
pub fn fenceOf(line: []const u8) []const u8 {
    if (line.len == 0 or (line[0] != '`' and line[0] != '~')) return "";
    const end = std.mem.findNone(u8, line, line[0..1]) orelse line.len;
    // Backticks later in the line make it code within a paragraph.
    if (end < 3 or (line[0] == '`' and std.mem.findScalar(u8, line[end..], '`') != null)) return "";
    return line[0..end];
}

/// Where the code that starts at `start` ends, or its backticks when nothing ends it.
pub fn endOfCode(line: []const u8, start: usize) usize {
    const open = std.mem.findNonePos(u8, line, start, "`") orelse return line.len;
    var at = open;
    while (std.mem.findScalarPos(u8, line, at, '`')) |close| {
        at = std.mem.findNonePos(u8, line, close, "`") orelse line.len;
        if (at - close == open - start) return at;
    }
    return open;
}

fn isListItem(line: []const u8) bool {
    const digits = std.mem.findNone(u8, line, "0123456789") orelse return false;
    const markers: []const u8 = if (digits == 0) "-*+" else ".)";
    if (std.mem.findScalar(u8, markers, line[digits]) == null) return false;
    return digits + 1 == line.len or line[digits + 1] == ' ' or line[digits + 1] == '\t';
}

const Link = struct {
    target: []const u8,
    /// Of the target and the title after it.
    len: usize,
};

/// `line` without the space and the marks of a quote around it.
fn unquoted(line: []const u8) []const u8 {
    return std.mem.trimStart(u8, std.mem.trim(u8, line, " \t\r"), "> \t");
}

/// The target at the start of `text`, which follows `](` and goes to the end of its
/// line. Null when it does not end, there or with a `)` or title in `next_line`.
fn linkTarget(text: []const u8, next_line: []const u8) ?Link {
    const start = std.mem.findNone(u8, text, " \t") orelse return null;
    if (text[start] == '<') {
        const end = std.mem.findScalarPos(u8, text, start, '>') orelse return null;
        return .{ .target = text[start + 1 .. end], .len = endOfTitle(text, end + 1) };
    }
    var depth: usize = 0;
    for (text[start..], start..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => if (depth == 0) return .{ .target = text[start..i], .len = i } else {
            depth -= 1;
        },
        ' ', '\t' => return .{ .target = text[start..i], .len = endOfTitle(text, i) },
        else => {},
    };
    if (depth > 0 or next_line.len == 0 or std.mem.findScalar(u8, ")\"'(", next_line[0]) == null) return null;
    return .{ .target = text[start..], .len = text.len };
}

/// Where the title at `start` ends, or `start` when there is none.
fn endOfTitle(text: []const u8, start: usize) usize {
    const open = std.mem.findNonePos(u8, text, start, " \t") orelse return start;
    const close: u8 = switch (text[open]) {
        '"', '\'' => text[open],
        '(' => ')',
        else => return start,
    };
    var i = open + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') i += 1 else if (text[i] == close) return i + 1;
    }
    return start;
}

/// The target of a line like `[name]: target`. Footnotes have none.
fn definitionTarget(line: []const u8) ?[]const u8 {
    if (line.len < 2 or line[0] != '[' or line[1] == '^') return null;
    const end = std.mem.findScalar(u8, line, ']') orelse return null;
    return destination(std.mem.cutPrefix(u8, line[end + 1 ..], ":") orelse return null);
}

/// The first word of `text`, or what is between `<` and `>`.
fn destination(text: []const u8) ?[]const u8 {
    const rest = std.mem.trimStart(u8, text, " \t");
    if (rest.len > 0 and rest[0] == '<') return rest[1 .. std.mem.findScalar(u8, rest, '>') orelse return null];
    return rest[0 .. std.mem.findAny(u8, rest, " \t") orelse rest.len];
}

/// `text` with spaces in place of its comments.
fn codeOf(arena: Allocator, path: []const u8, text: []const u8) Allocator.Error![]const u8 {
    const syntax = Syntax.of(path) orelse return text;
    const code = try arena.dupe(u8, text);
    var state: Syntax.State = .code;
    var in_earned_block = false;
    var in_earned_line_run = false;
    var start: usize = 0;
    var lines: Lines = .init(text);
    while (lines.next()) |line| : (start += line.len + 1) {
        _ = syntax.scanComment(line, &state, lines.number, &in_earned_block, &in_earned_line_run, code[start..][0..line.len]);
    }
    return code;
}

/// How the comments of a language look.
const Syntax = struct {
    /// Starts a comment that ends with the line.
    line: []const []const u8 = &.{},
    block: ?struct { open: []const u8, close: []const u8 } = null,
    /// Quotes of strings that go over several lines.
    long_quotes: []const []const u8 = &.{},
    hash_start: HashStart = .word,

    /// Where a `#` outside of a string starts a comment.
    const HashStart = enum {
        /// Only after a space.
        word,
        /// Also after what ends a command. In `a#b`, `$#` and `${a#b}` it is text.
        command,
        /// Anywhere but in `#{`, since texts over several lines are not followed.
        interpolated,
        anywhere,
    };

    /// What a line starts in.
    const State = union(enum) { code, block, string: []const u8 };

    const slash: Syntax = .{ .line = &.{"//"}, .block = .{ .open = "/*", .close = "*/" } };
    const hash: Syntax = .{ .line = &.{"#"} };
    const shell: Syntax = .{ .line = &.{"#"}, .hash_start = .command };
    const ruby: Syntax = .{ .line = &.{"#"}, .hash_start = .interpolated };
    const python: Syntax = .{ .line = &.{"#"}, .hash_start = .anywhere, .long_quotes = &.{ "\"\"\"", "'''" } };
    const dash: Syntax = .{ .line = &.{"--"} };
    const semicolon: Syntax = .{ .line = &.{ ";", "#" } };
    const markup: Syntax = .{ .block = .{ .open = "<!--", .close = "-->" } };
    const style: Syntax = .{ .block = .{ .open = "/*", .close = "*/" } };
    /// For languages that are not listed.
    const unknown: Syntax = .{ .line = &.{ "//", "#" }, .block = .{ .open = "/*", .close = "*/" } };

    const Known = struct { syntax: ?Syntax, extensions: []const []const u8 };
    const known = [_]Known{
        .{ .syntax = null, .extensions = &.{ ".txt", ".json", ".csv", ".tsv", ".lock", ".patch", ".diff" } },
        .{ .syntax = markup, .extensions = &.{ ".md", ".markdown", ".html", ".htm", ".xml", ".svg" } },
        .{ .syntax = style, .extensions = &.{".css"} },
        .{ .syntax = dash, .extensions = &.{ ".lua", ".luau", ".sql", ".hs", ".elm", ".adb", ".ads" } },
        .{ .syntax = semicolon, .extensions = &.{ ".ini", ".lisp", ".clj", ".el", ".scm" } },
        .{ .syntax = python, .extensions = &.{ ".py", ".pyi", ".toml" } },
        .{ .syntax = hash, .extensions = &.{ ".yml", ".yaml", ".mk" } },
        .{ .syntax = shell, .extensions = &.{ ".sh", ".bash", ".zsh", ".pl", ".ps1" } },
        .{ .syntax = ruby, .extensions = &.{ ".rb", ".cmake", ".ex", ".exs", ".r", ".jl" } },
        .{ .syntax = slash, .extensions = &.{
            ".zig",  ".zon",  ".c",  ".h",  ".cc",    ".cpp", ".hpp", ".cs",    ".java", ".js",   ".jsx",   ".mjs", ".cjs", ".ts",
            ".tsx",  ".dart", ".go", ".rs", ".swift", ".kt",  ".kts", ".scala", ".scss", ".less", ".proto", ".m",   ".mm",  ".glsl",
            ".wgsl", ".hlsl",
        } },
    };

    /// Null when files like `path` have no comments.
    fn of(path: []const u8) ?Syntax {
        const extension = std.fs.path.extension(path);
        // `Makefile`, `Dockerfile`, `.gitignore` and hooks.
        if (extension.len == 0) return shell;
        for (known) |entry| for (entry.extensions) |candidate| {
            if (std.ascii.eqlIgnoreCase(extension, candidate)) return entry.syntax;
        };
        return unknown;
    }

    const Flags = struct {
        workaround: bool = false,
        unearned_comment: bool = false,
        saw_line_comment: bool = false,

        fn merge(a: Flags, b: Flags) Flags {
            return .{
                .workaround = a.workaround or b.workaround,
                .unearned_comment = a.unearned_comment or b.unearned_comment,
                .saw_line_comment = a.saw_line_comment or b.saw_line_comment,
            };
        }
    };

    /// Checks comments in `line` for workaround phrases and un-earned comments, and
    /// blanks them in `code`, a copy of the line, when there is one.
    fn scanComment(self: *const Syntax, line: []const u8, state: *State, line_num: usize, in_earned_block: *bool, in_earned_line_run: *bool, code: ?[]u8) Flags {
        var i: usize = 0;
        var flags: Flags = .{};
        const only_comment_prefix = std.mem.trimStart(u8, line, " \t");
        const open_until: ?[]const u8 = switch (state.*) {
            .code => null,
            .block => self.block.?.close,
            .string => |quote| quote,
        };
        if (open_until) |close| {
            const end = std.mem.find(u8, line, close);
            if (state.* == .block) {
                const body = line[0 .. end orelse line.len];
                if (code) |copy| @memset(copy[0..if (end) |at| at + close.len else line.len], ' ');
                flags = flags.merge(.{
                    .workaround = startsWithPhrase(body),
                    .unearned_comment = !in_earned_block.* and !isEarnedTag(body) and !isDirective(body),
                });
            }
            if (end == null) return flags;
            i = end.? + close.len;
            state.* = .code;
            in_earned_block.* = false;
        }
        next: while (i < line.len) {
            const rest = line[i..];
            if (self.block) |block| if (std.mem.startsWith(u8, rest, block.open)) {
                const is_doc_block = std.mem.startsWith(u8, rest, "/**") and !std.mem.startsWith(u8, rest, "/***");
                const body = rest[block.open.len..];
                const end = std.mem.find(u8, body, block.close);
                const slice = body[0 .. end orelse body.len];
                const earned_block = is_doc_block or isEarnedTag(slice);
                const earned = earned_block or isDirective(slice);
                if (end == null) {
                    state.* = .block;
                    in_earned_block.* = earned_block;
                }
                if (code) |copy| @memset(copy[i..][0..if (end) |at| block.open.len + at + block.close.len else rest.len], ' ');
                flags = flags.merge(.{
                    .workaround = startsWithPhrase(slice),
                    .unearned_comment = !earned,
                });
                i += block.open.len + (end orelse return flags) + block.close.len;
                continue;
            };
            for (self.long_quotes) |quote| if (std.mem.startsWith(u8, rest, quote)) {
                const end = std.mem.find(u8, rest[quote.len..], quote);
                if (end == null) state.* = .{ .string = quote };
                i += quote.len + (end orelse return flags) + quote.len;
                continue :next;
            };
            for (self.line) |marker| {
                if (std.mem.startsWith(u8, rest, marker) and self.isMarkerAllowed(rest, if (i == 0) ' ' else line[i - 1])) {
                    const body = rest[marker.len..];
                    const is_full_line = std.mem.startsWith(u8, only_comment_prefix, marker);
                    const is_shebang = line_num == 1 and marker[0] == '#' and std.mem.startsWith(u8, rest, "#!");
                    const is_zig_doc = std.mem.eql(u8, marker, "//") and std.mem.startsWith(u8, rest, "///") and !std.mem.startsWith(u8, rest, "////");
                    const is_tag = isEarnedTag(body);
                    const is_dir = isDirective(body);
                    const allowed = is_shebang or is_zig_doc or is_tag or is_dir or (is_full_line and in_earned_line_run.*);
                    if (is_full_line) {
                        flags.saw_line_comment = true;
                        in_earned_line_run.* = is_tag or (in_earned_line_run.* and !is_zig_doc and !is_dir);
                    } else {
                        in_earned_line_run.* = false;
                    }
                    if (code) |copy| @memset(copy[i..], ' ');
                    return flags.merge(.{
                        .workaround = startsWithPhrase(body),
                        .unearned_comment = !allowed,
                    });
                }
            }
            i += switch (line[i]) {
                '"', '\'', '`' => stringLength(rest),
                else => 1,
            };
        }
        return flags;
    }

    /// `#` is often something else within a word, and `//` within a URL.
    fn isMarkerAllowed(self: *const Syntax, rest: []const u8, before: u8) bool {
        return switch (rest[0]) {
            '#' => std.ascii.isWhitespace(before) or switch (self.hash_start) {
                .word => false,
                .command => std.mem.findScalar(u8, ";&|()", before) != null,
                .interpolated => !std.mem.startsWith(u8, rest, "#{"),
                .anywhere => true,
            },
            '/' => before != ':',
            else => true,
        };
    }

    /// Of the string at the start of `text`, or 1 when its quote is a mere sign,
    /// like the ones of Rust lifetimes.
    fn stringLength(text: []const u8) usize {
        var i: usize = 1;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
            } else if (text[i] == text[0]) return i + 1;
        }
        return 1;
    }

    fn startsWithPhrase(comment: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, comment, "/!*#-; \t"), " \t\r");
        const first = words.next() orelse return false;
        for ([_][]const u8{ "hack", "workaround" }) |word| if (isWord(first, word)) return true;
        const second = words.next() orelse return false;
        if (std.ascii.eqlIgnoreCase(first, "release")) return isWord(second, "later");
        if (!std.ascii.eqlIgnoreCase(first, "temporary")) return false;
        for ([_][]const u8{ "fix", "hack", "workaround" }) |word| if (isWord(second, word)) return true;
        return false;
    }

    /// Whether `text` is `word`, up to punctuation.
    fn isWord(text: []const u8, word: []const u8) bool {
        if (!std.ascii.startsWithIgnoreCase(text, word)) return false;
        return text.len == word.len or !(std.ascii.isAlphanumeric(text[word.len]) or text[word.len] == '_');
    }
};

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,

    fn init() Fixture {
        return .{ .arena = .init(testing.allocator) };
    }

    /// The findings for one file in a repo that has `files` as well.
    fn check(self: *Fixture, files: []const File, path: []const u8, text: []const u8, options: Options) ![]const Finding {
        const arena = self.arena.allocator();
        var checker: Checker = try .init(arena, try std.mem.concat(arena, File, &.{ files, &.{.{ .path = path }} }), options);
        try checker.checkFile(path, text);
        return checker.findings.items;
    }

    fn expect(self: *Fixture, rule: Rule, wanted: []const usize, path: []const u8, text: []const u8, options: Options) !void {
        const findings = try self.check(&.{ .{ .path = "src/a b.c" }, .{ .path = "build.zig" } }, path, text, options);
        errdefer for (findings) |finding| std.debug.print("{t} {s}:{?d}: {s}\n", .{ finding.rule, finding.path, finding.line, finding.message });
        try testing.expectEqual(wanted.len, findings.len);
        for (wanted, findings) |line, finding| {
            try testing.expectEqual(rule, finding.rule);
            try testing.expectEqual(line, finding.line orelse 0);
        }
    }
};

test "paths and modes are held to the baseline" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    const files = [_]File{
        .{ .path = ".gitattributes" },             .{ .path = ".githooks/pre-commit", .mode = .executable },
        .{ .path = ".githooks/pre-push" },         .{ .path = "LICENSE" },
        .{ .path = ".ouroboros/state" },           .{ .path = "docs/a.md" },
        .{ .path = "docs/b.md" },                  .{ .path = "web/docs/c.md" },
        .{ .path = ".githooks/x", .mode = .link },
    };
    var checker: Checker = try .init(fixture.arena.allocator(), &files, .{});
    try checker.checkPaths();
    const wanted = [_]struct { Rule, []const u8 }{
        .{ .oss_baseline, "SECURITY.md" },        .{ .forbidden_path, "docs/a.md" },
        .{ .forbidden_path, ".ouroboros/state" }, .{ .hook_mode, ".githooks/pre-push" },
    };
    try testing.expectEqual(wanted.len, checker.findings.items.len);
    for (wanted, checker.findings.items) |want, have| {
        try testing.expectEqual(want[0], have.rule);
        try testing.expectEqualStrings(want[1], have.path);
    }

    var linked: Checker = try .init(fixture.arena.allocator(), &.{
        .{ .path = ".gitattributes" },                      .{ .path = "LICENSE" },                                .{ .path = "SECURITY.md" },
        .{ .path = ".githooks/pre-commit", .mode = .link }, .{ .path = ".githooks/pre-push", .mode = .submodule },
    }, .{});
    try linked.checkPaths();
    try testing.expectEqual(2, linked.findings.items.len);
    for ([_][]const u8{ "a symlink;", "a submodule;" }, linked.findings.items) |want, have| {
        try testing.expectEqual(.hook_mode, have.rule);
        try testing.expectStringStartsWith(have.message, want);
    }

    // A directory of that name is no license.
    var nested: Checker = try .init(fixture.arena.allocator(), &.{.{ .path = "LICENSE/a" }}, .{});
    try nested.checkPaths();
    try testing.expectEqualStrings("LICENSE", nested.findings.items[0].path);

    var lenient: Checker = try .init(fixture.arena.allocator(), files[4..8], .{ .has_oss = false, .allow_docs = true });
    try lenient.checkPaths();
    try testing.expectEqual(0, lenient.findings.items.len);
}

test "line ends and dashes" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    try fixture.expect(.crlf, &.{2}, "a.py", "a\nb\r\nc\r\n", .{});
    try fixture.expect(.crlf, &.{}, "a.CMD", "a\r\n", .{});
    try fixture.expect(.crlf, &.{}, "a.png", "\x00\r\n\xE2\x80\x94", .{});
    try fixture.expect(.dash, &.{ 1, 3 }, "a.txt", "a \xE2\x80\x93 b\n-\n\xE2\x80\x94", .{});
    try fixture.expect(.dash, &.{}, "a.txt", "\xE2\x80\x94", .{ .allow_dashes = true });
}

test "spaces at the end of a line, and every place with a repair" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    try fixture.expect(.trailing_whitespace, &.{ 1, 3 }, "a.txt", "a \nb\n\t\n", .{});
    try fixture.expect(.trailing_whitespace, &.{}, "a.md", "a  \n", .{});
    try fixture.expect(.trailing_whitespace, &.{}, "a.txt", "a \n", .{ .allow_trailing_whitespace = true });
    const text = "\u{2014}\u{2014}\n\u{2014}";
    try fixture.expect(.dash, &.{ 1, 2 }, "a.txt", text, .{});
    try fixture.expect(.dash, &.{ 1, 1, 2 }, "a.txt", text, .{ .lists_fixits = true });
    try fixture.expect(.crlf, &.{ 1, 2 }, "a.txt", "a\r\nb\r\n", .{ .lists_fixits = true });
    const findings = try fixture.check(&.{}, "a.txt", text, .{ .lists_fixits = true });
    try testing.expectEqual(4, findings[1].col);
    try testing.expectEqualDeep(fixit.Edit{ .start = 3, .end = 6, .replacement = "-" }, findings[1].fixit.?);
}

test "sizes and attributes" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    try fixture.expect(.readme_size, &.{}, "README.md", "1234", .{ .max_readme_bytes = 4 });
    try fixture.expect(.readme_size, &.{0}, "README.md", "12345", .{ .max_readme_bytes = 4 });
    try fixture.expect(.agents_size, &.{0}, "AGENTS.md", "12345", .{ .max_agents_bytes = 4 });
    try fixture.expect(.oss_baseline, &.{}, ".gitattributes", "*.png binary\n*  text=auto eol=lf\n", .{});
    try fixture.expect(.oss_baseline, &.{0}, ".gitattributes", "* text=auto\n# * text=auto eol=lf\n", .{});
    try fixture.expect(.oss_baseline, &.{}, ".gitattributes", "", .{ .has_oss = false });
}

test "comments that announce a workaround" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    const Case = struct { []const u8, []const u8, []const usize };
    for ([_]Case{
        .{ "a.c", "x(); // HACK: y\n/* workaround */ z();\n/*\n * Temporary fix for y\n */\n", &.{ 1, 2, 4 } },
        .{ "a.c", "\"// hack\"; '//'; u = https://hack.example;\n// hackathon\n// a temporary file\n*hack = 1;\n", &.{} },
        .{ "a.rs", "fn f(x: &'a str) {} /// release  later\n", &.{1} },
        .{ "a.py", "x = 1 # temporary workaround\ny = \"# hack\"\nz = 7 // hack\n", &.{1} },
        .{ "a.c", "/*\n * hack */\nworkaround();\n/* hack */ /*\n*/ hack();\n", &.{ 2, 4 } },
        .{ "a.py", "a = \"\"\"b\n# hack\n\"\"\" # hack\n'''c''' # hack\n", &.{ 3, 4 } },
        .{ "a.sh", "echo $#hack 'it' # hack-ish\n", &.{1} },
        .{ "Makefile", "# release later\n", &.{1} },
        .{ "a.lua", "x() -- hack\n", &.{1} },
        .{ "a.md", "# Workaround\n<!-- hack -->\n", &.{2} },
        .{ "a.zig", "    \\\\ // hack\n", &.{} },
        .{ "a.json", "// hack\n", &.{} },
        .{ "a.unheard", "# hack\n// hack\n", &.{ 1, 2 } },
    }) |case| try fixture.expect(.workaround, case[2], case[0], case[1], .{ .earned_comments = .off });
}

test "relative links of the README have to lead somewhere" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    try fixture.expect(.readme_link, &.{}, "README.md",
        \\[a](src/a%20b.c) ![b](<src/a b.c> "title") [c](./src/#part) [d](#here) [e](/README.md?raw=1)
        \\[f](https://x.example/y) [g](mailto:a@b.example) [h](//x.example) `[i](gone)` \[j\](gone)
        \\```sh
        \\[k](gone)
        \\```
        \\[l]: src
        \\[^1]: gone
        \\[m](src "see [n](gone)") [o](<src> '[p](gone)')
        \\
        \\    [q](gone)
        \\
        \\    [r](gone)
        \\[s]:
        \\  src
    , .{});
    try fixture.expect(.readme_link, &.{ 1, 1, 2, 3, 4, 6, 8, 9 }, "README.md",
        \\[a](gone.md) [`b`](src/A%20b.c "t")
        \\[c](../../issues)
        \\[d]: gone
        \\- [e](gone_(1).md)
        \\
        \\    [f](gone) in the list
        \\[g]:
        \\  gone
        \\    [h](src "t") [i](gone)
    , .{});
    // A target can be on the line after `](`, and what ends it on yet another one.
    try fixture.expect(.readme_link, &.{ 2, 4, 7, 10, 12, 15 }, "README.md", "[a](\n" ++
        "gone.md) and [b](\n" ++
        "  src/a%20b.c \"t\") [c](\n" ++
        "<gone too>\n" ++
        ")\n" ++
        "- [d](\n" ++
        "    gone\n" ++
        "  )\n" ++
        "> [e](\n" ++
        "> gone)\n" ++
        "\n" ++
        "[f](gone\n" ++
        "'title') [g](src\n" ++
        ") [h](\n" ++
        "gone)\n", .{});
    // An empty line, a list or a fence ends the paragraph, so these are no links.
    try fixture.expect(.readme_link, &.{}, "README.md", "[a](\n\ngone)\n[b](\n- gone)\n[c](\n```\ngone)\n```\n`[d](`\ngone) [e](gone\nmore\n", .{});
    // Only the README at the root is read.
    try fixture.expect(.readme_link, &.{}, "src/README.md", "[a](gone.md)", .{});
}

test "the manifest names a version of Zig" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    try fixture.expect(.zig_version, &.{}, "build.zig.zon", ".{ .name = .a, .minimum_zig_version = \"0.17.1\", .paths = .{\"\"} }", .{});
    for ([_][]const u8{ ".{ .name = .a }", ".{ .minimum_zig_version = \"new\" }", ".{" }) |text| {
        try fixture.expect(.zig_version, &.{0}, "build.zig.zon", text, .{});
        try fixture.expect(.zig_version, &.{}, "build.zig.zon", text, .{ .skip_zig = true });
    }
}

test "denied terms are found in any case, and hidden wherever they are" {
    var fixture: Fixture = .init();
    defer fixture.arena.deinit();
    const terms = try parseTerms(fixture.arena.allocator(), "\xEF\xBB\xBF# a comment\r\n\r\n  Zebra \r\nbraid\n");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Zebra", "braid" }), terms);

    const text = "one\nzebra ZEBRA braid\n\nxzebrax";
    try fixture.expect(.denylist, &.{ 2, 2, 4 }, "a.txt", text, .{ .denied = terms });
    const findings = try fixture.check(&.{}, "my-zebraid/a.txt", text, .{ .denied = terms, .is_value_blind = true });
    try testing.expectEqual(2, findings.len);
    for (findings) |finding| {
        // The terms overlap here, and no part of either is left.
        try testing.expectEqualStrings("my-***/a.txt", finding.path);
        try testing.expectEqualStrings("blocked term matched (value hidden)", finding.message);
    }
    // Other rules quote parts of files as well.
    const link = try fixture.check(&.{}, "README.md", "[a](Zebra.md)", .{ .denied = terms, .is_value_blind = true });
    try testing.expectEqual(2, link.len);
    try testing.expectStringEndsWith(link[1].message, "not tracked: ***.md");
}

test "stale release tags in README are reported against build.zig.zon" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]File{ .{ .path = "build.zig" }, .{ .path = "build.zig.zon" }, .{ .path = "README.md" } };

    var bad: Checker = try .init(arena, &files, .{ .has_oss = false, .origin_slug = "org/app" });
    try bad.checkFile("README.md", "fetch https://github.com/org/app/archive/refs/tags/v0.1.0.tar.gz\n");
    try bad.checkFile("build.zig.zon", ".{ .name = .app, .version = \"0.2.0\", .minimum_zig_version = \"0.17.1\" }\n");
    try bad.finish();
    try testing.expectEqual(1, bad.findings.items.len);
    try testing.expectEqual(.stale_release_tag, bad.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 1), bad.findings.items[0].line);

    var good: Checker = try .init(arena, &files, .{ .has_oss = false, .origin_slug = "org/app" });
    try good.checkFile("build.zig.zon", ".{ .name = .app, .version = \"0.2.0\", .minimum_zig_version = \"0.17.1\" }\n");
    try good.checkFile("README.md", "fetch https://github.com/org/app/archive/refs/tags/v0.2.0.tar.gz\n");
    try good.finish();
    try testing.expectEqual(0, good.findings.items.len);

    var no_origin: Checker = try .init(arena, &files, .{ .has_oss = false });
    try no_origin.checkFile("build.zig.zon", ".{ .name = .app, .version = \"0.2.0\", .minimum_zig_version = \"0.17.1\" }\n");
    try no_origin.checkFile("README.md", "fetch https://github.com/org/dep/archive/refs/tags/v9.9.9.tar.gz\n");
    try no_origin.finish();
    try testing.expectEqual(0, no_origin.findings.items.len);

    var scoped: Checker = try .init(arena, &files, .{ .has_oss = false, .origin_slug = "NewOrg/app" });
    try scoped.checkFile("build.zig.zon", ".{ .name = .app, .version = \"0.2.0\", .minimum_zig_version = \"0.17.1\" }\n");
    try scoped.checkFile("README.md",
        \\fetch https://github.com/NewOrg/dep/archive/refs/tags/v9.9.9.tar.gz
        \\fetch https://github.com/NewOrg/app/archive/refs/tags/v0.1.0.zip https://github.com/NewOrg/app/archive/refs/tags/v0.1.1.tar.gz
        \\
    );
    try scoped.finish();
    try testing.expectEqual(2, scoped.findings.items.len);
    try testing.expectEqual(.stale_release_tag, scoped.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 2), scoped.findings.items[0].line);
    try testing.expectEqual(.stale_release_tag, scoped.findings.items[1].rule);
    try testing.expectEqual(@as(?usize, 2), scoped.findings.items[1].line);
}

/// The findings for a repo of `sources`, each a path and its contents, after all passes.
fn checkSources(arena: Allocator, sources: []const [2][]const u8, options: Options) !Checker {
    const files = try arena.alloc(File, sources.len);
    for (files, sources) |*file, source| file.* = .{ .path = source[0] };
    var checker: Checker = try .init(arena, files, options);
    for (sources) |source| try checker.checkFile(source[0], source[1]);
    while (checker.nextLookup()) |lookup| {
        const bytes = for (sources) |source| {
            if (std.mem.eql(u8, source[0], lookup.path)) break source[1];
        } else unreachable;
        try checker.inspect(testing.allocator, &lookup, bytes);
    }
    try checker.finish();
    return checker;
}

/// The line, or 0 for a whole file, and a part of the message.
const Expected = struct { Rule, usize, []const u8 };

fn expectFindings(wanted: []const Expected, sources: []const [2][]const u8, options: Options) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const checker = try checkSources(arena_state.allocator(), sources, options);
    const findings = checker.findings.items;
    errdefer for (findings) |finding| std.debug.print("{t} {s}:{?d}: {s}\n", .{ finding.rule, finding.path, finding.line, finding.message });
    try testing.expectEqual(wanted.len, findings.len);
    for (wanted, findings) |want, finding| {
        try testing.expectEqual(want[0], finding.rule);
        try testing.expectEqual(want[1], finding.line orelse 0);
        try testing.expect(std.mem.find(u8, finding.message, want[2]) != null);
    }
}

const no_oss: Options = .{ .has_oss = false };

test "the header of a kernel is earned while both of its names lead somewhere" {
    const reference = "pub const Plain = struct {\n    pub fn sum() void {}\n};\nfn used() void { gone(); }\n// SAFETY: absent\n";
    const tests = "const used = 1;\ntest \"agrees with #1\" {}\n";
    const script: [2][]const u8 = .{ "build.zig", "" };
    const Case = struct { []const u8, []const u8, usize, []const u8 };
    for ([_]Case{
        .{ "src/plain.zig#Plain.sum", "src/tests.zig#agrees with #1", 0, "" },
        .{ "src/plain.zig#sum", "src/tests.zig#agrees with #1", 3, "src/plain.zig has no symbol 'sum'" },
        .{ "src/plain.zig#gone", "src/tests.zig#agrees with #1", 3, "has no symbol 'gone'" },
        .{ "src/plain.zig#absent", "src/tests.zig#agrees with #1", 3, "has no symbol 'absent'" },
        .{ "src/none.zig#sum", "src/tests.zig#agrees with #1", 3, "not tracked: src/none.zig" },
        .{ "src#sum", "src/tests.zig#agrees with #1", 3, "not tracked: src" },
        .{ "src/plain.zig#Plain.sum", "src/tests.zig#agrees", 4, "src/tests.zig has no test 'agrees'" },
        .{ "src/plain.zig#Plain.sum", "src/tests.zig#used", 4, "has no test 'used'" },
        .{ "src/plain.zig#Plain.sum", "src/none.zig#agrees with #1", 4, "test of a kernel is in a file that is not tracked: src/none.zig" },
        .{ "src/plain.zig#Plain.sum", "src/broken.zig#agrees", 4, "src/broken.zig cannot be parsed" },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        var buffer: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "const a = 1;\n// Kernel: sums fast\n// Reference: {s}\n// Test: {s}\nfn b() void {{}}\n", .{ case[0], case[1] });
        const sources = [_][2][]const u8{ .{ "src/fast.zig", text }, .{ "src/plain.zig", reference }, .{ "src/tests.zig", tests }, .{ "src/broken.zig", "const = 1;" }, script };
        const wanted = [_]Expected{.{ .kernel_reference, case[2], case[3] }};
        try expectFindings(wanted[0..@intFromBool(case[2] > 0)], &sources, no_oss);
    }
}

test "a header of a kernel works in any language, and its own lines prove nothing" {
    const header = "# Kernel: sums fast\n# Reference: plain.py#Plain.total\n# Test: test_sum.py#test_agrees\n";
    const fast: [2][]const u8 = .{ "fast.py", header };
    const plain: [2][]const u8 = .{ "plain.py", "class Plain:\n    def total(self): pass\n" };
    try expectFindings(&.{}, &.{ fast, plain, .{ "test_sum.py", "def test_agrees(): pass\n" } }, no_oss);
    try expectFindings(&.{.{ .kernel_reference, 3, "test_sum.py has no test 'test_agrees'" }}, &.{ fast, plain, .{ "test_sum.py", "x = 1 # noqa: test_agrees\n" } }, no_oss);
    try expectFindings(&.{.{ .kernel_reference, 2, "a.c has no symbol 'plain'" }}, &.{.{ "a.c", "// Kernel: x\n// Reference: a.c#plain\n// Test: a.c#fast\nvoid fast(void);\n" }}, no_oss);
}

test "a hash without a space before it starts a comment where the language says so" {
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ "a.py", "x = 1# absent also_absent", false },
        .{ "a.py", "x = 1#{absent", false },
        .{ "a.py", "x = '#' + f(\"#\", absent)", true },
        .{ "a.py", "x = \"\"\"a\nb#c\"\"\" + absent", true },
        .{ "a.toml", "x = 1# absent", false },
        .{ "a.rb", "x = 1# absent", false },
        .{ "a.rb", "x = <<~T\n  a#{absent}\nT", true },
        .{ "a.sh", "x=1;# absent", false },
        .{ "a.sh", "(f)# absent", false },
        .{ "a.sh", "f $# ${x#y} a#b absent", true },
        .{ "hook", "x=1;# absent", false },
        .{ "a.yml", "a: b#c absent", true },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const code = try codeOf(arena_state.allocator(), case[0], case[1]);
        try testing.expectEqual(case[2], std.mem.find(u8, code, "absent") != null);
    }
    const header = "# Kernel: x\n# Reference: plain.py#absent\n# Test: plain.py#also_absent\n";
    try expectFindings(&.{
        .{ .kernel_reference, 2, "plain.py has no symbol 'absent'" },
        .{ .kernel_reference, 3, "plain.py has no test 'also_absent'" },
    }, &.{ .{ "fast.py", header }, .{ "plain.py", "x = 1# absent also_absent\n" } }, .{ .has_oss = false, .earned_comments = .off });
}

test "a header of a kernel is read wherever the comments of a language are known" {
    const options: Options = .{ .has_oss = false, .earned_comments = .off };
    const plain: [2][]const u8 = .{ "plain.c", "/** API */ int sum(void);\n/* two\n   lines */ int total(void); /* a */ int /* b */ last(void); // sum_old\n" };
    for ([_][2][]const u8{
        .{ "Fast.java", "//" }, .{ "fast.hpp", "//" }, .{ "Fast.cs", "//" }, .{ "fast.rb", "#" }, .{ "fast.lua", "--" }, .{ "fast.ps1", "#" },
    }) |language| {
        errdefer std.debug.print("{s}\n", .{language[0]});
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{0s} Kernel: x\n{0s} Reference: plain.c#gone\n{0s} Test: plain.c#sum\n", .{language[1]});
        try expectFindings(&.{.{ .kernel_reference, 2, "plain.c has no symbol 'gone'" }}, &.{ .{ language[0], text }, plain }, options);
    }
    for ([_]struct { []const u8, bool }{
        .{ "sum", true }, .{ "total", true }, .{ "last", true }, .{ "API", false }, .{ "lines", false }, .{ "b", false }, .{ "sum_old", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "// Kernel: x\n// Reference: plain.c#{s}\n// Test: plain.c#sum\n", .{case[0]});
        const wanted = [_]Expected{.{ .kernel_reference, 2, "has no symbol" }};
        try expectFindings(wanted[0..@intFromBool(!case[1])], &.{ .{ "fast.c", text }, plain }, options);
    }
}

test "only the three lines of a kernel are earned, and only together" {
    const files = [_][2][]const u8{ .{ "build.zig", "" }, .{ "b.zig", "fn f() void {}\ntest \"t\" {}\n" } };
    const reference = "// Reference: b.zig#f\n";
    const proof = "// Test: b.zig#t\n";
    try expectFindings(&.{.{ .unearned_comment, 4, "not machine-consumed" }}, &(files ++ .{.{ "a.zig", "// Kernel: x\n" ++ reference ++ proof ++ "// and more\n" }}), no_oss);
    try expectFindings(&.{ .{ .unearned_comment, 1, "incomplete header" }, .{ .unearned_comment, 2, "not machine-consumed" } }, &(files ++ .{.{ "a.zig", "// Kernel: x\n" ++ reference }}), no_oss);
    try expectFindings(&.{ .{ .unearned_comment, 1, "not machine-consumed" }, .{ .unearned_comment, 2, "not machine-consumed" } }, &(files ++ .{.{ "a.zig", reference ++ proof }}), no_oss);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var added: std.StringHashMapUnmanaged([]const LineRange) = .empty;
    var options = no_oss;
    options.earned_comments = .added;
    options.added_lines = &added;
    const old = files ++ .{.{ "a.zig", "// Kernel: x\n" ++ reference ++ "// Test: b.zig#gone\n" }};
    // INVARIANT: a claim is checked even if its lines are old, since its test can go alone.
    try expectFindings(&.{.{ .kernel_reference, 3, "has no test 'gone'" }}, &old, options);
    for ([_]struct { usize, []const u8, []const usize }{
        .{ 1, "// Kernel: x\nconst a = 1;\n", &.{1} },
        .{ 2, "// Kernel: x\nconst a = 1;\n", &.{} },
        .{ 3, "// Kernel: x\n// Reference: b.zig#f\nconst a = 1;\n", &.{} },
        .{ 2, "// Kernel: x\n// Reference: b.zig#f\nconst a = 1;\n", &.{ 1, 2 } },
        .{ 3, "// Kernel: x\nconst a = 1;\n// Test: b.zig#t\n", &.{3} },
    }) |case| {
        errdefer std.debug.print("line {d} of: {s}\n", .{ case[0], case[1] });
        try added.put(arena_state.allocator(), "a.zig", &.{.{ .start = case[0], .end = case[0] }});
        var wanted: [2]Expected = undefined;
        for (wanted[0..case[2].len], case[2]) |*want, line| want.* = .{ .unearned_comment, line, if (line == 1) "incomplete header" else "not machine-consumed" };
        try expectFindings(wanted[0..case[2].len], &(files ++ .{.{ "a.zig", case[1] }}), options);
    }
}

test "documented steps have to be in the build script or what it imports" {
    const script: [2][]const u8 = .{ "build.zig", "const helper = @import(\"src/helper.zig\"); fn build(b: *std.Build) void { b.step(\"test\", \"\"); helper.add(b, .{}); }" };
    const helper: [2][]const u8 = .{ "src/helper.zig", "const O = struct { step_name: []const u8 = \"lint\" }; pub fn add(b: *std.Build, o: O) void { b.step(o.step_name, \"\"); }" };
    const readme: [2][]const u8 = .{ "README.md", "`zig build test`\n```sh\nzig build lint\nzig build nonexistent-step\n```\n" };
    const agents: [2][]const u8 = .{ "AGENTS.md", "- `zig build tset`, `zig build <step>`, `zig build install`\n" };
    try expectFindings(&.{
        .{ .build_step, 4, "build.zig has no step 'nonexistent-step'" },
        .{ .build_step, 1, "build.zig has no step 'tset'" },
    }, &.{ script, helper, readme, agents }, no_oss);
    try expectFindings(&.{}, &.{ readme, agents }, no_oss);
    try expectFindings(&.{}, &.{ script, helper, readme, agents }, .{ .has_oss = false, .skip_zig = true });
    try expectFindings(&.{}, &.{ script, helper, .{ "docs.md", readme[1] } }, no_oss);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const open = try checkSources(arena_state.allocator(), &.{ .{ "build.zig", "const dep = @import(\"dep\");" }, .{ "README.md", "`zig build lint`" } }, no_oss);
    try testing.expectEqual(0, open.findings.items.len);
    const note = "README.md:1: not checked: step 'lint' may come from a package or be named at run time";
    try testing.expectEqualStrings(note, open.notes.items[0]);
    const computed = try checkSources(arena_state.allocator(), &.{ .{ "build.zig", "fn build(b: *std.Build) void { b.step(b.fmt(\"li{s}\", .{x}), \"lint\"); }" }, .{ "README.md", "`zig build lint`" } }, no_oss);
    try testing.expectEqual(0, computed.findings.items.len);
    try testing.expectEqualStrings(note, computed.notes.items[0]);
}

fn isCodePath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    const exts = [_][]const u8{ ".zig", ".c", ".h", ".cc", ".cpp", ".rs", ".go", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".py", ".sh" };
    for (exts) |candidate| {
        if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
    }
    return false;
}

fn lineInRanges(line: usize, ranges: ?[]const LineRange, mode: EarnedComments) bool {
    if (mode == .all) return true;
    const list = ranges orelse return false;
    for (list) |r| {
        if (line >= r.start and line <= r.end) return true;
    }
    return false;
}

/// True when comment text starts with an earned contract/proof tag.
fn isEarnedTag(raw: []const u8) bool {
    const text = std.mem.trimStart(u8, raw, " \t*");
    const tags = [_][]const u8{ "SAFETY:", "INVARIANT:", "WIRE:", "ABI:", "SECURITY:" };
    for (tags) |tag| {
        if (std.ascii.startsWithIgnoreCase(text, tag)) return true;
    }
    return false;
}

/// True when comment text contains a single-line tool directive.
fn isDirective(raw: []const u8) bool {
    const text = std.mem.trimStart(u8, raw, " \t*");
    const directives = [_][]const u8{
        "zig fmt:",   "spdx-license-identifier:", "eslint-",         "prettier-ignore",
        "noqa",       "type: ignore",             "pyright:",        "mypy:",
        "fmt:",       "clang-format",             "nolint",          "@ts-",
        "v8 ignore",  "c8 ignore",                "istanbul ignore", "pragma",
        "shellcheck",
    };
    for (directives) |dir| {
        if (std.ascii.findIgnoreCasePos(text, 0, dir) != null) return true;
    }
    return false;
}

test "earned comments mode allows doc/directives/tags and rejects narration" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]File{.{ .path = "src/sample.zig" }};
    var checker: Checker = try .init(arena, &files, .{ .has_oss = false });
    try checker.checkFile("src/sample.zig",
        \\//! Module header line 1.
        \\/// Public doc comment.
        \\// zig fmt: off
        \\// SAFETY: aliasing proof
        \\// continues the proof on the next line.
        \\// INVARIANT: count <= cap
        \\// WIRE: little-endian u32
        \\// ABI: returns 0 on success
        \\// SECURITY: reject NUL bytes
        \\const s = "// not a comment";
        \\// Regression tests for CodeRabbit #6189675825:
        \\// increment counter
        \\// oldCall();
        \\
    );
    try testing.expectEqual(3, checker.findings.items.len);
    try testing.expectEqual(.unearned_comment, checker.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 11), checker.findings.items[0].line);
    try testing.expectEqual(@as(?usize, 12), checker.findings.items[1].line);
    try testing.expectEqual(@as(?usize, 13), checker.findings.items[2].line);

    var js_checker: Checker = try .init(arena, &.{.{ .path = "tests/sample.mjs" }}, .{ .has_oss = false, .earned_comments = .all });
    try js_checker.checkFile("tests/sample.mjs",
        \\/** JSDoc comment. */
        \\// eslint-disable-next-line no-unused-vars
        \\// Regression tests for reviewer[bot] #1234567890:
        \\
    );
    try testing.expectEqual(1, js_checker.findings.items.len);
    try testing.expectEqual(.unearned_comment, js_checker.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 3), js_checker.findings.items[0].line);
}

test "earned comments added mode only reports lines in added_lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map: std.StringHashMapUnmanaged([]const LineRange) = .empty;
    const ranges = [_]LineRange{.{ .start = 3, .end = 3 }};
    try map.put(arena, "src/sample.zig", &ranges);

    const files = [_]File{.{ .path = "src/sample.zig" }};
    var checker: Checker = try .init(arena, &files, .{
        .has_oss = false,
        .earned_comments = .added,
        .added_lines = &map,
    });
    try checker.checkFile("src/sample.zig",
        \\// legacy narration
        \\const x = 1;
        \\// newly added narration
        \\
    );
    try testing.expectEqual(1, checker.findings.items.len);
    try testing.expectEqual(.unearned_comment, checker.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 3), checker.findings.items[0].line);
}

test "module doc workaround check and file-top 12-line header cap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]File{.{ .path = "src/sample.zig" }};
    var checker: Checker = try .init(arena, &files, .{ .has_oss = false });
    try checker.checkFile("src/sample.zig",
        \\//! 1
        \\//! 2
        \\//! 3
        \\//! 4
        \\//! 5
        \\//! 6
        \\//! 7
        \\//! 8
        \\//! 9
        \\//! 10
        \\//! 11
        \\//! 12
        \\pub const S = struct {
        \\    //! container doc line is not part of file-top header
        \\    //! workaround: still caught
        \\};
        \\
    );
    try testing.expectEqual(1, checker.findings.items.len);
    try testing.expectEqual(.workaround, checker.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 15), checker.findings.items[0].line);
}

test "stale GitHub owner URLs are reported without matching sibling repos" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_]File{.{ .path = "README.md" }};

    var checker: Checker = try .init(arena, &files, .{ .has_oss = false, .origin_slug = "NewOrg/app" });
    try checker.checkFile("README.md",
        \\https://github.com/OldOrg/app/releases
        \\https://github.com/NewOrg/app/releases
        \\https://github.com/OldOrg/app-extra/releases
        \\https://notgithub.com/OldOrg/app/releases
        \\https://github.com/OldOrg/app.git
        \\
    );
    try testing.expectEqual(2, checker.findings.items.len);
    try testing.expectEqual(.stale_repo_owner, checker.findings.items[0].rule);
    try testing.expectEqual(@as(?usize, 1), checker.findings.items[0].line);
    try testing.expectEqual(@as(?usize, 5), checker.findings.items[1].line);
}
