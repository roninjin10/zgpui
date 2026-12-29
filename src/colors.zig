//! Reference GPUI colors for the system appearance and app-wide overrides.
const std = @import("std");
const color = @import("color.zig");
const Rgba = color.Rgba;
const rgb = color.rgb;

pub const DefaultAppearance = enum {
    light,
    dark,

    /// Vibrancy affects window compositing but shares its base color palette.
    pub fn from(appearance: anytype) DefaultAppearance {
        return switch (appearance) {
            .light, .vibrant_light => .light,
            .dark, .vibrant_dark => .dark,
        };
    }

    pub fn palette(self: DefaultAppearance) Colors {
        return switch (self) {
            .light => Colors.light(),
            .dark => Colors.dark(),
        };
    }
};

/// Application defaults for styling base components. The empty initializer
/// selects the light palette.
pub const Colors = struct {
    text: Rgba = rgb(0x252525),
    selected_text: Rgba = rgb(0xffffff),
    background: Rgba = rgb(0xffffff),
    disabled: Rgba = rgb(0xb0b0b0),
    selected: Rgba = rgb(0x2a63d9),
    border: Rgba = rgb(0xd9d9d9),
    separator: Rgba = rgb(0xe6e6e6),
    container: Rgba = rgb(0xf4f5f5),

    pub fn forAppearance(window: anytype) Colors {
        return DefaultAppearance.from(window.appearance()).palette();
    }

    pub fn light() Colors {
        return .{};
    }

    pub fn dark() Colors {
        return .{
            .text = rgb(0xffffff),
            .selected_text = rgb(0xffffff),
            .disabled = rgb(0x565656),
            .selected = rgb(0x2457ca),
            .background = rgb(0x222222),
            .border = rgb(0x000000),
            .separator = rgb(0xd9d9d9),
            .container = rgb(0x262626),
        };
    }

    /// Borrow the application's current palette. Copy it by value to keep it
    /// beyond the lifetime of the global or across global replacement.
    pub fn getGlobal(cx: anytype) *const Colors {
        return &cx.global(GlobalColors).colors;
    }
};

/// Store one palette in the application's typed global registry.
pub const GlobalColors = struct {
    colors: Colors = .{},
};

/// Accessor suitable for exposing directly as an App method.
pub fn defaultColors(cx: anytype) *const Colors {
    return Colors.getGlobal(cx);
}

test "all light and dark colors match the GPUI palettes" {
    try std.testing.expectEqual(Colors{}, Colors.light());
    const light_values = [_]u32{ 0x252525, 0xffffff, 0xffffff, 0xb0b0b0, 0x2a63d9, 0xd9d9d9, 0xe6e6e6, 0xf4f5f5 };
    const dark_values = [_]u32{ 0xffffff, 0xffffff, 0x222222, 0x565656, 0x2457ca, 0x000000, 0xd9d9d9, 0x262626 };
    inline for (comptime std.meta.fieldNames(Colors), 0..) |field, i| {
        try std.testing.expectEqual(rgb(light_values[i]), @field(Colors.light(), field));
        try std.testing.expectEqual(rgb(dark_values[i]), @field(Colors.dark(), field));
    }
}

test "vibrant windows inherit the matching palette" {
    const Window = struct {
        const Appearance = enum { light, dark, vibrant_light, vibrant_dark };
        mode: Appearance,

        pub fn appearance(self: @This()) Appearance {
            return self.mode;
        }
    };
    for ([_]Window.Appearance{ .light, .vibrant_light, .dark, .vibrant_dark }, 0..) |mode, i| {
        const window = Window{ .mode = mode };
        try std.testing.expectEqual(if (i < 2) Colors.light() else Colors.dark(), Colors.forAppearance(&window));
    }
}

test "default colors borrow the current global" {
    const App = struct {
        palette: GlobalColors = .{},

        pub fn global(self: *const @This(), comptime T: type) *const T {
            return &self.palette;
        }
    };
    var app: App = .{};
    try std.testing.expect(defaultColors(&app) == &app.palette.colors);
    app.palette.colors = Colors.dark();
    try std.testing.expectEqual(Colors.dark(), Colors.getGlobal(&app).*);
}
