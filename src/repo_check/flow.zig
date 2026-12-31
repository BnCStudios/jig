//! What a string in a build script can be, followed through its syntax tree.
//!
//! Nothing runs, so an answer is a list of texts, in which `HOLE` stands for a part that
//! only a run can tell. What cannot be followed is one `HOLE`, and never a guess.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const affected_tests = @import("../affected_tests.zig");

/// Stands for any text. No name of a step has this byte.
pub const HOLE: u8 = 0;
const any_text: []const u8 = &.{HOLE};
/// Expressions that lead to each other.
const MAX_DEPTH: usize = 64;
/// Expressions followed for one string, which bounds functions that call themselves.
const MAX_VISITS: usize = 4096;
/// Texts that one string can be.
const MAX_TEXTS: usize = 1024;

pub const Script = struct {
    /// From the root of the repo.
    path: []const u8,
    tree: Ast,
    /// Each call by the last word of what it calls, as `add` in `helper.add(b)`.
    calls: std.AutoHashMapUnmanaged(TokenIndex, Node.Index) = .empty,

    pub fn init(arena: Allocator, path: []const u8, tree: Ast) Allocator.Error!Script {
        var self: Script = .{ .path = path, .tree = tree };
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            try self.calls.put(arena, tree.lastToken(call.ast.fn_expr), node);
        }
        return self;
    }

    fn contains(self: *const Script, node: Node.Index, token: TokenIndex) bool {
        return node == .root or (token >= self.tree.firstToken(node) and token <= self.tree.lastToken(node));
    }

    /// Whether `token` is the word `name`.
    fn isWord(self: *const Script, token: TokenIndex, name: []const u8) bool {
        return self.tree.tokenTag(token) == .identifier and std.mem.eql(u8, self.tree.tokenSlice(token), name);
    }

    /// The members of a container, or null when `node` is something else.
    fn membersOf(self: *const Script, buffer: *[2]Node.Index, node: Node.Index) ?[]const Node.Index {
        if (node == .root) return self.tree.rootDecls();
        return (self.tree.fullContainerDecl(buffer, node) orelse return null).ast.members;
    }
};

/// An expression in a script.
pub const Site = struct { script: *const Script, node: Node.Index };

/// What an expression can come down to.
const Value = struct {
    /// Null when only a run can tell.
    site: ?Site,
    /// The declared type, for the defaults of fields that `site` leaves out.
    type: ?Site = null,
};
const Values = std.ArrayList(Value);

/// What gives a name its value.
const Binding = union(enum) {
    declaration: Ast.full.VarDecl,
    parameter: struct { function: Node.Index, index: usize, type: ?Node.Index },
    /// Of each element of `list`.
    element: struct { loop: Node.Index, list: Node.Index },
};

/// One of several ways to a value: an element of a loop, a call of a function, or a
/// branch, counted from 0.
const Choice = struct { site: Site, index: usize };

