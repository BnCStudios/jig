//! What a lane needs from the place that it runs in, and the flat list of tokens
//! that this place has to acknowledge before anything starts.
//!
//! A need is held or refused. Nothing in here has a weaker form to fall back to.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const MAX_GUARANTEES: usize = 64;
pub const MAX_EGRESS: usize = 256;
pub const MAX_REF_BYTES: usize = 1024;
const MAX_GUARANTEE_BYTES: usize = 128;
const MAX_HOST_BYTES: usize = 253;
/// Keeps every limit far from an overflow when it is turned into bytes.
const MAX_AMOUNT: u64 = 1 << 32;

/// The well-known baseline guarantee: code in the lane cannot reach the files,
/// the processes or the credentials of the host, except for declared inputs.
pub const isolated = "isolated";

pub const Resources = struct {
    /// Thousandths of a processor.
    cpu_milli: ?u32 = null,
    /// Physical memory: `memory.max` of a control group, or the RAM of a guest.
    memory_mib: ?u64 = null,
    /// Virtual address space of each process. A limit of its own, and never taken
    /// from `memory_mib`: many runtimes reserve far more addresses than they use.
    address_space_mib: ?u64 = null,
    pids_max: ?u32 = null,
    disk_mib: ?u64 = null,
};

pub const Needs = struct {
    /// Open-ended names, such as `isolated`. A driver that does not know one does
    /// not acknowledge it, and the lane is refused.
    guarantees: []const []const u8 = &.{},
    resources: Resources = .{},
    /// The only addresses to reach, each as `host:port` or `[ipv6]:port`. Null asks
    /// for no limit, and an empty list denies all.
    egress: ?[]const []const u8 = null,

    /// Says what is wrong with the needs themselves, or null.
    pub fn validate(self: *const Needs, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.guarantees.len > MAX_GUARANTEES) return "too many guarantees";
        for (self.guarantees) |name| if (!isPlain(name, MAX_GUARANTEE_BYTES)) {
            return "a guarantee is empty, too long, or has a space or a character that is not printable";
        };
        inline for (@typeInfo(Resources).@"struct".field_names) |name| if (@field(self.resources, name)) |amount| {
            if (amount == 0) return ".resources." ++ name ++ " is zero";
            if (amount > MAX_AMOUNT) return ".resources." ++ name ++ " is too large";
        };
        const rules = self.egress orelse return null;
        if (rules.len > MAX_EGRESS) return "too many egress rules";
        for (rules) |rule| if (egressProblem(rule)) |problem| {
            return try arena.print("egress rule '{s}': {s}", .{ rule, problem });
        };
        return null;
    }

    /// The needs as tokens: sorted, and each of them once.
    pub fn flatten(self: *const Needs, arena: Allocator) Allocator.Error![]const []const u8 {
        var tokens: std.ArrayList([]const u8) = .empty;
        for (self.guarantees) |name| try tokens.append(arena, try arena.print("guarantee:{s}", .{name}));
        inline for (@typeInfo(Resources).@"struct".field_names) |name| if (@field(self.resources, name)) |amount| {
            try tokens.append(arena, try arena.print("resource:" ++ name ++ "={d}", .{amount}));
        };
        if (self.egress) |rules| {
            if (rules.len == 0) try tokens.append(arena, "egress:deny_all");
            for (rules) |rule| try tokens.append(arena, try arena.print("egress:{s}", .{rule}));
        }
        std.mem.sort([]const u8, tokens.items, {}, lessThan);
        var len: usize = 0;
        for (tokens.items) |token| {
            if (len > 0 and std.mem.eql(u8, tokens.items[len - 1], token)) continue;
            tokens.items[len] = token;
            len += 1;
        }
        return tokens.items[0..len];
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The tokens of `needed` that `enforced` does not have, letter for letter.
pub fn unmet(arena: Allocator, needed: []const []const u8, enforced: []const []const u8) Allocator.Error![]const []const u8 {
    var missing: std.ArrayList([]const u8) = .empty;
    for (needed) |token| {
        if (!contains(enforced, token)) try missing.append(arena, token);
    }
    return missing.items;
}

pub fn contains(list: []const []const u8, wanted: []const u8) bool {
    return for (list) |item| {
        if (std.mem.eql(u8, item, wanted)) break true;
    } else false;
}

/// Whether `ref` can name a workspace or a cache that outlives the lane.
pub fn isRef(ref: []const u8) bool {
    return isPlain(ref, MAX_REF_BYTES);
}

fn isPlain(text: []const u8, max: usize) bool {
    if (text.len == 0 or text.len > max) return false;
    return for (text) |c| {
        if (!std.ascii.isPrint(c) or c == ' ') break false;
    } else true;
}

/// Says why `rule` is not one host and one port, or null.
pub fn egressProblem(rule: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, rule, '*') != null) return "wildcards are refused; name each host";
    const colon = std.mem.findScalarLast(u8, rule, ':') orelse return "add a port, as in host:443";
    const host = rule[0..colon];
    const port = rule[colon + 1 ..];
    if (host.len == 0) return "name a host";
    if (host[0] == '[') {
        if (host[host.len - 1] != ']') return "add a port after the bracket";
        const address = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return "this is no IPv6 address";
        if (std.mem.allEqual(u8, address.bytes[0..10], 0)) {
            const tail = address.bytes[12..];
            const is_mapped = std.mem.allEqual(u8, address.bytes[10..12], 0xff);
            if ((is_mapped or std.mem.allEqual(u8, address.bytes[10..12], 0)) and std.mem.allEqual(u8, tail, 0)) return any_address;
        }
    } else if (hostProblem(host)) |problem| return problem;
    if (port.len == 0 or port.len > 5) return "the port is not between 1 and 65535";
    // `parseInt` also takes a sign and underscores.
    for (port) |c| if (!std.ascii.isDigit(c)) return "the port is not a number";
    const number = std.fmt.parseInt(u16, port, 10) catch return "the port is not between 1 and 65535";
    return if (number == 0) "port 0 would mean any port" else null;
}

