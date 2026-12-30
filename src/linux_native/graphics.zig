//! Bind the XCB and Wayland frame loops to the WebGPU renderer. A display's
//! windows share the device, while each native surface has a separate atlas,
//! swapchain, error observer and rendering state.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const linux = @import("../linux_platform.zig");
const x11 = @import("../x11.zig");
const wayland = @import("../wayland.zig");
const gpu = @import("../wgpu.zig");
const Hint = gpu.CompositorGpuHint;
const Surface = gpu.NativeSurface;

const Request = struct {
    source: Surface,
    config: gpu.WgpuSurfaceConfig,
    bgr: bool,
    hint: ?Hint,

    fn fromX11(io: std.Io, s: x11.Surface) Request {
        return .{
            .source = .{ .xcb = .{ .connection = s.connection, .screen = s.screen, .window = s.window } },
            .config = .{ .size = s.size, .transparent = s.transparent },
            .bgr = s.bgr,
            .hint = if (s.device_fd) |fd| x11GpuHint(io, fd) else null,
        };
    }
    fn fromWayland(io: std.Io, s: wayland.RenderConfig) Request {
        return .{
            .source = .{ .wayland = .{ .display = s.display, .surface = s.surface } },
            .config = .{ .size = s.size, .transparent = s.transparent, .preferred_present_mode = if (s.prefer_mailbox) gpu.abi.WGPUPresentMode_Mailbox else null },
            .bgr = false,
            .hint = if (s.compositor_gpu) |hint| .{ .vendor_id = hint.vendor_id, .device_id = hint.device_id } else if (s.compositor_device) |dev| deviceHint(io, dev) else null,
        };
    }
};

fn deviceHint(io: std.Io, dev: u64) ?Hint {
    const hint = linux.compositorGpuHintFromDevT(io, dev) orelse return null;
    return .{ .vendor_id = hint.vendor_id, .device_id = hint.device_id };
}
fn deviceNumber(major: u64, minor: u64) u64 {
    return (major & 0xfff) << 8 | (major & 0xfffff000) << 32 | (minor & 0xff) | (minor & 0xffffff00) << 12;
}
/// XCB owns the temporary DRI3 fd. Query its device number during create
/// before the window backend closes it. Absence of DRI3 is normal on Xvfb.
fn x11GpuHint(io: std.Io, fd: i32) ?Hint {
    if (fd < 0) return null;
    if (builtin.os.tag == .freebsd) {
        const hint = @import("../linux_platform/drm.zig").hint(.{ .fd = fd }) orelse return null;
        return .{ .vendor_id = hint.vendor_id, .device_id = hint.device_id };
    }
    if (builtin.os.tag != .linux) return null;
    const os = std.os.linux;
    var stat: os.Statx = undefined;
    if (os.statx(fd, "", os.AT.EMPTY_PATH, .BASIC_STATS, &stat) != 0) return null;
    return deviceHint(io, deviceNumber(stat.rdev_major, stat.rdev_minor));
}

/// The native loops keep marking the frame dirty while the device is lost.
/// Use their scheduled retries instead of sleeping inside an input callback.
const Recovery = struct {
    due: ?std.Io.Timestamp = null,
    const delay = std.Io.Duration.fromMilliseconds(350);

    fn ready(self: *Recovery, now: std.Io.Timestamp) bool {
        const retry = if (self.due) |at| now.toNanoseconds() >= at.toNanoseconds() else false;
        if (retry or self.due == null) self.due = now.addDuration(delay);
        return retry;
    }
};

