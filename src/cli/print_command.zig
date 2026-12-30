//! Hacky AST printer for debugging purposes.
//!
//! Resolves AST nodes and prints them as JSON. This can be safely piped into a file, since `std.debug.print` writes to stderr.
//!
//! ## Usage
//! ```sh
//! # note: right now, no target file can be specified. Run
//! zig build run -- --print-ast | prettier --stdin-filepath foo.ast.json > tmp/foo.ast.json
//! ```
const std = @import("std");
const io = std.Io;
const Allocator = std.mem.Allocator;

const Options = @import("../cli/Options.zig");
const Source = @import("zlint").Source;
const Semantic = @import("zlint").Semantic;
const Error = @import("zlint").Error;

const Printer = @import("zlint").printer.Printer;
const AstPrinter = @import("zlint").printer.AstPrinter;
const SemanticPrinter = @import("zlint").printer.SemanticPrinter;

/// Borrows source.
pub fn parseAndPrint(alloc: Allocator, io_: io, opts: Options, source: Source, writer_: ?*io.Writer) !void {
    var buf: [4096]u8 = undefined;
    var errors: std.ArrayList(Error) = .empty;
    defer Error.deinitList(&errors, alloc);
    var sema = try Semantic.Builder.build(alloc, &source, .{ .errors = &errors });
    defer sema.deinit();
    if (errors.items.len > 0) {
        for (errors.items) |err| {
            std.debug.print("{s}\n", .{err.message.str});
        }
        return;
    }
    var stdout: ?io.File.Writer = null;
    defer if (stdout) |*out| out.interface.flush() catch @panic("failed to flush writer");
    var writer = writer_ orelse blk: {
        stdout = io.File.stdout().writerStreaming(io_, &buf);
        break :blk &stdout.?.interface;
    };
    defer writer.flush() catch @panic("failed to flush writer");
    var printer = Printer.init(alloc, writer);
    defer printer.deinit();
    var ast_printer = AstPrinter.new(&printer, .{ .verbose = opts.verbose }, source, &sema.parse.ast);
    ast_printer.setNodeLinks(&sema.node_links);
    var semantic_printer = SemanticPrinter.new(&printer, &sema);

    try printer.pushObject();
    defer printer.pop();
    try printer.pPropName("ast");
    try ast_printer.printAst();
    try printer.pPropName("symbols");
    try semantic_printer.printSymbolTable();
    try printer.pPropName("scopes");
    try semantic_printer.printScopeTree();
    try printer.pPropName("modules");
    try semantic_printer.printModuleRecord();
}

/// Borrows source. Analyzes the file and writes its control flow graph as
/// Graphviz DOT.
pub fn printCfg(alloc: Allocator, io_: io, opts: Options, source: Source, writer_: ?*io.Writer) !void {
    var buf: [4096]u8 = undefined;
    var errors: std.ArrayList(Error) = .empty;
    defer Error.deinitList(&errors, alloc);
    var sema = try Semantic.Builder.build(alloc, &source, .{ .cfg = true, .errors = &errors });
    defer sema.deinit();
    if (errors.items.len > 0) {
        for (errors.items) |err| {
            std.debug.print("{s}\n", .{err.message.str});
        }
        return;
    }

    var stdout: ?io.File.Writer = null;
    defer if (stdout) |*out| out.interface.flush() catch @panic("failed to flush writer");
    const writer = writer_ orelse blk: {
        stdout = io.File.stdout().writerStreaming(io_, &buf);
        break :blk &stdout.?.interface;
    };
    defer writer.flush() catch @panic("failed to flush writer");

    try Semantic.Cfg.dot.render(alloc, &sema, writer, .{
        .decls = opts.cfg_decls,
        .title = if (opts.args.items.len > 0) opts.args.items[0] else null,
    });
}

test {
    _ = @import("test/print_ast_test.zig");
    _ = @import("test/print_cfg_test.zig");
}
