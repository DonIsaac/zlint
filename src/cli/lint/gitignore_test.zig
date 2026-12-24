const std = @import("std");
const lint = @import("zlint").lint;
const gitignore = @import("gitignore.zig");
const testing = @import("../../io/testing.zig");

const Dir = std.Io.Dir;
const ArenaAllocator = std.heap.ArenaAllocator;
const t = std.testing;
const is_windows = @import("builtin").os.tag == .windows;

test "readGitignore does not fall back to cwd for a discovered config" {
    const cwd = Dir.cwd();

    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    const config_path = try cwd.realPathFileAlloc(t.io, "test/fixtures/config/zlint.json", arena.allocator());
    // start with no patterns so anything present afterwards came from a `.gitignore`
    const base: lint.Config = .{ .ignore = .empty };
    var config = base.intoManaged(&arena, config_path);

    try gitignore.readGitignore(&config, t.io, cwd, .beside_config);
    try t.expectEqual(0, config.config.ignore.patterns.len);
}

fn readGitignoreIn(tmp: *std.testing.TmpDir, arena: *ArenaAllocator) !lint.Config.Managed {
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator());
    const config_path = try std.fs.path.join(arena.allocator(), &.{ dir, "zlint.json" });
    const base: lint.Config = .{ .ignore = .empty };
    var config = base.intoManaged(arena, config_path);
    try gitignore.readGitignore(&config, t.io, tmp.dir, .beside_config);
    return config;
}

test "readGitignore reads a regular .gitignore" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".gitignore", .data = "build\nzig-out/\n" });

    const config = try readGitignoreIn(&tmp, &arena);
    try t.expectEqual(3, config.config.ignore.patterns.len);
}

test "readGitignore ignores an oversized .gitignore" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    const big = try t.allocator.alloc(u8, gitignore.max_gitignore_size + 1);
    defer t.allocator.free(big);
    @memset(big, 'a');
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".gitignore", .data = big });

    const config = try readGitignoreIn(&tmp, &arena);
    try t.expectEqual(0, config.config.ignore.patterns.len);
}

test "readGitignore skips a FIFO .gitignore without hanging" {
    if (is_windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    const fifo = try testing.makeFifo(t.allocator, t.io, tmp.dir, ".gitignore");
    t.allocator.free(fifo);

    const config = try readGitignoreIn(&tmp, &arena);
    try t.expectEqual(0, config.config.ignore.patterns.len);
}

test "readGitignore skips a character device .gitignore" {
    if (is_windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try tmp.dir.symLink(t.io, "/dev/zero", ".gitignore", .{});

    const config = try readGitignoreIn(&tmp, &arena);
    try t.expectEqual(0, config.config.ignore.patterns.len);
}
