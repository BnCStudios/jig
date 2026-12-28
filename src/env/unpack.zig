//! Unpacks an archive whose hash was checked before. Every file is hashed while it is
//! written, so that the receipt says what the disk should hold.
//!
//! Links are created after all files, and must stay inside, so nothing is written
//! through one. An archive with parts that Zig cannot read is an error, never less.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Format = @import("manifest.zig").Format;

/// Most files and links in one archive.
pub const MAX_ENTRIES: usize = 1 << 20;
const BUFFER_BYTES: usize = 64 * 1024;

pub const Entry = struct {
    /// With `/`, from the directory that was unpacked into.
    path: []const u8,
    /// Null for a link.
    sha256: ?[]const u8 = null,
    /// Where a link points.
    link: ?[]const u8 = null,
};

/// Unpacks `file` into the empty directory `dest`. A `.raw` file becomes `raw_name`.
/// `scratch` is an empty directory for files that are not needed afterwards.
pub fn unpack(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    file: Io.File,
    format: Format,
    raw_name: []const u8,
    dest: Io.Dir,
    scratch: Io.Dir,
) ![]const Entry {
    var self: Unpacker = .{ .io = io, .arena = arena, .dest = dest };
    var buffer: [BUFFER_BYTES]u8 = undefined;
    var archive = file.reader(io, &buffer);
    switch (format) {
        .raw => {
            var out = try self.create(raw_name, true);
            defer out.close(io);
            try self.writeFile(raw_name, out, null, &archive.interface);
        },
        .@"tar.gz" => {
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decompress: std.compress.flate.Decompress = .init(&archive.interface, .gzip, &window);
            try self.untar(&decompress.reader);
            // What follows the end of a tar is zeros. The checksum comes after that.
            _ = try decompress.reader.discardRemaining();
            try expectEnd(&archive.interface);
        },
        .@"tar.xz" => {
            // `Decompress` cannot skip, which reading a tar needs, so it goes to a file.
            var tar = try scratch.createFile(io, "archive.tar", .{ .read = true });
            defer tar.close(io);
            try decompressXz(gpa, io, &archive.interface, tar);
            var tar_buffer: [BUFFER_BYTES]u8 = undefined;
            var reader = tar.reader(io, &tar_buffer);
            try self.untar(&reader.interface);
        },
        .zip => try self.unzip(&archive),
    }
    try self.createLinks();
    return self.entries.items;
}

fn decompressXz(gpa: Allocator, io: Io, input: *Io.Reader, tar: Io.File) !void {
    var decompress: std.compress.xz.Decompress = try .init(input, gpa, &.{});
    defer decompress.deinit();
    const reader = &decompress.reader;
    var buffer: [BUFFER_BYTES]u8 = undefined;
    var out = tar.writer(io, &buffer);
    while (true) {
        _ = reader.stream(&out.interface, .unlimited) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return decompress.err orelse err,
            error.WriteFailed => return out.err orelse err,
        };
        // It appends each block, and would keep all of them otherwise.
        if (reader.seek == reader.end) {
            reader.seek = 0;
            reader.end = 0;
        }
    }
    try out.interface.flush();
    try expectEnd(input);
}

/// Several streams in one file are allowed, but only the first one was read.
fn expectEnd(input: *Io.Reader) !void {
    _ = input.peekByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
    return error.DataAfterArchive;
}

