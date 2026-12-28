//! Tests of declaration granularity: a coupled project with a known answer for
//! every edit, and one small project for each way to reach a declaration.
//!
//! The tests in `affected_tests_cli.zig` compile some of these projects.

const std = @import("std");
const affected_tests = @import("affected_tests.zig");
const Allocator = std.mem.Allocator;
const Cache = affected_tests.Cache;
const Digest = affected_tests.Digest;
const TestRepo = affected_tests.TestRepo;
const testing = std.testing;

/// A project of modules that all import a hub, which imports all of them.
pub const Coupled = struct {
    arena: Allocator,
    decls: std.ArrayList(Decl) = .empty,
    files: std.ArrayList(File) = .empty,

    pub const module_count = 12;
    pub const module_names = names: {
        var names: [module_count][]const u8 = undefined;
        for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("m{d:0>2}", .{i});
        const result = names;
        break :names result;
    };
    const layer_count = 6;
    /// Functions of this layer have the same name in every module, so a call of
    /// one reaches those of all modules in use.
    const shared_layer = 2;
    const Set = std.StaticBitSet(module_count);

    /// The text of each declaration holds its own number once, as `10000 + id`.
    const Decl = struct {
        path: []const u8,
        /// The targets that reach it, by construction.
        users: Set = .empty,
        /// Declarations that this one needs.
        needs: []const usize,
    };

    const File = struct { path: []const u8, text: []const u8 };

    /// Every edge goes to a declaration that was written before, so `users` can
    /// be passed down in one sweep.
    pub fn build(arena: Allocator) !Coupled {
        var project: Coupled = .{ .arena = arena };
        var modules: [module_count]std.ArrayList(u8) = @splat(.empty);
        var parts: [module_count]std.ArrayList(u8) = @splat(.empty);
        for (&modules, &parts, module_names) |*root, *part, name| {
            try root.print(arena, "const std = @import(\"std\");\nconst hub = @import(\"hub\");\npub const part = @import(\"part.zig\");\n", .{});
            // The name of the import is part of the text of every module.
            try part.print(arena, "const hub = @import(\"hub\");\nconst root = @import(\"root.zig\");\npub const label = \"{s}\";\n", .{name});
        }
        var functions: [layer_count][module_count]usize = undefined;
        var random: std.Random.DefaultPrng = .init(17);
        for (0..layer_count) |layer| for (0..module_count) |m| {
            const in_part = layer % 2 == 1;
            const text = if (in_part) &parts[m] else &modules[m];
            const path = try std.fmt.allocPrint(arena, "{s}/{s}.zig", .{ module_names[m], if (in_part) "part" else "root" });
            // A constant and a type of its own, and calls into two modules.
            const limit = try project.add(path, &.{});
            try text.print(arena, "const limit_{d}_{d}: u32 = {d};\n", .{ m, layer, 10000 + limit });
            const state = try project.add(path, &.{});
            try text.print(arena,
                \\const State_{d}_{d} = struct {{
                \\    value: u32,
                \\    pub fn grow(s: *State_{d}_{d}) void {{
                \\        s.value +%= {d};
                \\    }}
                \\}};
                \\
            , .{ m, layer, m, layer, 10000 + state });
            var needs: std.ArrayList(usize) = .empty;
            try needs.appendSlice(arena, &.{ limit, state });
            var calls: std.ArrayList(u8) = .empty;
            if (layer != 0) for (0..2) |_| {
                const other = random.random().uintLessThan(usize, module_count);
                const below = random.random().uintLessThan(usize, layer);
                try needs.append(arena, functions[below][other]);
                try calls.print(arena, "    s.value +%= hub.{s}.{s}{s}();\n", .{
                    module_names[other], if (below % 2 == 1) "part." else "", try functionName(arena, other, below),
                });
            };
            const function = try project.add(path, needs.items);
            functions[layer][m] = function;
            try text.print(arena,
                \\pub fn {s}() u32 {{
                \\    var s: State_{d}_{d} = .{{ .value = limit_{d}_{d} +% {d} }};
                \\    s.grow();
                \\{s}    return s.value;
                \\}}
                \\
            , .{ try functionName(arena, m, layer), m, layer, m, layer, 10000 + function, calls.items });
            // Nobody calls this one. It would lead everywhere.
            const dead = try project.add(path, &.{});
            try text.print(arena, "pub fn dead_{d}_{d}() u32 {{\n    return hub.total() +% {d};\n}}\n", .{ m, layer, 10000 + dead });
        };
        for (0..module_count) |m| {
            const path = try std.fmt.allocPrint(arena, "{s}/root.zig", .{module_names[m]});
            const layer = m % layer_count;
            const needs = try arena.dupe(usize, &.{functions[layer][m]});
            const id = try project.add(path, needs);
            project.decls.items[id].users.set(m);
            try modules[m].print(arena, "test \"{s}\" {{\n    try std.testing.expect({s}{s}() != {d});\n}}\n", .{
                module_names[m], if (layer % 2 == 1) "part." else "", try functionName(arena, m, layer), 10000 + id,
            });
        }
        var hub: std.ArrayList(u8) = .empty;
        for (module_names) |name| try hub.print(arena, "pub const {s} = @import(\"{s}\");\n", .{ name, name });
        const total = try project.add("hub/root.zig", &.{});
        try hub.print(arena, "pub fn total() u32 {{\n    var sum: u32 = {d};\n", .{10000 + total});
        for (module_names, 0..) |name, m| try hub.print(arena, "    sum +%= {s}.part.f_{d}_{d}();\n", .{ name, m, layer_count - 1 });
        try hub.appendSlice(arena, "    return sum;\n}\n");

        for (module_names, modules, parts) |name, root, part| {
            try project.files.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}/root.zig", .{name}), .text = root.items });
            try project.files.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}/part.zig", .{name}), .text = part.items });
        }
        try project.files.append(arena, .{ .path = "hub/root.zig", .text = hub.items });

        var i = project.decls.items.len;
        while (i != 0) {
            i -= 1;
            const decl = &project.decls.items[i];
            for (decl.needs) |need| project.decls.items[need].users.setUnion(decl.users);
        }
        return project;
    }

    fn functionName(arena: Allocator, module: usize, layer: usize) ![]const u8 {
        if (layer == shared_layer) return "step";
        return std.fmt.allocPrint(arena, "f_{d}_{d}", .{ module, layer });
    }

    fn add(project: *Coupled, path: []const u8, needs: []const usize) !usize {
        try project.decls.append(project.arena, .{ .path = path, .needs = try project.arena.dupe(usize, needs) });
        return project.decls.items.len - 1;
    }

    pub fn write(project: *const Coupled, repo: *TestRepo) !void {
        for (project.files.items) |file| try repo.write(file.path, file.text);
    }

    fn textOf(project: *const Coupled, path: []const u8) []const u8 {
        for (project.files.items) |file| {
            if (std.mem.eql(u8, file.path, path)) return file.text;
        }
        unreachable;
    }

    pub fn makeGraph(repo: *TestRepo, granularity: affected_tests.Granularity) !affected_tests.Graph {
        var graph: affected_tests.Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        errdefer graph.destroy();
        graph.granularity = granularity;
        inline for (module_names) |name| try graph.addTarget(name, name ++ "/root.zig");
        try graph.addModule("hub", "hub/root.zig");
        try graph.load();
        return graph;
    }

    fn digests(repo: *TestRepo, granularity: affected_tests.Granularity) ![module_count]Digest {
        var graph = try makeGraph(repo, granularity);
        defer graph.destroy();
        var cache: Cache = try .init(testing.allocator);
        defer cache.deinit();
        const plan = graph.makePlan(affected_tests.test_salt, &cache, false);
        var result: [module_count]Digest = undefined;
        for (&result, plan.slice()) |*digest, *item| {
            digest.* = item.digest;
            try testing.expectEqual(granularity, item.scope.granularity);
        }
        return result;
    }

    fn changed(before: *const [module_count]Digest, after: *const [module_count]Digest) Set {
        var result: Set = .empty;
        for (before, after, 0..) |*a, *b, i| result.setValue(i, !std.mem.eql(u8, a, b));
        return result;
    }
};

