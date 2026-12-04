const std = @import("std");
const util = @import("util");
const path = std.fs.path;
const json = std.json;
const mem = std.mem;
const Allocator = mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const Dir = Io.Dir;
const lint = @import("zlint").lint;
const Cow = util.Cow(false);
const Error = @import("zlint").Error;
const Span = @import("zlint").span.Span;
const ParentIterator = @import("../../io/parent_iterator.zig").ParentIterator;
const fs = @import("../../io/fs.zig");
const gitignore = @import("gitignore.zig");
const Options = @import("../Options.zig");
const Rule = @import("zlint").lint.Rule;
const Severity = @import("zlint").Error.Severity;
const UnsafeUndefined = @import("zlint").lint.rules.UnsafeUndefined;

/// Load the lint configuration. When `config_path` is given, that file is used
/// directly and no directory walking happens. Otherwise, `zlint.json` is
/// resolved by walking up the directory tree from `cwd`.
pub fn getLintConfig(
    arena: *ArenaAllocator,
    io: Io,
    config_path: ?[]const u8,
    err_alloc: Allocator,
    err: *?Error,
) !lint.Config.Managed {
    const cwd = Io.Dir.cwd();
    if (config_path) |config| {
        const config_file = cwd.openFile(io, config, .{ .mode = .read_only }) catch |e| {
            err.* = ioDiagnostic(err_alloc, "Failed to open {s}: {s}", config, e);
            return e;
        };
        defer config_file.close(io);

        // Downstream consumers (e.g. `readGitignore`) expect an absolute path.
        const abs_path = cwd.realPathFileAlloc(io, config, arena.allocator()) catch |e| {
            err.* = ioDiagnostic(err_alloc, "Failed to resolve {s}: {s}", config, e);
            return e;
        };

        return parseConfigFile(arena, io, err_alloc, abs_path, config_file, err);
    }

    return resolveLintConfig(arena, io, cwd, "zlint.json", err_alloc, err);
}

/// Resolve the lint configuration, walking up the directory tree from `cwd`
/// looking for `config_filename`.
///
/// On failure, this returns the original error and populates `err` with an
/// actionable diagnostic *when possible*. `err` is left `null` if no diagnostic
/// could be constructed (e.g. because allocating the diagnostic itself failed).
/// Callers must therefore initialize `err` to `null` and tolerate it staying
/// `null` on the error path.
fn resolveLintConfig(
    arena: *ArenaAllocator,
    io: Io,
    cwd: Dir,
    config_filename: [:0]const u8,
    err_alloc: Allocator,
    err: *?Error,
) !lint.Config.Managed {
    var it = ParentIterator(4096).fromDir(io, cwd, config_filename) catch |e| {
        err.* = ioDiagnostic(err_alloc, "Failed to search for config file {s}: {s}", config_filename, e);
        return e;
    };
    while (it.next()) |maybe_path_to_config| {
        const file = Dir.openFileAbsolute(io, maybe_path_to_config, .{ .mode = .read_only }) catch |e| {
            switch (e) {
                error.FileNotFound => continue,
                else => {
                    err.* = ioDiagnostic(err_alloc, "Failed to open {s}: {s}", maybe_path_to_config, e);
                    return e;
                },
            }
        };
        defer file.close(io);

        return parseConfigFile(arena, io, err_alloc, maybe_path_to_config, file, err);
    }

    return lint.Config.default.intoManaged(arena, null);
}

/// Parse a zlint.json's contents into a config. All passed data are borrowed.
fn parseConfigFile(
    arena: *ArenaAllocator,
    io: Io,
    err_alloc: Allocator,
    config_path: []const u8,
    config_file: std.Io.File,
    err: *?Error,
) !lint.Config.Managed {
    const arena_alloc = arena.allocator();

    const source = fs.readToEndAlloc(
        config_file,
        io,
        arena_alloc,
        std.math.maxInt(u32),
        128,
    ) catch |e| {
        err.* = ioDiagnostic(err_alloc, "Failed to read {s}: {s}", config_path, e);
        return e;
    };
    errdefer arena_alloc.free(source);

    var diagnostics: json.Diagnostics = .{};
    var scanner = json.Scanner.initCompleteInput(arena_alloc, source);
    defer scanner.deinit();
    scanner.enableDiagnostics(&diagnostics);
    // FIXME: i hate all these allocations, but they're needed b/c of how
    // errors work. That needs refactoring.
    const config = json.parseFromTokenSourceLeaky(
        lint.Config,
        arena_alloc,
        &scanner,
        .{ .ignore_unknown_fields = true },
    ) catch |e| {
        err.* = getReportForParseError(err_alloc, e, source, &diagnostics, config_path);
        return e;
    };
    return config.intoManaged(arena, try arena_alloc.dupe(u8, config_path));
}