const Unpacker = struct {
    io: Io,
    arena: Allocator,
    dest: Io.Dir,
    entries: std.ArrayList(Entry) = .empty,
    links: std.ArrayList(Link) = .empty,

    const Link = struct { path: []const u8, target: []const u8 };

    fn untar(self: *Unpacker, reader: *Io.Reader) !void {
        var name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        var link_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        var entries: std.tar.Iterator = .init(reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
        while (try entries.next()) |entry| {
            const path = try cleanPath(self.arena, entry.name);
            switch (entry.kind) {
                .directory => if (path.len > 0) try self.dest.createDirPath(self.io, path),
                .file => {
                    var out = try self.create(path, entry.mode & 0o111 != 0);
                    defer out.close(self.io);
                    try self.writeFile(path, out, entry.size, reader);
                    entries.unread_file_bytes = 0;
                },
                .sym_link => try self.addLink(path, entry.link_name),
            }
        }
    }

    fn unzip(self: *Unpacker, archive: *Io.File.Reader) !void {
        var name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        var entries: std.zip.Iterator = try .init(archive);
        while (try entries.next()) |entry| {
            if (entry.flags.encrypted) return error.EncryptedArchive;
            const name = try entry.getFilename(archive, &name_buffer, .{ .allow_backslashes = true });
            const path = try cleanPath(self.arena, name);
            if (name[name.len - 1] == '/') {
                if (path.len > 0) try self.dest.createDirPath(self.io, path);
                continue;
            }
            const mode = try unixMode(archive, entry.header_zip_offset);
            if (mode & S_IFMT == S_IFLNK) {
                var target_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                if (entry.uncompressed_size > target_buffer.len) return error.LinkOutside;
                var target: Io.Writer = .fixed(&target_buffer);
                try entry.extractTo(archive, &target);
                try self.addLink(path, target.buffered());
                continue;
            }
            var out = try self.create(path, mode & 0o111 != 0);
            defer out.close(self.io);
            var writer = out.writer(self.io, &.{});
            var buffer: [BUFFER_BYTES]u8 = undefined;
            var hashed = writer.interface.hashed(Sha256.init(.{}), &buffer);
            entry.extractTo(archive, &hashed.writer) catch |err| return writer.err orelse err;
            hashed.writer.flush() catch |err| return writer.err orelse err;
            try self.addFile(path, &hashed.hasher);
        }
    }

    fn create(self: *Unpacker, path: []const u8, is_executable: bool) !Io.File {
        if (path.len == 0) return error.BadPathInArchive;
        if (std.fs.path.dirnamePosix(path)) |parent| try self.dest.createDirPath(self.io, parent);
        // Two files at one path would make the receipt wrong.
        return self.dest.createFile(self.io, path, .{
            .exclusive = true,
            .permissions = if (is_executable) .executable_file else .default_file,
        });
    }

    /// Copies `size` bytes, or all there are, and adds the file with their hash.
    fn writeFile(self: *Unpacker, path: []const u8, out: Io.File, size: ?u64, reader: *Io.Reader) !void {
        var writer = out.writer(self.io, &.{});
        var buffer: [BUFFER_BYTES]u8 = undefined;
        var hashed = writer.interface.hashed(Sha256.init(.{}), &buffer);
        copy(reader, &hashed.writer, size) catch |err| return writer.err orelse err;
        try self.addFile(path, &hashed.hasher);
    }

    fn addFile(self: *Unpacker, path: []const u8, hasher: *Sha256) !void {
        try self.addEntry(.{ .path = path, .sha256 = try self.arena.dupe(u8, &std.fmt.bytesToHex(hasher.finalResult(), .lower)) });
    }

    fn addEntry(self: *Unpacker, entry: Entry) !void {
        if (self.entries.items.len == MAX_ENTRIES) return error.TooManyFiles;
        try self.entries.append(self.arena, entry);
    }

    fn addLink(self: *Unpacker, path: []const u8, target: []const u8) !void {
        if (path.len == 0) return error.BadPathInArchive;
        const link: Link = .{ .path = path, .target = try self.arena.dupe(u8, target) };
        try self.links.append(self.arena, link);
        try self.addEntry(.{ .path = path, .link = link.target });
    }

    fn createLinks(self: *Unpacker) !void {
        // Check targets after every link path is known, so chained links cannot escape.
        for (self.links.items) |link| {
            if (!staysInside(link.path, link.target, self.links.items)) return error.LinkOutside;
            // Below another link, `..` would mean something else.
            for (self.links.items) |other| if (isBelow(link.path, other.path)) return error.LinkOutside;
        }
        for (self.links.items) |link| {
            if (std.fs.path.dirnamePosix(link.path)) |parent| try self.dest.createDirPath(self.io, parent);
            const is_directory = if (builtin.os.tag == .windows) try self.pointsToDirectory(link) else false;
            try self.dest.symLink(self.io, link.target, link.path, .{ .is_directory = is_directory });
        }
    }

    fn pointsToDirectory(self: *Unpacker, link: Link) !bool {
        const parent = std.fs.path.dirnamePosix(link.path) orelse ".";
        const path = try std.fs.path.join(self.arena, &.{ parent, link.target });
        const stat = self.dest.statFile(self.io, path, .{}) catch return false;
        return stat.kind == .directory;
    }
};

fn copy(reader: *Io.Reader, writer: *Io.Writer, size: ?u64) !void {
    if (size) |n| try reader.streamExact64(writer, n) else _ = try reader.streamRemaining(writer);
    try writer.flush();
}

const S_IFMT = 0o170000;
const S_IFLNK = 0o120000;

/// The mode that a zip made on a POSIX system has for a file, or 0. The iterator of
/// `std` leaves it out.
fn unixMode(archive: *Io.File.Reader, header_offset: u64) !u32 {
    const made_by_unix = 3;
    const made_by_darwin = 19;
    try archive.seekTo(header_offset);
    const header = try archive.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
    return switch (header.version_made_by >> 8) {
        made_by_unix, made_by_darwin => header.external_file_attributes >> 16,
        else => 0,
    };
}

/// Drops `.` and double slashes. Empty for the directory itself.
fn cleanPath(arena: Allocator, path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, path, "/")) return error.BadPathInArchive;
    var clean: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.BadPathInArchive;
        for (part) |byte| if (byte == 0 or builtin.os.tag == .windows and (byte == '\\' or byte == ':')) return error.BadPathInArchive;
        if (clean.items.len > 0) try clean.append(arena, '/');
        try clean.appendSlice(arena, part);
    }
    return clean.items;
}

