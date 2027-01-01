//! Runs one test command in several optimization modes and compares what comes out.
//!
//! Undefined behavior often shows as a difference between a safe and a fast build. The
//! command gets the mode as an argument, runs once for each mode, one after the other,
//! and its exit status, standard output and standard error are held to those of the
//! first mode. Only names that have to differ are made equal, see `Command.normalize`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const failure_record = @import("failure_record.zig");
const runner = @import("runner.zig");
const Term = std.process.Child.Term;

/// Most output of one run, for each stream. More of it cannot be compared.
pub const MAX_OUTPUT_BYTES: usize = 16 * 1024 * 1024;
/// Longest part of a line shown for a difference.
pub const MAX_SHOWN_BYTES: usize = 240;
/// Trailing output shown when every mode fails in the same way.
const MAX_FAILURE_BYTES: usize = 4096;
/// For each mode. It has to compile first, which takes long with optimization.
pub const DEFAULT_TIMEOUT_MS: u32 = 10 * 60 * 1000;
pub const placeholder = "{optimize}";

pub const Mode = enum { Debug, ReleaseSafe, ReleaseFast };
pub const modes = std.enums.values(Mode);

pub const Options = struct {
    argv: []const []const u8,
    dir: Io.Dir = .cwd(),
    environ: ?*const std.process.Environ.Map = null,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    interrupt: ?*const std.atomic.Value(bool) = null,
};

pub const CommandError = error{
    /// The command says already how to optimize.
    ModeAlreadySet,
    /// It is no `zig test`, `zig run` or `zig build`, and has no `{optimize}`.
    NoPlaceForMode,
};

/// The command for one mode.
pub const Command = struct {
    argv: []const []const u8,
    /// Arguments that differ between the modes, and what stands for them.
    aliases: []const [2][]const u8,

    /// `cache` is a directory of this mode alone. `zig build` prints nothing for a test
    /// that passed before, so with a common cache an old pass would look like a difference.
    pub fn init(arena: Allocator, argv: []const []const u8, mode: Mode, cache: []const u8) (Allocator.Error || CommandError)!Command {
        var own: std.ArrayList([]const u8) = .empty;
        var aliases: std.ArrayList([2][]const u8) = .empty;
        const end = runtimeStart(argv);
        const has_place = for (argv[0..end]) |arg| {
            if (std.mem.find(u8, arg, placeholder) != null) break true;
        } else false;
        if (has_place) {
            for (argv[0..end]) |arg| {
                const filled = try std.mem.replaceOwned(u8, arena, arg, placeholder, @tagName(mode));
                if (!std.mem.eql(u8, arg, filled)) try aliases.append(arena, .{ filled, arg });
                try own.append(arena, filled);
            }
            try own.appendSlice(arena, argv[end..]);
            return .{ .argv = own.items, .aliases = aliases.items };
        }

        const is_zig = argv.len > 1 and std.mem.eql(u8, std.fs.path.basename(argv[0]), "zig");
        if (!is_zig) return error.NoPlaceForMode;
        const is_build = std.mem.eql(u8, argv[1], "build");
        if (!is_build and !std.mem.eql(u8, argv[1], "test") and !std.mem.eql(u8, argv[1], "run")) return error.NoPlaceForMode;
        const taken: []const []const u8 = if (is_build) &.{ "-Doptimize", "-Drelease", "--release" } else &.{"-O"};
        for (argv[2..end]) |arg| for (taken) |prefix| {
            if (std.mem.startsWith(u8, arg, prefix) and !std.mem.eql(u8, arg, "-ObjC")) return error.ModeAlreadySet;
        };

        const flag = try std.mem.concat(arena, u8, &.{ if (is_build) "-Doptimize=" else "-O", @tagName(mode) });
        try own.appendSlice(arena, &.{ argv[0], argv[1], flag });
        try aliases.append(arena, .{ flag, if (is_build) "-Doptimize=" ++ placeholder else "-O" ++ placeholder });
        if (is_build) {
            if (!has(argv[2..end], "--seed=")) try own.append(arena, "--seed=0");
            if (!has(argv[2..end], "--cache-dir")) {
                try own.appendSlice(arena, &.{ "--cache-dir", cache });
                try aliases.append(arena, .{ nameOf(cache), "{cache}" });
            }
        }
        try own.appendSlice(arena, argv[2..]);
        return .{ .argv = own.items, .aliases = aliases.items };
    }

    /// Where the arguments start that `zig` passes on to the program: at the first `--`
    /// after it. A `--` of a wrapper before it, or of a command without it, is no such place.
    fn runtimeStart(argv: []const []const u8) usize {
        const zig = zigIndex(argv) orelse return argv.len;
        return for (argv[zig..], zig..) |arg, index| {
            if (std.mem.eql(u8, arg, "--")) break index;
        } else argv.len;
    }

    /// The end of the path, since `zig build` prints it relative to where it runs.
    fn nameOf(cache: []const u8) []const u8 {
        const parent = std.fs.path.dirname(cache) orelse return cache;
        const above = std.fs.path.dirname(parent) orelse return cache;
        return std.mem.trimStart(u8, cache[above.len..], std.fs.path.sep_str);
    }

    fn has(argv: []const []const u8, prefix: []const u8) bool {
        return for (argv) |arg| {
            if (std.mem.startsWith(u8, arg, prefix)) break true;
        } else false;
    }

    /// `text` without what differs in any case: the arguments of the mode, the hash in
    /// `o/<hash>`, where the compiler keeps a binary, and the value of `--seed=0x`.
    fn normalize(self: *const Command, arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        var named = text;
        for (self.aliases) |alias| named = try replaceWhole(arena, named, alias[0], alias[1]);
        var out: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        while (at < named.len) {
            const rest = named[at..];
            const prefix: []const u8, const least: usize, const name: []const u8 = if (std.mem.startsWith(u8, rest, "/o/"))
                .{ "/o/", 32, "{hash}" }
            else if (std.mem.startsWith(u8, rest, "--seed=0x"))
                .{ "--seed=0x", 1, "{seed}" }
            else {
                try out.append(arena, rest[0]);
                at += 1;
                continue;
            };
            var end = prefix.len;
            while (end < rest.len and std.ascii.isHex(rest[end])) end += 1;
            try out.appendSlice(arena, prefix);
            try out.appendSlice(arena, if (end - prefix.len >= least) name else rest[prefix.len..end]);
            at += end;
        }
        return out.items;
    }
};

