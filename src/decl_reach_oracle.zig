//! Holds `decl_reach.zig` to its claim. Only for tests.
//!
//! `poison` puts a `@compileError` into every declaration that a closure leaves
//! out. If the compiler still builds the tests, it has analyzed none of them.

const std = @import("std");
const decl_reach = @import("decl_reach.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

/// Per file.
pub const MAX_INSERTIONS = 64 * 1024;

const trap = "if (true) @compileError(\"analyzed, but not in the closure\")";

pub const Result = struct {
    text: []u8,
    count: usize = 0,
};

/// Returns `source` with a trap in every declaration of `file` that `closure`
/// leaves out, but for `extern` ones, which hold nothing to put it in.
pub fn poison(arena: Allocator, closure: *const decl_reach.Closure, file: u32, source: [:0]const u8) !Result {
    const Insertion = struct {
        at: u32,
        text: []const u8,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.at < b.at;
        }
    };
    var insertions: std.ArrayList(Insertion) = .empty;
    const tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0) return error.ParseError;
    var count: usize = 0;
    for (0..tree.nodes.len) |i| {
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
        for (container.ast.members) |member| {
            const is_left_out = closure.isLeftOut(file, tree.tokenStart(tree.firstToken(member))) orelse continue;
            if (!is_left_out) continue;
            count += 1;
            if (insertions.items.len + 2 > MAX_INSERTIONS) return error.TooManyDeclarations;
            if (tree.fullVarDecl(member)) |decl| {
                const init = decl.ast.init_node.unwrap() orelse continue;
                try insertions.append(arena, .{ .at = tree.tokenStart(tree.firstToken(init)), .text = trap ++ " else " });
                continue;
            }
            if (tree.nodeTag(member) != .fn_decl) continue;
            var proto_buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&proto_buffer, member).?;
            const is_plain = proto.ast.align_expr == .none and proto.ast.addrspace_expr == .none and
                proto.ast.section_expr == .none and proto.ast.callconv_expr == .none;
            if (is_plain) {
                // The type of a function is analyzed without its body.
                const type_token = tree.firstToken(proto.ast.return_type.unwrap().?);
                const at = if (tree.tokenTag(type_token - 1) == .bang) type_token - 1 else type_token;
                try insertions.append(arena, .{ .at = tree.tokenStart(at), .text = "align(" ++ trap ++ " else 1) " });
            }
            const body = tree.nodeData(member).node_and_node[1];
            try insertions.append(arena, .{ .at = tree.tokenStart(tree.firstToken(body)) + 1, .text = " " ++ trap ++ ";" });
        }
    }
    std.mem.sortUnstable(Insertion, insertions.items, {}, Insertion.lessThan);
    var out: std.ArrayList(u8) = .empty;
    var from: u32 = 0;
    for (insertions.items) |insertion| {
        try out.appendSlice(arena, source[from..insertion.at]);
        try out.appendSlice(arena, insertion.text);
        from = insertion.at;
    }
    try out.appendSlice(arena, source[from..]);
    return .{ .text = out.items, .count = count };
}
