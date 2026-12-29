//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland.rs
//! and wayland/*.rs, zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Linux and FreeBSD builds link -lc -lwayland-client -lwayland-cursor -lxkbcommon.
//! Set LinuxPlatform.Options.wayland to factory(linux_platform, &config).
//! For embedding, init WaylandClient on the UI thread with an explicit
//! environment or transferred fd. Pair prepare and dispatch on the same thread.
//! RendererFactory owns the graphics integration. InputBridge.forHandler(T)
//! binds the concrete application PlatformInputHandler held by p.AnyInputHandler.
const std = @import("std");
const builtin = @import("builtin");
const client = @import("wayland/client.zig");
const window = @import("wayland/window.zig");
pub const model = @import("wayland/model.zig");
pub const protocol = @import("wayland/protocol.zig");
pub const input = @import("wayland/input.zig");
pub const keyboard = @import("wayland/keyboard.zig");
pub const native = @import("wayland/native.zig");
pub const cursor = @import("wayland/cursor.zig");
pub const clipboard = @import("wayland/clipboard.zig");
pub const WaylandClient = client.WaylandClient;
pub const WaylandConnection = WaylandClient;
pub const WaylandWindow = window.WaylandWindow;
pub const WaylandDisplay = model.WaylandDisplay;
pub const Config = client.Config;
pub const Options = client.Options;
pub const Poll = client.Poll;
pub const Hooks = client.Hooks;
pub const Setting = client.Setting;
pub const ClientFor = client.ClientFor;
pub const factory = client.factory;
pub const InputBridge = input.InputBridge;
pub const Renderer = window.Renderer;
pub const RendererFactory = window.RendererFactory;
pub const RenderConfig = window.RenderConfig;
pub const CompositorGpuHint = window.CompositorGpuHint;
pub const Accessibility = window.Accessibility;
pub const toShape = cursor.toShape;
pub const utf8ByteRangeToUtf16Range = input.utf8ByteRangeToUtf16Range;
pub const refreshIntervalFromMillihertz = model.refreshIntervalFromMillihertz;

test {
    _ = model;
    _ = protocol;
    _ = input;
    _ = keyboard;
    _ = native;
    _ = cursor;
    _ = clipboard;
    if (@import("linux_platform/unix.zig").desktop) {
        _ = @import("wayland/weston.zig");
        std.testing.refAllDecls(WaylandClient);
        std.testing.refAllDecls(WaylandWindow);
    }
}
