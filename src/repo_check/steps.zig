//! Holds the `zig build <step>` commands of a document to the steps of `build.zig`.
//!
//! Both sides are read, and nothing runs. A build script can make up the name of a step
//! while it runs, or let a package add one, so a step that is not found is either
//! missing or unknown, and only the first is an error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const affected_tests = @import("../affected_tests.zig");
const static_check = @import("../static_check.zig");
const near_names = @import("../test_loop/near_names.zig");
const flow = @import("flow.zig");
const rules = @import("check.zig");

/// Steps that every build has.
const builtin_steps = [_][]const u8{ "install", "uninstall" };
/// Info strings of code blocks that hold commands.
const shells = [_][]const u8{ "sh", "bash", "zsh", "shell", "console", "shell-session" };
/// Options of `zig build` with the value in the next word.
const valued_options = [_][]const u8{
    "-p",                 "--prefix",      "--prefix-lib-dir", "--prefix-exe-dir",   "--prefix-include-dir", "--search-prefix",
    "--sysroot",          "--libc",        "--libc-runtimes",  "--glibc-runtimes",   "--system",             "--cache-dir",
    "--global-cache-dir", "--zig-lib-dir", "--build-runner",   "--pkg-dir",          "--fork",               "--maxrss",
    "--test-timeout",     "--color",       "--error-style",    "--multiline-errors", "--summary",            "--debounce",
    "--debug-target",     "--debug-log",   "--error-limit",
};
/// Commands in quotes in a command, as in `sh -c "zig build test"`.
const MAX_QUOTING: usize = 2;

pub const Command = struct {
    path: []const u8,
    line: usize,
    step: []const u8,
};

/// Appends the steps that `text`, a Markdown file, has in inline code and in code blocks
/// for a shell. Placeholders are left out, and so are commands for another directory.
pub fn collectCommands(arena: Allocator, path: []const u8, text: []const u8, commands: *std.ArrayList(Command)) Allocator.Error!void {
    var lines: rules.Lines = .init(text);
    var fence: ?[]const u8 = null;
    var is_shell = false;
    var block: Shell = undefined;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const run = rules.fenceOf(line);
        if (fence) |open| {
            if (run.len >= open.len and run[0] == open[0] and run.len == line.len) {
                fence = null;
            } else if (is_shell) try block.scan(lines.number, line, 0);
            continue;
        }
        if (run.len > 0) {
            fence = run;
            var info = std.mem.tokenizeAny(u8, line[run.len..], " \t{,");
            is_shell = isAnyOf(info.next() orelse "", &shells);
            block = .{ .arena = arena, .path = path, .commands = commands };
            continue;
        }
        var i: usize = 0;
        while (i < line.len) switch (line[i]) {
            '\\' => i += 2,
            '`' => {
                const start = std.mem.findNonePos(u8, line, i, "`") orelse line.len;
                const end = rules.endOfCode(line, i);
                if (end > start) {
                    var span: Shell = .{ .arena = arena, .path = path, .commands = commands };
                    try span.scan(lines.number, line[start .. end - (start - i)], 0);
                }
                i = end;
            },
            else => i += 1,
        };
    }
}

fn isAnyOf(word: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, word, item)) return true;
    return false;
}

