//! Makes a lane, runs the command in it, and writes the receipt.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const config = @import("config.zig");
const contract = @import("contract.zig");
const driver = @import("driver.zig");
const git = @import("git.zig");
const manage = @import("manage.zig");
const output = @import("output.zig");
const place = @import("place.zig");
const process = @import("process.zig");
const proto = @import("proto.zig");
const receipt_ns = @import("receipt.zig");
const shim = @import("shim.zig");
const signals = @import("../wrap/signals.zig");
const stage = @import("stage.zig");
const target_ns = @import("target.zig");
const Terminal = @import("terminal.zig").Terminal;
const Receipt = receipt_ns.Receipt;
const Relay = @import("../wrap/run.zig").Relay;

const EXIT_LANE = receipt_ns.EXIT_LANE;
/// Longest part of a made-up name that comes from the profile.
const MAX_PREFIX_BYTES: usize = 40;

pub const Request = struct {
    profile: ?[]const u8 = null,
    name: ?[]const u8 = null,
    /// What the options say. Null leaves it to the profile.
    mode: ?config.Mode = null,
    base: ?[]const u8 = null,
    in_place: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    pairs: []const [2][]const u8 = &.{},
    selector: target_ns.Selector = .{},
    // Null leaves each of these to the profile too.
    limits: process.Limits = .{},
    workspace_ref: ?[]const u8 = null,
    cache_ref: ?[]const u8 = null,
    max_stage_bytes: u64 = proto.DEFAULT_STAGE_BYTES,
    /// Output goes to files in the lane, and not to the streams of this process.
    logs_only: bool = false,
    command: []const []const u8,
};

/// Where the lane runs, and what it asks for there.
const Plan = struct {
    /// Null when no target has the labels.
    target: ?target_ns.Target,
    needs: []const []const u8,
    /// Why nothing may start, although nothing is wrong with the config.
    refusal: ?[]const u8,

    fn of(owner: *const place.Place, selector: *const target_ns.Selector, profile: *const config.Profile) !Plan {
        const arena = owner.arena;
        const targets = try selector.load(owner);
        const name = selector.wanted(targets);
        const needs = try profile.needs.flatten(arena);
        switch (target_ns.choose(targets, name, profile.runs_on)) {
            .unknown => return owner.fail("there is no target {s}", .{name.?}),
            .unmatched => return .{ .target = null, .needs = needs, .refusal = "no target has all of the labels in .runs_on" },
            .unlabeled => |found| return .{
                .target = found.target.*,
                .needs = needs,
                .refusal = try arena.print("target {s} does not have the label {s}", .{ found.target.name, found.label }),
            },
            .target => |target| return .{
                .target = target.*,
                .needs = needs,
                // A plain process of this user holds nothing at all.
                .refusal = if (target.kind == .local and needs.len > 0)
                    try arena.print("this machine does not enforce {s}", .{try std.mem.join(arena, ", ", needs)})
                else
                    null,
            },
        }
    }

    fn isLocal(self: *const Plan) bool {
        return self.target == null or self.target.?.kind == .local;
    }
};

/// What makes a workspace on this machine and does not travel. Leaving it out
/// without a word would run something else than the profile says.
fn localOnly(mode: ?config.Mode, profile: *const config.Profile) ?[]const u8 {
    if (mode) |wanted| if (wanted != .staged_files) return "a worktree or a directory";
    if (profile.unset.len > 0) return ".unset";
    if (profile.shims.len > 0) return ".shims";
    return null;
}

/// JSON has no other text.
fn isText(command: []const []const u8, profile: *const config.Profile) bool {
    for (command) |arg| if (!std.unicode.utf8ValidateSlice(arg)) return false;
    for (profile.env) |variable| if (!std.unicode.utf8ValidateSlice(variable.name) or !std.unicode.utf8ValidateSlice(variable.value)) return false;
    for ([_][]const config.Hook{ profile.before, profile.after }) |hooks| for (hooks) |hook| {
        for (hook.argv) |arg| if (!std.unicode.utf8ValidateSlice(arg)) return false;
    };
    return true;
}

fn select(owner: *const place.Place, name: ?[]const u8) place.Reported!config.Profile {
    return owner.lanes.select(name) catch owner.fail("there is no profile {s} in {s}", .{ name orelse "", config.file_name });
}