pub const ApplyRuleSeverityOverridesError = error{UnknownRuleOrCategory};

/// Apply ordered CLI severity overrides to an already-resolved lint config.
///
/// Targets are rule names, category names, or `all`. The special `all` target
/// covers every non-nursery rule. Only severities are changed, so custom rule
/// options from the config are preserved when a rule is re-enabled.
pub fn applyRuleSeverityOverrides(
    config: *lint.Config.Managed,
    overrides: []const Options.SeverityOverride,
    err_alloc: Allocator,
    err: *?Error,
) ApplyRuleSeverityOverridesError!void {
    for (overrides) |override| {
        if (!applyRuleSeverityOverride(&config.config.rules, override)) {
            err.* = unknownRuleTargetDiagnostic(err_alloc, override);
            return error.UnknownRuleOrCategory;
        }
    }
}

fn applyRuleSeverityOverride(
    rules_config: *lint.Config.RulesConfig,
    override: Options.SeverityOverride,
) bool {
    if (mem.eql(u8, override.target, "all")) {
        setSeverityForCategory(rules_config, override.severity, null);
        return true;
    }

    if (std.meta.stringToEnum(Rule.Category, override.target)) |category| {
        setSeverityForCategory(rules_config, override.severity, category);
        return true;
    }

    inline for (@typeInfo(lint.Config.RulesConfig.Rules).@"struct".field_names) |field_name| {
        const RuleConfigImpl = @FieldType(lint.Config.RulesConfig.Rules, field_name);
        if (mem.eql(u8, override.target, RuleConfigImpl.name)) {
            @field(rules_config.rules, field_name).severity = override.severity;
            return true;
        }
    }
    return false;
}

/// Set the severity for every rule in `category`. A null category means `all`,
/// which intentionally skips nursery rules.
fn setSeverityForCategory(
    rules_config: *lint.Config.RulesConfig,
    severity: Severity,
    category: ?Rule.Category,
) void {
    inline for (@typeInfo(lint.Config.RulesConfig.Rules).@"struct".field_names) |field_name| {
        const RuleConfigImpl = @FieldType(lint.Config.RulesConfig.Rules, field_name);
        const matches = if (category) |c|
            RuleConfigImpl.meta.category == c
        else
            RuleConfigImpl.meta.category != .nursery;
        if (matches) {
            @field(rules_config.rules, field_name).severity = severity;
        }
    }
}

fn unknownRuleTargetDiagnostic(alloc: Allocator, override: Options.SeverityOverride) ?Error {
    const flag = switch (override.severity) {
        .off => "--allow",
        .warning => "--warn",
        .err => "--deny",
        .notice => "the severity override",
    };
    var err = Error.fmt(
        alloc,
        "Unknown rule or category '{s}' for {s}. Expected a rule name, a category (compiler, correctness, suspicious, restriction, pedantic, style, nursery), or 'all'.",
        .{ override.target, flag },
    ) catch return null;
    err.code = "invalid-rule-target";
    return err;
}

/// Build an actionable diagnostic for a config IO failure, e.g.
/// `Failed to read /home/user/zlint.json: AccessDenied`. Returns `null` if the
/// diagnostic itself could not be allocated.
fn ioDiagnostic(
    alloc: Allocator,
    comptime template: []const u8,
    subject: []const u8,
    e: anyerror,
) ?Error {
    var err = Error.fmt(alloc, template, .{ subject, @errorName(e) }) catch return null;
    err.code = "invalid-config";
    return err;
}

/// Build a diagnostic describing a config parse failure. Returns `null` if any
/// allocation required to build the diagnostic fails, so the caller can fall
/// back to a safe static message rather than crashing.
fn getReportForParseError(
    alloc: Allocator,
    e: json.ParseError(json.Scanner),
    source: []const u8,
    diagnostics: *const json.Diagnostics,
    source_name: []const u8,
) ?Error {
    return buildReportForParseError(alloc, e, source, diagnostics, source_name) catch null;
}

