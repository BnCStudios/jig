//! The store of tools, and what a project has of it.
//!
//!     <data>/<name>/<version>/<hash>/files/...      what the archive held
//!     <data>/<name>/<version>/<hash>/receipt.json   the hash of each file of it
//!     <project>/.jig-env/bin/<program>              launchers, to put into `PATH`
//!     <project>/.jig-env/env.json                   where each launcher leads
//!
//! A tool is built in `<data>/.staging` and renamed into place, so it is there as a
//! whole or not at all. `<data>/.lock` is held meanwhile.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const Sha256 = std.crypto.hash.sha2.Sha256;
const manifests = @import("manifest.zig");
const unpacking = @import("unpack.zig");
const Artifact = manifests.Artifact;
const Manifest = manifests.Manifest;
const Tool = manifests.Tool;

pub const state_dir = ".jig-env";
pub const bin_dir = state_dir ++ "/bin";
const state_path = state_dir ++ "/env.json";
const receipt_name = "receipt.json";
const lock_name = ".lock";
const staging_name = ".staging";

const MAX_STATE_BYTES: usize = 16 * 1024 * 1024;
const MAX_RECEIPT_BYTES: usize = 512 * 1024 * 1024;
/// A tool with more damage than this is described well enough.
const MAX_FINDINGS_PER_TOOL: usize = 8;
const BUFFER_BYTES: usize = 64 * 1024;
/// Files hashed at once. A toolchain can have 20000, and most of the time goes into
/// opening them.
const MAX_WORKERS: usize = 8;
/// Hex digits of the hash in the path. The receipt has all of them.
const PATH_DIGITS: usize = 16;
/// A virus scanner can hold new files open for a moment, which blocks a rename.
const RENAME_TRIES: usize = 40;
const RENAME_PAUSE_MS: i64 = 50;

const is_windows = builtin.os.tag == .windows;
pub const native_platform = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag);

pub const Receipt = struct {
    version: u32,
    name: []const u8,
    tool_version: []const u8,
    platform: []const u8,
    source: []const u8,
    /// Of the archive.
    sha256: []const u8,
    files: []const unpacking.Entry,
};

pub const Launcher = struct {
    name: []const u8,
    /// Absolute path of the program.
    target: []const u8,
    /// Of the launcher itself.
    sha256: []const u8,
};

pub const State = struct {
    version: u32,
    data_dir: []const u8,
    launchers: []const Launcher,

    fn find(self: *const State, name: []const u8) ?*const Launcher {
        for (self.launchers) |*launcher| if (std.mem.eql(u8, launcher.name, name)) return launcher;
        return null;
    }
};

pub const Context = struct {
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    environ: *const Environ.Map,
    /// Absolute path of the directory with the manifest.
    project: []const u8,
    /// Gets a line for everything that takes time or fails.
    log: *Io.Writer,

    fn say(self: *const Context, comptime format: []const u8, args: anytype) !void {
        try self.log.print("jig-env: " ++ format ++ "\n", args);
        try self.log.flush();
    }
};

/// Where tools go when nobody says otherwise. It is a place for data and not a cache,
/// because cleaning a cache would take the compilers away.
pub fn defaultDataDir(arena: Allocator, environ: *const Environ.Map, os: std.Target.Os.Tag) ![]const u8 {
    if (os == .windows) {
        const local = environ.get("LOCALAPPDATA") orelse return error.NoDataDir;
        if (!std.fs.path.isAbsoluteWindows(local)) return error.NoDataDir;
        return std.fs.path.join(arena, &.{ local, "jig", "toolchains" });
    }
    // The XDG specification says to ignore a relative path.
    if (environ.get("XDG_DATA_HOME")) |data| if (std.fs.path.isAbsolutePosix(data)) {
        return std.fs.path.join(arena, &.{ data, "jig", "toolchains" });
    };
    const home = environ.get("HOME") orelse return error.NoDataDir;
    if (!std.fs.path.isAbsolutePosix(home)) return error.NoDataDir;
    return std.fs.path.join(arena, &.{ home, ".local", "share", "jig", "toolchains" });
}

/// Whether `path` has a directory `.cache` in it, which people and tools empty.
pub fn isCachePath(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (std.ascii.eqlIgnoreCase(part, ".cache")) return true;
    return false;
}