/// A retained platform window can outlive the display client's public handle.
/// Each window pins this allocation independently. Drop the last device before
/// the client releases the native display it was initialized against.
pub const Graphics = struct {
    allocator: Allocator,
    io: std.Io,
    options: gpu.Options,
    refs: usize = 1,
    windows: usize = 0,
    presented_frames: u64 = 0,
    devices_created: u64 = 0,
    context: ?*gpu.WgpuContext = null,
    hint: ?Hint = null,
    recovery: Recovery = .{},

    pub fn create(a: Allocator, io: std.Io, options: gpu.Options) !*Graphics {
        const self = try a.create(Graphics);
        errdefer a.destroy(self);
        var opts = options;
        opts.library_path = try a.dupe(u8, options.library_path);
        // The context API's diagnostics list is scoped to synchronous device
        // creation. Configuration may outlive its caller and a display switch.
        opts.diagnostics = null;
        self.* = .{ .allocator = a, .io = io, .options = opts };
        return self;
    }
    pub fn release(self: *Graphics) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        std.debug.assert(self.windows == 0 and self.context == null);
        self.allocator.free(self.options.library_path);
        self.allocator.destroy(self);
    }
    fn dropWindow(self: *Graphics) void {
        self.windows -= 1;
        if (self.windows == 0) {
            if (self.context) |ctx| ctx.release();
            self.context = null;
            self.hint = null;
            self.recovery = .{};
        }
        self.release();
    }

    pub fn x11Factory(self: *Graphics) x11.RendererFactory {
        return .{ .context = self, .create = &Target.createX11 };
    }
    pub fn waylandFactory(self: *Graphics) wayland.RendererFactory {
        return .{ .context = self, .create = &Target.createWayland };
    }

    fn surface(self: *Graphics, request: Request, recovering: bool) !gpu.CreatedSurface {
        if (self.context) |ctx| if (!ctx.deviceLost()) {
            const native = try ctx.createSurface(request.source);
            return .{ .context = ctx.retain(), .surface = native };
        };
        var opts = self.options;
        opts.compositor_gpu = request.hint orelse self.hint orelse opts.compositor_gpu;
        if (recovering) opts.reject_software = true;
        var details: std.ArrayList(u8) = .empty;
        defer details.deinit(self.allocator);
        opts.diagnostics = &details;
        return gpu.WgpuContext.createWithSurface(self.allocator, opts, request.source) catch |err| {
            if (details.items.len != 0) std.log.warn("Linux adapter selection failed ({t})\n{s}", .{ err, details.items });
            return err;
        };
    }
    /// Publish the device only after successful configuration. On failure
    /// no caller can observe a half-constructed context.
    fn publish(self: *Graphics, ctx: *gpu.WgpuContext, hint: ?Hint) void {
        if (self.context != ctx) self.devices_created +%= 1;
        if (self.context) |old| old.release();
        self.context = ctx;
        if (hint) |h| self.hint = h;
        self.recovery = .{};
    }
};

