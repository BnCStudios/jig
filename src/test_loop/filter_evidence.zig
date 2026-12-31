//! Whether a command with `--test-filter` ran a test that the filter names.
//!
//! The exit status cannot tell: a runner without tests passes, and `test {}` blocks run
//! whatever the filter is. So the names that the runner prints are read instead.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const option = "--test-filter";

/// Longest part of a line that is read. Names are at the start.
const MAX_LINE_BYTES: usize = 4096;
/// Shell commands quoted inside each other.
const MAX_QUOTING: usize = 4;
/// Largest response file that is read, as in the compiler.
const MAX_RESPONSE_BYTES: usize = 10 * 1024 * 1024;

/// `argv` with the arguments of each response file of a `zig test` in place of its
/// `@<file>`. One that cannot be read stays, and so does one named in another.
pub fn expand(arena: Allocator, io: Io, dir: Io.Dir, argv: []const []const u8) (Allocator.Error || Io.Cancelable)![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var is_zig_test = false;
    for (argv, 0..) |word, i| {
        const before = if (i > 0) argv[i - 1] else "";
        is_zig_test = is_zig_test or isZigTest(before, word);
        const bytes: ?[]const u8 = if (!is_zig_test or word.len == 0 or word[0] != '@' or std.mem.eql(u8, before, option)) null else dir.readFileAlloc(io, word[1..], arena, .limited(MAX_RESPONSE_BYTES)) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => null,
        };
        var words = try std.process.Args.IteratorGeneral(.{ .comments = true, .single_quotes = true }).init(arena, bytes orelse {
            try out.append(arena, word);
            continue;
        });
        while (words.next()) |own| try out.append(arena, try arena.dupe(u8, own));
    }
    return out.items;
}

fn isZigTest(before: []const u8, word: []const u8) bool {
    return std.mem.eql(u8, word, "test") and std.mem.startsWith(u8, std.fs.path.basename(before), "zig");
}

/// The filters in the arguments of a command.
pub const Filters = struct {
    texts: std.ArrayList([]const u8) = .empty,
    is_present: bool = false,
    /// Whether some filter is only known to the shell that runs the command.
    is_open: bool = false,
    /// Whether the command is `zig test` itself, and not a script or a build.
    is_direct: bool = false,

    fn assertInvariants(self: *const Filters) void {
        std.debug.assert(self.is_present or (self.texts.items.len == 0 and !self.is_open and !self.is_direct));
    }

    pub fn read(arena: Allocator, argv: []const []const u8) Allocator.Error!Filters {
        var self: Filters = .{};
        defer self.assertInvariants();
        var is_zig_test = false;
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            is_zig_test = is_zig_test or (i > 0 and isZigTest(argv[i - 1], argv[i]));
            if (is_zig_test and std.mem.startsWith(u8, argv[i], "@")) {
                self.is_present = true;
                self.is_open = true;
                continue;
            }
            if (!std.mem.eql(u8, argv[i], option)) {
                try self.readShell(arena, argv[i], 0);
                continue;
            }
            self.is_present = true;
            self.is_direct = self.is_direct or is_zig_test;
            i += 1;
            if (i < argv.len) try self.texts.append(arena, argv[i]) else self.is_open = true;
        }
        return self;
    }

    /// Reads the filters of a shell command. A response file can have more of them.
    fn readShell(self: *Filters, arena: Allocator, text: []const u8, depth: usize) Allocator.Error!void {
        const has_option = std.mem.find(u8, text, option) != null;
        if (!has_option and std.mem.findScalar(u8, text, '@') == null) return;
        if (has_option) self.is_present = true;
        var words: Words = .{ .text = text };
        var before: []const u8 = "";
        var is_zig_test = false;
        while (try words.next(arena)) |word| : (before = word.text) {
            is_zig_test = is_zig_test or isZigTest(before, word.text);
            if (std.mem.eql(u8, word.text, option)) {
                const value = try words.next(arena) orelse Words.Word{ .text = "", .is_literal = false };
                if (value.is_literal) try self.texts.append(arena, value.text) else self.is_open = true;
            } else if ((is_zig_test and std.mem.startsWith(u8, word.text, "@")) or
                (depth == MAX_QUOTING and std.mem.findScalar(u8, word.text, '@') != null))
            {
                self.is_present = true;
                self.is_open = true;
            } else if (depth < MAX_QUOTING and word.text.len < text.len) {
                try self.readShell(arena, word.text, depth + 1);
            } else if (std.mem.find(u8, word.text, option) != null) self.is_open = true;
        }
    }
};

