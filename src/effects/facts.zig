//! Prints the facts that a compiler wrote with `--emit-facts=`.
//!
//! What the facts are is up to the compiler, so any ZON or JSON document is taken. The
//! output is the same for the same facts: keys are sorted, and lists keep their order,
//! which can have a meaning.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Zoir = std.zig.Zoir;
const zon = @import("zon.zig");

pub const MAX_BYTES: usize = 256 * 1024 * 1024;
const MAX_DEPTH = zon.MAX_DEPTH;

pub const Format = enum { text, json };

pub const ParseError = Allocator.Error || error{ InvalidFacts, FactsTooDeep, NumberTooLarge };

/// Reads JSON when the first byte says so, and ZON otherwise.
pub fn parse(arena: Allocator, source: [:0]const u8) ParseError!Value {
    const start = std.mem.trimStart(u8, source, " \t\r\n");
    var value = if (start.len > 0 and (start[0] == '{' or start[0] == '['))
        std.json.parseFromSliceLeaky(Value, arena, source, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.InvalidFacts,
        }
    else
        try parseZon(arena, source);
    try sortKeys(&value, 0);
    return value;
}

fn parseZon(arena: Allocator, source: [:0]const u8) ParseError!Value {
    zon.check(source) catch |err| return switch (err) {
        error.InvalidZon => error.InvalidFacts,
        error.ZonTooDeep => error.FactsTooDeep,
    };
    const tree: std.zig.Ast = try .parse(arena, source, .{ .mode = .zon });
    if (tree.errors.len > 0) return error.InvalidFacts;
    const zoir = try std.zig.ZonGen.generate(arena, tree, .{});
    if (zoir.hasCompileErrors()) return error.InvalidFacts;
    return fromZoir(arena, &zoir, .root, 0);
}

fn fromZoir(arena: Allocator, zoir: *const Zoir, index: Zoir.Node.Index, depth: usize) ParseError!Value {
    if (depth == MAX_DEPTH) return error.FactsTooDeep;
    return switch (index.get(zoir)) {
        .true => .{ .bool = true },
        .false => .{ .bool = false },
        .null => .null,
        .pos_inf => .{ .string = "inf" },
        .neg_inf => .{ .string = "-inf" },
        .nan => .{ .string = "nan" },
        .int_literal => |int| switch (int) {
            .small => |small| .{ .integer = small },
            .big => |big| if (big.toInt(i64)) |small| .{ .integer = small } else |_| .{ .number_string = try big.toStringAlloc(arena, 10, .lower) },
        },
        .float_literal => |float| {
            const narrow: f64 = @floatCast(float);
            // INVARIANT: JSON has no way to write an infinity.
            if (!std.math.isFinite(narrow)) return error.NumberTooLarge;
            return .{ .float = narrow };
        },
        .char_literal => |char| .{ .integer = char },
        .enum_literal => |name| .{ .string = name.get(zoir) },
        .string_literal => |text| .{ .string = text },
        .empty_literal => .{ .array = .init(arena) },
        .array_literal => |range| {
            var array: std.json.Array = try .initCapacity(arena, range.len);
            for (0..range.len) |i| array.appendAssumeCapacity(try fromZoir(arena, zoir, range.at(@intCast(i)), depth + 1));
            return .{ .array = array };
        },
        .struct_literal => |fields| {
            var object: std.json.ObjectMap = .empty;
            for (fields.names, 0..) |name, i| {
                try object.put(arena, name.get(zoir), try fromZoir(arena, zoir, fields.vals.at(@intCast(i)), depth + 1));
            }
            return .{ .object = object };
        },
    };
}

fn sortKeys(value: *Value, depth: usize) error{FactsTooDeep}!void {
    if (depth == MAX_DEPTH) return error.FactsTooDeep;
    switch (value.*) {
        .array => |*array| for (array.items) |*item| try sortKeys(item, depth + 1),
        .object => |*object| {
            object.sort(struct {
                keys: []const []const u8,
                pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    return std.mem.lessThan(u8, ctx.keys[a], ctx.keys[b]);
                }
            }{ .keys = object.keys() });
            for (object.values()) |*item| try sortKeys(item, depth + 1);
        },
        else => {},
    }
}

/// Text has a line for each value, as in `functions[0].name = "f"`.
pub fn write(arena: Allocator, value: Value, format: Format, w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    switch (format) {
        .json => {
            try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, w);
            try w.writeByte('\n');
        },
        .text => {
            var path: std.ArrayList(u8) = .empty;
            try writeLines(arena, value, &path, w);
        },
    }
}

