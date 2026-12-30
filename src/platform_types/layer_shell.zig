//! Zig rewrite under Apache-2.0 of crates/gpui/src/platform/layer_shell.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Configuration is portable. Only a Wayland backend can create these surfaces.

const std = @import("std");
const Pixels = @import("../geometry.zig").Pixels;
const SharedString = @import("../shared_string.zig").SharedString;
const Flags = @import("flags.zig").Flags;

pub const Layer = enum {
    background,
    bottom,
    top,
    overlay,

    pub const default: Layer = .overlay;
};

/// Opposite anchors stretch a surface along that axis.
pub const Anchor = packed struct(u32) {
    top: bool = false,
    bottom: bool = false,
    left: bool = false,
    right: bool = false,
    _reserved: u28 = 0,

    const Ops = Flags(Anchor, u32, 15);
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

pub const KeyboardInteractivity = enum {
    none,
    exclusive,
    on_demand,

    pub const default: KeyboardInteractivity = .on_demand;
};

/// The namespace becomes immutable once the surface is created.
pub const LayerShellOptions = struct {
    namespace: SharedString = .{},
    layer: Layer = .overlay,
    anchor: Anchor = .{},
    exclusive_zone: ?Pixels = null,
    /// When absent, the compositor infers the edge from the surface anchors.
    exclusive_edge: ?Anchor = null,
    /// CSS order (top, right, bottom, left).
    margin: ?[4]Pixels = null,
    keyboard_interactivity: KeyboardInteractivity = .on_demand,

    pub fn clone(self: *const LayerShellOptions) LayerShellOptions {
        var result = self.*;
        result.namespace = self.namespace.clone();
        return result;
    }

    pub fn deinit(self: *LayerShellOptions) void {
        self.namespace.deinit();
        self.* = .{};
    }

    pub fn eql(self: *const LayerShellOptions, other: LayerShellOptions) bool {
        const equal = @import("../arc_cow.zig").valueEql;
        return self.namespace.eql(other.namespace) and self.layer == other.layer and
            self.anchor.eql(other.anchor) and equal(self.exclusive_zone, other.exclusive_zone) and
            equal(self.exclusive_edge, other.exclusive_edge) and equal(self.margin, other.margin) and
            self.keyboard_interactivity == other.keyboard_interactivity;
    }
};

pub const LayerShellNotSupportedError = error{LayerShellNotSupported};
pub const layer_shell_not_supported_message = "Compositor doesn't support zwlr_layer_shell_v1";

test "surface defaults, explicit edge and independent namespace ownership" {
    const px = @import("../geometry.zig").px;
    const t = std.testing;
    const defaults: LayerShellOptions = .{};
    try t.expect(defaults.layer == .overlay and defaults.keyboard_interactivity == .on_demand);
    try t.expectEqual(0, defaults.anchor.bits());
    var surface: LayerShellOptions = .{
        .namespace = try .init(t.allocator, "long-lived compositor surface namespace"),
        .anchor = .{ .left = true, .right = true, .top = true },
        .margin = .{ px(-1), px(2), px(3), px(4) },
        .exclusive_edge = .{ .top = true },
        .exclusive_zone = px(-1),
    };
    var copy = surface.clone();
    defer copy.deinit();
    try t.expect(surface.eql(copy));
    surface.deinit();
    try t.expect(copy.namespace.eqlStr("long-lived compositor surface namespace"));
    try t.expectEqual(13, copy.anchor.bits());
    try t.expect(copy.anchor.contains(copy.exclusive_edge.?));
    for (0..16) |i| try t.expectEqual(i, Anchor.fromBits(@intCast(i)).?.bits());
    try t.expect(Anchor.fromBits(16) == null);
}
