//! GPUI SVG element, Zig rewrite of elements/svg.rs in zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37 under Apache-2.0.
//!
//! Use (try svg(Window, allocator)).path("icon.svg").textColor(color) for
//! monochrome icons. Install SvgServices to use embedded and external paths.
//! A data(...) element works without a registration. Builders consume their
//! receiver and retain supplied strings and bytes. Transfer the result into
//! a parent, a draw or an AnyElement, or call deinit if abandoning it.
const services = @import("svg/services.zig");
pub const SvgServices = services.SvgServices;
pub const SvgAsset = services.SvgAsset;
pub const Svg = @import("svg/element.zig").Svg;

pub fn svg(comptime W: type, allocator: @import("std").mem.Allocator) !Svg(W) {
    return svgAt(W, allocator, @src());
}

/// Pass @src() at the composition site for accurate inspector navigation.
pub fn svgAt(comptime W: type, allocator: @import("std").mem.Allocator, location: @import("std").lang.SourceLocation) !Svg(W) {
    return if (@import("inspector.zig").enabled) .initAt(allocator, location) else .init(allocator);
}

test {
    _ = @import("svg_renderer.zig");
    _ = @import("svg/tests.zig");
}