test "coupled modules: an edit runs the targets that reach it, and few others" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const project: Coupled = try .build(arena.allocator());
    var repo: TestRepo = try .init(&.{});
    defer repo.deinit();
    try project.write(&repo);
    const by_file = try Coupled.digests(&repo, .file);
    const by_decl = try Coupled.digests(&repo, .declaration);
    var truth_count: usize = 0;
    var file_count: usize = 0;
    var decl_count: usize = 0;
    for (project.decls.items, 0..) |*decl, id| {
        const text = project.textOf(decl.path);
        const old = try std.fmt.allocPrint(arena.allocator(), "{d}", .{10000 + id});
        const new = try std.fmt.allocPrint(arena.allocator(), "{d}", .{50000 + id});
        try testing.expectEqual(1, std.mem.count(u8, text, old));
        try repo.write(decl.path, try std.mem.replaceOwned(u8, arena.allocator(), text, old, new));
        const file_selected = Coupled.changed(&by_file, &try Coupled.digests(&repo, .file));
        const decl_selected = Coupled.changed(&by_decl, &try Coupled.digests(&repo, .declaration));
        try repo.write(decl.path, text);
        errdefer std.debug.print("declaration {d} in {s}\n", .{ id, decl.path });
        // No target that needs the edit is missed, and none is added that whole
        // files would not run.
        try testing.expect(decl.users.subsetOf(decl_selected));
        try testing.expect(decl_selected.subsetOf(file_selected));
        try testing.expectEqual(Coupled.module_count, file_selected.count());
        truth_count += decl.users.count();
        file_count += file_selected.count();
        decl_count += decl_selected.count();
    }
    try testing.expectEqual(by_decl, try Coupled.digests(&repo, .declaration));
    errdefer std.debug.print("{d} edits, targets: {d} needed, {d} by declaration, {d} by file\n", .{
        project.decls.items.len, truth_count, decl_count, file_count,
    });
    try testing.expect(decl_count * 2 < file_count);
    // Exact, so that a change of the selection does not go unnoticed.
    try testing.expectEqual(.{ 301, 234, 510, 3612 }, .{ project.decls.items.len, truth_count, decl_count, file_count });
}

