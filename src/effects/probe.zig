//! Tells from its help text whether a compiler can check and emit effects.

const std = @import("std");

pub const Backend = enum { zig_bnc, stock };

/// `help_text` is what `<zig> test --help` prints.
pub fn classifyHelp(help_text: []const u8) Backend {
    for ([_][]const u8{ "--check-constraints", "--emit-effects" }) |flag| {
        if (std.mem.find(u8, help_text, flag) == null) return .stock;
    }
    return .zig_bnc;
}

test "only a compiler with both options is zig-bnc" {
    const constraints = "  --check-constraints=[path]  Check functions\n";
    const effects = "  --emit-effects=[path]  Write effects\n";
    try std.testing.expectEqual(Backend.zig_bnc, classifyHelp(constraints ++ effects));
    try std.testing.expectEqual(Backend.zig_bnc, classifyHelp(effects ++ constraints));
    try std.testing.expectEqual(Backend.stock, classifyHelp(constraints));
    try std.testing.expectEqual(Backend.stock, classifyHelp(effects));
    try std.testing.expectEqual(Backend.stock, classifyHelp(""));
}
