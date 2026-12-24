const Scope = @This();

/// Unique identifier for this scope.
id: Id,
/// Scope hints.
flags: Flags,
parent: Id.Optional,
node: NodeIndex,

/// Uniquely identifies a scope within a source file.
pub const Id = NominalId(u32);

/// Scope flags provide hints about what kind of node is creating the
/// scope.
///
/// TODO: Should this be an enum?
pub const Flags = packed struct(u16) {
    /// Top-level "module" scope
    s_top: bool = false,
    /// Created by a function declaration.
    s_function: bool = false,
    /// Created by a struct declaration.
    s_struct: bool = false,
    /// Created by an enum declaration.
    s_enum: bool = false,
    /// Created by an enum declaration.
    s_union: bool = false,
    /// Created by an error declaration.
    s_error: bool = false,
    /// Created by a block statement, loop, if statement, etc.
    s_block: bool = false,
    s_comptime: bool = false,
    s_catch: bool = false,
    /// Created by a `test` block.
    s_test: bool = false,
    // Padding
    _: u6 = 0,

    pub const s_container = Flags{
        .s_struct = true,
        .s_enum = true,
        .s_union = true,
        .s_error = true,
    };

    const BitflagsMixin = util.Bitflags(Flags);
    pub const Flag = BitflagsMixin.Flag;
    pub const Repr = BitflagsMixin.Repr;
    pub const empty = BitflagsMixin.empty;
    pub const all = BitflagsMixin.all;
    pub const isEmpty = BitflagsMixin.isEmpty;
    pub const intersects = BitflagsMixin.intersects;
    pub const contains = BitflagsMixin.contains;
    pub const merge = BitflagsMixin.merge;
    pub const set = BitflagsMixin.set;
    pub const not = BitflagsMixin.not;
    pub const eql = BitflagsMixin.eql;
    pub const repr = BitflagsMixin.repr;
    pub const format = BitflagsMixin.format;
    pub const jsonStringify = BitflagsMixin.jsonStringify;

    /// Returns `true` if this scope can have fields (e.g. a struct).
    pub inline fn isContainer(self: Flags) bool {
        return self.s_struct or self.s_enum or self.s_union or self.s_error;
    }
};

const List = std.MultiArrayList(Scope);

