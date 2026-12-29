//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/window_appearance.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const native = @import("native.zig");
const Object = native.Object;
const send = native.send;
const WindowAppearance = @import("../platform_types.zig").WindowAppearance;

extern const NSAppearanceNameAqua: Object;
extern const NSAppearanceNameDarkAqua: Object;
extern const NSAppearanceNameVibrantLight: Object;
extern const NSAppearanceNameVibrantDark: Object;
extern const NSAppearanceNameAccessibilityHighContrastAqua: Object;
extern const NSAppearanceNameAccessibilityHighContrastDarkAqua: Object;
extern const NSAppearanceNameAccessibilityHighContrastVibrantLight: Object;
extern const NSAppearanceNameAccessibilityHighContrastVibrantDark: Object;

const Name = struct { regular: Object, contrast: Object, value: WindowAppearance };

fn names() [4]Name {
    return .{
        .{ .regular = NSAppearanceNameVibrantLight, .contrast = NSAppearanceNameAccessibilityHighContrastVibrantLight, .value = .vibrant_light },
        .{ .regular = NSAppearanceNameVibrantDark, .contrast = NSAppearanceNameAccessibilityHighContrastVibrantDark, .value = .vibrant_dark },
        .{ .regular = NSAppearanceNameAqua, .contrast = NSAppearanceNameAccessibilityHighContrastAqua, .value = .light },
        .{ .regular = NSAppearanceNameDarkAqua, .contrast = NSAppearanceNameAccessibilityHighContrastDarkAqua, .value = .dark },
    };
}

fn fromName(name: Object) ?WindowAppearance {
    for (names()) |pair| {
        if (send(native.Bool, name, "isEqualToString:", .{pair.regular}) != native.boolean(false) or
            send(native.Bool, name, "isEqualToString:", .{pair.contrast}) != native.boolean(false)) return pair.value;
    }
    return null;
}

const NativeAppearance = struct {
    object: Object,

    fn name(self: NativeAppearance) ?Object {
        return send(?Object, self.object, "name", .{});
    }
    fn bestMatch(self: NativeAppearance) ?Object {
        const choices = [_]Object{ NSAppearanceNameAqua, NSAppearanceNameDarkAqua };
        const list = send(Object, native.class("NSArray"), "arrayWithObjects:count:", .{ &choices, @as(usize, choices.len) });
        return send(?Object, self.object, "bestMatchFromAppearancesWithNames:", .{list});
    }
};

fn classify(appearance: anytype) WindowAppearance {
    const name = appearance.name() orelse return .light;
    if (fromName(name)) |known| return known;
    const best = appearance.bestMatch() orelse return .light;
    return fromName(best) orelse .light;
}

/// Read a borrowed NSAppearance. Custom appearances choose their closest
/// Aqua variant. A missing appearance or missing name defaults to light.
pub fn windowAppearanceFromNative(appearance: ?Object) WindowAppearance {
    const pool = native.Pool.init();
    defer pool.deinit();
    return classify(NativeAppearance{ .object = appearance orelse return .light });
}

test "Apple display appearance retains vibrancy and polarity with Increase Contrast" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const expect = std.testing.expectEqual;
    try expect(WindowAppearance.light, windowAppearanceFromNative(null));
    for (names()) |pair| {
        for ([_]Object{ pair.regular, pair.contrast }) |name| {
            try expect(pair.value, fromName(name).?);
            const appearance = send(?Object, native.class("NSAppearance"), "appearanceNamed:", .{name});
            try expect(pair.value, windowAppearanceFromNative(appearance));
        }
    }
    const Reporting = struct {
        reported: ?Object,
        best: ?Object,
        fn name(self: @This()) ?Object {
            return self.reported;
        }
        fn bestMatch(self: @This()) ?Object {
            return self.best;
        }
    };
    const custom = native.string("GPUI Custom");
    try expect(WindowAppearance.light, classify(Reporting{ .reported = null, .best = NSAppearanceNameDarkAqua }));
    try expect(WindowAppearance.dark, classify(Reporting{ .reported = custom, .best = NSAppearanceNameDarkAqua }));
    try expect(WindowAppearance.light, classify(Reporting{ .reported = custom, .best = custom }));
    try expect(WindowAppearance.light, classify(Reporting{ .reported = custom, .best = null }));
    const dark = send(Object, native.class("NSAppearance"), "appearanceNamed:", .{NSAppearanceNameDarkAqua});
    try expect(WindowAppearance.dark, fromName((NativeAppearance{ .object = dark }).bestMatch().?).?);
}