/// The words of a shell command, without their quotes.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    const Word = struct {
        text: []const u8,
        /// Whether the shell passes it on as it is.
        is_literal: bool,
    };

    fn next(words: *Words, arena: Allocator) Allocator.Error!?Word {
        const separators = " \t\n;&|<>()";
        words.at = std.mem.findNonePos(u8, words.text, words.at, separators) orelse return null;
        var word: std.ArrayList(u8) = .empty;
        var is_literal = true;
        var quote: u8 = 0;
        while (words.at < words.text.len) : (words.at += 1) {
            const byte = words.text[words.at];
            if (quote == 0 and std.mem.findScalar(u8, separators, byte) != null) break;
            if (byte == quote) {
                quote = 0;
            } else if (quote == 0 and (byte == '\'' or byte == '"')) {
                quote = byte;
            } else {
                if (quote != '\'' and std.mem.findScalar(u8, "$`\\", byte) != null) is_literal = false;
                if (quote == 0 and std.mem.findScalar(u8, "*?[{~#", byte) != null) is_literal = false;
                try word.append(arena, byte);
            }
        }
        return .{ .text = word.items, .is_literal = is_literal and quote == 0 };
    }
};

pub const Verdict = enum {
    /// Every run had a test that a filter names, and every filter named one.
    matched,
    /// A run had no tests, or a filter names none of those that ran.
    unmatched,
    /// The output does not tell.
    unclear,
    /// A test failed, whatever the exit status is.
    failed,
};

/// What the output of a command says about its tests. Each stream has a `Scan`.
pub const Evidence = struct {
    filters: *const Filters,
    /// For each filter, whether a test that ran has it in its name.
    is_matched: []bool,
    run_count: usize = 0,
    /// Whether a run had no tests at all.
    has_empty_run: bool = false,
    /// Whether a run printed no names.
    has_silent_run: bool = false,
    /// Whether a run had only tests that no filter names.
    has_unmatched_run: bool = false,
    has_failed_test: bool = false,
    /// Whether names and summaries do not go together, as when a test prints such lines.
    is_contradictory: bool = false,
    /// Whether a filter is only in what is either a name or what the test printed.
    is_ambiguous: bool = false,

    pub fn init(arena: Allocator, filters: *const Filters) Allocator.Error!Evidence {
        const is_matched = try arena.alloc(bool, filters.texts.items.len);
        @memset(is_matched, false);
        return .{ .filters = filters, .is_matched = is_matched };
    }

    pub fn verdict(self: *const Evidence) Verdict {
        if (self.has_failed_test) return .failed;
        if (self.is_contradictory) return .unclear;
        if (self.has_empty_run) return .unmatched;
        if (self.run_count == 0 or self.has_silent_run or self.is_ambiguous) return .unclear;
        if (std.mem.findScalar(bool, self.is_matched, false) != null) return .unmatched;
        return if (self.filters.is_open or self.is_matched.len == 0 or self.has_unmatched_run) .unclear else .matched;
    }
};