/// A program that runs the command in its arguments.
const Wrapper = struct {
    name: []const u8,
    /// Options that take the next argument as their value.
    short: []const u8 = "",
    long: []const []const u8 = &.{},
    /// Arguments between the options and the command.
    operands: usize = 0,
    /// The command starts after the first `--`, and only there.
    needs_dashes: bool = false,

    const all = [_]Wrapper{
        .{ .name = "env", .short = "uCaP", .long = &.{ "--unset", "--chdir", "--argv0" } },
        .{ .name = "nice", .short = "n", .long = &.{"--adjustment"} },
        .{ .name = "nohup" },
        .{ .name = "setsid" },
        .{ .name = "time", .short = "fo", .long = &.{ "--format", "--output" } },
        .{ .name = "timeout", .short = "ks", .long = &.{ "--kill-after", "--signal" }, .operands = 1 },
        .{ .name = "stdbuf", .short = "ioe", .long = &.{ "--input", "--output", "--error" } },
        .{ .name = "ionice", .short = "cn", .long = &.{ "--class", "--classdata" } },
        .{ .name = "taskset", .operands = 1 },
        .{ .name = "jig", .needs_dashes = true },
    };

    fn find(program: []const u8) ?*const Wrapper {
        return for (&all) |*wrapper| {
            if (std.mem.eql(u8, std.fs.path.basename(program), wrapper.name)) break wrapper;
        } else null;
    }

    /// Where the command starts in `args`, which follow the name of the wrapper, after any
    /// `NAME=value` for `env`. Can be past their end.
    fn commandStart(self: *const Wrapper, args: []const []const u8) usize {
        var at: usize = 0;
        while (at < args.len) : (at += 1) {
            const arg = args[at];
            if (std.mem.eql(u8, arg, "--")) {
                at += 1;
                break;
            }
            if (self.needs_dashes) continue;
            if (!std.mem.startsWith(u8, arg, "-")) break;
            if (self.takesNext(arg)) at += 1;
        }
        at += self.operands;
        while (at < args.len and std.mem.findScalar(u8, args[at], '=') != null) at += 1;
        return at;
    }

    /// The value can also be in the same argument, as in `-n5`.
    fn takesNext(self: *const Wrapper, option: []const u8) bool {
        if (std.mem.startsWith(u8, option, "--")) return for (self.long) |name| {
            if (std.mem.eql(u8, option, name)) break true;
        } else false;
        const first = std.mem.findAny(u8, option, self.short) orelse return false;
        return first + 1 == option.len;
    }
};