/// Stores variable scopes created by a zig program.
pub const Tree = struct {
    /// Indexed by scope id.
    scopes: Scope.List.Slice,
    /// Mappings from scopes to their descendants.
    children: []ScopeIdList,

    bindings: []SymbolIdList,

    pub const empty: Tree = .{ .scopes = .empty, .children = &.{}, .bindings = &.{} };

    const ScopeIdList = std.ArrayList(Scope.Id);
    const SymbolIdList = std.ArrayList(Symbol.Id);

    /// Returns the number of declared scopes in a program.
    ///
    /// Shorthand for `scope_tree.scopes.len`.
    pub inline fn len(self: *const Scope.Tree) u32 {
        @setRuntimeSafety(!util.IS_DEBUG);
        assert(self.scopes.len < @backingInt(Id.max));

        return @intCast(self.scopes.len);
    }

    /// Get all properties of a scope by ID.
    ///
    /// Avoid this when possible. Prefer using property slices for better cache
    /// locality.
    pub fn getScope(self: *const Scope.Tree, id: Scope.Id) Scope {
        return self.scopes.get(id.into(usize));
    }

    /// Create a new scope and insert it into the scope tree.
    ///
    /// ## Errors
    /// If allocation fails. Usually due to OOM.
    pub fn addScope(
        self: *Scope.Tree,
        alloc: Allocator,
        parent: ?Scope.Id,
        node: NodeIndex,
        flags: Scope.Flags,
    ) !Scope.Id {
        assert(self.scopes.len < Scope.Id.max.int());
        const id: Scope.Id = Id.from(self.scopes.len);

        // initialize the new scope
        try self.scopes.append(alloc, Scope{
            .id = id,
            .node = node,
            .parent = Id.Optional.from(parent),
            .flags = flags,
        });

        // set up it's child list
        try self.children.append(alloc, .empty);
        try self.bindings.append(alloc, .empty);

        // Add it to its parent's list of child scopes
        if (parent != null) {
            const p = parent.?.int();
            assert(p < self.children.items.len);
            var parentChildren: *ScopeIdList = &self.children.items[p];
            try parentChildren.append(alloc, id);
        }

        // sanity check
        assert(self.scopes.len == self.children.items.len);

        return id;
    }

    pub fn getBindings(self: *const Scope.Tree, scope_id: Scope.Id) []const Symbol.Id {
        return self.bindings[scope_id.int()].items;
    }

    /// Iterate over parent scopes, starting at `scope_id`. `scope_id` is the first
    /// item yielded.
    pub fn iterParents(self: *const Scope.Tree, scope_id: Scope.Id) ParentIterator {
        return .{
            .curr = scope_id.into(Id.Optional),
            .parents = self.scopes.items(.parent),
        };
    }

    /// Returns `true` if `parent_id` contains `child_id` as a descendant.
    pub fn isParentOf(self: *const Scope.Tree, parent_id: Scope.Id, child_id: Scope.Id) bool {
        var it = self.iterParents(child_id);
        while (it.next()) |scope| {
            if (scope == parent_id) return true;
        }
        return false;
    }

    pub const BindingQuery = struct {
        /// Symbols that have these flags will be skipped.
        exclude: Symbol.Flags,

        pub const all: BindingQuery = .{ .exclude = .{} };
        /// Declarations only. Filters out container fields.
        pub const decls: BindingQuery = .{ .exclude = .{ .s_member = true } };
    };

    /// Find an in-scope symbol bound to an identifier name.
    ///
    /// To only find symbols declared within a scope, use `getBinding`.
    pub fn resolveBinding(
        scopes: *const Scope.Tree,
        symbols: *const Symbol.List.Slice,
        scope_id: Scope.Id,
        name: []const u8,
        query: BindingQuery, // todo: make comptime?
    ) ?Symbol.Id {
        const flags: []const Symbol.Flags = symbols.items(.flags);
        var it = scopes.iterParents(scope_id);
        while (it.next()) |scope| {
            if (scopes.getBinding(symbols, scope, name)) |binding| {
                if (query.exclude.isEmpty()) return binding;
                const flag = flags[binding.into(usize)];
                if (!flag.contains(query.exclude)) return binding;
            }
        }
        return null;
    }

    /// Find the symbol bound to an identifier name that was declared in some scope.
    ///
    /// To find a binding that is referrable within a scope, but that may not have
    /// been declared in it, use `resolveBinding`.
    fn getBinding(self: *const Scope.Tree, symbols: *const Symbol.List.Slice, scope_id: Scope.Id, name: []const u8) ?Symbol.Id {
        // TODO: reconcile withe Semantic.getBinding()
        const bindings = self.getBindings(scope_id);
        const names = symbols.items(.name);
        for (bindings) |symbol_id| {
            if (std.mem.eql(u8, names[symbol_id.into(usize)], name)) {
                return symbol_id;
            }
        }
        return null;
    }

    pub fn deinit(self: *Scope.Tree, alloc: Allocator) void {
        self.scopes.deinit(alloc);
        for (self.children) |*c| c.deinit(alloc);
        alloc.free(self.children);
        for (self.bindings) |*b| b.deinit(alloc);
        alloc.free(self.bindings);

        self.* = undefined;
    }

    pub const Draft = struct {
        /// Indexed by scope id.
        scopes: Scope.List,
        /// Mappings from scopes to their descendants.
        children: std.ArrayList(ScopeIdList),
        bindings: std.ArrayList(SymbolIdList),

        pub const init: Draft = .{
            .scopes = .empty,
            .children = .empty,
            .bindings = .empty,
        };

        /// Create a new scope and insert it into the scope tree.
        ///
        /// ## Errors
        /// If allocation fails. Usually due to OOM.
        pub fn addScope(
            self: *Draft,
            alloc: Allocator,
            parent: ?Scope.Id,
            node: NodeIndex,
            flags: Scope.Flags,
        ) Allocator.Error!Scope.Id {
            assert(self.scopes.len < Scope.Id.max.int());
            const id: Scope.Id = Id.from(self.scopes.len);

            // initialize the new scope
            try self.scopes.append(alloc, Scope{
                .id = id,
                .node = node,
                .parent = Id.Optional.from(parent),
                .flags = flags,
            });

            // set up it's child list
            try self.children.append(alloc, .empty);
            try self.bindings.append(alloc, .empty);

            // Add it to its parent's list of child scopes
            if (parent) |parent_| {
                const p = parent_.int();
                assert(p < self.children.items.len);
                var parentChildren: *ScopeIdList = &self.children.items[p];
                try parentChildren.append(alloc, id);
            }

            // sanity check
            assert(self.scopes.len == self.children.items.len);

            return id;
        }

        pub fn getBindings(self: *const Draft, scope_id: Scope.Id) []const Symbol.Id {
            return self.bindings.items[scope_id.int()].items;
        }

        pub fn addBinding(
            self: *Draft,
            alloc: Allocator,
            scope_id: Scope.Id,
            symbol_id: Symbol.Id,
        ) Allocator.Error!void {
            return self.bindings.items[scope_id.int()].append(alloc, symbol_id);
        }

        pub fn resolveBinding(
            scopes: *const Draft,
            symbols: *const Symbol.Table.Draft,
            scope_id: Scope.Id,
            name: []const u8,
            query: BindingQuery, // todo: make comptime?
        ) ?Symbol.Id {
            const tree: Scope.Tree = .{
                .scopes = scopes.scopes.slice(),
                .bindings = scopes.bindings.items[0..scopes.bindings.items.len],
                .children = scopes.children.items[0..scopes.children.items.len],
            };

            return tree.resolveBinding(&symbols.symbols.slice(), scope_id, name, query);
        }

        /// Finish this draft and convert it into a ScopeTree. Memory in the
        /// `Draft` is moved. The draft should not be used after being finalized.
        pub fn finalize(self: *Draft, gpa: Allocator) Allocator.Error!Scope.Tree {
            const bindings = try self.bindings.toOwnedSlice(gpa);
            errdefer self.bindings = .fromOwnedSlice(bindings);
            const children = try self.children.toOwnedSlice(gpa);
            return .{
                .scopes = self.scopes.toOwnedSlice(),
                .bindings = bindings,
                .children = children,
            };
        }

        pub fn deinit(self: *Draft, alloc: Allocator) void {
            self.scopes.deinit(alloc);
            for (self.children.items) |*c| c.deinit(alloc);
            self.children.deinit(alloc);
            for (self.bindings.items) |*b| b.deinit(alloc);
            self.bindings.deinit(alloc);

            self.* = undefined;
        }
    };
};

