const std = @import("std");
const ptrs = @import("smart-pointers");
const tokenizer = @import("Semantic/tokenizer.zig");
const Io = std.Io;

const Allocator = std.mem.Allocator;
const Arc = ptrs.Arc;

pub const ArcStr = Arc([:0]u8);

pub const Source = struct {
    // contents: Arc([]const u8),
    contents: ArcStr,
    pathname: ?[]const u8 = null,
    gpa: Allocator,

    /// Create a source from an opened file. This file must be opened with at least read permissions.
    ///
    /// Always closes `file`. Takes ownership of `pathname` on success.
    pub fn init(gpa: Allocator, io: Io, file: Io.File, pathname: ?[]const u8) !Source {
        defer file.close(io);
        const meta = try file.stat(io);
        if (meta.size > tokenizer.max_source_len) return error.FileTooBig;
        const contents = try gpa.allocSentinel(u8, meta.size, 0);
        errdefer gpa.free(contents);
        var reader = file.reader(io, &.{});
        reader.interface.readSliceAll(contents) catch |e| switch (e) {
            error.EndOfStream => return error.UnexpectedEndOfFile,
            error.ReadFailed => return reader.err orelse error.InputOutput,
        };
        return Source{
            .contents = try ArcStr.init(gpa, contents),
            .pathname = pathname,
            .gpa = gpa,
        };
    }
    /// Create a source file directly from a string. Takes ownership of both
    /// `contents` and `pathname`.
    ///
    /// Primarily used for testing.
    pub fn fromString(gpa: Allocator, contents: [:0]u8, pathname: ?[]const u8) Allocator.Error!Source {
        const contents_arc = try ArcStr.init(gpa, contents);
        return Source{
            .contents = contents_arc,
            .pathname = pathname,
            .gpa = gpa,
        };
    }

    pub inline fn text(self: *const Source) [:0]const u8 {
        return self.contents.deref().*;
    }

    pub fn deinit(self: *Source) void {
        self.contents.deinit();
        if (self.pathname) |p| self.gpa.free(p);
        self.* = undefined;
    }
};