/// Asks whether the target would take a lane of this profile now. Allocates
/// nothing, and a run asks again.
pub fn check(owner: *const place.Place, request: *const Request, out: *Io.Writer) !u8 {
    const profile = try select(owner, request.profile);
    const plan: Plan = try .of(owner, &request.selector, &profile);
    const problem = plan.refusal orelse problem: {
        const target = &plan.target.?;
        if (target.kind == .local) break :problem null;
        const program = try programOf(owner, target);
        const answer = try driver.ask(&program, .{ .check = .{
            .run_id = try newId(owner),
            .needs = plan.needs,
            .runs_on = profile.runs_on,
            .workspace_ref = target.workspace_ref orelse request.workspace_ref orelse profile.workspace_ref,
            .cache_ref = target.cache_ref orelse request.cache_ref orelse profile.cache_ref,
        } });
        switch (answer) {
            .problem => |text| break :problem text,
            .reply => |reply| switch (reply) {
                .accepted => |message| {
                    const unmet = try contract.unmet(owner.arena, plan.needs, message.enforced);
                    break :problem if (unmet.len > 0) try driver.refusal(owner.arena, &.{ .unmet = unmet }) else null;
                },
                .refused => |message| break :problem try driver.refusal(owner.arena, &message),
                else => break :problem "the driver gave another answer than was asked for",
            },
        }
    };
    const name = if (plan.target) |target| target.name else "-";
    if (problem) |text| {
        try out.print("{s}\trefused\t{s}\n", .{ name, text });
        return EXIT_LANE;
    }
    try out.print("{s}\taccepted\n", .{name});
    return 0;
}

/// Has a driver give back what is left of a run. It can be asked any number of times.
pub fn reap(owner: *const place.Place, selector: *const target_ns.Selector, run_id: []const u8, lease_id: ?[]const u8, out: *Io.Writer) !u8 {
    const plan: Plan = try .of(owner, selector, &.{ .name = "default" });
    const target = &plan.target.?;
    if (target.kind == .local) return owner.fail("a run on this machine leaves nothing to reap; use jig lane remove", .{});
    const program = try programOf(owner, target);
    switch (try driver.ask(&program, .{ .reap = .{ .run_id = run_id, .lease_id = lease_id } })) {
        .problem => |text| return owner.fail("{s}", .{text}),
        .reply => |reply| switch (reply) {
            .done => |*done| {
                try out.print("{s}\treaped\n", .{run_id});
                try passOn(owner, run_id, done, out);
            },
            .reaped => |message| try out.print("{s}\t{s}\n", .{ run_id, if (message.found) "reaped" else "not found" }),
            .refused => |message| return owner.fail("{s}", .{try driver.refusal(owner.arena, &message)}),
            else => return owner.fail("the driver gave another answer than was asked for", .{}),
        },
    }
    return 0;
}

/// What the driver replaced while it cleaned up goes to the receipt if the lane is
/// one of this project, and to the caller. Both are attempted even if stdout fails.
fn passOn(owner: *const place.Place, run_id: []const u8, done: *const proto.Reply.Done, out: *Io.Writer) !void {
    const moved: receipt_ns.Moved = .of(done);
    if (moved.isEmpty()) return;
    const amend_res = manage.amend(owner, run_id, &moved);
    // JSON, because a driver can put anything into a name.
    const write_res: anyerror!void = blk: {
        std.json.Stringify.value(moved, .{ .emit_null_optional_fields = false }, out) catch |err| break :blk err;
        out.writeByte('\n') catch |err| break :blk err;
    };
    try amend_res;
    try write_res;
}

fn programOf(owner: *const place.Place, target: *const target_ns.Target) !driver.Program {
    return .{ .io = owner.io, .gpa = owner.gpa, .arena = owner.arena, .argv = (try target.argvOf(owner.arena)).?, .environ = owner.environ };
}

fn newId(owner: *const place.Place) ![]const u8 {
    var bytes: [8]u8 = undefined;
    try owner.io.randomSecure(&bytes);
    return owner.arena.print("{x}", .{&bytes});
}

