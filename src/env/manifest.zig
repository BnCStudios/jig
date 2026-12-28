//! The manifest `env.zon`: which tools a project needs, and where each platform
//! gets them. Nothing here knows any tool or language, or performs I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_path = "env.zon";
/// Largest manifest read.
pub const MAX_MANIFEST_BYTES: usize = 1024 * 1024;
/// Longest name of a tool and longest version. Both become directories.
pub const MAX_NAME_BYTES: usize = 64;

pub const Format = enum { raw, @"tar.gz", @"tar.xz", zip };

/// What one platform gets.
pub const Artifact = struct {
    /// As in `x86_64-windows` or `aarch64-macos`.
    platform: []const u8,
    /// An `http` or `https` address. Either this or `path` has to be there.
    url: ?[]const u8 = null,
    /// A local file. A relative path starts at the directory of the manifest.
    path: ?[]const u8 = null,
    /// Of the file as it is downloaded, in lowercase hex.
    sha256: []const u8,
    format: Format,
    /// The programs, as paths in the archive with `/`. Each gets a launcher with the
    /// name of its file. For `.raw`, the one name that the file gets.
    bin: []const []const u8,

    pub fn source(self: *const Artifact) []const u8 {
        return self.url orelse self.path.?;
    }
};

pub const Tool = struct {
    name: []const u8,
    version: []const u8,
    platforms: []const Artifact,

    pub fn artifactFor(self: *const Tool, platform: []const u8) ?*const Artifact {
        for (self.platforms) |*artifact| if (std.mem.eql(u8, artifact.platform, platform)) return artifact;
        return null;
    }
};

pub const Manifest = struct {
    version: u32,
    tools: []const Tool,
};

/// Parses and validates a manifest. What is wrong with it goes to `log`.
pub fn parse(gpa: Allocator, arena: Allocator, source: [:0]const u8, path: []const u8, log: *Io.Writer) !Manifest {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(Manifest, .{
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
            return error.InvalidManifest;
        },
    };
    if (try findProblem(arena, &manifest)) |problem| {
        try log.print("{s}: {s}\n", .{ path, problem });
        return error.InvalidManifest;
    }
    return manifest;
}

/// The first reason not to use `manifest`, or null.
fn findProblem(arena: Allocator, manifest: *const Manifest) !?[]const u8 {
    if (manifest.version != 1) return try arena.print("version {d} is not known; write 1", .{manifest.version});
    for (manifest.tools, 0..) |*tool, i| {
        if (!isName(tool.name)) return try arena.print("'{s}' cannot be the name of a tool", .{tool.name});
        if (!isName(tool.version)) return try arena.print("{s}: '{s}' cannot be a version", .{ tool.name, tool.version });
        for (manifest.tools[0..i]) |*other| if (std.ascii.eqlIgnoreCase(tool.name, other.name)) {
            return try arena.print("{s}: listed twice", .{tool.name});
        };
        for (tool.platforms, 0..) |*artifact, j| {
            if (findArtifactProblem(artifact)) |problem| {
                return try arena.print("{s}, {s}: {s}", .{ tool.name, artifact.platform, problem });
            }
            for (tool.platforms[0..j]) |*other| if (std.mem.eql(u8, artifact.platform, other.platform)) {
                return try arena.print("{s}, {s}: platform listed twice", .{ tool.name, artifact.platform });
            };
            for (artifact.bin, 0..) |bin, k| {
                const name = launcherName(artifact.platform, bin);
                const is_taken = for (artifact.bin[0..k]) |other| {
                    if (std.ascii.eqlIgnoreCase(name, launcherName(artifact.platform, other))) break true;
                } else for (manifest.tools[0..i]) |*other| {
                    const theirs = other.artifactFor(artifact.platform) orelse continue;
                    const is_same = for (theirs.bin) |their_bin| {
                        if (std.ascii.eqlIgnoreCase(name, launcherName(artifact.platform, their_bin))) break true;
                    } else false;
                    if (is_same) break true;
                } else false;
                if (is_taken) return try arena.print("{s}, {s}: two programs are called '{s}'", .{ tool.name, artifact.platform, name });
            }
        }
    }
    return null;
}

fn findArtifactProblem(artifact: *const Artifact) ?[]const u8 {
    if (!isPlatform(artifact.platform)) return "platform must be an architecture and a system, as in x86_64-linux";
    if ((artifact.url == null) == (artifact.path == null)) return "needs either .url or .path";
    if (artifact.url) |url| if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) {
        return ".url must start with https:// or http://";
    };
    if (artifact.path) |path| if (path.len == 0) return ".path is empty";
    if (!isSha256(artifact.sha256)) return ".sha256 must be 64 lowercase hex digits";
    if (artifact.bin.len == 0) return ".bin names no program";
    for (artifact.bin) |bin| {
        if (!isPlainPath(bin)) return ".bin must be relative paths with /, without . and ..";
        if (!isName(launcherName(artifact.platform, bin))) return ".bin has a file name that no launcher can have";
    }
    if (artifact.format == .raw and (artifact.bin.len != 1 or std.mem.findScalar(u8, artifact.bin[0], '/') != null)) {
        return ".raw is one file, so .bin must be one name";
    }
    return null;
}

/// The name by which a program is called: its file name, on Windows without the
/// extension that the system adds itself.
pub fn launcherName(platform: []const u8, bin: []const u8) []const u8 {
    const name = std.fs.path.basenamePosix(bin);
    if (!std.mem.endsWith(u8, platform, "-windows")) return name;
    const extension = std.fs.path.extension(name);
    for ([_][]const u8{ ".exe", ".cmd", ".bat", ".com" }) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return name[0 .. name.len - extension.len];
    }
    return name;
}