/// Where `zig` is the command that runs, by itself or in known wrappers. As any other
/// argument it is only data.
fn zigIndex(argv: []const []const u8) ?usize {
    var at: usize = 0;
    while (at < argv.len) {
        if (std.mem.eql(u8, std.fs.path.basename(argv[at]), "zig")) return at;
        const wrapper = Wrapper.find(argv[at]) orelse return null;
        at += 1 + wrapper.commandStart(argv[at + 1 ..]);
    }
    return null;
}

/// Replaces `name` where it is not a part of a longer word, as `Debug` is of `Debugging`.
fn replaceWhole(arena: Allocator, text: []const u8, name: []const u8, with: []const u8) Allocator.Error![]const u8 {
    std.debug.assert(name.len > 0);
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, name)) |start| {
        const end = start + name.len;
        const is_part = (start > 0 and isWord(text[start - 1]) and isWord(name[0])) or
            (end < text.len and isWord(text[end]) and isWord(name[name.len - 1]));
        at = if (is_part) start + 1 else end;
        if (is_part) continue;
        try out.appendSlice(arena, text[copied..start]);
        try out.appendSlice(arena, with);
        copied = end;
    }
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// Letters beyond ASCII count too.
fn isWord(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

pub const Stream = enum { stdout, stderr };

/// What one mode did. Without a term, its time was up.
pub const Outcome = struct {
    mode: Mode,
    term: ?Term,
    output: std.EnumArray(Stream, []const u8),

    fn passed(self: *const Outcome) bool {
        return if (self.term) |term| term.success() else false;
    }

    fn writeStatus(self: *const Outcome, w: *Io.Writer) Io.Writer.Error!void {
        const term = self.term orelse return w.writeAll("timeout");
        switch (term) {
            .exited => |code| try w.print("exit {d}", .{code}),
            .signal => |signal| try w.print("signal {d}", .{@backingInt(signal)}),
            .stopped, .unknown => try w.writeAll("abnormal end"),
        }
    }
};

pub const Difference = struct {
    mode: Mode,
    what: union(enum) {
        status,
        /// The first line that differs, from 1. Null for a line past the end.
        line: struct { stream: Stream, number: usize, expected: ?[]const u8, actual: ?[]const u8 },
    },
};

pub const Report = struct {
    outcomes: []const Outcome,
    differences: []const Difference,

    /// Every mode did the same, and that is a pass.
    pub fn passed(self: *const Report) bool {
        return self.differences.len == 0 and self.outcomes[0].passed();
    }

    pub fn write(self: *const Report, w: *Io.Writer, format: failure_record.Format) Io.Writer.Error!void {
        switch (format) {
            .text => try self.writeText(w),
            .json => try self.writeJson(w),
        }
    }

    fn writeText(self: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        for (self.outcomes) |*outcome| {
            try w.print("{t}: ", .{outcome.mode});
            try outcome.writeStatus(w);
            try w.writeByte('\n');
        }
        const first = &self.outcomes[0];
        for (self.differences) |*difference| switch (difference.what) {
            .status => try w.print("DIVERGED {t}: the exit status is not that of {t}\n", .{ difference.mode, first.mode }),
            .line => |line| {
                try w.print("DIVERGED {t}: {t} line {d}\n", .{ difference.mode, line.stream, line.number });
                for ([_]Mode{ first.mode, difference.mode }, [_]?[]const u8{ line.expected, line.actual }) |mode, text| {
                    try w.print("  {t}: ", .{mode});
                    if (text) |shown| try failure_record.writeTextEscaped(w, clip(shown)) else try w.writeAll("(no such line)");
                    try w.writeByte('\n');
                }
            },
        };
        if (self.differences.len > 0) return;
        if (self.passed()) return w.writeAll("no mode diverges\n");
        try w.writeAll("no mode diverges, but none passes:\n");
        for ([_]Stream{ .stdout, .stderr }) |stream| {
            const text = first.output.get(stream);
            var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text[text.len -| MAX_FAILURE_BYTES..], "\n"), '\n');
            while (lines.next()) |line| {
                try failure_record.writeTextEscaped(w, line);
                try w.writeByte('\n');
            }
        }
    }

    fn writeJson(self: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{{\"passed\":{},\"diverged\":{},\"modes\":[", .{ self.passed(), self.differences.len > 0 });
        for (self.outcomes, 0..) |*outcome, index| {
            if (index > 0) try w.writeByte(',');
            try w.print("{{\"mode\":\"{t}\",\"status\":\"", .{outcome.mode});
            try outcome.writeStatus(w);
            try w.writeAll("\"}");
        }
        try w.writeAll("],\"differences\":[");
        for (self.differences, 0..) |*difference, index| {
            if (index > 0) try w.writeByte(',');
            try w.print("{{\"mode\":\"{t}\",\"what\":", .{difference.mode});
            switch (difference.what) {
                .status => try w.writeAll("\"status\"}"),
                .line => |line| {
                    try w.print("\"{t}\",\"line\":{d}", .{ line.stream, line.number });
                    for ([_][]const u8{ "expected", "actual" }, [_]?[]const u8{ line.expected, line.actual }) |name, text| {
                        try w.print(",\"{s}\":", .{name});
                        if (text) |shown| try failure_record.writeJsonString(w, clip(shown)) else try w.writeAll("null");
                    }
                    try w.writeByte('}');
                },
            }
        }
        try w.writeAll("]}\n");
    }
};