/// Reads commands well enough to find the words that are steps.
const Shell = struct {
    arena: Allocator,
    path: []const u8,
    commands: *std.ArrayList(Command),
    state: enum { outside, zig, arguments, value } = .outside,
    /// Subshells around the current word.
    subshells: usize = 0,
    /// How many there were at a `cd`. Until the last of them ends, builds are not of the root.
    elsewhere: ?usize = null,
    /// How many commands there were before this `zig build`.
    first: usize = 0,

    fn assertInvariants(self: *const Shell) void {
        std.debug.assert(self.first <= self.commands.items.len);
    }

    fn scan(self: *Shell, number: usize, line: []const u8, depth: usize) Allocator.Error!void {
        defer self.assertInvariants();
        var i: usize = 0;
        while (nextWord(line, &i)) |word| {
            if (word[0] == '#') break;
            if (std.mem.eql(u8, word, "\\") and i == line.len) return;
            if (self.state == .outside) if (std.mem.findAny(u8, word, "\"'")) |open| {
                const end = std.mem.findScalarLast(u8, word, word[open]).?;
                var inner = self.*;
                if (end > open and depth < MAX_QUOTING) try inner.scan(number, word[open + 1 .. end], depth + 1);
                continue;
            };
            if (word[0] == '(' or word[0] == ')') {
                self.state = .outside;
                if (word[0] == '(') self.subshells += 1 else self.subshells -|= 1;
                if (self.elsewhere) |level| if (level > self.subshells) {
                    self.elsewhere = null;
                };
                continue;
            }
            const end = endOfWord(word);
            const is_redirect = end < word.len and (word[end] == '>' or word[end] == '<') and std.mem.findNone(u8, word[0..end], "0123456789") == null;
            if (!is_redirect) try self.take(number, try self.unquoted(word[0..end]));
            if (end < word.len) {
                self.state = .outside;
                i -= word.len - end - 1;
            }
        }
        self.state = .outside;
    }

    fn take(self: *Shell, number: usize, word: []const u8) Allocator.Error!void {
        switch (self.state) {
            .outside, .zig => {
                if (self.state == .zig and std.mem.eql(u8, word, "build") and self.elsewhere == null) {
                    self.state = .arguments;
                    self.first = self.commands.items.len;
                    return;
                }
                if (self.elsewhere == null and isAnyOf(word, &.{ "cd", "pushd" })) self.elsewhere = self.subshells;
                self.state = if (std.mem.eql(u8, std.fs.path.basenamePosix(word), "zig")) .zig else .outside;
            },
            .value => self.state = .arguments,
            .arguments => if (std.mem.eql(u8, word, "--")) {
                self.state = .outside;
            } else if (std.mem.startsWith(u8, word, "--build-file")) {
                self.commands.shrinkRetainingCapacity(self.first);
                self.state = .outside;
            } else if (isAnyOf(word, &valued_options)) {
                self.state = .value;
            } else if (isStep(word)) {
                try self.commands.append(self.arena, .{ .path = self.path, .line = number, .step = try self.arena.dupe(u8, word) });
            },
        }
    }

    /// Where the first operator outside of quotes is, or the end of `word`.
    fn endOfWord(word: []const u8) usize {
        var at: usize = 0;
        while (at < word.len) : (at += 1) switch (word[at]) {
            ';', '|', '&', '<', '>' => return at,
            '"', '\'' => at = std.mem.findScalarPos(u8, word, at + 1, word[at]) orelse at,
            else => {},
        };
        return at;
    }

    /// `word` as the shell passes it on, without its quotes.
    fn unquoted(self: *const Shell, word: []const u8) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        while (at < word.len) : (at += 1) {
            const close = if (word[at] == '"' or word[at] == '\'') std.mem.findScalarPos(u8, word, at + 1, word[at]) else null;
            try text.appendSlice(self.arena, word[if (close == null) at else at + 1 .. close orelse at + 1]);
            at = close orelse at;
        }
        return text.items;
    }

    /// Splits at spaces that are not in quotes, and around the `(` and `)` of a subshell.
    /// A quote that does not end is a letter, and so is a `(` within a name.
    fn nextWord(line: []const u8, i: *usize) ?[]const u8 {
        const start = std.mem.findNonePos(u8, line, i.*, " \t") orelse return null;
        var at = start;
        var open: usize = 0;
        while (at < line.len) : (at += 1) switch (line[at]) {
            ' ', '\t' => break,
            '(', ')' => |byte| if (at == start) {
                at += 1;
                break;
            } else if (byte == '(' and (std.ascii.isAlphanumeric(line[at - 1]) or std.mem.findScalar(u8, "-_", line[at - 1]) != null)) {
                open += 1;
            } else if (byte == ')' and open > 0) {
                open -= 1;
            } else break,
            '"', '\'' => at = std.mem.findScalarPos(u8, line, at + 1, line[at]) orelse at,
            else => {},
        };
        i.* = at;
        return line[start..at];
    }
};

