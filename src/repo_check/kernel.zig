//! The header of a tuned kernel: three line comments that name the plain code it has to
//! agree with, and the test that holds it to that.
//!
//!     Kernel: <description>
//!     Reference: <path#symbol>
//!     Test: <path#test name>
//!
//! A header is only worth its lines while both names lead somewhere, so they are
//! looked up. Paths start at the root of the repo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const symbols = @import("../codemode/symbols.zig");
const MAX_SOURCE_BYTES = @import("../static_check.zig").MAX_SOURCE_BYTES;

/// Lines of a header.
pub const LINE_COUNT: usize = 3;

pub const Kind = enum { symbol, @"test" };

/// One of the two names in a header.
pub const Claim = struct {
    kind: Kind,
    /// Where the header is.
    path: []const u8,
    line: usize,
    /// What it names.
    target_path: []const u8,
    name: []const u8,
};

pub const Parsed = union(enum) {
    /// The symbol, and the test. `path` is not set, and `line` counts from the header.
    claims: [2]Claim,
    /// Starts as a header does, and does not go on as one. How many lines are of a header.
    incomplete: usize,
};

/// The header that starts with `line`, or null when there is none. `rest` has the lines
/// after it.
pub fn parse(markers: []const []const u8, line: []const u8, rest: std.mem.SplitIterator(u8, .scalar)) ?Parsed {
    const marker = for (markers) |candidate| {
        if (field(candidate, line, "Kernel:")) |description| {
            if (description.len == 0) return .{ .incomplete = countLines(candidate, rest) };
            break candidate;
        }
    } else return null;
    const incomplete: Parsed = .{ .incomplete = countLines(marker, rest) };
    var lines = rest;
    var claims: [2]Claim = undefined;
    for (&claims, [_]Kind{ .symbol, .@"test" }, [_][]const u8{ "Reference:", "Test:" }, 1..) |*claim, kind, label, offset| {
        const text = field(marker, lines.next() orelse return incomplete, label) orelse return incomplete;
        const path, const name = std.mem.cutScalar(u8, text, '#') orelse return incomplete;
        if (path.len == 0 or name.len == 0) return incomplete;
        claim.* = .{ .kind = kind, .path = "", .line = offset, .target_path = path, .name = name };
    }
    return .{ .claims = claims };
}

/// How many lines the header takes: its first, and those right after it that go on with it.
fn countLines(marker: []const u8, rest: std.mem.SplitIterator(u8, .scalar)) usize {
    var lines = rest;
    for (1..LINE_COUNT) |count| {
        const line = lines.next() orelse return count;
        for ([_][]const u8{ "Reference:", "Test:" }) |label| {
            if (field(marker, line, label) != null) break;
        } else return count;
    }
    return LINE_COUNT;
}

fn field(marker: []const u8, line: []const u8, label: []const u8) ?[]const u8 {
    const comment = std.mem.cutPrefix(u8, std.mem.trim(u8, line, " \t\r"), marker) orelse return null;
    return std.mem.trim(u8, std.mem.cutPrefix(u8, std.mem.trimStart(u8, comment, " \t"), label) orelse return null, " \t");
}

pub const Verdict = enum { found, missing, unparsable };

/// Finds the names of claims in one file.
pub const Source = union(enum) {
    /// A Zig file, where a symbol has to be a declaration and a test has to be a test.
    /// Both have the containers around them in their names, as in `Outer.inner`.
    zig: []const symbols.Symbol,
    unparsable,
    /// The code of a file in any other language, without its comments. A name counts
    /// when it is there as a whole word, since what declares one depends on the language.
    text: []const u8,

    pub fn initZig(gpa: Allocator, arena: Allocator, path: []const u8, bytes: []const u8) Allocator.Error!Source {
        if (bytes.len > MAX_SOURCE_BYTES) return .unparsable;
        const found = try symbols.collect(gpa, arena, path, try arena.dupeSentinel(u8, bytes, 0));
        return if (found) |list| .{ .zig = list } else .unparsable;
    }

    pub fn find(source: *const Source, claim: *const Claim) Verdict {
        const is_found = switch (source.*) {
            .unparsable => return .unparsable,
            .zig => |list| for (list) |*symbol| {
                if ((symbol.kind == .@"test") == (claim.kind == .@"test") and std.mem.eql(u8, symbol.name, claim.name)) break true;
            } else false,
            .text => |text| hasWord(text, claim.name) or (claim.kind == .symbol and hasEveryPart(text, claim.name)),
        };
        return if (is_found) .found else .missing;
    }
};