const Target = struct {
    owner: *Graphics,
    renderer: *gpu.WgpuRenderer,
    size: p.DeviceSize,
    transparent: bool,
    bgr: bool,
    pending_config: bool = false,
    retry: bool = false,
    last_error: ?anyerror = null,

    fn get(raw: *anyopaque) *Target {
        return @ptrCast(@alignCast(raw));
    }
    fn create(owner: *Graphics, request: Request) !*Target {
        const a = owner.allocator;
        const self = try a.create(Target);
        errdefer a.destroy(self);
        var pair = try owner.surface(request, false);
        errdefer pair.deinit();
        const renderer = try gpu.WgpuRenderer.create(a, pair.context, pair.surface, request.config);
        renderer.setSubpixelLayout(request.bgr);
        owner.publish(pair.context, request.hint);
        owner.windows += 1;
        owner.refs += 1;
        self.* = .{ .owner = owner, .renderer = renderer, .size = request.config.size, .transparent = request.config.transparent, .bgr = request.bgr };
        return self;
    }
    fn destroy(raw: *anyopaque) void {
        const self = get(raw);
        const owner = self.owner;
        self.renderer.deinit();
        owner.allocator.destroy(self);
        owner.dropWindow();
    }
    fn createX11(raw: ?*anyopaque, s: x11.Surface) !x11.Renderer {
        const owner: *Graphics = @ptrCast(@alignCast(raw.?));
        const self = try create(owner, Request.fromX11(owner.io, s));
        return .{
            .context = self,
            .destroy = &destroy,
            .resize = &resize,
            .transparency = &transparency,
            .draw = &drawX11,
            .atlas = &atlas,
            .max_texture_size = self.renderer.maxTextureSize(),
            .dual_source_blending = self.renderer.supportsDualSourceBlending(),
            .query_dual_source_blending = &dualSourceBlending,
            .needs_redraw = &needsRedraw,
            .device_lost = &deviceLost,
            .recover = &recoverX11,
            .gpu_specs = &gpuSpecs,
            .render_to_image = &imageX11,
        };
    }
    fn createWayland(raw: ?*anyopaque, _: Allocator, s: wayland.RenderConfig) !wayland.Renderer {
        const owner: *Graphics = @ptrCast(@alignCast(raw.?));
        const self = try create(owner, Request.fromWayland(owner.io, s));
        return .{
            .context = self,
            .destroy = &destroy,
            .resize = &resize,
            .transparency = &transparency,
            .subpixel_bgr = &subpixel,
            .draw = &drawWayland,
            .atlas = self.renderer.spriteAtlas(),
            .max_texture_size = @intCast(self.renderer.maxTextureSize()),
            .dual_source_blending = self.renderer.supportsDualSourceBlending(),
            .query_dual_source_blending = &dualSourceBlending,
            .needs_redraw = &needsRedraw,
            .device_lost = &deviceLost,
            .recover = &recoverWayland,
            .gpu_specs = &gpuSpecs,
            .render_to_image = &imageWayland,
        };
    }
    fn report(self: *Target, err: anyerror) void {
        self.retry = true;
        if (self.last_error == null or self.last_error.? != err) std.log.warn("Linux WebGPU frame failed ({t})", .{err});
        self.last_error = err;
    }
    fn resize(raw: *anyopaque, size: p.DeviceSize) void {
        const self = get(raw);
        self.size = size;
        self.update();
    }
    fn transparency(raw: *anyopaque, transparent: bool) void {
        const self = get(raw);
        self.transparent = transparent;
        self.update();
    }
    fn subpixel(raw: *anyopaque, bgr: bool) void {
        const self = get(raw);
        self.bgr = bgr;
        if (!self.renderer.deviceLost()) self.renderer.setSubpixelLayout(bgr);
    }
    fn update(self: *Target) void {
        self.pending_config = true;
        if (!self.renderer.deviceLost()) self.apply() catch |err| self.report(err);
    }
    fn apply(self: *Target) !void {
        if (self.renderer.deviceLost()) return error.DeviceLost;
        if (!self.pending_config) return;
        try self.renderer.updateDrawableSize(self.size);
        try self.renderer.updateTransparency(self.transparent);
        self.pending_config = false;
    }
    fn drawX11(raw: *anyopaque, s: *const p.Scene) p.types.DrawOutcome {
        return if (drawWayland(raw, s) catch false) .presented else .deferred;
    }
    fn drawWayland(raw: *anyopaque, s: *const p.Scene) !bool {
        const self = get(raw);
        self.apply() catch |err| {
            self.report(err);
            return err;
        };
        const drawn = self.renderer.draw(s) catch |err| {
            self.report(err);
            return err;
        };
        if (drawn) {
            self.last_error = null;
            self.owner.presented_frames +%= 1;
        }
        return drawn;
    }
    fn atlas(raw: *anyopaque) p.PlatformAtlas {
        return get(raw).renderer.spriteAtlas();
    }
    fn gpuSpecs(raw: *anyopaque) !?p.GpuSpecs {
        return get(raw).renderer.gpuSpecs();
    }
    fn imageX11(raw: *anyopaque, s: *const p.Scene) !p.BgraImage {
        return imageWayland(raw, s, if (get(raw).transparent) .transparent else .@"opaque");
    }
    fn imageWayland(raw: *anyopaque, s: *const p.Scene, background: p.types.WindowBackgroundAppearance) !p.BgraImage {
        const self = get(raw);
        try self.apply();
        return self.renderer.renderToImage(s, background);
    }
    fn needsRedraw(raw: *anyopaque) bool {
        const self = get(raw);
        const retry = self.retry;
        self.retry = false;
        return self.renderer.needsRedraw() or retry;
    }
    fn dualSourceBlending(raw: *anyopaque) bool {
        const renderer = get(raw).renderer;
        return !renderer.deviceLost() and renderer.supportsDualSourceBlending();
    }
    fn deviceLost(raw: *anyopaque) bool {
        return get(raw).renderer.deviceLost();
    }
    fn recoverX11(raw: *anyopaque, s: x11.Surface) !void {
        const self = get(raw);
        self.bgr = s.bgr;
        self.transparent = s.transparent;
        try self.recover(Request.fromX11(self.owner.io, s));
    }
    fn recoverWayland(raw: *anyopaque, s: wayland.RenderConfig) !void {
        const self = get(raw);
        try self.recover(Request.fromWayland(self.owner.io, s));
    }
    fn recover(self: *Target, request: Request) !void {
        const owner = self.owner;
        self.size = request.config.size;
        self.retry = true;
        self.pending_config = true;
        self.renderer.destroy();
        // Another window may already have replaced this shared device.
        if (owner.context == null or owner.context.?.deviceLost()) {
            if (!owner.recovery.ready(.now(owner.io, .awake))) return;
        }
        {
            var pair = try owner.surface(request, true);
            errdefer pair.deinit();
            try self.renderer.recoverWithContext(pair.context, pair.surface);
            owner.publish(pair.context, request.hint);
        }
        self.renderer.setSubpixelLayout(self.bgr);
        try self.apply();
    }
};