/// Whether `word` can be the name of a step, and not an option or a placeholder such as
/// `<step>`, `$STEP`, `STEP`, `test-*` or `...`. A space was in quotes.
fn isStep(word: []const u8) bool {
    if (word.len == 0 or !(std.ascii.isAlphanumeric(word[0]) or word[0] == '_')) return false;
    if (std.mem.endsWith(u8, word, "...")) return false;
    var has_lower = false;
    for (word) |byte| switch (byte) {
        'a'...'z', '0'...'9' => has_lower = true,
        'A'...'Z', '_', '-', '.', ':', '/', '+', ' ' => {},
        else => return false,
    };
    return has_lower;
}

/// What the build scripts of a repo say about the names of steps.
pub const Steps = struct {
    arena: Allocator,
    scripts: std.ArrayList(flow.Script) = .empty,
    /// What the names of steps can be, with holes, after `resolve`.
    names: std.ArrayList([]const u8) = .empty,
    /// The same for calls of a `step` that may be of something other than a build.
    doubtful: std.ArrayList([]const u8) = .empty,
    /// Whether another package or a file that is not read can add steps.
    is_open: bool = false,

    pub const Verdict = enum { found, missing, unknown };

    fn assertInvariants(self: *const Steps) void {
        std.debug.assert(self.names.items.len + self.doubtful.items.len == 0 or self.scripts.items.len > 0);
    }

    /// Reads one build script. Appends the paths of the files that it imports.
    pub fn addScript(self: *Steps, path: []const u8, bytes: []const u8, imports: *std.ArrayList([]const u8)) Allocator.Error!void {
        defer self.assertInvariants();
        const source = try self.arena.dupeSentinel(u8, bytes, 0);
        try self.addImports(path, source, imports);
        const tree = switch (try static_check.parseBounded(self.arena, source, .zig)) {
            .tree => |tree| tree,
            .refused => {
                self.is_open = true;
                return;
            },
        };
        if (tree.errors.len > 0) {
            self.is_open = true;
            return;
        }
        for (tree.tokens.items(.tag), 0..) |tag, i| {
            if (tag == .identifier and std.mem.eql(u8, tree.tokenSlice(@intCast(i)), "lazyImport")) self.is_open = true;
        }
        try self.scripts.append(self.arena, try .init(self.arena, try self.arena.dupe(u8, path), tree));
    }

    fn addImports(self: *Steps, path: []const u8, source: [:0]const u8, imports: *std.ArrayList([]const u8)) Allocator.Error!void {
        var references: affected_tests.ReferenceIterator = .init(source);
        while (references.next() catch {
            self.is_open = true;
            return;
        }) |reference| {
            if (reference.kind != .import or isAnyOf(reference.text, &.{ "std", "builtin" })) continue;
            if (std.mem.endsWith(u8, reference.text, ".zon")) continue;
            if (!std.mem.endsWith(u8, reference.text, ".zig")) {
                self.is_open = true;
                continue;
            }
            var buffer: [affected_tests.MAX_PATH_BYTES]u8 = undefined;
            const target = affected_tests.resolvePath(&buffer, std.fs.path.dirnamePosix(path) orelse "", reference.text) catch {
                self.is_open = true;
                continue;
            };
            try imports.append(self.arena, try self.arena.dupe(u8, target));
        }
    }

    /// Follows the name of every step, after the last script was added. The name comes
    /// before the description in `b.step(..)` and in `std.Build.step(b, ..)`, which can
    /// have another name.
    pub fn resolve(self: *Steps) Allocator.Error!void {
        defer self.assertInvariants();
        var names: flow.Flow = .{ .arena = self.arena, .scripts = self.scripts.items };
        for (self.scripts.items) |*script| {
            var calls = script.calls.iterator();
            while (calls.next()) |entry| {
                const tree = &script.tree;
                var buffer: [1]std.zig.Ast.Node.Index = undefined;
                const call = tree.fullCall(&buffer, entry.value_ptr.*).?;
                const params = call.ast.params;
                if (params.len != 2 and params.len != 3) continue;
                const list = switch (names.stepOwner(.{ .script = script, .node = call.ast.fn_expr })) {
                    .build => &self.names,
                    .unclear => &self.doubtful,
                    .other => continue,
                };
                try list.appendSlice(self.arena, try names.texts(.{ .script = script, .node = params[params.len - 2] }));
            }
        }
    }

    pub fn find(self: *const Steps, step: []const u8) Verdict {
        if (isAnyOf(step, &builtin_steps)) return .found;
        var is_open = self.is_open;
        for (self.names.items) |name| switch (match(name, step)) {
            .found => return .found,
            .unknown => is_open = true,
            .missing => {},
        };
        for (self.doubtful.items) |name| is_open = is_open or match(name, step) != .missing;
        return if (is_open) .unknown else .missing;
    }

    /// Whether `step` is `name`. Unknown when that depends on what fills its holes.
    fn match(name: []const u8, step: []const u8) Verdict {
        var parts = std.mem.splitScalar(u8, name, flow.HOLE);
        const head = parts.first();
        if (head.len == name.len) return if (std.mem.eql(u8, name, step)) .found else .missing;
        var rest = std.mem.cutPrefix(u8, step, head) orelse return .missing;
        while (parts.next()) |part| {
            if (parts.peek() == null) return if (std.mem.endsWith(u8, rest, part)) .unknown else .missing;
            const at = std.mem.find(u8, rest, part) orelse return .missing;
            rest = rest[at + part.len ..];
        }
        unreachable;
    }

    /// The names that `step` may have been meant to be. Names with holes are none.
    pub fn nearest(self: *const Steps, step: []const u8) near_names.Nearest {
        var near: near_names.Nearest = .{ .wanted = step, .extent = .whole };
        for (self.names.items) |name| if (std.mem.findScalar(u8, name, flow.HOLE) == null) near.add(name);
        return near;
    }
};

