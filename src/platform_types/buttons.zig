//! Zig rewrite under Apache-2.0 of titlebar button layouts in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const unicode = @import("../keymap/unicode.zig");
const Writer = std.Io.Writer;
const testing = std.testing;

pub const WindowButton = enum {
    minimize,
    maximize,
    close,

    /// Stable element ID, also used by the GNOME layout grammar.
    pub fn id(self: WindowButton) []const u8 {
        return @tagName(self);
    }
};

pub const MAX_BUTTONS_PER_SIDE: usize = 3;

pub const WindowButtonLayout = struct {
    pub const Side = [MAX_BUTTONS_PER_SIDE]?WindowButton;
    left: Side = @splat(null),
    right: Side = @splat(null),

    pub fn linuxDefault() WindowButtonLayout {
        return .{ .right = .{ .minimize, .maximize, .close } };
    }

    fn sides(input: []const u8) [2][]const u8 {
        const split = std.mem.findScalar(u8, input, ':') orelse return .{ "", input };
        return .{ input[0..split], input[split + 1 ..] };
    }

    fn trim(name: []const u8) []const u8 {
        var rest = name;
        _ = unicode.consumeWhile(&rest, unicode.isWhitespace);
        var it = std.unicode.Utf8View.initUnchecked(rest).iterator();
        var end: usize = 0;
        while (it.nextCodepoint()) |cp| if (!unicode.isWhitespace(cp)) {
            end = it.i;
        };
        return rest[0..end];
    }

    fn ignored(name: []const u8) bool {
        if (name.len == 0) return true;
        for ([_][]const u8{ "appmenu", "menu", "icon", "spacer" }) |known| {
            if (std.mem.eql(u8, name, known)) return true;
        }
        return false;
    }

    /// Parse without allocating. An omitted colon implies a right-only
    /// layout. The first occurrence wins across both sides. Unknown names
    /// are tolerated if at least one drawable button is present.
    pub fn parse(input: []const u8) error{ InvalidUtf8, NoValidButtons }!WindowButtonLayout {
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        var result: WindowButtonLayout = .{};
        var seen = std.EnumSet(WindowButton).empty;
        var unknown = false;
        for (sides(input), [_]*Side{ &result.left, &result.right }) |side, out| {
            var names = std.mem.splitScalar(u8, side, ',');
            var count: usize = 0;
            while (names.next()) |raw| {
                const name = trim(raw);
                const button = std.meta.stringToEnum(WindowButton, name) orelse {
                    if (!ignored(name)) unknown = true;
                    continue;
                };
                if (seen.contains(button)) continue;
                seen.insert(button);
                out[count] = button;
                count += 1;
            }
        }
        if (unknown and seen.count() == 0) return error.NoValidButtons;
        return result;
    }

    /// Reproduce the upstream diagnostic on demand without retaining
    /// allocations in the parser. Pass the input that failed validation.
    pub fn writeParseError(input: []const u8, writer: *Writer) Writer.Error!void {
        if (!std.unicode.utf8ValidateSlice(input)) return writer.writeAll("invalid UTF-8 in button layout");
        try writer.writeAll("button layout string ");
        try @import("../arc_cow.zig").writeDebugString(writer, input);
        try writer.writeAll(" contains no valid buttons (unrecognized: ");
        var first = true;
        for (sides(input)) |side| {
            var names = std.mem.splitScalar(u8, side, ',');
            while (names.next()) |raw| {
                const name = trim(raw);
                if (ignored(name) or std.meta.stringToEnum(WindowButton, name) != null) continue;
                if (!first) try writer.writeAll(", ");
                try writer.writeAll(name);
                first = false;
            }
        }
        try writer.writeByte(')');
    }

    /// Canonical GNOME form, omitting empty slots on each side.
    pub fn format(self: WindowButtonLayout, writer: *Writer) Writer.Error!void {
        for ([_]Side{ self.left, self.right }, 0..) |side, index| {
            if (index != 0) try writer.writeByte(':');
            var first = true;
            for (side) |slot| if (slot) |button| {
                if (!first) try writer.writeByte(',');
                try writer.writeAll(button.id());
                first = false;
            };
        }
    }
};

