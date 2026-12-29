//! The lockfile `effects.lock.zon`, in the format of `--emit-effects`: which effects
//! each function has. Nothing here performs I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_path = "effects.lock.zon";
/// Largest lockfile read.
pub const MAX_LOCKFILE_BYTES: usize = 64 * 1024 * 1024;

/// The names and their order are those of the compiler.
pub const Effect = enum {
    alloc,
    io_stream,
    fs,
    net,
    clock,
    rand,
    proc,
    sync,
    env,
    extern_call,
    indirect_call,
    assembly,
    mutable_global,
    @"volatile",
    atomic,
    recursion,
};

pub const EffectSet = std.EnumSet(Effect);

pub const Function = struct {
    name: []const u8,
    effects: []const Effect,

    fn set(self: *const Function) EffectSet {
        return .initMany(self.effects);
    }

    fn lessThan(_: void, a: Function, b: Function) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub const Lockfile = struct {
    version: u32,
    /// Their order means nothing, so they are sorted in place.
    functions: []Function,
};

/// Parses and validates a lockfile. What is wrong with it goes to `log`.
pub fn parse(gpa: Allocator, arena: Allocator, source: [:0]const u8, path: []const u8, log: *Io.Writer) !Lockfile {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const raw = std.zon.parse.fromSlice(Lockfile, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            // Only some of them end with a line break.
            const text = try arena.print("{f}", .{diagnostics.fmt(path)});
            try log.print("{s}\n", .{std.mem.trimEnd(u8, text, "\n")});
            return error.InvalidLockfile;
        },
    };
    if (raw.version != 1) {
        try log.print("{s}: version {d} is not known; expected 1\n", .{ path, raw.version });
        return error.InvalidLockfile;
    }
    const functions = raw.functions;
    sort(functions);
    for (functions, 0..) |function, i| {
        if (function.name.len == 0) {
            try log.print("{s}: a function has no name\n", .{path});
            return error.InvalidLockfile;
        }
        if (i > 0 and std.mem.eql(u8, functions[i - 1].name, function.name)) {
            try log.print("{s}: {s}: listed twice\n", .{ path, function.name });
            return error.InvalidLockfile;
        }
    }
    return raw;
}

fn sort(functions: []Function) void {
    std.mem.sortUnstable(Function, functions, {}, Function.lessThan);
}

/// Writes the same text for the same effects, as `zig fmt` would have it.
pub fn writeCanonical(out: *Io.Writer, lockfile: Lockfile) !void {
    sort(lockfile.functions);
    try out.print(".{{\n    .version = {d},\n    .functions = .{{", .{lockfile.version});
    for (lockfile.functions) |*function| {
        try out.print("\n        .{{ .name = \"{f}\", .effects = .{{", .{std.zig.fmtString(function.name)});
        const effects = function.set();
        const space = if (effects.count() > 1) " " else "";
        var separator: []const u8 = space;
        var iterator = effects.iterator();
        while (iterator.next()) |effect| : (separator = ", ") {
            try out.print("{s}.{f}", .{ separator, std.zig.fmtId(@tagName(effect)) });
        }
        try out.print("{s}}} }},", .{space});
    }
    try out.writeAll(if (lockfile.functions.len == 0) "},\n}\n" else "\n    },\n}\n");
}

pub const DiffOptions = struct {
    /// Report every difference, also functions and effects that are gone.
    strict: bool = false,
    /// Report new functions that have effects.
    deny_new_effects: bool = false,
};

pub const Finding = struct {
    kind: enum { effects_added, effects_removed, function_added, function_removed },
    function: []const u8,
    /// The effects that were added or removed, or all those of the function.
    effects: EffectSet,

    pub fn write(self: *const Finding, out: *Io.Writer) Io.Writer.Error!void {
        try out.print("{s}: {s}", .{ self.function, switch (self.kind) {
            .effects_added => "added effects",
            .effects_removed => "removed effects",
            .function_added => "new function",
            .function_removed => "removed function",
        } });
        var separator: []const u8 = ": ";
        var iterator = self.effects.iterator();
        while (iterator.next()) |effect| : (separator = ", ") try out.print("{s}{t}", .{ separator, effect });
        try out.writeByte('\n');
    }
};

