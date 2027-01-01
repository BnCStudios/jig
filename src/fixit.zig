//! fixit: text problems with one safe repair, each as an edit of a range of bytes.
//!
//! En and em dashes become `-`, carriage returns at the end of a line go, and so do
//! spaces and tabs there. Edits are in order and never overlap, and a repaired text has
//! no more of them. `Diagnostic` carries the same edits to other tools.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const writeJsonString = @import("test_loop/failure_record.zig").writeJsonString;

/// How much of a file is searched for a zero byte, as `git` does it.
pub const SNIFF_BYTES: usize = 8000;
/// Largest text that is repaired in memory. A scan needs none, and has no limit.
pub const MAX_TEXT_BYTES: usize = 16 * 1024 * 1024;

/// Bytes to other programs, even where they look like text. A plain PPM has none that
/// give it away.
const binary_extensions = [_][]const u8{
    ".ppm", ".pgm",  ".pbm", ".pnm", ".pam", ".png", ".jpg", ".jpeg", ".gif",  ".webp",  ".ico", ".bmp",
    ".bin", ".wasm", ".pdf", ".zip", ".gz",  ".xz",  ".zst", ".tar",  ".woff", ".woff2", ".ttf",
};
/// Written for Windows, which may want CRLF in them.
const crlf_extensions = [_][]const u8{ ".bat", ".cmd", ".ps1" };
/// Where a space or a tab at the end of a line says something.
const space_extensions = [_][]const u8{ ".md", ".markdown", ".csv", ".tsv", ".patch", ".diff" };

/// Replaces the bytes from `start` up to but without `end`.
pub const Edit = struct { start: usize, end: usize, replacement: []const u8 };

pub const Kind = enum { en_dash, em_dash, crlf, trailing_whitespace };

pub const Issue = struct {
    kind: Kind,
    /// From 1, and `col` in bytes.
    line: usize,
    col: usize,
    edit: Edit,
};

pub const Options = struct {
    has_dashes: bool = true,
    has_crlf: bool = true,
    has_trailing_whitespace: bool = true,
    /// Lines of Zig strings, from `\\` on, keep the spaces at their end.
    is_zig: bool = false,

    /// Without what files like `path` may have.
    pub fn forPath(self: Options, path: []const u8) Options {
        if (hasExtension(path, &binary_extensions)) return .{ .has_dashes = false, .has_crlf = false, .has_trailing_whitespace = false };
        var options = self;
        if (hasExtension(path, &crlf_extensions)) options.has_crlf = false;
        if (hasExtension(path, &space_extensions)) options.has_trailing_whitespace = false;
        options.is_zig = hasExtension(path, &.{ ".zig", ".zon" });
        return options;
    }
};

fn hasExtension(path: []const u8, extensions: []const []const u8) bool {
    return for (extensions) |extension| {
        if (std.ascii.endsWithIgnoreCase(path, extension)) break true;
    } else false;
}

pub fn isBinary(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes[0..@min(bytes.len, SNIFF_BYTES)], 0) != null;
}