/// One edit in a small project whose only target is `a/root.zig`. The other
/// files can be imported by path, or as the modules `b` and `c`.
pub const Case = struct {
    name: []const u8,
    root: []const u8,
    b: []const u8 = "",
    c: []const u8 = "",
    /// In all files, `OLD` stands for the text before the edit.
    old: []const u8,
    new: []const u8,
    runs: bool,
    /// The edit is an error in the file as such, however little of it is used.
    falls_back: bool = false,
    /// `a/more.zig`
    more: []const u8 = "",

    pub fn write(case: *const Case, arena: Allocator, repo: *TestRepo, is_edited: bool) !void {
        const text = if (is_edited) case.new else case.old;
        for ([_]TestRepo.File{ .{ "a/root.zig", case.root }, .{ "b/root.zig", case.b }, .{ "c/root.zig", case.c }, .{ "a/more.zig", case.more } }) |file| {
            try repo.write(file[0], try std.mem.replaceOwned(u8, arena, file[1], "OLD", text));
        }
    }
};

// Without a condition, the code behind it is an error of its own.
const bad = "if (true) @compileError(\"analyzed\");";
const bad_value = "if (true) @compileError(\"analyzed\") else 1";

/// `OLD` is where the compiler looks in the cases that run, and where it does
/// not look in the others.
pub const cases = [_]Case{
    .{
        .name = "a function that is called",
        .root = "const b = @import(\"b\"); test { try b.f(); }",
        .b = "pub fn f() !void { OLD } pub fn g() void {}",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a function that is not called",
        .root = "const b = @import(\"b\"); test { try b.f(); }",
        .b = "pub fn f() !void {} pub fn g() void { OLD }",
        .old = "",
        .new = bad,
        .runs = false,
    },
    .{
        .name = "a constant behind an alias of an alias",
        .root = "const x = @import(\"b\").inner; const y = x; test { _ = y.value; }",
        .b = "pub const inner = @import(\"c\");",
        .c = "pub const value: u8 = OLD; pub const other: u8 = 1;",
        .old = "1",
        .new = bad_value,
        .runs = true,
    },
    .{
        .name = "a sibling behind a local alias",
        .root = "test { const b = @import(\"b\"); _ = b.f(); }",
        .b = "pub fn f() void {} pub fn g() void { OLD }",
        .old = "",
        .new = bad,
        .runs = false,
    },
    .{
        .name = "std looks for format",
        .root = "const T = @import(\"b\").T; test { var buffer: [9]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{T{}}); }",
        .b = "pub const T = struct { x: u8 = 0, pub fn format(_: T, _: *@import(\"std\").Io.Writer) !void { OLD } };",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "std looks for jsonStringify on a value made elsewhere",
        .root = "const b = @import(\"b\"); test { var buffer: [9]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{@import(\"std\").json.fmt(b.make(), .{})}); }",
        .b = "const T = struct { pub fn jsonStringify(_: T, w: anytype) !void { OLD try w.write(1); } }; pub fn make() T { return .{}; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a context without fields for a hash map",
        .root = "const std = @import(\"std\"); const Context = struct { pub fn hash(_: Context, k: u32) u64 { OLD return k; } pub fn eql(_: Context, a: u32, b: u32) bool { return a == b; } };" ++
            "test { var map: std.HashMapUnmanaged(u32, void, Context, 80) = .empty; defer map.deinit(std.testing.allocator); try map.put(std.testing.allocator, 1, {}); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "std looks for format on an enum value",
        .root = "const b = @import(\"b\"); test { var buffer: [9]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{b.E.one}); }",
        .b = "pub const E = enum { one, pub fn format(_: E, _: *@import(\"std\").Io.Writer) !void { OLD } };",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a list of declarations",
        .root = "const std = @import(\"std\"); const b = @import(\"b\"); test { inline for (comptime std.meta.declarations(b)) |name| _ = &@field(b, name); }",
        .b = "pub fn f() void {} pub const g: u8 = OLD;",
        .old = "1",
        .new = bad_value,
        .runs = true,
    },
    .{
        .name = "a new declaration in a list of declarations",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(@typeInfo(b).@\"struct\".decl_names.len == 1); }",
        .b = "pub fn f() void {} OLD",
        .old = "",
        .new = "pub fn g() void {}",
        .runs = true,
    },
    .{
        .name = "refAllDecls",
        .root = "pub fn f() void { OLD } test { @import(\"std\").testing.refAllDecls(@This()); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "refAllDecls does not enter what it finds",
        .root = "const std = @import(\"std\"); pub const b = @import(\"b\"); test { std.testing.refAllDecls(@This()); }",
        .b = "pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = false,
    },
    .{
        .name = "a function that is only called refAllDecls",
        .root = "const testing = struct { fn refAllDecls(T: type) void { inline for (@typeInfo(T).@\"struct\".decl_names) |name| _ = @field(T, name).f(); } }; const all = struct { pub const b = @import(\"b\"); }; test { testing.refAllDecls(all); }",
        .b = "pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "@hasDecl of a new declaration",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(!@hasDecl(b, \"g\")); }",
        .b = "OLD",
        .old = "",
        .new = "pub fn g() void {}",
        .runs = true,
    },
    .{
        .name = "@field with a joined name",
        .root = "const b = @import(\"b\"); test { @field(b, \"a\" ++ \"b\")(); }",
        .b = "pub fn ab() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "@field with a joined name of a private declaration",
        .root = "fn ab() void { OLD } fn call(comptime name: []const u8) void { @field(@This(), name)(); } test { call(\"a\" ++ \"b\"); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "@field with the tag of an enum in an inline prong",
        .root = "const b = @import(\"b\"); const E = enum { f, g }; test { var e: E = .g; _ = &e; switch (e) { inline else => |tag| @field(b, @tagName(tag))() } }",
        .b = "pub fn f() void {} pub fn g() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "@This() handed on",
        .root = "const b = @import(\"b\"); pub fn f() void { OLD } test { b.call(@This()); }",
        .b = "pub fn call(T: type) void { @field(T, \"f\")(); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a namespace handed on in a tuple",
        .root = "const b = @import(\"b\"); const c = @import(\"c\"); test { b.call(.{c}); }",
        .b = "pub fn call(comptime all: anytype) void { inline for (all) |T| { inline for (@typeInfo(T).@\"struct\".decl_names) |name| _ = &@field(T, name); } }",
        .c = "pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a namespace returned by a function",
        .root = "const b = @import(\"b\"); test { b.get().f(); }",
        .b = "const c = @import(\"c\"); pub fn get() type { return c; }",
        .c = "pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "an export of a file that is only discarded",
        .root = "test { _ = @import(\"b\"); }",
        .b = "export fn exported() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "@export in a comptime block",
        .root = "test { _ = @import(\"b\"); }",
        .b = "fn f() callconv(.c) void { OLD } comptime { @export(&f, .{ .name = \"exported_f\" }); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "an extern function changes its type",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(@TypeOf(b.abs) == fn (c_int) callconv(.c) c_int); }",
        .b = "pub extern fn abs(OLD) c_int;",
        .old = "c_int",
        .new = "c_long",
        .runs = true,
    },
    .{
        .name = "the value of a threadlocal variable",
        .root = "const b = @import(\"b\"); test { try b.check(); }",
        .b = "threadlocal var x: u8 = start(); fn start() u8 { return OLD; } pub fn check() !void { if (x != 1) return error.Wrong; }",
        .old = "1",
        .new = "2",
        .runs = true,
    },
    .{
        .name = "a comptime block of a container in a function",
        .root = "const b = @import(\"b\"); test { _ = b.Box(u8){}; }",
        .b = "pub fn Box(T: type) type { return struct { x: ?T = null, comptime { OLD } }; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a method of a generic type",
        .root = "const b = @import(\"b\"); test { var x: b.Box(u8) = .{}; x.f(); }",
        .b = "pub fn Box(T: type) type { return struct { x: ?T = null, const Self = @This(); pub fn f(_: *Self) void { OLD } }; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a private method called by its neighbor",
        .root = "const b = @import(\"b\"); test { b.T.f(.{}); }",
        .b = "pub const T = struct { pub fn f(t: T) void { t.g(); } fn g(_: T) void { OLD } };",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a declaration literal",
        .root = "const b = @import(\"b\"); test { const x: b.T = .start; _ = x; }",
        .b = "pub const T = struct { x: u8, pub const start: T = .{ .x = OLD }; };",
        .old = "1",
        .new = bad_value,
        .runs = true,
    },
    .{
        .name = "the type of a field",
        .root = "const b = @import(\"b\"); test { _ = @sizeOf(b.T); }",
        .b = "pub const T = struct { x: Inner, const Inner = [OLD]u8; };",
        .old = "1",
        .new = bad_value,
        .runs = true,
    },
    .{
        .name = "a declaration test",
        .root = "fn f() void { OLD } test f { f(); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a new test",
        .root = "test {} OLD",
        .old = "",
        .new = "test { return error.Fails; }",
        .runs = true,
    },
    .{
        .name = "a test of a file that is only discarded",
        .root = "test { _ = @import(\"more.zig\"); }",
        .more = "OLD",
        .old = "",
        .new = "test { return error.Fails; }",
        .runs = true,
    },
    .{
        .name = "a test behind an import that nobody uses",
        .root = "const more = @import(\"more.zig\"); test {}",
        .more = "OLD",
        .old = "",
        .new = "test { return error.Fails; }",
        .runs = false,
    },
    .{
        .name = "a test of another module",
        .root = "const b = @import(\"b\"); test { b.f(); }",
        .b = "pub fn f() void {} test { OLD }",
        .old = "",
        .new = bad,
        .runs = false,
    },
    .{
        .name = "a test in a container that nobody uses",
        .root = "const Unused = struct { test { OLD } }; test {}",
        .old = "",
        .new = bad,
        .runs = false,
    },
    .{
        .name = "the line of @src()",
        .root = "fn unused() void {}OLD\ntest { try @import(\"std\").testing.expect(@src().line == 2); }",
        .old = "",
        .new = "\n",
        .runs = true,
    },
    .{
        .name = "the line of @src() in a function of another file",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(b.line() == 2); }",
        .b = "// OLD\npub fn line() u32 { return @src().line; }",
        .old = "",
        .new = "\n",
        .runs = true,
    },
    .{
        .name = "a comment",
        .root = "// OLD\n/// OLD\nfn f() void {} test { f(); // OLD\n}",
        .old = "",
        .new = "changed",
        .runs = false,
    },
    .{
        .name = "a line of a multiline string",
        .root = "test { try @import(\"std\").testing.expectEqualStrings(\"a //\", \n\\\\a //OLD\n); }",
        .old = "",
        .new = " b",
        .runs = true,
    },
    .{
        .name = "an unused local where nobody looks",
        .root = "const b = @import(\"b\"); test { b.f(); }",
        .b = "pub fn f() void {} pub fn g() void { OLD }",
        .old = "",
        .new = "const unused = 1;",
        .runs = true,
        .falls_back = true,
    },
    .{
        .name = "a syntax error where nobody looks",
        .root = "const b = @import(\"b\"); test { b.f(); }",
        .b = "pub fn f() void {} pub fn g() void { OLD }",
        .old = "",
        .new = "usingnamespace b;",
        .runs = true,
        .falls_back = true,
    },
    .{
        .name = "an import of a missing file where nobody looks",
        .root = "const b = @import(\"b\"); test { b.f(); }",
        .b = "pub fn f() void {} pub fn g() void { OLD }",
        .old = "",
        .new = "_ = @import(\"missing.zig\");",
        .runs = true,
    },
    .{
        .name = "a file of another module imported by path where nobody looks",
        .root = "const b = @import(\"b\"); const c = @import(\"c\"); test { b.f(); c.f(); }",
        .b = "pub fn f() void {} pub fn g() void { OLD }",
        .c = "pub fn f() void {}",
        .old = "",
        .new = "_ = @import(\"../c/root.zig\");",
        .runs = true,
    },
    .{
        .name = "a name that a new inner declaration makes ambiguous",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(b.T.get() == 1); }",
        .b = "pub const T = struct { pub fn get() u8 { return x.value; } OLD }; const x = struct { const value = 1; };",
        .old = "",
        .new = "const x = struct { const value = 2; };",
        .runs = true,
        .falls_back = true,
    },
    .{
        .name = "a new private declaration that nobody names",
        .root = "const b = @import(\"b\"); test { b.f(); }",
        .b = "pub fn f() void {} OLD",
        .old = "",
        .new = "fn g() void {}",
        .runs = false,
    },
    .{
        .name = "a quoted name",
        .root = "const b = @import(\"b\"); test { b.@\"two words\"(); b.@\"\\x66\"(); }",
        .b = "pub fn @\"two words\"() void {} pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a local alias with a quoted name",
        .root = "const b = @import(\"b\"); test { const @\"x\" = @import(\"c\"); b.all(x); }",
        .b = "pub fn all(T: type) void { inline for (@typeInfo(T).@\"struct\".decl_names) |name| _ = &@field(T, name); }",
        .c = "pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a function behind a struct field",
        .root = "const b = @import(\"b\"); test { b.table.run(); }",
        .b = "const Table = struct { run: *const fn () void }; pub const table: Table = .{ .run = f }; fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "an embedded file",
        .root = "test { try @import(\"std\").testing.expectEqualStrings(\"pub fn f() void {}\", @embedFile(\"root_text.zig\")); } const unused = \"OLD\";",
        .old = "",
        .new = "x",
        .runs = false,
    },
    .{
        .name = "a namespace as the default of a type parameter",
        .root = "const b = @import(\"b\"); test { b.use(.{}); }",
        .b = "const Options = struct { comptime T: type = @import(\"c\") }; pub fn use(comptime o: Options) void { @field(o.T, \"f\" ++ \"\")(); }",
        .c = "pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "the same function name in a container of the same project",
        .root = "const b = @import(\"b\"); const c = @import(\"c\"); test { c.other(); any(b); } fn any(x: anytype) void { x.f(); }",
        .b = "pub fn f() void { OLD }",
        .c = "pub fn other() void {}",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "an array of function pointers",
        .root = "const b = @import(\"b\"); test { for (b.all) |f| f(); }",
        .b = "pub const all = [_]*const fn () void{ one, two }; fn one() void {} fn two() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "the names of a struct literal pick declarations",
        .root = "const b = @import(\"b\"); test { b.call(.{ .f = 1 }); }",
        .b = "fn f() void { OLD } pub fn call(x: anytype) void { inline for (@typeInfo(@TypeOf(x)).@\"struct\".field_names) |name| @field(@This(), name)(); }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "an instance of an unnamed type",
        .root = "const b = @import(\"b\"); test { var buffer: [9]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{b.x}); }",
        .b = "pub const x: struct { a: u8 = 0, pub fn format(_: @This(), _: *@import(\"std\").Io.Writer) !void { OLD } } = .{};",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a computed name in a file with an unnamed type in a field",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(@field(b, \"ans\" ++ \"wer\") == 1); }",
        .b = "nested: struct {} = .{}, pub const answer = OLD;",
        .old = "1",
        .new = "2",
        .runs = true,
    },
    .{
        .name = "std looks for format on a field of a file",
        .root = "const b = @import(\"b\"); test { var buffer: [9]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{b.make().inner}); }",
        .b = "inner: struct { a: u8 = 0, pub fn format(_: @This(), _: *@import(\"std\").Io.Writer) !void { OLD } } = .{}, pub fn make() @This() { return .{}; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "std looks for jsonStringify in a file as a struct",
        .root = "const b = @import(\"b\"); test { var buffer: [99]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{@import(\"std\").json.fmt(b.make(), .{})}); }",
        .b = "inner: struct { a: u8 = 0, pub fn jsonStringify(_: @This(), w: anytype) !void { OLD try w.write(1); } } = .{}, pub fn make() @This() { return .{}; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "std looks for hash and eql on a field of a file",
        .root = "const std = @import(\"std\"); const b = @import(\"b\"); test { var map: std.HashMapUnmanaged(u32, void, @FieldType(b, \"context\"), 80) = .empty; defer map.deinit(std.testing.allocator); try map.put(std.testing.allocator, 1, {}); try map.put(std.testing.allocator, 1, {}); }",
        .b = "context: struct { pub fn hash(_: @This(), k: u32) u64 { return k; } pub fn eql(_: @This(), a: u32, b: u32) bool { OLD return a == b; } } = .{},",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a type that is the default of a field of a file",
        .root = "const b = @import(\"b\"); test { @field((b{}).T, \"f\" ++ \"\")(); }",
        .b = "comptime T: type = struct { pub fn f() void { OLD } },",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a private function in the type of a field that nobody names",
        .root = "const b = @import(\"b\"); test { _ = b{}; }",
        .b = "inner: struct { a: u8 = 0, fn dead() void { OLD } } = .{},",
        .old = "",
        .new = bad,
        .runs = false,
    },
    .{
        .name = "a test in a container in a function",
        .root = "const b = @import(\"b\"); fn f() void { _ = struct { a: u8 = 0, test { OLD } }{}; } test { f(); b.g(); }",
        .b = "pub fn g() void {}",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a function handed to another one",
        .root = "const b = @import(\"b\"); test { b.call(b.f); }",
        .b = "pub fn call(g: anytype) void { g(); } pub fn f() void { OLD }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a generic function behind an alias",
        .root = "const b = @import(\"b\"); const Make = b.Make; test { const T = Make(u8); T.f(); }",
        .b = "pub fn Make(T: type) type { return struct { pub fn f() void { OLD _ = T; } }; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "the type of a callee in a comptime check",
        .root = "const b = @import(\"b\"); test { _ = @typeInfo(@TypeOf(b.f)); }",
        .b = "pub fn f() b.T { return undefined; } const b = @This(); pub const T = [OLD]u8;",
        .old = "1",
        .new = bad_value,
        .runs = true,
    },
    .{
        .name = "a tagged union that lets out its tag",
        .root = "const b = @import(\"b\"); test { var buffer: [9]u8 = undefined; _ = try @import(\"std\").fmt.bufPrint(&buffer, \"{f}\", .{b.U.one}); }",
        .b = "pub const U = union(E) { one, two: u8 }; const E = enum { one, two, pub fn format(_: E, _: *@import(\"std\").Io.Writer) !void { OLD } };",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a context for a map behind a chain of names",
        .root = "const b = @import(\"b\"); const std = @import(\"std\"); const Map = std.hash_map.HashMapUnmanaged; test { var map: Map(u8, u8, b.Context, 80) = .empty; defer map.deinit(std.testing.allocator); try map.put(std.testing.allocator, 1, 1); }",
        .b = "pub const Context = struct { pub fn hash(_: Context, _: u8) u64 { OLD return 1; } pub fn eql(_: Context, _: u8, _: u8) bool { return true; } };",
        .old = "",
        .new = bad,
        .runs = true,
    },
    .{
        .name = "a private declaration that becomes public",
        .root = "const b = @import(\"b\"); test { try @import(\"std\").testing.expect(!@hasDecl(b, \"f\")); }",
        .b = "OLD fn f() void {}",
        .old = "",
        .new = "pub",
        .runs = true,
    },
    .{
        .name = "a method through a captured payload",
        .root = "const b = @import(\"b\"); test { switch (b.make()) { inline else => |x| x.f() } }",
        .b = "const T = struct { pub fn f(_: T) void { OLD } }; pub fn make() union(enum) { t: T } { return .{ .t = .{} }; }",
        .old = "",
        .new = bad,
        .runs = true,
    },
};