pub const Flow = struct {
    arena: Allocator,
    scripts: []const Script,
    visits: usize = 0,
    /// Ways that are settled, so that both sides of a `++` take the same one.
    settled: std.ArrayList(Choice) = .empty,
    /// What there was to choose from so far, with the last index of each.
    open: std.ArrayList(Choice) = .empty,

    /// Every text that `site` can be.
    pub fn texts(self: *Flow, site: Site) Allocator.Error![]const []const u8 {
        self.visits = 0;
        self.open.clearRetainingCapacity();
        return self.textsAt(site, 0);
    }

    /// The way that is settled for `site`. If none is, all `count` ways are to be followed.
    fn settledAt(self: *Flow, site: Site, count: usize) Allocator.Error!?usize {
        for (self.settled.items) |choice| if (isSame(choice.site, site)) return choice.index;
        if (count > 1) try self.open.append(self.arena, .{ .site = site, .index = count - 1 });
        return null;
    }

    fn isSame(a: Site, b: Site) bool {
        return a.script == b.script and a.node == b.node;
    }

    /// A choice that is in both lists.
    fn sharedOf(heads: []const Choice, tails: []const Choice) ?Choice {
        for (heads) |head| for (tails) |tail| {
            if (isSame(head.site, tail.site)) return .{ .site = head.site, .index = @max(head.index, tail.index) };
        };
        return null;
    }

    fn textsAt(self: *Flow, site: Site, depth: usize) Allocator.Error![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for ((try self.trace(site, depth)).items) |value| {
            if (found.items.len >= MAX_TEXTS) return &.{any_text};
            const own = value.site orelse {
                try found.append(self.arena, any_text);
                continue;
            };
            const tree = &own.script.tree;
            switch (tree.nodeTag(own.node)) {
                .string_literal => try found.append(self.arena, try self.literal(own) orelse any_text),
                .array_cat => {
                    const left, const right = sidesOf(tree, own.node);
                    const first = self.open.items.len;
                    const heads = try self.textsAt(.{ .script = own.script, .node = left }, depth + 1);
                    const middle = self.open.items.len;
                    const tails = try self.textsAt(.{ .script = own.script, .node = right }, depth + 1);
                    if (sharedOf(self.open.items[first..middle], self.open.items[middle..])) |shared| {
                        for (0..shared.index + 1) |index| {
                            try self.settled.append(self.arena, .{ .site = shared.site, .index = index });
                            defer _ = self.settled.pop();
                            try found.appendSlice(self.arena, try self.textsAt(own, depth + 1));
                        }
                        continue;
                    }
                    if (heads.len * tails.len > MAX_TEXTS) return &.{any_text};
                    for (heads) |head| for (tails) |tail| {
                        try found.append(self.arena, try std.mem.concat(self.arena, u8, &.{ head, tail }));
                    };
                },
                else => if (formatOf(own)) |format| {
                    for (try self.textsAt(format, depth + 1)) |text| try found.append(self.arena, try self.withHoles(text));
                } else try found.append(self.arena, any_text),
            }
        }
        return found.items;
    }

    fn literal(self: *Flow, site: Site) Allocator.Error!?[]const u8 {
        const tree = &site.script.tree;
        return std.zig.string_literal.parseAlloc(self.arena, tree.tokenSlice(tree.nodeMainToken(site.node))) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidLiteral => null,
        };
    }

    /// The format string of a call that prints into a string.
    fn formatOf(site: Site) ?Site {
        const tree = &site.script.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, site.node) orelse return null;
        const callee = tree.tokenSlice(tree.lastToken(call.ast.fn_expr));
        const index: usize = for ([_]struct { []const u8, usize }{
            .{ "fmt", 0 }, .{ "comptimePrint", 0 }, .{ "allocPrint", 1 }, .{ "allocPrintSentinel", 1 },
        }) |known| {
            if (std.mem.eql(u8, callee, known[0])) break known[1];
        } else return null;
        return if (index < call.ast.params.len) .{ .script = site.script, .node = call.ast.params[index] } else null;
    }

    /// A format string with a hole for each argument.
    fn withHoles(self: *Flow, format: []const u8) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < format.len) : (i += 1) switch (format[i]) {
            '{', '}' => |brace| if (i + 1 < format.len and format[i + 1] == brace) {
                try text.append(self.arena, brace);
                i += 1;
            } else if (brace == '{') {
                i = std.mem.findScalarPos(u8, format, i, '}') orelse return any_text;
                try text.append(self.arena, HOLE);
            },
            else => |byte| try text.append(self.arena, byte),
        };
        return text.items;
    }

    /// What `site` can come down to. Empty when nothing in the scripts reaches it.
    fn trace(self: *Flow, site: Site, depth: usize) Allocator.Error!Values {
        var out: Values = .empty;
        self.visits += 1;
        if (depth >= MAX_DEPTH or self.visits > MAX_VISITS) {
            try out.append(self.arena, .{ .site = null });
            return out;
        }
        const script = site.script;
        const tree = &script.tree;
        if (tree.fullIf(site.node)) |branch| {
            const way = try self.settledAt(site, 2);
            if (way != 1) try self.follow(&out, .{ .script = script, .node = branch.ast.then_expr }, depth);
            if (way != 0) if (branch.ast.else_expr.unwrap()) |other| try self.follow(&out, .{ .script = script, .node = other }, depth);
            return out;
        }
        if (tree.fullSwitch(site.node)) |full| {
            const way = try self.settledAt(site, full.ast.cases.len);
            for (full.ast.cases, 0..) |case, index| if (way == null or way == index) {
                try self.follow(&out, .{ .script = script, .node = tree.fullSwitchCase(case).?.ast.target_expr }, depth);
            };
            return out;
        }
        switch (tree.nodeTag(site.node)) {
            .grouped_expression => try self.follow(&out, .{ .script = script, .node = tree.nodeData(site.node).node_and_token[0] }, depth),
            .address_of => try self.follow(&out, .{ .script = script, .node = tree.nodeData(site.node).node }, depth),
            .@"orelse", .@"catch" => for (sidesOf(tree, site.node)) |side| {
                try self.follow(&out, .{ .script = script, .node = side }, depth);
            },
            .@"return", .@"break", .@"continue", .unreachable_literal => {},
            .identifier => try self.traceName(&out, script, tree.nodeMainToken(site.node), depth),
            .field_access => {
                const object, const field = tree.nodeData(site.node).node_and_token;
                for ((try self.trace(.{ .script = script, .node = object }, depth + 1)).items) |value| {
                    try self.traceField(&out, value, tree.tokenSlice(field), depth);
                }
            },
            else => try out.append(self.arena, .{ .site = site }),
        }
        return out;
    }

    fn follow(self: *Flow, out: *Values, site: Site, depth: usize) Allocator.Error!void {
        try out.appendSlice(self.arena, (try self.trace(site, depth + 1)).items);
    }

    /// Follows `node`, whose declared type is `declared`.
    fn followTyped(self: *Flow, out: *Values, site: Site, declared: ?Site, depth: usize) Allocator.Error!void {
        const first = out.items.len;
        try self.follow(out, site, depth);
        for (out.items[first..]) |*value| if (value.type == null) {
            value.type = declared;
        };
    }

    fn traceName(self: *Flow, out: *Values, script: *const Script, token: TokenIndex, depth: usize) Allocator.Error!void {
        switch (findBinding(script, token) orelse return out.append(self.arena, .{ .site = null })) {
            .declaration => |declaration| try self.traceDeclaration(out, script, &declaration, depth),
            .parameter => |parameter| {
                const declared: ?Site = if (parameter.type) |node| .{ .script = script, .node = node } else null;
                try self.traceArguments(out, .{ .script = script, .node = parameter.function }, parameter.index, declared, depth);
            },
            .element => |element| {
                var elements: Values = .empty;
                try self.listElements(&elements, .{ .script = script, .node = element.list }, depth);
                const way = try self.settledAt(.{ .script = script, .node = element.loop }, elements.items.len);
                if (way) |index| if (index >= elements.items.len) return out.append(self.arena, .{ .site = null });
                for (if (way) |index| elements.items[index..][0..1] else elements.items) |own| {
                    if (own.site) |site| try self.followTyped(out, site, own.type, depth) else try out.append(self.arena, .{ .site = null });
                }
            },
        }
    }

    /// A `var` can be set to something else later, so its value stays open.
    fn traceDeclaration(self: *Flow, out: *Values, script: *const Script, declaration: *const Ast.full.VarDecl, depth: usize) Allocator.Error!void {
        const declared: ?Site = if (declaration.ast.type_node.unwrap()) |node| .{ .script = script, .node = node } else null;
        const start = declaration.ast.init_node.unwrap();
        if (start) |node| try self.followTyped(out, .{ .script = script, .node = node }, declared, depth);
        if (start == null or script.tree.tokenTag(declaration.ast.mut_token) == .keyword_var) try out.append(self.arena, .{ .site = null });
    }

    /// Appends the elements of a list, which are not followed yet.
    fn listElements(self: *Flow, out: *Values, list_site: Site, depth: usize) Allocator.Error!void {
        for ((try self.trace(list_site, depth + 1)).items) |value| {
            const own = value.site orelse {
                try out.append(self.arena, .{ .site = null });
                continue;
            };
            const tree = &own.script.tree;
            var buffer: [2]Node.Index = undefined;
            if (tree.fullArrayInit(&buffer, own.node)) |list| {
                const array = if (list.ast.type_expr.unwrap()) |node| tree.fullArrayType(node) else null;
                const declared: ?Site = if (array) |own_type| .{ .script = own.script, .node = own_type.ast.elem_type } else null;
                for (list.ast.elements) |node| try out.append(self.arena, .{ .site = .{ .script = own.script, .node = node }, .type = declared });
            } else if (tree.nodeTag(own.node) == .array_cat) {
                for (sidesOf(tree, own.node)) |side| try self.listElements(out, .{ .script = own.script, .node = side }, depth + 1);
            } else try out.append(self.arena, .{ .site = null });
        }
    }

    /// Follows the field or declaration `name` of a value. In an initializer, the name and
    /// `=` are the two tokens before the value of a field.
    fn traceField(self: *Flow, out: *Values, value: Value, name: []const u8, depth: usize) Allocator.Error!void {
        const unknown: Value = .{ .site = null };
        const own = value.site orelse return out.append(self.arena, unknown);
        const tree = &own.script.tree;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, own.node)) |object| {
            for (object.ast.fields) |node| {
                if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(node) - 2), name)) return self.follow(out, .{ .script = own.script, .node = node }, depth);
            }
            const declared: Site = if (object.ast.type_expr.unwrap()) |node| .{ .script = own.script, .node = node } else value.type orelse return out.append(self.arena, unknown);
            return self.traceDefault(out, declared, name, depth);
        }
        const outer: Site = switch (self.importOf(own)) {
            .script => |script| .{ .script = script, .node = .root },
            .none => own,
            .elsewhere => return out.append(self.arena, unknown),
        };
        for (outer.script.membersOf(&buffer, outer.node) orelse return out.append(self.arena, unknown)) |member| {
            const declaration = outer.script.tree.fullVarDecl(member) orelse continue;
            if (outer.script.isWord(declaration.ast.mut_token + 1, name)) return self.traceDeclaration(out, outer.script, &declaration, depth);
        }
        try out.append(self.arena, unknown);
    }

    /// Follows the default of the field `name` of a type.
    fn traceDefault(self: *Flow, out: *Values, declared: Site, name: []const u8, depth: usize) Allocator.Error!void {
        for ((try self.trace(declared, depth + 1)).items) |value| {
            const default: ?Site = if (value.site) |own| defaultOf(own, name) else null;
            if (default) |site| try self.follow(out, site, depth) else try out.append(self.arena, .{ .site = null });
        }
    }

    fn defaultOf(container: Site, name: []const u8) ?Site {
        var buffer: [2]Node.Index = undefined;
        for (container.script.membersOf(&buffer, container.node) orelse return null) |member| {
            const field = container.script.tree.fullContainerField(member) orelse continue;
            if (!container.script.isWord(field.ast.main_token, name)) continue;
            return .{ .script = container.script, .node = field.ast.value_expr.unwrap() orelse return null };
        }
        return null;
    }

    /// Follows the argument at `index` of every call of a function. A function that is
    /// also used in another way can be called with anything.
    fn traceArguments(self: *Flow, out: *Values, function: Site, index: usize, declared: ?Site, depth: usize) Allocator.Error!void {
        const home = function.script;
        var buffer: [1]Node.Index = undefined;
        const name = home.tree.tokenSlice(home.tree.fullFnProto(&buffer, function.node).?.name_token orelse
            return out.append(self.arena, .{ .site = null }));
        const is_root = std.mem.findScalar(Node.Index, home.tree.rootDecls(), function.node) != null;
        var arguments: std.ArrayList(?Site) = .empty;
        for (self.scripts) |*script| for (0..script.tree.tokens.len) |i| {
            const token: TokenIndex = @intCast(i);
            if (!script.isWord(token, name)) continue;
            switch (self.mentionOf(home, script, token, is_root)) {
                .other => continue,
                .function => if (script.calls.get(token)) |node| {
                    const call = script.tree.fullCall(&buffer, node).?;
                    if (index < call.ast.params.len) {
                        try arguments.append(self.arena, .{ .script = script, .node = call.ast.params[index] });
                        continue;
                    }
                },
                .unclear => {},
            }
            try arguments.append(self.arena, null);
        };
        const way = try self.settledAt(function, arguments.items.len);
        for (arguments.items, 0..) |argument, i| if (way == null or way == i) {
            if (argument) |site| try self.followTyped(out, site, declared, depth) else try out.append(self.arena, .{ .site = null });
        };
    }

    /// Whether the word at `token` in `script` is a function of the same name in `home`.
    /// Unclear when `home` has two of that name. Enum literals and set fields are others.
    fn mentionOf(self: *const Flow, home: *const Script, script: *const Script, token: TokenIndex, is_root: bool) enum { function, other, unclear } {
        const tree = &script.tree;
        const before = if (token > 0) tree.tokenTag(token - 1) else .eof;
        if (before != .period) {
            if (script != home or tree.tokenTag(token + 1) == .colon) return .other;
            if (before != .keyword_fn) return .function;
            var count: usize = 0;
            for (1..tree.tokens.len) |i| count += @intFromBool(tree.tokenTag(@intCast(i - 1)) == .keyword_fn and
                script.isWord(@intCast(i), tree.tokenSlice(token)));
            return if (count == 1) .other else .unclear;
        }
        if (token < 2) return .other;
        switch (tree.tokenTag(token - 2)) {
            .identifier => {},
            .r_paren, .r_bracket, .r_brace, .question_mark, .period_asterisk => return .unclear,
            else => return .other,
        }
        if (token > 2 and tree.tokenTag(token - 3) == .period) return .unclear;
        switch (findBinding(script, token - 2) orelse return .unclear) {
            .declaration => |declaration| {
                const start = declaration.ast.init_node.unwrap() orelse return .unclear;
                return switch (self.importOf(.{ .script = script, .node = start })) {
                    .script => |target| if (target != home) .other else if (is_root) .function else .unclear,
                    .elsewhere => .other,
                    .none => .unclear,
                };
            },
            .parameter => |parameter| {
                const node = parameter.type orelse return .unclear;
                return if (script.isWord(tree.lastToken(node), "Build")) .other else .unclear;
            },
            .element => return .unclear,
        }
    }

    /// Whose `step` a callee is, also by another name as in `const add = std.Build.step`.
    pub fn stepOwner(self: *Flow, site: Site) Owner {
        self.visits = 0;
        var callee = site;
        while (true) {
            const tree = &callee.script.tree;
            if (tree.nodeTag(callee.node) == .field_access) {
                const object, const field = tree.nodeData(callee.node).node_and_token;
                if (callee.script.isWord(field, "step")) return self.ownerOf(.{ .script = callee.script, .node = object });
            }
            callee = self.definitionOf(callee) orelse return .other;
        }
    }

    pub const Owner = enum { build, other, unclear };

    /// Counts a name that is looked up. Names can lead to each other.
    fn isSpent(self: *Flow) bool {
        self.visits += 1;
        return self.visits > MAX_DEPTH;
    }

    /// Whether `site`, a value or a type, is a `std.Build` or a pointer to one. The name
    /// `b` is only trusted when nothing else tells.
    fn ownerOf(self: *Flow, site: Site) Owner {
        const script = site.script;
        const tree = &script.tree;
        if (self.isSpent()) return .unclear;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, site.node) != null) return .other;
        const inner: ?Node.Index = if (tree.fullPtrType(site.node)) |pointer|
            pointer.ast.child_type
        else if (tree.fullStructInit(&buffer, site.node)) |object|
            object.ast.type_expr.unwrap() orelse return .other
        else switch (tree.nodeTag(site.node)) {
            .optional_type, .address_of, .deref => tree.nodeData(site.node).node,
            .grouped_expression, .unwrap_optional => tree.nodeData(site.node).node_and_token[0],
            else => null,
        };
        if (inner) |node| return self.ownerOf(.{ .script = script, .node = node });
        const name = tree.lastToken(site.node);
        const found: Owner = switch (tree.nodeTag(site.node)) {
            .identifier => found: {
                const node = switch (findBinding(script, name) orelse break :found .unclear) {
                    .declaration => |declaration| declaration.ast.type_node.unwrap() orelse declaration.ast.init_node.unwrap(),
                    .parameter => |parameter| parameter.type,
                    .element => null,
                };
                break :found self.ownerOf(.{ .script = script, .node = node orelse break :found .unclear });
            },
            .field_access => found: {
                if (script.isWord(name, "Build") and self.isStd(.{ .script = script, .node = tree.nodeData(site.node).node_and_token[0] })) break :found .build;
                break :found self.ownerOf(self.definitionOf(site) orelse break :found .unclear);
            },
            else => return .unclear,
        };
        return if (found == .unclear and script.isWord(name, "b")) .build else found;
    }

    fn isStd(self: *Flow, site: Site) bool {
        const tree = &site.script.tree;
        const token = tree.nodeMainToken(site.node);
        if (tree.tokenTag(token) == .builtin) return std.mem.eql(u8, tree.tokenSlice(token), "@import") and std.mem.eql(u8, tree.tokenSlice(token + 2), "\"std\"");
        if (tree.nodeTag(site.node) != .identifier) return false;
        return if (self.definitionOf(site)) |own| self.isStd(own) else site.script.isWord(token, "std");
    }

    /// The value of the constant that `site` names, as `name` or as `container.name`.
    fn definitionOf(self: *Flow, site: Site) ?Site {
        const tree = &site.script.tree;
        if (self.isSpent()) return null;
        switch (tree.nodeTag(site.node)) {
            .identifier => switch (findBinding(site.script, tree.nodeMainToken(site.node)) orelse return null) {
                .declaration => |declaration| return .{ .script = site.script, .node = declaration.ast.init_node.unwrap() orelse return null },
                else => return null,
            },
            .field_access => {
                const object, const field = tree.nodeData(site.node).node_and_token;
                var outer: Site = .{ .script = site.script, .node = object };
                while (self.definitionOf(outer)) |own| outer = own;
                switch (self.importOf(outer)) {
                    .script => |script| outer = .{ .script = script, .node = .root },
                    .none => {},
                    .elsewhere => return null,
                }
                var buffer: [2]Node.Index = undefined;
                for (outer.script.membersOf(&buffer, outer.node) orelse return null) |member| {
                    const declaration = outer.script.tree.fullVarDecl(member) orelse continue;
                    if (!outer.script.isWord(declaration.ast.mut_token + 1, tree.tokenSlice(field))) continue;
                    return .{ .script = outer.script, .node = declaration.ast.init_node.unwrap() orelse return null };
                }
                return null;
            },
            else => return null,
        }
    }

    /// The script that `site` imports.
    fn importOf(self: *const Flow, site: Site) union(enum) { none, script: *const Script, elsewhere } {
        const tree = &site.script.tree;
        const token = tree.nodeMainToken(site.node);
        if (tree.tokenTag(token) != .builtin or !std.mem.eql(u8, tree.tokenSlice(token), "@import")) return .none;
        if (tree.tokenTag(token + 2) != .string_literal) return .elsewhere;
        const quoted = tree.tokenSlice(token + 2);
        var buffer: [affected_tests.MAX_PATH_BYTES]u8 = undefined;
        const base = std.fs.path.dirnamePosix(site.script.path) orelse "";
        const path = affected_tests.resolvePath(&buffer, base, quoted[1 .. quoted.len - 1]) catch return .elsewhere;
        for (self.scripts) |*script| if (std.mem.eql(u8, script.path, path)) return .{ .script = script };
        return .elsewhere;
    }
};

