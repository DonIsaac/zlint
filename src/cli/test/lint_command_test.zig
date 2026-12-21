//! Tests for the lint command, written from the user's point of view.
//!
//! Most of these check which files get linted. Each one builds a small project
//! in a temp directory and compares the files zlint picks to an expected list.
//! Nothing gets parsed, so the files can be empty. The tests at the bottom run
//! the full command and check its output.
//!
//! Tests describe the documented behavior (see
//! `apps/site/docs/configuration/ignore.md` and `zlint.schema.json`), not
//! necessarily what zlint does today. Known gaps are wrapped in `todo()`.

const std = @import("std");
const Config = @import("zlint").lint.Config;
const Rule = @import("zlint").rule.Rule;
const walk = @import("../../io/Walker.zig");
const Options = @import("../Options.zig");
const gitignore = @import("../lint/gitignore.zig");
const FileFilter = @import("../lint/visitor.zig").FileFilter;
const lint_command = @import("../lint_command.zig");
const Fixture = @import("Fixture.zig");

const RulesConfig = Config.RulesConfig;
const t = std.testing;
const Allocator = std.mem.Allocator;

/// Marks a known bug. The test is skipped while it fails, and fails once it
/// passes so you remember to remove the `todo()`.
fn todo(comptime why: []const u8, result: anyerror!void) !void {
    result catch |e| switch (e) {
        error.TestExpectedEqual => return error.SkipZigTest,
        // any other error is a real failure
        else => return e,
    };
    std.debug.print("\nthis passes now; drop the todo(): {s}\n", .{why});
    return error.TodoIsFixed;
}

/// A project on disk, and the command line zlint is run with.
const Project = struct {
    files: []const Fixture.File,
    /// The `ignore` array in `zlint.json`.
    ignore: []const []const u8 = &.{},
    /// Paths passed on the command line. Empty means the whole project.
    args: []const []const u8 = &.{},
};

/// Checks that zlint lints exactly the files in `expected`, in any order.
/// Paths are relative to the project root.
fn expectLints(project: Project, expected: []const []const u8) !void {
    var fixture = try Fixture.new(t.io, project.files);
    defer fixture.deinit();

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    // Only look for a .gitignore if the project has one. That search walks up
    // from the project root, and projects live inside this repo's .zig-cache,
    // so it would otherwise find zlint's own .gitignore.
    var ignore = project.ignore;
    if (hasGitignore(project.files)) {
        var config = Config.default.intoManaged(&arena, null);
        config.config.ignore = .new(project.ignore);
        try gitignore.readGitignore(&config, t.io, fixture.root(), .nearest_from_root);
        ignore = config.config.ignore.patterns;
    }

    const found = try collectLintTargets(
        t.allocator,
        t.io,
        fixture.root(),
        project.args,
        ignore,
    );
    defer {
        for (found) |f| t.allocator.free(f);
        t.allocator.free(found);
    }

    try expectSameFiles(expected, found);
}

fn hasGitignore(files: []const Fixture.File) bool {
    for (files) |f| if (std.mem.eql(u8, f.path, ".gitignore")) return true;
    return false;
}

/// Records the files that would be linted, without linting them.
const ListSink = struct {
    allocator: Allocator,
    files: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn accept(self: *ListSink, filepath: []u8) void {
        self.files.append(self.allocator, filepath) catch @panic("OOM");
    }
};

