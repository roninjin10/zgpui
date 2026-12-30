//! Native desktop wiring for crates/gpui_platform_linux/src/linux.rs,
//! linux/{x11,wayland}/window.rs at GPUI 8033604e (Apache-2.0).
//! See linux_native/README.md for Linux and FreeBSD link flags and isolated CI tests.
//! Create, run and release a platform on its UI thread. The allocator and
//! Io must be thread-safe and outlive windows, services and queued tasks.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const p = @import("platform.zig");
const linux = @import("linux_platform.zig");
const x11 = @import("x11.zig");
const wayland = @import("wayland.zig");
const atspi = @import("linux_accessibility.zig");
const linux_text = @import("linux_text.zig");
const gpu = @import("wgpu.zig");
const Handler = @import("window.zig").Window.PlatformInputHandler;
const Modes = p.types.WindowingModes;

pub const Graphics = @import("linux_native/graphics.zig").Graphics;

pub const Options = struct {
    /// Supplying an environment avoids inheriting the activation token or
    /// a Wayland socket. LinuxPlatform clones the environment during init.
    environment: ?linux.Environment = null,
    /// The library path is copied. Renderer diagnostics go to the log, so a
    /// caller's temporary context diagnostics list is never retained.
    graphics: gpu.Options = .{},
    dispatcher: @import("threaded_dispatcher.zig").Options = .{},
    desktop_services: bool = true,
    keyring: bool = true,
    /// Opt into Fontconfig, FreeType, HarfBuzz and FriBidi on a headless
    /// illumos host. The defaults require only the system libraries.
    illumos_text: bool = false,
    enable_xim: bool = true,
    wayland_desktop_files: bool = true,
    wayland_locale: ?[:0]const u8 = null,
    /// Share one AT-SPI service across enabled backends. Custom hooks win.
    /// Null disables the built-in service. All strings are borrowed for
    /// the lifetime of the desktop.
    accessibility: ?atspi.Options = .{},
    x11_accessibility: ?x11.Accessibility = null,
    wayland_accessibility_context: ?*anyopaque = null,
    wayland_accessibility: @FieldType(wayland.Config, "accessibility") = null,
};

/// Pinned owner of the configuration pointers borrowed by LinuxPlatform.
/// Display clients may be attached and detached repeatedly during run.
pub const Desktop = struct {
    allocator: Allocator,
    backend: linux.LinuxPlatform,
    graphics: *Graphics,
    accessibility: ?*atspi.Factory = null,
    x_options: x11.Options,
    wl_config: wayland.Config,

    pub fn create(a: Allocator, io: std.Io, allowed_modes: Modes, options: Options) !*Desktop {
        if (!@import("linux_platform/unix.zig").desktop) return error.LinuxPlatformRequired;
        if (!builtin.link_libc or builtin.link_mode == .static) return error.DynamicLibcRequired;
        const self = try a.create(Desktop);
        errdefer a.destroy(self);
        const graphics = try Graphics.create(a, io, options.graphics);
        errdefer graphics.release();
        const locale = if (options.wayland_locale) |s| try a.dupeSentinel(u8, s, 0) else null;
        errdefer if (locale) |s| a.free(s);
        self.* = .{
            .allocator = a,
            .backend = undefined,
            .graphics = graphics,
            .x_options = .{
                .renderer = graphics.x11Factory(),
                .input = x11.InputBridge.forHandler(Handler),
                .enable_xim = options.enable_xim,
                .accessibility = options.x11_accessibility,
            },
            .wl_config = .{
                .renderer = graphics.waylandFactory(),
                .input_bridge = wayland.InputBridge.forHandler(Handler),
                .locale = locale,
                .desktop_services = options.desktop_services,
                .desktop_files = options.wayland_desktop_files,
                .accessibility_context = options.wayland_accessibility_context,
                .accessibility = options.wayland_accessibility,
            },
        };
        const x_access = allowed_modes.x11 and options.x11_accessibility == null;
        const wl_access = allowed_modes.wayland and options.wayland_accessibility == null;
        if (options.desktop_services and (x_access or wl_access)) {
            if (options.accessibility) |config| {
                self.accessibility = atspi.Factory.init(a, io, config) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => blk: {
                        std.log.warn("AT-SPI unavailable ({t})", .{err});
                        break :blk null;
                    },
                };
                if (self.accessibility) |factory| {
                    if (x_access) self.x_options.accessibility = factory.x11();
                    if (wl_access) {
                        self.wl_config.accessibility_context = factory;
                        self.wl_config.accessibility = atspi.Factory.waylandHook(wayland.Accessibility);
                    }
                }
            }
        }
        errdefer if (self.accessibility) |factory| factory.deinit();
        var opts = linux.desktopOptions(x11, &self.x_options, wayland, &self.wl_config, linux_text);
        if (!allowed_modes.x11) opts.x11 = null;
        if (!allowed_modes.wayland) opts.wayland = null;
        opts.environment = options.environment;
        opts.dispatcher = options.dispatcher;
        opts.desktop_services = options.desktop_services;
        opts.keyring = options.keyring;
        self.backend = try linux.LinuxPlatform.init(a, io, allowed_modes, opts);
        return self;
    }
    pub fn deinit(self: *Desktop) void {
        self.backend.deinit();
        if (self.accessibility) |factory| factory.deinit();
        self.graphics.release();
        if (self.wl_config.locale) |s| self.allocator.free(s);
        self.allocator.destroy(self);
    }
    /// On success the final Platform release destroys this owner.
    pub fn intoPlatform(self: *Desktop) !p.Platform {
        return .initPinnedOwner(self.allocator, &self.backend, self);
    }
};