const testing = std.testing;

fn expectCommands(wanted: []const []const u8, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var commands: std.ArrayList(Command) = .empty;
    try collectCommands(arena_state.allocator(), "README.md", text, &commands);
    errdefer {
        std.debug.print("in: {s}\n", .{text});
        for (commands.items) |command| std.debug.print("{d}: {s}\n", .{ command.line, command.step });
    }
    try testing.expectEqual(wanted.len, commands.items.len);
    for (wanted, commands.items) |want, have| try testing.expectEqualStrings(want, have.step);
}

test "steps are read from inline code and from blocks for a shell" {
    try expectCommands(&.{ "a", "b", "c" }, "Run `zig build a`, ``zig build b`` or `FOO=1 ./zig build c --summary all`.");
    try expectCommands(&.{ "a", "b", "c", "d", "e", "f", "g" },
        \\```sh
        \\# zig build comment
        \\$ zig build a b -Dx=y -Dname="p q" -p out -j2 --color off c -- zig-arg
        \\jig-env run -- zig build d && zig build e; echo done
        \\sh -c "zig build f"
        \\zig build \
        \\  g 2>&1 | tee log
        \\```
    );
    try expectCommands(&.{}, "zig build prose\n```zig\nzig build a\n```\n```\nzig build output\n```\n~~~sh\nzig buildx a\nzig test build\n~~~\n");
}

test "a step in quotes is a step" {
    try expectCommands(&.{ "missing", "a", "b", "c-d", "e", "f" },
        \\```sh
        \\zig build "missing"
        \\zig build 'a' -p "out" "b";
        \\zig build "c"-d && sh -c "zig build 'e'" && zig build "f"
        \\```
    );
    try expectCommands(&.{}, "`zig build \"<step>\"` `zig build \"$STEP\"` `zig build -p \"out\"` `zig build \"-Dx=y\"` `zig build \"a;b\"`");
}