/// What `actual` has that `baseline` does not allow, in order of name.
pub fn diff(arena: Allocator, baseline: Lockfile, actual: Lockfile, opts: DiffOptions) ![]const Finding {
    const old = baseline.functions;
    const new = actual.functions;
    sort(old);
    sort(new);
    var findings: std.ArrayList(Finding) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len or j < new.len) {
        const order: std.math.Order = if (i == old.len) .gt else if (j == new.len) .lt else std.mem.order(u8, old[i].name, new[j].name);
        switch (order) {
            .lt => {
                if (opts.strict) try findings.append(arena, .{ .kind = .function_removed, .function = old[i].name, .effects = old[i].set() });
                i += 1;
            },
            .gt => {
                const effects = new[j].set();
                if (opts.strict or (opts.deny_new_effects and effects.count() > 0)) {
                    try findings.append(arena, .{ .kind = .function_added, .function = new[j].name, .effects = effects });
                }
                j += 1;
            },
            .eq => {
                const added = new[j].set().differenceWith(old[i].set());
                const removed = old[i].set().differenceWith(new[j].set());
                if (added.count() > 0) try findings.append(arena, .{ .kind = .effects_added, .function = new[j].name, .effects = added });
                if (opts.strict and removed.count() > 0) {
                    try findings.append(arena, .{ .kind = .effects_removed, .function = new[j].name, .effects = removed });
                }
                i += 1;
                j += 1;
            },
        }
    }
    return findings.items;
}

const testing = std.testing;

fn expectInvalid(expected: []const u8, source: [:0]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    try testing.expectError(error.InvalidLockfile, parse(testing.allocator, arena_state.allocator(), source, "a.zon", &log.writer));
    try testing.expect(std.mem.find(u8, log.written(), expected) != null);
}

test "a lockfile that cannot be held to is an error" {
    try expectInvalid("version 2", ".{ .version = 2, .functions = .{} }");
    try expectInvalid("a.zon", ".{ .version = 1 }");
    try expectInvalid("m.f: listed twice", ".{ .version = 1, .functions = .{ .{ .name = \"m.f\", .effects = .{} }, .{ .name = \"m.g\", .effects = .{} }, .{ .name = \"m.f\", .effects = .{.fs} } } }");
    try expectInvalid("no name", ".{ .version = 1, .functions = .{.{ .name = \"\", .effects = .{} }} }");
    try expectInvalid("a.zon:1:", ".{ .version = 1, .functions = .{.{ .name = \"f\", .effects = .{.magic} }} }");
}

test "the same effects give the same text, which parses again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const canonical =
        \\.{
        \\    .version = 1,
        \\    .functions = .{
        \\        .{ .name = "mod.\"q\\", .effects = .{.recursion} },
        \\        .{ .name = "mod.bar", .effects = .{ .alloc, .net, .@"volatile" } },
        \\        .{ .name = "mod.foo", .effects = .{} },
        \\    },
        \\}
        \\
    ;
    var functions = [_]Function{
        .{ .name = "mod.foo", .effects = &.{} },
        .{ .name = "mod.bar", .effects = &.{ .@"volatile", .net, .alloc, .net } },
        .{ .name = "mod.\"q\\", .effects = &.{.recursion} },
    };
    const shuffled: Lockfile = .{ .version = 1, .functions = &functions };
    var log: Io.Writer.Discarding = .init(&.{});
    for ([_]Lockfile{ shuffled, try parse(testing.allocator, arena, canonical, "a.zon", &log.writer) }) |lockfile| {
        var out: Io.Writer.Allocating = .init(arena);
        try writeCanonical(&out.writer, lockfile);
        try testing.expectEqualStrings(canonical, out.written());
    }
    var empty: Io.Writer.Allocating = .init(arena);
    try writeCanonical(&empty.writer, .{ .version = 1, .functions = &.{} });
    try testing.expectEqualStrings(".{\n    .version = 1,\n    .functions = .{},\n}\n", empty.written());
}

fn expectDiff(expected: []const u8, baseline: []const Function, actual: []const Function, opts: DiffOptions) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    const old: Lockfile = .{ .version = 1, .functions = try arena.dupe(Function, baseline) };
    const new: Lockfile = .{ .version = 1, .functions = try arena.dupe(Function, actual) };
    const findings = try diff(arena, old, new, opts);
    for (findings) |*finding| try finding.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "effects may shrink, and grow only with a finding" {
    const old: []const Function = &.{ .{ .name = "b", .effects = &.{ .fs, .net } }, .{ .name = "a", .effects = &.{} } };
    const shrunk: []const Function = &.{.{ .name = "b", .effects = &.{.net} }};
    const grown: []const Function = &.{
        .{ .name = "a", .effects = &.{ .net, .alloc } },
        .{ .name = "b", .effects = &.{ .net, .fs } },
        .{ .name = "c", .effects = &.{} },
        .{ .name = "d", .effects = &.{.clock} },
    };
    try expectDiff("", old, old, .{ .strict = true, .deny_new_effects = true });
    try expectDiff("", old, shrunk, .{ .deny_new_effects = true });
    try expectDiff("a: added effects: alloc, net\n", old, grown, .{});
    try expectDiff("a: added effects: alloc, net\nd: new function: clock\n", old, grown, .{ .deny_new_effects = true });
    try expectDiff("a: added effects: alloc, net\nc: new function\nd: new function: clock\n", old, grown, .{ .strict = true });
    try expectDiff("a: removed function\nb: removed effects: fs\n", old, shrunk, .{ .strict = true });
}