/// Brings every tool of `manifest` into `data_dir`, checks those that are there, and
/// writes the launchers of the project. `self_exe` is this program.
pub fn sync(ctx: *const Context, manifest: *const Manifest, data_dir: []const u8, self_exe: []const u8) !void {
    const io = ctx.io;
    // Before anything is fetched, so that a tool without an artifact costs nothing.
    for (manifest.tools) |*tool| if (tool.artifactFor(native_platform) == null) {
        try ctx.say("{s} {s}: env.zon has nothing for {s}", .{ tool.name, tool.version, native_platform });
        return error.NoArtifact;
    };
    if (isCachePath(data_dir)) return refuseCache(ctx, data_dir);
    try Io.Dir.cwd().createDirPath(io, data_dir);
    // Also when a link leads there.
    const root = try Io.Dir.cwd().realPathFileAlloc(io, data_dir, ctx.arena);
    if (isCachePath(root)) return refuseCache(ctx, root);

    var data = try Io.Dir.cwd().openDir(io, root, .{});
    defer data.close(io);
    var lock = try data.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    for (manifest.tools) |*tool| try syncTool(ctx, data, root, tool, tool.artifactFor(native_platform).?);
    try writeLaunchers(ctx, manifest, root, self_exe);
}

fn refuseCache(ctx: *const Context, path: []const u8) error{ CacheDir, WriteFailed } {
    try ctx.say("{s} is in a cache, which can be emptied at any time; use another --data-dir", .{path});
    return error.CacheDir;
}

fn syncTool(ctx: *const Context, data: Io.Dir, root: []const u8, tool: *const Tool, artifact: *const Artifact) !void {
    const io = ctx.io;
    const entry = try entryPath(ctx.arena, tool, artifact);
    if (data.access(io, entry, .{})) |_| {
        var findings: Findings = .{ .arena = ctx.arena };
        try checkEntry(ctx, try nativeJoin(ctx.arena, &.{ root, entry }), tool, artifact, &findings);
        if (findings.items.items.len == 0) return ctx.say("{s} {s}: verified", .{ tool.name, tool.version });
        for (findings.items.items) |finding| try ctx.say("{s}", .{finding});
        try ctx.say("{s} {s}: damaged, and replaced now", .{ tool.name, tool.version });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // Left behind by a process that was killed. Nobody else is in it, thanks to the lock.
    try data.deleteTree(io, staging_name);
    defer data.deleteTree(io, staging_name) catch {};
    try data.createDirPath(io, staging_name ++ "/scratch");
    try data.createDirPath(io, staging_name ++ "/tree/files");
    {
        var staging = try data.openDir(io, staging_name, .{});
        defer staging.close(io);
        try build(ctx, staging, tool, artifact);
    }
    try data.createDirPath(io, std.fs.path.dirnamePosix(entry).?);
    rename(ctx, data, entry, staging_name ++ "/old") catch |err| if (err != error.FileNotFound) return err;
    try rename(ctx, data, staging_name ++ "/tree", entry);
    try ctx.say("{s} {s}: installed", .{ tool.name, tool.version });
}

/// Makes `tree` in `staging` from the archive, once its hash is right.
fn build(ctx: *const Context, staging: Io.Dir, tool: *const Tool, artifact: *const Artifact) !void {
    const io = ctx.io;
    var scratch = try staging.openDir(io, "scratch", .{});
    defer scratch.close(io);
    var file = if (artifact.url) |url| file: {
        var file = try scratch.createFile(io, "download", .{ .read = true });
        errdefer file.close(io);
        try ctx.say("{s} {s}: fetching {s}", .{ tool.name, tool.version, url });
        fetch(ctx, url, file) catch |err| {
            try ctx.say("{s} {s}: cannot fetch {s}: {t}", .{ tool.name, tool.version, url, err });
            return err;
        };
        break :file file;
    } else file: {
        const path = try std.fs.path.resolve(ctx.arena, &.{ ctx.project, artifact.path.? });
        break :file Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            try ctx.say("{s} {s}: cannot read {s}: {t}", .{ tool.name, tool.version, path, err });
            return err;
        };
    };
    defer file.close(io);

    const actual = try hashFile(io, file);
    if (!std.mem.eql(u8, &actual, artifact.sha256)) {
        try ctx.say("{s} {s}: SHA-256 is {s}, but env.zon says {s}", .{ tool.name, tool.version, &actual, artifact.sha256 });
        return error.HashMismatch;
    }
    var files = try staging.openDir(io, "tree/files", .{});
    defer files.close(io);
    const entries = unpacking.unpack(ctx.gpa, io, ctx.arena, file, artifact.format, artifact.bin[0], files, scratch) catch |err| {
        try ctx.say("{s} {s}: cannot unpack {s}: {t}", .{ tool.name, tool.version, artifact.source(), err });
        return err;
    };
    for (artifact.bin) |bin| {
        const stat: ?Io.File.Stat = files.statFile(io, bin, .{}) catch null;
        if (stat == null or stat.?.kind != .file) {
            try ctx.say("{s} {s}: the archive has no file {s}", .{ tool.name, tool.version, bin });
            return error.ProgramMissing;
        }
        // A zip made on Windows does not say which files are programs.
        if (Io.File.Permissions.has_executable_bit) try files.setFilePermissions(io, bin, .fromMode(stat.?.permissions.toMode() | 0o111), .{});
    }
    try writeJson(io, staging, "tree/" ++ receipt_name, Receipt{
        .version = 1,
        .name = tool.name,
        .tool_version = tool.version,
        .platform = artifact.platform,
        .source = artifact.source(),
        .sha256 = artifact.sha256,
        .files = entries,
    });
}