test "a step in quotes can have spaces" {
    try expectCommands(&.{ "no test", "p q", "a b", "c" },
        \\```sh
        \\zig build "no test"
        \\sh -c "zig build 'p q'" && zig build -Dx="y z" 'a b' c
        \\```
    );
    try expectStep(.missing, "no test", "b.step(\"test\", \"\");");
    try expectStep(.found, "no test", "b.step(\"no test\", \"\");");
}

test "a subshell ends with its directory" {
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "(cd sub && zig build subtask)\nzig build missing", &.{"missing"} },
        .{ "(cd sub && zig build subtask); zig build missing", &.{"missing"} },
        .{ "(cd sub && zig build subtask);zig build missing", &.{"missing"} },
        .{ "( cd sub; (zig build a); zig build b )\nzig build c", &.{"c"} },
        .{ "(\ncd sub\nzig build a\n)\nzig build b", &.{"b"} },
        .{ "((cd sub); zig build a)", &.{"a"} },
        .{ "x=$(cd sub && zig build a) zig build b", &.{"b"} },
        .{ "cd sub\n(zig build a)\nzig build b", &.{} },
        .{ "(zig build a); echo ')'; zig build b", &.{ "a", "b" } },
        .{ "zig build test-(unit|e2e)", &.{} },
    }) |case| {
        var buffer: [128]u8 = undefined;
        try expectCommands(case[1], try std.fmt.bufPrint(&buffer, "```sh\n{s}\n```", .{case[0]}));
    }
}

test "placeholders, options and other directories have no steps" {
    for ([_][]const u8{
        "zig build",          "zig build <step>",  "zig build <step> -Dx", "zig build [steps]",       "zig build $STEP",
        "zig build STEP",     "zig build ...",     "zig build test-*",     "zig build test-{name}",   "zig build --release=safe",
        "zig build -Da=true", "zig build --watch", "zig build -- a",       "cd x && zig build a",     "(cd x; zig build a)",
        "zig build # a",      "zig build -p out",  "zig build a...",       "zig build --summary all", "zig build a --build-file x/build.zig",
    }) |command| {
        var buffer: [128]u8 = undefined;
        try expectCommands(&.{}, try std.fmt.bufPrint(&buffer, "`{s}`", .{command}));
        try expectCommands(&.{}, try std.fmt.bufPrint(&buffer, "```sh\n{s}\n```", .{command}));
    }
    try expectCommands(&.{"b"}, "```sh\ncd x\nzig build a\n```\n```sh\nzig build b\n```\n");
}

fn expectStep(wanted: Steps.Verdict, step: []const u8, script: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var steps: Steps = .{ .arena = arena };
    var imports: std.ArrayList([]const u8) = .empty;
    const is_file = std.mem.find(u8, script, "fn ") != null;
    try steps.addScript("build.zig", if (is_file) script else try arena.print("fn build(b: *std.Build) void {{\n{s}\n}}", .{script}), &imports);
    try steps.resolve();
    errdefer std.debug.print("{s} in: {s}\n", .{ step, script });
    try testing.expectEqual(wanted, steps.find(step));
}

test "a step is found by its literal, and not by other text" {
    const script =
        \\// b.step("comment", "");
        \\const text = "b.step(\"quoted\", ...)";
        \\const exe = b.addExecutable(.{ .name = "app" });
        \\b.step("run", "Run app").dependOn(&exe.step);
        \\
    ;
    for ([_][]const u8{ "run", "install", "uninstall" }) |step| try expectStep(.found, step, script);
    for ([_][]const u8{ "help", "comment", "quoted", "app", "Run", "nonexistent-step" }) |step| try expectStep(.missing, step, script);
}

const StepCase = struct { []const u8, []const u8, Steps.Verdict };

