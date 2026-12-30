//! Generates rule documentation markdown files from all registered rules.
//!
//! Rules are read from the rules module (src/linter/rules.zig) and saved to
//! the docs folder (`OUT_DIR`).

const std = @import("std");
const io = std.Io;
const zlint = @import("zlint");
const gen = @import("./gen_utils.zig");
const log = std.log;
const mem = std.mem;
const path = std.fs.path;

const Allocator = mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Ast = std.zig.Ast;
const Schema = zlint.json.Schema;

const panic = std.debug.panic;
const assert = std.debug.assert;

const OUT_DIR = "apps/site/docs/rules";
const OUT_KIND = MdKind.mdx;
const MdKind = enum {
    md,
    mdx,
    fn ext(self: MdKind) []const u8 {
        return switch (self) {
            .md => ".md",
            .mdx => ".mdx",
        };
    }
};

const Context = struct {
    alloc: Allocator,
    io: io,
    ctx: *Schema.Context,
    schemas: *gen.SchemaMap,
    writer: *io.Writer,
    /// AST of the rule being rendered.
    ast: *const Ast,
    depth: u32 = 0,
};

var buf: [1024]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    const alloc = gpa.allocator();
    const task_io = init.io;
    const root = io.Dir.cwd();

    var arena = ArenaAllocator.init(alloc);
    const schema_ctx, const schema_map = try gen.ruleSchemaMap(arena.allocator());
    var ctx = Context{
        .alloc = alloc,
        .io = task_io,
        .ctx = schema_ctx,
        .schemas = schema_map,
        // safety: initialized when rendering a rule's docs, not used before.
        .writer = undefined,
        // safety: same as `writer`.
        .ast = undefined,
    };

    // rules are found using relative paths from the root directory. This check
    // makes sure relative path joining works as expected.
    _ = root.statFile(task_io, "build.zig", .{}) catch |err| {
        log.err("build.zig not found. Make sure you run docgen from the repo root.", .{});
        return err;
    };

    try root.createDirPath(task_io, OUT_DIR);

    for (gen.RuleInfo.builtin_rules) |rule| {
        log.info("Rule: {s}", .{rule.meta.name});
        const source = try gen.readSourceFile(alloc, task_io, root, rule.path);
        defer alloc.free(source);

        const rule_docs = try gen.getModuleDocs(source, alloc) orelse panic(
            "Reached EOF on rule '{s}' before finding docs and/or rule impl.",
            .{rule.meta.name},
        );
        if (rule_docs.len == 0) panic("No docs found for rule '{s}'.", .{rule.meta.name});
        defer alloc.free(rule_docs);

        var ast = try Ast.parse(alloc, source, .{});
        defer ast.deinit(alloc);
        if (ast.errors.len > 0) panic("Rule '{s}' has syntax errors.", .{rule.meta.name});
        ctx.ast = &ast;
        // safety: no longer valid once ast is freed
        defer ctx.ast = undefined;

        try generateDocFile(&ctx, rule, rule_docs);
    }

    log.info("Done.", .{});
}

fn generateDocFile(ctx: *Context, rule: gen.RuleInfo, docs: []const u8) !void {
    const outfile: io.File = b: {
        const name = try mem.concat(ctx.alloc, u8, &[_][]const u8{ rule.meta.name, comptime OUT_KIND.ext() });
        defer ctx.alloc.free(name);
        const outpath = try path.join(ctx.alloc, &[_][]const u8{ OUT_DIR, name });
        defer ctx.alloc.free(outpath);
        log.info("outpath: {s}", .{outpath});
        break :b try io.Dir.cwd().createFile(ctx.io, outpath, .{});
    };
    defer outfile.close(ctx.io);
    log.info("Writing docs for rule '{s}'\n", .{rule.meta.name});
    var writer = outfile.writer(ctx.io, &buf);
    defer writer.interface.flush() catch @panic("failed to flush writer");
    ctx.writer = &writer.interface;
    // safety: no longer valid once file closes
    defer ctx.writer = undefined;
    try renderDocs(ctx, rule, docs);
}

fn renderDocs(ctx: *Context, rule: gen.RuleInfo, docs: []const u8) !void {
    try ctx.writer.writeAll(
        \\---
        \\rule: '
    );
    {
        var json = std.json.Stringify{ .writer = ctx.writer };
        try json.write(rule.meta);
    }
    try ctx.writer.writeAll("'\n---\n\n");
    try ctx.writer.print("# `{s}`\n\n", .{rule.name(.kebab)});
    try ctx.writer.print(
        \\<RuleBanner category="{s}" default="{s}" 
    , .{
        @tagName(rule.meta.category),
        @tagName(rule.meta.default),
    });
    if (rule.meta.fix.kind != .none) {
        try ctx.writer.writeAll("fix={");
        defer ctx.writer.writeByte('}') catch unreachable;
        var json = std.json.Stringify{ .writer = ctx.writer };
        try json.write(rule.meta.fix);
    }
    try ctx.writer.writeAll(" />");
    try ctx.writer.writeAll("\n\n");
    try ctx.writer.writeAll(docs);
    try ctx.writer.writeAll("\n\n");
    try renderConfigSection(ctx, rule);
}

