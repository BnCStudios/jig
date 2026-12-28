//! Which declarations of a set of Zig files a test target can reach, found from
//! source alone.
//!
//! `Index.addFile` cuts a file into units: one per container-level declaration,
//! at any depth, and one for the file itself. The text of a unit excludes the
//! units inside it. `Closure` starts at a file and collects the units that
//! the compiler could analyze or the tests could run. What it leaves out can be
//! replaced by a compile error without the compiler noticing, and
//! `decl_reach_oracle.zig` holds it to that.
//!
//! Why this is sound. The compiler analyzes a declaration for one of these
//! reasons, and each of them is a rule here:
//! - It is a `test`, a `comptime` block or an `export` of an analyzed container.
//!   Tests only count in files of the module under test. Container fields belong
//!   to the unit around them, so they are always included.
//! - Analyzed code in the same file names it. Such a name can only mean a
//!   declaration of an enclosing container, because a local must not shadow one.
//! - Analyzed code names it after a dot. The type before the dot is not known
//!   here, so `.name` reaches every `name` of every analyzed container, of which
//!   the private ones only from their own file.
//! - Code gets hold of the container as a value, and picks the declaration by a
//!   name that is not in the source, as `std` does with `format` or `eql` and as
//!   `@field` or a list of declarations can. A container escapes when it is
//!   mentioned in any way but as `container.name`, an alias, a discard, or a
//!   callee. All public declarations of an escaped container are reached, and
//!   escape too. There is no list of names that `std` might ask for.
//! - A computed `@field` or `@hasDecl` can also see private declarations of its
//!   own file, so the whole file is reached.
//! - The start code looks for it in the root file, see `root_names`.
//! - Code that is not in the index names it. The caller has to say which files
//!   such code can import, see `Closure.expose`.
//!
//! `@src()` tells the position of the code around it, so the file then counts
//! with every byte. Comments and white space do not count otherwise.
//!
//! Not covered: line numbers that a test reads from a stack trace, and numbers
//! that the compiler gives to types and errors in the order it finds them. The
//! language rules above are those of Zig 0.17.
//!
//! Nothing here performs I/O. Sizes are bounded, and there is no recursion but
//! that of the parser and `AstGen`, on nesting that `parseBounded` limits.