pub const embedded_text = "pub fn f() void {}";

fn caseDigest(repo: *TestRepo) !affected_tests.Item {
    var graph: affected_tests.Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
    defer graph.destroy();
    try graph.addTarget("a", "a/root.zig");
    try graph.addModule("b", "b/root.zig");
    try graph.addModule("c", "c/root.zig");
    try graph.load();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    var item = graph.makePlan(affected_tests.test_salt, &cache, false).items[0];
    // These belong to the graph.
    item.scope.path = "";
    item.scope.widened_path = "";
    return item;
}

test "every way to reach a declaration" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var is_wrong = false;
    for (&cases) |*case| {
        var repo: TestRepo = try .init(&.{.{ "a/root_text.zig", embedded_text }});
        defer repo.deinit();
        try case.write(arena.allocator(), &repo, false);
        const before = try caseDigest(&repo);
        if (before.scope.granularity != .declaration) {
            std.debug.print("falls back: {s}: {t}\n", .{ case.name, before.scope.reason.? });
            is_wrong = true;
        }
        try case.write(arena.allocator(), &repo, true);
        const after = try caseDigest(&repo);
        if (case.falls_back != (after.scope.granularity == .file)) {
            std.debug.print("does not test the closure: {s}\n", .{case.name});
            is_wrong = true;
        }
        if (case.runs != std.mem.eql(u8, &before.digest, &after.digest)) continue;
        std.debug.print("wrong for: {s}\n", .{case.name});
        is_wrong = true;
    }
    try testing.expect(!is_wrong);
}