/// Reads the lines of a test runner from output that comes in pieces.
pub const Scan = struct {
    evidence: *Evidence,
    line: [MAX_LINE_BYTES]u8 = undefined,
    /// Of the line so far, which can be longer than what is kept of it.
    len: usize = 0,
    /// Records since the last summary, how many the runner announced, and whether a
    /// filter is in one of them.
    count: u64 = 0,
    total: ?u64 = null,
    has_match: bool = false,

    fn assertInvariants(scan: *const Scan) void {
        std.debug.assert(scan.count > 0 or (scan.total == null and !scan.has_match));
    }

    pub fn feed(scan: *Scan, chunk: []const u8) void {
        for (chunk) |byte| if (byte == '\n') scan.endLine() else {
            if (scan.len < scan.line.len) scan.line[scan.len] = byte;
            scan.len +|= 1;
        };
    }

    /// Ends the output. The last line may have no line break, and a run without its
    /// summary did not end.
    pub fn finish(scan: *Scan) void {
        scan.endLine();
        if (scan.count > 0) scan.evidence.is_contradictory = true;
    }

    fn endLine(scan: *Scan) void {
        defer scan.assertInvariants();
        const line = std.mem.trimEnd(u8, scan.line[0..@min(scan.len, scan.line.len)], "\r");
        scan.len = 0;
        if (Summary.parse(line)) |summary| scan.takeSummary(&summary) else if (Record.parse(line)) |record| scan.takeRecord(&record);
    }

    fn takeSummary(scan: *Scan, summary: *const Summary) void {
        const evidence = scan.evidence;
        evidence.run_count += 1;
        if (summary.failed > 0) evidence.has_failed_test = true;
        if (scan.count == 0) {
            if (summary.total == 0) evidence.has_empty_run = true else evidence.has_silent_run = true;
        } else if (scan.count != summary.total or summary.is_simple != (scan.total == null) or scan.count != scan.total orelse scan.count) {
            evidence.is_contradictory = true;
        } else if (!scan.has_match) evidence.has_unmatched_run = true;
        scan.count = 0;
        scan.total = null;
        scan.has_match = false;
    }

    fn takeRecord(scan: *Scan, record: *const Record) void {
        const evidence = scan.evidence;
        if (record.is_failed) evidence.has_failed_test = true;
        if (scan.count == 0) scan.total = record.total;
        scan.count += 1;
        if (record.total != scan.total or (record.index orelse scan.count) != scan.count) evidence.is_contradictory = true;
        for (evidence.filters.texts.items, evidence.is_matched) |filter, *is_matched| {
            if (std.mem.find(u8, record.name, filter) == null) continue;
            // INVARIANT: The compiler leaves out named tests without the filter, so there it is the name.
            if (!evidence.filters.is_direct and std.mem.find(u8, record.name[0..record.certain_len], filter) == null) {
                evidence.is_ambiguous = true;
                continue;
            }
            is_matched.* = true;
            scan.has_match = true;
        }
    }
};

/// The last line of a run. The runner has one form for a full pass, one for the rest, and
/// one for backends that it keeps simple.
const Summary = struct {
    total: u64,
    failed: u64,
    is_simple: bool,

    fn parse(line: []const u8) ?Summary {
        for ([_][]const []const u8{
            &.{ "All ", " tests passed." },
            &.{ "", " passed; ", " skipped; ", " failed." },
            &.{ "", " passed, ", " skipped, ", " failed" },
        }, 0..) |form, index| {
            var rest = std.mem.cutPrefix(u8, line, form[0]) orelse continue;
            var total: u64 = 0;
            var last: u64 = 0;
            for (form[1..]) |label| {
                const end = std.mem.findNone(u8, rest, digits) orelse break;
                last = std.fmt.parseInt(u64, rest[0..end], 10) catch break;
                total +|= last;
                rest = std.mem.cutPrefix(u8, rest[end..], label) orelse break;
            } else if (rest.len == 0) return .{ .total = total, .failed = if (index == 0) 0 else last, .is_simple = index == 2 };
        }
        return null;
    }
};

const digits = "0123456789";

