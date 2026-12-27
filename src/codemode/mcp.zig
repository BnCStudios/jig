//! An MCP server on stdin and stdout with the tools `discover`, `exec` and
//! `resume`. The protocol around them is that of `turret`.
//!
//! The first text of an answer is the result of the script, or why it failed. The
//! second one is the receipt, and is there whenever something changed, was refused
//! or was logged.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Data = turret.data.Data;
const Io = std.Io;
const Json = std.json.Stringify;
const Writer = std.Io.Writer;
const front_ns = @import("front.zig");
const Front = front_ns.Front;
const Raw = front_ns.Raw;

const Tool = enum { discover, exec, @"resume" };

const DiscoverArgs = struct { query: []const u8 = "" };

const discover_text = "Show the signatures of the jig functions, with their results. No query: all of them.";
const exec_text = "Run one script that works on this repo, and return only what you need, as JSON. Do steps that follow each other in one script: search, edit, check, then return a few rows.\n" ++
    turret.mcp.LANGUAGE ++ "\n";
const reads_text = "This server does not edit: jig.edit takes dry_run: true only. jig.check still runs the build steps check and test-affected.";
const writes_text = "This server may write files. A script that fails later keeps the edits it made; the receipt lists them.";
const example =
    \\let r = jig.edit({ dry_run: true, ops: [{ kind: "rename_ident", path: "src", old: "count", new: "total" }] })
    \\if !r.ok { return r.problems }
    \\return { files: r.files_changed, left: jig.find({ query: "count", path: "src" }).total }
;
const resume_text = "Continue a script that jig.pause stopped, once. It survives a restart of the server.";

fn schemaOf(tool: Tool) Raw {
    return .{ .text = switch (tool) {
        .discover =>
        \\{"type":"object","properties":{"query":{"type":"string"}}}
        ,
        .exec =>
        \\{"type":"object","properties":{"script":{"type":"string"},"gas":{"type":"integer"},"memory":{"type":"integer","description":"Bytes"},"ms":{"type":"integer","description":"Time for the whole script"}},"required":["script"]}
        ,
        .@"resume" =>
        \\{"type":"object","properties":{"snapshot":{"type":"string"},"wait_key":{"type":"string"},"value":{"description":"What jig.pause returns"},"error":{"type":"string","description":"Or what it raises"},"ms":{"type":"integer"}},"required":["snapshot","wait_key"]}
        ,
    } };
}