fn clip(line: []const u8) []const u8 {
    return line[0..@min(line.len, MAX_SHOWN_BYTES)];
}

/// Runs the command in every mode. The report lives in `arena`.
pub fn run(gpa: Allocator, arena: Allocator, io: Io, options: *const Options) !Report {
    var token: [8]u8 = undefined;
    io.random(&token);
    const scratch = try std.fs.path.join(arena, &.{
        try options.dir.realPathFileAlloc(io, ".", arena),
        ".zig-cache",
        "tmp",
        try std.mem.concat(arena, u8, &.{ "ztest-diff-opt-", &std.fmt.bytesToHex(token, .lower) }),
    });
    var commands: [modes.len]Command = undefined;
    for (&commands, modes) |*command, mode| {
        command.* = try .init(arena, options.argv, mode, try std.fs.path.join(arena, &.{ scratch, @tagName(mode) }));
    }
    defer Io.Dir.cwd().deleteTree(io, scratch) catch {};
    const outcomes = try arena.alloc(Outcome, modes.len);
    for (outcomes, &commands, modes) |*outcome, *command, mode| {
        outcome.* = .{ .mode = mode, .term = null, .output = .initFill("") };
        try runMode(gpa, arena, io, options, command, outcome);
    }
    return .{ .outcomes = outcomes, .differences = try compare(arena, outcomes) };
}

fn runMode(gpa: Allocator, arena: Allocator, io: Io, options: *const Options, command: *const Command, outcome: *Outcome) !void {
    var child = try std.process.spawn(io, .{
        .argv = command.argv,
        .cwd = .{ .dir = options.dir },
        .environ_map = options.environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // INVARIANT: A separate group lets a timeout stop everything the command started.
        .pgid = 0,
    });
    defer runner.terminate(&child, io, .group);
    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var output: Io.File.MultiReader = undefined;
    output.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer output.deinit();

    const limits: runner.Limits = .after(io, options.timeout_ms, options.interrupt);
    outcome.term = while (runner.fill(io, &output, &limits)) |_| {
        for (0..2) |index| if (output.reader(index).buffered().len > MAX_OUTPUT_BYTES) return error.OutputTooLarge;
    } else |err| switch (err) {
        error.EndOfStream => finished: {
            try output.checkAnyError();
            break :finished runner.wait(io, &child, &limits) catch |wait_err| switch (wait_err) {
                error.Timeout => null,
                else => |e| return e,
            };
        },
        error.Timeout => null,
        else => |e| return e,
    };
    for (std.enums.values(Stream), 0..) |stream, index| {
        outcome.output.set(stream, try command.normalize(arena, output.reader(index).buffered()));
    }
}

