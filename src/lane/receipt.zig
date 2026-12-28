//! What a lane leaves behind for others to read.
//!
//! A receipt names programs, variables and results. It never holds the value of
//! a variable or an argument of a command, because either can be a secret or a
//! long prompt. Only how many arguments there were is written down.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const proto = @import("proto.zig");

pub const file_name = "receipt.json";
/// Changes when a field gets another meaning or goes away.
pub const current_version: u32 = 1;
/// Largest receipt read.
pub const MAX_BYTES: usize = 4 * 1024 * 1024;
/// Nothing ran, or nobody knows how it ended. Never the word of the command.
pub const EXIT_LANE: u8 = 125;

/// The largest one that has room next to 128 in an exit code.
const MAX_SIGNAL = 127;

pub const Outcome = enum {
    passed,
    failed,
    /// Nothing was started.
    refused,
    /// By a signal to `jig`.
    cancelled,
    timed_out,
    /// The driver broke off or broke the protocol, or the output was not kept.
    lost,
};

pub const Receipt = struct {
    version: u32 = current_version,
    lane: Lane,
    profile: []const u8,
    mode: config.Mode,
    /// Stays `running` when `jig` itself was killed.
    state: State = .running,
    workspace: []const u8,
    temp: []const u8,
    /// Null outside of a git repository, and for staged files.
    git: ?Git = null,
    /// How many files were staged. Which ones is in the key alone.
    staged_files: ?usize = null,
    command: Command,
    hooks: []const Hook = &.{},
    shims: []const Shim = &.{},
    env: Env = .{},
    /// The same as `lane.id`. A driver gets it before it allocates anything.
    run_id: []const u8 = "",
    /// Null while the lane runs, and forever when `jig` itself was killed.
    outcome: ?Outcome = null,
    /// How far the lane got.
    checkpoint: Checkpoint = .created,
    /// Why the exit code is not all there is to say.
    reason: ?[]const u8 = null,
    /// Name of the target. Null when none had the labels.
    target: ?[]const u8 = null,
    /// What the lane asked for, see `contract.Needs.flatten`.
    needs: []const []const u8 = &.{},
    runs_on: []const []const u8 = &.{},
    /// What the driver says that it holds.
    enforced: []const []const u8 = &.{},
    host_id: ?[]const u8 = null,
    lease_id: ?[]const u8 = null,
    /// Any word that the driver has for it. Nothing depends on it.
    runtime_kind: ?[]const u8 = null,
    /// Of the command. Null when it did not run, or did not end by itself.
    exit_code: ?i32 = null,
    /// Number of the signal that ended the command.
    signal: ?i32 = null,
    /// Null when nobody looked.
    oom_killed: ?bool = null,
    /// Null until the lane is over, also in receipts from before there were targets.
    duration_ms: ?u64 = null,
    memory_peak_bytes: ?u64 = null,
    artifact_sha256: ?[]const u8 = null,
    artifacts: []const proto.Artifact = &.{},
    workspace_ref: ?[]const u8 = null,
    cache_ref: ?[]const u8 = null,
    /// Null when the output only went to the streams of `jig`.
    stdout_log: ?[]const u8 = null,
    stderr_log: ?[]const u8 = null,

    fn assertInvariants(self: *const Receipt) void {
        std.debug.assert((self.state == .finished) == (self.outcome != null));
    }

    pub fn finish(self: *Receipt, outcome: Outcome, reason: ?[]const u8) void {
        defer self.assertInvariants();
        self.state = .finished;
        self.checkpoint = .done;
        self.outcome = outcome;
        self.reason = reason;
    }

    /// What `jig lane run` exits with.
    pub fn exitCode(self: *const Receipt) u8 {
        switch (self.outcome orelse return EXIT_LANE) {
            .passed => return 0,
            .failed => {},
            .refused, .cancelled, .timed_out, .lost => return EXIT_LANE,
        }
        // A driver can send any number, and none may look like a success.
        if (self.signal) |signal| return if (signal >= 1 and signal <= MAX_SIGNAL) @intCast(128 + signal) else EXIT_LANE;
        const code = self.exit_code orelse return EXIT_LANE;
        // One that has no room in a byte is still a failure.
        return if (code == 0) EXIT_LANE else std.math.cast(u8, code) orelse 1;
    }

    /// Replaces the receipt in `file` as a whole, and returns once it is on disk.
    pub fn save(self: *const Receipt, gpa: Allocator, io: Io, file: []const u8) !void {
        self.assertInvariants();
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try self.write(&out.writer);
        try replaceFile(io, file, out.written());
    }

    pub fn write(self: *const Receipt, out: *Io.Writer) Io.Writer.Error!void {
        try std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    }

    /// Accepts fields that a later version adds.
    pub fn parse(arena: Allocator, source: []const u8) !Receipt {
        const receipt = try std.json.parseFromSliceLeaky(Receipt, arena, source, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return if (receipt.version == current_version) receipt else error.UnknownVersion;
    }
};

/// Where the results of a lane are, when the driver says so at the end or while it
/// cleans up.
pub const Moved = struct {
    artifact_sha256: ?[]const u8 = null,
    artifacts: ?[]const proto.Artifact = null,
    workspace_ref: ?[]const u8 = null,
    cache_ref: ?[]const u8 = null,

    pub fn of(done: *const proto.Reply.Done) Moved {
        return .{
            .artifact_sha256 = done.artifact_sha256,
            .artifacts = if (done.artifacts.len > 0) done.artifacts else null,
            .workspace_ref = done.workspace_ref,
            .cache_ref = done.cache_ref,
        };
    }

    pub fn isEmpty(self: *const Moved) bool {
        return self.artifact_sha256 == null and self.artifacts == null and self.workspace_ref == null and self.cache_ref == null;
    }

    /// What the driver did not mention stays as it was.
    pub fn applyTo(self: *const Moved, receipt: *Receipt) void {
        if (self.artifact_sha256) |digest| receipt.artifact_sha256 = digest;
        if (self.artifacts) |artifacts| receipt.artifacts = artifacts;
        if (self.workspace_ref) |ref| receipt.workspace_ref = ref;
        if (self.cache_ref) |ref| receipt.cache_ref = ref;
    }
};

/// Writes a new file, and gives it the name of the old one once its bytes are safe.
/// A crash leaves either of the two, and never a part.
pub fn replaceFile(io: Io, file: []const u8, data: []const u8) !void {
    // `iterate` opens it for more than its path, which `fsync` needs.
    var dir = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(file) orelse ".", .{ .iterate = true });
    defer dir.close(io);
    var atomic = try dir.createFileAtomic(io, std.fs.path.basename(file), .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    try atomic.file.sync(io);
    try atomic.replace(io);
    // Windows has no such thing for directories.
    if (builtin.os.tag == .windows) return;
    const handle: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try handle.sync(io);
}

pub const Checkpoint = enum { created, leased, started, done };

pub const State = enum { running, finished };

pub const Lane = struct {
    /// Random, so that two lanes of the same name can be told apart.
    id: []const u8,
    name: []const u8,
};

pub const Git = struct {
    /// Shared by all worktrees of the repo.
    common_dir: []const u8,
    /// The branch made for the lane.
    branch: ?[]const u8 = null,
    /// `HEAD` when the lane started.
    base_commit: ?[]const u8 = null,
    /// `HEAD` when it ended.
    head_commit: ?[]const u8 = null,
    /// Whether there were changes without a commit at the end.
    dirty: ?bool = null,
};

/// How a program ended. At most one of `exit_code` and `signal` is set, and none
/// when it was not started.
pub const Command = struct {
    /// Without its directory.
    program: []const u8,
    arg_count: usize,
    exit_code: ?u8 = null,
    signal: ?[]const u8 = null,
    duration_ms: ?u64 = null,

    pub fn of(argv: []const []const u8) Command {
        return .{ .program = std.fs.path.basename(argv[0]), .arg_count = argv.len - 1 };
    }

    pub fn passed(self: *const Command) bool {
        return self.exit_code == 0;
    }
};

pub const Hook = struct {
    phase: enum { before, after },
    command: Command,
};

pub const Shim = struct {
    name: []const u8,
    action: std.meta.Tag(config.Shim.Action),
    hits: u64 = 0,
};

/// Names only.
pub const Env = struct {
    set: []const []const u8 = &.{},
    unset: []const []const u8 = &.{},
};

const testing = std.testing;

test "a receipt is read back, and one of another version is not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const receipt: Receipt = .{
        .lane = .{ .id = "0011", .name = "a" },
        .profile = "work",
        .mode = .git_worktree,
        .workspace = "/w",
        .temp = "/t",
        .git = .{ .common_dir = "/r/.git", .dirty = true },
        .command = .of(&.{ "/usr/bin/zig", "build", "secret prompt" }),
        .hooks = &.{.{ .phase = .before, .command = .{ .program = "x", .arg_count = 0, .exit_code = 3 } }},
        .shims = &.{.{ .name = "npm", .action = .deny, .hits = 2 }},
        .env = .{ .set = &.{"TMPDIR"} },
    };
    var out: Io.Writer.Allocating = .init(arena);
    try receipt.write(&out.writer);
    try testing.expectEqualDeep(receipt, try Receipt.parse(arena, out.written()));
    try testing.expect(std.mem.find(u8, out.written(), "secret") == null);
    try testing.expect(std.mem.find(u8, out.written(), "\"program\": \"zig\"") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"arg_count\": 2") != null);

    const newer = try std.mem.replaceOwned(u8, arena, out.written(), "\"version\": 1", "\"later\": [], \"version\": 2");
    try testing.expectError(error.UnknownVersion, Receipt.parse(arena, newer));
    const extended = try std.mem.replaceOwned(u8, arena, out.written(), "\"version\": 1", "\"later\": [], \"version\": 1");
    try testing.expectEqualStrings("a", (try Receipt.parse(arena, extended)).lane.name);

    // One from before there were targets.
    const old =
        \\{"version":1,"lane":{"id":"1","name":"a"},"profile":"p","mode":"in_place","workspace":"/w","temp":"/t","command":{"program":"x","arg_count":0},"exit_code":0}
    ;
    const parsed = try Receipt.parse(arena, old);
    try testing.expectEqual(0, parsed.exit_code);
    try testing.expectEqual(null, parsed.outcome);
    // One that such a version left behind when it was killed.
    const interrupted =
        \\{"version":1,"lane":{"id":"1","name":"a"},"profile":"p","mode":"in_place","state":"running","workspace":"/w","temp":"/t","git":null,"staged_files":null,"command":{"program":"x","arg_count":0,"exit_code":null,"signal":null,"duration_ms":null},"hooks":[],"shims":[],"env":{"set":[],"unset":[]},"exit_code":null,"duration_ms":null}
    ;
    try testing.expectEqual(null, (try Receipt.parse(arena, interrupted)).duration_ms);
}