/// Writes the body to `file` as the server sends it. An encoding is not undone, since
/// the pinned hash is that of the file.
fn fetch(ctx: *const Context, url: []const u8, file: Io.File) !void {
    var client: std.http.Client = .{ .allocator = ctx.gpa, .io = ctx.io };
    defer client.deinit();
    try client.initDefaultProxies(ctx.arena, ctx.environ);
    var request = try client.request(.GET, try .parse(url), .{
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .keep_alive = false,
    });
    defer request.deinit();
    try request.sendBodiless();
    var redirects: [8 * 1024]u8 = undefined;
    var response = try request.receiveHead(&redirects);
    if (response.head.status != .ok) {
        try ctx.say("the server answered {d}", .{@backingInt(response.head.status)});
        return error.BadStatus;
    }
    var transfer: [BUFFER_BYTES]u8 = undefined;
    var buffer: [BUFFER_BYTES]u8 = undefined;
    var writer = file.writer(ctx.io, &buffer);
    _ = response.reader(&transfer).streamRemaining(&writer.interface) catch |err| switch (err) {
        error.WriteFailed => return writer.err orelse err,
        error.ReadFailed => return response.bodyErr() orelse err,
    };
    try writer.interface.flush();
}

fn rename(ctx: *const Context, dir: Io.Dir, from: []const u8, to: []const u8) !void {
    for (0..RENAME_TRIES) |_| {
        return dir.rename(from, dir, to, ctx.io) catch |err| {
            if (!is_windows or err != error.AccessDenied) return err;
            try ctx.io.sleep(.fromMilliseconds(RENAME_PAUSE_MS), .awake);
            continue;
        };
    }
    try ctx.say("cannot rename {s} to {s}, because something in it is in use", .{ from, to });
    return error.AccessDenied;
}

fn writeLaunchers(ctx: *const Context, manifest: *const Manifest, root: []const u8, self_exe: []const u8) !void {
    const io = ctx.io;
    const arena = ctx.arena;
    var project = try Io.Dir.cwd().openDir(io, ctx.project, .{});
    defer project.close(io);
    try project.createDirPath(io, bin_dir);
    try project.writeFile(io, .{ .sub_path = state_dir ++ "/.gitignore", .data = "*\n" });

    // A batch file would break some arguments, and `CreateProcess` does not find it. So
    // on Windows each launcher is this program, which looks up its name, see `findTarget`.
    const program = if (is_windows) try Io.Dir.cwd().readFileAlloc(io, self_exe, arena, .limited(MAX_RECEIPT_BYTES)) else "";
    var launchers: std.ArrayList(Launcher) = .empty;
    for (manifest.tools) |*tool| {
        const artifact = tool.artifactFor(native_platform).?;
        for (artifact.bin) |bin| {
            const name = manifests.launcherName(native_platform, bin);
            const target = try targetPath(arena, root, tool, artifact, bin);
            const content = if (is_windows) program else try makeScript(arena, target);
            const digest = hashBytes(content);
            const path = try launcherPath(arena, name);
            const is_there = if (hashPath(io, project, path)) |old| std.mem.eql(u8, &old, &digest) else |_| false;
            // One that runs cannot be replaced on Windows, so it is only done if needed.
            if (!is_there) {
                const new = state_dir ++ "/launcher.new";
                try project.writeFile(io, .{ .sub_path = new, .data = content, .flags = .{ .permissions = .executable_file } });
                try rename(ctx, project, new, path);
            }
            try launchers.append(arena, .{ .name = name, .target = target, .sha256 = try arena.dupe(u8, &digest) });
        }
    }
    const old: ?State = readState(ctx) catch null;
    const state: State = .{ .version = 1, .data_dir = root, .launchers = launchers.items };
    try writeJson(io, project, state_dir ++ "/env.json.new", state);
    try rename(ctx, project, state_dir ++ "/env.json.new", state_path);

    // Launchers of tools that the manifest no longer has.
    if (old) |known| for (known.launchers) |launcher| {
        if (state.find(launcher.name) != null or std.mem.findAny(u8, launcher.name, "/\\:") != null) continue;
        project.deleteFile(io, try launcherPath(arena, launcher.name)) catch |err| if (err != error.FileNotFound) return err;
    };
}