/// Holds every outcome to the first one.
fn compare(arena: Allocator, outcomes: []const Outcome) Allocator.Error![]const Difference {
    var differences: std.ArrayList(Difference) = .empty;
    const first = &outcomes[0];
    for (outcomes[1..]) |*outcome| {
        if (!std.meta.eql(first.term, outcome.term)) try differences.append(arena, .{ .mode = outcome.mode, .what = .status });
        for (std.enums.values(Stream)) |stream| {
            const expected = first.output.get(stream);
            const actual = outcome.output.get(stream);
            if (std.mem.eql(u8, expected, actual)) continue;
            var expected_lines = std.mem.splitScalar(u8, expected, '\n');
            var actual_lines = std.mem.splitScalar(u8, actual, '\n');
            var number: usize = 1;
            while (true) : (number += 1) {
                const want = expected_lines.next();
                const have = actual_lines.next();
                if (want != null and have != null and std.mem.eql(u8, want.?, have.?)) continue;
                try differences.append(arena, .{ .mode = outcome.mode, .what = .{ .line = .{ .stream = stream, .number = number, .expected = want, .actual = have } } });
                break;
            }
        }
    }
    return differences.items;
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() Fixture {
        return .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Runs `script` with the mode as `$1`.
    fn sh(self: *Fixture, script: []const u8, timeout_ms: u32) !Report {
        return run(testing.allocator, self.arena.allocator(), testing.io, &.{
            .argv = &.{ "/bin/sh", "-c", script, "sh", placeholder },
            .dir = self.tmp.dir,
            .timeout_ms = timeout_ms,
        });
    }
};

fn expectCommand(wanted: []const []const u8, argv: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const command: Command = try .init(arena_state.allocator(), argv, .ReleaseFast, "/c");
    try testing.expectEqual(wanted.len, command.argv.len);
    for (wanted, command.argv) |want, have| try testing.expectEqualStrings(want, have);
}

test "the mode goes where the command takes it" {
    try expectCommand(&.{ "zig", "test", "-OReleaseFast", "a.zig", "--", "-Odd" }, &.{ "zig", "test", "a.zig", "--", "-Odd" });
    try expectCommand(&.{ "/x/zig", "run", "-OReleaseFast", "-ObjC", "a.zig" }, &.{ "/x/zig", "run", "-ObjC", "a.zig" });
    try expectCommand(&.{ "zig", "build", "-Doptimize=ReleaseFast", "--seed=0", "--cache-dir", "/c", "test" }, &.{ "zig", "build", "test" });
    try expectCommand(&.{ "zig", "build", "-Doptimize=ReleaseFast", "--seed=7", "--cache-dir", "d" }, &.{ "zig", "build", "--seed=7", "--cache-dir", "d" });
    try expectCommand(&.{ "./t.sh", "x=ReleaseFast" }, &.{ "./t.sh", "x={optimize}" });
    try expectCommand(&.{ "zig", "build", "-Dmode=ReleaseFast" }, &.{ "zig", "build", "-Dmode={optimize}" });
    try expectCommand(&.{ "zig", "test", "-OReleaseFast", "a.zig", "--", "{optimize}" }, &.{ "zig", "test", "a.zig", "--", "{optimize}" });
    try expectCommand(&.{ "zig", "test", "-OReleaseFast", "a.zig", "--", "{optimize}" }, &.{ "zig", "test", "-O{optimize}", "a.zig", "--", "{optimize}" });
    try expectCommand(&.{ "zig", "build", "-Doptimize=ReleaseFast", "--seed=0", "--cache-dir", "/c", "run", "--", "{optimize}" }, &.{ "zig", "build", "run", "--", "{optimize}" });
    try expectCommand(&.{ "env", "--", "zig", "test", "-OReleaseFast" }, &.{ "env", "--", "zig", "test", "-O{optimize}" });
    try expectCommand(&.{ "./t.sh", "--", "ReleaseFast" }, &.{ "./t.sh", "--", "{optimize}" });
    const Case = struct { CommandError, []const []const u8 };
    for ([_]Case{
        .{ error.NoPlaceForMode, &.{"./t.sh"} },
        .{ error.NoPlaceForMode, &.{"zig"} },
        .{ error.NoPlaceForMode, &.{ "env", "zig", "test", "a.zig", "--", "{optimize}" } },
        .{ error.NoPlaceForMode, &.{ "zig", "fmt", "a.zig" } },
        .{ error.ModeAlreadySet, &.{ "zig", "test", "-O", "safe", "a.zig" } },
        .{ error.ModeAlreadySet, &.{ "zig", "test", "-OReleaseSafe", "a.zig" } },
        .{ error.ModeAlreadySet, &.{ "zig", "build", "-Doptimize=safe" } },
        .{ error.ModeAlreadySet, &.{ "zig", "build", "--release=fast" } },
    }) |case| try testing.expectError(case[0], Command.init(testing.failing_allocator, case[1], .Debug, "/c"));
}

test "zig is the compiler only where a command is" {
    const Case = struct { ?usize, []const []const u8 };
    for ([_]Case{
        .{ 0, &.{ "/x/zig", "test" } },
        .{ 1, &.{ "env", "zig" } },
        .{ 7, &.{ "/usr/bin/env", "-i", "-u", "zig", "--chdir", "zig", "A=zig", "zig" } },
        .{ 3, &.{ "env", "-uzig", "--unset=zig", "zig" } },
        .{ 6, &.{ "env", "A=1", "timeout", "-s", "KILL", "30", "zig" } },
        .{ 3, &.{ "nice", "-n", "5", "zig" } },
        .{ 2, &.{ "nice", "-n5", "zig" } },
        .{ 4, &.{ "taskset", "-c", "0-3", "nohup", "zig" } },
        .{ 6, &.{ "jig", "govern", "--jobs", "2", "--", "time", "zig" } },
        .{ null, &.{ "printf", "%s\n", "zig" } },
        .{ null, &.{ "env", "printf", "zig" } },
        .{ null, &.{ "env", "-u", "zig" } },
        .{ null, &.{ "timeout", "zig" } },
        .{ null, &.{ "jig", "env", "zig" } },
        .{ null, &.{} },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case[1]});
        try testing.expectEqual(case[0], zigIndex(case[1]));
    }
    try expectCommand(&.{ "printf", "%s\n", "zig", "--", "ReleaseFast" }, &.{ "printf", "%s\n", "zig", "--", "{optimize}" });
    try expectCommand(&.{ "env", "A=1", "zig", "test", "-OReleaseFast", "--", "{optimize}" }, &.{ "env", "A=1", "zig", "test", "-O{optimize}", "--", "{optimize}" });
}