pub const Server = struct {
    front: *Front,
    /// Answers everything but the list of tools and the calls. It has no functions
    /// of its own to call.
    base: turret.mcp.Server,

    pub fn init(front: *Front, version: []const u8) Server {
        return .{ .front = front, .base = .{
            .engine = .{ .gpa = front.host.gpa, .registry = .{ .signatures = &.{}, .invokers = &.{} } },
            .store = .{ .gpa = front.host.gpa },
            .name = "jig",
            .version = version,
        } };
    }

    pub fn deinit(self: *Server) void {
        self.base.store.deinit();
    }

    /// Writes the answer to one message, and returns whether it needs one. When
    /// memory runs out, nothing is written, and no script has changed anything.
    pub fn respond(self: *Server, arena: Allocator, line: []const u8, out: *Writer) (Allocator.Error || Writer.Error)!bool {
        if (try requestOf(arena, line)) |request| {
            try self.answer(arena, &request, out);
            return true;
        }
        try out.writeAll(try self.base.handle(arena, line) orelse return false);
        return true;
    }

    /// Like `respond`, with the answer in memory, so an edit can be lost with it.
    pub fn handle(self: *Server, arena: Allocator, line: []const u8) Allocator.Error!?[]const u8 {
        var out: Writer.Allocating = .init(arena);
        const has_answer = self.respond(arena, line, &out.writer) catch return error.OutOfMemory;
        return if (has_answer) out.written() else null;
    }

    const Request = struct { id: Data, method: union(enum) { list, call: struct { tool: Tool, args: Data } } };

    /// Returns null for all that the base has to answer, or to refuse.
    fn requestOf(arena: Allocator, line: []const u8) Allocator.Error!?Request {
        const message = turret.data.parseJson(arena, line) catch |err| return switch (err) {
            error.OutOfMemory => |e| e,
            error.InvalidJson, error.NestingTooDeep => null,
        };
        const id = message.get("id") orelse return null;
        switch (id) {
            .null, .string, .int => {},
            // As in the base: past this, the number would come back changed.
            .float => |number| if (@abs(number) >= 1 << 53) return null,
            else => return null,
        }
        if (!isText(message.get("jsonrpc"), "2.0")) return null;
        const params = message.get("params") orelse Data{ .record = &.{} };
        if (params != .record) return null;
        if (isText(message.get("method"), "tools/list")) return .{ .id = id, .method = .list };
        if (!isText(message.get("method"), "tools/call")) return null;
        const name = params.get("name") orelse return null;
        if (name != .string) return null;
        const tool = std.meta.stringToEnum(Tool, name.string) orelse return null;
        const args = params.get("arguments") orelse Data{ .record = &.{} };
        if (args != .record) return null;
        return .{ .id = id, .method = .{ .call = .{ .tool = tool, .args = args } } };
    }

    fn isText(data: ?Data, text: []const u8) bool {
        const own = data orelse return false;
        return own == .string and std.mem.eql(u8, own.string, text);
    }

    const Reply = union(enum) {
        list: Raw,
        text: struct { text: []const u8, is_error: bool },
        answer: front_ns.Answer,
    };

    fn answer(self: *Server, arena: Allocator, request: *const Request, out: *Writer) (Allocator.Error || Writer.Error)!void {
        var id: Writer.Allocating = .init(arena);
        turret.data.writeJson(request.id, &id.writer) catch return error.OutOfMemory;
        const reply: Reply = switch (request.method) {
            .list => .{ .list = .{ .text = self.list(arena) catch return error.OutOfMemory } },
            .call => |call| try self.invoke(arena, call.tool, call.args),
        };
        // From here on nothing takes memory: a script may have changed files, and the
        // receipt must arrive.
        var json: Json = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
        try json.beginObject();
        try json.objectField("jsonrpc");
        try json.write("2.0");
        try json.objectField("id");
        try json.write(Raw{ .text = id.written() });
        try json.objectField("result");
        switch (reply) {
            .list => |tools| try json.write(tools),
            .text => |own| try finish(&json, .{ .text = own.text }, null, own.is_error),
            .answer => |own| try finish(&json, switch (own.outcome) {
                .done, .failed => |text| .{ .text = text },
                .paused => |paused| .{ .paused = paused },
            }, if (own.receipt.hasNews()) &own.receipt else null, own.outcome == .failed),
        }
        try json.endObject();
    }

    fn list(self: *const Server, arena: Allocator) ![]const u8 {
        var out: Writer.Allocating = .init(arena);
        var json: Json = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
        const may_write = self.front.host.options.allow_mutate;
        var signatures: Writer.Allocating = .init(arena);
        for (@import("api.zig").registry.signatures) |signature| {
            var own = signature;
            // `discover` shows the results, which are long.
            own.returns = .any;
            const text = try arena.print("{f}", .{own});
            try signatures.writer.print("{s}  // {s}\n", .{ std.mem.cutSuffix(u8, text, " -> any").?, own.doc });
        }
        const exec_whole = try std.mem.concat(arena, u8, &.{ exec_text, signatures.written(), if (may_write) writes_text else reads_text, "\nExample:\n", example });
        try json.beginObject();
        try json.objectField("tools");
        try json.beginArray();
        for (std.enums.values(Tool)) |tool| try json.write(.{
            .name = tool,
            .description = switch (tool) {
                .discover => discover_text,
                .exec => exec_whole,
                .@"resume" => resume_text,
            },
            .inputSchema = schemaOf(tool),
            // Also without edits, `jig.check` runs the build script and the tests.
            .annotations = .{ .readOnlyHint = tool == .discover, .destructiveHint = tool != .discover and may_write },
        });
        try json.endArray();
        try json.endObject();
        return out.written();
    }

    fn invoke(self: *Server, arena: Allocator, tool: Tool, args: Data) Allocator.Error!Reply {
        var problem: Writer.Allocating = .init(arena);
        const result = switch (tool) {
            .discover => blk: {
                const own = turret.registry.read(DiscoverArgs, arena, args, &problem.writer) catch |err| break :blk err;
                var text: Writer.Allocating = .init(arena);
                self.front.discover(own.query, &text.writer) catch return error.OutOfMemory;
                return .{ .text = .{ .text = text.written(), .is_error = false } };
            },
            .exec => if (turret.registry.read(front_ns.ExecArgs, arena, args, &problem.writer)) |own| self.front.exec(arena, &own) else |err| err,
            .@"resume" => if (turret.registry.read(front_ns.ResumeArgs, arena, args, &problem.writer)) |own| self.front.@"resume"(arena, &own) else |err| err,
        } catch |err| switch (err) {
            // An agent can correct wrong arguments only if it sees them as a result.
            error.TypeMismatch => return .{ .text = .{ .text = problem.written(), .is_error = true } },
            else => return error.OutOfMemory,
        };
        return .{ .answer = result };
    }

    const First = union(enum) { text: []const u8, paused: front_ns.Paused };

    fn finish(json: *Json, first: First, receipt: ?*const front_ns.Receipt, is_error: bool) Writer.Error!void {
        try json.beginObject();
        try json.objectField("content");
        try json.beginArray();
        switch (first) {
            .text => |text| try json.write(.{ .type = "text", .text = text }),
            .paused => |paused| try writeInText(json, .{
                .paused = true,
                .snapshot = paused.snapshot,
                .wait_key = paused.wait_key,
                .show = paused.show,
            }),
        }
        if (receipt) |own| try writeInText(json, own.*);
        try json.endArray();
        if (is_error) {
            try json.objectField("isError");
            try json.write(true);
        }
        try json.endObject();
    }
};