/// Returns the files zlint would lint if run from `root` with `targets` on the
/// command line. Paths are relative to `root`, and the caller owns them.
///
/// Uses the same rules as `lintTargets` in `lint_command.zig`, but needs no
/// `LintService` and doesn't depend on the process's cwd.
fn collectLintTargets(
    alloc: Allocator,
    io: std.Io,
    root: std.Io.Dir,
    targets: []const []const u8,
    exclude: []const []const u8,
) ![][]u8 {
    const Filter = FileFilter(ListSink);

    var sink = ListSink{ .allocator = alloc };
    errdefer {
        for (sink.files.items) |f| alloc.free(f);
        sink.files.deinit(alloc);
    }

    var visitor: Filter = .{
        .sink = &sink,
        .allocator = alloc,
        .exclude = .new(exclude),
    };

    if (targets.len == 0 or (targets.len == 1 and std.mem.eql(u8, targets[0], "."))) {
        var walker = try walk.Walker(Filter).initAtDir(alloc, io, .{ .dir = root }, &visitor);
        defer walker.deinit();
        try walker.walk();
        return sink.files.toOwnedSlice(alloc);
    }

    var walker = try walk.Walker(Filter).init(alloc, io, &visitor);
    defer walker.deinit();
    for (targets) |target| {
        if (target.len == 0) continue;

        const prefix = lint_command.normalizeTarget(target);

        if (std.mem.endsWith(u8, prefix, ".zig")) {
            sink.accept(try alloc.dupe(u8, prefix));
            continue;
        }

        var dir = root.openDir(io, target, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        try walker.reset(.{ .dir = dir, .prefix = prefix });
        try walker.walk();
    }

    return sink.files.toOwnedSlice(alloc);
}

fn expectSameFiles(expected: []const []const u8, found: [][]u8) !void {
    // Walk order and path separators vary by platform. Neither changes which
    // files match, since globs treat `/` and `\\` the same.
    for (found) |f| std.mem.replaceScalar(u8, f, std.fs.path.sep, '/');
    std.mem.sort([]u8, found, {}, lessThan([]u8));

    const want = try t.allocator.dupe([]const u8, expected);
    defer t.allocator.free(want);
    std.mem.sort([]const u8, want, {}, lessThan([]const u8));

    same: {
        if (want.len != found.len) break :same;
        for (want, found) |w, f| {
            if (!std.mem.eql(u8, w, f)) break :same;
        }
        return;
    }

    std.debug.print("\nexpected these files to be linted:\n", .{});
    for (want) |f| std.debug.print("  {s}\n", .{f});
    std.debug.print("but zlint linted:\n", .{});
    for (found) |f| std.debug.print("  {s}\n", .{f});
    return error.TestExpectedEqual;
}

fn lessThan(comptime S: type) fn (void, S, S) bool {
    return struct {
        fn cmp(_: void, a: S, b: S) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.cmp;
}

// =============================================================================
// A project with no configuration
// =============================================================================

test "lints every zig file in the project" {
    try expectLints(.{ .files = &.{
        .{ .path = "build.zig" },
        .{ .path = "src/main.zig" },
        .{ .path = "src/nested/deep.zig" },
    } }, &.{ "build.zig", "src/main.zig", "src/nested/deep.zig" });
}

test "does not lint files that aren't zig source" {
    try expectLints(.{ .files = &.{
        .{ .path = "src/main.zig" },
        .{ .path = "build.zig.zon" },
        .{ .path = "README.md" },
        .{ .path = "LICENSE" },
    } }, &.{"src/main.zig"});
}

test "never lints vendor or zig-out" {
    try expectLints(.{ .files = &.{
        .{ .path = "src/main.zig" },
        .{ .path = "vendor/dep.zig" },
        .{ .path = "zig-out/bin/gen.zig" },
    } }, &.{"src/main.zig"});
}

test "never lints hidden directories" {
    try expectLints(.{ .files = &.{
        .{ .path = "src/main.zig" },
        .{ .path = ".zig-cache/o/tmp.zig" },
        .{ .path = ".git/hooks/thing.zig" },
    } }, &.{"src/main.zig"});
}

test "never lints a vendor directory nested inside the project" {
    try expectLints(.{ .files = &.{
        .{ .path = "src/main.zig" },
        .{ .path = "tools/vendor/dep.zig" },
    } }, &.{"src/main.zig"});
}

// =============================================================================
// `ignore` in zlint.json
// =============================================================================

test "ignore skips a directory named directly" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "examples/demo.zig" } },
        .ignore = &.{"**/examples/**"},
    }, &.{"src/main.zig"});
}

