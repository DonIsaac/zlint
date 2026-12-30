//! ## What This Rule Does
//!
//! Enforces conventions for destructors: they should never fail, and they
//! should invalidate the value they destroy.
//!
//! Destructors usually run inside `defer`, where errors cannot be propagated
//! with `try`. Callers have no good way to recover from a failed cleanup.
//!
//! Setting `self.* = undefined` at the end of a destructor helps catch
//! use-after-free and double-free bugs. In safe builds, Zig overwrites
//! undefined memory with `0xaa`, so using a destroyed value is much more likely
//! to crash than to silently read stale data. Passing `self` to an allocator's
//! `destroy` method also counts as invalidation.
//!
//! By default, functions named `deinit` are considered destructors. Use `names`
//! to choose different ones. The first parameter is treated as `self`,
//! regardless of its name.
//!
//! ### Requiring Invalidation
//! Destructors that take `self` by value or by const pointer cannot invalidate
//! it. These are ignored by default. Enable `require_invalidation` to report
//! them.
//!
//! ```json
//! {
//!   "rules": {
//!     "deinit-convention": ["error", { "require_invalidation": true }]
//!   }
//! }
//! ```
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! const Foo = struct {
//!   data: []u8,
//!   // `self` is not invalidated
//!   pub fn deinit(self: *Foo, allocator: std.mem.Allocator) void {
//!     allocator.free(self.data);
//!   }
//! };
//!
//! const Bar = struct {
//!   file: File,
//!   // destructors should not return errors
//!   pub fn deinit(self: *Bar) !void {
//!     try self.file.flush();
//!     self.* = undefined;
//!   }
//! };
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! const Foo = struct {
//!   data: []u8,
//!   pub fn deinit(self: *Foo, allocator: std.mem.Allocator) void {
//!     allocator.free(self.data);
//!     self.* = undefined;
//!   }
//! };
//!
//! const Bar = struct {
//!   allocator: std.mem.Allocator,
//!   pub fn deinit(self: *Bar) void {
//!     self.allocator.destroy(self);
//!   }
//! };
//! ```

const std = @import("std");
const util = @import("util");
const _span = @import("../../span.zig");
const ast_utils = @import("../ast_utils.zig");
const _rule = @import("../rule.zig");

const Span = _span.Span;
const LabeledSpan = _span.LabeledSpan;
const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;
const Fix = @import("../fix.zig").Fix;

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const Symbol = Semantic.Symbol;

const Error = @import("../../Error.zig");

/// Functions with these names are considered destructors.
names: []const []const u8 = &[_][]const u8{"deinit"},
/// Report destructors that cannot invalidate `self` because they take it by
/// value or by const pointer.
require_invalidation: bool = false,

const MAX_ALIAS_DEPTH = 8;

const DeinitConvention = @This();
pub const meta: Rule.Meta = .{
    .name = "deinit-convention",
    .category = .suspicious,
    .fix = .dangerous_fix,
};

fn fallibleDestructorDiagnostic(
    ctx: *LinterContext,
    fn_span: LabeledSpan,
    ret_span: LabeledSpan,
) Error {
    return ctx.diagnostic(
        "Destructors should never fail",
        .{ fn_span, ret_span },
    );
}

/// Reports for `fn deinit(self: ...)` where type is not a `*Self`
fn immutableSelfDiagnostic(ctx: *LinterContext, param_token: TokenIndex, param_type: Node.Index) Error {
    const name = ctx.semantic.tokenSlice(param_token);
    var e = ctx.diagnosticf(
        "`{s}` should be a mutable pointer",
        .{name},
        .{ctx.labelN(
            param_type,
            "destructors cannot invalidate `{s}` through this type",
            .{name},
        )},
    );
    e.help = .static("Take a mutable pointer so the destructor can set it to `undefined`.");
    return e;
}

/// Reports for missing `self.* = undefined`
fn missingInvalidationDiagnostic(ctx: *LinterContext, fn_name: TokenIndex, param_token: TokenIndex) Error {
    const name = ctx.semantic.tokenSlice(param_token);
    var e = ctx.diagnosticf(
        "Destructor does not invalidate `{s}`",
        .{name},
        .{ctx.labelT(
            fn_name,
            "`{s}` is still readable after this returns",
            .{name},
        )},
    );
    e.help = .static("Set it to `undefined` at the end of the destructor to help catch use-after-free bugs.");
    return e;
}

pub fn runOnSymbol(self: *const DeinitConvention, symbol: Symbol.Id, ctx: *LinterContext) void {
    const symbols = ctx.symbols().symbols.slice();
    const flags: Symbol.Flags = symbols.items(.flags)[symbol.int()];
    if (!flags.s_fn or flags.s_extern) return;

    const decl: Node.Index = symbols.items(.decl)[symbol.int()];
    var buf: [1]Node.Index = undefined;
    const f = ctx.ast().fullFnProto(&buf, decl).?;
    const name_tok = f.name_token orelse return;

    const name = symbols.items(.name)[symbol.int()];
    std.debug.assert(name.len > 0); // a name token exists, so this fn always has a name
    if (!self.isDestructor(name)) return;

    // Check for destructors returning error union types
    if (f.ast.return_type.unwrap()) |return_type| {
        const err_union = ast_utils.getErrorUnion(ctx.ast(), return_type);
        if (err_union != .root) {
            const fn_span = ctx.labelT(name_tok, "'{s}' is declared here", .{name});
            const ret_span = ctx.labelN(err_union, "It returns an error union here", .{});
            ctx.report(fallibleDestructorDiagnostic(ctx, fn_span, ret_span));
        }
    }

    // only .fn_decl nodes have a body.
    // TODO: warn on parameter-less destructors?
    if (f.ast.params.len == 0 or ctx.ast().nodeTag(decl) != .fn_decl) {
        @branchHint(.unlikely);
        return;
    }
    var params = f.iterate(ctx.ast());
    const self_param = params.next().?;
    const body = ctx.ast().nodeData(decl).node_and_node[1];
    self.checkSelfParam(ctx, name_tok, self_param, body);
}

fn isDestructor(self: *const DeinitConvention, name: []const u8) bool {
    for (self.names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn checkSelfParam(
    self: *const DeinitConvention,
    ctx: *LinterContext,
    fn_name: TokenIndex,
    self_param: Ast.full.FnProto.Param,
    body: Node.Index,
) void {
    const ast = ctx.ast();
    const param_token = self_param.name_token orelse {
        @branchHint(.unlikely);
        return;
    };
    const param_type = self_param.type_expr orelse return; // anytype

    const ptr_type = resolvePtrType(ctx, param_type);
    if (ptr_type) |ptr| {
        if (isOpaque(ctx, ast_utils.getInnerNode(ctx, ptr.ast.child_type))) return;
    }

    // `self.*` is only allowed on `*T` and `[*c]T`
    const can_deref = if (ptr_type) |ptr| ptr.size == .one or ptr.size == .c else false;
    const const_token = if (can_deref) ptr_type.?.const_token else null;

    if (!can_deref or const_token != null) {
        if (!self.require_invalidation) return;
        const diagnostic = immutableSelfDiagnostic(ctx, param_token, param_type);
        const tok = const_token orelse return ctx.report(diagnostic);

        // aliases may be used elsewhere, so do not edit their declarations
        const is_alias = tok < ast.firstToken(param_type) or tok > ast.lastToken(param_type);
        if (is_alias) {
            ctx.report(diagnostic);
        } else {
            ctx.reportWithFix(tok, diagnostic, &removeConst);
        }
        return;
    }

    const self_symbol = ctx.links().symbols.get(param_token) orelse {
        @branchHint(.cold);
        if (util.IS_DEBUG) {
            const param_name = ctx.semantic.tokenSlice(param_token);
            std.debug.panic("identifier token for fn param '{s}' was not bound during analysis.", .{param_name});
        }
        return;
    };

    var used_in_defer = false;
    var references = ctx.symbols().iterReferences(self_symbol);
    while (references.next()) |reference| {
        if (isInvalidation(ctx, reference.node)) return;
        if (isDeferredIn(ctx, reference.node, body)) used_in_defer = true;
    }

    const diagnostic = missingInvalidationDiagnostic(ctx, fn_name, param_token);
    const is_discarded = std.mem.eql(u8, ctx.semantic.tokenSlice(param_token), "_");
    if (is_discarded or used_in_defer or endsInJump(ctx, body)) {
        ctx.report(diagnostic);
        return;
    }

    ctx.reportWithFix(
        InvalidationFixer{ .param_token = param_token, .body = body },
        diagnostic,
        &InvalidationFixer.appendInvalidation,
    );
}

/// Get the pointer type `node` refers to, looking through parentheses and
/// aliases declared in this file (e.g. `const Self = *Foo`).
fn resolvePtrType(ctx: *LinterContext, node: Node.Index) ?Ast.full.PtrType {
    const ast = ctx.ast();
    var curr = ast_utils.getInnerNode(ctx, node);
    for (0..MAX_ALIAS_DEPTH) |_| {
        if (ast.fullPtrType(curr)) |ptr| return ptr;
        const decl_init = ast_utils.resolveDeclInit(MAX_ALIAS_DEPTH, ctx, curr, 0) orelse return null;
        curr = ast_utils.getInnerNode(ctx, decl_init);
    }
    return null;
}

/// Opaque types have no size, so they cannot be set to `undefined`.
fn isOpaque(ctx: *LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    if (std.mem.eql(u8, ctx.semantic.nodeSlice(node), "anyopaque")) return true;

    var buf: [2]Node.Index = undefined;
    const container = ast_utils.resolveContainer(MAX_ALIAS_DEPTH, ctx, &buf, node, 0) orelse
        enclosingContainer(ctx, &buf, node) orelse
        return false;
    return ast.tokenTag(container.ast.main_token) == .keyword_opaque;
}

/// Resolve `@This()`, or an alias to it, to the container it is used in.
fn enclosingContainer(ctx: *LinterContext, buf: *[2]Node.Index, node: Node.Index) ?Ast.full.ContainerDecl {
    const ast = ctx.ast();
    const this = ast_utils.resolveConstAlias(ctx, node) orelse node;
    if (!std.mem.eql(u8, ctx.semantic.nodeSlice(this), "@This()")) return null;

    var parents = ctx.links().iterParentIds(this);
    while (parents.next()) |parent| {
        if (ast.fullContainerDecl(buf, parent)) |container| return container;
    }
    return null;
}

/// Check for `self.* = undefined` and `allocator.destroy(self)`, where
/// `self_node` is the reference to `self`.
fn isInvalidation(ctx: *const LinterContext, self_node: Node.Index) bool {
    const ast = ctx.ast();
    const parent = ctx.links().getParent(self_node) orelse return false;

    switch (ast.nodeTag(parent)) {
        .deref => {
            const assignment = ctx.links().getParent(parent) orelse return false;
            if (ast.nodeTag(assignment) != .assign) return false;

            const lhs, const rhs = ast.nodeData(assignment).node_and_node;
            if (lhs != parent or ast.nodeTag(rhs) != .identifier) return false;
            return std.mem.eql(u8, ctx.semantic.nodeSlice(rhs), "undefined");
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            var buf: [1]Node.Index = undefined;
            const callee = ast.fullCall(&buf, parent).?.ast.fn_expr;
            if (callee == self_node or ast.nodeTag(callee) != .field_access) return false;

            const method_name = ast.nodeData(callee).node_and_token[1];
            return std.mem.eql(u8, ctx.semantic.tokenSlice(method_name), "destroy");
        },
        else => return false,
    }
}

/// Check if `node` is within a `defer` that runs when `block` exits. Does not
/// include `defer`s in nested blocks.
fn isDeferredIn(ctx: *const LinterContext, node: Node.Index, block: Node.Index) bool {
    var child = node;
    while (ctx.links().getParent(child)) |parent| {
        if (parent == block) return ctx.ast().nodeTag(child) == .@"defer";
        child = parent;
    }
    return false;
}

/// Check if statements added to the end of `block` would be unreachable.
fn endsInJump(ctx: *LinterContext, block: Node.Index) bool {
    const ast = ctx.ast();
    var buf: [2]Node.Index = undefined;
    const statements = ast.blockStatements(&buf, block).?;
    if (statements.len == 0) return false;

    const last = statements[statements.len - 1];
    switch (ast.nodeTag(last)) {
        .@"return", .unreachable_literal => return true,
        .builtin_call_two, .builtin_call_two_comma => {
            const builtin_name = ctx.semantic.tokenSlice(ast.nodeMainToken(last));
            return std.mem.eql(u8, builtin_name, "@panic") or std.mem.eql(u8, builtin_name, "@trap");
        },
        // e.g. `std.debug.panic("...", .{})`
        .call, .call_comma, .call_one, .call_one_comma => {
            const fn_name = ast_utils.getRightmostIdentifier(ctx, last) orelse return false;
            return std.mem.eql(u8, fn_name, "panic");
        },
        else => return false,
    }
}

fn removeConst(const_token: TokenIndex, builder: Fix.Builder) !Fix {
    var span = builder.spanCovering(.token, const_token);
    // include whitespace between `const` and the next token
    span.end = builder.spanCovering(.token, const_token + 1).start;
    return builder.delete(span);
}

const InvalidationFixer = struct {
    param_token: TokenIndex,
    /// The destructor's body. Always a block.
    body: Node.Index,

    fn appendInvalidation(this: InvalidationFixer, builder: Fix.Builder) !Fix {
        const ast = builder.ctx.ast();
        const param_name = builder.snippet(.token, this.param_token);
        const rbrace = builder.spanCovering(.token, ast.lastToken(this.body)).start;

        // replace whitespace between the last statement (or newline) and `}`
        const before = std.mem.trimEnd(u8, ast.source[0..rbrace], " \t");
        const span = Span.new(@intCast(before.len), rbrace);

        if (!std.mem.endsWith(u8, before, "\n")) {
            return builder.replacef(span, " {s}.* = undefined; ", .{param_name});
        }

        const indent = span.snippet(ast.source);
        return builder.replacef(
            span,
            "{s}    {s}.* = undefined;\n{s}",
            .{ indent, param_name, indent },
        );
    }
};

// Used by the Linter to register the rule so it can be run.
pub fn rule(self: *DeinitConvention) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");
test DeinitConvention {
    const t = std.testing;

    var deinit_convention = DeinitConvention{};
    var runner = RuleTester.init(t.allocator, deinit_convention.rule());
    defer runner.deinit();

    const pass = &[_][:0]const u8{
        "fn deinit(self: *Foo) void { self.* = undefined; }",
        "fn deinit(this: *Foo) void { this.* = undefined; }",
        "fn deinit(self: *align(4) Foo) void { self.* = undefined; }",
        "fn deinit(self: *Foo) void { defer self.* = undefined; self.a.deinit(); }",
        \\const Foo = struct {
        \\  a: Bar,
        \\  pub fn deinit(self: *Foo) void {
        \\    self.a.deinit();
        \\    self.* = undefined;
        \\  }
        \\};
        ,
        // `destroy` already invalidates
        "fn deinit(self: *Foo) void { const a = self.a; a.destroy(self); }",
        "fn deinit(self: *Foo) void { self.pool.allocator.destroy(self,); }",
        "fn deinit(self: (*Foo)) void { self.* = undefined; }",
        "fn deinit(self: [*c]Foo) void { self.* = undefined; }",
        "const Self = *Foo; fn deinit(self: Self) void { self.* = undefined; }",
        "const Self = (*Foo); fn deinit(self: (Self)) void { self.* = undefined; }",
        // opaque types cannot be set to `undefined`
        "fn deinit(ptr: *anyopaque) void { _ = ptr; }",
        "fn deinit(ptr: *(anyopaque)) void { _ = ptr; }",
        "const H = opaque { fn deinit(self: *H) void { _ = self; } };",
        "const H = opaque { fn deinit(self: *@This()) void { _ = self; } };",
        "const H = opaque { const Self = @This(); fn deinit(self: *Self) void { _ = self; } };",
        "const H = opaque {}; const Ref = *H; fn deinit(h: Ref) void { _ = h; }",
        // cannot be invalidated, which is ok by default
        "fn deinit(self: Foo) void { _ = self; }",
        "fn deinit(self: *const Foo) void { _ = self; }",
        "fn deinit(self: ?*Foo) void { _ = self; }",
        "fn deinit(self: []Foo) void { _ = self; }",
        "fn deinit(self: anytype) void { _ = self; }",
        "fn deinit(self: anytype, a: u32) void { _ = self; _ = a; }",
        // no self parameter, or no body
        "fn deinit() void {}",
        "fn deinit(*Foo) void {}",
        "extern fn deinit(self: *Foo) void;",
        // not destructors
        "fn close(self: *Foo) !void { _ = self; }",
        "const deinit = 1;",
    };

    const fail = &[_][:0]const u8{
        // fallible
        "fn deinit() !void {}",
        "fn deinit(self: *Foo) !void { self.* = undefined; }",
        "fn deinit(self: *Foo) anyerror!void { self.* = undefined; }",
        "fn deinit(self: *const Foo) error{Oops}!void { _ = self; }",
        // fallible and not invalidated
        "fn deinit(self: *Foo) !void { _ = self; }",
        // not invalidated
        "fn deinit(self: *Foo) void {}",
        "fn deinit(_: *Foo) void {}",
        "fn deinit(self: *Foo) void { self.a = undefined; }",
        "fn deinit(self: *Foo) void { self.a.* = undefined; }",
        "fn deinit(self: *Foo) void { self.* = .{}; }",
        "fn deinit(self: *Foo) void { const x = self.*; _ = x; }",
        "fn deinit(self: *Foo, other: *Foo) void { other.* = undefined; _ = self; }",
        "fn deinit(self: *Foo) void { self.allocator.destroy(self.a); }",
        "fn deinit(self: *Foo) void { self.destroy(); }",
        "const Foo = struct { const Self = @This(); fn deinit(self: *Self) void { _ = self; } };",
        "const Self = *Foo; fn deinit(self: Self) void { _ = self; }",
        "fn deinit(self: [*c]Foo) void { _ = self; }",
    };

    const fix = &[_]RuleTester.FixCase{
        .{
            .src = "fn deinit(self: *Foo) void {}",
            .expected = "fn deinit(self: *Foo) void { self.* = undefined; }",
        },
        .{
            .src = "fn deinit(this: *Foo) void { this.a.deinit(); }",
            .expected = "fn deinit(this: *Foo) void { this.a.deinit(); this.* = undefined; }",
        },
        .{
            .src =
            \\const Foo = struct {
            \\    pub fn deinit(self: *Foo) void {
            \\        self.a.deinit(); // comment
            \\    }
            \\};
            ,
            .expected =
            \\const Foo = struct {
            \\    pub fn deinit(self: *Foo) void {
            \\        self.a.deinit(); // comment
            \\        self.* = undefined;
            \\    }
            \\};
            ,
        },
        // this defer runs before the end of the function body
        .{
            .src = "fn deinit(self: *Foo) void { { defer self.unlock(); } }",
            .expected = "fn deinit(self: *Foo) void { { defer self.unlock(); } self.* = undefined; }",
        },
        // appending is not possible
        .{ .src = "fn deinit(self: *Foo) void { defer self.unlock(); }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(self: *Foo) void { defer { self.unlock(); } }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(self: *Foo) void { return self.a.deinit(); }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(self: *Foo) void { _ = self; unreachable; }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(self: *Foo) void { _ = self; @panic(\"no\"); }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(self: *Foo) void { _ = self; @trap(); }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(self: *Foo) void { _ = self; std.debug.panic(\"no\", .{}); }", .expected = "", .fails_lint = true },
        .{ .src = "fn deinit(_: *Foo) void {}", .expected = "", .fails_lint = true },
    };

    try runner.withPass(pass).withFail(fail).withFix(fix).run();
}

test "require_invalidation" {
    const t = std.testing;

    var deinit_convention = DeinitConvention{ .require_invalidation = true };
    var runner = RuleTester.init(t.allocator, deinit_convention.rule());
    defer runner.deinit();
    runner.snapshot_name = "deinit-convention-require-invalidation";

    const pass = &[_][:0]const u8{
        "fn deinit(self: *Foo) void { self.* = undefined; }",
        "const Self = *Foo; fn deinit(self: Self) void { self.* = undefined; }",
        "fn deinit(self: (*Foo)) void { self.* = undefined; }",
        "const Self = (*Foo); fn deinit(self: (Self)) void { self.* = undefined; }",
        "fn deinit(self: [*c]Foo) void { self.* = undefined; }",
        "fn deinit(self: *const anyopaque) void { _ = self; }",
        "fn deinit(self: anytype) void { _ = self; }",
        "fn deinit() void {}",
        "fn close(self: Foo) void { _ = self; }",
    };

    const fail = &[_][:0]const u8{
        "fn deinit(self: Foo) void { _ = self; }",
        "fn deinit(self: *const Foo) void { _ = self; }",
        "fn deinit(self: ?*Foo) void { _ = self; }",
        "fn deinit(self: []const Foo) void { _ = self; }",
        "fn deinit(self: *Foo) void {}",
    };

    const fix = &[_]RuleTester.FixCase{
        .{
            .src = "fn deinit(self: *const Foo) void { _ = self; }",
            .expected = "fn deinit(self: *Foo) void { _ = self; }",
        },
        .{
            .src = "fn deinit(self: *align(4) const Foo) void { _ = self; }",
            .expected = "fn deinit(self: *align(4) Foo) void { _ = self; }",
        },
        .{ .src = "fn deinit(self: Foo) void { _ = self; }", .expected = "", .fails_lint = true },
        .{
            .src = "fn deinit(self: [*c]const Foo) void { _ = self; }",
            .expected = "fn deinit(self: [*c]Foo) void { _ = self; }",
        },
        .{ .src = "fn deinit(self: []const Foo) void { _ = self; }", .expected = "", .fails_lint = true },
        .{ .src = "const Self = *const Foo; fn deinit(self: Self) void { _ = self; }", .expected = "", .fails_lint = true },
    };

    try runner.withPass(pass).withFail(fail).withFix(fix).run();
}

test "custom destructor names" {
    const t = std.testing;

    var deinit_convention = DeinitConvention{ .names = &.{"close"} };
    var runner = RuleTester.init(t.allocator, deinit_convention.rule());
    defer runner.deinit();
    runner.snapshot_name = "deinit-convention-names";

    const pass = &[_][:0]const u8{
        "fn deinit(self: *Foo) !void { _ = self; }",
        "fn close(self: *Foo) void { self.* = undefined; }",
    };
    const fail = &[_][:0]const u8{
        "fn close(self: *Foo) void { _ = self; }",
    };

    try runner.withPass(pass).withFail(fail).run();
}
