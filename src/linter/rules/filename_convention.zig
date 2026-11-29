//! ## What This Rule Does
//! Enforces Zig's file naming convention. Files whose root container has fields
//! are source file structs, which are types and should use PascalCase. Files
//! without root container fields are namespaces and should use snake_case.
//!
//! Files matching `settings.test_file_patterns` in `zlint.json` are skipped.
//! By default, this is `*_test.zig`.
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! // src/foo.zig
//! const Foo = @This();
//!
//! bar: u32 = 1,
//! ```
//!
//! ```zig
//! // src/Bar.zig
//! pub fn bar() void {}
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! // src/Foo.zig
//! const Foo = @This();
//!
//! bar: u32 = 1,
//! ```
//!
//! ```zig
//! // src/bar.zig
//! pub fn bar() void {}
//! ```
//!
//! ```zig
//! // src/Foo_test.zig
//! const std = @import("std");
//! const Foo = @import("Foo.zig");
//!
//! test Foo {
//!     var f: Foo = .{};
//!     try std.testing.expectEqual(1, f.bar);
//! }
//! ```

const std = @import("std");
const _rule = @import("../rule.zig");

const LinterContext = @import("../lint_context.zig");
const Rule = _rule.Rule;

const Semantic = @import("../../Semantic.zig");
const Ast = Semantic.Ast;

const Error = @import("../../Error.zig");

const FilenameConvention = @This();
pub const meta: Rule.Meta = .{
    .name = "filename-convention",
    .category = .style,
    .default = .off,
};

fn filenameConventionDiagnostic(
    ctx: *LinterContext,
    filename: []const u8,
    comptime expected: []const u8,
    comptime container_kind: []const u8,
) Error {
    var diagnostic = ctx.diagnosticf(
        "File '{s}.zig' is " ++ container_kind ++ " and should use " ++ expected,
        .{filename},
        .{},
    );
    diagnostic.help = .static("Rename the file to use " ++ expected ++ ".");
    return diagnostic;
}

pub fn runOnce(_: *const FilenameConvention, ctx: *LinterContext) void {
    if (ctx.is_test) return;

    const pathname = ctx.source.pathname orelse return;
    const stem = fileStem(pathname) orelse return;
    if (hasRootFields(ctx.ast())) {
        if (!isPascalCase(stem)) {
            ctx.report(filenameConventionDiagnostic(ctx, stem, "PascalCase", "a source file struct"));
        }
    } else if (!isSnakeCase(stem)) {
        ctx.report(filenameConventionDiagnostic(ctx, stem, "snake_case", "a namespace-only file"));
    }
}

fn hasRootFields(ast: *const Ast) bool {
    for (ast.rootDecls()) |decl| {
        switch (ast.nodeTag(decl)) {
            .container_field, .container_field_align, .container_field_init => return true,
            else => {},
        }
    }
    return false;
}

fn fileStem(pathname: []const u8) ?[]const u8 {
    const separator = std.mem.lastIndexOfAny(u8, pathname, "/\\");
    const basename = if (separator) |index| pathname[index + 1 ..] else pathname;
    if (!std.mem.endsWith(u8, basename, ".zig")) return null;
    const stem = basename[0 .. basename.len - ".zig".len];
    return if (stem.len == 0) null else stem;
}

fn isSnakeCase(name: []const u8) bool {
    for (name) |c| {
        switch (c) {
            'a'...'z', '0'...'9', '_' => {},
            else => return false,
        }
    }
    return true;
}

fn isPascalCase(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isUpper(name[0])) return false;
    var has_lower = false;
    for (name) |c| {
        if (std.ascii.isLower(c)) {
            has_lower = true;
        } else if (!std.ascii.isAlphanumeric(c)) {
            return false;
        }
    }
    return name.len == 1 or has_lower;
}

pub fn rule(self: *FilenameConvention) Rule {
    return Rule.init(self);
}

const RuleTester = @import("../tester.zig");

test "FilenameConvention: snake_case files" {
    const t = std.testing;

    var filename_convention = FilenameConvention{};
    var runner = RuleTester.init(t.allocator, filename_convention.rule());
    defer runner.deinit();
    runner.snapshot_name = "filename-convention-snake-case";
    runner.setFileName("foo.zig");

    const pass = &[_][:0]const u8{
        \\pub fn bar() void {}
        ,
        \\const Foo = struct {};
        \\pub fn bar() void {}
        ,
        \\test "foo" {}
        ,
    };

    const fail = &[_][:0]const u8{
        \\bar: u32 = 1,
        ,
        \\const Foo = @This();
        \\
        \\bar: u32 = 1,
        ,
        \\bar: u32 align(4),
        ,
    };

    try runner.withPass(pass).withFail(fail).run();
}

test "FilenameConvention: PascalCase files" {
    const t = std.testing;

    var filename_convention = FilenameConvention{};
    var runner = RuleTester.init(t.allocator, filename_convention.rule());
    defer runner.deinit();
    runner.snapshot_name = "filename-convention-pascal-case";
    runner.setFileName("Bar.zig");

    const pass = &[_][:0]const u8{
        \\const Bar = @This();
        \\
        \\bar: u32 = 1,
        ,
    };

    const fail = &[_][:0]const u8{
        \\pub fn bar() void {}
        ,
        \\const std = @import("std");
        \\
        \\pub fn bar() void {
        \\    std.debug.assert(true);
        \\}
        ,
    };

    try runner.withPass(pass).withFail(fail).run();
}

test "FilenameConvention: test files are skipped" {
    const t = std.testing;

    var filename_convention = FilenameConvention{};
    var runner = RuleTester.init(t.allocator, filename_convention.rule());
    defer runner.deinit();
    runner.snapshot_name = "filename-convention-test-files";
    runner.setFileName("Bar_test.zig");

    const pass = &[_][:0]const u8{
        \\pub fn bar() void {}
        ,
    };

    try runner.withPass(pass).run();
}

test "FilenameConvention: custom test file patterns" {
    const t = std.testing;

    var filename_convention = FilenameConvention{};
    var runner = RuleTester.init(t.allocator, filename_convention.rule());
    defer runner.deinit();
    runner.snapshot_name = "filename-convention-custom-test-files";
    runner.setFileName("foo_spec.zig");
    runner.linter.settings.test_file_patterns = .new(&[_][]const u8{"*_spec.zig"});

    const pass = &[_][:0]const u8{
        \\bar: u32 = 1,
        ,
    };

    try runner.withPass(pass).run();
}

test "FilenameConvention: filename case classification" {
    const t = std.testing;

    try t.expect(isSnakeCase("foo"));
    try t.expect(isSnakeCase("foo_bar"));
    try t.expect(isSnakeCase("foo1"));
    try t.expect(!isSnakeCase("Foo"));
    try t.expect(!isSnakeCase("fooBar"));
    try t.expect(!isSnakeCase("foo-bar"));

    try t.expect(isPascalCase("Foo"));
    try t.expect(isPascalCase("FooBar"));
    try t.expect(isPascalCase("T"));
    try t.expect(!isPascalCase("FOO"));
    try t.expect(!isPascalCase("F1"));
    try t.expect(!isPascalCase("foo"));
    try t.expect(!isPascalCase("fooBar"));
    try t.expect(!isPascalCase("Foo_Bar"));
}
