//! Tells from its help text what a compiler can do beyond stock Zig.

const std = @import("std");

pub const Backend = enum { zig_bnc, stock };

/// `help_text` is what `<zig> test --help` prints.
pub fn classifyHelp(help_text: []const u8) Backend {
    for ([_][]const u8{ "--check-constraints", "--emit-effects" }) |flag| {
        if (!hasFlag(help_text, flag)) return .stock;
    }
    return .zig_bnc;
}

/// What a compiler can do. Each of these can be there without the others.
pub const Features = struct {
    backend: Backend,
    /// Whether it compiles mutants into a test binary, with `--emit-mutants=`.
    mutants: bool,
    /// Whether it writes what it knows of the code, with `--emit-facts=`.
    facts: bool,

    /// `help_text` is what `<zig> test --help` prints.
    pub fn parse(help_text: []const u8) Features {
        return .{
            .backend = classifyHelp(help_text),
            .mutants = hasFlag(help_text, "--emit-mutants"),
            .facts = hasFlag(help_text, "--emit-facts"),
        };
    }
};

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

test "mutants and facts are found on their own, and only as whole options" {
    const effects = "  --check-constraints=[path]  Check\n  --emit-effects=[path]  Write\n";
    const Case = struct { []const u8, Features };
    for ([_]Case{
        .{ "", .{ .backend = .stock, .mutants = false, .facts = false } },
        .{ effects, .{ .backend = .zig_bnc, .mutants = false, .facts = false } },
        .{ "  --emit-mutants=[path]  Write mutants\n", .{ .backend = .stock, .mutants = true, .facts = false } },
        .{ "  --emit-facts=[path]  Write facts\n", .{ .backend = .stock, .mutants = false, .facts = true } },
        .{ effects ++ "  --emit-mutants=[path]\n  --emit-facts=[path]", .{ .backend = .zig_bnc, .mutants = true, .facts = true } },
        .{ "--emit-mutants-summary --emit-facts-only=[path]", .{ .backend = .stock, .mutants = false, .facts = false } },
        .{ "--no--emit-mutants= x--emit-facts=", .{ .backend = .stock, .mutants = false, .facts = false } },
    }) |case| try std.testing.expectEqual(case[1], Features.parse(case[0]));
}