test "only what has to differ is made equal" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command: Command = try .init(arena, &.{ "zig", "build" }, .Debug, "/tmp/x1/Debug");
    const hash: [32]u8 = @splat('a');
    try testing.expectEqualStrings(
        "/tmp/{cache}/o/{hash}/test --cache-dir=./tmp/{cache} --seed=0x{seed} -Doptimize={optimize} Debug 0xff /o/abc /o",
        try command.normalize(arena, "/tmp/x1/Debug/o/" ++ hash ++ "/test --cache-dir=./tmp/x1/Debug --seed=0x1F -Doptimize=Debug Debug 0xff /o/abc /o"),
    );
}

test "a word that only contains a mode is compared as it is" {
    var f: Fixture = .init();
    defer f.deinit();
    const same = try f.sh("echo Debugging preReleaseFast ReleaseSafe_x \"[$1]\" x=$1", 30_000);
    try testing.expect(same.passed());
    try testing.expectEqualStrings("Debugging preReleaseFast ReleaseSafe_x [{optimize}] x={optimize}\n", same.outcomes[0].output.get(.stdout));
    const other = try f.sh("echo ${1}ging", 30_000);
    try testing.expectEqual(2, other.differences.len);
    const arena = f.arena.allocator();
    try testing.expectEqualStrings("Debug\u{E9} * *", try replaceWhole(arena, "Debug\u{E9} Debug Debug", "Debug", "*"));
    try testing.expectEqualStrings("a-ODebugger a*", try replaceWhole(arena, "a-ODebugger a-ODebug", "-ODebug", "*"));
}

test "a command that does the same in every mode passes" {
    var f: Fixture = .init();
    defer f.deinit();
    const report = try f.sh("echo $1 >> modes; echo out; echo err >&2; echo mode $1", 30_000);
    try testing.expect(report.passed());
    try testing.expectEqualStrings("Debug\nReleaseSafe\nReleaseFast\n", try f.tmp.dir.readFileAlloc(testing.io, "modes", f.arena.allocator(), .limited(64)));
    try testing.expectEqualStrings("err\n", report.outcomes[2].output.get(.stderr));
}

