//! Zig rewrite under Apache-2.0 of crates/gpui/src/platform/popup.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const geo = @import("../geometry.zig");
const Flags = @import("flags.zig").Flags;

/// The window registry supplies a generation-aware ID and resolves it
/// before placement. This value neither retains nor dereferences a window.
pub const WindowId = enum(u64) {
    _,

    /// Preserve the entire registry key, including its generation.
    pub fn asU64(self: WindowId) u64 {
        return @backingInt(self);
    }
};

/// Parent-relative placement in logical pixels. The size is supplied in
/// WindowOptions.window_bounds, whose screen origin the backend ignores.
pub const PopupOptions = struct {
    parent: WindowId,
    anchor_rect: geo.Bounds(geo.Pixels),
    anchor: PopupAnchor = .center,
    gravity: PopupGravity = .center,
    constraint_adjustment: PopupConstraintAdjustment = .{},
    offset: geo.Point(geo.Pixels) = .{},
    /// Request during the triggering press. Grabs unwind in reverse order.
    /// Dismissing clicks inside the app remain the app's responsibility.
    grab: bool = false,

    pub fn eql(self: PopupOptions, other: PopupOptions) bool {
        return self.parent == other.parent and self.anchor_rect.eql(other.anchor_rect) and
            self.anchor == other.anchor and self.gravity == other.gravity and
            self.constraint_adjustment.eql(other.constraint_adjustment) and
            self.offset.eql(other.offset) and self.grab == other.grab;
    }
};

/// Location on the parent rectangle.
pub const PopupAnchor = enum {
    center,
    top,
    bottom,
    left,
    right,
    top_left,
    bottom_left,
    top_right,
    bottom_right,

    pub const default: PopupAnchor = .center;
};

/// Direction of growth from the anchor.
pub const PopupGravity = enum {
    center,
    top,
    bottom,
    left,
    right,
    top_left,
    bottom_left,
    top_right,
    bottom_right,

    pub const default: PopupGravity = .center;
};

/// An empty mask permits clipping and no placement adjustment.
pub const PopupConstraintAdjustment = packed struct(u32) {
    slide_x: bool = false,
    slide_y: bool = false,
    flip_x: bool = false,
    flip_y: bool = false,
    resize_x: bool = false,
    resize_y: bool = false,
    _reserved: u26 = 0,

    const Ops = Flags(PopupConstraintAdjustment, u32, 63);
    pub const empty = Ops.empty;
    pub const all = Ops.all;
    pub const bits = Ops.bits;
    pub const fromBits = Ops.fromBits;
    pub const fromBitsTruncate = Ops.fromBitsTruncate;
    pub const fromBitsRetain = Ops.fromBitsRetain;
    pub const fromName = Ops.fromName;
    pub const iter = Ops.iter;
    pub const iterNames = Ops.iterNames;
    pub const Iterator = Ops.Iterator;
    pub const NameIterator = Ops.NameIterator;
    pub const isEmpty = Ops.isEmpty;
    pub const isAll = Ops.isAll;
    pub const containsUnknownBits = Ops.containsUnknownBits;
    pub const contains = Ops.contains;
    pub const intersects = Ops.intersects;
    pub const bitOr = Ops.bitOr;
    pub const bitAnd = Ops.bitAnd;
    pub const bitXor = Ops.bitXor;
    pub const difference = Ops.difference;
    pub const complement = Ops.complement;
    pub const insert = Ops.insert;
    pub const remove = Ops.remove;
    pub const toggle = Ops.toggle;
    pub const set = Ops.set;
    pub const eql = Ops.eql;
};

/// Callers may fall back to an in-window popover.
pub const PopupNotSupportedError = error{PopupNotSupported};
pub const popup_not_supported_message = "popups are not supported on this platform";

test "popup flags are independent and preserve the compositor bit assignments" {
    const t = std.testing;
    const options: PopupOptions = .{
        .parent = @fromBackingInt(7),
        .anchor_rect = .{},
        .anchor = .bottom_left,
        .gravity = .bottom_right,
        .constraint_adjustment = .{ .slide_x = true, .flip_y = true, .resize_x = true },
        .grab = true,
    };
    const flags = options.constraint_adjustment;
    try t.expectEqual(25, flags.bits());
    try t.expect(flags.bitOr(.{ .resize_y = true }).contains(.{ .resize_y = true, .slide_x = true }));
    try t.expect(!flags.intersects(.{ .flip_x = true }));
    try t.expectEqual(8, flags.bitAnd(.{ .flip_y = true }).bits());
    try t.expect(options.eql(options));
    for (0..64) |i| try t.expectEqual(i, PopupConstraintAdjustment.fromBits(@intCast(i)).?.bits());
    try t.expect(PopupConstraintAdjustment.fromBits(64) == null);
    try t.expectEqual(63, PopupConstraintAdjustment.fromBitsTruncate(127).bits());
}

test "WindowId.asU64 preserves the full window registry key" {
    const bits: u64 = 0x89abcdef_76543210;
    const id: WindowId = @fromBackingInt(bits);
    try std.testing.expectEqual(bits, id.asU64());
}