/// Whether a repair can be trusted with a file. In bytes that are no UTF-8 text, what
/// looks like a line end or a dash can be something else.
pub fn isRepairable(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

/// Whether a line of Zig ends in a string that starts with `\\`, which can come after
/// code. The same bytes in a comment, a string or a character start none.
fn endsInZigString(line: []const u8) bool {
    var quote: ?u8 = null;
    var at: usize = 0;
    while (at < line.len) : (at += 1) {
        const byte = line[at];
        if (quote) |end| {
            if (byte == '\\') at += 1 else if (byte == end) quote = null;
        } else switch (byte) {
            '"', '\'' => quote = byte,
            '/' => if (std.mem.startsWith(u8, line[at..], "//")) return false,
            '\\' => if (std.mem.startsWith(u8, line[at..], "\\\\")) return true,
            else => {},
        }
    }
    return false;
}

/// Goes through the issues of a text in order, without memory of its own.
pub const Scanner = struct {
    text: []const u8,
    options: Options,
    line: usize = 0,
    line_start: usize = 0,
    /// Where to look next.
    at: usize = 0,
    /// The end of the line that goes. The dashes come before it.
    tail: usize = 0,
    tail_end: usize = 0,
    /// Of the next line. Null after the last one.
    next_start: ?usize = 0,

    pub fn init(text: []const u8, options: Options) Scanner {
        return .{ .text = text, .options = options };
    }

    pub fn assertInvariants(self: *const Scanner) void {
        std.debug.assert(self.line_start <= self.tail and self.tail <= self.tail_end);
        std.debug.assert(self.at <= self.text.len and self.tail_end <= self.text.len);
    }

    pub fn next(self: *Scanner) ?Issue {
        defer self.assertInvariants();
        while (true) {
            if (self.options.has_dashes) while (std.mem.findPos(u8, self.text[0..self.tail], self.at, "\xE2\x80")) |at| {
                self.at = @min(at + 3, self.tail);
                if (at + 3 > self.tail) break;
                switch (self.text[at + 2]) {
                    0x93 => return self.issue(.en_dash, at, at + 3, "-"),
                    0x94 => return self.issue(.em_dash, at, at + 3, "-"),
                    else => {},
                }
            };
            self.at = @max(self.at, self.tail);
            if (self.at < self.tail_end) {
                const start = self.at;
                const is_return = self.text[start] == '\r';
                while (self.at < self.tail_end and (self.text[self.at] == '\r') == is_return) self.at += 1;
                return self.issue(if (is_return) .crlf else .trailing_whitespace, start, self.at, "");
            }
            self.startLine(self.next_start orelse return null);
        }
    }

    fn issue(self: *const Scanner, kind: Kind, start: usize, end: usize, replacement: []const u8) Issue {
        return .{ .kind = kind, .line = self.line, .col = start - self.line_start + 1, .edit = .{ .start = start, .end = end, .replacement = replacement } };
    }

    fn startLine(self: *Scanner, start: usize) void {
        const newline = std.mem.findScalarPos(u8, self.text, start, '\n');
        const line = self.text[start .. newline orelse self.text.len];
        self.line += 1;
        self.line_start = start;
        self.at = start;
        self.next_start = if (newline) |at| at + 1 else null;

        const is_string = self.options.is_zig and endsInZigString(line);
        const has_spaces = self.options.has_trailing_whitespace and !is_string;
        // INVARIANT: A return without a newline after it ends no line.
        const has_returns = self.options.has_crlf and newline != null;
        const kept = if (!has_returns and newline != null) std.mem.cutSuffix(u8, line, "\r") orelse line else line;
        const text = std.mem.trimEnd(u8, kept, if (has_spaces and has_returns) " \t\r" else if (has_spaces) " \t" else if (has_returns) "\r" else "");
        self.tail = start + text.len;
        self.tail_end = start + kept.len;
    }
};

/// `text` with `edits`, which have to be in order and apart.
pub fn apply(arena: Allocator, text: []const u8, edits: []const Edit) (Allocator.Error || error{InvalidEdit})![:0]const u8 {
    std.debug.assert(text.len <= MAX_TEXT_BYTES);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (edits) |edit| {
        if (edit.start < at or edit.end < edit.start or edit.end > text.len) return error.InvalidEdit;
        try out.appendSlice(arena, text[at..edit.start]);
        try out.appendSlice(arena, edit.replacement);
        at = edit.end;
    }
    try out.appendSlice(arena, text[at..]);
    return out.toOwnedSliceSentinel(arena, 0);
}

/// Every edit that a text needs.
pub fn editsOf(arena: Allocator, text: []const u8, options: Options) Allocator.Error![]const Edit {
    std.debug.assert(text.len <= MAX_TEXT_BYTES);
    var edits: std.ArrayList(Edit) = .empty;
    var scanner: Scanner = .init(text, options);
    while (scanner.next()) |found| try edits.append(arena, found.edit);
    return edits.items;
}

/// One line of the output of `--diagnostics-format=json`.
pub const Diagnostic = struct {
    file: []const u8,
    /// Null when it is about the whole file, as `col` is when only the line is known.
    line: ?usize = null,
    col: ?usize = null,
    rule: []const u8,
    message: []const u8,
    fixit: ?Edit = null,

    /// A diagnostic without a repair has no `fixit`.
    pub fn write(self: *const Diagnostic, out: *Writer) Writer.Error!void {
        try out.writeAll("{\"file\":");
        try writeJsonString(out, self.file);
        inline for (.{ "line", "col" }) |name| {
            if (@field(self, name)) |number| try out.print(",\"" ++ name ++ "\":{d}", .{number}) else try out.writeAll(",\"" ++ name ++ "\":null");
        }
        try out.writeAll(",\"rule\":");
        try writeJsonString(out, self.rule);
        try out.writeAll(",\"message\":");
        try writeJsonString(out, self.message);
        if (self.fixit) |edit| {
            try out.print(",\"fixit\":{{\"start\":{d},\"end\":{d},\"replacement\":", .{ edit.start, edit.end });
            try writeJsonString(out, edit.replacement);
            try out.writeByte('}');
        }
        try out.writeAll("}\n");
    }
};

const testing = std.testing;

fn expectFixed(path: []const u8, text: []const u8, wanted: []const u8, kinds: []const Kind) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    errdefer std.debug.print("{s}: {f}\n", .{ path, std.zig.fmtString(text) });
    const options = (Options{}).forPath(path);
    var scanner: Scanner = .init(text, options);
    for (kinds) |kind| try testing.expectEqual(kind, (scanner.next() orelse return error.Missing).kind);
    try testing.expectEqual(null, scanner.next());
    const fixed = try apply(arena, text, try editsOf(arena, text, options));
    try testing.expectEqualStrings(wanted, fixed);
    try testing.expectEqual(0, (try editsOf(arena, fixed, options)).len);
}

