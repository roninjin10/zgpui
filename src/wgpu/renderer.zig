//! One surface per window. The atlas object has a stable address across
//! suspend/resume, swapchain replacement and shared-device recovery.
const std = @import("std");
const api = @import("api.zig");
const c = api.c;
const context = @import("context.zig");
const Context = context.WgpuContext;
const resources = @import("resources.zig");
const Core = @import("core.zig");
const Atlas = @import("atlas.zig").WgpuAtlas;
const a = @import("../atlas.zig");
const Scene = @import("../scene.zig").Scene;
const p = @import("../platform.zig");
const Background = @import("../platform_types.zig").WindowBackgroundAppearance;
const readback = @import("readback.zig");
const Allocator = std.mem.Allocator;
const Self = @This();

pub const WgpuSurfaceConfig = struct {
    size: a.DeviceSize,
    transparent: bool = false,
    preferred_present_mode: ?c.WGPUPresentMode = null,
};

pub const SurfaceFormats = struct {
    texture: c.WGPUTextureFormat,
    view: c.WGPUTextureFormat,

    pub fn choose(available: []const c.WGPUTextureFormat, view_formats_supported: bool) ?SurfaceFormats {
        for ([_]u32{ c.WGPUTextureFormat_BGRA8Unorm, c.WGPUTextureFormat_RGBA8Unorm }) |preferred| {
            if (std.mem.indexOfScalar(u32, available, preferred) != null) return .{ .texture = preferred, .view = preferred };
        }
        for (available) |format| {
            if (format != c.WGPUTextureFormat_BGRA8UnormSrgb and format != c.WGPUTextureFormat_RGBA8UnormSrgb) return .{ .texture = format, .view = format };
        }
        if (available.len == 0) return null;
        const texture = available[0];
        const view: u32 = if (!view_formats_supported) texture else if (texture == c.WGPUTextureFormat_BGRA8UnormSrgb) c.WGPUTextureFormat_BGRA8Unorm else c.WGPUTextureFormat_RGBA8Unorm;
        return .{ .texture = texture, .view = view };
    }
};

fn prefer(available: []const u32, preferences: []const u32) !u32 {
    for (preferences) |pref| if (std.mem.indexOfScalar(u32, available, pref) != null) return pref;
    return if (available.len != 0) available[0] else error.IncompatibleSurface;
}

const Settings = struct {
    width: u32,
    height: u32,
    formats: SurfaceFormats,
    present_mode: c.WGPUPresentMode,
    transparent: bool,
    transparent_alpha: c.WGPUCompositeAlphaMode,
    opaque_alpha: c.WGPUCompositeAlphaMode,

    fn alpha(self: Settings) c.WGPUCompositeAlphaMode {
        return if (self.transparent) self.transparent_alpha else self.opaque_alpha;
    }
    fn dimensions(size: a.DeviceSize, max: u32) [2]u32 {
        return .{
            @min(max, @as(u32, @intCast(@max(size.width.value, 1)))),
            @min(max, @as(u32, @intCast(@max(size.height.value, 1)))),
        };
    }
    fn init(ctx: *Context, surface: c.WGPUSurface, config: WgpuSurfaceConfig) !Settings {
        if (surface == null) return error.IncompatibleSurface;
        var caps: c.WGPUSurfaceCapabilities = .{};
        if (ctx.api.surfaceGetCapabilities(surface, ctx.adapter, &caps) != c.WGPUStatus_Success) return error.IncompatibleSurface;
        defer ctx.api.surfaceCapabilitiesFreeMembers(caps);
        if (caps.usages & c.WGPUTextureUsage_RenderAttachment == 0 or caps.formatCount == 0 or caps.alphaModeCount == 0 or caps.presentModeCount == 0) return error.IncompatibleSurface;
        const view_support = ctx.backend != c.WGPUBackendType_OpenGL and ctx.backend != c.WGPUBackendType_OpenGLES;
        const formats = SurfaceFormats.choose(caps.formats[0..caps.formatCount], view_support) orelse return error.IncompatibleSurface;
        const alpha_modes = caps.alphaModes[0..caps.alphaModeCount];
        const fifo = c.WGPUPresentMode_Fifo;
        const dims = dimensions(config.size, ctx.limits.maxTextureDimension2D);
        return .{ .width = dims[0], .height = dims[1], .formats = formats, .transparent = config.transparent, .present_mode = try prefer(caps.presentModes[0..caps.presentModeCount], &.{ config.preferred_present_mode orelse fifo, fifo }), .transparent_alpha = try prefer(alpha_modes, &.{ c.WGPUCompositeAlphaMode_Premultiplied, c.WGPUCompositeAlphaMode_Inherit }), .opaque_alpha = try prefer(alpha_modes, &.{ c.WGPUCompositeAlphaMode_Opaque, c.WGPUCompositeAlphaMode_Inherit }) };
    }

    fn configure(self: Settings, ctx: *Context, surface: c.WGPUSurface) !void {
        var generation = ctx.errors.currentGeneration();
        const view = self.formats.view;
        var extra = c.WGPUSurfaceConfigurationExtras{ .chain = .{ .sType = c.WGPUSType_SurfaceConfigurationExtras }, .desiredMaximumFrameLatency = 2 };
        ctx.api.surfaceConfigure(surface, &.{
            .nextInChain = if (ctx.api.native != null) &extra.chain else null,
            .device = ctx.device,
            .format = self.formats.texture,
            .usage = c.WGPUTextureUsage_RenderAttachment,
            .width = self.width,
            .height = self.height,
            .alphaMode = self.alpha(),
            .presentMode = self.present_mode,
            .viewFormatCount = @intFromBool(view != self.formats.texture),
            .viewFormats = &view,
        });
        try ctx.check(&generation);
    }
};

