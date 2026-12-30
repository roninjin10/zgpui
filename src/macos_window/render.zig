//! AppKit presentation and display scheduling. Zig rewrite under Apache-2.0
//! of zed-industries/gpui crates/gpui_platform_macos/src/window.rs.
const std = @import("std");
const n = @import("native.zig");
const g = @import("../geometry.zig");
const p = @import("../platform_types.zig");
const display = @import("../apple_display.zig");
const atlas = @import("../atlas.zig");
const Scene = @import("../scene.zig").Scene;
const W = @import("../macos_window.zig").MacWindow;
const Allocator = std.mem.Allocator;
const Id = n.Id;
const send = n.send;
pub const Executor = @import("../scheduler.zig").BackgroundExecutor;

pub const Image = struct {
    allocator: Allocator,
    extent: atlas.DeviceSize,
    bytes: []u8,
    pub fn size(self: Image) atlas.DeviceSize {
        return self.extent;
    }
    pub fn asBytes(self: Image) []const u8 {
        return self.bytes;
    }
    pub fn deinit(self: *Image) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};
pub const Specs = struct {
    allocator: Allocator,
    device_name: []const u8,
    driver_name: []const u8,
    driver_info: []const u8,
    is_software_emulated: bool,
    pub fn deinit(self: *Specs) void {
        self.allocator.free(self.device_name);
        self.allocator.free(self.driver_info);
        self.* = undefined;
    }
};

/// Strong atlas reference. Only the atlas survives renderer destruction.
/// Keep this owner alive for the lifetime of any copies of platform.
pub const RetainedAtlas = struct {
    platform: atlas.PlatformAtlas,
    context: Id,
    release: *const fn (Id) void,

    /// Take one owned reference, released via the pointed-to atlas's deinit.
    pub fn init(owner: anytype) RetainedAtlas {
        const Drop = struct {
            fn drop(ptr: Id) void {
                const value: @TypeOf(owner) = @ptrCast(@alignCast(ptr));
                value.deinit();
            }
        };
        return .{ .platform = owner.platform(), .context = owner, .release = Drop.drop };
    }
    pub fn deinit(self: *RetainedAtlas) void {
        self.release(self.context);
        self.* = undefined;
    }
};

/// Recovery replaces GPU resources while preserving the layer and atlas
/// identities that AppKit and the window's sprite painter have borrowed.
const Recovery = struct {
    lost: *const fn (Id) bool,
    reset: *const fn (Id) anyerror!void,
};

/// Owns one renderer. layer and sprite_atlas are borrowed through destruction.
/// draw borrows both a finished scene and the optional retained drawable.
pub const Renderer = struct {
    context: Id,
    layer: Id,
    destroy: *const fn (Id) void,
    recovery: ?Recovery = null,
    draw: *const fn (Id, *const Scene, ?Id) anyerror!void,
    resize: *const fn (Id, atlas.DeviceSize) void,
    transparency: *const fn (Id, bool) void,
    transaction: *const fn (Id, bool) void,
    sprite_atlas: *const fn (Id) atlas.PlatformAtlas,
    retain_atlas: ?*const fn (Id) RetainedAtlas = null,
    specs: *const fn (Id, Allocator) anyerror!Specs,
    image: *const fn (Id, *const Scene) anyerror!Image,

    /// Pass the metal.zig module and a borrowed metal.Context.
    pub fn init(comptime metal: type, a: Allocator, context: metal.Context, display_p3: bool) !Renderer {
        const Box = struct {
            allocator: Allocator,
            renderer: metal.MetalRenderer,
            fn cast(ctx: Id) *@This() {
                return @ptrCast(@alignCast(ctx));
            }
            fn drop(ctx: Id) void {
                const box = cast(ctx);
                box.renderer.deinit();
                box.allocator.destroy(box);
            }
            fn render(ctx: Id, scene: *const Scene, drawable: ?Id) !void {
                try cast(ctx).renderer.drawWithDrawable(scene, drawable);
            }
            fn lost(ctx: Id) bool {
                return cast(ctx).renderer.deviceLost();
            }
            fn reset(ctx: Id) !void {
                try cast(ctx).renderer.recoverDevice();
            }
            fn size(ctx: Id, value: atlas.DeviceSize) void {
                cast(ctx).renderer.updateDrawableSize(value);
            }
            fn transparent(ctx: Id, value: bool) void {
                cast(ctx).renderer.updateTransparency(value);
            }
            fn present(ctx: Id, value: bool) void {
                cast(ctx).renderer.setPresentsWithTransaction(value);
            }
            fn sprites(ctx: Id) atlas.PlatformAtlas {
                return cast(ctx).renderer.spriteAtlas().platform();
            }
            fn retainAtlas(ctx: Id) RetainedAtlas {
                return .init(cast(ctx).renderer.spriteAtlas().retain());
            }
            fn gpu(ctx: Id, alloc: Allocator) !Specs {
                const info = try cast(ctx).renderer.gpuSpecs(alloc);
                return .{
                    .allocator = info.allocator,
                    .is_software_emulated = info.is_software_emulated,
                    .device_name = info.device_name,
                    .driver_name = info.driver_name,
                    .driver_info = info.driver_info,
                };
            }
            fn capture(ctx: Id, scene: *const Scene) !Image {
                var result = try cast(ctx).renderer.renderToImage(scene);
                const alloc = result.allocator;
                const extent = result.size();
                return .{ .allocator = alloc, .extent = extent, .bytes = result.intoBytes() };
            }
        };
        const box = try a.create(Box);
        errdefer a.destroy(box);
        box.* = .{ .allocator = a, .renderer = try metal.MetalRenderer.init(context, false, display_p3) };
        errdefer box.renderer.deinit();
        const Atlas = @TypeOf(box.renderer.spriteAtlas().*);
        return .{
            .context = box,
            .layer = box.renderer.layer() orelse return error.MissingMetalLayer,
            .destroy = Box.drop,
            .recovery = if (@hasDecl(metal.MetalRenderer, "deviceLost") and @hasDecl(metal.MetalRenderer, "recoverDevice")) .{ .lost = Box.lost, .reset = Box.reset } else null,
            .draw = Box.render,
            .resize = Box.size,
            .transparency = Box.transparent,
            .transaction = Box.present,
            .sprite_atlas = Box.sprites,
            .retain_atlas = if (@hasDecl(Atlas, "retain")) Box.retainAtlas else null,
            .specs = Box.gpu,
            .image = Box.capture,
        };
    }
    pub fn deinit(self: *Renderer) void {
        self.destroy(self.context);
        self.* = undefined;
    }
};

