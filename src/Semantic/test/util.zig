const std = @import("std");

const Source = @import("../../source.zig").Source;
const Semantic = @import("../../Semantic.zig");
const report = @import("../../reporter.zig");

const printer = @import("../../root.zig").printer;
const Error = @import("../../Error.zig");

const t = std.testing;
const print = std.debug.print;

var buf: [1024]u8 = undefined;

/// Build a Semantic, failing on any parse or analysis error.
pub fn build(src: [:0]const u8) !Semantic {
    return buildChecked(src, false);
}

/// Like `build`, with control flow analysis enabled.
pub fn buildCfg(src: [:0]const u8) !Semantic {
    return buildChecked(src, true);
}

/// Build a Semantic from a source that must produce errors.
pub fn buildExpectingErrors(src: [:0]const u8) !Semantic {
    var errors: std.ArrayList(Error) = .empty;
    defer Error.deinitList(&errors, t.allocator);
    var semantic = try buildInto(src, .{ .errors = &errors });
    errdefer semantic.deinit();
    try t.expect(errors.items.len > 0);
    return semantic;
}

fn buildChecked(src: [:0]const u8, cfg: bool) !Semantic {
    var errors: std.ArrayList(Error) = .empty;
    defer Error.deinitList(&errors, t.allocator);
    var semantic = buildInto(src, .{ .cfg = cfg, .errors = &errors }) catch |e| {
        print("Analysis failed on source:\n\n{s}\n\n", .{src});
        return e;
    };
    errdefer semantic.deinit();

    if (errors.items.len > 0) {
        print("Analysis failed.\n", .{});
        const w = std.Io.File.stderr().writer(t.io, &buf);
        var stderr = w.interface;
        var r = try report.Reporter.graphical(
            t.io,
            &stderr,
            t.allocator,
            report.formatter.Graphical.Theme.unicodeNoColor(),
        );
        defer r.deinit();
        const reported = errors.toManaged(t.allocator);
        errors = .empty;
        r.reportErrors(reported) catch @panic("OOM");
        print("\nSource:\n\n{s}\n\n", .{src});
        return error.AnalysisFailed;
    }

    return semantic;
}

fn buildInto(src: [:0]const u8, options: Semantic.Builder.Options) !Semantic {
    var source = try Source.fromString(
        t.allocator,
        try t.allocator.dupeSentinel(u8, src, 0),
        try t.allocator.dupe(u8, "test.zig"),
    );
    defer source.deinit();
    return Semantic.Builder.build(t.allocator, &source, options);
}

pub fn debugSemantic(semantic: *const Semantic) !void {
    var stderr_writer = std.Io.File.stderr().writer(t.io, &buf);
    var p = printer.Printer.init(t.allocator, &stderr_writer.interface);
    defer p.deinit();
    var sp = printer.SemanticPrinter.new(&p, semantic);

    print("Symbol table:\n\n", .{});
    try sp.printSymbolTable();

    print("\n\nUnresolved references:\n\n", .{});
    try sp.printUnresolvedReferences();

    print("\n\nScopes:\n\n", .{});
    try sp.printScopeTree();
    print("\n\n", .{});

    print("\n\nModules:\n\n", .{});
    try sp.printModuleRecord();
    print("\n\n", .{});
}