fn makeScript(arena: Allocator, target: []const u8) ![]const u8 {
    const quoted = try std.mem.replaceOwned(u8, arena, target, "'", "'\\''");
    return arena.print("#!/bin/sh\nexec '{s}' \"$@\"\n", .{quoted});
}

/// What is wrong with the tools of a project.
pub const Findings = struct {
    arena: Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn add(self: *Findings, comptime format: []const u8, args: anytype) !void {
        try self.items.append(self.arena, try self.arena.print(format, args));
    }
};

pub const Depth = enum {
    /// Whether the launchers are those of the manifest, and lead somewhere.
    launchers,
    /// Also every file of every tool, against its receipt.
    contents,
};

/// Compares the project with `manifest`, and changes nothing.
pub fn check(ctx: *const Context, manifest: *const Manifest, depth: Depth) !Findings {
    const io = ctx.io;
    var findings: Findings = .{ .arena = ctx.arena };
    const state = readState(ctx) catch |err| {
        if (err == error.FileNotFound) {
            try findings.add("{s} is missing; run jig-env sync", .{state_path});
        } else try findings.add("{s} cannot be used: {t}; run jig-env sync", .{ state_path, err });
        return findings;
    };
    var project = try Io.Dir.cwd().openDir(io, ctx.project, .{});
    defer project.close(io);
    for (manifest.tools) |*tool| {
        const artifact = tool.artifactFor(native_platform) orelse {
            try findings.add("{s} {s}: env.zon has nothing for {s}", .{ tool.name, tool.version, native_platform });
            continue;
        };
        for (artifact.bin) |bin| try checkLauncher(ctx, project, &state, tool, artifact, bin, depth, &findings);
        if (depth == .launchers) continue;
        const entry = try nativeJoin(ctx.arena, &.{ state.data_dir, try entryPath(ctx.arena, tool, artifact) });
        try checkEntry(ctx, entry, tool, artifact, &findings);
    }
    return findings;
}

fn checkLauncher(
    ctx: *const Context,
    project: Io.Dir,
    state: *const State,
    tool: *const Tool,
    artifact: *const Artifact,
    bin: []const u8,
    depth: Depth,
    findings: *Findings,
) !void {
    const io = ctx.io;
    const name = manifests.launcherName(native_platform, bin);
    const launcher = state.find(name) orelse {
        return findings.add("{s} {s}: no launcher for {s}; run jig-env sync", .{ tool.name, tool.version, name });
    };
    const path = try launcherPath(ctx.arena, name);
    if (depth == .launchers) {
        project.access(io, path, .{}) catch return findings.add("{s}: launcher is missing; run jig-env sync", .{path});
    } else {
        const digest = hashPath(io, project, path) catch |err| return findings.add("{s}: cannot read the launcher: {t}", .{ path, err });
        if (!std.mem.eql(u8, &digest, launcher.sha256)) try findings.add("{s}: launcher was changed", .{path});
    }
    if (isCachePath(launcher.target)) try findings.add("{s} {s}: {s} is inside of .cache", .{ tool.name, tool.version, launcher.target });
    if (!std.mem.eql(u8, launcher.target, try targetPath(ctx.arena, state.data_dir, tool, artifact, bin))) {
        return findings.add("{s} {s}: {s} leads to {s}, which env.zon does not pin; run jig-env sync", .{ tool.name, tool.version, name, launcher.target });
    }
    const real = Io.Dir.cwd().realPathFileAlloc(io, launcher.target, ctx.arena) catch |err| {
        return findings.add("{s} {s}: {s} is missing: {t}", .{ tool.name, tool.version, launcher.target, err });
    };
    if (isCachePath(real) and !isCachePath(launcher.target)) {
        try findings.add("{s} {s}: {s} is a link into .cache", .{ tool.name, tool.version, launcher.target });
    }
    if (Io.File.Permissions.has_executable_bit) Io.Dir.cwd().access(io, launcher.target, .{ .execute = true }) catch {
        try findings.add("{s} {s}: {s} cannot be executed", .{ tool.name, tool.version, launcher.target });
    };
}