test "a step is found through constants, fields, parameters and loops" {
    const options = "const O = struct { step_name: []const u8 = \"one\" }; fn add(b: *B, o: O) void { b.step(o.step_name, \"\"); } ";
    for ([_]StepCase{
        .{ "const name = if (x) \"one\" else \"two\"; _ = b.step(name, \"\");", "two", .found },
        .{ "const name = \"one\"; const other = \"two\"; _ = b.step(name, \"\");", "two", .missing },
        .{ "var name: []const u8 = \"one\"; name = pick(); _ = b.step(name, \"\");", "one", .found },
        .{ "var name: []const u8 = \"one\"; name = pick(); _ = b.step(name, \"\");", "two", .unknown },
        .{ "const names = struct { const own = \"one\"; }; b.step(names.own, \"\");", "one", .found },
        .{ options ++ "fn f(b: *B) void { add(b, .{}); }", "one", .found },
        .{ options ++ "fn f(b: *B) void { add(b, .{ .step_name = \"two\" }); }", "two", .found },
        .{ options ++ "fn f(b: *B) void { add(b, .{ .step_name = \"two\" }); }", "one", .missing },
        .{ options ++ "fn f(b: *B) void { add(b, .{}); lib(.{ .step_name = \"two\" }); }", "two", .missing },
        .{ options ++ "fn f(b: *B, o: O) void { add(b, o); } fn g(b: *B) void { f(b, .{}); }", "one", .found },
        .{ "b.step(options.step_name, \"\"); lib(.{ .step_name = \"one\" });", "one", .unknown },
        .{ "for (.{ \"one\", \"two\" }) |name| { _ = b.step(name, \"\"); }", "two", .found },
        .{ "for (.{ \"one\", \"two\" }) |name| { _ = b.step(name, \"\"); }", "three", .missing },
        .{ "for (.{ .{ .n = \"one\", .m = \"two\" } }) |t| b.step(t.n, \"\");", "one", .found },
        .{ "for (.{ .{ .n = \"one\", .m = \"two\" } }) |t| b.step(t.n, \"\");", "two", .missing },
        .{ "const dep = @import(\"dep\"); dep.addSteps(b); b.step(\"one\", \"\");", "two", .unknown },
        .{ "const dep = b.lazyImport(@This(), \"dep\"); b.step(\"one\", \"\");", "two", .unknown },
        .{ "const std = @import(\"std\"); const zon = @import(\"build.zig.zon\"); b.step(\"one\", \"\");", "two", .missing },
        .{ "b.step(\"one\", \"\"); const broken = ;", "two", .unknown },
    }) |case| try expectStep(case[2], case[1], case[0]);
}

test "only a text that flows into the name of a step is one" {
    const add = "fn add(b: *std.Build, name: []const u8) void { b.step(name, \"text\"); } ";
    for ([_]StepCase{
        .{ add ++ "fn f(b: *std.Build) void { add(b, \"one\"); x(.{ .name = \"app\" }); }", "one", .found },
        .{ add ++ "fn f(b: *std.Build) void { add(b, \"one\"); x(.{ .name = \"app\" }); }", "app", .missing },
        .{ add ++ "fn f(b: *std.Build) void { add(b, \"one\"); x(.{ .name = \"app\" }); }", "text", .missing },
        .{ add ++ "fn f(b: *std.Build) void { add(b, other()); x(.{ .name = \"app\" }); }", "app", .unknown },
        .{ add ++ "fn f(b: *std.Build) void { each(b, add); x(.{ .name = \"app\" }); }", "app", .unknown },
        .{ add ++ "fn f(b: *std.Build) void { add(b, \"one\"); b.add(b, \"app\"); }", "app", .missing },
        .{ "fn add(b: *B, name: []const u8) void { b.step(name, \"\"); add(b, name); } fn f(b: *B) void { add(b, \"one\"); }", "one", .found },
        .{ "fn add(b: *B, name: []const u8) void { b.step(name, \"\"); add(b, name); } fn f(b: *B) void { add(b, \"one\"); }", "two", .unknown },
        .{ "for (names()) |name| b.step(name, \"\"); x(\"app\");", "app", .unknown },
        .{ "if (find()) |name| b.step(name, \"\"); x(\"app\");", "app", .unknown },
    }) |case| try expectStep(case[2], case[1], case[0]);
}