allocator: Allocator,
surface: c.WGPUSurface,
settings: Settings,
atlas: Atlas,
core: ?Core,
redraw: bool = false,
failed_frames: u32 = 0,
surface_error: bool = false,
reconfigure_pending: bool = false,
is_bgr: bool = false,

pub fn open(allocator: Allocator, opts: context.Options, source: context.NativeSurface, config: WgpuSurfaceConfig) !*Self {
    const created = try Context.createWithSurface(allocator, opts, source);
    defer created.context.release();
    errdefer created.context.api.surfaceRelease(created.surface);
    return create(allocator, created.context, created.surface, config);
}

/// Retains context and takes ownership of surface on success.
pub fn create(allocator: Allocator, ctx: *Context, surface: c.WGPUSurface, config: WgpuSurfaceConfig) !*Self {
    const settings = try Settings.init(ctx, surface, config);
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    var atlas = try Atlas.init(allocator, ctx);
    errdefer atlas.deinit();
    var core = try Core.init(allocator, ctx, settings.formats.view, settings.alpha() == c.WGPUCompositeAlphaMode_Premultiplied);
    errdefer core.deinit();
    try settings.configure(ctx, surface);
    self.* = .{ .allocator = allocator, .surface = surface, .settings = settings, .atlas = atlas, .core = core };
    return self;
}
pub fn deinit(self: *Self) void {
    self.destroy();
    self.atlas.deinit();
    self.allocator.destroy(self);
}
pub fn destroy(self: *Self) void {
    self.unconfigureSurface();
    if (self.core) |*core| core.deinit();
    self.core = null;
}
pub fn unconfigureSurface(self: *Self) void {
    if (self.surface != null) {
        const g = &self.core.?.ctx.api;
        g.surfaceUnconfigure(self.surface);
        g.surfaceRelease(self.surface);
        self.surface = null;
    }
}
pub fn replaceSurface(self: *Self, source: context.NativeSurface, config: WgpuSurfaceConfig) !void {
    const ctx = (self.core orelse return error.RendererReleased).ctx;
    const surface = try ctx.createSurface(source);
    errdefer ctx.api.surfaceRelease(surface);
    try self.replaceOwnedSurface(surface, config);
}
fn configureSurface(self: *Self, ctx: *Context, surface: c.WGPUSurface, settings: Settings) !void {
    settings.configure(ctx, surface) catch |err| {
        if (surface == self.surface) {
            // A validation error can arrive after the platform has changed
            // the swapchain. Restore the live configuration before acquiring
            // another frame, even when the first attempt at rollback fails.
            self.redraw = true;
            self.reconfigure_pending = false;
            self.settings.configure(self.core.?.ctx, surface) catch {
                self.reconfigure_pending = true;
            };
        } else {
            ctx.api.surfaceUnconfigure(surface);
        }
        return err;
    };
    self.reconfigure_pending = false;
}