test "linux native policy device number preserves sysfs major and minor" {
    const t = std.testing;
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    for (0..1024) |_| {
        const major = rng.random().int(u32);
        const minor = rng.random().int(u32);
        const pair = linux.helpers.deviceNumbers(deviceNumber(major, minor));
        try t.expectEqual(major, pair.major);
        try t.expectEqual(minor, pair.minor);
    }
}
test "linux native policy non-blocking recovery gate coalesces retries" {
    const t = std.testing;
    var recovery = Recovery{};
    const now = std.Io.Timestamp.zero;
    try t.expect(!recovery.ready(now));
    for (1..350) |n| try t.expect(!recovery.ready(now.addDuration(.fromMilliseconds(@intCast(n)))));
    try t.expect(recovery.ready(now.addDuration(.fromMilliseconds(350))));
    try t.expect(!recovery.ready(now.addDuration(.fromMilliseconds(351))));
    try t.expect(recovery.ready(now.addDuration(.fromMilliseconds(700))));
}
test "linux native policy XCB surface and Wayland mailbox request" {
    const t = std.testing;
    var token: u64 = 0;
    const x = Request.fromX11(t.io, .{ .connection = @ptrCast(&token), .display = @ptrCast(&token), .window = 23, .screen = 7, .visual_id = 1, .size = .{ .width = .init(123), .height = .init(33) }, .bgr = true });
    try t.expect(x.source == .xcb and x.source.xcb.window == 23 and x.source.xcb.screen == 7);
    try t.expect(x.bgr and !x.config.transparent and x.hint == null);
    const wl = Request.fromWayland(t.io, .{ .display = &token, .surface = &token, .shm = &token, .size = x.config.size, .compositor_device = null, .compositor_gpu = .{ .vendor_id = 7, .device_id = 23 } });
    try t.expect(wl.source == .wayland and wl.config.transparent);
    try t.expectEqual(@as(u32, gpu.abi.WGPUPresentMode_Mailbox), wl.config.preferred_present_mode.?);
    try t.expectEqual(Hint{ .vendor_id = 7, .device_id = 23 }, wl.hint.?);
}
fn graphicsOwnership(a: Allocator) !void {
    var path = [_]u8{ 'l', 'i', 'b' };
    const pool = try Graphics.create(a, std.testing.io, .{ .library_path = &path });
    defer pool.release();
    path[0] = 'x';
    try std.testing.expectEqualStrings("lib", pool.options.library_path);
}
test "linux native policy graphics owner clones loader path under allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, graphicsOwnership, .{});
}