test "joined texts are one name, and one that a run makes up is unknown" {
    for ([_]StepCase{
        .{ "b.step(\"test-\" ++ \"unit\", \"\");", "test-unit", .found },
        .{ "b.step(\"test-\" ++ \"unit\", \"\");", "test-", .missing },
        .{ "b.step(\"test-\" ++ \"unit\", \"\");", "unit", .missing },
        .{ "const kind = if (x) \"unit\" else \"e2e\"; b.step(\"test-\" ++ kind ++ \"-all\", \"\");", "test-e2e-all", .found },
        .{ "b.step(\"test-\" ++ pick(), \"\");", "test-x", .unknown },
        .{ "b.step(\"test-\" ++ pick(), \"\");", "run-x", .missing },
        .{ "b.step(b.fmt(\"test-{s}\", .{name}), \"\");", "test-x", .unknown },
        .{ "b.step(b.fmt(\"test-{s}\", .{name}), \"\");", "run-x", .missing },
        .{ "b.step(b.fmt(\"test\", .{}), \"\");", "test", .found },
        .{ "const name = b.fmt(\"{s}-test-{d}\", .{ a, c }); b.step(name, \"\");", "x-test-3", .unknown },
        .{ "const name = b.fmt(\"{s}-test-{d}\", .{ a, c }); b.step(name, \"\");", "x-run-3", .missing },
        .{ "const name = b.fmt(\"{s}-{s}\", .{ a, c }); b.step(name, \"\");", "x-y", .unknown },
        .{ "b.step(try std.fmt.allocPrint(a, \"test-{s}\", .{name}), \"\");", "app", .unknown },
        .{ "b.step(std.fmt.allocPrint(a, \"test-{s}\", .{name}) catch unreachable, \"\");", "app", .missing },
    }) |case| try expectStep(case[2], case[1], case[0]);
}

test "only the step function of a build adds steps" {
    const plan = "const Plan = struct { fn step(a: []const u8, d: []const u8) void { _ = a; _ = d; } fn init() Plan { return .{}; } }; ";
    for ([_]StepCase{
        .{ plan ++ "fn build(b: *std.Build) void { Plan.step(\"phantom\", \"desc\"); b.step(\"real\", \"\"); }", "phantom", .missing },
        .{ plan ++ "fn build(b: *std.Build) void { Plan.step(\"phantom\", \"desc\"); b.step(\"real\", \"\"); }", "real", .found },
        .{ plan ++ "fn f() void { const b: Plan = .{}; b.step(\"phantom\", \"\"); }", "phantom", .missing },
        .{ plan ++ "fn f() void { const b = Plan{}; b.step(\"phantom\", \"\"); }", "phantom", .missing },
        .{ plan ++ "fn f(b: *const Plan) void { b.step(\"phantom\", \"\"); }", "phantom", .missing },
        .{ plan ++ "fn f() void { const p = Plan.init(); p.step(\"phantom\", \"\"); }", "phantom", .unknown },
        .{ plan ++ "const add = Plan.step; fn f() void { add(\"phantom\", \"\"); }", "phantom", .missing },
        .{ "fn step(a: T, d: T) void {} fn f() void { step(\"phantom\", \"\"); }", "phantom", .missing },
        .{ "const addStep = std.Build.step; _ = addStep(b, \"actual\", \"run\");", "actual", .found },
        .{ "const addStep = std.Build.step; _ = addStep(b, \"actual\", \"run\");", "run", .missing },
        .{ "const std = @import(\"std\"); const Build = std.Build; const add = Build.step; const again = add; fn f(b: *Build) void { again(b, \"one\", \"\"); b.step(\"two\", \"\"); }", "one", .found },
        .{ "const Build = @import(\"std\").Build; fn f(owner: *Build) void { owner.step(\"one\", \"\"); }", "one", .found },
        .{ "fn f(owner: ?*std.Build) void { owner.?.step(\"one\", \"\"); }", "one", .found },
        .{ "const same = b; same.step(\"one\", \"\");", "one", .found },
        .{ "self.b.step(\"one\", \"\");", "one", .found },
        .{ "options.owner.step(\"one\", \"\");", "one", .unknown },
        .{ "options.owner.step(\"one\", \"\");", "two", .missing },
        .{ "fn f() void { x.step(\"one\", \"\"); } const x = y.z; const y = x.z;", "one", .unknown },
    }) |case| try expectStep(case[2], case[1], case[0]);
}