/// The line of one test: `1/2 a.test.name...OK`, where what the test prints can follow the
/// dots, or the `a.test.name... PASS` of simple backends.
const Record = struct {
    /// Up to the last dots of the line. Both a name and what a test prints can have dots.
    name: []const u8,
    /// How much of `name` is the name for sure.
    certain_len: usize,
    index: ?u64 = null,
    total: ?u64 = null,
    is_failed: bool,

    fn parse(line: []const u8) ?Record {
        const last = std.mem.findLast(u8, line, "...") orelse return null;
        const status = line[last + 3 ..];
        if (std.mem.findNone(u8, line, digits)) |slash| if (slash > 0 and line[slash] == '/') {
            const space = std.mem.findNonePos(u8, line, slash + 1, digits) orelse return null;
            if (line[space] != ' ') return null;
            var record = named(line[space + 1 ..]) orelse return null;
            record.index = std.fmt.parseInt(u64, line[0..slash], 10) catch return null;
            record.total = std.fmt.parseInt(u64, line[slash + 1 .. space], 10) catch return null;
            record.is_failed = std.mem.startsWith(u8, status, "FAIL (") and std.mem.endsWith(u8, status, ")");
            return record;
        };
        for ([_][]const u8{ " PASS", " SKIP", " FAIL" }) |known| {
            if (!std.mem.eql(u8, status, known)) continue;
            var record = named(line) orelse return null;
            if (std.mem.findAny(u8, line[0..std.mem.find(u8, line, "test").?], " \t") != null) return null;
            record.is_failed = std.mem.eql(u8, known, " FAIL");
            return record;
        }
        return null;
    }

    /// Reads `<module>.test.<name>...`, or `<module>.test_<n>...` of a test without a name.
    fn named(text: []const u8) ?Record {
        const first = std.mem.find(u8, text, "...") orelse return null;
        var start: usize = std.math.maxInt(usize);
        for ([_][]const u8{ ".test.", ".decltest." }) |marker| {
            if (std.mem.find(u8, text, marker)) |at| if (at < first) {
                start = @min(start, at + marker.len);
            };
        }
        if (start < text.len) {
            const certain = std.mem.findPos(u8, text, start, "...") orelse return null;
            return .{ .name = text[0..std.mem.findLast(u8, text, "...").?], .certain_len = certain, .is_failed = false };
        }
        const marker = std.mem.findLast(u8, text[0..first], ".test_") orelse return null;
        const number = text[marker + ".test_".len .. first];
        if (number.len == 0 or std.mem.findNone(u8, number, digits) != null) return null;
        return .{ .name = text[0..first], .certain_len = first, .is_failed = false };
    }
};

const testing = std.testing;

fn expectVerdict(wanted: Verdict, argv: []const []const u8, chunks: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const filters: Filters = try .read(arena_state.allocator(), argv);
    var evidence: Evidence = try .init(arena_state.allocator(), &filters);
    var scan: Scan = .{ .evidence = &evidence };
    for (chunks) |chunk| scan.feed(chunk);
    scan.finish();
    errdefer std.debug.print("{s} in: {s}\n", .{ argv[argv.len - 1], chunks[0] });
    try testing.expectEqual(wanted, evidence.verdict());
}