/// Compares one tool of the store with its receipt, and that with the manifest. Files
/// that a tool has added since are not findings.
fn checkEntry(ctx: *const Context, entry: []const u8, tool: *const Tool, artifact: *const Artifact, findings: *Findings) !void {
    const io = ctx.io;
    const label = try ctx.arena.print("{s} {s}", .{ tool.name, tool.version });
    var dir = Io.Dir.cwd().openDir(io, entry, .{}) catch |err| return findings.add("{s}: cannot open {s}: {t}", .{ label, entry, err });
    defer dir.close(io);
    const receipt = readJson(Receipt, io, ctx.arena, dir, receipt_name, MAX_RECEIPT_BYTES) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return findings.add("{s}: cannot read its receipt: {t}", .{ label, err }),
    };
    if (receipt.version != 1) return findings.add("{s}: receipt has another version", .{label});
    if (!std.mem.eql(u8, receipt.sha256, artifact.sha256)) {
        return findings.add("{s}: receipt has SHA-256 {s}, but env.zon says {s}", .{ label, receipt.sha256, artifact.sha256 });
    }
    for (artifact.bin) |bin| {
        const is_known = for (receipt.files) |file| {
            if (std.mem.eql(u8, file.path, bin)) break true;
        } else false;
        // Below a link to a directory, it has another path in the receipt.
        if (!is_known) dir.access(io, try ctx.arena.print("files/{s}", .{bin}), .{}) catch {
            try findings.add("{s}: receipt does not have {s}", .{ label, bin });
        };
    }
    var files = dir.openDir(io, "files", .{}) catch |err| return findings.add("{s}: cannot open its files: {t}", .{ label, err });
    defer files.close(io);
    const problems = try ctx.arena.alloc(?[]const u8, receipt.files.len);
    @memset(problems, null);
    var next: std.atomic.Value(usize) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..@min(MAX_WORKERS, receipt.files.len)) |_| group.async(io, checkNext, .{ io, files, receipt.files, problems, &next });
    try group.await(io);
    var damaged: usize = 0;
    for (receipt.files, problems) |file, found| {
        const problem = found orelse continue;
        damaged += 1;
        if (damaged > MAX_FINDINGS_PER_TOOL) return findings.add("{s}: more files are damaged", .{label});
        try findings.add("{s}: {s}: {s}", .{ label, file.path, problem });
    }
}

fn checkNext(io: Io, dir: Io.Dir, files: []const unpacking.Entry, problems: []?[]const u8, next: *std.atomic.Value(usize)) void {
    while (true) {
        const index = next.fetchAdd(1, .monotonic);
        if (index >= files.len) return;
        problems[index] = findFileProblem(io, dir, &files[index]);
    }
}

fn findFileProblem(io: Io, dir: Io.Dir, file: *const unpacking.Entry) ?[]const u8 {
    if (file.link) |target| return if (isLinkTo(io, dir, file.path, target)) null else "link is missing or was changed";
    const digest = hashPath(io, dir, file.path) catch |err| return @errorName(err);
    return if (std.mem.eql(u8, &digest, file.sha256 orelse "")) null else "does not match the SHA-256 of its receipt";
}

fn isLinkTo(io: Io, dir: Io.Dir, path: []const u8, target: []const u8) bool {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.readLink(io, path, &buffer) catch return false;
    if (is_windows) std.mem.replaceScalar(u8, buffer[0..len], '\\', '/');
    return std.mem.eql(u8, buffer[0..len], target);
}

/// For a launcher on Windows: the program that `self_exe` stands for. Null when this is
/// `jig-env` itself.
pub fn findTarget(io: Io, arena: Allocator, self_exe: []const u8) !?[]const u8 {
    const bin = std.fs.path.dirname(self_exe) orelse return null;
    const state_parent = std.fs.path.dirname(bin) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(bin), "bin") or !std.mem.eql(u8, std.fs.path.basename(state_parent), state_dir)) return null;
    var dir = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(state_parent) orelse return null, .{});
    defer dir.close(io);
    const state = try readJson(State, io, arena, dir, state_path, MAX_STATE_BYTES);
    const name = std.fs.path.stem(self_exe);
    for (state.launchers) |launcher| if (std.ascii.eqlIgnoreCase(launcher.name, name)) return launcher.target;
    return error.UnknownLauncher;
}

