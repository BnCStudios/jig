//! Tells from its help text whether a compiler can check and emit effects.

const std = @import("std");

pub const Backend = enum { zig_bnc, stock };

/// `help_text` is what `<zig> test --help` prints.
pub fn classifyHelp(help_text: []const u8) Backend {
    for ([_][]const u8{ "--check-constraints", "--emit-effects" }) |flag| {
        if (!hasFlag(help_text, flag)) return .stock;
    }
    return .zig_bnc;
}

fn hasFlag(help_text: []const u8, flag: []const u8) bool {
    var start: usize = 0;
    while (std.mem.findPos(u8, help_text, start, flag)) |pos| {
        const before_ok = pos == 0 or isBoundary(help_text[pos - 1]);
        const end = pos + flag.len;
        const after_ok = end == help_text.len or isBoundary(help_text[end]) or help_text[end] == '=';
        if (before_ok and after_ok) return true;
        start = pos + 1;
    }
    return false;
}

fn isBoundary(byte: u8) bool {
    return std.ascii.isWhitespace(byte) or byte == ',' or byte == ']' or byte == '[' or byte == '(' or byte == ')';
}

test "only a compiler with both options is zig-bnc" {
    const constraints = "  --check-constraints=[path]  Check functions\n";
    const effects = "  --emit-effects=[path]  Write effects\n";
    try std.testing.expectEqual(Backend.zig_bnc, classifyHelp(constraints ++ effects));
    try std.testing.expectEqual(Backend.zig_bnc, classifyHelp(effects ++ constraints));
    try std.testing.expectEqual(Backend.zig_bnc, classifyHelp("--check-constraints --emit-effects"));
    try std.testing.expectEqual(Backend.stock, classifyHelp(constraints ++ "  --emit-effects-summary\n"));
    try std.testing.expectEqual(Backend.stock, classifyHelp("  --check-constraints-json\n" ++ effects));
    try std.testing.expectEqual(Backend.stock, classifyHelp(constraints));
    try std.testing.expectEqual(Backend.stock, classifyHelp(effects));
    try std.testing.expectEqual(Backend.stock, classifyHelp(""));
}