const any_address = "this address would mean any host";

fn hostProblem(host: []const u8) ?[]const u8 {
    if (host.len > MAX_HOST_BYTES) return "the host is too long";
    var last: []const u8 = "";
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return "this is no host name";
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') {
            return if (c == ':') "put an IPv6 address in brackets" else "this is no host name";
        };
        last = label;
    }
    // Some resolvers read `0`, `127.1` and `0x7f000001` as addresses.
    if (!std.ascii.isDigit(last[0])) return null;
    const address = std.Io.net.Ip4Address.parse(host, 0) catch return "this is no IPv4 address";
    return if (std.mem.allEqual(u8, &address.bytes, 0)) any_address else null;
}

const testing = std.testing;

fn expectTokens(expected: []const []const u8, needs: Needs) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try needs.validate(arena));
    const tokens = try needs.flatten(arena);
    try testing.expectEqual(expected.len, tokens.len);
    for (expected, tokens) |want, token| try testing.expectEqualStrings(want, token);
}

test "an egress rule is one host and one port" {
    for ([_][]const u8{
        "example.invalid:443", "192.0.2.10:8080", "localhost:1", "a-b.example.invalid:65535", "[2001:db8::1]:443", "[::1]:8443", "3com.example:80",
    }) |rule| {
        errdefer std.debug.print("{s}\n", .{rule});
        try testing.expectEqual(null, egressProblem(rule));
    }
    for ([_][]const u8{
        "",                      "example.invalid",       "192.0.2.10",  "example.invalid:", "example.invalid:0",     "example.invalid:00",
        ":443",                  "example.invalid:*",     "*:443",       "*.example:443",    "*",                     "0.0.0.0:0",
        "0.0.0.0:443",           "0:443",                 "0.0:443",     "0x0:443",          "[::]:443",              "[::ffff:0.0.0.0]:443",
        "[2001:db8::1]",         "2001:db8::1:443",       "2001:db8::1", "192.0.2.0/24:443", "example.invalid:65536", "example.invalid:+80",
        "example.invalid:-1",    "example.invalid:4_4",   "a b:443",     "a..b:443",         "-a:443",                "https://a.invalid:443",
        "example.invalid:80-90", "example.invalid:https", "[x]:443",     "[]:443",           "192.0.2.256:443",       "a\n:443",
        "[::1:443",              "::1]:443",              "[:443",       " a.invalid:443",   "a.invalid:443 ",        "[::1] :443",
    }) |rule| {
        errdefer std.debug.print("{s}\n", .{rule});
        try testing.expect(egressProblem(rule) != null);
    }
}