/// Writes a content item whose text is `value` as JSON.
fn writeInText(json: *Json, value: anytype) Writer.Error!void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    var quoted: Quoted = .{ .out = json.writer };
    try Json.value(value, .{ .emit_null_optional_fields = false }, &quoted.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
    try json.endObject();
}

/// Hands on what is written to it as a part of a JSON string, without a buffer.
const Quoted = struct {
    out: *Writer,
    writer: Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(writer: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Quoted = @alignCast(@fieldParentPtr("writer", writer));
        var count: usize = 0;
        for (data, 1..) |bytes, number| {
            for (0..if (number == data.len) splat else 1) |_| {
                try Json.encodeJsonStringChars(bytes, .{}, self.out);
                count += bytes.len;
            }
        }
        return count;
    }
};

/// Answers lines until the input ends. The buffer of `in` is the longest line that
/// is accepted, and `turret.mcp.MAX_LINE` fits every script.
pub fn serve(server: *Server, gpa: Allocator, in: *Io.Reader, out: *Writer) error{ ReadFailed, WriteFailed }!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
        const line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.StreamTooLong => {
                try refuse(out, -32600, "the line is too long");
                _ = in.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => return,
                    error.ReadFailed => |failed| return failed,
                };
                continue;
            },
        } orelse return;
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0) continue;
        const has_answer = server.respond(arena.allocator(), text, out) catch |err| switch (err) {
            error.WriteFailed => |e| return e,
            error.OutOfMemory => {
                try refuse(out, -32603, "the server is out of memory");
                continue;
            },
        };
        if (!has_answer) continue;
        try out.writeByte('\n');
        try out.flush();
    }
}

fn refuse(out: *Writer, code: i32, message: []const u8) Writer.Error!void {
    try Json.value(.{ .jsonrpc = "2.0", .id = null, .@"error" = .{ .code = code, .message = message } }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}

const testing = std.testing;
const Fixture = front_ns.Fixture;

const Client = struct {
    server: Server,
    arena: Allocator,

    fn request(self: *Client, line: []const u8) !Data {
        return turret.data.parseJson(self.arena, (try self.server.handle(self.arena, line)).?);
    }

    fn call(self: *Client, tool: []const u8, args: anytype) !Data {
        const line = try Json.valueAlloc(self.arena, .{ .jsonrpc = "2.0", .id = 1, .method = "tools/call", .params = .{ .name = tool, .arguments = args } }, .{});
        return (try self.request(line)).get("result").?;
    }

    fn textOf(result: Data, index: usize) []const u8 {
        return result.get("content").?.list[index].get("text").?.string;
    }
};

test "the protocol, and three tools with the whole API in one description" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var front: Front = .init(f.host(.{}));
    defer front.deinit();
    var client: Client = .{ .server = .init(&front, "1"), .arena = f.arena.allocator() };
    defer client.server.deinit();
    const hello = try client.request("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}");
    try testing.expectEqualStrings("jig", hello.get("result").?.get("serverInfo").?.get("name").?.string);
    const line = (try client.server.handle(client.arena, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}")).?;
    try testing.expect(line.len < 6000);
    const listed = try turret.data.parseJson(client.arena, line);
    try testing.expectEqual(7, listed.get("id").?.int);
    const tools = listed.get("result").?.get("tools").?.list;
    try testing.expectEqual(3, tools.len);
    for ([_][]const u8{ "jig.find({", "jig.symbols({", "jig.read({", "jig.edit({", "jig.check({", "jig.pause({", reads_text }) |part| {
        try testing.expect(std.mem.find(u8, tools[1].get("description").?.string, part) != null);
    }
    for (tools, [_]bool{ true, false, false }) |tool, is_read_only| {
        try testing.expectEqual(is_read_only, tool.get("annotations").?.get("readOnlyHint").?.bool);
    }

    // Whatever is malformed is refused, also when it names one of the tools.
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "{", "-32700" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":[],\"method\":\"tools/list\"}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1e300,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":\"1\"}}}", "-32600" },
        .{ "{\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":\"1\"}}}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"rm\"}}", "-32602" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":3}}", "-32602" },
    }) |case| try testing.expect(std.mem.find(u8, (try client.server.handle(client.arena, case[0])).?, case[1]) != null);
    try testing.expectEqual(null, try client.server.handle(client.arena, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":\"1\"}}}"));
}