test "each issue is repaired once, and nothing else changes" {
    try expectFixed("a.py", "a \u{2014} b\u{2013}\r\n\tc \t\r\nd", "a - b-\n\tc\nd", &.{ .em_dash, .en_dash, .crlf, .trailing_whitespace, .crlf });
    try expectFixed("a.py", "a \r \r\r\n", "a\n", &.{ .trailing_whitespace, .crlf, .trailing_whitespace, .crlf });
    try expectFixed("a.py", "\u{2014}", "-", &.{.em_dash});
    try expectFixed("a.py", "a ", "a", &.{.trailing_whitespace});
    try expectFixed("a.py", "\u{2026} \u{201C}a\u{201D}\n", "\u{2026} \u{201C}a\u{201D}\n", &.{});
    try expectFixed("a.py", "a\rb\r", "a\rb\r", &.{});
    try expectFixed("a.py", "\xE2\x80\n\xE2\x80", "\xE2\x80\n\xE2\x80", &.{});
    try expectFixed("a.py", "", "", &.{});
}

test "what a kind of file needs is kept" {
    try expectFixed("a.CMD", "a \r\n", "a\r\n", &.{.trailing_whitespace});
    try expectFixed("a.md", "a  \r\nb\n", "a  \nb\n", &.{.crlf});
    try expectFixed("a.tsv", "a\t\n", "a\t\n", &.{});
    try expectFixed("a.zig", "    \\\\ a  \r\nb  \n", "    \\\\ a  \nb\n", &.{ .crlf, .trailing_whitespace });
    try expectFixed("a.c", "\\\\ a  \n", "\\\\ a\n", &.{.trailing_whitespace});
}

test "a Zig string after code keeps the spaces at its end" {
    for ([_][]const u8{
        "const s = \\\\hello  \n;\n",
        "const s = \\\\hello  ;  \n;\n",
        "f(\"//\", '\"', \\\\a \t\n);\n",
        "f(\"\\\"\", '\\'', \\\\ // a \n);\n",
    }) |text| try expectFixed("a.zig", text, text, &.{});
    try expectFixed("a.zig", "const s = \\\\hello  \r\n;\n", "const s = \\\\hello  \n;\n", &.{.crlf});
    for ([_][2][]const u8{
        .{ "a // \\\\ b  \n", "a // \\\\ b\n" },
        .{ "f(\"\\\\\"); \n", "f(\"\\\\\");\n" },
        .{ "f('\\\\'); \n", "f('\\\\');\n" },
        .{ "a / b; \n", "a / b;\n" },
    }) |case| try expectFixed("a.zig", case[0], case[1], &.{.trailing_whitespace});
}

test "a file that other programs read as bytes has nothing to repair" {
    const text = "P3 \r\n\u{2014}\n";
    for ([_][]const u8{ "a.ppm", "a.PGM", "a.pbm", "a.png", "a.bin" }) |path| try expectFixed(path, text, text, &.{});
    try testing.expect(isRepairable("a \u{2014}\r\n"));
    for ([_][]const u8{ "a\xFF \n", "\xE9\n", "\xE2\x80", "a\x00", &(@as([SNIFF_BYTES]u8, @splat('a')) ++ .{0}) }) |bytes| try testing.expect(!isRepairable(bytes));
}

test "positions count bytes" {
    var scanner: Scanner = .init("a\n\u{E9} \u{2014}\n", .{});
    try testing.expectEqualDeep(Issue{ .kind = .em_dash, .line = 2, .col = 4, .edit = .{ .start = 5, .end = 8, .replacement = "-" } }, scanner.next().?);
}

test "edits that overlap or leave the text are refused" {
    const arena = testing.failing_allocator;
    try testing.expectError(error.InvalidEdit, apply(arena, "abc", &.{.{ .start = 2, .end = 4, .replacement = "" }}));
    try testing.expectError(error.InvalidEdit, apply(arena, "abc", &.{.{ .start = 2, .end = 1, .replacement = "" }}));
    try testing.expectError(error.InvalidEdit, apply(arena, "abc", &.{ .{ .start = 0, .end = 0, .replacement = "" }, .{ .start = 0, .end = 4, .replacement = "" } }));
    try testing.expectError(error.InvalidEdit, apply(testing.failing_allocator, "abc", &.{ .{ .start = 0, .end = 2, .replacement = "" }, .{ .start = 1, .end = 3, .replacement = "" } }));
}

test "a diagnostic is one line of JSON" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try (Diagnostic{ .file = "a\"\n\xFF", .rule = "r", .message = "m" }).write(&out.writer);
    try (Diagnostic{ .file = "a", .line = 1, .col = 2, .rule = "r", .message = "m", .fixit = .{ .start = 3, .end = 4, .replacement = "-" } }).write(&out.writer);
    try testing.expectEqualStrings(
        \\{"file":"a\"\n\ufffd","line":null,"col":null,"rule":"r","message":"m"}
        \\{"file":"a","line":1,"col":2,"rule":"r","message":"m","fixit":{"start":3,"end":4,"replacement":"-"}}
        \\
    , out.written());
}
