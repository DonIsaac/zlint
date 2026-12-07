//! CLI options. Not necessarily linting-specific.

/// Any number of warnings should cause zlint to exit with a non-zero status
/// code.
deny_warnings: bool = false,
/// Enable verbose logging.
verbose: bool = false,
/// Print version and exit.
version: bool = false,
/// Only display errors. Warnings are counted but not shown.
quiet: bool = false,
/// Instead of linting a file, print its AST as JSON to stdout.
///
/// This is primarily for debugging purposes.
print_ast: bool = false,
/// Instead of linting a file, print its control flow graph as Graphviz DOT
/// to stdout.
///
/// This is primarily for debugging purposes.
print_cfg: bool = false,
/// Include top-level decl initializer containers in `--print-cfg` output.
cfg_decls: bool = false,
/// How diagnostics are formatted.
format: formatter.Kind = .graphical,
/// Print a summary about # of warnings and errors. Only applies for some formats.
summary: bool = true,
/// Instead of walking directories in cwd, read names of files to lint from stdin.
/// If relative, paths are resolved from the cwd.
stdin: bool = false,
/// enable auto fixes
fix: bool = false,
/// Like `--fix`, but also enable potentially dangerous fixes.
fix_dangerously: bool = false,
/// Path to your ZLint config file.
///
/// By default, ZLint walks up your directory tree from your cwd and looks for a
/// `zlint.json` file.
config: ?[]const u8 = null,
/// Ordered rule severity overrides passed with `-A`, `-W`, or `-D`.
severity_overrides: std.ArrayList(SeverityOverride) = .empty,
/// Positional arguments
args: std.ArrayList([]const u8) = .empty,

pub const SeverityOverride = struct {
    severity: Error.Severity,
    target: SeverityTarget,
};

pub const SeverityTarget = union(enum) {
    all,
    category: Rule.Category,
    rule: Rule.Id,

    /// Parse a target with `all` first, then category, then rule precedence.
    pub fn fromString(target: []const u8) ?SeverityTarget {
        if (eq(target, "all")) return .all;
        if (Rule.Category.fromString(target)) |category| return .{ .category = category };
        if (Rule.getIdFor(target)) |rule_id| return .{ .rule = rule_id };
        return null;
    }
};

/// Arg iterators on these platforms free their strings on `deinit`.
const needs_copy = util.IS_WINDOWS or (builtin.os.tag == .wasi and !builtin.link_libc);

pub const usage =
    \\Usage: zlint [options] [<dirs>]
    \\       zlint update
;
const help = std.fmt.comptimePrint(
    \\Commands:
    \\  update             Download and install the latest stable release
    \\
    \\Options:
    \\-c, --config <path> ZLint json configuration file. Overrides searching behavior
    \\-A, --allow <target> Disable a rule or category
    \\-W, --warn <target>  Enable a rule or category at warning severity
    \\-D, --deny <target>  Enable a rule or category at error severity
    \\--print-ast <file>  Parse a file and print its AST as JSON
    \\--print-cfg <file>  Analyze a file and print its control flow graph as Graphviz DOT
    \\--cfg-decls         Include top-level decl initializers in --print-cfg output
    \\-f, --format <fmt>  Choose an output format (default, graphical, ascii, json, github, gh)
    \\--no-summary        Do not print a summary after linting
    \\-S, --stdin         Lint filepaths received from stdin (newline separated)
    \\--fix               Apply automatic fixes where possible
    \\--fix-dangerously   Like --fix, but also enable potentially dangerous fixes
    \\--deny-warnings     Warnings produce a non-zero exit code
    \\-q, --quiet         Only display error diagnostics
    \\-V, --verbose       Enable verbose logging   
    \\-v, --version       Print version and exit
    \\-h, --help          Show this help message
    \\
    \\Severity targets: rule name, category, or 'all' ('all' excludes nursery)
    \\Categories: {s}
, .{Rule.Category.names_csv});
const ParseError = error{
    OutOfMemory,
    InvalidArg,
    InvalidArgValue,
    WriterError,
    WriteFailed,
};
pub fn parseArgv(alloc: Allocator, io: std.Io, args: std.process.Args, err: ?*Error) ParseError!Options {
    // NOTE: on most platforms this does not actually allocate memory; only
    // Windows and WASI need the allocator to decode the command line.
    var argv = try std.process.Args.Iterator.initAllocator(args, alloc);
    defer argv.deinit();
    return parse(alloc, io, argv, err);
}