/// Returns the exit code of the command, or ends this process by the signal that
/// ended the command.
pub fn run(owner: *const place.Place, request: *const Request) !u8 {
    const arena = owner.arena;
    const profile = try select(owner, request.profile);
    for ([_]?[]const u8{ request.workspace_ref, request.cache_ref }) |ref| if (ref != null and !contract.isRef(ref.?)) return owner.fail("{s}", .{config.bad_ref});
    const plan: Plan = try .of(owner, &request.selector, &profile);
    if (!plan.isLocal()) {
        if (localOnly(profile.mode orelse request.mode, &profile)) |what| return owner.fail("{s} only works on this machine, and the lane would run on {s}", .{ what, plan.target.?.name });
        if (!isText(request.command, &profile)) return owner.fail("the command, a hook or a variable is no UTF-8", .{});
    }
    const mode: config.Mode = profile.mode orelse request.mode orelse if (plan.isLocal()) .git_worktree else .in_place;
    if (request.mode) |wanted| if (wanted != mode) {
        return owner.fail("the profile {s} is .{t}, and the options are for .{t}", .{ profile.name, mode, wanted });
    };

    const id = try newId(owner);
    const name = request.name orelse
        try arena.print("{s}-{s}", .{ profile.name[0..@min(profile.name.len, MAX_PREFIX_BYTES)], id[0..8] });
    if (!config.isName(name)) return owner.fail("'{s}' cannot be the name of a lane", .{name});

    var lane: Lane = .{
        .owner = owner,
        .request = request,
        .profile = &profile,
        .plan = &plan,
        .layout = try .of(arena, owner.root, name),
        .environ = try owner.environ.clone(arena),
        .receipt = .{
            .lane = .{ .id = id, .name = name },
            .profile = profile.name,
            .mode = mode,
            .workspace = undefined,
            .temp = undefined,
            .command = .of(request.command),
        },
    };
    lane.receipt.workspace = lane.layout.work;
    lane.receipt.temp = lane.layout.temp;
    lane.receipt.run_id = id;
    lane.receipt.needs = plan.needs;
    lane.receipt.runs_on = profile.runs_on;
    lane.receipt.workspace_ref = request.workspace_ref orelse profile.workspace_ref;
    lane.receipt.cache_ref = request.cache_ref orelse profile.cache_ref;
    if (plan.target) |*target| {
        lane.receipt.target = target.name;
        if (target.workspace_ref) |ref| lane.receipt.workspace_ref = ref;
        if (target.cache_ref) |ref| lane.receipt.cache_ref = ref;
    }
    if (plan.refusal) |reason| {
        try lane.checkDir();
        const lock = try lane.create();
        defer lock.close(owner.io);
        lane.receipt.finish(.refused, reason);
        return lane.conclude();
    }
    const source = try lane.check();
    const lock = try lane.create();
    var is_ready = false;
    // A lane without its workspace helps nobody. Windows deletes no open file,
    // so the lock goes first.
    defer if (!is_ready) lane.discard();
    defer lock.close(owner.io);
    try lane.fill(&source);
    if (plan.isLocal()) try lane.setEnviron();
    is_ready = true;
    return if (plan.isLocal()) lane.finish() else lane.runElsewhere();
}

/// What goes into the workspace.
const Source = union(config.Mode) {
    /// The commit to start from.
    git_worktree: []const u8,
    in_place,
    staged_files: []const stage.Item,
};

const Outcome = union(enum) {
    code: u8,
    signal: std.posix.SIG,
    stopped: process.Ending,
};