fn writeLines(arena: Allocator, value: Value, path: *std.ArrayList(u8), w: *Io.Writer) (Allocator.Error || Io.Writer.Error)!void {
    const len = path.items.len;
    switch (value) {
        .array => |array| if (array.items.len > 0) {
            for (array.items, 0..) |item, i| {
                try path.print(arena, "[{d}]", .{i});
                try writeLines(arena, item, path, w);
                path.shrinkRetainingCapacity(len);
            }
            return;
        },
        .object => |object| if (object.count() > 0) {
            for (object.keys(), object.values()) |key, item| {
                if (std.zig.isValidId(key)) {
                    try path.print(arena, "{s}{s}", .{ if (len > 0) "." else "", key });
                } else try path.print(arena, "[{s}]", .{try std.json.Stringify.valueAlloc(arena, key, .{})});
                try writeLines(arena, item, path, w);
                path.shrinkRetainingCapacity(len);
            }
            return;
        },
        else => {},
    }
    if (len > 0) try w.print("{s} = ", .{path.items});
    try std.json.Stringify.value(value, .{}, w);
    try w.writeByte('\n');
}

const testing = std.testing;

fn expectWritten(source: [:0]const u8, format: Format, wanted: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(arena_state.allocator(), try parse(arena_state.allocator(), source), format, &out.writer);
    try testing.expectEqualStrings(wanted, out.written());
}

test "the same facts give the same output, whatever order and syntax they come in" {
    const text =
        \\functions[0]["a b"] = null
        \\functions[0].line = 7
        \\functions[0].name = "f\n"
        \\functions[1] = []
        \\version = 1
        \\
    ;
    const json =
        \\{
        \\  "functions": [
        \\    {
        \\      "a b": null,
        \\      "line": 7,
        \\      "name": "f\n"
        \\    },
        \\    []
        \\  ],
        \\  "version": 1
        \\}
        \\
    ;
    for ([_][:0]const u8{
        ".{ .version = 1, .functions = .{ .{ .name = \"f\\n\", .line = 7, .@\"a b\" = null }, .{} } }",
        "// note\n.{ .functions = .{ .{ .@\"a b\" = null, .line = 7, .name = \"f\\n\" }, .{} }, .version = 1 }",
        " {\"version\":1,\"functions\":[{\"name\":\"f\\n\",\"line\":7,\"a b\":null},[]]}",
    }) |source| {
        try expectWritten(source, .text, text);
        try expectWritten(source, .json, json);
    }
}

test "every kind of value is kept" {
    try expectWritten(".{ .t, true, -3, 'a', 1.5, 123456789012345678901, 5000000000, nan }", .text,
        \\[0] = "t"
        \\[1] = true
        \\[2] = -3
        \\[3] = 97
        \\[4] = 1.5
        \\[5] = 123456789012345678901
        \\[6] = 5000000000
        \\[7] = "nan"
        \\
    );
    try expectWritten("\"only\"", .text, "\"only\"\n");
}

test "broken and too deep facts are errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][:0]const u8{ "", ".{", "{\"a\":", ".{ .a = b() }", "{\"a\":1} x" }) |source| {
        try testing.expectError(error.InvalidFacts, parse(arena, source));
    }
    for ([_][2][]const u8{ .{ ".{", "}" }, .{ "[", "]" } }) |brackets| {
        var source: std.ArrayList(u8) = .empty;
        for (0..MAX_DEPTH + 1) |_| try source.appendSlice(arena, brackets[0]);
        try source.append(arena, '1');
        for (0..MAX_DEPTH + 1) |_| try source.appendSlice(arena, brackets[1]);
        try testing.expectError(error.FactsTooDeep, parse(arena, try source.toOwnedSliceSentinel(arena, 0)));
    }
}

test "deeply nested ZON is an error, and no stack overflow" {
    for ([_]usize{ 7_000, 20_000, 50_000 }) |levels| {
        const source = try zon.nested(testing.allocator, levels);
        defer testing.allocator.free(source);
        try testing.expectError(error.FactsTooDeep, parse(testing.failing_allocator, source));
        @memset(source, '-');
        try testing.expectError(error.InvalidFacts, parse(testing.failing_allocator, source));
    }
}

test "a number is never written as an infinity" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][:0]const u8{ ".{ .n = 1e400 }", ".{ .n = -1e400 }", ".{ .n = 1e5000 }" }) |source| {
        try testing.expectError(error.NumberTooLarge, parse(arena_state.allocator(), source));
    }
    const largest = try parse(arena_state.allocator(), ".{ .n = 1.7976931348623157e308 }");
    try testing.expectEqual(std.math.floatMax(f64), largest.object.get("n").?.float);
    try expectWritten("{\"n\": 1e400}", .json, "{\n  \"n\": 1e400\n}\n");
}
