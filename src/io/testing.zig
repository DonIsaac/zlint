//! Helpers for tests that touch the filesystem.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Create a FIFO named `name` in `dir` and return its absolute path. Std has no `mkfifo`.
pub fn makeFifo(allocator: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const dir_path = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir_path);
    const fifo_path = try std.fs.path.join(allocator, &.{ dir_path, name });
    errdefer allocator.free(fifo_path);

    const result = try std.process.run(allocator, io, .{ .argv = &.{ "mkfifo", fifo_path } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.MkfifoFailed;
    return fifo_path;
}
