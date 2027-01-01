//! One browser window per document. Callback slots can replace themselves
//! during delivery. The platform retains the window for each event, and
//! retained frame wakers become inert when the window is released.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const h = @import("host.zig");
const keys = @import("../keystroke.zig");
const input = @import("../input.zig");
const Handler = @import("../application/text_input.zig").Handler;
const tr = @import("event_translation.zig");
const events = @import("events.zig");
const viewport = @import("viewport.zig");
const render = @import("renderer.zig");
const owner_api = @import("platform.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const W = WebWindow;
const HandlerSlot = @import("../input/slot.zig").HandlerSlot(p.AnyInputHandler);
const Callbacks = struct {
    frame: p.Slot(p.FrameCallback) = .{},
    input: p.Slot(p.InputCallback) = .{},
    active: p.Slot(p.BoolCallback) = .{},
    visibility: p.Slot(p.VisibilityCallback) = .{},
    hover: p.Slot(p.BoolCallback) = .{},
    resize: p.Slot(p.ResizeCallback) = .{},
    moved: p.Slot(p.VoidCallback) = .{},
    close: p.Slot(p.VoidCallback) = .{},
    should_close: p.Slot(p.PredicateCallback) = .{},
    appearance: p.Slot(p.VoidCallback) = .{},
    visual: p.Slot(p.VoidCallback) = .{},
    insets: p.Slot(p.InsetsCallback) = .{},
    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
};
const Anchor = struct {
    allocator: A,
    window: ?*W = null,
    refs: usize = 1,
    fn release(self: *Anchor) void {
        self.refs -= 1;
        if (self.refs == 0) self.allocator.destroy(self);
    }
    fn wake(raw: ?*anyopaque, _: p.FrameWaker.Args) !void {
        const self: *Anchor = @ptrCast(@alignCast(raw.?));
        if (self.window) |window| try window.scheduleFrame();
    }
    fn drop(raw: ?*anyopaque) void {
        const self: *Anchor = @ptrCast(@alignCast(raw.?));
        self.release();
    }
};
pub const WebWindow = struct {
    a: A,
    host: h.Host,
    owner: *owner_api.WebPlatform,
    id: t.WindowId,
    anchor: *Anchor,
    renderer: render.Renderer,
    callbacks: Callbacks = .{},
    events: events.State = .{},
    handler: HandlerSlot = .{},
    viewport: viewport.WebViewport = .{},
    physical: p.DeviceSize,
    current_title: []u8 = &.{},
    background: t.WindowBackgroundAppearance = .@"opaque",
    active: bool = false,
    touch: bool = false,
    hovered: bool = false,
    fullscreen: bool = false,
    dark: bool = false,
    hidden: bool = false,
    frame_pending: bool = false,
    graphics_lost: bool = false,
    force_render: bool = true,
    closed: bool = false,
    pub fn open(owner: *owner_api.WebPlatform, id: t.WindowId) !p.PlatformWindow {
        const a = owner.a;
        const host = owner.host;
        if (host.call(.attach, .{
            .id = owner.canvas_id,
            .flags = @intFromBool(tr.appleKeyboard(owner.info.os)),
        }) == 0) return error.CanvasUnavailable;
        errdefer host.send(.detach, .{});
        var vp = viewport.WebViewport{};
        // The WebGPU device is prepared before startup. WebGL reports its
        // limit once Renderer.init has acquired the context below.
        const gpu_limit = host.call(.render_info, .{});
        if (gpu_limit >= 1024 and gpu_limit <= 65536) vp.max_dimension = @floatCast(gpu_limit);
        _ = vp.update(host);
        const flags = vp.sample.flags;
        const anchor = try a.create(Anchor);
        anchor.* = .{ .allocator = a };
        errdefer anchor.release();
        var renderer = try render.Renderer.init(a, host, owner.canvas_id, vp.sample.physical(), owner.preference, owner.factory);
        errdefer renderer.deinit(a);
        if (renderer == .gl) {
            vp.max_dimension = @floatFromInt(renderer.gl.store.backend.maxTextureDimension().value);
            vp.sample.constrain(vp.max_dimension);
        }
        const size = vp.sample.physical();
        const result = try p.PlatformWindow.initOwned(a, W{ .a = a, .host = host, .owner = owner, .id = id, .anchor = anchor, .renderer = renderer, .viewport = vp, .physical = size, .active = flags & 1 != 0, .hidden = flags & 2 != 0, .dark = flags & 4 != 0, .touch = flags & 8 != 0, .fullscreen = flags & 16 != 0 });
        anchor.window = from(result);
        return result;
    }
    pub fn from(window: p.PlatformWindow) *W {
        return @ptrCast(@alignCast(window.impl.context));
    }
    pub fn deinit(self: *W) void {
        self.owner.window = null;
        self.owner.lifecycle = .closed;
        self.anchor.window = null;
        self.anchor.release();
        self.host.send(.detach, .{});
        self.callbacks.deinit();
        self.events.deinit(self.a);
        self.handler.deinit();
        self.renderer.deinit(self.a);
        self.a.free(self.current_title);
        self.* = undefined;
    }
    /// Borrowed until the next callback. Use borrowEditor for an operation
    /// that can enter application code or paint another frame.
    pub fn editor(self: *W) ?*Handler {
        return if (self.handler.value) |box| box.get(Handler) else null;
    }
    pub const EditorAccess = struct {
        handler: *Handler,
        box: HandlerSlot.Borrow,
        pub fn deinit(self: *EditorAccess) void {
            self.box.deinit();
        }
    };
    pub fn borrowEditor(self: *W) ?EditorAccess {
        const handler = self.editor() orelse return null;
        return .{ .handler = handler, .box = self.handler.borrow().? };
    }
    pub fn syncIme(self: *W) void {
        self.host.send(.sync, .{});
    }
    pub fn hover(self: *W, value: bool) void {
        if (self.hovered == value) return;
        self.hovered = value;
        _ = self.callbacks.hover.invoke(.{value});
    }
    pub fn deliver(self: *W, op: h.Event, packet: h.Packet) !bool {
        if (self.closed) return false;
        switch (op) {
            .frame => {
                self.frame_pending = false;
                if (self.hidden or self.graphics_lost) return false;
                const changed = self.prepareFrame();
                if (!self.viewport.sample.presentable()) return false;
                const options = t.RequestFrameOptions{ .signal_at = h.timestamp(packet.time), .force_render = self.force_render or changed };
                self.force_render = false;
                _ = self.callbacks.frame.invoke(.{options});
            },
            .viewport => {
                if (packet.flags & 1 == 0) {
                    try self.scheduleFrame();
                } else {
                    // ResizeObserver runs between layout and paint. Submit
                    // immediately to avoid stretching the previous framebuffer.
                    // Preserve any independently scheduled rAF wakeup.
                    if (!self.prepareFrame()) return false;
                    if (self.hidden or self.graphics_lost or !self.viewport.sample.presentable()) {
                        self.force_render = true;
                        return false;
                    }
                    self.force_render = false;
                    _ = self.callbacks.frame.invoke(.{t.RequestFrameOptions{ .require_presentation = true, .force_render = true }});
                }
            },
            .redraw => {
                // WebGL recreates its context on webglcontextrestored and
                // requests a full redraw. WebGPU requires a new device.
                if (self.renderer == .gl) self.graphics_lost = false;
                self.force_render = true;
                try self.scheduleFrame();
            },
            .focus => {
                const value = packet.flags != 0;
                if (self.active != value) {
                    self.active = value;
                    _ = self.callbacks.active.invoke(.{value});
                }
            },
            .visibility => {
                const value = packet.flags == 0;
                if (self.hidden != value) {
                    self.hidden = value;
                    _ = self.callbacks.visibility.invoke(.{self.visibility()});
                    if (!self.hidden) {
                        self.force_render = true;
                        try self.scheduleFrame();
                    }
                }
            },
            .fullscreen => {
                self.fullscreen = packet.flags != 0;
                self.force_render = true;
                try self.scheduleFrame();
            },
            .appearance => {
                self.dark = packet.flags != 0;
                _ = self.callbacks.appearance.invoke(.{});
            },
            .hover => self.hover(packet.flags != 0),
            .close => {
                if (!(self.callbacks.should_close.invoke(.{}) orelse true)) return true;
                self.closed = true;
                _ = self.callbacks.close.invokeOnce(.{});
            },
            else => return events.dispatch(self, op, packet),
        }
        return false;
    }
    pub fn windowHandle(self: *W) !p.NativeWindowHandle {
        return .{ .web = self.owner.canvas_id };
    }
    pub fn displayHandle(_: *W) !p.NativeDisplayHandle {
        return .web;
    }
    pub fn bounds(self: *W) p.Bounds {
        return .init(.{}, self.contentSize());
    }
    pub fn isMaximized(_: *W) bool {
        return false;
    }
    pub fn windowBounds(self: *W) t.WindowBounds {
        return .{ .windowed = self.bounds() };
    }
    pub fn contentSize(self: *W) p.Size {
        return self.viewport.sample.size();
    }
    pub fn resize(self: *W, size: p.Size) !void {
        self.host.send(.resize, .{ .w = size.width.value, .h = size.height.value });
        try self.scheduleFrame();
    }
    pub fn scaleFactor(self: *W) f32 {
        return self.viewport.sample.dpr;
    }
    pub fn appearance(self: *W) t.WindowAppearance {
        return if (self.dark) .dark else .light;
    }
    pub fn display(self: *W) ?p.PlatformDisplay {
        return self.owner.primaryDisplay();
    }
    pub fn mousePosition(self: *W) p.Point {
        return self.events.mouse;
    }
    pub fn modifiers(self: *W) keys.Modifiers {
        return self.events.mods;
    }
    pub fn capslock(self: *W) keys.Capslock {
        return self.events.caps;
    }
    pub fn setInputHandler(self: *W, value: p.AnyInputHandler) void {
        self.handler.replace(value);
    }
    pub fn takeInputHandler(self: *W) ?p.AnyInputHandler {
        return self.handler.take();
    }
    pub fn setTextInputConfiguration(self: *W, cfg: input.TextInputConfiguration) void {
        @import("ime_mirror.zig").ImeMirror.configure(self.host, cfg);
    }
    pub fn showKeyboard(self: *W) void {
        if (self.touch) {
            self.viewport.hold(self.host);
            self.events.ime.virtual = true;
        }
        self.host.send(.ime, .{ .flags = if (self.touch) 1 else 3 });
        self.syncIme();
    }
    pub fn showSoftKeyboard(self: *W) void {
        if (self.touch) self.showKeyboard();
    }
    pub fn hideSoftKeyboard(self: *W) void {
        if (!self.touch) return;
        self.viewport.release(self.host);
        self.events.ime.virtual = false;
        self.host.send(.ime, .{ .flags = 2 });
    }
    pub fn textInputStateChanged(self: *W, change: input.TextInputStateChange) void {
        switch (change) {
            .focus_gained => self.showKeyboard(),
            .focus_lost => if (self.touch) self.hideSoftKeyboard() else self.host.send(.ime, .{ .flags = 4 }),
            else => self.syncIme(),
        }
    }
    pub fn updateImePosition(self: *W, b: p.Bounds) void {
        self.host.send(.ime, .{ .flags = 5, .x = b.origin.x.value, .y = b.bottom().value });
    }
    pub fn visualViewportBounds(self: *W) p.Bounds {
        return self.viewport.visible;
    }
    pub fn insets(self: *W) t.WindowInsets {
        return self.viewport.insets;
    }
    pub fn prepareFrame(self: *W) bool {
        const old = self.viewport.sample;
        const previous = self.viewport.insets;
        const changed = self.viewport.update(self.host);
        if (!previous.eql(self.viewport.insets)) _ = self.callbacks.insets.invoke(.{self.viewport.insets});
        if (changed) _ = self.callbacks.visual.invoke(.{});
        const now = self.viewport.sample;
        const resized = old.dpr != now.dpr or !std.meta.eql(old.size(), now.size()) or !std.meta.eql(old.physical(), now.physical());
        if (resized) _ = self.callbacks.resize.invoke(.{ now.size(), now.dpr });
        return changed or resized;
    }
    pub fn prompt(_: *W, _: t.PromptLevel, _: Str, _: ?Str, _: []const t.PromptButton) ?p.PromptTask {
        return null;
    }
    pub fn activate(self: *W) void {
        self.active = true;
        self.host.send(.focus, .{});
    }
    pub fn isActive(self: *W) bool {
        return self.active;
    }
    pub fn visibility(self: *W) t.WindowVisibility {
        return if (self.hidden) .hidden else .visible;
    }
    pub fn isHovered(self: *W) bool {
        return self.hovered;
    }
    pub fn backgroundAppearance(self: *W) t.WindowBackgroundAppearance {
        return self.background;
    }
    pub fn setBackgroundAppearance(self: *W, value: t.WindowBackgroundAppearance) void {
        self.background = value;
    }
    pub fn getTitle(self: *W) Str {
        const n = self.host.call(.title, .{ .flags = 1 });
        if (n >= 0 and n <= std.math.maxInt(u32)) {
            const buf = self.a.alloc(u8, @intFromFloat(n)) catch return self.current_title;
            self.host.send(.title, .{ .flags = 2, .out = buf });
            self.a.free(self.current_title);
            self.current_title = buf;
        }
        return self.current_title;
    }
    pub fn setTitle(self: *W, value: Str) !void {
        const copy = try self.a.dupe(u8, value);
        self.host.send(.title, .{ .text = copy });
        self.a.free(self.current_title);
        self.current_title = copy;
    }
    pub fn minimize(_: *W) void {}
    pub fn zoom(_: *W) !void {}
    pub fn toggleFullscreen(self: *W) !void {
        if (self.host.call(.fullscreen, .{}) == 0) return error.FullscreenUnsupported;
    }
    pub fn isFullscreen(self: *W) bool {
        return self.fullscreen;
    }
    pub fn frameWaker(self: *W) !?p.FrameWaker {
        self.anchor.refs += 1;
        return .{ .context = self.anchor, .call = Anchor.wake, .release = Anchor.drop };
    }
    pub fn scheduleFrame(self: *W) !void {
        if (self.frame_pending or self.closed or self.hidden or self.graphics_lost) return;
        self.frame_pending = true;
        if (self.host.call(.raf, .{}) == 0) {
            self.frame_pending = false;
            return error.FrameUnavailable;
        }
    }
    pub fn onRequestFrame(self: *W, value: p.FrameCallback) void {
        self.callbacks.frame.replace(value);
        self.scheduleFrame() catch {};
    }
    pub fn onInput(self: *W, v: p.InputCallback) void {
        self.callbacks.input.replace(v);
    }
    pub fn onActiveStatusChange(self: *W, v: p.BoolCallback) void {
        self.callbacks.active.replace(v);
    }
    pub fn onVisibilityChange(self: *W, v: p.VisibilityCallback) void {
        self.callbacks.visibility.replace(v);
    }
    pub fn onHoverStatusChange(self: *W, v: p.BoolCallback) void {
        self.callbacks.hover.replace(v);
    }
    pub fn onResize(self: *W, v: p.ResizeCallback) void {
        self.callbacks.resize.replace(v);
    }
    pub fn onMoved(self: *W, v: p.VoidCallback) void {
        self.callbacks.moved.replace(v);
    }
    pub fn onDisplayChanged(_: *W, v: p.VoidCallback) void {
        p.discard(v);
    }
    pub fn onShouldClose(self: *W, v: p.PredicateCallback) void {
        self.callbacks.should_close.replace(v);
    }
    pub fn onClose(self: *W, v: p.VoidCallback) void {
        self.callbacks.close.replace(v);
    }
    pub fn onAppearanceChanged(self: *W, v: p.VoidCallback) void {
        self.callbacks.appearance.replace(v);
    }
    pub fn onVisualViewportChanged(self: *W, v: p.VoidCallback) void {
        self.callbacks.visual.replace(v);
    }
    pub fn onInsetsChanged(self: *W, v: p.InsetsCallback) void {
        self.callbacks.insets.replace(v);
    }
    fn present(self: *W, scene: *const p.Scene) !void {
        const target = self.viewport.sample.physical();
        if (!std.meta.eql(target, self.physical)) {
            try self.renderer.resize(target);
            self.physical = target;
        }
        try self.renderer.updateTransparency(self.background != .@"opaque");
        try self.renderer.draw(scene);
    }
    pub fn draw(self: *W, scene: *const p.Scene) t.DrawOutcome {
        if (self.graphics_lost or !self.viewport.sample.presentable()) return .deferred;
        self.present(scene) catch |err| {
            // The frame pacer retries every deferred draw. Stop requesting
            // animation frames until restoration can make progress.
            if (err == error.DeviceLost and self.renderer == .gpu) {
                self.graphics_lost = true;
                std.log.warn("WebGPU device lost. Reload the page to resume rendering.", .{});
            } else if (err == error.GraphicsUnavailable and self.renderer == .gl) {
                self.graphics_lost = true;
            } else std.log.warn("Browser presentation failed ({s})", .{@errorName(err)});
            return .deferred;
        };
        self.host.send(.presented, .{});
        return .presented;
    }
    pub fn spriteAtlas(self: *W) p.PlatformAtlas {
        return self.renderer.spriteAtlas();
    }
    pub fn isSubpixelRenderingSupported(self: *W) bool {
        return self.renderer == .gpu and self.renderer.gpu.subpixel(self.renderer.gpu.context);
    }
    pub fn gpuSpecs(self: *W) !?p.GpuSpecs {
        return self.renderer.gpuSpecs();
    }
    pub fn windowDecorations(_: *W) t.Decorations {
        return .server;
    }
    pub fn windowControls(_: *W) t.WindowControls {
        return .{ .fullscreen = true, .maximize = false, .minimize = false, .window_menu = false };
    }
};