fn reconfigure(self: *Self, surface: c.WGPUSurface, settings: Settings) !void {
    const core = &self.core.?;
    var replacement = try core.prepareRebuild(settings.formats.view, settings.alpha() == c.WGPUCompositeAlphaMode_Premultiplied);
    errdefer if (replacement) |*prepared| prepared.deinit(core.ctx);
    if (surface != null) try self.configureSurface(core.ctx, surface, settings);
    if (replacement) |prepared| core.installPipelines(prepared);
}

pub fn replaceOwnedSurface(self: *Self, surface: c.WGPUSurface, config: WgpuSurfaceConfig) !void {
    const core = if (self.core) |*value| value else return error.RendererReleased;
    const settings = try Settings.init(core.ctx, surface, config);
    try self.reconfigure(surface, settings);
    if (self.surface != surface) self.unconfigureSurface();
    self.surface = surface;
    self.settings = settings;
    self.failed_frames = 0;
    self.surface_error = false;
    self.redraw = true;
}

/// The window backend can recover multiple windows using one new context.
/// Takes the replacement surface only after configuration succeeds.
pub fn recoverWithContext(self: *Self, ctx: *Context, surface: c.WGPUSurface) !void {
    const settings = try Settings.init(ctx, surface, .{ .size = self.viewportSize(), .transparent = self.settings.transparent, .preferred_present_mode = self.settings.present_mode });
    var core = try Core.init(self.allocator, ctx, settings.formats.view, settings.alpha() == c.WGPUCompositeAlphaMode_Premultiplied);
    errdefer core.deinit();
    core.setSubpixelLayout(self.is_bgr);
    try ctx.check(&core.generation);
    try self.configureSurface(ctx, surface, settings);
    // Reusing this renderer's owned handle transfers it to the new core.
    // Destroying the old core must not unconfigure or release that handle.
    if (surface == self.surface) self.surface = null;
    self.destroy();
    self.atlas.handleDeviceLost(ctx);
    self.core = core;
    self.surface = surface;
    self.settings = settings;
    self.redraw = true;
    self.failed_frames = 0;
    self.surface_error = false;
}
/// Schedule this after the platform's device-recovery backoff. Never waits
/// on the window event thread for a lost GPU to become available.
pub fn recover(self: *Self, source: context.NativeSurface, options: context.Options) !void {
    self.destroy();
    var opts = options;
    opts.reject_software = true;
    const created = try Context.createWithSurface(self.allocator, opts, source);
    defer created.context.release();
    errdefer created.context.api.surfaceRelease(created.surface);
    try self.recoverWithContext(created.context, created.surface);
}

pub fn spriteAtlas(self: *Self) a.PlatformAtlas {
    return self.atlas.platform();
}
pub fn supportsDualSourceBlending(self: *const Self) bool {
    return if (self.core) |*core| core.ctx.dual_source else false;
}
pub fn deviceLost(self: *const Self) bool {
    return self.atlas.state.backend.ctx.deviceLost();
}
pub fn needsRedraw(self: *Self) bool {
    const redraw = self.redraw;
    self.redraw = false;
    return redraw;
}
pub fn gpuSpecs(self: *Self) !?p.GpuSpecs {
    return if (self.core) |*core| core.ctx.gpuSpecs(self.allocator) else null;
}
pub fn maxTextureSize(self: *const Self) u32 {
    return self.atlas.state.backend.ctx.limits.maxTextureDimension2D;
}
pub fn viewportSize(self: *const Self) a.DeviceSize {
    return a.deviceSize(@intCast(self.settings.width), @intCast(self.settings.height));
}
pub fn setSubpixelLayout(self: *Self, is_bgr: bool) void {
    self.is_bgr = is_bgr;
    if (self.core) |*core| core.setSubpixelLayout(is_bgr);
}
pub fn updateDrawableSize(self: *Self, size: a.DeviceSize) !void {
    var settings = self.settings;
    const dims = Settings.dimensions(size, self.maxTextureSize());
    if (dims[0] == settings.width and dims[1] == settings.height) return;
    settings.width = dims[0];
    settings.height = dims[1];
    if (self.surface != null) try self.configureSurface(self.core.?.ctx, self.surface, settings);
    self.settings = settings;
}
pub fn updateTransparency(self: *Self, transparent: bool) !void {
    if (self.settings.transparent == transparent) return;
    var settings = self.settings;
    settings.transparent = transparent;
    if (self.core != null and settings.alpha() != self.settings.alpha()) try self.reconfigure(self.surface, settings);
    self.settings = settings;
}