test "a pass counts only when a test that ran has the filter in its name" {
    const Case = struct { Verdict, []const []const u8 };
    for ([_]Case{
        .{ .unmatched, &.{"All 0 tests passed.\n"} },
        .{ .unmatched, &.{"0 passed, 0 skipped, 0 failed\n"} },
        .{ .unmatched, &.{ "x\nAll 0 te", "sts passed.", "\r\nmore\n" } },
        .{ .unmatched, &.{"All 0 tests passed."} },
        .{ .unmatched, &.{"1/1 a.test_0...OK\nAll 1 tests passed.\n"} },
        .{ .unmatched, &.{"a.test_0... PASS\n1 passed, 0 skipped, 0 failed\n"} },
        .{ .unmatched, &.{"1/1 a.test_0...adds\nOK\nAll 1 tests passed.\n"} },
        .{ .unmatched, &.{"1/1 a.test_0...note: adds... done\nOK\nAll 1 tests passed.\n"} },
        .{ .matched, &.{ "1/2 a.test_0...OK\n2/2 a.te", "st.it adds...OK\nAll 2 tests passed.\n" } },
        .{ .matched, &.{"1/2 a.test_0...OK\n2/2 a.test.adds...SKIP\n1 passed; 1 skipped; 0 failed.\n"} },
        .{ .matched, &.{"a.test_0... PASS\na.test.adds... PASS\n2 passed, 0 skipped, 0 failed\n"} },
        .{ .unmatched, &.{"1/1 a.test.adds...OK\nAll 1 tests passed.\nAll 0 tests passed.\n"} },
        .{ .unclear, &.{"1/1 a.test.adds...OK\nAll 1 tests passed.\n1/1 b.test_0...OK\nAll 1 tests passed.\n"} },
        .{ .unclear, &.{"1/1 a.test.adds...OK\n"} },
        .{ .unclear, &.{"All 10 tests passed.\n"} },
        .{ .unclear, &.{"note: All 0 tests passed.\nAll 0 tests passed. Not\n"} },
        .{ .unclear, &.{"building adds... done\n"} },
        .{ .unclear, &.{""} },
    }) |case| try expectVerdict(case[0], &.{ "zig", "test", "a.zig", option, "adds" }, case[1]);
    for ([_][]const u8{ "a.test.x... adds", "a.test.x... adds...", "a.test.... adds", "a.decltest.x... adds" }) |name| for ([_][]const u8{ "", "printed" }) |printed| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "1/1 {s}...{s}OK\nAll 1 tests passed.\n", .{ name, printed });
        try expectVerdict(.matched, &.{ "zig", "test", "a.zig", option, "adds" }, &.{text});
        try expectVerdict(.unclear, &.{ "sh", "-c", "run " ++ option ++ " adds" }, &.{text});
    };
    const output = "1/1 a.test.adds...OK\nAll 1 tests passed.\n";
    try expectVerdict(.unmatched, &.{ "zig", "test", option, "adds", option, "typo" }, &.{output});
    try expectVerdict(.matched, &.{ "zig", "test", option, "adds", option, "a.test" }, &.{output});
}

test "only the records of a runner that agree with its summary are evidence" {
    const Case = struct { Verdict, []const u8 };
    for ([_]Case{
        .{ .unmatched, "loading fixture.test.adds... done\n1/1 a.test_0...OK\nAll 1 tests passed.\n" },
        .{ .unmatched, "1/1 a.test_0...loading fixture.test.adds... done\nOK\nAll 1 tests passed.\n" },
        .{ .unmatched, "1/1 a.test_0...\nloading fixture.test.adds... PASS\nOK\nAll 1 tests passed.\n" },
        .{ .unmatched, "1/1 a.test_0...\nsee 1/1 a.test.adds...OK\nOK\nAll 1 tests passed.\n" },
        .{ .unmatched, "fixture.test.adds... done\n1/1 a.test_0...OK\nAll 1 tests passed.\n" },
        .{ .unclear, "2/2 a.test.adds...OK\n2/2 a.test.adds...OK\nAll 2 tests passed.\n" },
        .{ .unclear, "loading fixture.test.adds... done\nAll 1 tests passed.\n" },
        .{ .unclear, "1/1 a.test_0...\nfixture.test.adds... PASS\nOK\nAll 1 tests passed.\n" },
        .{ .unclear, "1/1 a.test_0...\n1/1 a.test.adds...OK\nAll 1 tests passed.\nOK\nAll 1 tests passed.\n" },
        .{ .unclear, "2/2 a.test.adds...OK\nAll 2 tests passed.\n" },
        .{ .unclear, "1/2 a.test.adds...OK\nAll 1 tests passed.\n" },
        .{ .unclear, "1/1 a.test.adds...OK\nAll 2 tests passed.\n" },
        .{ .unclear, "1/1 a.test.adds...OK\n1 passed, 0 skipped, 0 failed\n" },
        .{ .unclear, "a.test.adds... PASS\nAll 1 tests passed.\n" },
        .{ .unclear, "1/1 a.test.adds...OK\nAll 1 tests passed.\n1/2 a.test.adds...OK\n" },
        .{ .failed, "1/1 a.test.adds...FAIL (Broken)\n0 passed; 0 skipped; 1 failed.\n" },
        .{ .failed, "1/1 a.test.adds...FAIL (Broken)\nAll 1 tests passed.\n" },
        .{ .failed, "1/2 a.test.adds...OK\n2/2 a.test.adds more...noise\nFAIL (Broken)\n1 passed; 0 skipped; 1 failed.\n" },
        .{ .failed, "a.test.adds... FAIL\n0 passed, 0 skipped, 1 failed\n" },
        .{ .failed, "0 passed; 0 skipped; 1 failed.\n1/1 a.test.adds...OK\nAll 1 tests passed.\n" },
    }) |case| try expectVerdict(case[0], &.{ "zig", "test", "a.zig", option, "adds" }, &.{case[1]});
}

