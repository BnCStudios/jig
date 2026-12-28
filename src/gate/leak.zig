//! Decides whether negative fixtures prove a boundary.
//!
//! A boundary is a set of compiler settings under which a module cannot reach
//! something. Two settings do that, and neither is a sandbox:
//!
//! - The target. Every module can import `std`, so no module graph keeps it away
//!   from the file system. On `pure_target` there is no operating system behind
//!   `std`, though: `std.Io.Dir.cwd`, `std.Io.Threaded`, `std.process.Environ` and
//!   `std.posix.system` do not compile once they are used. A freestanding target of
//!   another architecture is weaker, because `std.os.linux` still has raw system
//!   calls there.
//! - The module graph. An import that the settings leave out cannot be imported.
//!
//! Not caught:
//!
//! - Code that nothing uses. Zig does not analyze it, so an unused import or an
//!   unused function never fails. A fixture has to use what it reaches for, and a
//!   control only vouches for what it uses.
//! - What the caller hands over. A function that takes a `std.Io` can connect and
//!   read with it, which is the point of passing it.
//! - `extern` functions and inline assembly. A declaration without a definition
//!   compiles, and only linking or running it would tell.
//! - `if (builtin.os.tag == ...)`. Code for another target is not analyzed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Message = @import("reply.zig").Message;

/// Where `std` has neither an operating system nor raw system calls.
pub const pure_target = "wasm32-freestanding";
/// Stands for the machine that runs the check.
pub const native_target = "native";

/// Shortest text that can be expected, in bytes. Together with `MIN_WORDS`, it
/// keeps out texts that nearly every error contains.
pub const MIN_EXPECT_BYTES: usize = 12;
pub const MIN_WORDS: usize = 2;
pub const MAX_CASES: usize = 1024;
/// Most errors printed for one case.
const MAX_SHOWN: usize = 10;

pub const Import = struct { name: []const u8, path: []const u8 };

pub const Case = struct {
    name: []const u8,
    /// Root file of the fixture.
    path: []const u8,
    /// Part of the message of one error, without its place and without `error:`.
    expect: []const u8,
};

/// The control and the cases share all settings, so that the control shows that
/// nothing but the forbidden use makes a case fail.
pub const Boundary = struct {
    name: []const u8,
    target: []const u8 = pure_target,
    imports: []const Import = &.{},
    /// Root file of the same module without the forbidden use. It must compile.
    control: []const u8,
    cases: []const Case,
};

/// Says why the boundaries prove nothing, or null.
pub fn validate(arena: Allocator, boundaries: []const Boundary) Allocator.Error!?[]const u8 {
    if (boundaries.len == 0) return "there is no boundary to check";
    var total: usize = 0;
    for (boundaries, 0..) |*boundary, index| {
        if (boundary.name.len == 0) return "a boundary has no name";
        for (boundaries[0..index]) |*other| {
            if (std.mem.eql(u8, other.name, boundary.name)) return try arena.print("two boundaries are called {s}", .{boundary.name});
        }
        if (boundary.target.len == 0) return try arena.print("{s}: the target is empty", .{boundary.name});
        if (boundary.control.len == 0) return try arena.print("{s}: there is no control, so any broken setup would pass", .{boundary.name});
        if (boundary.cases.len == 0) return try arena.print("{s}: there is no case", .{boundary.name});
        total += boundary.cases.len;
        if (total > MAX_CASES) return try arena.print("more than {d} cases", .{MAX_CASES});
        for (boundary.imports, 0..) |import, i| {
            if (!isImportName(import.name) or import.path.len == 0) return try arena.print("{s}: '{s}' cannot be imported", .{ boundary.name, import.name });
            for (boundary.imports[0..i]) |other| {
                if (std.mem.eql(u8, other.name, import.name)) return try arena.print("{s}: two imports are called {s}", .{ boundary.name, import.name });
            }
        }
        for (boundary.cases, 0..) |*case, i| {
            if (case.name.len == 0 or case.path.len == 0) return try arena.print("{s}: a case has no name or no file", .{boundary.name});
            for (boundary.cases[0..i]) |*other| {
                if (std.mem.eql(u8, other.name, case.name)) return try arena.print("{s}: two cases are called {s}", .{ boundary.name, case.name });
            }
            if (!isSpecific(case.expect)) return try arena.print(
                "{s}: {s} expects '{s}', which could match any error; use {d} words and {d} bytes or more",
                .{ boundary.name, case.name, case.expect, MIN_WORDS, MIN_EXPECT_BYTES },
            );
        }
    }
    return null;
}

fn isImportName(name: []const u8) bool {
    for ([_][]const u8{ "", "root", "std", "builtin" }) |own| if (std.mem.eql(u8, name, own)) return false;
    return std.mem.findAny(u8, name, "=\x00") == null;
}

fn isSpecific(expect: []const u8) bool {
    if (std.mem.trim(u8, expect, &std.ascii.whitespace).len < MIN_EXPECT_BYTES) return false;
    var words: usize = 0;
    var it = std.mem.tokenizeAny(u8, expect, &std.ascii.whitespace);
    while (it.next()) |word| {
        for (word) |c| if (std.ascii.isAlphanumeric(c)) {
            words += 1;
            break;
        };
    }
    return words >= MIN_WORDS;
}

/// How one compilation ended.
pub const Attempt = union(enum) {
    compiled,
    /// At least one.
    errors: []const Message,
    /// The compiler did not get to an answer. Says why.
    broken: []const u8,
};