test "no egress rule is not the same as an empty list" {
    try expectTokens(&.{}, .{});
    try expectTokens(&.{"egress:deny_all"}, .{ .egress = &.{} });
    try expectTokens(&.{ "egress:[::1]:8443", "egress:example.invalid:443" }, .{ .egress = &.{ "example.invalid:443", "[::1]:8443" } });
}

test "tokens are sorted, and each is there once" {
    try expectTokens(&.{
        "egress:192.0.2.10:8080",
        "guarantee:isolated",
        "guarantee:no-swap",
        "resource:address_space_mib=4096",
        "resource:cpu_milli=1500",
        "resource:disk_mib=10",
        "resource:memory_mib=512",
        "resource:pids_max=64",
    }, .{
        .guarantees = &.{ "no-swap", isolated, "no-swap" },
        .resources = .{ .cpu_milli = 1500, .memory_mib = 512, .address_space_mib = 4096, .pids_max = 64, .disk_mib = 10 },
        .egress = &.{ "192.0.2.10:8080", "192.0.2.10:8080" },
    });
}

test "physical memory says nothing about the address space" {
    try expectTokens(&.{"resource:memory_mib=512"}, .{ .resources = .{ .memory_mib = 512 } });
    try expectTokens(&.{"resource:address_space_mib=512"}, .{ .resources = .{ .address_space_mib = 512 } });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const missing = try unmet(arena_state.allocator(), &.{"resource:memory_mib=512"}, &.{"resource:address_space_mib=512"});
    try testing.expectEqual(1, missing.len);
}

test "only the same token meets a need" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const needed = [_][]const u8{ "guarantee:isolated", "resource:memory_mib=512" };
    try testing.expectEqual(0, (try unmet(arena, &needed, &.{ "resource:memory_mib=512", "other", "guarantee:isolated" })).len);
    try testing.expectEqual(2, (try unmet(arena, &needed, &.{})).len);
    const altered = try unmet(arena, &needed, &.{ "guarantee:isolated", "resource:memory_mib=1024" });
    try testing.expectEqual(1, altered.len);
    try testing.expectEqualStrings("resource:memory_mib=512", altered[0]);
}

test "needs that mean nothing are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]Needs{
        .{ .resources = .{ .cpu_milli = 0 } },
        .{ .resources = .{ .memory_mib = 0 } },
        .{ .resources = .{ .address_space_mib = std.math.maxInt(u64) } },
        .{ .resources = .{ .pids_max = 0 } },
        .{ .resources = .{ .disk_mib = 0 } },
        .{ .egress = &.{ "example.invalid:443", "example.invalid" } },
        .{ .guarantees = &.{""} },
        .{ .guarantees = &.{"a b"} },
    }) |needs| try testing.expect(try needs.validate(arena_state.allocator()) != null);
    for ([_][]const u8{ "", "a\nb", "a b" }) |ref| try testing.expect(!isRef(ref));
    try testing.expect(isRef("ws-1"));
}