const std = @import("std");
const static_check = @import("static_check.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Tag = std.zig.Token.Tag;
const TokenIndex = Ast.TokenIndex;
const assert = std.debug.assert;

pub const MAX_UNITS = 1 << 18;
pub const MAX_CONTAINERS = 1 << 18;
pub const MAX_REFS = 1 << 22;
/// Tokens read per file to find the uses of local aliases. Beyond it, they
/// count as escaped.
pub const MAX_ALIAS_WORK = 1 << 22;
/// Constants between a name and `@import("std")`.
const MAX_STD_ALIASES = 4;

pub const Digest = [Sha256.digest_length]u8;
const none = std.math.maxInt(u32);

/// Names that `std` looks up in the root source file. In a test build that is
/// the test runner, so these only matter to commands that build something else.
/// A test in `affected_tests_cli.zig` compares the list with `std`.
pub const root_names = [_][]const u8{
    "main",
    "panic",
    "debug",
    "os",
    "std_options",
    "std_options_FilePermissions",
    "std_options_cwd",
    "std_options_debug_io",
    "std_options_debug_threaded_io",
    "std_options_elf_debug_info_search_paths",
    "DllMain",
    "EfiMain",
    "WinMain",
    "WinMainCRTStartup",
    "wWinMain",
    "wWinMainCRTStartup",
    "DllMainCRTStartup",
    "_DllMainCRTStartup",
    "_initialize",
    "_start",
    "__start",
};

/// An `@import` or `@embedFile` that the caller has resolved.
pub const FileRef = struct {
    /// Of the `@` in the source.
    offset: u32,
    file: u32,
    kind: Kind,

    pub const Kind = enum {
        /// `@import` of a path, which stays in the module.
        import_path,
        import_named,
        embed,

        pub fn isImport(kind: Kind) bool {
            return kind != .embed;
        }
    };
};

pub const Status = enum {
    not_read,
    ok,
    parse_error,
    /// Reported for the whole file, however little of it is analyzed.
    compile_error,
    /// Beyond the bounds of the parser or of this module.
    too_large,
};

/// A source and what is wrong with it. Apart from `Index`, because this is most
/// of the work and files do not depend on each other for it.
pub const Parsed = struct {
    status: Status,
    /// Set if `status` is `ok`. Borrows the source.
    tree: ?Ast = null,

    pub fn init(gpa: Allocator, source: [:0]const u8) Allocator.Error!Parsed {
        var tree = switch (try static_check.parseBounded(gpa, source, .zig)) {
            .tree => |tree| tree,
            .refused => return .{ .status = .too_large },
        };
        var is_kept = false;
        defer if (!is_kept) tree.deinit(gpa);
        if (tree.errors.len != 0) return .{ .status = .parse_error };
        var zir = try std.zig.AstGen.generate(gpa, tree);
        defer zir.deinit(gpa);
        if (zir.hasCompileErrors()) return .{ .status = .compile_error };
        is_kept = true;
        return .{ .status = .ok, .tree = tree };
    }

    pub fn deinit(parsed: *Parsed, gpa: Allocator) void {
        if (parsed.tree) |*tree| tree.deinit(gpa);
        parsed.* = undefined;
    }
};

/// What analyzed code does with a declaration or container, weakest first.
const Use = enum(u8) {
    none,
    /// Analyzed.
    reached,
    /// Its public declarations are analyzed, but not handed on.
    listed,
    /// Anything can happen to its public declarations.
    escaped,

    fn covers(a: Use, b: Use) bool {
        return @backingInt(a) >= @backingInt(b);
    }
};

const Unit = struct {
    /// Of the text without nested units, comments and white space.
    digest: Digest = @splat(0),
    file: u32,
    /// `none` for a file.
    parent: u32,
    container: u32,
    name: u32 = none,
    /// Where it stands in the text of its parent, counted in tokens.
    offset: u32 = 0,
    /// Of its first token in the file, for `decl_reach_oracle.zig`.
    start: u32,
    depth: u32,
    first_ref: u32 = 0,
    ref_count: u32 = 0,
    first_container: u32 = none,
    next_sibling: u32 = none,
    next_same_name: u32 = none,
    kind: Kind,
    is_public: bool = false,
    has_source_location: bool = false,
    has_computed_name: bool = false,

    const Kind = enum { file, function, variable, @"test", always };
};

const Container = struct {
    /// The unit whose text holds it.
    owner: u32,
    first_child: u32 = none,
    last_child: u32 = none,
    next_in_owner: u32 = none,
    /// As soon as the owner is reached.
    use: Use,
    /// The owner is a name for it, and passes on what happens to that name.
    is_alias: bool = false,
};

const Ref = struct {
    target: u32,
    kind: Kind,
    use: Use,
    is_alias: bool = false,

    const Kind = enum(u8) { unit, member, import_path, import_named, embed, container };
};

const File = struct {
    status: Status = .not_read,
    first_unit: u32 = 0,
    unit_count: u32 = 0,
    /// The file as a container. The unit of the file also owns those in the types
    /// and defaults of its fields.
    container: u32 = none,
};

pub const Index = struct {
    gpa: Allocator,
    /// By the numbers that the caller gave.
    files: []File,
    units: std.ArrayList(Unit) = .empty,
    containers: std.ArrayList(Container) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    names: std.StringArrayHashMapUnmanaged(u32) = .empty,
    name_bytes: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, file_count: usize) Allocator.Error!Index {
        const files = try gpa.alloc(File, file_count);
        @memset(files, .{});
        return .{ .gpa = gpa, .files = files, .name_bytes = .init(gpa) };
    }

    pub fn deinit(index: *Index) void {
        const gpa = index.gpa;
        index.name_bytes.deinit();
        index.names.deinit(gpa);
        index.refs.deinit(gpa);
        index.containers.deinit(gpa);
        index.units.deinit(gpa);
        gpa.free(index.files);
        index.* = undefined;
    }

    /// Adds one file. `refs` must be in source order. A file whose status is
    /// not `ok` proves nothing about the targets that import it.
    pub fn addFile(index: *Index, file: u32, parsed: *const Parsed, refs: []const FileRef) Allocator.Error!Status {
        assert(index.files[file].status == .not_read);
        var status = parsed.status;
        if (status == .ok) {
            var reader: Reader = .{ .index = index, .tree = &parsed.tree.?, .file = file, .file_refs = refs };
            defer reader.deinit();
            reader.read() catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.TooLarge => status = .too_large,
            };
        }
        index.files[file].status = status;
        index.assertInvariants();
        return status;
    }

    pub fn assertInvariants(index: *const Index) void {
        assert(index.units.items.len <= MAX_UNITS);
        assert(index.containers.items.len <= MAX_CONTAINERS);
        assert(index.refs.items.len <= MAX_REFS);
    }

    pub fn unitsOf(index: *const Index, file: u32) []const Unit {
        const info = &index.files[file];
        return index.units.items[info.first_unit..][0..info.unit_count];
    }

    /// Declarations in a file, at any depth.
    pub fn declCount(index: *const Index, file: u32) u32 {
        return index.files[file].unit_count -| 1;
    }

    /// The number of `text` as a name. The value in the map is the first unit
    /// that has it.
    fn intern(index: *Index, text: []const u8) Allocator.Error!u32 {
        const entry = try index.names.getOrPut(index.gpa, text);
        if (!entry.found_existing) {
            errdefer index.names.swapRemoveAt(entry.index);
            entry.key_ptr.* = try index.name_bytes.allocator().dupe(u8, text);
            entry.value_ptr.* = none;
        }
        return @intCast(entry.index);
    }
};