fn readState(ctx: *const Context) !State {
    var project = try Io.Dir.cwd().openDir(ctx.io, ctx.project, .{});
    defer project.close(ctx.io);
    const state = try readJson(State, ctx.io, ctx.arena, project, state_path, MAX_STATE_BYTES);
    if (state.version != 1) return error.UnknownVersion;
    return state;
}

fn readJson(comptime T: type, io: Io, arena: Allocator, dir: Io.Dir, path: []const u8, max_bytes: usize) !T {
    const text = try dir.readFileAlloc(io, path, arena, .limited(max_bytes));
    return std.json.parseFromSliceLeaky(T, arena, text, .{});
}

fn writeJson(io: Io, dir: Io.Dir, path: []const u8, value: anytype) !void {
    var file = try dir.createFile(io, path, .{});
    defer file.close(io);
    var buffer: [BUFFER_BYTES]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

const Digest = [Sha256.digest_length * 2]u8;

fn hashBytes(bytes: []const u8) Digest {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn hashPath(io: Io, dir: Io.Dir, path: []const u8) !Digest {
    var file = try dir.openFile(io, path, .{});
    defer file.close(io);
    return hashFile(io, file);
}

fn hashFile(io: Io, file: Io.File) !Digest {
    var hasher: Sha256 = .init(.{});
    var buffer: [BUFFER_BYTES]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const len = try file.readPositionalAll(io, &buffer, offset);
        hasher.update(buffer[0..len]);
        offset += len;
        if (len < buffer.len) return std.fmt.bytesToHex(hasher.finalResult(), .lower);
    }
}

/// From the store, with `/`.
fn entryPath(arena: Allocator, tool: *const Tool, artifact: *const Artifact) ![]const u8 {
    return arena.print("{s}/{s}/{s}", .{ tool.name, tool.version, artifact.sha256[0..PATH_DIGITS] });
}

fn targetPath(arena: Allocator, root: []const u8, tool: *const Tool, artifact: *const Artifact, bin: []const u8) ![]const u8 {
    return nativeJoin(arena, &.{ root, try entryPath(arena, tool, artifact), "files", bin });
}

fn nativeJoin(arena: Allocator, parts: []const []const u8) ![]const u8 {
    const path = try std.fs.path.join(arena, parts);
    if (is_windows) std.mem.replaceScalar(u8, path, '/', '\\');
    return path;
}

/// From the project.
pub fn launcherPath(arena: Allocator, name: []const u8) ![]const u8 {
    return arena.print("{s}/{s}{s}", .{ bin_dir, name, if (is_windows) ".exe" else "" });
}

const testing = std.testing;

/// A project and a store in a directory of their own. Its tool is a file `tool`.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    environ: Environ.Map,
    log: Io.Writer.Allocating,
    ctx: Context,
    root: []const u8,
    tools: [1]Tool,
    artifacts: [1]Artifact,

    const program = "the program";

    fn init() !*Fixture {
        const io = testing.io;
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.environ = .init(arena);
        self.log = .init(arena);
        try self.tmp.dir.createDirPath(io, "project");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "project/download", .data = program });
        try self.tmp.dir.writeFile(io, .{ .sub_path = "jig-env", .data = "launcher" });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", arena);
        self.artifacts = .{.{
            .platform = native_platform,
            .path = "download",
            .sha256 = try arena.dupe(u8, &hashBytes(program)),
            .format = .raw,
            .bin = &.{"tool"},
        }};
        self.tools = .{.{ .name = "tool", .version = "1.0", .platforms = &self.artifacts }};
        self.ctx = .{
            .gpa = testing.allocator,
            .io = io,
            .arena = arena,
            .environ = &self.environ,
            .project = try std.fs.path.join(arena, &.{ self.root, "project" }),
            .log = &self.log.writer,
        };
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn sync(self: *Fixture, data: []const u8) !void {
        const arena = self.arena.allocator();
        self.log.clearRetainingCapacity();
        const manifest: Manifest = .{ .version = 1, .tools = &self.tools };
        return hydrate(&self.ctx, &manifest, try std.fs.path.join(arena, &.{ self.root, data }), try std.fs.path.join(arena, &.{ self.root, "jig-env" }));
    }
    const hydrate = @import("hydrate.zig").sync;

    fn entry(self: *Fixture, path: []const u8) ![]const u8 {
        return self.arena.allocator().print("data/{s}/{s}", .{ try entryPath(self.arena.allocator(), &self.tools[0], &self.artifacts[0]), path });
    }

    fn exists(self: *Fixture, path: []const u8) bool {
        self.tmp.dir.access(testing.io, path, .{}) catch return false;
        return true;
    }

    fn expectLog(self: *Fixture, text: []const u8) !void {
        errdefer std.debug.print("log: {s}\n", .{self.log.written()});
        try testing.expect(std.mem.find(u8, self.log.written(), text) != null);
    }

    /// Expects one finding for each of `texts`, which has it.
    fn expectFindings(self: *Fixture, depth: Depth, texts: []const []const u8) !void {
        const manifest: Manifest = .{ .version = 1, .tools = &self.tools };
        const findings = try check(&self.ctx, &manifest, depth);
        errdefer for (findings.items.items) |finding| std.debug.print("finding: {s}\n", .{finding});
        try testing.expectEqual(texts.len, findings.items.items.len);
        for (texts, findings.items.items) |text, finding| try testing.expect(std.mem.find(u8, finding, text) != null);
    }
};

