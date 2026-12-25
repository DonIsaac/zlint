//! Context is only valid over the lifetime of a Source and the min lifetime of
//! all rules
semantic: *const Semantic,
gpa: Allocator,
/// For filesystem access from rules (e.g. resolving imports).
io: std.Io,
/// Errors collected by lint rules
diagnostics: Diagnostic.List,

/// Rules disabled by line directives. Owned by the caller.
suppressions: *const Suppressions = &.empty,

/// Whether this file matches `settings.test_file_patterns`.
is_test: bool = false,

/// The rule currently running. `null` until `updateForRule` is called.
/// Stored by value so callers may pass pointers to loop captures or
/// temporaries.
curr_rule: ?Rule.WithSeverity = null,

/// Are auto fixes enabled?
// fix: bool = false,
fix: Fix.Meta = Fix.Meta.disabled,

source: *Source,

pub fn init(gpa: Allocator, io: std.Io, semantic: *const Semantic, source: *Source) Context {
    return Context{
        .semantic = semantic,
        .gpa = gpa,
        .io = io,
        .diagnostics = Diagnostic.List.init(gpa),
        .source = source,
    };
}

// ========================= LIFECYCLE MANAGEMENT ==========================
// These methods are used by Linter to adjust state between rule
// invocations.

pub inline fn updateForRule(self: *Context, rule: *const Rule.WithSeverity) void {
    self.curr_rule = rule.*;
}

pub fn takeDiagnostics(self: *Context) Diagnostic.List {
    const errors = self.diagnostics;
    self.diagnostics = Diagnostic.List.init(self.gpa);
    return errors;
}

// ============================== SHORTHANDS ===============================
// Shorthand access to data within the context. Makes writing rules easier.

pub fn ast(self: *const Context) *const Ast {
    return &self.semantic.parse.ast;
}
pub fn tokens(self: *const Context) *const Semantic.TokenList.Slice {
    return &self.semantic.parse.tokens;
}

pub inline fn scopes(self: *const Context) *const Semantic.Scope.Tree {
    return &self.semantic.scopes;
}

pub inline fn symbols(self: *const Context) *const Semantic.Symbol.Table {
    return &self.semantic.symbols;
}

pub inline fn links(self: *const Context) *const Semantic.NodeLinks {
    return &self.semantic.node_links;
}

pub inline fn cfg(self: *const Context) *const Semantic.Cfg {
    util.debugAssert(self.curr_rule != null and self.curr_rule.?.rule.meta.needs_cfg, "Rules cannot use a CFG unless `needs_cfg` is enabled.", .{});
    return &self.semantic.cfg;
}

// ============================ ERROR REPORTING ============================

pub fn spanN(self: *const Context, node_id: Ast.Node.Index) LabeledSpan {
    return .unlabeled(self.semantic.nodeSpan(node_id));
}

pub fn spanT(self: *const Context, token_id: Ast.TokenIndex) LabeledSpan {
    return .unlabeled(self.semantic.tokenSpan(token_id));
}

pub inline fn labelN(
    self: *const Context,
    node_id: Ast.Node.Index,
    comptime fmt: []const u8,
    args: anytype,
) LabeledSpan {
    const s: Span = self.semantic.nodeSpan(node_id);
    const label = util.Cow(false).fmt(self.gpa, fmt, args) catch std.debug.panic("OOM", .{});
    return .labeled(s, label);
}

pub inline fn labelT(
    self: *const Context,
    token_id: Ast.TokenIndex,
    comptime fmt: []const u8,
    args: anytype,
) LabeledSpan {
    const s: Span = .from(self.semantic.parse.ast.tokenToSpan(token_id));
    const label = util.Cow(false).fmt(self.gpa, fmt, args) catch std.debug.panic("OOM", .{});
    return .labeled(s, label);
}

/// Create a new `Error` with a static message string.
pub fn diagnostic(
    self: *Context,
    /// error message
    comptime message: []const u8,
    /// location(s) of the problem
    spans: anytype,
) Error {
    var e = Error.newStatic(message);
    e.labels.ensureTotalCapacityPrecise(self.gpa, spans.len) catch @panic("OOM");

    const info = @typeInfo(@TypeOf(spans));
    if (info == .pointer and info.pointer.size == .slice) {
        e.labels.appendSliceAssumeCapacity(spans);
    } else {
        e.labels.appendSliceAssumeCapacity(&spans);
    }

    return e;
}

/// Create a new `Error` with a formatted message
pub fn diagnosticf(self: *Context, comptime template: []const u8, args: anytype, spans: anytype) Error {
    var e = Error.fmt(self.gpa, template, args) catch @panic("OOM");
    e.labels.ensureTotalCapacityPrecise(self.gpa, spans.len) catch @panic("OOM");

    const info = @typeInfo(@TypeOf(spans));
    if (info == .pointer and info.pointer.size == .slice) {
        e.labels.appendSliceAssumeCapacity(spans);
    } else {
        e.labels.appendSliceAssumeCapacity(&spans);
    }

    return e;
}

/// Report a problem found in a source file.
///
/// Use `reportWithFix` to provide an automatic fix for the reported error.  It
/// is highly recommended to provide a fix if possible; this provides the best
/// user experience.
///
/// Reports should have at least one label (they _can_ be, but this is not
/// user-friendly).
///
/// When building a diagnostic, consider separating out the logic for creating
/// the error into a separate factory. This helps keep your rule logic clear and
/// makes it extremely apparent what kind of messages your rule can produce.
///
/// ## Example
/// ```zig
/// const Error = @import("../../Error.zig");
///
/// fn myDiagnostic(ctx: *LinterContext) Error {
///     var err = Error.newStatic("This is a problem");
///     err.labels.append(ctx.gpa, ctx.spanN(wrapper.idx)) catch @panic("OOM");
///     return err;
/// }
///
/// const MyRule = struct {
///   pub fn runOnNode(_: *const MyRule, wrapper: NodeWrapper, ctx: *LinterContext) void {
///     // check for a rule violation..
///     ctx.report(myDiagnostic(ctx));
///   }
/// };
/// ```
pub fn report(self: *Context, diagnostic_: Error) void {
    if (self.dropIfSuppressed(diagnostic_)) return;
    self._report(Diagnostic{ .err = diagnostic_ });
}

