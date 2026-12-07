//! ## What This Rule Does
//! Requires doc comments on public functions, containers, and optionally
//! container fields.
//!
//! Public API documentation is part of a library's contract. This rule helps
//! library authors ensure exported functions and types are documented before
//! they are published.
//!
//! By default, `pub` functions and `pub` containers (`struct`, `union`,
//! `enum`, and `opaque` declarations) must have a `///` doc comment. Container
//! fields are not checked unless `members` is enabled. Enum members are never
//! checked.
//!
//! ```json
//! {
//!   "rules": {
//!     "pub-doc-comments": ["warn", { "functions": true, "containers": true, "members": true }]
//!   }
//! }
//! ```
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! pub fn foo() u32 {
//!   return 1;
//! }
//!
//! pub const Foo = struct {
//!   // Also incorrect when `members` is enabled.
//!   bar: u32,
//! };
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! /// Returns one.
//! pub fn foo() u32 {
//!   return 1;
//! }
//!
//! fn bar() u32 {
//!   return 2;
//! }
//!
//! /// An example container.
//! pub const Foo = struct {
//!   /// Only required when `members` is enabled.
//!   bar: u32,
//! };
//! ```

const std = @import("std");
const util = @import("util");
const _rule = @import("../rule.zig");

const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;
const NodeWrapper = _rule.NodeWrapper;

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

const Error = @import("../../Error.zig");
const Cow = util.Cow(false);

// Rule metadata
const PubDocComments = @This();
pub const meta: Rule.Meta = .{
    .name = "pub-doc-comments",
    .category = .pedantic,
    .default = .off,
};

/// Require doc comments on `pub` functions.
functions: bool = true,
/// Require doc comments on `pub` unions, structs, enums, and opaques.
containers: bool = true,
/// Require doc comments on fields in `pub` containers, except enum members.
members: bool = false,

fn missingDocDiagnostic(ctx: *LinterContext, kind: []const u8, name: ?[]const u8, token: TokenIndex) Error {
    var e = if (name) |n|
        ctx.diagnosticf(
            "Public {s} `{s}` is missing documentation.",
            .{ kind, n },
            .{ctx.labelT(token, "missing a `///` doc comment", .{})},
        )
    else
        ctx.diagnosticf(
            "Public {s} is missing documentation.",
            .{kind},
            .{ctx.labelT(token, "missing a `///` doc comment", .{})},
        );
    e.help = Cow.static("Add a `///` doc comment describing this public API.");
    return e;
}

fn hasDocComment(ast: *const Ast, first_token: TokenIndex) bool {
    if (first_token == 0) return false;
    return ast.tokenTag(first_token - 1) == .doc_comment;
}

fn isContainerDeclTag(tag: Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

fn isPublicContainerDecl(ctx: *const LinterContext, container: Node.Index) bool {
    const ast = ctx.ast();
    const decl_node = ctx.links().getParent(container) orelse return false;
    const var_decl = ast.fullVarDecl(decl_node) orelse return false;
    if (var_decl.visib_token == null) return false;

    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    return init_node == container;
}

fn checkFunction(wrapper: NodeWrapper, ctx: *LinterContext) void {
    const ast = ctx.ast();
    var buf: [1]Node.Index = undefined;
    const fn_proto = ast.fullFnProto(&buf, wrapper.idx) orelse return;
    if (fn_proto.visib_token == null) return;

    // Function declarations contain their prototype as a child node. Extern
    // function declarations are the only standalone prototypes that are also
    // public callable functions; other prototypes are function types.
    if (wrapper.node.tag != .fn_decl) {
        const extern_token = fn_proto.extern_export_inline_token orelse return;
        if (ast.tokenTag(extern_token) != .keyword_extern) return;
    }

    if (hasDocComment(ast, ast.firstToken(wrapper.idx))) return;

    const report_token = fn_proto.name_token orelse fn_proto.visib_token.?;
    const name = if (fn_proto.name_token) |token| ctx.semantic.tokenSlice(token) else null;
    ctx.report(missingDocDiagnostic(ctx, "function", name, report_token));
}

fn checkContainer(wrapper: NodeWrapper, ctx: *LinterContext) void {
    const ast = ctx.ast();
    const var_decl = ast.fullVarDecl(wrapper.idx) orelse return;
    if (var_decl.visib_token == null) return;

    const init_node = var_decl.ast.init_node.unwrap() orelse return;
    if (!isContainerDeclTag(ast.nodeTag(init_node))) return;
    if (hasDocComment(ast, ast.firstToken(wrapper.idx))) return;

    const name_token = ast.nodeMainToken(wrapper.idx) + 1;
    const name = ctx.semantic.tokenSlice(name_token);
    const kind = ctx.semantic.tokenSlice(ast.nodeMainToken(init_node));
    ctx.report(missingDocDiagnostic(ctx, kind, name, name_token));
}

fn checkMember(wrapper: NodeWrapper, ctx: *LinterContext) void {
    const ast = ctx.ast();
    const container = ctx.links().getParent(wrapper.idx) orelse return;
    if (!isContainerDeclTag(ast.nodeTag(container))) return;
    if (ast.tokenTag(ast.nodeMainToken(container)) == .keyword_enum) return;
    if (!isPublicContainerDecl(ctx, container)) return;
    if (hasDocComment(ast, ast.firstToken(wrapper.idx))) return;

    const field = ast.fullContainerField(wrapper.idx) orelse return;
    const name_token = ast.nodeMainToken(wrapper.idx);
    const name: ?[]const u8 = if (field.ast.tuple_like) null else ctx.semantic.tokenSlice(name_token);
    ctx.report(missingDocDiagnostic(ctx, "container field", name, name_token));
}

// Runs on each node in the AST. Useful for syntax-based rules.
pub fn runOnNode(self: *const PubDocComments, wrapper: NodeWrapper, ctx: *LinterContext) void {
    switch (wrapper.node.tag) {
        .fn_decl,
        .fn_proto_simple,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto,
        => if (self.functions) checkFunction(wrapper, ctx),
        .global_var_decl,
        .simple_var_decl,
        .aligned_var_decl,
        => if (self.containers) checkContainer(wrapper, ctx),
        .container_field_init,
        .container_field_align,
        .container_field,
        => if (self.members) checkMember(wrapper, ctx),
        else => return,
    }
}

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *PubDocComments) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test PubDocComments {
    const t = std.testing;

    var pub_doc_comments = PubDocComments{};
    var runner = RuleTester.init(t.allocator, pub_doc_comments.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        "fn foo() u32 { return 1; }",
        "/// Returns one.\npub fn foo() u32 { return 1; }",
        "/// Returns one.\n/// in detail.\npub fn foo() u32 { return 1; }",
        "/// A function.\npub extern fn foo() void;",
        "/// A container.\npub const Foo = struct { bar: u32 };",
        "/// A container.\npub const Foo = union { bar: u32 };", // fields are disabled by default
        "const Foo = struct { bar: u32 };",
        "/// A container.\npub const Foo = enum { bar };",
        "/// A container.\npub const Foo = struct {};",
        "pub const x = 1;",
        "pub const F = *const fn () void;",
    };

    const fail = &[_][:0]const u8{
        "pub fn foo() u32 { return 1; }",
        "// Returns one.\npub fn foo() u32 { return 1; }",
        "//! A module doc comment.\npub fn foo() u32 { return 1; }",
        "pub extern fn foo() void;",
        "pub inline fn foo() void {}",
        "pub const Foo = struct { bar: u32 };",
        "pub const Foo = union { bar: u32 };",
        "pub const Foo = enum { bar };",
        "pub const Foo = opaque {};",
        "pub const Foo: type = struct { bar: u32 };",
        "pub const Foo = extern struct { bar: u32 };",
        "pub const Foo = union(enum) { bar: u32 };",
        \\const Private = struct {
        \\  pub fn method() void {}
        \\};
        ,
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .run();
}

test "PubDocComments members" {
    const t = std.testing;

    var pub_doc_comments = PubDocComments{ .members = true };
    var runner = RuleTester.init(t.allocator, pub_doc_comments.rule());
    defer runner.deinit();
    runner.snapshot_name = "pub-doc-comments-members";

    const pass = &[_][:0]const u8{
        "const Foo = struct { bar: u32 };",
        "/// A container.\npub const Foo = enum { bar };",
        "/// A container.\npub const Foo = struct {\n/// A field.\nbar: u32,\n};",
        "/// A container.\npub const Foo = union {\n/// A field.\nbar: u32,\n};",
    };

    const fail = &[_][:0]const u8{
        "/// A container.\npub const Foo = struct { bar: u32 };",
        "/// A container.\npub const Foo = union { bar: u32 };",
    };

    try runner
        .withPass(pass)
        .withFail(fail)
        .run();
}