test "filters are read from arguments and from shell commands" {
    const Case = struct { []const []const u8, []const []const u8, bool, bool };
    for ([_]Case{
        .{ &.{ "zig", "test", "a.zig", option, "it adds" }, &.{"it adds"}, false, true },
        .{ &.{ "env", "/opt/zig-0.17.1/zig", "test", option, "a", option, "b" }, &.{ "a", "b" }, false, true },
        .{ &.{ "zig", "test", option }, &.{}, true, true },
        .{ &.{ "zig", "build", "test", "--", option, "a" }, &.{"a"}, false, false },
        .{ &.{ "sh", "-c", "zig test a.zig " ++ option ++ " 'it adds' 2>&1" }, &.{"it adds"}, false, false },
        .{ &.{ "sh", "-c", "zig test a.zig " ++ option ++ " adds;true" }, &.{"adds"}, false, false },
        .{ &.{ "sh", "-c", "zig test a.zig " ++ option ++ " \"$1\"", "sh", "a" }, &.{}, true, false },
        .{ &.{ "sh", "-c", "sh -c \"zig test " ++ option ++ " 'it adds'\"" }, &.{"it adds"}, false, false },
        .{ &.{ "sh", "-c", "run " ++ option ++ "=a" }, &.{}, true, false },
        .{ &.{ "zig", "test", "@flags.rsp" }, &.{}, true, false },
        .{ &.{ "zig", "test", option, "@a" }, &.{"@a"}, false, true },
        .{ &.{ "sh", "-c", "zig test @flags.rsp" }, &.{}, true, false },
        .{ &.{ "sh", "-c", "sh -c 'zig test \"@flags.rsp\"'" }, &.{}, true, false },
    }) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const filters: Filters = try .read(arena_state.allocator(), case[0]);
        errdefer std.debug.print("{s}\n", .{case[0][case[0].len - 1]});
        try testing.expect(filters.is_present);
        try testing.expectEqualDeep(case[1], @as([]const []const u8, filters.texts.items));
        try testing.expectEqual(case[2], filters.is_open);
        try testing.expectEqual(case[3], filters.is_direct);
    }
}

test "a response file stands for its arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "flags.rsp", .data = "a.zig # note\n" ++ option ++ " 'it adds' @more.rsp\n" });
    const Case = struct { []const []const u8, []const []const u8 };
    for ([_]Case{
        .{ &.{ "zig", "test", "@flags.rsp", "-lc" }, &.{ "zig", "test", "a.zig", option, "it adds", "@more.rsp", "-lc" } },
        .{ &.{ "zig", "test", "@gone.rsp" }, &.{ "zig", "test", "@gone.rsp" } },
        .{ &.{ "zig", "test", option, "@flags.rsp" }, &.{ "zig", "test", option, "@flags.rsp" } },
        .{ &.{ "mail", "@flags.rsp" }, &.{ "mail", "@flags.rsp" } },
    }) |case| try testing.expectEqualDeep(case[1], try expand(arena_state.allocator(), testing.io, tmp.dir, case[0]));
}