/// Whether `name` can be a directory on every system.
fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_BYTES) return false;
    if (name[0] == '.' or name[name.len - 1] == '.') return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '+', '-' => {},
        else => return false,
    };
    return true;
}

fn isPlatform(platform: []const u8) bool {
    const arch, const os = std.mem.cut(u8, platform, "-") orelse return false;
    return std.meta.stringToEnum(std.Target.Cpu.Arch, arch) != null and std.meta.stringToEnum(std.Target.Os.Tag, os) != null;
}

pub fn isSha256(text: []const u8) bool {
    if (text.len != std.crypto.hash.sha2.Sha256.digest_length * 2) return false;
    for (text) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn isPlainPath(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |byte| if (byte < ' ' or byte == '\\' or byte == ':') return false;
    }
    return true;
}

const testing = std.testing;
const digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn expectParse(expected: ?[]const u8, source: [:0]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    const result = parse(testing.allocator, arena_state.allocator(), source, "env.zon", &log.writer);
    errdefer std.debug.print("{s}\n", .{log.written()});
    if (expected) |text| {
        try testing.expectError(error.InvalidManifest, result);
        try testing.expect(std.mem.find(u8, log.written(), text) != null);
    } else _ = try result;
}

/// A manifest with one tool, whose artifact for x86_64-linux has `fields`.
fn oneTool(comptime fields: []const u8) [:0]const u8 {
    return ".{ .version = 1, .tools = .{.{ .name = \"a\", .version = \"1\", .platforms = .{.{ .platform = \"x86_64-linux\", " ++ fields ++ " }} }} }";
}

test "a manifest names tools of any kind" {
    try expectParse(null, ".{ .version = 1, .tools = .{} }");
    try expectParse(null,
        \\.{
        \\    .version = 1,
        \\    .tools = .{
        \\        .{ .name = "go", .version = "1.25.0", .platforms = .{
        \\            .{ .platform = "x86_64-linux", .url = "https://example.com/go.tar.gz", .sha256 =
    ++ " \"" ++ digest ++ "\", .format = .@\"tar.gz\", .bin = .{ \"go/bin/go\", \"go/bin/gofmt\" } },\n" ++
        \\            .{ .platform = "x86_64-windows", .url = "https://example.com/go.zip", .sha256 =
    ++ " \"" ++ digest ++ "\", .format = .zip, .bin = .{ \"go/bin/go.exe\" } },\n" ++
        \\        } },
        \\        .{ .name = "jq", .version = "1.8+b", .platforms = .{
        \\            .{ .platform = "x86_64-linux", .path = "vendor/jq", .sha256 =
    ++ " \"" ++ digest ++ "\", .format = .raw, .bin = .{\"jq\"} },\n} },\n} }");
}

test "a manifest that cannot be held to is an error" {
    const sha = ".sha256 = \"" ++ digest ++ "\", ";
    const rest = sha ++ ".format = .zip, .bin = .{\"a\"}";
    try expectParse(null, oneTool(".path = \"a\", " ++ rest));
    try expectParse("version 2", ".{ .version = 2, .tools = .{} }");
    try expectParse("env.zon", ".{ .version = 1 }");
    try expectParse("either .url or .path", oneTool(rest));
    try expectParse("either .url or .path", oneTool(".path = \"a\", .url = \"https://b\", " ++ rest));
    try expectParse("https://", oneTool(".url = \"ftp://b\", " ++ rest));
    try expectParse("64 lowercase", oneTool(".path = \"a\", .sha256 = \"ab\", .format = .zip, .bin = .{\"a\"}"));
    try expectParse("names no program", oneTool(".path = \"a\", " ++ sha ++ ".format = .zip, .bin = .{}"));
    try expectParse("called 'A'", oneTool(".path = \"a\", " ++ sha ++ ".format = .zip, .bin = .{ \"a\", \"b/A\" }"));
    try expectParse("one name", oneTool(".path = \"a\", " ++ sha ++ ".format = .raw, .bin = .{\"b/a\"}"));
    inline for (.{ "../a", "/a", "a//b", "a/./b", "a\\\\b", "c:a", "" }) |bin| {
        try expectParse("relative paths", oneTool(".path = \"a\", " ++ sha ++ ".format = .zip, .bin = .{\"" ++ bin ++ "\"}"));
    }
    const nothing = ".platforms = .{} }";
    try expectParse("listed twice", ".{ .version = 1, .tools = .{ .{ .name = \"a\", .version = \"1\", " ++ nothing ++ ", .{ .name = \"A\", .version = \"2\", " ++ nothing ++ " } }");
    try expectParse("name of a tool", ".{ .version = 1, .tools = .{.{ .name = \"../a\", .version = \"1\", " ++ nothing ++ "} }");
    try expectParse("be a version", ".{ .version = 1, .tools = .{.{ .name = \"a\", .version = \"..\", " ++ nothing ++ "} }");
}

test "a launcher has the name that people type" {
    try testing.expectEqualStrings("rg", launcherName("x86_64-windows", "ripgrep/rg.exe"));
    try testing.expectEqualStrings("npm", launcherName("x86_64-windows", "npm.CMD"));
    try testing.expectEqualStrings("python3.13", launcherName("x86_64-windows", "python3.13.exe"));
    try testing.expectEqualStrings("run.exe", launcherName("x86_64-linux", "bin/run.exe"));
}