// The example given in apps/site/docs/configuration/ignore.md.
test "ignore accepts glob patterns" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/test/helper.zig" },
            .{ .path = "src/test/deep/other.zig" },
        },
        .ignore = &.{"src/test/**"},
    }, &.{"src/main.zig"});
}

test "ignore matches a file pattern at any depth" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/proto.gen.zig" },
            .{ .path = "src/deep/other.gen.zig" },
        },
        .ignore = &.{"**/*.gen.zig"},
    }, &.{"src/main.zig"});
}

test "ignore matches a directory at any depth" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/generated/proto.zig" },
            .{ .path = "lib/generated/other.zig" },
        },
        .ignore = &.{"**/generated/**"},
    }, &.{"src/main.zig"});
}

test "ignore does not skip sibling directories that share a prefix" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "srcgen/tool.zig" } },
        .ignore = &.{"src/**"},
    }, &.{"srcgen/tool.zig"});
}

// =============================================================================
// .gitignore
//
// zlint copies .gitignore entries into `ignore` and matches them as globs.
// These tests check that each kind of gitignore entry still works after that.
// =============================================================================

test "respects a plain directory name in gitignore" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "build\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "build/gen.zig" },
    } }, &.{"src/main.zig"});
}

test "ignores comments and blank lines in gitignore" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "# a comment\n\n   \nbuild\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "build/gen.zig" },
    } }, &.{"src/main.zig"});
}

test "respects gitignore directory entries written with a trailing slash" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "build/\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "build/gen.zig" },
    } }, &.{"src/main.zig"});
}

test "respects gitignore patterns at any depth" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "*.gen.zig\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "root.gen.zig" },
        .{ .path = "src/deep/proto.gen.zig" },
    } }, &.{"src/main.zig"});
}

test "respects gitignore entries for a directory nested in the project" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "node_modules\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "node_modules/a.zig" },
        .{ .path = "tools/node_modules/b.zig" },
    } }, &.{"src/main.zig"});
}

test "a negated entry does not resurrect an ignored directory" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "build\n!src/keep.zig\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "src/keep.zig" },
        .{ .path = "build/gen.zig" },
    } }, &.{ "src/keep.zig", "src/main.zig" });
}

// git can't re-include a file inside an ignored directory, but zlint can.
test "a negation reaching into an ignored directory re-includes only what it names" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "build\n!gen.zig\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "build/gen.zig" },
        .{ .path = "build/other.zig" },
    } }, &.{ "build/gen.zig", "src/main.zig" });
}

test "respects root-anchored gitignore entries" {
    try expectLints(.{ .files = &.{
        .{ .path = ".gitignore", .contents = "/dist\n" },
        .{ .path = "src/main.zig" },
        .{ .path = "dist/out.zig" },
        .{ .path = "src/dist/keep.zig" },
    } }, &.{ "src/dist/keep.zig", "src/main.zig" });
}

// =============================================================================
// Paths passed on the command line
//
// These paths are files or directories, not globs. A path ending in `.zig` is
// linted directly. Anything else is walked as a directory.
// =============================================================================

test "lints only the file named on the command line" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "src/other.zig" } },
        .args = &.{"src/main.zig"},
    }, &.{"src/main.zig"});
}

test "lints every file named on the command line" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/other.zig" },
            .{ .path = "src/third.zig" },
        },
        .args = &.{ "src/main.zig", "src/third.zig" },
    }, &.{ "src/main.zig", "src/third.zig" });
}

test "lints a directory named on the command line" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/deep/other.zig" },
            .{ .path = "test/helper.zig" },
        },
        .args = &.{"src"},
    }, &.{ "src/deep/other.zig", "src/main.zig" });
}

test "lints a directory named with a trailing slash" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "test/helper.zig" } },
        .args = &.{"src/"},
    }, &.{"src/main.zig"});
}