fn buildReportForParseError(
    alloc: Allocator,
    e: json.ParseError(json.Scanner),
    source: []const u8,
    diagnostics: *const json.Diagnostics,
    source_name: []const u8,
) Allocator.Error!Error {
    const offset: u32 = @truncate(diagnostics.getByteOffset());
    const src_len: u32 = @intCast(source.len);
    const clamped_offset = @min(offset, src_len);
    var span = Span.sized(clamped_offset -| 1, 1);
    span.end = @min(span.end, src_len);

    const message = switch (e) {
        error.UnknownField => blk: {
            if (mem.lastIndexOfAny(u8, source[0..clamped_offset], &std.ascii.whitespace)) |start| {
                span.start = @intCast(start + 1);
            }
            const field = source[span.start..span.end];
            break :blk customRuleMessages.get(field) orelse "Unknown field";
        },
        error.UnexpectedToken => "Unexpected Token",
        else => |err| @errorName(err),
    };
    var err = Error{
        .message = Cow.initBorrowed(message),
        .code = "invalid-config",
    };
    errdefer err.deinit(alloc);

    {
        const own_source = try alloc.dupeSentinel(u8, source, 0);
        errdefer alloc.free(own_source);
        err.source = try Error.ArcStr.init(alloc, own_source);
    }
    err.source_name = try alloc.dupe(u8, source_name);
    try err.labels.append(alloc, .{ .span = span });
    return err;
}
const customRuleMessages = std.StaticStringMap([]const u8).initComptime([_]struct { []const u8, []const u8 }{
    .{ "\"no-undefined\"", "`no-undefined` has been renamed to `unsafe-undefined`." },
});

const t = std.testing;

test resolveLintConfig {
    const cwd = Dir.cwd();

    const fixtures_dir = try cwd.realPathFileAlloc(t.io, "test/fixtures/config", t.allocator);
    defer t.allocator.free(fixtures_dir);

    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var err: ?Error = null;
    defer if (err) |*e| e.deinit(t.allocator);
    const config = try resolveLintConfig(
        &arena,
        t.io,
        try cwd.openDir(t.io, fixtures_dir, .{}),
        "zlint.json",
        t.allocator,
        &err,
    );
    try t.expect(err == null);
    try t.expect(config.path != null);

    const expected_path = try path.join(t.allocator, &.{ fixtures_dir, "zlint.json" });
    defer t.allocator.free(expected_path);

    try t.expectEqualStrings(expected_path, config.path.?);
    try t.expectEqual(.warning, config.config.rules.rules.unsafe_undefined.severity);
}

// Regression test for https://github.com/DonIsaac/zlint/issues/358: a zlint.json
// containing an `ignore` key panicked while parsing the glob set.
test "resolveLintConfig parses ignore globs" {
    const cwd = Dir.cwd();

    const fixtures_dir = try cwd.realPathFileAlloc(t.io, "test/fixtures/config-ignore", t.allocator);
    defer t.allocator.free(fixtures_dir);

    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var err: ?Error = null;
    defer if (err) |*e| e.deinit(t.allocator);
    const config = try resolveLintConfig(
        &arena,
        t.io,
        try cwd.openDir(t.io, fixtures_dir, .{}),
        "zlint.json",
        t.allocator,
        &err,
    );
    try t.expect(err == null);

    const ignore = config.config.ignore;
    try t.expectEqual(2, ignore.patterns.len);
    try t.expectEqualStrings("foo/**", ignore.patterns[0]);
    try t.expectEqualStrings("bar/*.zig", ignore.patterns[1]);
    try t.expect(ignore.matches("foo/bar.zig"));
    try t.expect(!ignore.matches("src/foo.zig"));

    // keys following `ignore` are still parsed
    try t.expectEqual(.warning, config.config.rules.rules.unsafe_undefined.severity);
}

// Regression test for https://github.com/DonIsaac/zlint/issues/360: an empty
// zlint.json produced a label span past the end of the (empty) source, which
// caused a `u32` underflow panic when the graphical formatter rendered it.
test "resolveLintConfig with an empty zlint.json does not crash the formatter" {
    const GraphicalFormatter = @import("zlint").report.formatter.Graphical;

    const cwd = Dir.cwd();
    const fixtures_dir = try cwd.realPathFileAlloc(t.io, "test/fixtures/config-empty", t.allocator);
    defer t.allocator.free(fixtures_dir);

    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var maybe_err: ?Error = null;
    try t.expectError(error.UnexpectedEndOfInput, resolveLintConfig(
        &arena,
        t.io,
        try cwd.openDir(t.io, fixtures_dir, .{}),
        "zlint.json",
        t.allocator,
        &maybe_err,
    ));
    try t.expect(maybe_err != null);
    var err = maybe_err.?;
    defer err.deinit(t.allocator);

    try t.expectEqual(0, err.source.?.deref().*.len);
    try t.expectEqual(1, err.labels.items.len);
    try t.expectEqual(Span.empty, err.labels.items[0].span);

    var fmt = GraphicalFormatter.unicode(t.allocator, false);
    var w = std.Io.Writer.Allocating.init(t.allocator);
    defer w.deinit();
    try fmt.format(&w.writer, err);
}