test "results and receipts are apart, and the examples work" {
    var f: Fixture = try .init(&.{.{ .path = "src/a.zig", .text = "const count = 1;\n" }});
    defer f.deinit();
    var front: Front = .init(f.host(.{ .allow_mutate = true }));
    defer front.deinit();
    var client: Client = .{ .server = .init(&front, "1"), .arena = f.arena.allocator() };
    defer client.server.deinit();

    const shown = try client.call("exec", .{ .script = example });
    try testing.expectEqualStrings("{\"files\":1,\"left\":1}", Client.textOf(shown, 0));
    try testing.expectEqual(1, shown.get("content").?.list.len);

    const failed = try client.call("exec", .{ .script = "jig.edit({ dry_run: false, ops: [{ kind: \"exact\", path: \"src/a.zig\", old: \"1\", new: \"2\" }] })\nfail(\"x\")" });
    try testing.expect(failed.get("isError").?.bool);
    const receipt = try turret.data.parseJson(client.arena, Client.textOf(failed, 1));
    try testing.expectEqualStrings("src/a.zig", receipt.get("files").?.list[0].get("path").?.string);
    try f.expectFile("src/a.zig", "const count = 2;\n");

    const paused = try turret.data.parseJson(client.arena, Client.textOf(try client.call("exec", .{ .script = "jig.pause({ key: \"k\", show: [1] })" }), 0));
    try testing.expectEqual(1, paused.get("show").?.list[0].int);
    const resumed = try client.call("resume", .{ .snapshot = paused.get("snapshot").?.string, .wait_key = "k", .value = 5 });
    try testing.expectEqualStrings("5", Client.textOf(resumed, 0));

    const wrong = try client.call("exec", .{ .scrip = "1" });
    try testing.expect(wrong.get("isError").?.bool);
    try testing.expect(std.mem.find(u8, Client.textOf(wrong, 0), "did you mean `script`") != null);
    const found = Client.textOf(try client.call("discover", .{ .query = "jig.edit" }), 0);
    try testing.expectStringStartsWith(found, "jig.edit({ ops: [");
}

test "the server goes on after lines it cannot use" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var front: Front = .init(f.host(.{}));
    defer front.deinit();
    var server: Server = .init(&front, "1");
    defer server.deinit();
    const long: [300]u8 = @splat('x');
    const input = "\n{\n" ++ long ++ "\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\r\n";
    var source: Io.Reader = .fixed(input);
    var buffer: [128]u8 = undefined;
    var limited = source.limited(.unlimited, &buffer);
    var out: Writer.Allocating = .init(f.arena.allocator());
    try serve(&server, testing.allocator, &limited.interface, &out.writer);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for ([_][]const u8{ "-32700", "-32600", "\"result\"" }) |expected| try testing.expect(std.mem.find(u8, lines.next().?, expected) != null);
}

test "PLANTED: a client hears of every edit when memory runs out" {
    // What it shows is long, so that it takes memory after the edit everywhere.
    const edit_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":" ++
        "\"jig.edit({ dry_run: false, ops: [{ kind: \\\"exact\\\", path: \\\"a.txt\\\", old: \\\"1\\\", new: \\\"2\\\" }] })\\njig.pause({ key: \\\"k\\\", show: \\\"x\\\".repeat(50000) })\"}}}";
    var late: usize = 0;
    for (0..100_000) |index| {
        var f: Fixture = try .init(&.{.{ .path = "a.txt", .text = "1" }});
        defer f.deinit();
        var front: Front = .init(f.host(.{ .allow_mutate = true }));
        defer front.deinit();
        var server: Server = .init(&front, "1");
        defer server.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        // Around the arena, which would hide most allocations.
        var failing: testing.FailingAllocator = .init(arena.allocator(), .{ .fail_index = index });
        var buffer: [64 * 1024]u8 = undefined;
        var out: Writer = .fixed(&buffer);
        const has_answer = server.respond(failing.allocator(), edit_line, &out) catch |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            break :blk false;
        };
        const text = try f.tmp.dir.readFileAlloc(testing.io, "a.txt", f.arena.allocator(), .limited(100));
        const is_changed = std.mem.eql(u8, text, "2");
        try testing.expectEqual(has_answer, out.end > 0);
        if (is_changed) {
            const content = (try turret.data.parseJson(f.arena.allocator(), out.buffered())).get("result").?.get("content").?.list;
            const receipt = try turret.data.parseJson(f.arena.allocator(), content[1].get("text").?.string);
            try testing.expectEqualStrings("a.txt", receipt.get("files").?.list[0].get("path").?.string);
        }
        if (!failing.has_induced_failure) {
            try testing.expect(is_changed);
            break;
        }
        late += @intFromBool(is_changed);
    } else return error.TooManyAllocations;
    // Some of them ran out only after the edit.
    try testing.expect(late > 0);
}