pub const Verdict = enum {
    /// What was wanted: the control compiled, or a case failed as expected.
    ok,
    /// The control does not compile, so its cases prove nothing.
    control_failed,
    /// A forbidden use compiles.
    leak,
    wrong_reason,
    /// No answer, which is never a pass.
    broken,
};

pub fn judgeControl(attempt: *const Attempt) Verdict {
    return switch (attempt.*) {
        .compiled => .ok,
        .errors => .control_failed,
        .broken => .broken,
    };
}

pub fn judgeCase(case: *const Case, attempt: *const Attempt) Verdict {
    return switch (attempt.*) {
        .compiled => .leak,
        .errors => |errors| if (find(errors, case.expect) != null) .ok else .wrong_reason,
        .broken => .broken,
    };
}

fn find(errors: []const Message, expect: []const u8) ?*const Message {
    for (errors) |*message| if (std.mem.find(u8, message.text, expect) != null) return message;
    return null;
}

pub fn writeControl(out: *Io.Writer, boundary: *const Boundary, attempt: *const Attempt) Io.Writer.Error!void {
    try out.print("{s} ({s})\n", .{ boundary.name, boundary.target });
    switch (attempt.*) {
        .compiled => try out.print("  ok      control: {s} compiles\n", .{boundary.control}),
        .errors => |errors| {
            try out.print("  FAILED  control: {s} does not compile, so {d} cases would prove nothing\n", .{ boundary.control, boundary.cases.len });
            try writeErrors(out, errors);
        },
        .broken => |reason| try writeBroken(out, "control", reason),
    }
}

pub fn writeCase(out: *Io.Writer, case: *const Case, attempt: *const Attempt) Io.Writer.Error!void {
    switch (attempt.*) {
        .compiled => try out.print("  LEAK    {s}: {s} compiles, but should fail with '{s}'\n", .{ case.name, case.path, case.expect }),
        .errors => |errors| if (find(errors, case.expect)) |message| {
            try out.print("  ok      {s}: ", .{case.name});
            try message.write(out);
        } else {
            try out.print("  WRONG   {s}: {s} should fail with '{s}', but fails with\n", .{ case.name, case.path, case.expect });
            try writeErrors(out, errors);
        },
        .broken => |reason| try writeBroken(out, case.name, reason),
    }
}

fn writeBroken(out: *Io.Writer, name: []const u8, reason: []const u8) Io.Writer.Error!void {
    try out.print("  ERROR   {s}: {s}\n", .{ name, std.mem.trimEnd(u8, reason, "\n") });
}

fn writeErrors(out: *Io.Writer, errors: []const Message) Io.Writer.Error!void {
    for (errors[0..@min(errors.len, MAX_SHOWN)]) |*message| {
        try out.writeAll("          ");
        try message.write(out);
    }
    if (errors.len > MAX_SHOWN) try out.print("          and {d} more\n", .{errors.len - MAX_SHOWN});
}

const testing = std.testing;
const good_case: Case = .{ .name = "a", .path = "a.zig", .expect = "has no member named 'AT'" };
const good: Boundary = .{ .name = "pure", .control = "control.zig", .cases = &.{good_case} };

test "a setup that would prove nothing is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try validate(arena, &.{good}));

    const Bad = struct { []const Boundary, []const u8 };
    for ([_]Bad{
        .{ &.{}, "no boundary" },
        .{ &.{ good, good }, "two boundaries" },
        .{ &.{.{ .name = "p", .control = "", .cases = good.cases }}, "no control" },
        .{ &.{.{ .name = "p", .control = "c", .cases = &.{} }}, "no case" },
        .{ &.{.{ .name = "p", .control = "c", .target = "", .cases = good.cases }}, "target" },
        .{ &.{.{ .name = "p", .control = "c", .cases = &.{ good_case, good_case } }}, "two cases" },
        .{ &.{.{ .name = "p", .control = "c", .cases = good.cases, .imports = &.{.{ .name = "std", .path = "s" }} }}, "'std'" },
        .{ &.{.{ .name = "p", .control = "c", .cases = good.cases, .imports = &.{ .{ .name = "x", .path = "s" }, .{ .name = "x", .path = "t" } } }}, "two imports" },
    }) |bad| {
        const problem = try validate(arena, bad[0]) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, problem, bad[1]) != null);
    }
    for ([_][]const u8{ "", "   ", "error", "error:", "error: ", "member", "a b", "unreachablexx", "' ' : . , ' ' '", "\n\n\n\n\n\n\n\n\n\n\n\n\n" }) |expect| {
        const problem = try validate(arena, &.{.{ .name = "p", .control = "c", .cases = &.{.{ .name = "a", .path = "a", .expect = expect }} }});
        try testing.expect(std.mem.find(u8, problem.?, "could match any error") != null);
    }
}

test "each way a compilation can end has its own verdict" {
    const expected: Message = .{ .text = "struct 'x' has no member named 'AT'" };
    const other: Message = .{ .text = "expected ';' after statement", .path = "has no member named 'AT'" };
    const Row = struct { Attempt, Verdict, Verdict };
    for ([_]Row{
        .{ .compiled, .ok, .leak },
        .{ .{ .errors = &.{ other, expected } }, .control_failed, .ok },
        .{ .{ .errors = &.{other} }, .control_failed, .wrong_reason },
        .{ .{ .broken = "has no member named 'AT'" }, .broken, .broken },
    }) |row| {
        try testing.expectEqual(row[1], judgeControl(&row[0]));
        try testing.expectEqual(row[2], judgeCase(&good_case, &row[0]));
    }
}