fn parse(alloc: Allocator, io: std.Io, args_iter: anytype, err: ?*Error) ParseError!Options {
    var argv = args_iter;
    var opts = Options{};
    errdefer opts.deinit(alloc);

    // skip binary name
    _ = argv.next() orelse return opts;
    while (argv.next()) |arg| {
        if (arg.len == 0) continue;
        if (arg[0] != '-') {
            const owned = try own(alloc, arg);
            errdefer if (needs_copy) alloc.free(owned);
            try opts.args.append(alloc, owned);
            continue;
        }
        const override_severity: ?Error.Severity = if (eq(arg, "-A") or eq(arg, "--allow"))
            .off
        else if (eq(arg, "-W") or eq(arg, "--warn"))
            .warning
        else if (eq(arg, "-D") or eq(arg, "--deny"))
            .err
        else
            null;

        if (override_severity) |severity| {
            const override = try parseSeverityOverride(alloc, &argv, arg, severity, err);
            try opts.severity_overrides.append(alloc, override);
        } else if (eq(arg, "--fix")) {
            opts.fix = true;
        } else if (eq(arg, "--fix-dangerously")) {
            opts.fix_dangerously = true;
            opts.fix = true;
        } else if (eq(arg, "-q") or eq(arg, "--quiet")) {
            opts.quiet = true;
        } else if (eq(arg, "-V") or eq(arg, "--verbose")) {
            opts.verbose = true;
        } else if (eq(arg, "-v") or eq(arg, "--version")) {
            opts.version = true;
        } else if (eq(arg, "--deny-warnings")) {
            opts.deny_warnings = true;
        } else if (eq(arg, "-S") or eq(arg, "--stdin")) {
            opts.stdin = true;
        } else if (eq(arg, "-f") or eq(arg, "--format")) {
            // TODO: comptime string concat on format names
            const fmt = argv.next() orelse {
                if (err) |e| {
                    e.* = Error.fmt(alloc, "Invalid format name: {s}. Valid names are {s}.", .{ arg, FORMAT_NAMES }) catch @panic("OOM");
                }
                return error.InvalidArg;
            };
            opts.format = formatter.Kind.fromString(fmt) orelse {
                if (err) |e| {
                    e.* = Error.fmt(alloc, "Invalid format name: {s}. Valid names are {s}.", .{ arg, FORMAT_NAMES }) catch @panic("OOM");
                }
                return error.InvalidArgValue;
            };
        } else if (eq(arg, "--no-summary")) {
            opts.summary = false;
        } else if (eq(arg, "--print-ast")) {
            opts.print_ast = true;
        } else if (eq(arg, "--print-cfg")) {
            opts.print_cfg = true;
        } else if (eq(arg, "--cfg-decls")) {
            opts.cfg_decls = true;
        } else if (eq(arg, "-c") or eq(arg, "--config")) {
            const config: []const u8 = argv.next() orelse {
                if (err) |e| {
                    e.* = Error.fmt(alloc, "{s} requires a path to a zlint config file.", .{arg}) catch @panic("OOM");
                }
                return error.InvalidArg;
            };
            if (config.len == 0 or config[0] == '-') {
                if (err) |e| {
                    e.* = Error.fmt(alloc, "{s} requires a path to a zlint config file.", .{arg}) catch @panic("OOM");
                }
                return error.InvalidArgValue;
            }
            const owned = try own(alloc, config);
            if (needs_copy) if (opts.config) |prev| alloc.free(prev);
            opts.config = owned;
        } else if (eq(arg, "-h") or eq(arg, "--help") or eq(arg, "--hlep") or eq(arg, "-help")) {
            var buf: [512]u8 = undefined;
            var writer = std.Io.File.stdout().writerStreaming(io, &buf);
            var stdout = &writer.interface;

            try stdout.writeAll(usage);
            try stdout.writeAll(util.NEWLINE ++ util.NEWLINE);
            try stdout.writeAll(help);
            try stdout.writeAll(util.NEWLINE);
            try stdout.flush();
            std.process.exit(0);
        } else if (eq(arg, "--")) {
            continue;
        } else {
            if (err) |e| {
                e.* = Error.fmt(alloc, "unknown option: {s}\n", .{arg}) catch @panic("OOM");
            }
            return error.InvalidArg;
        }
    }

    return opts;
}