/// Whether the target of a link at `path` is below the top directory. Rejects any `..`
/// that follows a component naming an archive link, because that link can change depth.
fn staysInside(path: []const u8, target: []const u8, links: []const Unpacker.Link) bool {
    if (target.len == 0 or target[0] == '/') return false;
    var depth = std.mem.countScalar(u8, path, '/');
    var seen_link = false;
    var resolved: [Io.Dir.max_path_bytes]u8 = undefined;
    var resolved_len: usize = 0;
    if (std.fs.path.dirnamePosix(path)) |parent| {
        if (parent.len > resolved.len) return false;
        @memcpy(resolved[0..parent.len], parent);
        resolved_len = parent.len;
    }
    var parts = std.mem.tokenizeScalar(u8, target, '/');
    while (parts.next()) |part| {
        for (part) |byte| if (byte == 0 or byte == '\\' or byte == ':') return false;
        if (std.mem.eql(u8, part, ".")) continue;
        if (!std.mem.eql(u8, part, "..")) {
            const need_sep: usize = if (resolved_len > 0) 1 else 0;
            if (resolved_len + need_sep + part.len > resolved.len) return false;
            if (need_sep == 1) {
                resolved[resolved_len] = '/';
                resolved_len += 1;
            }
            @memcpy(resolved[resolved_len .. resolved_len + part.len], part);
            resolved_len += part.len;
            if (isLinkPath(resolved[0..resolved_len], links)) seen_link = true;
            depth += 1;
        } else {
            if (depth == 0 or seen_link) return false;
            depth -= 1;
            resolved_len = if (std.mem.lastIndexOfScalar(u8, resolved[0..resolved_len], '/')) |sep| sep else 0;
        }
    }
    return true;
}

fn isLinkPath(path: []const u8, links: []const Unpacker.Link) bool {
    for (links) |link| if (std.ascii.eqlIgnoreCase(path, link.path)) return true;
    return false;
}

/// Without regard to case, as many file systems do.
fn isBelow(path: []const u8, parent: []const u8) bool {
    return path.len > parent.len and path[parent.len] == '/' and std.ascii.eqlIgnoreCase(path[0..parent.len], parent);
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

    /// Unpacks `bytes` into the new directory `name`.
    fn unpackTo(self: *Fixture, name: []const u8, bytes: []const u8, format: Format) ![]const Entry {
        const io = testing.io;
        try self.tmp.dir.writeFile(io, .{ .sub_path = "archive", .data = bytes });
        var file = try self.tmp.dir.openFile(io, "archive", .{});
        defer file.close(io);
        var dest = try self.tmp.dir.createDirPathOpen(io, name, .{});
        defer dest.close(io);
        return unpack(testing.allocator, io, self.arena.allocator(), file, format, "tool", dest, self.tmp.dir);
    }

    fn expectFile(self: *Fixture, path: []const u8, text: []const u8, is_executable: bool) !void {
        const io = testing.io;
        try testing.expectEqualStrings(text, try self.tmp.dir.readFileAlloc(io, path, self.arena.allocator(), .limited(BUFFER_BYTES)));
        if (!Io.File.Permissions.has_executable_bit) return;
        const stat = try self.tmp.dir.statFile(io, path, .{});
        try testing.expectEqual(is_executable, stat.permissions.toMode() & 0o100 != 0);
    }
};