test "files that only dead code embeds are left out" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "test { _ = @embedFile(\"live.txt\"); } fn dead(n: []const u8) void { _ = @embedFile(\"dead.txt\"); _ = @embedFile(n); }" },
        .{ "a/live.txt", "1" },
        .{ "a/dead.txt", "1" },
        .{ "b/root.zig", "" },
        .{ "c/root.zig", "" },
    });
    defer repo.deinit();
    const before = try caseDigest(&repo);
    try testing.expectEqual(0, before.unresolved_count);
    try testing.expectEqual(2, before.file_count);
    try repo.write("a/dead.txt", "2");
    try testing.expectEqual(before.digest, (try caseDigest(&repo)).digest);
    try repo.write("a/live.txt", "2");
    try testing.expect(!std.mem.eql(u8, &before.digest, &(try caseDigest(&repo)).digest));
    // A computed path in live code still prevents every skip, as does an import
    // without a mapping anywhere: its file cannot be checked.
    try repo.write("a/root.zig", "test { _ = @embedFile(\"live\" ++ \".txt\"); }");
    try testing.expectEqual(1, (try caseDigest(&repo)).unresolved_count);
    try repo.write("a/root.zig", "test {} fn dead() void { _ = @import(\"unknown\"); }");
    try testing.expectEqual(1, (try caseDigest(&repo)).unresolved_count);
}