// Config IO failures (open/read errors) should surface an actionable
// diagnostic that names both the offending path and the underlying OS error.
test "config IO failures produce actionable diagnostics" {
    var read_err = ioDiagnostic(t.allocator, "Failed to read {s}: {s}", "/home/user/zlint.json", error.AccessDenied).?;
    defer read_err.deinit(t.allocator);
    try t.expectEqualStrings("Failed to read /home/user/zlint.json: AccessDenied", read_err.message.borrow());
    try t.expectEqualStrings("invalid-config", read_err.code);

    var open_err = ioDiagnostic(t.allocator, "Failed to open {s}: {s}", "/home/user/zlint.json", error.IsDir).?;
    defer open_err.deinit(t.allocator);
    try t.expectEqualStrings("Failed to open /home/user/zlint.json: IsDir", open_err.message.borrow());
    try t.expectEqualStrings("invalid-config", open_err.code);
}

test "getLintConfig with an explicit path loads that file" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var err: ?Error = null;
    defer if (err) |*e| e.deinit(t.allocator);

    const config_path = "test/fixtures/config/zlint.json";
    const config = try getLintConfig(&arena, t.io, config_path, t.allocator, &err);
    try t.expect(err == null);
    try t.expect(path.isAbsolute(config.path.?));

    const expected_suffix = try path.join(t.allocator, &.{ "test", "fixtures", "config", "zlint.json" });
    defer t.allocator.free(expected_suffix);
    try t.expect(mem.endsWith(u8, config.path.?, expected_suffix));
    try t.expectEqual(.warning, config.config.rules.rules.unsafe_undefined.severity);
}

// An explicit path bypasses directory walking entirely, so the file doesn't
// need to be named `zlint.json` and doesn't need to be in an ancestor of cwd.
test "getLintConfig with an explicit path does not walk the directory tree" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var err: ?Error = null;
    defer if (err) |*e| e.deinit(t.allocator);

    const config_path = "test/fixtures/config/custom.json";
    var config = try getLintConfig(&arena, t.io, config_path, t.allocator, &err);
    try t.expect(err == null);

    const expected_suffix = try path.join(t.allocator, &.{ "test", "fixtures", "config", "custom.json" });
    defer t.allocator.free(expected_suffix);
    try t.expect(mem.endsWith(u8, config.path.?, expected_suffix));

    // An explicit config says nothing about where the project is, so ignores
    // come from the nearest .gitignore at or above cwd (here, the repo root's)
    // rather than the one beside the config file.
    try gitignore.readGitignore(&config, t.io, Dir.cwd(), .nearest_from_root);
    try expectIgnores(config, "**/zig-out");
    try t.expectEqual(.err, config.config.rules.rules.unsafe_undefined.severity);
    try t.expectEqual(.warning, config.config.rules.rules.homeless_try.severity);
}

fn expectIgnores(config: lint.Config.Managed, expected: []const u8) !void {
    for (config.config.ignore.patterns) |ignored| {
        if (mem.eql(u8, ignored, expected)) return;
    }
    std.debug.print("expected ignore list to contain '{s}'\n", .{expected});
    return error.TestExpectedIgnoreEntry;
}

test "getLintConfig falls back to resolution when no path is given" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var err: ?Error = null;
    defer if (err) |*e| e.deinit(t.allocator);

    const config = try getLintConfig(&arena, t.io, null, t.allocator, &err);
    try t.expect(err == null);
    if (config.path) |p| try t.expect(mem.endsWith(u8, p, "zlint.json"));
}

test "getLintConfig reports a missing explicit config file" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var maybe_err: ?Error = null;
    try t.expectError(error.FileNotFound, getLintConfig(
        &arena,
        t.io,
        "test/fixtures/config/does-not-exist.json",
        t.allocator,
        &maybe_err,
    ));

    var err = maybe_err.?;
    defer err.deinit(t.allocator);
    try t.expectEqualStrings(
        "Failed to open test/fixtures/config/does-not-exist.json: FileNotFound",
        err.message.borrow(),
    );
    try t.expectEqualStrings("invalid-config", err.code);
}