fn parseSeverityOverride(
    alloc: Allocator,
    argv: anytype,
    flag: []const u8,
    severity: Error.Severity,
    err: ?*Error,
) ParseError!SeverityOverride {
    const target = argv.next() orelse {
        if (err) |e| {
            e.* = Error.fmt(alloc, "{s} requires a rule or category target.", .{flag}) catch @panic("OOM");
        }
        return error.InvalidArg;
    };
    if (target.len == 0 or target[0] == '-') {
        if (err) |e| {
            e.* = Error.fmt(alloc, "{s} requires a rule or category target.", .{flag}) catch @panic("OOM");
        }
        return error.InvalidArgValue;
    }

    const parsed = SeverityTarget.fromString(target) orelse {
        if (err) |e| {
            e.* = Error.fmt(
                alloc,
                "Unknown rule or category '{s}' for {s}. Expected a rule name, category, or 'all'. See --help for supported categories.",
                .{ target, flag },
            ) catch @panic("OOM");
        }
        return error.InvalidArgValue;
    };
    return .{ .severity = severity, .target = parsed };
}

pub fn deinit(self: *Options, alloc: std.mem.Allocator) void {
    if (needs_copy) {
        for (self.args.items) |arg| alloc.free(arg);
        if (self.config) |config| alloc.free(config);
    }
    self.severity_overrides.deinit(alloc);
    self.args.deinit(alloc);
}

inline fn own(alloc: Allocator, arg: []const u8) ![]const u8 {
    return if (comptime needs_copy) alloc.dupe(u8, arg) else arg;
}

inline fn eq(arg: anytype, name: @TypeOf(arg)) bool {
    return std.mem.eql(u8, arg, name);
}
// TODO: comptime string concat on format names
const FORMAT_NAMES: []const u8 = "default, graphical, ascii, json, github, gh";

const Options = @This();
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util");
const Allocator = std.mem.Allocator;
const formatter = @import("zlint").report.formatter;
const Error = @import("zlint").Error;
const Rule = @import("zlint").rule.Rule;

const t = std.testing;

fn severityOverride(severity: Error.Severity, target: []const u8) SeverityOverride {
    return .{ .severity = severity, .target = SeverityTarget.fromString(target).? };
}

test parse {
    const List = std.ArrayListUnmanaged([]const u8);
    const Case = struct { []const u8, Options };

    const src_list: List = brk: {
        const items = &[_][]const u8{"src"};
        break :brk .fromOwnedSlice(@constCast(items));
    };
    const src_test_list: List = brk: {
        const items = &[_][]const u8{ "src", "test" };
        break :brk .fromOwnedSlice(@constCast(items));
    };

    const test_cases = [_]Case{
        .{ "", .{} },
        .{ "zlint", .{} },
        .{ "zlint --", .{} },
        .{ "zlint --print-ast", .{ .print_ast = true } },
        .{ "zlint --print-cfg", .{ .print_cfg = true } },
        .{ "zlint --cfg-decls", .{ .cfg_decls = true } },
        .{ "zlint --print-cfg --cfg-decls", .{ .print_cfg = true, .cfg_decls = true } },
        .{ "zlint --print-cfg src", .{ .print_cfg = true, .args = src_list } },
        .{ "zlint --fix", .{ .fix = true } },
        .{ "zlint --no-summary", .{ .summary = false } },
        .{ "zlint --verbose", .{ .verbose = true } },
        .{ "zlint -V", .{ .verbose = true } },
        .{ "zlint --verbose --print-ast", .{ .verbose = true, .print_ast = true } },
        .{ "zlint src -V", .{ .verbose = true, .args = src_list } },
        .{ "zlint -V src", .{ .verbose = true, .args = src_list } },
        .{ "zlint -V -- src", .{ .verbose = true, .args = src_list } },
        .{ "zlint -V src test ", .{ .verbose = true, .args = src_test_list } },
        .{ "zlint -V -- src test ", .{ .verbose = true, .args = src_test_list } },
        .{ "zlint src -V test", .{ .verbose = true, .args = src_test_list } },
    };

    for (test_cases) |test_case| {
        const argv = std.mem.splitScalar(u8, test_case[0], ' ');
        const expected: Options = test_case[1];
        var opts = try parse(t.allocator, t.io, argv, null);
        defer opts.deinit(t.allocator);

        // Reflective so a newly added option is covered the moment it exists.
        inline for (@typeInfo(Options).@"struct".field_names) |field_name| {
            if (comptime std.mem.eql(u8, field_name, "args")) continue;
            if (comptime std.mem.eql(u8, field_name, "severity_overrides")) continue;
            t.expectEqual(@field(expected, field_name), @field(opts, field_name)) catch |e| {
                std.debug.print("^ field '{s}' of `{s}`\n", .{ field_name, test_case[0] });
                return e;
            };
        }

        try t.expectEqual(expected.args.items.len, opts.args.items.len);
        for (0..expected.args.items.len) |i| {
            try t.expectEqualStrings(
                expected.args.items[i],
                opts.args.items[i],
            );
        }
    }
}

