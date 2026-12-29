//! NSEvent modifier flags. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_macos/src/events.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const ns = @import("native.zig");
const keys = @import("../keystroke.zig");

/// NSEventModifierFlags, preserving device-dependent flags and unknown bits.
/// GPUI reports Caps Lock separately and uses only five shortcut modifiers.
pub const ModifierFlags = packed struct(usize) {
    device: u16 = 0,
    caps_lock: bool = false,
    shift: bool = false,
    control: bool = false,
    option: bool = false,
    command: bool = false,
    numeric_pad: bool = false,
    help: bool = false,
    function: bool = false,
    reserved: u40 = 0,

    pub fn fromRaw(flags: usize) ModifierFlags {
        return @bitCast(flags);
    }

    pub fn raw(self: ModifierFlags) usize {
        return @bitCast(self);
    }

    pub fn read(event: ns.Object) ModifierFlags {
        return fromRaw(ns.get(usize, event, "modifierFlags"));
    }

    pub fn modifiers(self: ModifierFlags) keys.Modifiers {
        return .{
            .control = self.control,
            .alt = self.option,
            .shift = self.shift,
            .platform = self.command,
            .function = self.function,
        };
    }

    /// Change only the GPUI shortcut bits in a native mask.
    pub fn withModifiers(self: ModifierFlags, mods: keys.Modifiers) ModifierFlags {
        var flags = self;
        flags.control = mods.control;
        flags.option = mods.alt;
        flags.shift = mods.shift;
        flags.command = mods.platform;
        flags.function = mods.function;
        return flags;
    }
};

test "native modifier masks round trip device bits, Caps Lock and all GPUI combinations" {
    var prng = std.Random.DefaultPrng.init(0x11b8a514);
    const random = prng.random();
    for (0..4096) |i| {
        const raw = random.int(usize);
        const flags = ModifierFlags.fromRaw(raw);
        try std.testing.expectEqual(raw, flags.raw());
        try std.testing.expectEqual(raw & (1 << 16) != 0, flags.caps_lock);
        const mods: keys.Modifiers = @bitCast(@as(u5, @truncate(i)));
        const changed = flags.withModifiers(mods);
        try std.testing.expect(changed.modifiers().eql(mods));
        try std.testing.expectEqual(raw, changed.withModifiers(flags.modifiers()).raw());
        const mask = (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 23);
        try std.testing.expectEqual(raw & ~@as(usize, mask), changed.raw() & ~@as(usize, mask));
    }
}
