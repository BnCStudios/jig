//! Describes the public surface of jig, and checks what may be in its repo. Used by
//! `zig build audit-map` and `zig build audit-boundaries`.

const std = @import("std");
const Io = std.Io;

const MAX_SOURCE_BYTES: usize = 1024 * 1024;
const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const required_files = [_][]const u8{ "LICENSE", "SECURITY.md", ".gitattributes" };
const forbidden_paths = [_][]const u8{".ouroboros"};

/// `map [--cli NAME]... [--step NAME DESCRIPTION]...` or `boundaries`, in the root of
/// the repo.
pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (args.len < 2) return error.Usage;
    const code: u8 = if (std.mem.eql(u8, args[1], "map")) code: {
        try writeMap(init.io, arena, args[2..], out);
        break :code 0;
    } else if (std.mem.eql(u8, args[1], "boundaries")) code: {
        const problems = try checkBoundaries(init.io, Io.Dir.cwd(), out);
        try out.print("audit-boundaries: {d} problems\n", .{problems});
        break :code if (problems == 0) 0 else 1;
    } else return error.Usage;
    try out.flush();
    return code;
}

fn writeMap(io: Io, arena: std.mem.Allocator, args: []const [:0]const u8, out: *Io.Writer) !void {
    const Section = struct { title: []const u8, path: []const u8, prefix: []const u8, end: []const u8 };
    for ([_]Section{
        .{ .title = "modules of `jig`", .path = "src/root.zig", .prefix = "pub const ", .end = " = @import(" },
        .{ .title = "build API", .path = "build.zig", .prefix = "pub fn add", .end = "(" },
    }) |section| {
        try out.print("{s}:\n", .{section.title});
        const source = try Io.Dir.cwd().readFileAlloc(io, section.path, arena, .limited(MAX_SOURCE_BYTES));
        try writeDecls(arena, source, section.prefix, section.end, out);
    }
    try out.writeAll("programs:\n");
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (!std.mem.eql(u8, args[i], "--cli")) break;
        try writeEntry(args[i + 1], "", out);
    }
    try out.writeAll("build steps:\n");
    while (i + 2 < args.len) : (i += 3) try writeEntry(args[i + 1], args[i + 2], out);
}

fn writeEntry(name: []const u8, description: []const u8, out: *Io.Writer) !void {
    if (description.len == 0) return out.print("  {s}\n", .{name});
    try out.print("  {s: <24} {s}\n", .{ name, description });
}

/// Writes each declaration at the start of a line, with the first sentence of its comment.
fn writeDecls(arena: std.mem.Allocator, source: []const u8, prefix: []const u8, end: []const u8, out: *Io.Writer) !void {
    var comment: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "/// ")) |text| {
            if (std.mem.endsWith(u8, comment.items, ".")) continue;
            if (comment.items.len > 0) try comment.append(arena, ' ');
            const end_of_sentence = if (std.mem.find(u8, text, ". ")) |at| at + 1 else text.len;
            try comment.appendSlice(arena, text[0..end_of_sentence]);
            continue;
        }
        defer comment.clearRetainingCapacity();
        const rest = std.mem.cutPrefix(u8, line, prefix) orelse continue;
        const name, _ = std.mem.cut(u8, rest, end) orelse continue;
        // The name can be a part of the prefix, as in `addX`.
        const start = std.mem.findScalarLast(u8, prefix, ' ').? + 1;
        try writeEntry(line[start .. prefix.len + name.len], comment.items, out);
    }
}

fn checkBoundaries(io: Io, root: Io.Dir, out: *Io.Writer) !usize {
    var problems: usize = 0;
    for (required_files) |path| if (try kindOf(io, root, path) != .file) {
        try out.print("{s}: required file is missing\n", .{path});
        problems += 1;
    };
    for (forbidden_paths) |path| if (try kindOf(io, root, path) != null) {
        try out.print("{s}: does not belong in this repo\n", .{path});
        problems += 1;
    };
    return problems;
}

/// Null when nothing is there.
fn kindOf(io: Io, root: Io.Dir, path: []const u8) !?Io.File.Kind {
    const stat = root.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.kind;
}

const testing = std.testing;

test "declarations are listed with the first sentence of their comment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const source =
        \\/// Does a,
        \\/// and b. Then
        \\/// More.
        \\pub fn addA(b: u8) void {}
        \\fn addB() void {}
        \\    pub fn addC() void {}
        \\pub fn addD() void {}
    ;
    try writeDecls(arena_state.allocator(), source, "pub fn add", "(", &out.writer);
    try testing.expectEqualStrings("  addA                     Does a, and b.\n  addD\n", out.written());
}

test "a missing and a forbidden path are problems" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (required_files) |path| try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    try testing.expectEqual(0, try checkBoundaries(testing.io, tmp.dir, &out.writer));
    try tmp.dir.deleteFile(testing.io, "LICENSE");
    try tmp.dir.createDirPath(testing.io, "LICENSE");
    try tmp.dir.createDirPath(testing.io, ".ouroboros");
    try testing.expectEqual(2, try checkBoundaries(testing.io, tmp.dir, &out.writer));
}