test "names of embedded files that change places change the digest" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "test { _ = @embedFile(\"left\"); _ = @embedFile(\"right\"); }" },
        .{ "a/1.txt", "1" },
        .{ "a/2.txt", "2" },
    });
    defer repo.deinit();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    var digests: [2]Digest = undefined;
    for (&digests, [_][2][]const u8{ .{ "a/1.txt", "a/2.txt" }, .{ "a/2.txt", "a/1.txt" } }) |*digest, paths| {
        var graph: affected_tests.Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        defer graph.destroy();
        try graph.addTarget("a", "a/root.zig");
        try graph.addModule("left", paths[0]);
        try graph.addModule("right", paths[1]);
        try graph.load();
        const plan = graph.makePlan(affected_tests.test_salt, &cache, false);
        try testing.expectEqual(.declaration, plan.items[0].scope.granularity);
        digest.* = plan.items[0].digest;
    }
    try testing.expect(!std.mem.eql(u8, &digests[0], &digests[1]));
}

test "an imported .zon file counts as a whole" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const data: struct { x: u8 } = @import(\"data.zon\"); test { _ = data; }" },
        .{ "a/data.zon", ".{ .x = 1 }" },
        .{ "b/root.zig", "" },
        .{ "c/root.zig", "" },
    });
    defer repo.deinit();
    const before = try caseDigest(&repo);
    try repo.write("a/data.zon", ".{ .x = 2 }");
    try testing.expect(!std.mem.eql(u8, &before.digest, &(try caseDigest(&repo)).digest));
}