const ParentIterator = struct {
    curr: Scope.Id.Optional,
    // tree: *const Scope.Tree,
    parents: []const Id.Optional,

    pub fn next(self: *ParentIterator) ?Scope.Id {
        // const parents = self.tree.scopes.items(.parent);
        const curr = self.curr.unwrap();
        if (curr) |c| {
            self.curr = self.parents[c.int()];
        }
        return curr;
    }
};

const std = @import("std");
const util = @import("util");
const _ast = @import("ast.zig");

const Allocator = std.mem.Allocator;
const NodeIndex = _ast.NodeIndex;
const Symbol = @import("Symbol.zig");
const NominalId = util.NominalId;

const assert = std.debug.assert;

const t = std.testing;

test Flags {
    const block = Flags{ .s_block = true };
    const top = Flags{ .s_top = true };
    const empty = Flags{};
    try t.expectEqual(Flags{ .s_block = true, .s_top = true }, block.merge(top));

    try t.expectEqual(block, block.merge(empty));
    try t.expectEqual(block, block.merge(block));
    try t.expectEqual(block, block.merge(.{ .s_block = false }));
}

test "Scope.Tree.Draft.addScope" {
    const alloc = t.allocator;
    const expectEqual = t.expectEqual;

    var tree: Scope.Tree.Draft = .init;
    defer tree.deinit(alloc);

    const root_id = try tree.addScope(alloc, null, @fromBackingInt(0), .{ .s_top = true });
    const root = tree.scopes.get(root_id.into(usize));
    try expectEqual(1, tree.scopes.len);
    try expectEqual(0, root_id.int());
    try expectEqual(0, root.id.int());
    try expectEqual(Scope.Flags{ .s_top = true }, root.flags);
    try expectEqual(root, tree.scopes.get(0));

    const child_id = try tree.addScope(alloc, root.id, @fromBackingInt(0), .{});
    const child = tree.scopes.get(child_id.into(usize));
    try expectEqual(1, child.id.int());
    try expectEqual(Scope.Flags{}, child.flags);
    try expectEqual(root.id, child.parent.unwrap().?);
    try expectEqual(child, tree.scopes.get(1));

    try expectEqual(2, tree.scopes.len);
    try expectEqual(2, tree.children.items.len);
    try expectEqual(1, tree.children.items[0].items.len);
    try expectEqual(1, tree.children.items[0].items[0].int());
}

test "Flags.merge" {
    const expected = Flags{ .s_block = true, .s_enum = true };
    const a = Flags{ .s_block = true };

    var result = a.merge(.{ .s_enum = true });
    try t.expect(expected.eql(result));

    result = a.merge(.{ .s_enum = true, .s_comptime = true });
    try t.expect(!expected.eql(result));
}
