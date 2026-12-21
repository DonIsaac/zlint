//! Formats diagnostics in a such a way that they appear as annotations in
//! Github Actions.
//!
//! e.g.
//! ```
//! ::error file={name},line={line},endLine={endLine},title={title}::{message}
//! ```

const GithubFormatter = @This();

pub const meta: Meta = .{
    .report_statistics = false,
};

pub fn format(_: *GithubFormatter, w: *io.Writer, e: Error) FormatError!void {
    const level: []const u8 = switch (e.severity) {
        .err => "error",
        .warning => "warning",
        .notice => "notice",
        .off => @panic("disabled error passed to formatter"),
    };

    const primary: ?LabeledSpan = e.primaryLabel();

    const line, const col = blk: {
        if (primary) |p| {
            if (e.source) |source| {
                const loc = Location.fromSpan(source.deref().*, p.span);
                break :blk .{ loc.line, loc.column };
            }
        }
        break :blk .{ 1, 1 };
    };

    // TODO: endLine, endCol
    try w.print("::{s} file={f},line={d},col={d},title={f}::{f}\n", .{
        level,
        Escaped(.property){ .bytes = e.source_name orelse "<unknown>" },
        line,
        col,
        Escaped(.property){ .bytes = e.code },
        Escaped(.data){ .bytes = e.message.borrow() },
    });
}

/// Escapes a value the way `@actions/core` does for workflow commands.
fn Escaped(comptime kind: enum { data, property }) type {
    return struct {
        bytes: []const u8,

        const special = switch (kind) {
            .data => "%\r\n",
            .property => "%\r\n:,",
        };

        pub fn format(self: @This(), w: *io.Writer) io.Writer.Error!void {
            var rest = self.bytes;
            while (std.mem.indexOfAny(u8, rest, special)) |i| {
                try w.writeAll(rest[0..i]);
                try w.writeAll(switch (rest[i]) {
                    '%' => "%25",
                    '\r' => "%0D",
                    '\n' => "%0A",
                    ':' => "%3A",
                    ',' => "%2C",
                    else => unreachable,
                });
                rest = rest[i + 1 ..];
            }
            try w.writeAll(rest);
        }
    };
}

test GithubFormatter {
    const Cow = @import("util").Cow(false);
    const allocator = std.testing.allocator;
    const expectEqualStrings = std.testing.expectEqualStrings;

    var f = GithubFormatter{};
    var w = std.Io.Writer.Allocating.init(allocator);
    defer w.deinit();

    var err = Error.newStatic("Something happened");
    err.help = Cow.static("help pls");
    err.code = "code";
    err.source_name = "some/file.zig";

    try f.format(&w.writer, err);
    try expectEqualStrings("::error file=some/file.zig,line=1,col=1,title=code::Something happened\n", w.writer.buffered());

    w.clearRetainingCapacity();
    err.severity = .warning;
    try err.labels.append(allocator, .{
        .label = Cow.static("here it is"),
        .span = .{ .start = 5, .end = 10 },
    });
    defer err.labels.deinit(allocator);

    try f.format(&w.writer, err);
    try expectEqualStrings("::warning file=some/file.zig,line=1,col=1,title=code::Something happened\n", w.writer.buffered());

    w.clearRetainingCapacity();
    var src = try Error.ArcStr.init(
        allocator,
        try allocator.dupeSentinel(u8,
            \\
            \\foo bar baz bang
        , 0),
    );
    defer src.deinit();
    err.source = src;

    try f.format(&w.writer, err);
    try expectEqualStrings("::warning file=some/file.zig,line=2,col=5,title=code::Something happened\n", w.writer.buffered());
}

test Escaped {
    try expectEscaped(.property, "a\r\nb", "a%0D%0Ab");
    try expectEscaped(.property, "100%", "100%25");
    try expectEscaped(.property, "%0A", "%250A");
    try expectEscaped(.property, "a,b:c", "a%2Cb%3Ac");
    try expectEscaped(.property, "C:\\foo\\bar.zig", "C%3A\\foo\\bar.zig");
    try expectEscaped(.property, "", "");
    try expectEscaped(.data, "bad: thing,\nnext\r%0A", "bad: thing,%0Anext%0D%250A");
}

fn expectEscaped(comptime kind: anytype, input: []const u8, expected: []const u8) !void {
    const actual = try std.fmt.allocPrint(std.testing.allocator, "{f}", .{Escaped(kind){ .bytes = input }});
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "newline in file name produces a single line" {
    const allocator = std.testing.allocator;
    var w = std.Io.Writer.Allocating.init(allocator);
    defer w.deinit();

    var f = GithubFormatter{};
    var err = Error.newStatic("msg");
    err.code = "unsafe-undefined";
    err.source_name = "a\n::warning title=INJECTED::pwned\n.zig";
    try f.format(&w.writer, err);

    try std.testing.expectEqualStrings(
        "::error file=a%0A%3A%3Awarning title=INJECTED%3A%3Apwned%0A.zig,line=1,col=1,title=unsafe-undefined::msg\n",
        w.writer.buffered(),
    );
}

const std = @import("std");
const io = std.Io;
const formatter = @import("../formatter.zig");
const Meta = formatter.Meta;
const FormatError = formatter.FormatError;
const Error = @import("../../Error.zig");
const _span = @import("../../span.zig");
const LabeledSpan = _span.LabeledSpan;
const Location = _span.Location;