test "rule severity override flags preserve command-line order" {
    const argv = std.mem.splitScalar(u8, "zlint -A correctness --allow style -W no-unresolved --warn suspicious -D unsafe-undefined --deny all", ' ');
    var opts = try parse(t.allocator, t.io, argv, null);
    defer opts.deinit(t.allocator);

    const expected = [_]SeverityOverride{
        severityOverride(.off, "correctness"),
        severityOverride(.off, "style"),
        severityOverride(.warning, "no-unresolved"),
        severityOverride(.warning, "suspicious"),
        severityOverride(.err, "unsafe-undefined"),
        severityOverride(.err, "all"),
    };
    try t.expectEqual(expected.len, opts.severity_overrides.items.len);
    for (expected, opts.severity_overrides.items) |want, got| {
        try t.expectEqual(want.severity, got.severity);
        try t.expectEqual(want.target, got.target);
    }
}

test "rule severity override flags require a target" {
    const cases = [_]struct { []const u8, anyerror }{
        .{ "zlint --allow", error.InvalidArg },
        .{ "zlint -W", error.InvalidArg },
        .{ "zlint --deny", error.InvalidArg },
        .{ "zlint -A --fix", error.InvalidArgValue },
    };
    for (cases) |case| {
        var err: Error = undefined;
        const argv = std.mem.splitScalar(u8, case[0], ' ');
        t.expectError(case[1], parse(t.allocator, t.io, argv, &err)) catch |e| {
            std.debug.print("^ for `{s}`\n", .{case[0]});
            return e;
        };
        defer err.deinit(t.allocator);
        try t.expect(std.mem.indexOf(u8, err.message.borrow(), "requires a rule or category target") != null);
    }
}

test "rule severity override flags reject unknown targets" {
    var err: Error = undefined;
    const argv = std.mem.splitScalar(u8, "zlint --warn not-a-real-target", ' ');
    try t.expectError(error.InvalidArgValue, parse(t.allocator, t.io, argv, &err));
    defer err.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, err.message.borrow(), "Unknown rule or category 'not-a-real-target'") != null);
    try t.expect(std.mem.indexOf(u8, err.message.borrow(), "rule name, category, or 'all'") != null);
}

test "help agrees with supported rule categories" {
    try t.expect(std.mem.indexOf(u8, help, "rule name, category, or 'all'") != null);
    try t.expect(std.mem.indexOf(u8, help, "excludes nursery") != null);
    inline for (Rule.Category.names) |category| {
        try t.expect(std.mem.indexOf(u8, help, category) != null);
    }
}