pub fn linuxPlatformWithOptions(a: Allocator, io: std.Io, allowed_modes: Modes, options: Options) !p.Platform {
    // A static Linux process cannot dlopen the desktop's font, renderer
    // or AT-SPI libraries. Keep a permitted virtual session fully usable.
    if (builtin.os.tag == .illumos or (builtin.os.tag == .linux and builtin.link_mode == .static)) {
        if (!allowed_modes.headless) return error.NoAllowedDisplay;
        return linux.linuxPlatform(a, io, .{ .headless = true }, .{
            .text = if (builtin.os.tag == .illumos and options.illumos_text) linux.textFactory(linux_text.Backend) else null,
            .environment = options.environment,
            .dispatcher = options.dispatcher,
            .desktop_services = false,
            .keyring = false,
        });
    }
    const desktop = try Desktop.create(a, io, allowed_modes, options);
    errdefer desktop.deinit();
    return desktop.intoPlatform();
}

pub fn linuxPlatform(a: Allocator, io: std.Io, allowed_modes: Modes) !p.Platform {
    return linuxPlatformWithOptions(a, io, allowed_modes, .{});
}

pub fn currentPlatform(a: Allocator, io: std.Io, without_display: bool) !p.Platform {
    const headless = without_display or (builtin.link_libc and std.c.getenv("GPUI_HEADLESS") != null);
    return linuxPlatform(a, io, if (headless) .{ .headless = true } else .all());
}

/// Open the selected test display before returning the platform. This can
/// never silently create headless windows when no compositor is reachable.
pub fn visualTestPlatform(a: Allocator, io: std.Io, options: Options) !p.Platform {
    const desktop = try Desktop.create(a, io, .{ .wayland = true, .x11 = true }, options);
    errdefer desktop.deinit();
    try desktop.backend.connectInitially();
    return desktop.intoPlatform();
}

test "linux native concrete desktop bindings" {
    if (@import("linux_platform/unix.zig").desktop) {
        std.testing.refAllDecls(@This());
        std.testing.refAllDecls(Desktop);
        std.testing.refAllDecls(Graphics);
    }
}
test {
    _ = Graphics;
}
test {
    _ = @import("linux_native/tests.zig");
}