test "mixes files and directories named on the command line" {
    try expectLints(.{
        .files = &.{
            .{ .path = "build.zig" },
            .{ .path = "src/main.zig" },
            .{ .path = "test/helper.zig" },
        },
        .args = &.{ "build.zig", "test" },
    }, &.{ "build.zig", "test/helper.zig" });
}

test "lints nothing when a named directory does not exist" {
    try expectLints(.{
        .files = &.{.{ .path = "src/main.zig" }},
        .args = &.{"nope"},
    }, &.{});
}

// `.` is the whole project, same as passing nothing at all.
test "lints the whole project when the only path named is dot" {
    try expectLints(.{
        .files = &.{ .{ .path = "build.zig" }, .{ .path = "src/main.zig" } },
        .args = &.{"."},
    }, &.{ "build.zig", "src/main.zig" });
}

test "lints a file named with a leading ./" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "src/other.zig" } },
        .args = &.{"./src/main.zig"},
    }, &.{"src/main.zig"});
}

test "ignore applies to a directory named with a leading ./" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/generated/proto.zig" },
        },
        .ignore = &.{"src/generated/**"},
        .args = &.{"./src"},
    }, &.{"src/main.zig"});
}

test "ignore applies when the whole project is named as ./" {
    try expectLints(.{
        .files = &.{
            .{ .path = "build.zig" },
            .{ .path = "src/generated/proto.zig" },
        },
        .ignore = &.{"src/generated/**"},
        .args = &.{"./"},
    }, &.{"build.zig"});
}

test "ignore applies to a directory named with a trailing slash" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/generated/proto.zig" },
        },
        .ignore = &.{"src/generated/**"},
        .args = &.{"src/"},
    }, &.{"src/main.zig"});
}

test "collapses repeated ./ segments at the front of a target" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "test/helper.zig" } },
        .args = &.{".//./src"},
    }, &.{"src/main.zig"});
}

test "lints a file named on the command line even when it is ignored" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "generated/proto.zig" } },
        .ignore = &.{"generated/**"},
        .args = &.{"generated/proto.zig"},
    }, &.{"generated/proto.zig"});
}

// Naming a directory doesn't name the files in it, so `ignore` still applies.
test "ignore still applies inside a directory named on the command line" {
    try expectLints(.{
        .files = &.{
            .{ .path = "src/main.zig" },
            .{ .path = "src/generated/proto.zig" },
        },
        .ignore = &.{"**/generated/**"},
        .args = &.{"src"},
    }, &.{"src/main.zig"});
}

test "a directory named on the command line does not resurrect vendor" {
    try expectLints(.{
        .files = &.{ .{ .path = "src/main.zig" }, .{ .path = "src/vendor/dep.zig" } },
        .args = &.{"src"},
    }, &.{"src/main.zig"});
}

// =============================================================================
// Running the lint command
//
// These run the full command and check its JSON output.
// =============================================================================

test "invalid config diagnostic is written at the output file's current offset" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(t.io, .{ .sub_path = "zlint.json", .data = "{" });
    const config = try tmp.dir.realPathFileAlloc(t.io, "zlint.json", t.allocator);
    defer t.allocator.free(config);

    const marker = "existing output\n";
    {
        const output = try tmp.dir.createFile(t.io, "output", .{});
        defer output.close(t.io);
        try output.writeStreamingAll(t.io, marker);
        try t.expectEqual(@as(u8, 1), try lint_command.lintToFile(t.allocator, t.io, .empty, .{
            .config = config,
            .format = .json,
        }, output));
    }

    const actual = try tmp.dir.readFileAlloc(t.io, "output", t.allocator, .limited(4096));
    defer t.allocator.free(actual);
    try t.expect(std.mem.startsWith(u8, actual, marker));
    try t.expect(std.mem.indexOf(u8, actual[marker.len..], "\"code\":\"invalid-config\"") != null);
}

