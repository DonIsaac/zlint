//! semantic analysis of a Zig AST.
//!
//! We are intentionally not using Zig's AIR. That format strips away dead
//! code, which may be in the process of being authored. Instead, we perform
//! our own minimalist semantic analysis of an entire zig program.
//!
//! Additionally, we're avoiding an SoA (struct of arrays) format for now. Zig
//! (and many other parsers/analysis tools) use this to great perf advantage.
//! However, it sucks to work with when writing rules. We opt for simplicity to
//! reduce cognitive load and make contributing rules easier.
//!
//! Throughout this file you'll see mentions of a "program". This does not mean
//! an entire linked binary or library; rather it refers to a single parsed
//! file.

const Semantic = @This();

parse: Parse, // NOTE: allocated in _arena
symbols: Symbol.Table,
scopes: Scope.Tree,
modules: ModuleRecord,
node_links: NodeLinks,
cfg: Cfg,
_gpa: Allocator,
/// Used to allocate AST nodes
_arena: ArenaAllocator,
_source: Arc([:0]u8),

pub inline fn source(self: *const Semantic) [:0]const u8 {
    return self.parse.ast.source;
}

pub inline fn nodes(self: *const Semantic) *const Ast.NodeList.Slice {
    return &self.parse.ast.nodes;
}

pub inline fn tokens(self: *const Semantic) *const TokenList.Slice {
    return &self.parse.tokens;
}

pub fn comments(self: *const Semantic) *const CommentList.Slice {
    return &self.parse.comments;
}

pub fn tokenSlice(self: *const Semantic, token: TokenIndex) []const u8 {
    const loc: Token.Loc = self.parse.tokens.items(.loc)[token];
    return self.source()[loc.start..loc.end];
}

pub fn tokenSpan(self: *const Semantic, token: TokenIndex) Span {
    return Span.from(self.parse.tokens.items(.loc)[token]);
}

pub fn nodeSpan(self: *const Semantic, node: Ast.Node.Index) Span {
    const locs: []const Semantic.Token.Loc = self.parse.tokens.items(.loc);
    const start = locs[self.parse.ast.firstToken(node)].start;
    const end = locs[self.parse.ast.lastToken(node)].end;
    assert(start <= end);
    return Span.new(@intCast(start), @intCast(end));
}

pub fn nodeSlice(self: *const Semantic, node: Ast.Node.Index) []const u8 {
    return self.nodeSpan(node).snippet(self.source());
}

/// Find the symbol bound to an identifier name that was declared in some scope.
///
/// To find a binding that is referrable within a scope, but that may not have
/// been declared in it, use `resolveBinding`.
pub fn getBinding(self: *const Semantic, scope_id: Scope.Id, name: []const u8) ?Symbol.Id {
    const bindings = self.scopes.getBindings(scope_id);
    const names = self.symbols.symbols.items(.name);
    for (bindings) |symbol_id| {
        if (std.mem.eql(u8, names[symbol_id.into(usize)], name)) {
            return symbol_id;
        }
    }
    return null;
}

/// Find an in-scope symbol bound to an identifier name.
///
/// To only find symbols declared within a scope, use `getBinding`.
pub fn resolveBinding(
    self: *const Semantic,
    scope_id: Scope.Id,
    name: []const u8,
    query: Scope.Tree.BindingQuery,
) ?Symbol.Id {
    return self.scopes.resolveBinding(&self.symbols, scope_id, name, query);
}

pub fn deinit(self: *Semantic) void {
    // NOTE: ast and tokens are arena allocated, so no need to deinit it.
    // freeing the arena is sufficient.
    self._arena.deinit();
    self.cfg.deinit(self._gpa);
    self.node_links.deinit(self._gpa);
    self.symbols.deinit(self._gpa);
    self.scopes.deinit(self._gpa);
    self.modules.deinit(self._gpa);
    self._source.deinit();
    self.* = undefined;
}

const std = @import("std");
const Arc = @import("smart-pointers").Arc;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Span = @import("span.zig").Span;
const assert = std.debug.assert;

const _ast = @import("Semantic/ast.zig");
const _tokenizer = @import("Semantic/tokenizer.zig");
const TokenIndex = _ast.TokenIndex;

// re-exports
const zig = std.zig;
pub const Ast = zig.Ast;
pub const Builder = @import("Semantic/Builder.zig");
pub const Cfg = @import("Semantic/Cfg.zig");
pub const CommentList = _tokenizer.CommentList;
pub const ModuleRecord = @import("Semantic/ModuleRecord.zig");
pub const NodeLinks = @import("Semantic/NodeLinks.zig");
pub const Parse = @import("Semantic/Parse.zig");
pub const Reference = @import("Semantic/Reference.zig");
pub const Scope = @import("Semantic/Scope.zig");
pub const Symbol = @import("Semantic/Symbol.zig");
pub const Token = _tokenizer.Token;
pub const TokenList = _tokenizer.TokenList;

test {
    std.testing.refAllDecls(Builder);
    std.testing.refAllDecls(Cfg);
}

test Semantic {
    const Source = @import("source.zig").Source;
    const Error = @import("Error.zig");
    const source_text = "pub fn add(a: u32, b: u32) u32 { return a + b; }";
    const allocator = std.testing.allocator;

    // use Source.init to read from a file. the fromString API is clunky but
    // only used for testing.
    var src = try Source.fromString(
        allocator,
        try allocator.dupeSentinel(u8, source_text, 0),
        try allocator.dupe(u8, "test.zig"),
    );
    defer src.deinit();

    // parse the source and analyze it
    var errors: std.ArrayList(Error) = .empty;
    defer Error.deinitList(&errors, allocator);
    var semantic = try Semantic.Builder.build(allocator, &src, .{ .errors = &errors });
    defer semantic.deinit();

    if (errors.items.len > 0) {
        // do something with errors here
        return error.TestFailed;
    }

    // time to use it

    // ast nodes
    try std.testing.expect(semantic.nodes().len != 0);
    // symbols
    // implicit file container + `add` + `a` + `b` = 4 symbols
    try std.testing.expectEqual(4, semantic.symbols.symbols.len);
}