test "125 of the command is not 125 of the lane" {
    var receipt: Receipt = .{ .lane = .{ .id = "1", .name = "a" }, .profile = "p", .mode = .in_place, .workspace = "", .temp = "", .command = .of(&.{"x"}) };
    try testing.expectEqual(EXIT_LANE, receipt.exitCode());
    const Case = struct { Outcome, ?i32, ?i32, u8 };
    for ([_]Case{
        .{ .passed, 0, null, 0 },      .{ .failed, 7, null, 7 },       .{ .failed, 125, null, 125 },
        .{ .failed, 256, null, 1 },    .{ .failed, -1, null, 1 },      .{ .failed, null, 9, 137 },
        .{ .failed, 0, null, 125 },    .{ .refused, null, null, 125 }, .{ .cancelled, null, 15, 125 },
        .{ .timed_out, null, 9, 125 }, .{ .lost, null, null, 125 },    .{ .failed, null, 127, 255 },
        // No signal has these numbers, and some would come out as 0.
        .{ .failed, null, 128, 125 },  .{ .failed, null, -128, 125 },  .{ .failed, null, 384, 125 },
        .{ .failed, null, 0, 125 },    .{ .failed, 0, 128, 125 },      .{ .failed, null, -1, 125 },
    }) |case| {
        receipt.finish(case[0], null);
        receipt.exit_code = case[1];
        receipt.signal = case[2];
        try testing.expectEqual(case[3], receipt.exitCode());
    }
}

test "a receipt is replaced as a whole, and nothing else is left" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const file = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), file_name });
    var receipt: Receipt = .{ .lane = .{ .id = "1", .name = "a" }, .profile = "p", .mode = .in_place, .workspace = "", .temp = "", .command = .of(&.{"x"}) };
    try receipt.save(testing.allocator, io, file);
    receipt.runtime_kind = "foobar";
    receipt.finish(.lost, "why");
    try receipt.save(testing.allocator, io, file);
    const parsed = try Receipt.parse(arena, try tmp.dir.readFileAlloc(io, file_name, arena, .limited(MAX_BYTES)));
    try testing.expectEqualDeep(receipt, parsed);
    var entries = tmp.dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try testing.expectEqual(1, count);
}