test "a tool is installed as a whole, with a receipt and a launcher" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.expectFindings(.contents, &.{"run jig-env sync"});
    try f.sync("data");
    try f.expectLog("installed");
    try testing.expect(f.exists(try f.entry("files/tool")));
    try testing.expect(f.exists(try f.entry(receipt_name)));
    try testing.expect(!f.exists("data/" ++ staging_name));
    try f.expectFindings(.contents, &.{});
    try f.expectFindings(.launchers, &.{});
    // The archive is not needed again.
    try f.tmp.dir.deleteFile(testing.io, "project/download");
    try f.sync("data");
    try f.expectLog("verified");
}

test "a wrong SHA-256 leaves nothing behind" {
    const f: *Fixture = try .init();
    defer f.deinit();
    f.artifacts[0].sha256 = &@as([64]u8, @splat('0'));
    try testing.expectError(error.HashMismatch, f.sync("data"));
    try f.expectLog("but env.zon says 0000");
    try testing.expect(!f.exists(try f.entry("")));
    try testing.expect(!f.exists("data/" ++ staging_name));
    try testing.expect(!f.exists("project/" ++ state_dir));
}

test "an archive without the program, or for other platforms only, is an error" {
    const f: *Fixture = try .init();
    defer f.deinit();
    f.artifacts[0].platform = "riscv64-haiku";
    try testing.expectError(error.NoArtifact, f.sync("data"));
    try testing.expect(!f.exists("data"));
    f.artifacts[0].platform = native_platform;

    var tar: Io.Writer.Allocating = .init(f.arena.allocator());
    try tar.ensureUnusedCapacity(BUFFER_BYTES);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compress: std.compress.flate.Compress = try .init(&tar.writer, &window, .gzip, .default);
    var archive: std.tar.Writer = .{ .underlying_writer = &compress.writer };
    try archive.writeFileBytes("other", "text", .{});
    try archive.finishPedantically();
    try compress.finish();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "project/download", .data = tar.written() });
    f.artifacts[0].sha256 = try f.arena.allocator().dupe(u8, &hashBytes(tar.written()));
    f.artifacts[0].format = .@"tar.gz";
    try testing.expectError(error.ProgramMissing, f.sync("data"));
    try testing.expect(!f.exists(try f.entry("")));
}

test "what a killed process left is removed, and damage is found and repaired" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "data/" ++ staging_name ++ "/tree/files/tool");
    try f.sync("data");

    const tool = try f.entry("files/tool");
    try f.tmp.dir.writeFile(io, .{ .sub_path = tool, .data = "the Program" });
    try f.expectFindings(.contents, &.{"does not match the SHA-256 of its receipt"});
    try f.sync("data");
    try f.expectLog("replaced");
    try f.expectFindings(.contents, &.{});

    try f.tmp.dir.deleteFile(io, tool);
    try f.expectFindings(.launchers, &.{"is missing"});
    try f.expectFindings(.contents, &.{ "is missing", "FileNotFound" });
    try f.sync("data");

    try f.tmp.dir.writeFile(io, .{ .sub_path = try f.entry(receipt_name), .data = "{}" });
    try f.expectFindings(.contents, &.{"receipt"});
    try f.sync("data");
    try f.tmp.dir.deleteTree(io, "data");
    try f.expectFindings(.contents, &.{ "is missing", "cannot open" });
    try f.sync("data");
    try f.expectFindings(.contents, &.{});
}