/// Turns one syntax tree into units, containers and references.
const Reader = struct {
    index: *Index,
    tree: *const Ast,
    file: u32,
    file_refs: []const FileRef,
    next_file_ref: usize = 0,
    scopes: std.ArrayList(Scope) = .empty,
    stack: std.ArrayList(Open) = .empty,
    /// Of this file.
    children: std.AutoHashMapUnmanaged(ChildKey, Child) = .empty,
    /// References by the unit they are in, until they are sorted by it.
    found: std.ArrayList(struct { unit: u32, ref: Ref }) = .empty,
    alias_work: usize = 0,

    const Error = error{ OutOfMemory, TooLarge };

    const ChildKey = struct { container: u32, name: u32 };
    const Child = struct { unit: u32, init: ?Span };
    const Span = struct { first: TokenIndex, last: TokenIndex };

    /// A stretch of tokens that is a unit or a container.
    const Scope = struct {
        span: Span,
        kind: union(enum) {
            container: struct { use: Use },
            unit: Decl,
        },

        fn lessThan(_: void, a: Scope, b: Scope) bool {
            if (a.span.first != b.span.first) return a.span.first < b.span.first;
            if (a.span.last != b.span.last) return a.span.last > b.span.last;
            // Only a file starts and ends with its container.
            return a.kind == .unit and b.kind == .container;
        }
    };

    const Decl = struct {
        kind: Unit.Kind,
        name: ?TokenIndex = null,
        is_public: bool = false,
        /// The value of a constant without a type, which may be an alias.
        init: ?Span = null,
    };

    const Open = struct {
        last: TokenIndex,
        kind: union(enum) {
            container: u32,
            unit: struct {
                id: u32,
                decl: Decl,
                last: TokenIndex,
                hasher: Sha256,
                count: u32 = 0,
            },
        },
    };

    fn deinit(r: *Reader) void {
        const gpa = r.index.gpa;
        r.found.deinit(gpa);
        r.children.deinit(gpa);
        r.stack.deinit(gpa);
        r.scopes.deinit(gpa);
    }

    fn read(r: *Reader) Error!void {
        const index = r.index;
        const first_unit = index.units.items.len;
        try r.findScopes();
        try r.addScopes();
        r.stack.clearRetainingCapacity();
        try r.readTokens(@intCast(first_unit));
        index.files[r.file].first_unit = @intCast(first_unit);
        index.files[r.file].unit_count = @intCast(index.units.items.len - first_unit);
        try r.storeRefs();
    }

    fn findScopes(r: *Reader) Error!void {
        const gpa = r.index.gpa;
        const tree = r.tree;
        const all: Span = .{ .first = 0, .last = @intCast(tree.tokens.len - 1) };
        try r.scopes.append(gpa, .{ .span = all, .kind = .{ .unit = .{ .kind = .file } } });
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [2]Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, node) orelse continue;
            const is_file = tree.nodeTag(node) == .root;
            const span: Span = if (is_file) all else .{
                .first = container.layout_token orelse container.ast.main_token,
                .last = tree.lastToken(node),
            };
            // The value of a field-like name is an instance of the other kinds,
            // which `container.name` can thus let out.
            const is_struct = is_file or tree.tokenTag(container.ast.main_token) == .keyword_struct;
            try r.scopes.append(gpa, .{ .span = span, .kind = .{ .container = .{ .use = if (is_struct) .reached else .escaped } } });
            for (container.ast.members) |member| {
                if (tree.fullContainerField(member) != null) continue;
                var last = tree.lastToken(member);
                if (r.tagAt(last + 1) == .semicolon) last += 1;
                try r.scopes.append(gpa, .{
                    .span = .{ .first = tree.firstToken(member), .last = last },
                    .kind = .{ .unit = r.describe(member) },
                });
            }
        }
        std.mem.sortUnstable(Scope, r.scopes.items, {}, Scope.lessThan);
    }

    fn describe(r: *const Reader, node: Ast.Node.Index) Decl {
        const tree = r.tree;
        if (tree.nodeTag(node) == .test_decl) return .{ .kind = .@"test" };
        if (tree.fullVarDecl(node)) |decl| {
            const is_alias = tree.tokenTag(decl.ast.mut_token) == .keyword_const and decl.ast.type_node == .none;
            const value = if (is_alias) decl.ast.init_node.unwrap() else null;
            return .{
                .kind = if (r.isExport(decl.extern_export_token)) .always else .variable,
                .name = decl.ast.mut_token + 1,
                .is_public = decl.visib_token != null,
                .init = if (value) |init| .{ .first = tree.firstToken(init), .last = tree.lastToken(init) } else null,
            };
        }
        var buffer: [1]Ast.Node.Index = undefined;
        if (tree.fullFnProto(&buffer, node)) |proto| return .{
            .kind = if (r.isExport(proto.extern_export_inline_token)) .always else .function,
            .name = proto.name_token,
            .is_public = proto.visib_token != null,
        };
        // A `comptime` block, or something that this module does not know.
        return .{ .kind = .always };
    }

    fn isExport(r: *const Reader, token: ?TokenIndex) bool {
        return r.tagAt(token orelse return false) == .keyword_export;
    }

    /// Numbers units and containers in source order, and links them.
    fn addScopes(r: *Reader) Error!void {
        const index = r.index;
        const gpa = index.gpa;
        for (r.scopes.items) |*scope| {
            r.closeBefore(scope.span.first);
            const owner = r.innermostUnit();
            switch (scope.kind) {
                .container => |container| {
                    if (index.containers.items.len == MAX_CONTAINERS) return error.TooLarge;
                    const id: u32 = @intCast(index.containers.items.len);
                    const unit = &index.units.items[owner.?.id];
                    const is_file = r.innermostContainer() == null;
                    if (is_file) index.files[r.file].container = id;
                    var added: Container = .{ .owner = owner.?.id, .use = container.use, .next_in_owner = unit.first_container };
                    if (container.use == .reached and !is_file) {
                        if (r.isInit(owner.?.decl, scope.span)) {
                            added.is_alias = true;
                        } else if (!r.isBase(scope.span.last)) {
                            added.use = .escaped;
                        }
                    }
                    try index.containers.append(gpa, added);
                    unit.first_container = id;
                    try r.stack.append(gpa, .{ .last = scope.span.last, .kind = .{ .container = id } });
                },
                .unit => |*decl| {
                    if (index.units.items.len == MAX_UNITS) return error.TooLarge;
                    const id: u32 = @intCast(index.units.items.len);
                    const container = r.innermostContainer();
                    var unit: Unit = .{
                        .file = r.file,
                        .start = r.tree.tokenStart(scope.span.first),
                        .kind = decl.kind,
                        .is_public = decl.is_public,
                        .parent = if (owner) |o| o.id else none,
                        .depth = if (owner) |o| index.units.items[o.id].depth + 1 else 0,
                        .container = container orelse none,
                    };
                    if (decl.name) |token| {
                        unit.name = try r.nameAt(token);
                        const first = &index.names.values()[unit.name];
                        unit.next_same_name = first.*;
                        first.* = id;
                        try r.children.put(gpa, .{ .container = container.?, .name = unit.name }, .{ .unit = id, .init = decl.init });
                    }
                    try index.units.append(gpa, unit);
                    if (container) |c| {
                        const parent = &index.containers.items[c];
                        if (parent.last_child == none) {
                            parent.first_child = id;
                        } else {
                            index.units.items[parent.last_child].next_sibling = id;
                        }
                        parent.last_child = id;
                    }
                    try r.open(id, scope);
                },
            }
        }
    }

    fn open(r: *Reader, id: u32, scope: *const Scope) Allocator.Error!void {
        try r.stack.append(r.index.gpa, .{ .last = scope.span.last, .kind = .{ .unit = .{
            .id = id,
            .decl = scope.kind.unit,
            .last = scope.span.last,
            .hasher = .init(.{}),
        } } });
    }

    fn closeBefore(r: *Reader, token: TokenIndex) void {
        while (r.stack.items.len != 0) {
            const top = &r.stack.items[r.stack.items.len - 1];
            if (top.last >= token) return;
            switch (top.kind) {
                .container => {},
                .unit => |*unit| unit.hasher.final(&r.index.units.items[unit.id].digest),
            }
            r.stack.items.len -= 1;
        }
    }

    const OpenUnit = @FieldType(@FieldType(Open, "kind"), "unit");

    fn innermostUnit(r: *Reader) ?*OpenUnit {
        var i = r.stack.items.len;
        while (i != 0) {
            i -= 1;
            switch (r.stack.items[i].kind) {
                .unit => |*unit| return unit,
                .container => {},
            }
        }
        return null;
    }

    fn innermostContainer(r: *const Reader) ?u32 {
        var i = r.stack.items.len;
        while (i != 0) {
            i -= 1;
            switch (r.stack.items[i].kind) {
                .unit => {},
                .container => |id| return id,
            }
        }
        return null;
    }

    /// Walks the scopes a second time, now that every declaration is known.
    fn readTokens(r: *Reader, first_unit: u32) Error!void {
        const index = r.index;
        const gpa = index.gpa;
        var next_unit = first_unit;
        var next_container: u32 = @intCast(index.containers.items.len);
        for (r.scopes.items) |*scope| next_container -= @intFromBool(scope.kind == .container);
        var next_scope: usize = 0;
        for (0..r.tree.tokens.len) |i| {
            const token: TokenIndex = @intCast(i);
            r.closeBefore(token);
            while (next_scope < r.scopes.items.len) : (next_scope += 1) {
                const scope = &r.scopes.items[next_scope];
                if (scope.span.first != token) break;
                switch (scope.kind) {
                    .container => {
                        try r.stack.append(gpa, .{ .last = scope.span.last, .kind = .{ .container = next_container } });
                        next_container += 1;
                    },
                    .unit => {
                        if (r.innermostUnit()) |parent| index.units.items[next_unit].offset = parent.count;
                        try r.open(next_unit, scope);
                        next_unit += 1;
                    },
                }
            }
            const unit = r.innermostUnit().?;
            const tag = r.tagAt(token);
            switch (tag) {
                .doc_comment, .container_doc_comment, .eof => continue,
                .identifier => try r.readIdentifier(unit, token),
                .builtin => try r.readBuiltin(unit, token),
                else => {},
            }
            // No token holds a line break.
            unit.hasher.update(tag.lexeme() orelse r.textAt(token));
            unit.hasher.update("\n");
            unit.count += 1;
        }
        r.closeBefore(none);
        assert(next_unit == index.units.items.len and next_scope == r.scopes.items.len);
        r.assertInvariants();
    }

    /// Between two files: every scope is closed, and every import was seen.
    fn assertInvariants(r: *const Reader) void {
        assert(r.stack.items.len == 0);
        assert(r.next_file_ref == r.file_refs.len);
    }

    fn readIdentifier(r: *Reader, unit: *const OpenUnit, token: TokenIndex) Error!void {
        if (unit.decl.name == token) return;
        if (r.tagBefore(token, 1) == .period) {
            // The name of a field in a struct literal.
            const before = r.tagBefore(token, 2);
            if (r.tagAt(token + 1) == .equal and (before == .l_brace or before == .comma)) return;
            if (before == .keyword_error or r.isInStd(token)) return;
            const how = r.classify(unit, token);
            return r.addRef(unit.id, .{ .kind = .member, .target = try r.nameAt(token), .use = how.use, .is_alias = how.is_alias });
        }
        const name = try r.nameAt(token);
        var i = r.stack.items.len;
        while (i != 0) {
            i -= 1;
            const container = switch (r.stack.items[i].kind) {
                .unit => continue,
                .container => |id| id,
            };
            const child = r.children.get(.{ .container = container, .name = name }) orelse continue;
            const how = r.classify(unit, token);
            try r.addRef(unit.id, .{ .kind = .unit, .target = child.unit, .use = how.use, .is_alias = how.is_alias });
        }
    }

    fn readBuiltin(r: *Reader, unit: *const OpenUnit, token: TokenIndex) Error!void {
        const text = r.textAt(token);
        const Known = enum { @"@import", @"@embedFile", @"@This", @"@src", @"@field", @"@hasDecl" };
        switch (std.meta.stringToEnum(Known, text) orelse return) {
            .@"@import", .@"@embedFile" => {
                const start = r.tree.tokenStart(token);
                const how: Mention = if (r.tagAt(token + 3) == .r_paren) r.classify(unit, token + 3) else .{};
                while (r.next_file_ref < r.file_refs.len) : (r.next_file_ref += 1) {
                    const ref = &r.file_refs[r.next_file_ref];
                    if (ref.offset > start) break;
                    assert(ref.offset == start);
                    try r.addRef(unit.id, switch (ref.kind) {
                        .embed => .{ .kind = .embed, .target = ref.file, .use = .reached },
                        inline .import_path, .import_named => |kind| .{
                            .kind = @field(Ref.Kind, @tagName(kind)),
                            .target = ref.file,
                            .use = how.use,
                            .is_alias = how.is_alias,
                        },
                    });
                }
            },
            .@"@This" => {
                const how = r.classify(unit, token + 2);
                try r.addRef(unit.id, .{ .kind = .container, .target = r.innermostContainer().?, .use = how.use, .is_alias = how.is_alias });
            },
            .@"@src" => r.index.units.items[unit.id].has_source_location = true,
            .@"@field", .@"@hasDecl" => {
                const argument = r.secondArgument(token + 1);
                const end = r.tagAt(argument + 1);
                if (r.tagAt(argument) == .string_literal and (end == .r_paren or end == .comma)) {
                    try r.addRef(unit.id, .{ .kind = .member, .target = try r.nameOfString(r.textAt(argument)), .use = .escaped });
                } else {
                    r.index.units.items[unit.id].has_computed_name = true;
                }
            },
        }
    }

    fn secondArgument(r: *const Reader, l_paren: TokenIndex) TokenIndex {
        var depth: usize = 0;
        var token = l_paren;
        while (true) : (token += 1) switch (r.tagAt(token)) {
            .l_paren, .l_brace, .l_bracket => depth += 1,
            .r_paren, .r_brace, .r_bracket => depth -= 1,
            .comma => if (depth == 1) return token + 1,
            .eof => return token,
            else => {},
        };
    }

    const Mention = struct { use: Use = .escaped, is_alias: bool = false };

    /// What the code around does with the name, `@import(..)` or `@This()` that
    /// ends at `last`. Anything not known to be harmless is an escape.
    fn classify(r: *Reader, unit: *const OpenUnit, last: TokenIndex) Mention {
        if (r.isBase(last)) return .{ .use = .reached };
        // A container cannot be called.
        if (r.tagAt(last + 1) == .l_paren) return .{ .use = .reached };
        const first = r.chainStart(last) orelse return .{};
        const before = r.tagBefore(first, 1);
        if (before == .keyword_test) return .{ .use = .reached };
        if (r.isInit(unit.decl, .{ .first = first, .last = last })) return .{ .use = .reached, .is_alias = true };
        if (before == .equal and r.tagAt(last + 1) == .semicolon and r.tagBefore(first, 2) == .identifier) {
            const name = r.textAt(first - 2);
            const start = r.tagBefore(first, 3);
            if (std.mem.eql(u8, name, "_")) {
                if (start == .l_brace or start == .r_brace or start == .semicolon) return .{ .use = .reached };
            } else if (start == .keyword_const and !r.localEscapes(name, last + 1, unit.last)) {
                return .{ .use = .reached };
            }
        }
        if (before == .l_paren and r.tagAt(last + 1) == .r_paren and r.isRefAllDecls(first - 2)) return .{ .use = .listed };
        return .{};
    }

    /// Whether `.name` follows, so that only this member of it is used.
    fn isBase(r: *const Reader, last: TokenIndex) bool {
        return r.tagAt(last + 1) == .period and r.tagAt(last + 2) == .identifier;
    }

    fn isInit(r: *const Reader, decl: Decl, span: Span) bool {
        _ = r;
        const init = decl.init orelse return false;
        return init.first == span.first and init.last == span.last;
    }

    /// The first token of `a.b.c`, where `a` may also be `@import("a")` or
    /// `@This()`. Null for anything else before the names.
    fn chainStart(r: *const Reader, last: TokenIndex) ?TokenIndex {
        var token = last;
        while (true) {
            if (r.tagAt(token) == .r_paren) {
                if (r.tagBefore(token, 2) == .l_paren and r.tagBefore(token, 1) == .string_literal) {
                    if (token >= 3 and r.isBuiltin(token - 3, "@import")) return token - 3;
                } else if (r.tagBefore(token, 1) == .l_paren) {
                    if (token >= 2 and r.isBuiltin(token - 2, "@This")) return token - 2;
                }
                return null;
            }
            if (r.tagAt(token) != .identifier) return null;
            if (r.tagBefore(token, 1) != .period) return token;
            if (token < 2) return null;
            token -= 2;
        }
    }

    /// Whether a local constant is used in any way but `name.member`.
    fn localEscapes(r: *Reader, name: []const u8, first: TokenIndex, last: TokenIndex) bool {
        r.alias_work += last - first;
        if (r.alias_work > MAX_ALIAS_WORK) return true;
        var token = first;
        while (token < last) : (token += 1) {
            if (r.tagAt(token) != .identifier or r.tagBefore(token, 1) == .period or r.isBase(token)) continue;
            const other = r.textAt(token);
            // `x` can also be written `@"x"`.
            if (other[0] == '@' or std.mem.eql(u8, other, name)) return true;
        }
        return name[0] == '@';
    }

    /// Whether `token` ends `std.testing.refAllDecls`, which analyzes the public
    /// declarations of its argument and does nothing else with them.
    fn isRefAllDecls(r: *const Reader, token: TokenIndex) bool {
        if (r.tagAt(token) != .identifier or !std.mem.eql(u8, r.textAt(token), "refAllDecls")) return false;
        if (r.tagBefore(token, 1) != .period or token < 2) return false;
        return r.isStdTesting(token - 2);
    }

    fn isStdTesting(r: *const Reader, token: TokenIndex) bool {
        const last = if (r.tagBefore(token, 1) == .period) token else last: {
            const init = r.initOf(token) orelse return false;
            break :last init.last;
        };
        // Exactly `std.testing`, where `std` may be the import itself.
        if (r.tagAt(last) != .identifier or !std.mem.eql(u8, r.textAt(last), "testing")) return false;
        if (last < 2 or r.tagBefore(last, 1) != .period) return false;
        const first = r.chainStart(last) orelse return false;
        const is_short = first == last - 2 or (r.tagAt(first) == .builtin and first + 5 == last);
        return is_short and r.isInStd(last);
    }

    /// Whether the chain of names that ends at `token` begins at `std`. All of
    /// its names are then in `std`, or in a declaration behind `root_names`.
    fn isInStd(r: *const Reader, token: TokenIndex) bool {
        var last = token;
        for (0..MAX_STD_ALIASES) |_| {
            const first = r.chainStart(last) orelse return false;
            if (r.tagAt(first) == .builtin) {
                return r.isBuiltin(first, "@import") and std.mem.eql(u8, r.textAt(first + 2), "\"std\"");
            }
            const init = r.initOf(first) orelse return false;
            if (r.chainStart(init.last) != init.first) return false;
            last = init.last;
        }
        return false;
    }

    /// The value of the constant in an enclosing container that `token` names.
    fn initOf(r: *const Reader, token: TokenIndex) ?Span {
        const name: u32 = @intCast(r.index.names.getIndex(r.textAt(token)) orelse return null);
        var i = r.stack.items.len;
        while (i != 0) {
            i -= 1;
            switch (r.stack.items[i].kind) {
                .unit => {},
                .container => |id| if (r.children.get(.{ .container = id, .name = name })) |child| return child.init,
            }
        }
        return null;
    }

    fn addRef(r: *Reader, unit: u32, ref: Ref) Error!void {
        if (r.index.refs.items.len + r.found.items.len == MAX_REFS) return error.TooLarge;
        try r.found.append(r.index.gpa, .{ .unit = unit, .ref = ref });
    }

    /// Counting sort by unit. The references of a unit then lie together.
    fn storeRefs(r: *Reader) Error!void {
        const index = r.index;
        const units = index.units.items;
        for (r.found.items) |*found| units[found.unit].ref_count += 1;
        var next: u32 = @intCast(index.refs.items.len);
        for (units[index.files[r.file].first_unit..]) |*unit| {
            unit.first_ref = next;
            next += unit.ref_count;
            unit.ref_count = 0;
        }
        const refs = try index.refs.addManyAsSlice(index.gpa, r.found.items.len);
        const start = index.refs.items.len - refs.len;
        for (r.found.items) |*found| {
            const unit = &units[found.unit];
            refs[unit.first_ref + unit.ref_count - start] = found.ref;
            unit.ref_count += 1;
        }
    }

    fn tagAt(r: *const Reader, token: TokenIndex) Tag {
        return if (token < r.tree.tokens.len) r.tree.tokenTag(token) else .eof;
    }

    fn tagBefore(r: *const Reader, token: TokenIndex, distance: TokenIndex) Tag {
        return if (token < distance) .eof else r.tree.tokenTag(token - distance);
    }

    fn isBuiltin(r: *const Reader, token: TokenIndex, name: []const u8) bool {
        return r.tagAt(token) == .builtin and std.mem.eql(u8, r.textAt(token), name);
    }

    /// Only for tokens without a fixed text.
    fn textAt(r: *const Reader, token: TokenIndex) []const u8 {
        const start = r.tree.tokenStart(token);
        const source = r.tree.source;
        // Names are most of what is asked for, and need no tokenizer.
        if (r.tagAt(token) != .identifier or source[start] == '@') return r.tree.tokenSlice(token);
        var end = start + 1;
        while (std.ascii.isAlphanumeric(source[end]) or source[end] == '_') end += 1;
        return source[start..end];
    }

    fn nameAt(r: *Reader, token: TokenIndex) Allocator.Error!u32 {
        const text = r.textAt(token);
        // `@"name"` is the same as `name`.
        return if (text[0] == '@') r.nameOfString(text[1..]) else r.index.intern(text);
    }

    fn nameOfString(r: *Reader, quoted: []const u8) Allocator.Error!u32 {
        const inner = quoted[1 .. quoted.len - 1];
        if (std.mem.findScalar(u8, inner, '\\') == null) return r.index.intern(inner);
        const gpa = r.index.gpa;
        const text = std.zig.string_literal.parseAlloc(gpa, quoted) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidLiteral => unreachable, // AstGen has accepted it.
        };
        defer gpa.free(text);
        return r.index.intern(text);
    }
};