fn expectHash(text: []const u8, entry: Entry) !void {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(text, &digest, .{});
    try testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), entry.sha256.?);
}

/// A tar with a program and a text, and `link` if there is one.
fn makeTar(out: *Io.Writer, link: ?[2][]const u8) !void {
    var tar: std.tar.Writer = .{ .underlying_writer = out };
    try tar.setRoot("tool-1.0");
    try tar.writeFileBytes("bin/tool", "program", .{ .mode = 0o755 });
    try tar.writeFileBytes("README", "text", .{ .mode = 0o644 });
    if (link) |l| try tar.writeLink(l[0], l[1], .{});
    try tar.finishPedantically();
}

fn makeTarGz(out: *Io.Writer, link: ?[2][]const u8) !void {
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compress: std.compress.flate.Compress = try .init(out, &window, .gzip, .default);
    try makeTar(&compress.writer, link);
    try compress.finish();
}

const ZipFile = struct { name: []const u8, data: []const u8, mode: u32 };

fn makeZip(out: *Io.Writer, files: []const ZipFile) !void {
    const made_by_unix = 3 << 8;
    var central_size: usize = 0;
    var offset: usize = 0;
    for (files) |file| {
        try out.writeStruct(std.zip.LocalFileHeader{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 10,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = std.hash.Crc32.hash(file.data),
            .compressed_size = @intCast(file.data.len),
            .uncompressed_size = @intCast(file.data.len),
            .filename_len = @intCast(file.name.len),
            .extra_len = 0,
        }, .little);
        try out.writeAll(file.name);
        try out.writeAll(file.data);
    }
    const central_offset = for (files) |file| {
        central_size += @sizeOf(std.zip.CentralDirectoryFileHeader) + file.name.len;
        offset += @sizeOf(std.zip.LocalFileHeader) + file.name.len + file.data.len;
    } else offset;
    offset = 0;
    for (files) |file| {
        try out.writeStruct(std.zip.CentralDirectoryFileHeader{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = made_by_unix,
            .version_needed_to_extract = 10,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = std.hash.Crc32.hash(file.data),
            .compressed_size = @intCast(file.data.len),
            .uncompressed_size = @intCast(file.data.len),
            .filename_len = @intCast(file.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = file.mode << 16,
            .local_file_header_offset = @intCast(offset),
        }, .little);
        try out.writeAll(file.name);
        offset += @sizeOf(std.zip.LocalFileHeader) + file.name.len + file.data.len;
    }
    try out.writeStruct(std.zip.EndRecord{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(files.len),
        .record_count_total = @intCast(files.len),
        .central_directory_size = @intCast(central_size),
        .central_directory_offset = @intCast(central_offset),
        .comment_len = 0,
    }, .little);
}

test "a raw file becomes a program" {
    var f: Fixture = .init();
    defer f.deinit();
    const entries = try f.unpackTo("out", "program", .raw);
    try testing.expectEqual(1, entries.len);
    try testing.expectEqualStrings("tool", entries[0].path);
    try expectHash("program", entries[0]);
    try f.expectFile("out/tool", "program", true);
}

test "a tar.gz keeps names, contents and which files are programs" {
    var f: Fixture = .init();
    defer f.deinit();
    var bytes: Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try bytes.ensureUnusedCapacity(BUFFER_BYTES);
    try makeTarGz(&bytes.writer, null);
    const entries = try f.unpackTo("out", bytes.written(), .@"tar.gz");
    try testing.expectEqual(2, entries.len);
    try expectHash("program", entries[0]);
    try f.expectFile("out/tool-1.0/bin/tool", "program", true);
    try f.expectFile("out/tool-1.0/README", "text", false);

    // `gzip` allows a second member, of which nothing would be unpacked.
    try bytes.writer.writeAll("\x1f\x8b");
    try testing.expectError(error.DataAfterArchive, f.unpackTo("more", bytes.written(), .@"tar.gz"));
    // Half of an archive is not a smaller archive.
    const half = bytes.written()[0 .. bytes.written().len / 2];
    if (f.unpackTo("half", half, .@"tar.gz")) |_| return error.TestUnexpectedResult else |_| {}
}

test "a tar.xz is read, also one with several blocks" {
    var f: Fixture = .init();
    defer f.deinit();
    const encoded = @embedFile("fixture.tar.xz.b64");
    const text = std.mem.trimEnd(u8, encoded, "\n");
    const decoder = std.base64.standard.Decoder;
    const bytes = try f.arena.allocator().alloc(u8, try decoder.calcSizeForSlice(text));
    try decoder.decode(bytes, text);
    const entries = try f.unpackTo("out", bytes, .@"tar.xz");
    try testing.expectEqual(2, entries.len);
    try f.expectFile("out/tool-1.0/bin/tool", "program\n", true);
    try f.expectFile("out/tool-1.0/README", "text\n", false);
}

test "a zip keeps names, contents and which files are programs" {
    var f: Fixture = .init();
    defer f.deinit();
    var bytes: Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try makeZip(&bytes.writer, &.{
        .{ .name = "tool-1.0/", .data = "", .mode = 0o040755 },
        .{ .name = "tool-1.0/tool", .data = "program", .mode = 0o100755 },
        .{ .name = "tool-1.0/README", .data = "text", .mode = 0o100644 },
    });
    const entries = try f.unpackTo("out", bytes.written(), .zip);
    try testing.expectEqual(2, entries.len);
    try expectHash("program", entries[0]);
    try f.expectFile("out/tool-1.0/tool", "program", true);
    try f.expectFile("out/tool-1.0/README", "text", false);

    bytes.clearRetainingCapacity();
    try makeZip(&bytes.writer, &.{.{ .name = "link", .data = "../../outside", .mode = 0o120777 }});
    try testing.expectError(error.LinkOutside, f.unpackTo("link", bytes.written(), .zip));
}

test "a link inside is kept, and one that leaves is an error" {
    var f: Fixture = .init();
    defer f.deinit();
    var bytes: Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    for ([_][2][]const u8{ .{ "a", "/etc/passwd" }, .{ "a", "../../b" }, .{ "a", "bin/../../../b" } }) |link| {
        bytes.clearRetainingCapacity();
        try bytes.ensureUnusedCapacity(BUFFER_BYTES);
        try makeTarGz(&bytes.writer, link);
        try testing.expectError(error.LinkOutside, f.unpackTo(try f.arena.allocator().print("{d}", .{bytes.written().len}), bytes.written(), .@"tar.gz"));
        try f.tmp.dir.deleteTree(testing.io, try f.arena.allocator().print("{d}", .{bytes.written().len}));
    }
    bytes.clearRetainingCapacity();
    try bytes.ensureUnusedCapacity(BUFFER_BYTES);
    try makeTarGz(&bytes.writer, .{ "sbin/tool", "../bin/tool" });
    const entries = f.unpackTo("out", bytes.written(), .@"tar.gz") catch |err| switch (err) {
        // Windows only lets some users create links, and some drives have none.
        error.AccessDenied, error.PermissionDenied, error.FileSystem => return error.SkipZigTest,
        else => return err,
    };
    try testing.expectEqualStrings("../bin/tool", entries[2].link.?);
    try f.expectFile("out/tool-1.0/sbin/tool", "program", true);
}

test "paths of an archive stay below it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("a/b", try cleanPath(arena, "./a//./b/"));
    try testing.expectEqualStrings("", try cleanPath(arena, "./"));
    for ([_][]const u8{ "/a", "../a", "a/../../b", "a/.." }) |path| {
        try testing.expectError(error.BadPathInArchive, cleanPath(arena, path));
    }
    try testing.expect(isBelow("Lib/a", "lib"));
    try testing.expect(!isBelow("library/a", "lib"));
}

test "chained archive links cannot use .. after an earlier link" {
    const links = [_]Unpacker.Link{
        .{ .path = "tool-1.0/up0", .target = "." },
        .{ .path = "tool-1.0/up1", .target = "up0/.." },
        .{ .path = "tool-1.0/L", .target = "." },
    };
    try testing.expect(!staysInside("tool-1.0/up1", "up0/..", &links));
    try testing.expect(!staysInside("tool-1.0/x", "L/sub/../..", &links));
    try testing.expect(!staysInside("tool-1.0/x", "l/sub/..", &links));
    try testing.expect(staysInside("tool-1.0/sbin/tool", "../bin/tool", &links));

    var f: Fixture = .init();
    defer f.deinit();
    var bytes: Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try makeZip(&bytes.writer, &.{
        .{ .name = "tool-1.0/up0", .data = ".", .mode = 0o120777 },
        .{ .name = "tool-1.0/up1", .data = "up0/..", .mode = 0o120777 },
    });
    try testing.expectError(error.LinkOutside, f.unpackTo("chained", bytes.written(), .zip));
}