/// Whether `text` has each part of a name like `Class.method`, which few languages write
/// that way where they declare it.
fn hasEveryPart(text: []const u8, name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| if (part.len == 0 or !hasWord(text, part)) return false;
    return true;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var start: usize = 0;
    while (std.mem.findPos(u8, text, start, word)) |at| : (start = at + 1) {
        const end = at + word.len;
        const is_start = at == 0 or !(isWordByte(text[at - 1]) and isWordByte(word[0]));
        const is_end = end == text.len or !(isWordByte(text[end]) and isWordByte(word[word.len - 1]));
        if (is_start and is_end) return true;
    }
    return false;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

const testing = std.testing;

fn parseText(text: []const u8) ?Parsed {
    var lines = std.mem.splitScalar(u8, text, '\n');
    return parse(&.{ "//", "#" }, lines.first(), lines);
}

test "a header has all three lines, with a path and a name in two of them" {
    const whole = parseText("    // Kernel: sums fast\r\n    // Reference: src/a.zig#Outer.sum\r\n    // Test: src/b.zig#agrees with #1\n").?.claims;
    try testing.expectEqualDeep([2]Claim{
        .{ .kind = .symbol, .path = "", .line = 1, .target_path = "src/a.zig", .name = "Outer.sum" },
        .{ .kind = .@"test", .path = "", .line = 2, .target_path = "src/b.zig", .name = "agrees with #1" },
    }, whole);
    try testing.expect(parseText("# Kernel: x\n# Reference: a.py#b\n# Test: a.py#c").? == .claims);
    for ([_][]const u8{
        "// Kernel:\n// Reference: a#b\n// Test: a#b",
        "// Kernel: x",
        "// Kernel: x\n// Reference: a#b",
        "// Kernel: x\n// Test: a#b\n// Reference: a#b",
        "// Kernel: x\n\n// Reference: a#b\n// Test: a#b",
        "// Kernel: x\n// Reference: a\n// Test: a#b",
        "// Kernel: x\n// Reference: #b\n// Test: a#b",
        "// Kernel: x\n// Reference: a#b\n// Test: a#",
        "// Kernel: x\n# Reference: a#b\n# Test: a#b",
    }) |text| try testing.expectEqual(.incomplete, std.meta.activeTag(parseText(text).?));
    for ([_]struct { usize, []const u8 }{
        .{ 1, "// Kernel: x" },
        .{ 1, "// Kernel: x\nconst a = 1;\n// Test: a#b" },
        .{ 1, "// Kernel: x\n// and more\n// Test: a#b" },
        .{ 2, "// Kernel: x\n// Reference: a#b\nconst a = 1;" },
        .{ 2, "// Kernel:\n// Test: a#b" },
        .{ 3, "// Kernel: x\n// Reference: a\n// Test: a#b\n// Test: a#c" },
    }) |case| try testing.expectEqual(case[0], parseText(case[1]).?.incomplete);
    for ([_][]const u8{ "/// Kernel: x", "// The Kernel: x", "Kernel: x", "" }) |text| try testing.expectEqual(null, parseText(text));
}

test "words are whole, and dotted names can be apart" {
    const source: Source = .{ .text = "class Sum:\n  def fast_add(self): pass\nit(\"adds up\", f)" };
    const Case = struct { Kind, []const u8, Verdict };
    for ([_]Case{
        .{ .symbol, "fast_add", .found },
        .{ .symbol, "fast", .missing },
        .{ .symbol, "Sum.fast_add", .found },
        .{ .symbol, "Sum.slow_add", .missing },
        .{ .symbol, "Sum.", .missing },
        .{ .@"test", "adds up", .found },
        .{ .@"test", "adds", .found },
        .{ .@"test", "add", .missing },
        .{ .@"test", "Sum.fast_add", .missing },
    }) |case| {
        try testing.expectEqual(case[2], source.find(&.{ .kind = case[0], .path = "", .line = 1, .target_path = "", .name = case[1] }));
    }
}