/// The declarations behind one target. Reusable, so that a plan for many targets
/// allocates once.
pub const Closure = struct {
    index: *const Index,
    units: []Use,
    /// How far the consequences of `units` have been followed.
    followed: []Use,
    containers: []Use,
    names: []Use,
    /// Names after a dot by file, for private declarations.
    local_names: std.AutoHashMapUnmanaged(LocalName, Use) = .empty,
    /// Units whose use has grown.
    pending: std.ArrayList(u32) = .empty,
    files: []Reached,
    /// Files of the module under test.
    is_main: []const bool = &.{},

    const LocalName = struct { file: u32, name: u32 };

    pub const Reached = struct {
        /// Any declaration of it, or the file as a container.
        by_import: bool = false,
        /// Embedded, or read by `@src()`: every byte counts.
        whole: bool = false,
        /// The file has a computed `@field` or `@hasDecl`.
        by_computed_name: bool = false,
    };

    pub fn init(gpa: Allocator, index: *const Index) Allocator.Error!Closure {
        const units = try gpa.alloc(Use, index.units.items.len);
        errdefer gpa.free(units);
        const followed = try gpa.alloc(Use, index.units.items.len);
        errdefer gpa.free(followed);
        const containers = try gpa.alloc(Use, index.containers.items.len);
        errdefer gpa.free(containers);
        const names = try gpa.alloc(Use, index.names.count());
        errdefer gpa.free(names);
        return .{
            .index = index,
            .units = units,
            .followed = followed,
            .containers = containers,
            .names = names,
            .files = try gpa.alloc(Reached, index.files.len),
        };
    }

    pub fn deinit(c: *Closure) void {
        const gpa = c.index.gpa;
        gpa.free(c.files);
        c.pending.deinit(gpa);
        c.local_names.deinit(gpa);
        gpa.free(c.names);
        gpa.free(c.containers);
        gpa.free(c.followed);
        gpa.free(c.units);
        c.* = undefined;
    }

    /// Collects what the tests of `entry` can reach, in three steps: `start`, any
    /// number of `expose`, and `finish`. Every file that it imports,
    /// directly or not, must be `ok`. `is_main` is true for the files that
    /// belong to the module of `entry`.
    pub fn start(c: *Closure, entry: u32, is_main: []const bool) Allocator.Error!void {
        const index = c.index;
        @memset(c.units, .none);
        @memset(c.followed, .none);
        @memset(c.containers, .none);
        @memset(c.names, .none);
        @memset(c.files, .{});
        c.local_names.clearRetainingCapacity();
        c.pending.clearRetainingCapacity();
        c.is_main = is_main;
        try c.reachFile(entry, .reached);
        for (root_names) |text| {
            const name = index.names.getIndex(text) orelse continue;
            var id = index.names.values()[name];
            while (id != none) : (id = index.units.items[id].next_same_name) {
                const unit = &index.units.items[id];
                if (unit.file == entry and index.units.items[unit.parent].kind == .file) try c.reach(id, .escaped);
            }
        }
    }

    /// Reaches all that another module can use of `file`.
    pub fn expose(c: *Closure, file: u32) Allocator.Error!void {
        try c.reachFile(file, .escaped);
    }

    pub fn finish(c: *Closure) Allocator.Error!void {
        while (c.pending.pop()) |id| try c.follow(id);
        c.assertInvariants();
    }

    /// When nothing is pending: all consequences are drawn, and no declaration
    /// is reached without what is around it.
    pub fn assertInvariants(c: *const Closure) void {
        assert(c.pending.items.len == 0);
        for (c.index.units.items, c.units, c.followed) |*unit, use, followed| {
            assert(use == followed);
            assert(use == .none or unit.parent == none or c.units[unit.parent] != .none);
        }
    }

    fn reach(c: *Closure, id: u32, use: Use) Allocator.Error!void {
        if (c.units[id].covers(use)) return;
        try c.pending.append(c.index.gpa, id);
        c.units[id] = use;
    }

    fn reachFile(c: *Closure, file: u32, use: Use) Allocator.Error!void {
        const info = &c.index.files[file];
        // Missing files and `.zon` files have no declarations.
        if (info.status != .ok) return;
        c.files[file].by_import = true;
        try c.reach(info.first_unit, .reached);
        try c.useContainer(info.container, use);
    }

    /// Public declarations of an escaped container escape, too.
    fn useContainer(c: *Closure, id: u32, use: Use) Allocator.Error!void {
        if (c.containers[id].covers(use)) return;
        c.containers[id] = use;
        if (use == .reached) return;
        var child = c.index.containers.items[id].first_child;
        while (child != none) : (child = c.index.units.items[child].next_sibling) {
            if (c.index.units.items[child].is_public) try c.reach(child, if (use == .escaped) .escaped else .reached);
        }
    }

    fn follow(c: *Closure, id: u32) Allocator.Error!void {
        const index = c.index;
        const unit = &index.units.items[id];
        const use = c.units[id];
        const before = c.followed[id];
        if (before == use) return;
        c.followed[id] = use;
        const is_new = before == .none;
        var container = unit.first_container;
        while (container != none) : (container = index.containers.items[container].next_in_owner) {
            const info = &index.containers.items[container];
            if (is_new) try c.openContainer(container, unit.file);
            try c.useContainer(container, if (info.is_alias) use else info.use);
        }
        for (index.refs.items[unit.first_ref..][0..unit.ref_count]) |ref| {
            if (ref.is_alias) {
                try c.followRef(unit.file, ref, use);
            } else if (is_new) {
                try c.followRef(unit.file, ref, ref.use);
            }
        }
        if (!is_new) return;
        if (unit.has_source_location) c.files[unit.file].whole = true;
        if (unit.has_computed_name and !c.files[unit.file].by_computed_name) {
            c.files[unit.file].by_computed_name = true;
            const file = &index.files[unit.file];
            for (file.first_unit + 1..file.first_unit + file.unit_count) |i| {
                const other = &index.units.items[i];
                if (other.kind != .@"test" and c.units[other.parent] != .none) try c.reach(@intCast(i), .escaped);
            }
        }
    }

    /// Finds the declarations that earlier code asked for, and those that need
    /// nobody to ask.
    fn openContainer(c: *Closure, id: u32, file: u32) Allocator.Error!void {
        const index = c.index;
        var child = index.containers.items[id].first_child;
        while (child != none) : (child = index.units.items[child].next_sibling) {
            const unit = &index.units.items[child];
            const use: Use = switch (unit.kind) {
                .always => .reached,
                .@"test" => if (c.is_main[file]) .reached else .none,
                else => .none,
            };
            try c.reach(child, use);
            if (unit.name != none) {
                if (unit.is_public) {
                    try c.reach(child, c.names[unit.name]);
                } else if (c.local_names.get(.{ .file = file, .name = unit.name })) |asked| {
                    try c.reach(child, asked);
                }
            }
            if (c.files[file].by_computed_name and unit.kind != .@"test") try c.reach(child, .escaped);
        }
    }

    fn followRef(c: *Closure, file: u32, ref: Ref, use: Use) Allocator.Error!void {
        switch (ref.kind) {
            .unit => try c.reach(ref.target, use),
            .container => try c.useContainer(ref.target, use),
            .import_path, .import_named => try c.reachFile(ref.target, use),
            .embed => c.files[ref.target].whole = true,
            .member => try c.followName(file, ref.target, use),
        }
    }

    fn followName(c: *Closure, file: u32, name: u32, use: Use) Allocator.Error!void {
        const index = c.index;
        const first = index.names.values()[name];
        if (first == none) return;
        const local = try c.local_names.getOrPutValue(index.gpa, .{ .file = file, .name = name }, .none);
        const is_known = c.names[name].covers(use);
        if (is_known and local.value_ptr.covers(use)) return;
        if (!is_known) c.names[name] = use;
        if (!local.value_ptr.covers(use)) local.value_ptr.* = use;
        var id = first;
        while (id != none) : (id = index.units.items[id].next_same_name) {
            const unit = &index.units.items[id];
            if (!unit.is_public and unit.file != file) continue;
            if (c.units[unit.parent] != .none) try c.reach(id, use);
        }
    }

    /// Whether the declaration that starts at `offset` was left out, while what
    /// is around it was reached. Null if none starts there.
    pub fn isLeftOut(c: *const Closure, file: u32, offset: u32) ?bool {
        for (c.index.unitsOf(file), c.index.files[file].first_unit..) |*unit, i| {
            if (unit.start != offset or unit.kind == .file) continue;
            return c.units[i] == .none and c.units[unit.parent] != .none;
        }
        return null;
    }

    /// Adds the reached text of a file: for every unit its place and what it
    /// says, from which the file without the rest could be written again.
    /// Returns the number of reached declarations.
    pub fn hashFile(c: *const Closure, file: u32, hasher: *Sha256) u32 {
        var count: u32 = 0;
        const first = c.index.files[file].first_unit;
        for (c.index.unitsOf(file), first..) |*unit, i| {
            if (c.units[i] == .none) continue;
            var place: [8]u8 = undefined;
            std.mem.writeInt(u32, place[0..4], unit.depth, .little);
            std.mem.writeInt(u32, place[4..], unit.offset, .little);
            hasher.update(&place);
            hasher.update(&unit.digest);
            count += 1;
        }
        // No unit is this deep, so the end is not a unit either.
        hasher.update(&@as([8]u8, @splat(0xff)));
        return count -| 1;
    }
};