pub fn reportWithFix(
    self: *Context,
    ctx: anytype,
    diagnostic_: Error,
    fixer: *const FixerFn(@TypeOf(ctx)),
) void {
    if (self.dropIfSuppressed(diagnostic_)) return;
    if (self.fix.isDisabled()) return self._report(Diagnostic{ .err = diagnostic_ });

    const rule_name = self.currRuleName();
    if (comptime util.IS_DEBUG and @import("builtin").is_test) {
        util.assert(
            self.curr_rule != null and !self.curr_rule.?.rule.meta.fix.isDisabled(),
            "Rule '{s}' just provided an auto-fix without advertising " ++
                "auto-fix capabilities in its `Meta`. Please update your " ++
                "rule's `meta.fix` field.",
            .{rule_name},
        );
    }

    const fix_builder = Fix.Builder{
        .allocator = self.gpa,
        .meta = if (self.curr_rule) |r| r.rule.meta.fix else Fix.Meta.disabled,
        .ctx = self,
    };
    const fix: Fix = @call(.never_inline, fixer, .{ ctx, fix_builder }) catch |e| {
        std.debug.panic("Fixer for rule \"{s}\" failed: {s}", .{ rule_name, @errorName(e) });
    };

    if (self.fix.canApply(fix.meta)) {
        self._report(Diagnostic{ .err = diagnostic_, .fix = fix });
    } else {
        self._report(Diagnostic{ .err = diagnostic_ });
    }
}

/// Frees `err` and returns `true` if the current rule is disabled by a line
/// directive on the line where `err`'s primary label starts.
///
/// Checked before `_report` and any fixer runs so suppressed diagnostics cost
/// no further allocations.
fn dropIfSuppressed(self: *const Context, err: Error) bool {
    // Most files have no line directives. Skip scanning labels.
    if (self.suppressions.lines.len == 0) return false;
    const curr = self.curr_rule orelse return false;
    const label = err.primaryLabel() orelse return false;
    if (!self.suppressions.isSuppressed(curr.rule.id, label.span.start)) return false;

    var e = err;
    e.deinit(self.gpa);
    return true;
}

/// 'static (in the data segment). Never free it.
inline fn currRuleName(self: *const Context) []const u8 {
    return if (self.curr_rule) |curr| curr.rule.meta.name else "";
}

fn _report(self: *Context, diagnostic_: Diagnostic) void {
    var d = diagnostic_;
    var e = &d.err;
    e.code = self.currRuleName();
    e.source_name = if (self.source.pathname) |p| self.gpa.dupe(u8, p) catch @panic("OOM") else null;
    e.source = self.source.contents.clone();
    e.severity = if (self.curr_rule) |curr| curr.severity else .err;
    // TODO: handle errors better
    self.diagnostics.append(d) catch @panic("Cannot add new error: Out of memory");
}

/// Find the comment block ending on the line before the given token.
pub fn commentsBefore(self: *const Context, token: Ast.TokenIndex) ?[]const u8 {
    const source = self.ast().source;
    var line_start = self.ast().tokenToSpan(token).start;
    while (line_start > 0) : (line_start -= 1) {
        if (source[line_start] == '\n') {
            line_start += 1;
            break;
        }
    }
    if (line_start == 0) return null;
    const comment_end = line_start;
    var comment_start = line_start;

    const source_before = util.trimWhitespaceRight(source[0..comment_end]);
    var lines = mem.splitBackwardsScalar(u8, source_before, '\n');
    while (lines.next()) |line| {
        comment_start -|= @as(u32, @intCast(line.len)) + 1; // 1 for the newline
        if (line.len == 0) continue;
        const curr_snippet = util.trimWhitespace(source[comment_start..comment_end]);
        if (comment_start == 0 or !mem.startsWith(u8, curr_snippet, "//")) break;
    }

    std.debug.assert(comment_start <= comment_end);
    return if (comment_start == comment_end) null else source[comment_start..comment_end];
}

pub fn deinit(self: *Context) void {
    self.diagnostics.deinit();
    // SAFETY: todo: allow undefined in deinit()
    self.* = undefined;
}

pub const Diagnostic = struct {
    err: Error,
    fix: ?Fix = null,

    pub fn deinit(self: *Diagnostic, allocator: Allocator) void {
        self.err.deinit(allocator);
        self.* = undefined;
    }
    // TODO: add comptime check to use `std.array_list.Managed(Error)` when not fixing
    pub const List = std.array_list.Managed(Diagnostic);
};

const Context = @This();

const std = @import("std");
const mem = std.mem;
const util = @import("util");
const _rule = @import("rule.zig");
const _source = @import("../source.zig");
const Semantic = @import("../Semantic.zig");

const Allocator = std.mem.Allocator;
const Ast = Semantic.Ast;
const Error = @import("../Error.zig");
const LabeledSpan = @import("../span.zig").LabeledSpan;
const Span = @import("../span.zig").Span;
const Rule = _rule.Rule;
const Suppressions = @import("disable_directives.zig").Suppressions;
const Source = _source.Source;

const Fix = @import("./fix.zig").Fix;
const FixerFn = @import("./fix.zig").FixerFn;

test {
    _ = @import("test/lint_context_test.zig");
}