test "each kind of difference is found, with its mode" {
    const Case = struct { script: []const u8, mode: Mode, what: enum { status, stdout, stderr }, count: usize };
    for ([_]Case{
        .{ .script = "test $1 != ReleaseFast", .mode = .ReleaseFast, .what = .status, .count = 1 },
        .{ .script = "test $1 != Debug", .mode = .ReleaseSafe, .what = .status, .count = 2 },
        .{ .script = "test $1 != ReleaseSafe || kill -9 $$", .mode = .ReleaseSafe, .what = .status, .count = 1 },
        .{ .script = "echo a; test $1 != ReleaseSafe || echo b", .mode = .ReleaseSafe, .what = .stdout, .count = 1 },
        .{ .script = "echo a >&2; test $1 = ReleaseFast || echo b >&2", .mode = .ReleaseFast, .what = .stderr, .count = 1 },
        .{ .script = "test $1 != ReleaseFast || exec sleep 30", .mode = .ReleaseFast, .what = .status, .count = 1 },
    }) |case| {
        var f: Fixture = .init();
        defer f.deinit();
        errdefer std.debug.print("{s}\n", .{case.script});
        const report = try f.sh(case.script, 2_000);
        try testing.expect(!report.passed());
        try testing.expectEqual(case.count, report.differences.len);
        try testing.expectEqual(case.mode, report.differences[0].mode);
        switch (report.differences[0].what) {
            .status => try testing.expectEqual(.status, case.what),
            .line => |line| {
                try testing.expectEqualStrings(@tagName(case.what), @tagName(line.stream));
                try testing.expectEqual(2, line.number);
            },
        }
    }
}

test "a command that fails everywhere does not diverge, and is no pass" {
    var f: Fixture = .init();
    defer f.deinit();
    const report = try f.sh("echo broken >&2; exit 3", 30_000);
    try testing.expectEqual(0, report.differences.len);
    try testing.expect(!report.passed());
    var out: Io.Writer.Allocating = .init(f.arena.allocator());
    try report.write(&out.writer, .text);
    try testing.expectEqualStrings("Debug: exit 3\nReleaseSafe: exit 3\nReleaseFast: exit 3\nno mode diverges, but none passes:\n\nbroken\n", out.written());
}

test "a difference is written as text and as JSON" {
    var f: Fixture = .init();
    defer f.deinit();
    const report = try f.sh("test $1 = Debug || { printf 'a\\033'; exit 1; }", 30_000);
    var out: Io.Writer.Allocating = .init(f.arena.allocator());
    try report.write(&out.writer, .text);
    try testing.expect(std.mem.find(u8, out.written(), "DIVERGED ReleaseSafe: stdout line 1\n  Debug: \n  ReleaseSafe: a\\x1b\n") != null);
    out.clearRetainingCapacity();
    try report.write(&out.writer, .json);
    const Parsed = struct {
        passed: bool,
        diverged: bool,
        modes: []const struct { mode: Mode, status: []const u8 },
        differences: []const struct { mode: Mode, what: []const u8, line: ?usize = null, expected: ?[]const u8 = null, actual: ?[]const u8 = null },
    };
    const parsed = try std.json.parseFromSliceLeaky(Parsed, f.arena.allocator(), out.written(), .{});
    try testing.expect(parsed.diverged and !parsed.passed);
    try testing.expectEqualStrings("exit 1", parsed.modes[2].status);
    try testing.expectEqual(4, parsed.differences.len);
    try testing.expectEqualStrings("a\x1b", parsed.differences[1].actual.?);
}

test "the caches of the modes are gone at the end" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = "#!/bin/sh\nmkdir -p \"$5\" && echo \"$5\" >> dirs\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const arena = f.arena.allocator();
    const zig = try f.tmp.dir.realPathFileAlloc(testing.io, "zig", arena);
    const report = try run(testing.allocator, arena, testing.io, &.{ .argv = &.{ zig, "build", "test" }, .dir = f.tmp.dir });
    try testing.expect(report.passed());
    var dirs = std.mem.tokenizeScalar(u8, try f.tmp.dir.readFileAlloc(testing.io, "dirs", arena, .limited(4096)), '\n');
    for (modes) |mode| {
        const dir = dirs.next().?;
        try testing.expectEqualStrings(@tagName(mode), std.fs.path.basename(dir));
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, dir, .{}));
    }
}