pub fn renderToImage(self: *Self, s: *const Scene, background: Background) !p.BgraImage {
    const core = if (self.core) |*value| value else return error.RendererReleased;
    if (self.deviceLost()) return error.DeviceLost;
    const transparent = background != .@"opaque";
    if (core.ctx.api.native == null) return error.NativeReadbackRequired;
    const format = core.pipelines.format;
    // HDR and sRGB-only swapchains still produce 8-bit BGRA captures.
    var fallback: ?Core = null;
    defer if (fallback) |*offscreen| offscreen.deinit();
    if (format != c.WGPUTextureFormat_RGBA8Unorm and format != c.WGPUTextureFormat_BGRA8Unorm) {
        fallback = try Core.init(self.allocator, core.ctx, core.ctx.color_texture_format, transparent);
        fallback.?.setSubpixelLayout(self.is_bgr);
    }
    const capture = if (fallback) |*offscreen| offscreen else core;
    var t = try resources.Texture.init(core.ctx, "gpui_capture", self.settings.width, self.settings.height, capture.pipelines.format, c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_CopySrc);
    defer t.deinit(core.ctx);
    try capture.render(&self.atlas, s, t.view, t.width, t.height, transparent, null);
    var image = try readback.image(self.allocator, core.ctx, t, transparent);
    errdefer image.deinit();
    try core.ctx.check(&core.generation);
    return image;
}

fn reportFailure(self: *Self) void {
    self.failed_frames += 1;
    if (self.failed_frames > 5) {
        self.atlas.clear();
        self.redraw = true;
        self.failed_frames = 0;
    }
}

/// False means no frame was presented. Surface transitions and timeouts are
/// recoverable. A lost device requires recover or recoverWithContext.
pub fn draw(self: *Self, s: *const Scene) !bool {
    if (self.deviceLost()) {
        if (api.is_wasm) self.unconfigureSurface();
        return false;
    }
    if (self.surface == null) return false;
    const core = &self.core.?;
    const ctx = core.ctx;
    if (self.surface_error or ctx.errors.observeError(&core.generation) != null) {
        self.surface_error = false;
        if (self.reconfigure_pending) self.redraw = true;
        self.reportFailure();
        return false;
    }
    if (self.reconfigure_pending) {
        self.settings.configure(ctx, self.surface) catch |err| {
            self.redraw = true;
            return err;
        };
        self.reconfigure_pending = false;
    }
    var frame: c.WGPUSurfaceTexture = .{};
    ctx.api.surfaceGetCurrentTexture(self.surface, &frame);
    defer if (frame.texture != null) ctx.api.textureRelease(frame.texture);
    switch (frame.status) {
        c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal => {},
        c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal, c.WGPUSurfaceGetCurrentTextureStatus_Lost, c.WGPUSurfaceGetCurrentTextureStatus_Outdated => {
            if (frame.texture != null) {
                ctx.api.textureRelease(frame.texture);
                frame.texture = null;
            }
            self.redraw = true;
            self.reconfigure_pending = true;
            try self.settings.configure(ctx, self.surface);
            self.reconfigure_pending = false;
            return false;
        },
        c.WGPUSurfaceGetCurrentTextureStatus_Timeout, c.WGPUSurfaceGetCurrentTextureStatus_Occluded => return false,
        else => {
            self.surface_error = true;
            return false;
        },
    }
    if (frame.texture == null) return error.SurfaceTextureMissing;
    // Surface dimensions are requests. During a resize the compositor can
    // still give us a differently sized frame. Depth and viewport must agree
    // with that frame without overwriting the next requested configuration.
    const width = ctx.api.textureGetWidth(frame.texture);
    const height = ctx.api.textureGetHeight(frame.texture);
    if (width == 0 or height == 0 or @max(width, height) > ctx.limits.maxTextureDimension2D) return error.InvalidTextureSize;
    const view = ctx.api.textureCreateView(frame.texture, &.{
        .format = self.settings.formats.view,
        .dimension = c.WGPUTextureViewDimension_2D,
        .aspect = c.WGPUTextureAspect_All,
        .arrayLayerCount = 1,
        .mipLevelCount = 1,
    }) orelse return error.TextureViewCreationFailed;
    defer ctx.api.textureViewRelease(view);
    core.render(&self.atlas, s, view, width, height, true, null) catch |err| {
        self.reportFailure();
        return err;
    };
    if (ctx.api.native) |n| if (n.surfacePresent(self.surface) != c.WGPUStatus_Success) {
        self.surface_error = true;
        return false;
    };
    self.failed_frames = 0;
    return true;
}