const Lane = struct {
    owner: *const place.Place,
    request: *const Request,
    profile: *const config.Profile,
    plan: *const Plan,
    layout: place.Layout,
    /// For everything that runs in the lane.
    environ: Environ.Map,
    receipt: Receipt,
    /// With their digests, once they are copied.
    staged: []const stage.Item = &.{},
    tee: output.Tee = undefined,
    /// Whether the branch in `receipt` was made for this lane.
    owns_branch: bool = false,
    /// Whether a key such as Ctrl-C ended the command, which had the terminal.
    is_interrupted: bool = false,

    fn assertInvariants(self: *const Lane) void {
        std.debug.assert(config.isName(self.layout.name));
    }

    /// Whether the directory for the lane is free, and in no repository.
    fn checkDir(self: *const Lane) !void {
        const owner = self.owner;
        const arena = owner.arena;
        if (try place.exists(owner.io, self.layout.dir)) return self.failTaken();
        // In any other one, what is written to the temp directory would show up.
        if (try place.checkoutOf(arena, owner.io, owner.root)) |top| {
            return owner.fail("{s} is inside of the git repository {s}; name a directory outside of it with --root", .{ owner.root, top });
        }
        if (owner.repo) |*repo| {
            for ([_][]const u8{ repo.top, repo.main() }) |top| try self.keepOut(top);
        }
    }

    /// Finds out whether the lane can be made, and changes nothing.
    fn check(self: *Lane) !Source {
        const owner = self.owner;
        const arena = owner.arena;
        try self.checkDir();
        switch (self.receipt.mode) {
            .git_worktree => {
                const repo = owner.repo orelse return owner.fail("{s} is in no git repository, which a worktree needs", .{owner.cwd});
                const base = self.request.base orelse self.profile.base;
                const commit = try owner.vcs().commit(repo.top, base) orelse return owner.fail("'{s}' is no commit of {s}", .{ base, repo.top });
                const branch = try arena.print("lane/{s}", .{self.layout.name});
                if (try owner.vcs().commit(repo.top, try git.refOf(arena, branch)) != null) {
                    return owner.fail("there is a branch {s} already; delete it, or choose another --name", .{branch});
                }
                self.receipt.git = .{
                    .common_dir = repo.common_dir,
                    .branch = branch,
                    .base_commit = commit,
                };
                return .{ .git_worktree = commit };
            },
            .in_place => {
                if (!self.plan.isLocal()) {
                    // The driver has a place of its own.
                    self.receipt.workspace = "";
                    self.receipt.temp = "";
                    return .in_place;
                }
                const given = self.request.in_place orelse ".";
                const dir = Io.Dir.cwd().realPathFileAlloc(owner.io, given, arena) catch |err| return owner.fail("cannot use {s}: {t}", .{ given, err });
                if ((try Io.Dir.cwd().statFile(owner.io, dir, .{})).kind != .directory) return owner.fail("{s} is not a directory", .{given});
                try self.keepOut(try place.checkoutOf(arena, owner.io, dir) orelse dir);
                self.receipt.workspace = dir;
                if (try owner.vcs().find(dir)) |repo| self.receipt.git = .{
                    .common_dir = repo.common_dir,
                    .base_commit = try owner.vcs().commit(dir, "HEAD"),
                };
                return .in_place;
            },
            .staged_files => {
                const files = try self.stagedFiles();
                if (files.len + self.request.pairs.len == 0) return owner.fail("name the files with --stage or --pair", .{});
                const swapped = try arena.alloc(bool, self.request.pairs.len);
                @memset(swapped, false);
                if (self.profile.shuffle_pairs) {
                    const random = try arena.alloc(u8, swapped.len);
                    try owner.io.randomSecure(random);
                    for (swapped, random) |*is_swapped, byte| is_swapped.* = byte & 1 == 1;
                }
                const items = stage.plan(arena, .{
                    .files = files,
                    .pairs = self.request.pairs,
                    .neutral_names = self.profile.neutral_names,
                    .swapped = swapped,
                }) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.TooManyFiles => return owner.fail("more than {d} files", .{stage.MAX_FILES}),
                    error.NoFileName => return owner.fail("a path to stage names no file", .{}),
                    error.GitDirectory => return owner.fail("files of a .git directory are not staged", .{}),
                };
                self.receipt.staged_files = items.len;
                return .{ .staged_files = items };
            },
        }
    }

    /// Those of the profile are relative to its config.
    fn stagedFiles(self: *const Lane) ![]const []const u8 {
        const arena = self.owner.arena;
        var files: std.ArrayList([]const u8) = .empty;
        for (self.profile.files) |file| {
            // Before `resolve` takes out what is in front of a `..`.
            stage.refuseLinks(arena, self.owner.io, self.owner.config_dir, file) catch |err| return self.failStage(file, err);
            const absolute = try path.resolve(arena, &.{ self.owner.config_dir, file });
            // The shorter path keeps its directories.
            const own = if (place.isInside(self.owner.cwd, absolute) and absolute.len > self.owner.cwd.len)
                std.mem.trimStart(u8, absolute[self.owner.cwd.len..], path.sep_str)
            else
                absolute;
            try files.append(arena, own);
        }
        try files.appendSlice(arena, self.request.files);
        return files.items;
    }

    fn failStage(self: *const Lane, source: []const u8, err: anyerror) place.Reported {
        return switch (err) {
            error.IsLink => self.owner.fail("{s} is a link, or behind one; only regular files are staged", .{source}),
            error.NotRegularFile => self.owner.fail("{s} is not a regular file", .{source}),
            else => self.owner.fail("cannot stage {s}: {t}", .{ source, err }),
        };
    }

    fn keepOut(self: *const Lane, checkout: []const u8) place.Reported!void {
        if (!place.isInside(checkout, self.layout.dir)) return;
        return self.owner.fail("{s} is inside of {s}; name a directory outside of it with --root", .{ self.owner.root, checkout });
    }

    fn failTaken(self: *const Lane) place.Reported {
        return self.owner.fail("there is a lane {s} already; remove it, or choose another --name", .{self.layout.name});
    }

    /// Makes the directories, and holds the lock of the lane from then on.
    fn create(self: *Lane) !Io.File {
        const owner = self.owner;
        const io = owner.io;
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(io, owner.root) catch |err| return owner.fail("cannot make {s}: {t}", .{ owner.root, err });
        cwd.createDir(io, self.layout.dir, private_dir) catch |err| switch (err) {
            error.PathAlreadyExists => return self.failTaken(),
            else => return owner.fail("cannot make {s}: {t}", .{ self.layout.dir, err }),
        };
        errdefer cwd.deleteTree(io, self.layout.dir) catch {};
        const lock = try cwd.createFile(io, self.layout.lock, .{ .lock = .exclusive });
        errdefer lock.close(io);
        // From here on, `jig lane remove` can clean up after a crash.
        try self.save();
        for ([_][]const u8{ self.layout.temp, self.layout.bin, self.layout.hits }) |dir| try cwd.createDir(io, dir, private_dir);
        return lock;
    }

    /// Undoes `create` and `fill`.
    fn discard(self: *Lane) void {
        const owner = self.owner;
        self.discardWorktree() catch |err| {
            if (err != error.Reported) owner.log.print("jig lane: the worktree is left behind: {t}\n", .{err}) catch {};
        };
        const cwd = Io.Dir.cwd();
        cwd.deleteFile(owner.io, self.layout.key) catch {};
        cwd.deleteTree(owner.io, self.layout.dir) catch |err| {
            owner.log.print("jig lane: {s} is left behind: {t}\n", .{ self.layout.dir, err }) catch {};
        };
    }

    /// Leaves alone what `fill` found instead of making it.
    fn discardWorktree(self: *const Lane) !void {
        if (!self.owns_branch) return;
        const vcs = self.owner.vcs();
        const info = &self.receipt.git.?;
        // Without it, `git` can still have an older worktree of that path on record.
        if (try place.exists(self.owner.io, self.layout.work)) {
            _ = try vcs.run(info.common_dir, &.{ "worktree", "remove", "--force", "--force", self.layout.work });
        }
        const branch = info.branch.?;
        const deleted = try vcs.deleteBranch(info.common_dir, branch, info.base_commit.?);
        if (!deleted.passed) return self.owner.fail("the branch {s} is left behind:\n{s}", .{ branch, deleted.stderr });
    }

    fn fill(self: *Lane, source: *const Source) !void {
        const owner = self.owner;
        const io = owner.io;
        switch (source.*) {
            .in_place => {},
            .git_worktree => |commit| {
                const info = &self.receipt.git.?;
                const branch = info.branch.?;
                // `worktree add -b` would not say whether it made the branch.
                const made = try owner.vcs().createBranch(info.common_dir, branch, commit);
                if (!made.passed) return owner.fail("git could not make the branch {s}:\n{s}", .{ branch, made.stderr });
                self.owns_branch = true;
                const result = try owner.vcs().run(owner.repo.?.top, &.{ "worktree", "add", "--quiet", self.layout.work, branch });
                if (!result.passed) return owner.fail("git could not add the worktree:\n{s}", .{result.stderr});
            },
            .staged_files => |items| {
                try Io.Dir.cwd().createDir(io, self.layout.work, private_dir);
                var work = try Io.Dir.cwd().openDir(io, self.layout.work, .{ .iterate = true });
                defer work.close(io);
                const staged = try owner.arena.dupe(stage.Item, items);
                for (staged) |*item| item.digest = stage.copy(owner.arena, io, owner.cwd, work, item) catch |err| switch (err) {
                    error.PathAlreadyExists => return owner.fail("two files would be staged as {s}", .{item.staged}),
                    else => return self.failStage(item.source, err),
                };
                try stage.hideTimes(owner.arena, io, work);
                try self.saveKey(staged);
                self.staged = staged;
            },
        }
        try shim.install(owner, &self.layout, self.profile.shims);
    }

    fn saveKey(self: *const Lane, items: []const stage.Item) !void {
        const owner = self.owner;
        std.debug.assert(!place.isInside(self.layout.dir, self.layout.key));
        const key: stage.Key = .{
            .lane = self.receipt.lane,
            .neutral_names = self.profile.neutral_names,
            .shuffled = self.profile.shuffle_pairs,
            .items = items,
        };
        const dir = path.dirname(self.layout.key).?;
        Io.Dir.cwd().createDir(owner.io, dir, private_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const text = try std.json.Stringify.valueAlloc(owner.arena, key, .{ .whitespace = .indent_2 });
        try Io.Dir.cwd().writeFile(owner.io, .{ .sub_path = self.layout.key, .data = text });
    }

    fn setEnviron(self: *Lane) !void {
        const arena = self.owner.arena;
        var set: std.ArrayList([]const u8) = .empty;
        var unset: std.ArrayList([]const u8) = .empty;
        try unset.appendSlice(arena, self.owner.dropped);
        for (self.profile.unset) |name| if (self.environ.swapRemove(name)) try unset.append(arena, name);
        for (self.profile.env) |variable| {
            try self.environ.put(variable.name, variable.value);
            try set.append(arena, variable.name);
        }
        for (config.temp_variables) |name| {
            try self.environ.put(name, self.layout.temp);
            try set.append(arena, name);
        }
        if (self.profile.shims.len > 0) {
            const rest = self.environ.get("PATH") orelse "";
            const value = if (rest.len == 0) self.layout.bin else try arena.print("{s}{c}{s}", .{ self.layout.bin, path.delimiter, rest });
            try self.environ.put("PATH", value);
            try set.append(arena, "PATH");
        }
        self.receipt.env = .{ .set = set.items, .unset = unset.items };
    }

    fn save(self: *const Lane) !void {
        defer self.assertInvariants();
        const owner = self.owner;
        try self.receipt.save(owner.gpa, owner.io, self.layout.receipt);
    }

    /// Saves a finished receipt, and says where it is.
    fn conclude(self: *const Lane) !u8 {
        const log = self.owner.log;
        const receipt = &self.receipt;
        try self.save();
        if (receipt.reason) |reason| try log.print("jig lane: {t}: {s}\n", .{ receipt.outcome.?, reason });
        try log.print("jig lane: receipt {s}\n", .{self.layout.receipt});
        return receipt.exitCode();
    }

    /// Prepares the files in the lane that get the output of the command.
    fn openLogs(self: *Lane) !void {
        const io = self.owner.io;
        const arena = self.owner.arena;
        self.receipt.stdout_log = try path.join(arena, &.{ self.layout.dir, "stdout.log" });
        self.receipt.stderr_log = try path.join(arena, &.{ self.layout.dir, "stderr.log" });
        for (&self.tee.logs, [_][]const u8{ self.receipt.stdout_log.?, self.receipt.stderr_log.? }) |*log, file| {
            log.* = try Io.Dir.cwd().createFile(io, file, .{});
        }
    }

    fn closeLogs(self: *Lane) void {
        for (self.tee.logs) |log| if (log) |file| file.close(self.owner.io);
    }

    /// Runs the command through a driver. The receipt, the output and the staged
    /// files are kept here.
    fn runElsewhere(self: *Lane) !u8 {
        const owner = self.owner;
        const io = owner.io;
        const arena = owner.arena;
        const target = &self.plan.target.?;
        const profile = self.profile;
        try owner.log.print("jig lane: {s} on {s}\n", .{ self.layout.name, target.name });
        const files = try self.stagedForDriver() orelse {
            self.receipt.finish(.refused, try arena.print("the staged files have more than {d} bytes; see --max-stage-bytes", .{self.request.max_stage_bytes}));
            return self.conclude();
        };
        var env: proto.Env = .{};
        const names = try arena.alloc([]const u8, profile.env.len);
        for (profile.env, names) |variable, *name| {
            try env.map.put(arena, variable.name, variable.value);
            name.* = variable.name;
        }
        self.receipt.env = .{ .set = names };

        self.tee = .{ .activity = .init(io), .echoes = @splat(!self.request.logs_only) };
        defer self.closeLogs();
        try self.openLogs();
        const limits = self.limitsOf();
        const program = try programOf(owner, target);
        var lane: driver.Lane = .{
            .program = &program,
            .request = .{
                .run_id = self.receipt.run_id,
                .argv = self.request.command,
                .env = env,
                .before = profile.before,
                .after = profile.after,
                .needs = self.plan.needs,
                .runs_on = profile.runs_on,
                .stage = files,
                .workspace_ref = self.receipt.workspace_ref,
                .cache_ref = self.receipt.cache_ref,
                .deadline_s = limits.timeout_s,
            },
            .stage_dir = self.layout.work,
            .limits = limits,
            .sink = self.tee.sink(),
            .receipt = &self.receipt,
            .receipt_file = self.layout.receipt,
        };
        const began = Io.Clock.awake.now(io);
        try lane.run();
        self.receipt.duration_ms = since(io, began);
        self.receipt.command.exit_code = if (self.receipt.exit_code) |code| std.math.cast(u8, code) else null;
        return self.conclude();
    }

    fn limitsOf(self: *const Lane) process.Limits {
        return .{
            .timeout_s = self.request.limits.timeout_s orelse self.profile.timeout_s,
            .idle_timeout_s = self.request.limits.idle_timeout_s orelse self.profile.idle_timeout_s,
        };
    }

    /// Null when they are too large together.
    fn stagedForDriver(self: *const Lane) !?[]const proto.StagedFile {
        const io = self.owner.io;
        if (self.staged.len == 0) return &.{};
        var work = try Io.Dir.cwd().openDir(io, self.layout.work, .{});
        defer work.close(io);
        const files = try self.owner.arena.alloc(proto.StagedFile, self.staged.len);
        var left = self.request.max_stage_bytes;
        for (files, self.staged, 0..) |*file, *item, index| {
            const stat = try work.statFile(io, item.staged, .{ .follow_symlinks = false });
            left = std.math.sub(u64, left, stat.size) catch return null;
            file.* = .{
                .idx = @intCast(index),
                .path = item.staged,
                .mode = if (builtin.os.tag == .windows) 0o644 else stat.permissions.toMode() & 0o777,
                .size = stat.size,
                .sha256 = item.digest.?,
            };
        }
        return files;
    }

    /// Runs the hooks and the command, and writes down how they ended.
    fn finish(self: *Lane) !u8 {
        const owner = self.owner;
        const io = owner.io;
        try owner.log.print("jig lane: {s} in {s}\n", .{ self.layout.name, self.receipt.workspace });
        if (self.receipt.mode == .staged_files) try owner.log.print("jig lane: key {s}\n", .{self.layout.key});
        signals.catchAll();
        self.tee = .{ .activity = .init(io), .echoes = @splat(!self.request.logs_only) };
        defer self.closeLogs();
        if (self.request.logs_only) try self.openLogs();
        self.receipt.host_id = try process.hostName(owner.arena, owner.environ);
        self.receipt.lease_id = self.receipt.run_id;
        self.receipt.runtime_kind = "process";
        self.receipt.checkpoint = .leased;
        try self.save();

        const began = Io.Clock.awake.now(io);
        var hooks: std.ArrayList(receipt_ns.Hook) = .empty;
        var hooks_passed = true;
        for (self.profile.before) |hook| {
            const result, _ = try self.start(try owner.anchor(hook.argv), true);
            try hooks.append(owner.arena, .{ .phase = .before, .command = result });
            hooks_passed = result.passed();
            if (!hooks_passed) break;
        }
        var outcome: Outcome = .{ .code = EXIT_LANE };
        const ran = hooks_passed;
        if (ran) self.receipt.command, outcome = try self.start(self.request.command, false);
        for (self.profile.after) |hook| {
            const result, _ = try self.start(try owner.anchor(hook.argv), true);
            try hooks.append(owner.arena, .{ .phase = .after, .command = result });
            if (!result.passed()) hooks_passed = false;
        }
        for (hooks.items) |*hook| if (!hook.command.passed()) {
            try owner.log.print("jig lane: a hook {t} the command failed: {s}\n", .{ hook.phase, hook.command.program });
        };
        self.receipt.hooks = hooks.items;
        self.receipt.duration_ms = since(io, began);
        switch (outcome) {
            .code => |code| {
                if (ran) self.receipt.exit_code = code;
                if (signals.noted() or self.is_interrupted) {
                    self.receipt.finish(.cancelled, "signal");
                } else {
                    self.receipt.finish(if (hooks_passed and code == 0) .passed else .failed, if (hooks_passed) null else "a hook failed");
                }
            },
            .signal => |signal| {
                self.receipt.signal = @intCast(@backingInt(signal));
                if (signals.noted() or self.is_interrupted) self.receipt.finish(.cancelled, "signal") else self.receipt.finish(.failed, null);
            },
            .stopped => |ending| self.receipt.finish(.timed_out, @tagName(ending)),
        }
        const shims = try owner.arena.alloc(receipt_ns.Shim, self.profile.shims.len);
        for (shims, self.profile.shims) |*to, *from| to.* = .{
            .name = from.name,
            .action = from.action,
            .hits = try shim.countHits(io, &self.layout, from.name),
        };
        self.receipt.shims = shims;
        if (self.receipt.git) |*info| {
            info.head_commit = try owner.vcs().commit(self.receipt.workspace, "HEAD");
            info.dirty = try owner.vcs().isDirty(self.receipt.workspace);
        }
        const code = try self.conclude();
        // A lane that was cancelled has no word of the command to pass on.
        return if (outcome == .signal and self.receipt.outcome == .failed) signals.endBy(outcome.signal) else code;
    }

    fn start(self: *Lane, argv: []const []const u8, is_hook: bool) !struct { receipt_ns.Command, Outcome } {
        const owner = self.owner;
        const io = owner.io;
        var result: receipt_ns.Command = .of(argv);
        const own = try owner.arena.dupe([]const u8, argv);
        // A bare name is looked up in the `PATH` of this process, which has no shims.
        if (try shim.find(owner.arena, &self.layout, self.profile.shims, argv[0])) |copy| own[0] = copy;
        // The limits are for the command alone.
        const limits: process.Limits = if (is_hook) .{} else self.limitsOf();
        if (limits.isSet()) try process.enterJob();
        const is_watched = limits.idle_timeout_s != null;
        const logs: [2]?Io.File = if (is_hook) .{ null, null } else self.tee.logs;
        const begin = Io.Clock.awake.now(io);
        // Input and output belong to the command alone. On Windows, stderr cannot
        // be handed on when it is a pipe, so the output of a hook is copied.
        const is_copied = is_hook and builtin.os.tag == .windows;
        var child = std.process.spawn(io, .{
            .argv = own,
            .cwd = .{ .path = self.receipt.workspace },
            .environ_map = &self.environ,
            .stdin = if (is_hook) .ignore else .inherit,
            .stdout = if (is_copied or is_watched) .pipe else if (is_hook) .{ .file = .stderr() } else if (logs[0]) |log| .{ .file = log } else .inherit,
            .stderr = if (is_watched) .pipe else if (logs[1]) |log| .{ .file = log } else .inherit,
            .pgid = if (limits.isSet()) process.own_group else null,
            .request_resource_usage_statistics = !is_hook,
        }) catch |err| {
            try owner.log.print("jig lane: cannot start {s}: {t}\n", .{ result.program, err });
            return .{ result, .{ .code = if (err == error.FileNotFound) shim.EXIT_NOT_FOUND else shim.EXIT_DENIED } };
        };
        // Whatever fails from here on, the command does not go on without us.
        errdefer process.abandon(io, &child, if (limits.isSet()) .group else .process);
        if (!is_hook) {
            self.receipt.checkpoint = .started;
            try self.save();
        }
        if (limits.isSet()) return self.watch(&child, limits, result, begin);
        signals.follow(&child);
        const term = term: {
            if (!is_copied) {
                defer signals.unfollow();
                break :term try child.wait(io);
            }
            var relay: Relay = .{ .gpa = owner.gpa, .from = child.stdout.?, .to = .stderr() };
            // Otherwise `wait` closes the pipe before it is empty.
            child.stdout = null;
            defer relay.deinit(io);
            break :term try relay.wait(io, &child);
        };
        result.duration_ms = since(io, begin);
        if (!is_hook) self.receipt.memory_peak_bytes = process.peakOf(&child);
        switch (term) {
            .exited => |code| {
                result.exit_code = code;
                return .{ result, .{ .code = code } };
            },
            .signal => |signal| {
                result.signal = std.enums.tagName(std.posix.SIG, signal) orelse "unknown";
                return .{ result, .{ .signal = signal } };
            },
            .stopped, .unknown => return .{ result, .{ .code = shim.EXIT_DENIED } },
        }
    }

    /// Waits for a command that has a time limit, and stops all of it at the end.
    fn watch(self: *Lane, child: *std.process.Child, limits: process.Limits, started: receipt_ns.Command, begin: Io.Timestamp) !struct { receipt_ns.Command, Outcome } {
        const owner = self.owner;
        const io = owner.io;
        var result = started;
        signals.followGroup(child);
        // `watch` closes them.
        const outputs: [2]?Io.File = .{ child.stdout, child.stderr };
        child.stdout = null;
        child.stderr = null;
        var terminal: ?Terminal = .find(io);
        const ending = ending: {
            defer signals.unfollow();
            break :ending try process.watch(io, child.id.?, .{
                .limits = limits,
                .sink = self.tee.sink(),
                .outputs = outputs,
                .terminal = if (terminal) |*own| own else null,
            });
        };
        const ended = try process.reap(io, child);
        result.duration_ms = since(io, begin);
        self.receipt.memory_peak_bytes = ended.memory_peak_bytes;
        if (ending != .exited) {
            if (ended.signal) |signal| result.signal = std.enums.tagName(std.posix.SIG, signal) orelse "unknown";
            return .{ result, .{ .stopped = ending } };
        }
        if (ended.signal) |signal| {
            result.signal = std.enums.tagName(std.posix.SIG, signal) orelse "unknown";
            self.is_interrupted = if (terminal) |*own| own.isInterrupt(signal) else false;
            return .{ result, .{ .signal = signal } };
        }
        result.exit_code = ended.exit_code;
        return .{ result, .{ .code = ended.exit_code.? } };
    }
};

/// Other users have no business in a lane.
const private_dir: Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

fn since(io: Io, start: Io.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(Io.Clock.awake.now(io)).toMilliseconds()));
}