const OverrideCase = struct {
    config: []const u8,
    source: []const u8,
    overrides: []const RulesConfig.Override,
    exit_code: u8,
    /// Text to look for in the output, and how many times each should appear.
    /// If empty, the output itself must be empty.
    expected: []const struct { []const u8, usize } = &.{},
};

/// Lints a single file using `case.config` as zlint.json, with
/// `case.overrides` passed as `-A`/`-W`/`-D` flags.
fn expectOverrides(case: OverrideCase) !void {
    var fixture = try Fixture.new(t.io, &.{
        .{ .path = "zlint.json", .contents = case.config },
        .{ .path = "a.zig", .contents = case.source },
    });
    defer fixture.deinit();
    const root = fixture.root();

    const config = try root.realPathFileAlloc(t.io, "zlint.json", t.allocator);
    defer t.allocator.free(config);
    const file = try root.realPathFileAlloc(t.io, "a.zig", t.allocator);
    defer t.allocator.free(file);

    var options: Options = .{ .config = config, .format = .json, .summary = false };
    try options.args.append(t.allocator, file);
    defer options.args.deinit(t.allocator);
    try options.severity_overrides.appendSlice(t.allocator, case.overrides);
    defer options.severity_overrides.deinit(t.allocator);

    {
        const output = try root.createFile(t.io, "output", .{});
        defer output.close(t.io);
        try t.expectEqual(case.exit_code, try lint_command.lintToFile(t.allocator, t.io, .empty, options, output));
    }

    const actual = try root.readFileAlloc(t.io, "output", t.allocator, .limited(1 << 16));
    defer t.allocator.free(actual);
    for (case.expected) |expected| {
        t.expectEqual(expected[1], std.mem.count(u8, actual, expected[0])) catch |e| {
            std.debug.print("^ occurrences of '{s}' in:\n{s}\n", .{ expected[0], actual });
            return e;
        };
    }
    if (case.expected.len == 0) try t.expectEqualStrings("", actual);
}

const line_length: RulesConfig.Target = .{ .rule = Rule.getIdFor("line-length").? };

/// A line of code exactly `len` columns wide. The declaration is `pub` so
/// that `line-length` is the only rule that can flag it.
fn lineOfLength(comptime len: usize) []const u8 {
    const prefix = "pub const a = \"";
    const suffix = "\";";
    const body: [len - prefix.len - suffix.len]u8 = @splat('x');
    return prefix ++ body ++ suffix ++ "\n";
}

const line_30 = lineOfLength(30);
const line_130 = lineOfLength(130);

test "severity overrides keep rule options" {
    try expectOverrides(.{
        .config =
        \\{ "rules": { "line-length": ["error", { "max_length": 20 }] } }
        ,
        .source = line_30,
        .overrides = &.{
            .{ .target = .all, .severity = .off },
            .{ .target = line_length, .severity = .warning },
        },
        // a 30-column line only gets flagged if max_length is still 20
        .exit_code = 0,
        .expected = &.{
            .{ "\"code\":\"line-length\"", 1 },
            .{ "\"level\":\"warn\"", 1 },
            .{ "\"level\":\"error\"", 0 },
        },
    });
}

test "-A all overrides configured and default severities" {
    try expectOverrides(.{
        .config =
        \\{ "rules": { "line-length": ["error", { "max_length": 20 }] } }
        ,
        .source = line_30 ++ "const b = undefined;\n",
        .overrides = &.{.{ .target = .all, .severity = .off }},
        .exit_code = 0,
    });
}

test "-D enables a rule that is off by default" {
    const overrides: []const RulesConfig.Override = &.{.{ .target = line_length, .severity = .err }};
    try expectOverrides(.{
        .config = "{}",
        .source = line_30,
        .overrides = overrides,
        .exit_code = 0,
    });
    try expectOverrides(.{
        .config = "{}",
        .source = line_130,
        .overrides = overrides,
        .exit_code = 1,
        .expected = &.{
            .{ "\"code\":\"line-length\"", 1 },
            .{ "\"level\":\"error\"", 1 },
        },
    });
}