/// A retained weak wake-up. It remains safe to call after MacWindow.deinit.
pub const Waker = struct {
    view: Id,
    pub fn wake(self: Waker) void {
        if (W.live(self.view)) |w| w.scheduleFrame();
    }
    pub fn deinit(self: *Waker) void {
        n.release(self.view);
        self.* = undefined;
    }
};

pub const Loop = struct {
    ca: ?display.DisplayLinkFrames = null,
    cv: ?display.WindowFrameSource = null,
    request: ?display.DrawableRequest = null,
    executor: ?Executor = null,
    profile: bool = false,
    transaction: bool = false,
    drawing: bool = false,
    force_render: bool = false,

    pub fn init(w: *W, executor: Executor, profile: bool) !Loop {
        var loop: Loop = .{ .profile = profile };
        if (n.atLeast(14, 0)) {
            loop.ca = try .init(.{ .receiver = w.view }, .{ .context = w, .call = tick });
            errdefer loop.ca.?.deinit();
            loop.request = try .init(w.allocator, w.io);
            loop.executor = executor.clone();
        }
        return loop;
    }
    pub fn deinit(self: *Loop) void {
        if (self.ca) |*link| link.deinit();
        if (self.cv) |*source| source.deinit();
        if (self.request) |*request| request.deinit();
        if (self.executor) |executor| executor.deinit();
        self.* = .{};
    }
    pub fn stop(self: *Loop) void {
        if (self.request) |*request| request.discard();
        if (self.ca) |*link| link.stop();
        if (self.cv) |*source| source.stop();
    }
    pub fn start(self: *Loop, w: *W) !void {
        if (w.closed or w.visibility() == .hidden) return self.stop();
        if (self.ca) |*link| return link.@"resume"();
        if (self.cv) |*source| source.stop();
        const monitor = w.display() orelse return;
        if (self.cv == null) self.cv = try .init(w.allocator, w, step, self.profile);
        try self.cv.?.start(monitor.display_id);
    }
    pub fn signal(self: *const Loop, w: *W) p.RequestFrameOptions {
        return .{ .signal_at = if (self.profile) .now(w.io, .awake) else null };
    }
    fn emitFrame(self: *Loop, w: *W, options: p.RequestFrameOptions) void {
        var requested = options;
        requested.force_render = requested.force_render or self.force_render;
        // Clear before invoking application code. A new loss in this draw
        // must survive until the following frame.
        self.force_render = false;
        _ = w.emit("request_frame", .{requested});
    }
    pub fn nativeFrame(self: *Loop, w: *W, options: p.RequestFrameOptions) void {
        if (!w.ready("request_frame") or self.transaction) return;
        self.transaction = true;
        const r = &w.renderer;
        r.transaction(r.context, true);
        self.stop();
        self.emitFrame(w, options);
        r.transaction(r.context, false);
        self.transaction = false;
        self.start(w) catch |err| w.report(err);
        w.views.afterFrame(w);
    }
    pub fn afterInput(self: *Loop, w: *W) void {
        const link = if (self.ca) |*link| link else return;
        if (!link.hasPendingWake() or !link.canDrawEarly() or !w.ready("request_frame")) return;
        var options = self.signal(w);
        options.signal_source = .local_schedule;
        link.clearPendingWake();
        self.emitFrame(w, options);
        w.views.afterFrame(w);
    }
    fn tick(ctx: ?Id) void {
        const w: *W = @ptrCast(@alignCast(ctx.?));
        w.retain();
        defer w.release();
        if (!w.ready("request_frame")) return;
        const link = if (w.loop.ca) |*value| value else return;
        const options = w.loop.signal(w);
        link.beginFrame();
        w.loop.emitFrame(w, options);
        if (w.closed) return;
        if (link.hasPendingWake()) {
            w.loop.request.?.prefetch(w.renderer.layer, w.loop.executor.?) catch |err| w.report(err);
        } else w.loop.request.?.discard();
        _ = link.endFrame();
        w.views.afterFrame(w);
    }
    fn step(ctx: ?Id) callconv(.c) void {
        const w: *W = @ptrCast(@alignCast(ctx.?));
        w.retain();
        defer w.release();
        if (!w.ready("request_frame")) return;
        const signal_value = w.loop.cv.?.takeSignal();
        const options: p.RequestFrameOptions = if (signal_value) |s| .{ .signal_at = s.at, .signal_source = s.source } else .{};
        w.loop.emitFrame(w, options);
        w.views.afterFrame(w);
    }
    pub fn updateSize(_: *Loop, w: *W, new_size: ?g.Size(g.Pixels)) void {
        const scale = w.scaleFactor();
        const r = &w.renderer;
        if (new_size == null) send(void, r.layer, "setContentsScale:", .{@as(f64, scale)});
        r.resize(r.context, (new_size orelse w.contentSize()).toDevicePixels(scale));
        _ = w.emit("resize", .{ w.contentSize(), scale });
    }
    fn recover(self: *Loop, w: *W, acquired: *display.Acquired, recovery: Recovery) p.DrawOutcome {
        // The mailbox has finished nextDrawable. Drop its old drawable
        // before changing the device on the same CAMetalLayer.
        acquired.deinit();
        acquired.* = .synchronous;
        recovery.reset(w.renderer.context) catch |err| {
            w.report(err);
            return .deferred;
        };
        // A simple presentation retry would reuse stale atlas tile IDs.
        self.force_render = true;
        return .deferred;
    }

    pub fn draw(self: *Loop, w: *W, scene: *const Scene) !p.DrawOutcome {
        if (w.closed) return error.WindowClosed;
        if (self.drawing) return error.ReentrantDraw;
        self.drawing = true;
        defer self.drawing = false;
        const r = &w.renderer;
        var acquired: display.Acquired = if (self.request) |*request|
            try request.forLayer(r.layer, self.transaction, self.executor.?)
        else
            .synchronous;
        defer acquired.deinit();
        if (acquired == .pending) return .deferred;
        // A lost device can stop returning drawables altogether.
        if (r.recovery) |recovery| {
            if (recovery.lost(r.context)) return self.recover(w, &acquired, recovery);
        }
        if (acquired == .failed) {
            w.report(error.DrawableUnavailable);
            return .deferred;
        }
        var plan = try w.views.plan(w, scene.native_views.items);
        defer plan.deinit();
        r.draw(r.context, scene, if (acquired == .drawable) acquired.drawable else null) catch |err| {
            if (err == error.DeviceLost) {
                if (r.recovery) |recovery| return self.recover(w, &acquired, recovery);
            }
            w.report(err);
            return .deferred;
        };
        if (self.ca) |*link| link.didPresent();
        if (!w.closed) w.views.updateBackground(w, scene.native_views.items);
        if (!w.closed) plan.apply(w);
        return .presented;
    }
};