fn renderConfigSection(ctx: *Context, rule: gen.RuleInfo) !void {
    // SAFETY: allocator only used
    var schema: ?Schema = ctx.schemas.get(rule.name(.kebab)) orelse {
        panic("Could not find schema for rule '{s}'", .{rule.meta.name});
    };
    while (true) {
        const s: Schema = schema orelse break;
        switch (s) {
            .object => break,
            .@"$ref" => |ref| {
                schema = ref.resolve(ctx.ctx).?.*;
            },
            .compound => |c| {
                schema = c.kind.one_of[1].array.prefixItems.?[1];
            },
            else => {
                schema = null;
            },
        }
    }

    try ctx.writer.writeAll("## Configuration\n\n");
    const schema_ = schema orelse {
        return ctx.writer.writeAll("This rule has no configuration.\n");
    };
    const obj = schema_.object;

    if (obj.properties.count() == 0) {
        return ctx.writer.writeAll("This rule has no configuration.\n");
    } else {
        try ctx.writer.writeAll("This rule accepts the following options:\n");
    }

    assert(ctx.depth == 0);
    var it = obj.properties.iterator();
    while (it.next()) |prop| {
        ctx.depth += 1;
        defer ctx.depth -= 1;
        const key = prop.key_ptr.*;
        const required = obj.isRequired(key);
        try renderObjectProperty(ctx, key, prop.value_ptr, required);
    }
}

fn renderObjectProperty(ctx: *Context, name: []const u8, value: *Schema, required: bool) !void {
    // TODO: render value and other stuff
    var w = ctx.writer;
    try w.print("### `{s}`\n", .{name});

    try w.writeAll("- type: `");
    try renderType(ctx, value);
    try w.writeAll("`\n");
    const common = value.common();
    if (common.default) |default| {
        try w.print("- default: `{f}`\n", .{std.json.fmt(default, .{})});
    }
    try w.writeByte('\n');

    try renderFieldDocs(ctx, name);
    _ = required;
}

/// Render the doc comment on a rule's config field, if it has one.
fn renderFieldDocs(ctx: *Context, name: []const u8) !void {
    const ast = ctx.ast;
    for (ast.rootDecls()) |node| {
        const field = ast.fullContainerField(node) orelse continue;
        const token = ast.tokenSlice(field.ast.main_token);
        const field_name = if (mem.startsWith(u8, token, "@\"")) token[2 .. token.len - 1] else token;
        if (!mem.eql(u8, field_name, name)) continue;

        const end = field.firstToken();
        var tok = end;
        while (tok > 0 and ast.tokenTag(tok - 1) == .doc_comment) tok -= 1;
        while (tok < end) : (tok += 1) {
            const line = mem.trimEnd(u8, ast.tokenSlice(tok)["///".len..], " \r");
            try ctx.writer.writeAll(if (mem.startsWith(u8, line, " ")) line[1..] else line);
            try ctx.writer.writeByte('\n');
        }
        try ctx.writer.writeByte('\n');
        return;
    }
    panic("Could not find config field '{s}' in rule source.", .{name});
}

fn renderType(ctx: *Context, value: *const Schema) !void {
    var w = ctx.writer;
    switch (value.*) {
        .@"$ref" => |ref| return renderType(ctx, ref.resolve(ctx.ctx).?),
        .array => |arr| {
            const items = arr.items orelse return renderTypeSimple(w, value);
            const resolved = switch (items.*) {
                .@"$ref" => |ref| ref.resolve(ctx.ctx).?,
                else => items,
            };
            const needs_parens = switch (resolved.*) {
                .object, .@"enum" => true,
                else => false,
            };
            if (needs_parens) try w.writeByte('(');
            try renderType(ctx, resolved);
            if (needs_parens) try w.writeByte(')');
            try w.writeAll("[]");
        },
        .@"enum" => |e| {
            var first = true;
            for (e.@"enum") |item| {
                if (!first) try w.writeAll(" | ") else first = false;
                try w.print("\"{s}\"", .{item});
            }
        },
        else => try renderTypeSimple(w, value),
    }
}

fn renderTypeSimple(w: *io.Writer, schema: *const Schema) !void {
    const tag_name = @tagName(std.meta.activeTag(schema.*));
    try w.print("{s}", .{tag_name});
}
