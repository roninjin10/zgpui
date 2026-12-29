//! Window rendering and input. Zig rewrite of crates/gpui/src/window.rs
//! at zed-industries/gpui 8033604e6b36, Apache-2.0.
pub const paint = @import("window/paint.zig");
pub const PaintQuad = paint.PaintQuad;
pub const Painter = paint.Painter;
pub const quad = paint.quad;
pub const fill = paint.fill;
pub const outline = paint.outline;

test {
    _ = paint;
}