fn backing(obj: Id, cmd: n.Sel) callconv(.c) ?Id {
    const w = W.live(obj) orelse return n.super(?Id, obj, n.class("NSView"), cmd, .{});
    return w.renderer.layer;
}
fn properties(obj: Id, _: n.Sel) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    w.loop.updateSize(w, null);
}
fn setSize(obj: Id, cmd: n.Sel, value: n.Size) callconv(.c) void {
    const w = W.acquire(obj) orelse return n.super(void, obj, n.class("NSView"), cmd, .{value});
    defer w.release();
    if (n.frame(obj).size.pixels().eql(value.pixels())) return;
    n.super(void, obj, n.class("NSView"), cmd, .{value});
    if (!w.closed) w.loop.updateSize(w, value.pixels());
}
fn displayLayer(obj: Id, _: n.Sel, _: Id) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    w.loop.nativeFrame(w, w.loop.signal(w));
}
pub fn addMethods(c: Id) !void {
    try n.protocol(c, "CALayerDelegate");
    try n.add(c, "makeBackingLayer", &backing, "@@:");
    try n.add(c, "viewDidChangeBackingProperties", &properties, "v@:");
    try n.add(c, "setFrameSize:", &setSize, "v@:{CGSize=dd}");
    try n.add(c, "displayLayer:", &displayLayer, "v@:@");
}
