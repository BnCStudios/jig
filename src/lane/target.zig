//! Where a lane can run. This is about the machines of one user, so it comes from a
//! file of theirs or from options, and never from the `jig.zon` of a repo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const config = @import("config.zig");
const contract = @import("contract.zig");
const place = @import("place.zig");
const placement_repo = @import("../placement/repo.zig");

pub const variable = "JIG_TARGETS";
const default_file = [_][]const u8{ ".config", "jig", "targets.zon" };

pub const MAX_TARGETS: usize = 64;
/// Most lanes of a batch at the same time, on all targets together.
pub const MAX_PARALLEL: usize = 16;
const MAX_HOST_BYTES: usize = 255;
const MAX_PATH_BYTES: usize = 1024;

/// The contents of `targets.zon`.
pub const File = struct { targets: []const Target = &.{} };

pub const Target = struct {
    name: []const u8,
    /// A lane only runs here when all of its `runs_on` are among these.
    labels: []const []const u8 = &.{},
    kind: Kind,
    /// Most lanes of one batch at the same time.
    max_parallel: u32 = 1,
    /// These go before what the lane says.
    workspace_ref: ?[]const u8 = null,
    cache_ref: ?[]const u8 = null,

    pub const Kind = union(enum) {
        /// A process of this machine.
        local,
        /// `jig lane _worker` on another machine.
        ssh: Ssh,
        /// Any program that speaks `JIG1`, see `proto.zig`.
        driver: struct { argv: []const []const u8 },
    };

    pub const Ssh = struct {
        /// An alias from the config of `ssh`, or `user@host`.
        host: []const u8,
        /// A name on `PATH`, or a path. The remote shell reads it, so only plain
        /// characters are allowed.
        jig_bin: []const u8 = "jig",
        /// More options for `ssh`, in front of the host.
        ssh_opts: []const []const u8 = &.{},
    };

    /// This machine. A lane without a target goes here by the name, so nothing else
    /// can have it.
    pub const local: Target = .{ .name = "local", .kind = .local };

    /// The program that speaks `JIG1` for this target. Null for this machine.
    pub fn argvOf(self: *const Target, arena: Allocator) Allocator.Error!?[]const []const u8 {
        return switch (self.kind) {
            .local => null,
            .driver => |driver| driver.argv,
            .ssh => |ssh| try std.mem.concat(arena, []const u8, &.{
                &.{ "ssh", "-T", "-o", "BatchMode=yes" }, ssh.ssh_opts, &.{ ssh.host, ssh.jig_bin, "lane", "_worker" },
            }),
        };
    }

    /// The first of `runs_on` that this target does not have, or null.
    pub fn missingLabel(self: *const Target, runs_on: []const []const u8) ?[]const u8 {
        return for (runs_on) |label| {
            if (!contract.contains(self.labels, label)) break label;
        } else null;
    }

    /// Says what is wrong with the target, or null.
    pub fn validate(self: *const Target, arena: Allocator) Allocator.Error!?[]const u8 {
        if (!config.isName(self.name)) return try arena.print("'{s}' cannot be the name of a target", .{self.name});
        if (self.kind != .local and std.ascii.eqlIgnoreCase(self.name, local.name)) return "only this machine can have that name";
        if (self.max_parallel == 0) return ".max_parallel is zero";
        for (self.labels) |label| if (!config.isName(label)) return try arena.print("'{s}' cannot be a label", .{label});
        for ([_]?[]const u8{ self.workspace_ref, self.cache_ref }) |ref| if (ref != null and !contract.isRef(ref.?)) return config.bad_ref;
        switch (self.kind) {
            .local => {},
            .ssh => |ssh| {
                if (!isHost(ssh.host)) return "the host is no name or alias";
                if (!isProgram(ssh.jig_bin)) return ".jig_bin is no plain name or path";
            },
            .driver => |driver| if (!config.isArgv(driver.argv)) return "the driver names no program",
        }
        return null;
    }
};

fn validate(arena: Allocator, targets: []const Target) Allocator.Error!?[]const u8 {
    if (targets.len > MAX_TARGETS) return "too many targets";
    for (targets, 0..) |*target, index| {
        if (try target.validate(arena)) |problem| return try arena.print("target {s}: {s}", .{ target.name, problem });
        for (targets[0..index]) |*other| if (std.ascii.eqlIgnoreCase(other.name, target.name)) {
            return try arena.print("two targets are called {s}", .{target.name});
        };
    }
    return null;
}