test "fields of one element are joined with each other only" {
    const pairs = "const kinds = .{ .{ .a = \"test\", .b = \"unit\" }, .{ .a = \"bench\", .b = \"speed\" } }; ";
    const loop = pairs ++ "for (kinds) |t| b.step(t.a ++ \"-\" ++ t.b, \"\");";
    const names = pairs ++ "for (kinds) |t| { const left = t.a ++ \"-\"; const right = t.b; b.step(left ++ right, \"\"); }";
    const lists = "for (.{ \"test\", \"bench\" }, .{ \"unit\", \"speed\" }) |x, y| b.step(x ++ \"-\" ++ y, \"\");";
    const calls = "fn add(b: *std.Build, x: T, y: T) void { b.step(x ++ \"-\" ++ y, \"\"); } fn f(b: *std.Build) void { add(b, \"test\", \"unit\"); add(b, \"bench\", \"speed\"); }";
    const nested = pairs ++ "fn add(b: *std.Build, o: T) void { b.step(o.a ++ \"-\" ++ o.b, \"\"); } fn f(b: *std.Build) void { for (kinds) |t| add(b, t); }";
    for ([_][]const u8{ loop, names, lists, calls, nested }) |script| {
        for ([_][]const u8{ "test-unit", "bench-speed" }) |step| try expectStep(.found, step, script);
        for ([_][]const u8{ "test-speed", "bench-unit" }) |step| try expectStep(.missing, step, script);
    }
    const branch = "const kind = if (x) \"a\" else \"b\"; b.step(kind ++ \"-\" ++ kind, \"\");";
    try expectStep(.found, "b-b", branch);
    try expectStep(.missing, "a-b", branch);
    const apart = "for (.{ \"a\", \"b\" }) |x| for (.{ \"c\", \"d\" }) |y| b.step(x ++ y, \"\");";
    for ([_][]const u8{ "ac", "ad", "bc", "bd" }) |step| try expectStep(.found, step, apart);
}

test "names are followed from one script into another" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var steps: Steps = .{ .arena = arena_state.allocator() };
    var imports: std.ArrayList([]const u8) = .empty;
    try steps.addScript("build.zig",
        \\const helper = @import("tools/helper.zig");
        \\const other = @import("other.zig");
        \\fn build(b: *std.Build) void {
        \\    helper.add(b, .{ .title = "app" });
        \\    helper.addNamed(b, helper.lint);
        \\    other.addNamed(b, "elsewhere");
        \\}
    , &imports);
    try steps.addScript("tools/helper.zig",
        \\pub const lint = "lint";
        \\pub const Options = struct { title: []const u8, step_name: []const u8 = "check" };
        \\pub fn add(b: *std.Build, options: Options) void { b.step(options.step_name, options.title); }
        \\pub fn addNamed(b: *std.Build, name: []const u8) void { std.Build.step(b, name, ""); }
    , &imports);
    try steps.addScript("other.zig", "pub fn addNamed(b: *std.Build, name: []const u8) void { b.addNamed(name); }", &imports);
    try steps.resolve();
    for ([_][]const u8{ "check", "lint" }) |step| try testing.expectEqual(.found, steps.find(step));
    for ([_][]const u8{ "app", "elsewhere", "title" }) |step| try testing.expectEqual(.missing, steps.find(step));
}