test "getLintConfig reports parse errors in an explicit config file" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var maybe_err: ?Error = null;
    try t.expectError(error.UnexpectedEndOfInput, getLintConfig(
        &arena,
        t.io,
        "test/fixtures/config-empty/zlint.json",
        t.allocator,
        &maybe_err,
    ));

    var err = maybe_err.?;
    defer err.deinit(t.allocator);
    try t.expectEqualStrings("invalid-config", err.code);

    const expected_suffix = try path.join(t.allocator, &.{ "config-empty", "zlint.json" });
    defer t.allocator.free(expected_suffix);
    try t.expect(mem.endsWith(u8, err.source_name.?, expected_suffix));
}

test "applyRuleSeverityOverrides applies targets in command-line order" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var diagnostic: ?Error = null;
    defer if (diagnostic) |*e| e.deinit(t.allocator);

    var managed = lint.Config.default.intoManaged(&arena, null);
    const overrides = [_]Options.SeverityOverride{
        .{ .severity = .off, .target = "correctness" },
        .{ .severity = .warning, .target = "no-unresolved" },
    };
    try applyRuleSeverityOverrides(&managed, &overrides, t.allocator, &diagnostic);

    try t.expectEqual(.warning, managed.config.rules.rules.no_unresolved.severity);
    try t.expectEqual(.off, managed.config.rules.rules.unused_decls.severity);

    var reversed = lint.Config.default.intoManaged(&arena, null);
    const reverse_overrides = [_]Options.SeverityOverride{
        .{ .severity = .warning, .target = "no-unresolved" },
        .{ .severity = .off, .target = "correctness" },
    };
    try applyRuleSeverityOverrides(&reversed, &reverse_overrides, t.allocator, &diagnostic);

    try t.expectEqual(.off, reversed.config.rules.rules.no_unresolved.severity);
}

test "applyRuleSeverityOverrides all excludes nursery rules" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var diagnostic: ?Error = null;
    defer if (diagnostic) |*e| e.deinit(t.allocator);

    var managed = lint.Config.default.intoManaged(&arena, null);
    managed.config.rules.rules.returned_stack_reference.severity = .warning;

    const overrides = [_]Options.SeverityOverride{
        .{ .severity = .err, .target = "all" },
    };
    try applyRuleSeverityOverrides(&managed, &overrides, t.allocator, &diagnostic);

    try t.expectEqual(.err, managed.config.rules.rules.no_unresolved.severity);
    try t.expectEqual(.err, managed.config.rules.rules.line_length.severity);
    try t.expectEqual(.warning, managed.config.rules.rules.returned_stack_reference.severity);
}

test "applyRuleSeverityOverrides re-enabled rules keep their configured options" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "zlint.json",
        .data =
        \\{ "rules": { "unsafe-undefined": ["error", { "allow_arrays": false }] } }
        ,
    });
    const config_file = try tmp.dir.openFile(t.io, "zlint.json", .{ .mode = .read_only });
    defer config_file.close(t.io);
    const config_path = try tmp.dir.realPathFileAlloc(t.io, "zlint.json", t.allocator);
    defer t.allocator.free(config_path);

    var diagnostic: ?Error = null;
    defer if (diagnostic) |*e| e.deinit(t.allocator);
    var managed = try parseConfigFile(&arena, t.io, t.allocator, config_path, config_file, &diagnostic);
    try t.expectEqual(.err, managed.config.rules.rules.unsafe_undefined.severity);

    const overrides = [_]Options.SeverityOverride{
        .{ .severity = .off, .target = "restriction" },
        .{ .severity = .warning, .target = "unsafe-undefined" },
    };
    try applyRuleSeverityOverrides(&managed, &overrides, t.allocator, &diagnostic);

    try t.expectEqual(.off, managed.config.rules.rules.no_print.severity);
    try t.expectEqual(.warning, managed.config.rules.rules.unsafe_undefined.severity);

    const actual: *UnsafeUndefined = @ptrCast(@alignCast(managed.config.rules.rules.unsafe_undefined.rule_impl));
    try t.expect(!actual.allow_arrays);
}

test "applyRuleSeverityOverrides rejects unknown targets" {
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    var diagnostic: ?Error = null;
    var managed = lint.Config.default.intoManaged(&arena, null);
    const overrides = [_]Options.SeverityOverride{
        .{ .severity = .warning, .target = "not-a-rule" },
    };

    try t.expectError(
        error.UnknownRuleOrCategory,
        applyRuleSeverityOverrides(&managed, &overrides, t.allocator, &diagnostic),
    );

    var err = diagnostic.?;
    defer err.deinit(t.allocator);
    try t.expectEqualStrings("invalid-rule-target", err.code);
    try t.expect(mem.indexOf(u8, err.message.borrow(), "Unknown rule or category 'not-a-rule'") != null);
    try t.expect(mem.indexOf(u8, err.message.borrow(), "--warn") != null);
}