test "a file with an error makes the target fall back, and says which" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const x = @import(\"x.zig\"); test {}" },
        .{ "a/x.zig", "" },
        .{ "b/root.zig", "" },
        .{ "c/root.zig", "" },
    });
    defer repo.deinit();
    const Fallback = struct { []const u8, affected_tests.WideReason };
    for ([_]Fallback{
        .{ "fn f( void {}", .parse_error },
        .{ "fn f() void { const x = 1; }", .compile_error },
        .{ "const x = 1; const x = 2;", .compile_error },
        .{ "const x = " ++ @as([2000]u8, @splat('(')) ++ "1" ++ @as([2000]u8, @splat(')')) ++ ";", .too_large },
    }) |case| {
        try repo.write("a/x.zig", case[0]);
        var graph: affected_tests.Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        defer graph.destroy();
        try graph.addTarget("a", "a/root.zig");
        try graph.load();
        var cache: Cache = try .init(testing.allocator);
        defer cache.deinit();
        const plan = graph.makePlan(affected_tests.test_salt, &cache, false);
        const scope = &plan.items[0].scope;
        try testing.expectEqual(.file, scope.granularity);
        try testing.expectEqual(case[1], scope.reason);
        try testing.expectEqualStrings("a/x.zig", scope.path);
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try plan.writeText(&text.writer);
        try testing.expect(std.mem.indexOf(u8, text.written(), " scope=file why=") != null);
        try testing.expect(std.mem.indexOf(u8, text.written(), " at=a/x.zig\n") != null);
    }
}

test "planning survives a failing allocation with whole files" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const x = @import(\"x.zig\"); test { x.f(); }" },
        .{ "a/x.zig", "pub fn f() void {}" },
    });
    defer repo.deinit();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    var fallback_count: usize = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        var graph: affected_tests.Graph = try .create(failing.allocator(), testing.io, repo.tmp.dir);
        defer graph.destroy();
        try graph.addTarget("a", "a/root.zig");
        try graph.load();
        failing.fail_index = failing.alloc_index + index;
        const scope = graph.makePlan(affected_tests.test_salt, &cache, false).items[0].scope;
        if (scope.granularity == .declaration) break;
        try testing.expectEqual(.out_of_memory, scope.reason);
        // What was read in part is not trusted later, when there is memory again.
        failing.fail_index = std.math.maxInt(usize);
        const later = graph.makePlan(affected_tests.test_salt, &cache, false).items[0].scope;
        try testing.expectEqual(.out_of_memory, later.reason);
        fallback_count += 1;
    }
    try testing.expect(fallback_count > 10);
}
