//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/graphics.rs
//! (zed-industries/gpui 8033604e). A D3D11 session is shared by the UI thread.
//! Creation uses the platform's DirectWrite system font rendering parameters.
//! The renderer owns its swap chain and returns a borrowed atlas.
const std = @import("std");
const p = @import("../platform.zig");
const Bg = p.types.WindowBackgroundAppearance;
pub const Graphics = struct {
    context: *anyopaque,
    direct_composition: bool,
    create: *const fn (*anyopaque, std.mem.Allocator, std.os.windows.HWND) anyerror!Renderer,
    /// Called off the UI thread. The session arranges synchronous UI recovery.
    check_device: ?*const fn (*anyopaque) anyerror!void = null,
};
pub const Renderer = struct {
    context: *anyopaque,
    destroy: *const fn (*anyopaque) void,
    resize: *const fn (*anyopaque, p.DeviceSize) anyerror!void,
    draw: *const fn (*anyopaque, *const p.Scene, Bg) anyerror!void,
    recover: *const fn (*anyopaque, *anyopaque) anyerror!void,
    mark_drawable: *const fn (*anyopaque) void,
    sprite_atlas: *const fn (*anyopaque) p.PlatformAtlas,
    gpu_specs: *const fn (*anyopaque, std.mem.Allocator) anyerror!?p.GpuSpecs,
    render_to_image: *const fn (*anyopaque, std.mem.Allocator, *const p.Scene, Bg) anyerror!p.BgraImage,
    pub fn deinit(self: *Renderer) void {
        self.destroy(self.context);
        self.* = undefined;
    }
};