test "severity targets parse with all category rule precedence" {
    try t.expectEqual(SeverityTarget.all, SeverityTarget.fromString("all").?);
    try t.expectEqual(SeverityTarget{ .category = .correctness }, SeverityTarget.fromString("correctness").?);
    try t.expectEqual(
        SeverityTarget{ .rule = Rule.getIdFor("no-unresolved").? },
        SeverityTarget.fromString("no-unresolved").?,
    );
    try t.expect(SeverityTarget.fromString("not-a-real-target") == null);
}

test "invalid --format" {
    var err: Error = undefined;
    const argv = std.mem.splitScalar(u8, "zlint --format this-is-not-a-valid-format", ' ');
    defer err.deinit(t.allocator);
    try t.expectError(
        error.InvalidArgValue,
        parse(t.allocator, t.io, argv, &err),
    );
    try t.expect(std.mem.indexOf(u8, err.message.borrow(), "Invalid format name") != null);
}

test "ascii format" {
    const argv = std.mem.splitScalar(u8, "zlint --format ascii", ' ');
    var opts = try parse(t.allocator, t.io, argv, null);
    defer opts.deinit(t.allocator);
    try t.expectEqual(formatter.Kind.ascii, opts.format);
}

test "--config" {
    const cases = [_][]const u8{
        "zlint --config zlint.json",
        "zlint -c zlint.json",
        "zlint -c zlint.json src",
    };
    for (cases) |case| {
        const argv = std.mem.splitScalar(u8, case, ' ');
        var opts = try parse(t.allocator, t.io, argv, null);
        defer opts.deinit(t.allocator);
        t.expectEqualStrings("zlint.json", opts.config orelse "") catch |e| {
            std.debug.print("^ for `{s}`\n", .{case});
            return e;
        };
    }
}

test "--config with a nested path" {
    const argv = std.mem.splitScalar(u8, "zlint --config config/custom.json src", ' ');
    var opts = try parse(t.allocator, t.io, argv, null);
    defer opts.deinit(t.allocator);
    try t.expectEqualStrings("config/custom.json", opts.config.?);
    try t.expectEqual(1, opts.args.items.len);
    try t.expectEqualStrings("src", opts.args.items[0]);
}

test "--config without a value" {
    const cases = [_]struct { []const u8, anyerror }{
        .{ "zlint --config", error.InvalidArg },
        .{ "zlint -c", error.InvalidArg },
        // a flag-looking value is a missing value, not a path
        .{ "zlint --config --fix", error.InvalidArgValue },
        .{ "zlint -c -V", error.InvalidArgValue },
    };
    for (cases) |case| {
        var err: Error = undefined;
        const argv = std.mem.splitScalar(u8, case[0], ' ');
        t.expectError(case[1], parse(t.allocator, t.io, argv, &err)) catch |e| {
            std.debug.print("^ for `{s}`\n", .{case[0]});
            return e;
        };
        defer err.deinit(t.allocator);
        try t.expect(std.mem.indexOf(u8, err.message.borrow(), "requires a path") != null);
    }
}

test "parsed arguments outlive the argument iterator" {
    const vector: std.process.Args.Vector = if (comptime util.IS_WINDOWS)
        std.unicode.utf8ToUtf16LeStringLiteral("zlint.exe --config ignored.json --config custom-config.json src")
    else if (comptime std.process.Args.Vector == void)
        return error.SkipZigTest
    else
        &.{ "zlint", "--config", "ignored.json", "--config", "custom-config.json", "src" };

    var opts = try parseArgv(t.allocator, t.io, .{ .vector = vector }, null);
    defer opts.deinit(t.allocator);
    try t.expectEqualStrings("custom-config.json", opts.config.?);
    try t.expectEqual(1, opts.args.items.len);
    try t.expectEqualStrings("src", opts.args.items[0]);
}

test "parse errors free copied arguments" {
    const vector: std.process.Args.Vector = if (comptime util.IS_WINDOWS)
        std.unicode.utf8ToUtf16LeStringLiteral("zlint.exe src --config")
    else if (comptime std.process.Args.Vector == void)
        return error.SkipZigTest
    else
        &.{ "zlint", "src", "--config" };

    var err: Error = undefined;
    try t.expectError(error.InvalidArg, parseArgv(t.allocator, t.io, .{ .vector = vector }, &err));
    err.deinit(t.allocator);
}