test "GNOME layouts, defaults, Unicode trimming, unsupported names and duplicate suppression" {
    const Layout = WindowButtonLayout;
    const standard = try Layout.parse("close,minimize:maximize");
    try testing.expectEqual(Layout.Side{ .close, .minimize, null }, standard.left);
    try testing.expectEqual(Layout.Side{ .maximize, null, null }, standard.right);
    try testing.expectEqual(Layout.linuxDefault(), try Layout.parse("minimize,maximize,close"));
    const cases = [_][2][]const u8{
        .{ "", ":" },                                                    .{ ":", ":" },                                                         .{ "close", ":close" },
        .{ "appmenu:", ":" },                                            .{ "menu:spacer", ":" },                                               .{ "icon:appmenu", ":" },
        .{ "appmenu:close", ":close" },                                  .{ "close:maximize", "close:maximize" },                               .{ " close , minimize : maximize ", "close,minimize:maximize" },
        .{ "\u{3000}close\u{a0},,\t:\nmaximize, ", "close:maximize" },   .{ "close,invalid,minimize:maximize,foo", "close,minimize:maximize" }, .{ "close,close,minimize", ":close,minimize" },
        .{ "close:maximize,close,minimize", "close:maximize,minimize" }, .{ "close:minimize:maximize", "close:" },                              .{ "minimize,maximize,close:", "minimize,maximize,close:" },
        .{ "close,minimize,maximize:", "close,minimize,maximize:" },     .{ "close:minimize,maximize", "close:minimize,maximize" },
    };
    for (cases) |case| {
        const layout = try Layout.parse(case[0]);
        var buffer: [64]u8 = undefined;
        const canonical = try std.fmt.bufPrint(&buffer, "{f}", .{layout});
        try testing.expectEqualStrings(case[1], canonical);
        try testing.expectEqual(layout, try Layout.parse(canonical));
    }
    for ([_][]const u8{ "asdfghjkl", "Close", "icon, foo:spacer", "::" }) |input| {
        try testing.expectError(error.NoValidButtons, Layout.parse(input));
    }
    try testing.expectError(error.InvalidUtf8, Layout.parse("\xff:close"));
    var buffer: [150]u8 = undefined;
    var writer = Writer.fixed(&buffer);
    try Layout.writeParseError("x,menu: y, x", &writer);
    try testing.expectEqualStrings("button layout string \"x,menu: y, x\" contains no valid buttons (unrecognized: x, y, x)", writer.buffered());
}

test "randomized layouts preserve order, first occurrence and canonical round trips" {
    var rng = std.Random.DefaultPrng.init(0x5b4f_0322);
    const random = rng.random();
    const tokens = [_][]const u8{ "minimize", "maximize", "close", "icon", "spacer", "", "menu", "?" };
    for (0..1000) |_| {
        var buffer: [512]u8 = undefined;
        var writer = Writer.fixed(&buffer);
        var expected: WindowButtonLayout = .{};
        var used: [3]bool = @splat(false);
        var unknown = false;
        for ([_]*WindowButtonLayout.Side{ &expected.left, &expected.right }, 0..) |slots, side| {
            if (side != 0) try writer.writeByte(':');
            var n: usize = 0;
            for (0..random.uintLessThan(usize, 20)) |i| {
                if (i != 0) try writer.writeByte(',');
                const token = random.uintLessThan(usize, tokens.len);
                try writer.print(" {s} ", .{tokens[token]});
                if (token == 7) unknown = true;
                if (token < 3 and !used[token]) {
                    slots[n] = @fromBackingInt(@intCast(token));
                    used[token] = true;
                    n += 1;
                }
            }
        }
        const parsed = WindowButtonLayout.parse(writer.buffered());
        if (unknown and !used[0] and !used[1] and !used[2]) {
            try testing.expectError(error.NoValidButtons, parsed);
            continue;
        }
        try testing.expectEqual(expected, try parsed);
        const canonical = try std.fmt.bufPrint(&buffer, "{f}", .{try parsed});
        try testing.expectEqual(expected, try WindowButtonLayout.parse(canonical));
    }
}
