//! Refuses ZON that the recursive parsers of the standard library cannot take.

const std = @import("std");

/// Far more than any file of the compiler needs, and far less than overflows a stack.
pub const MAX_DEPTH: usize = 64;

/// To be called before `std.zig.Ast.parse`, which has no limit of its own. Takes only the
/// tokens of ZON: the parser also recurses for other expressions, such as `!!x` and `((x))`.
pub fn check(source: [:0]const u8) error{ InvalidZon, ZonTooDeep }!void {
    var tokenizer: std.zig.Tokenizer = .init(source);
    var depth: usize = 0;
    var previous: std.zig.Token.Tag = .eof;
    while (true) {
        const tag = tokenizer.next().tag;
        switch (tag) {
            .eof => return,
            .l_brace => {
                depth += 1;
                if (depth > MAX_DEPTH) return error.ZonTooDeep;
            },
            .r_brace => depth -|= 1,
            .minus => if (previous == .minus) return error.InvalidZon,
            .period, .comma, .equal, .identifier, .number_literal, .char_literal, .string_literal, .multiline_string_literal_line => {},
            else => return error.InvalidZon,
        }
        previous = tag;
    }
}

const testing = std.testing;

/// For tests: `.{.{...}}`. The caller frees it.
pub fn nested(gpa: std.mem.Allocator, levels: usize) ![:0]u8 {
    const source = try gpa.allocSentinel(u8, 3 * levels, 0);
    for (0..levels) |i| source[2 * i ..][0..2].* = ".{".*;
    @memset(source[2 * levels ..], '}');
    return source;
}

test "nesting is bounded, and siblings do not count" {
    const deepest = try nested(testing.allocator, MAX_DEPTH);
    defer testing.allocator.free(deepest);
    try check(deepest);
    const too_deep = try nested(testing.allocator, MAX_DEPTH + 1);
    defer testing.allocator.free(too_deep);
    try testing.expectError(error.ZonTooDeep, check(too_deep));
    const siblings: [2 * MAX_DEPTH][4]u8 = @splat(".{},".*);
    try check(".{" ++ @as(*const [8 * MAX_DEPTH]u8, @ptrCast(&siblings)) ++ "}");
    const braces: [2 * MAX_DEPTH]u8 = @splat('{');
    try check(".{ \"" ++ braces ++ "\" } // " ++ braces);
}

test "every token of ZON is taken, and no other expression" {
    try check(
        \\// note
        \\.{ .a = -1.5, .@"b c" = 'x', .c = .{ true, null, .tag, "s", -inf }, .d =
        \\    \\line
        \\    \\line
        \\}
    );
    for ([_][:0]const u8{ "((1))", "- -1", "!!a", "&&a", "try a", "a[0]", "??a", "\x01" }) |source| {
        try testing.expectError(error.InvalidZon, check(source));
    }
}