/// What the options say about the target. At most one of the first three is set.
pub const Selector = struct {
    name: ?[]const u8 = null,
    driver: []const []const u8 = &.{},
    ssh: ?[]const u8 = null,
    /// Instead of the usual file.
    file: ?[]const u8 = null,

    /// The targets to choose from: those of the file, or the one of the options.
    pub fn load(self: *const Selector, owner: *const place.Place) ![]const Target {
        const arena = owner.arena;
        const given: Target = if (self.driver.len > 0)
            .{ .name = "driver", .kind = .{ .driver = .{ .argv = try place.anchorIn(arena, owner.cwd, self.driver) } } }
        else if (self.ssh) |host|
            .{ .name = "ssh", .kind = .{ .ssh = .{ .host = host } } }
        else
            return self.loadFile(owner);
        if (try given.validate(arena)) |problem| return owner.fail("{s}", .{problem});
        return arena.dupe(Target, &.{given});
    }

    fn loadFile(self: *const Selector, owner: *const place.Place) ![]const Target {
        const arena = owner.arena;
        const explicit = self.file orelse nonEmpty(owner.environ.get(variable));
        const file = explicit orelse usual: {
            const home = homeOf(owner.environ) orelse return &.{Target.local};
            const usual = try path.join(arena, &.{ home, try path.join(arena, &default_file) });
            break :usual if (try place.exists(owner.io, usual)) usual else return &.{Target.local};
        };
        const absolute = try path.resolve(arena, &.{ owner.cwd, file });
        const source = Io.Dir.cwd().readFileAllocOptions(owner.io, absolute, arena, .limited(placement_repo.MAX_TEXT_BYTES), .of(u8), 0) catch |err|
            return owner.fail("cannot read {s}: {t}", .{ file, err });
        const parsed = placement_repo.parseZon(File, owner.gpa, arena, source, file, owner.log) catch |err| return if (err == error.InvalidZon) error.Reported else err;
        if (try validate(arena, parsed.targets)) |problem| return owner.fail("{s}: {s}", .{ file, problem });

        var targets: std.ArrayList(Target) = .empty;
        try targets.appendSlice(arena, parsed.targets);
        for (targets.items) |*target| switch (target.kind) {
            .driver => |*driver| driver.argv = try place.anchorIn(arena, path.dirname(absolute) orelse owner.cwd, driver.argv),
            else => {},
        };
        const has_local = for (targets.items) |*target| {
            if (std.mem.eql(u8, target.name, Target.local.name)) break true;
        } else false;
        if (!has_local) try targets.append(arena, .local);
        return targets.items;
    }

    /// The name that counts. Options for a driver or for `ssh` make the only target.
    pub fn wanted(self: *const Selector, targets: []const Target) ?[]const u8 {
        return if (self.driver.len > 0 or self.ssh != null) targets[0].name else self.name;
    }
};

pub const Choice = union(enum) {
    target: *const Target,
    /// The target that was named does not have this label.
    unlabeled: struct { target: *const Target, label: []const u8 },
    unknown,
    /// None has all of the labels.
    unmatched,
};

/// The target called `name`, or without a name the first one with all labels. A
/// lane that has neither runs on this machine.
pub fn choose(targets: []const Target, name: ?[]const u8, runs_on: []const []const u8) Choice {
    const wanted = name orelse if (runs_on.len == 0) Target.local.name else {
        return for (targets) |*target| {
            if (target.missingLabel(runs_on) == null) break .{ .target = target };
        } else .unmatched;
    };
    return for (targets) |*target| {
        if (!std.mem.eql(u8, target.name, wanted)) continue;
        break if (target.missingLabel(runs_on)) |label| .{ .unlabeled = .{ .target = target, .label = label } } else .{ .target = target };
    } else .unknown;
}

pub fn homeOf(environ: *const Environ.Map) ?[]const u8 {
    return nonEmpty(environ.get("HOME")) orelse nonEmpty(environ.get("USERPROFILE"));
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    return if (value != null and value.?.len > 0) value else null;
}