fn sidesOf(tree: *const Ast, node: Node.Index) [2]Node.Index {
    const left, const right = tree.nodeData(node).node_and_node;
    return .{ left, right };
}

/// What the word at `token` is bound to. Zig has no shadowing, so there is one at most.
/// Null for what is not followed, like the capture of an `if`.
fn findBinding(script: *const Script, token: TokenIndex) ?Binding {
    const tree = &script.tree;
    const name = tree.tokenSlice(token);
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.fullVarDecl(node)) |declaration| {
            const own = declaration.ast.mut_token + 1;
            if (script.isWord(own, name) and script.contains(scopeOf(script, own), token)) return .{ .declaration = declaration };
        } else if (tree.fullFor(node)) |loop| {
            if (!script.contains(loop.ast.then_expr, token)) continue;
            var at = loop.payload_token;
            for (loop.ast.inputs) |input| {
                if (tree.tokenTag(at) == .asterisk) at += 1;
                if (script.isWord(at, name)) return .{ .element = .{ .loop = node, .list = input } };
                at += 2;
            }
        } else if (tree.nodeTag(node) == .fn_decl and script.contains(node, token)) {
            var buffer: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node).?;
            var parameters = proto.iterate(tree);
            var index: usize = 0;
            while (parameters.next()) |parameter| : (index += 1) {
                const own = parameter.name_token orelse continue;
                if (script.isWord(own, name)) return .{ .parameter = .{ .function = node, .index = index, .type = parameter.type_expr } };
            }
        }
    }
    return null;
}

/// The innermost block or container around `token`.
fn scopeOf(script: *const Script, token: TokenIndex) Node.Index {
    const tree = &script.tree;
    var scope: Node.Index = .root;
    var size: usize = std.math.maxInt(usize);
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const is_scope = switch (tree.nodeTag(node)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => true,
            else => tree.fullContainerDecl(&buffer, node) != null,
        };
        if (!is_scope or !script.contains(node, token)) continue;
        const own_size = tree.lastToken(node) - tree.firstToken(node);
        if (own_size < size) {
            size = own_size;
            scope = node;
        }
    }
    return scope;
}