test "launchers follow the manifest" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const io = testing.io;
    const arena = f.arena.allocator();
    try f.sync("data");
    const launcher = try std.fs.path.join(arena, &.{ "project", try launcherPath(arena, "tool") });
    try f.tmp.dir.writeFile(io, .{ .sub_path = launcher, .data = "changed" });
    try f.expectFindings(.contents, &.{"launcher was changed"});
    try f.tmp.dir.deleteFile(io, launcher);
    try f.expectFindings(.contents, &.{"cannot read the launcher"});
    try f.expectFindings(.launchers, &.{"launcher is missing"});

    f.tools[0].version = "2.0";
    try f.sync("data");
    try f.expectFindings(.contents, &.{});
    f.tools[0].version = "1.0";
    try f.expectFindings(.launchers, &.{"does not pin"});
    f.artifacts[0].bin = &.{"other"};
    try f.expectFindings(.launchers, &.{"no launcher for other"});
    // Another program of the same archive, so the store is built again.
    f.tools[0].version = "3.0";
    try f.sync("data");
    try testing.expect(!f.exists(launcher));
    try f.expectFindings(.contents, &.{});
}

test "a cache is no place for tools" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try testing.expectError(error.CacheDir, f.sync(".cache/jig"));
    try testing.expect(!f.exists(".cache"));

    try f.sync("data");
    // As if somebody had moved the store, and told the project.
    const io = testing.io;
    const arena = f.arena.allocator();
    try f.tmp.dir.createDirPath(io, ".cache");
    try f.tmp.dir.rename("data", f.tmp.dir, ".cache/data", io);
    const text = try f.tmp.dir.readFileAlloc(io, "project/" ++ state_path, arena, .limited(MAX_STATE_BYTES));
    var state = try std.json.parseFromSliceLeaky(State, arena, text, .{});
    state.data_dir = try nativeJoin(arena, &.{ f.root, ".cache/data" });
    var launchers = [1]Launcher{state.launchers[0]};
    launchers[0].target = try targetPath(arena, state.data_dir, &f.tools[0], &f.artifacts[0], "tool");
    state.launchers = &launchers;
    try writeJson(io, f.tmp.dir, "project/" ++ state_path, state);
    try f.expectFindings(.contents, &.{"is inside of .cache"});
    try f.expectFindings(.launchers, &.{"is inside of .cache"});
}

test "the default directory holds data on every system" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(arena);
    try testing.expectError(error.NoDataDir, defaultDataDir(arena, &environ, .windows));
    try testing.expectError(error.NoDataDir, defaultDataDir(arena, &environ, .linux));
    try environ.put("LOCALAPPDATA", "C:\\Users\\a\\AppData\\Local");
    try environ.put("HOME", "/home/a");
    try environ.put("XDG_CACHE_HOME", "/home/a/.cache");
    const sep = std.fs.path.sep_str;
    try testing.expectEqualStrings("C:\\Users\\a\\AppData\\Local" ++ sep ++ "jig" ++ sep ++ "toolchains", try defaultDataDir(arena, &environ, .windows));
    const home = "/home/a" ++ sep ++ ".local" ++ sep ++ "share" ++ sep ++ "jig" ++ sep ++ "toolchains";
    for ([_]std.Target.Os.Tag{ .linux, .macos }) |os| try testing.expectEqualStrings(home, try defaultDataDir(arena, &environ, os));
    try environ.put("XDG_DATA_HOME", "relative");
    try testing.expectEqualStrings(home, try defaultDataDir(arena, &environ, .linux));
    try environ.put("XDG_DATA_HOME", "/data");
    try testing.expectEqualStrings("/data" ++ sep ++ "jig" ++ sep ++ "toolchains", try defaultDataDir(arena, &environ, .linux));

    try testing.expect(isCachePath("/home/a/.cache/jig"));
    try testing.expect(isCachePath("C:\\Users\\a\\.Cache"));
    try testing.expect(!isCachePath("/home/a/.local/share/cache/x.cache"));
}

test "a launcher passes arguments on, whatever the path is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("#!/bin/sh\nexec '/a b/it'\\''s' \"$@\"\n", try makeScript(arena_state.allocator(), "/a b/it's"));
}