fn isHost(host: []const u8) bool {
    if (host.len == 0 or host.len > MAX_HOST_BYTES) return false;
    var parts = std.mem.splitScalar(u8, host, '@');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 2 or part.len == 0 or part[0] == '-') return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-:", c) == null) return false;
    }
    return true;
}

fn isProgram(program: []const u8) bool {
    if (program.len == 0 or program.len > MAX_PATH_BYTES or program[0] == '-') return false;
    return for (program) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-+/:", c) == null) break false;
    } else program[program.len - 1] != '/';
}

const testing = std.testing;

const worker: Target = .{ .name = "worker-a", .labels = &.{ "linux", "gpu" }, .kind = .{ .ssh = .{ .host = "worker-a" } } };
const pool: Target = .{ .name = "pool", .labels = &.{"linux"}, .kind = .{ .driver = .{ .argv = &.{"driver"} } } };

test "labels route a lane, and a name does not replace them" {
    const targets = [_]Target{ pool, worker, .local };
    try testing.expectEqualStrings("local", choose(&targets, null, &.{}).target.name);
    try testing.expectEqualStrings("pool", choose(&targets, null, &.{"linux"}).target.name);
    try testing.expectEqualStrings("worker-a", choose(&targets, null, &.{ "gpu", "linux" }).target.name);
    try testing.expectEqualStrings("worker-a", choose(&targets, "worker-a", &.{"gpu"}).target.name);
    try testing.expectEqualStrings("gpu", choose(&targets, "pool", &.{ "linux", "gpu" }).unlabeled.label);
    try testing.expectEqualStrings("gpu", choose(&targets, "local", &.{"gpu"}).unlabeled.label);
    try testing.expectEqual(.unmatched, choose(&targets, null, &.{"macos"}));
    try testing.expectEqual(.unknown, choose(&targets, "missing", &.{}));
}

test "no other machine can take the name of this one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Target{ worker, pool }) |target| for ([_][]const u8{ "local", "Local" }) |name| {
        var other = target;
        other.name = name;
        try testing.expect(try other.validate(arena) != null);
        try testing.expect(try validate(arena, &.{ worker, other }) != null);
    };
    // With labels, this machine is a target like any other.
    try testing.expectEqual(null, try validate(arena, &.{.{ .name = "local", .labels = &.{"linux"}, .kind = .local }}));
}

test "ssh gets a constant command around the host" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ssh -T -o BatchMode=yes worker-a jig lane _worker", try std.mem.join(arena, " ", (try worker.argvOf(arena)).?));
    var other = worker;
    other.kind.ssh.ssh_opts = &.{ "-p", "2222" };
    try testing.expectEqualStrings("ssh -T -o BatchMode=yes -p 2222 worker-a jig lane _worker", try std.mem.join(arena, " ", (try other.argvOf(arena)).?));
    try testing.expectEqual(null, try Target.local.argvOf(arena));
}

test "targets that are ambiguous or cannot work are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try validate(arena, &.{ worker, pool, .local }));
    try testing.expect(try validate(arena, &.{ worker, worker }) != null);
    for ([_][]const u8{ "", "-V", "a\nb", "worker;echo", "@worker", "user@", "a@b@c" }) |host| {
        var other = worker;
        other.kind.ssh.host = host;
        try testing.expect(try other.validate(arena) != null);
    }
    for ([_]Target{
        .{ .name = "a/b", .kind = .local },
        .{ .name = "a", .max_parallel = 0, .kind = .local },
        .{ .name = "a", .labels = &.{"a b"}, .kind = .local },
        .{ .name = "a", .cache_ref = "", .kind = .local },
        .{ .name = "a", .kind = .{ .driver = .{ .argv = &.{} } } },
    }) |target| try testing.expect(try target.validate(arena) != null);
}

test "the remote jig is a plain name or path that no shell can take apart" {
    for ([_][]const u8{ "jig", "/opt/jig/bin/jig", ".local/bin/jig", "C:/tools/jig.exe" }) |program| try testing.expect(isProgram(program));
    for ([_][]const u8{ "", "-jig", "a b", "a\nb", "jig;id", "$jig", "`id`", "'jig'", "~/jig", "jig*", "jig>x", "%jig%", "bin\\jig", "bin/" }) |program| {
        try testing.expect(!isProgram(program));
    }
}
