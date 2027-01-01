//! Offscreen windows and frame preparation. Zig rewrite under Apache-2.0 of
//! crates/gpui_visual_tests/src/{scene,render}.rs. No desktop window or event loop.
const std = @import("std");
const os = @import("builtin").os.tag;
const Allocator = std.mem.Allocator;
const ui = @import("../window.zig");
const W = ui.Window;
const App = @import("../app.zig").App;
const g = @import("../geometry.zig");
const s = @import("scene.zig");
const fonts = @import("fonts.zig");
const ts = @import("../text_system.zig");
const clock = @import("../scheduler.zig");
const Image = @import("png.zig").RgbaImage;
const Point = g.Point(g.Pixels);
const Size = g.Size(g.Pixels);
const AnyView = W.Views.AnyView;
const Backend = switch (os) {
    .macos => @import("../apple_text.zig").Backend,
    .windows => @import("../windows_text.zig").Backend,
    .linux, .freebsd => @import("../linux_text.zig").Backend,
    else => void,
};
const Driver = switch (os) {
    .macos => @import("../metal.zig").MetalHeadlessRenderer,
    .windows => @import("../d3d11.zig").D3D11HeadlessRenderer,
    .linux, .freebsd => *@import("../wgpu.zig").WgpuHeadlessRenderer,
    else => void,
};
// GPUI's WgpuContext::new_headless shares the device, never the atlas,
// between captures. Limit the retained reference to this renderer's lifetime.
const uses_wgpu = os == .linux or os == .freebsd;
const Device = if (uses_wgpu) @import("../wgpu.zig").WgpuContext else opaque {};
fn openDriver(a: Allocator, device: *?*Device) !Driver {
    return switch (os) {
        .macos, .windows => Driver.init(a),
        .linux, .freebsd => blk: {
            if (device.*) |ctx| {
                if (!ctx.deviceLost()) break :blk try @import("../wgpu.zig").WgpuHeadlessRenderer.create(a, ctx);
                ctx.release();
                device.* = null;
            }
            const fresh = try Device.create(a, if (std.c.getenv("ZGPUI_WGPU_LIBRARY")) |path| .{ .library_path = std.mem.span(path) } else .{});
            errdefer fresh.release();
            const driver = try @import("../wgpu.zig").WgpuHeadlessRenderer.create(a, fresh);
            device.* = fresh;
            break :blk driver;
        },
        else => error.UnsupportedPlatform,
    };
}

pub const ViewCaching = enum { uncached, cached };
pub const Redraw = enum { forced, when_needed };
pub const InitialWindow = union(enum) {
    as_captured,
    larger: Size,
    at_scale: f32,
    with_rem_size: g.Pixels,
};
pub const RenderOptions = struct {
    redraw: Redraw = .forced,
    initial_window: InitialWindow = .as_captured,
    /// Logical top-left inset. The viewport grows by this amount.
    offset: Point = .{},
    /// Cached captures notify only the host after recording the full frame.
    caching: ViewCaching = .uncached,
};
/// The frame name borrows the scene specification. The image and stem are owned.
pub const RenderedImage = struct {
    frame: s.FrameName,
    file_stem: []u8,
    image: Image,
    pub fn deinit(self: *RenderedImage) void {
        self.image.allocator.free(self.file_stem);
        self.image.deinit();
        self.* = undefined;
    }
};
/// Release a result from render, renderWith, or renderInSequence.
pub fn freeImages(a: Allocator, images: anytype) void {
    for (images) |*image| image.deinit();
    a.free(images);
}

/// Transient access to the same root and window across ordered frame actions.
/// Input coordinates are local to the scene. The host applies the offset.
pub const FrameContext = struct {
    window: *W,
    view: *const AnyView,
    offset: Point,
    session: *Session,
    fn dispatch(self: *FrameContext, event: @import("../interactive.zig").PlatformInput) !void {
        _ = try self.window.dispatchEvent(&event);
        try self.session.pump();
    }
    pub fn moveMouse(self: *FrameContext, position: Point) !void {
        try self.dispatch(.{ .mouse_move = .{ .position = position.add(self.offset) } });
    }
    pub fn dragMouse(self: *FrameContext, position: Point) !void {
        try self.dispatch(.{ .mouse_move = .{ .position = position.add(self.offset), .pressed_button = .left } });
    }
    pub fn mouseDown(self: *FrameContext, position: Point) !void {
        try self.dispatch(.{ .mouse_down = .{ .position = position.add(self.offset), .click_count = 1 } });
    }
    pub fn mouseUp(self: *FrameContext, position: Point) !void {
        try self.dispatch(.{ .mouse_up = .{ .position = position.add(self.offset), .click_count = 1 } });
    }
    pub fn pressKey(self: *FrameContext, name: []const u8) !void {
        var key = try @import("../keystroke.zig").Keystroke.parse(self.window.allocator, name);
        defer key.deinit(self.window.allocator);
        try self.dispatch(.{ .key_down = .{ .keystroke = key } });
        try self.dispatch(.{ .key_up = .{ .keystroke = key } });
    }
    pub fn advanceClock(self: *FrameContext, duration: std.Io.Duration) !void {
        try self.session.owner.runtime.scheduler().advanceClock(duration);
        try self.session.pump();
    }
    /// update receives (*T, *Window, *Context(T)) after checking the erased root type.
    pub fn updateView(self: *FrameContext, comptime T: type, update: anytype) !void {
        var erased = try self.view.clone();
        var entity = erased.downcast(T) catch |err| {
            erased.deinit();
            return err;
        };
        defer entity.deinit();
        const Adapter = struct {
            window: *W,
            callback: if (@typeInfo(@TypeOf(update)) == .@"fn") *const @TypeOf(update) else @TypeOf(update),
            pub fn call(ctx: *@This(), value: *T, cx: *@import("../app.zig").Context(T)) anyerror!void {
                return @import("../entity.zig").invoke(ctx.callback, .{ value, ctx.window, cx });
            }
        };
        var adapter = Adapter{ .window = self.window, .callback = update };
        try entity.update(self.window.app, &adapter);
        try self.session.pump();
    }
    pub fn updateWindow(self: *FrameContext, callback: anytype) !void {
        try @import("../element/common.zig").unwrap(@import("../entity.zig").invoke(callback, .{ self.window, self.window.app }));
        try self.session.pump();
    }
    const V = @import("cells.zig").SceneView;
    const point = @import("cells.zig").point;
    pub fn resting(self: *FrameContext) !void {
        try self.moveMouse(point(124, 148));
    }
    fn scrollPanel(self: *FrameContext, x: f32, delta: f32) !void {
        try self.dispatch(.{ .scroll = .{ .position = point(x, 148).add(self.offset), .delta = .{ .pixels = point(0, delta) } } });
    }
    pub fn scrolled(self: *FrameContext) !void {
        try self.scrollPanel(124, -50);
    }
    pub fn row_inserted(self: *FrameContext) !void {
        try self.updateView(V, struct {
            fn insert(v: *V, w: *W, _: *@import("../app.zig").Context(V)) !void {
                try v.panels.?.update(w.app, insertRow);
            }
            fn insertRow(v: *V, cx: *@import("../app.zig").Context(V)) void {
                v.inserted = true;
                cx.notify();
            }
        }.insert);
    }
    pub fn covered(self: *FrameContext) !void {
        try self.showModal();
    }
    pub fn uncovered(self: *FrameContext) !void {
        try self.updateView(V, struct {
            fn close(v: *V, _: *W, cx: *@import("../app.zig").Context(V)) void {
                v.show_modal = false;
                cx.notify();
            }
        }.close);
    }
    pub fn uniform_list_scrolled(self: *FrameContext) !void {
        try self.moveMouse(point(308, 148));
        try self.scrollPanel(308, -100);
    }
    pub fn list_scrolled(self: *FrameContext) !void {
        try self.moveMouse(point(492, 148));
        try self.scrollPanel(492, -100);
    }
    pub fn normal(_: *FrameContext) !void {}
    fn waitForTip(self: *FrameContext, position: Point) !void {
        try self.moveMouse(position);
        try self.advanceClock(.fromMilliseconds(1000));
    }
    pub fn tooltip(self: *FrameContext) !void {
        try self.waitForTip(point(60, 72));
    }
    pub fn tooltip_in_corner(self: *FrameContext) !void {
        try self.waitForTip(point(520, 336));
    }
    pub fn tooltip_too_wide(self: *FrameContext) !void {
        try self.waitForTip(point(300, 248));
    }
    pub fn drag(self: *FrameContext) !void {
        try self.moveMouse(point(60, 248));
        try self.mouseDown(point(60, 248));
        try self.dispatch(.{ .mouse_move = .{ .position = point(140, 300).add(self.offset), .pressed_button = .left } });
    }
    pub fn menu(self: *FrameContext) !void {
        try self.mouseUp(point(140, 300));
        try self.showModal();
        try self.moveMouse(point(60, 108));
    }
    const button: Point = .init(g.px(236), g.px(92));
    pub fn hoverButton(self: *FrameContext) !void {
        try self.moveMouse(button);
    }
    pub fn pressButton(self: *FrameContext) !void {
        try self.mouseDown(button);
    }
    pub fn focusField(self: *FrameContext) !void {
        try self.mouseUp(button);
        try self.moveMouse(.init(g.px(4), g.px(4)));
        try self.pressKey("tab");
        self.window.focusNext();
        try self.session.pump();
    }
    pub fn showModal(self: *FrameContext) !void {
        try self.updateView(V, V.openModal);
    }
    pub fn advance250(self: *FrameContext) !void {
        try self.advanceClock(.fromMilliseconds(250));
    }
    pub fn advance500(self: *FrameContext) !void {
        try self.advanceClock(.fromMilliseconds(500));
    }
};

/// Owns a pinned application, deterministic scheduler and native font registry.
/// Rendered pixels are caller-owned and may outlive the renderer.
pub const SceneRenderer = struct {
    a: Allocator,
    runtime: clock.TestRuntime,
    cx: App,
    backend: Backend,
    system: ts.TextSystem,
    device: ?*Device,
    pub fn init(a: Allocator, io: std.Io) !*SceneRenderer {
        if (Backend == void) return error.UnsupportedPlatform;
        var device: ?*Device = null;
        errdefer {
            if (comptime uses_wgpu) {
                if (device) |ctx| ctx.release();
            }
        }
        var probe = try openDriver(a, &device);
        probe.deinit();
        var files = try fonts.bundledFonts(a, io);
        defer files.deinit();
        const renderer = try initText(a, io, &files.files, .platform);
        renderer.device = device;
        return renderer;
    }
    /// Explicit fixtures support offline scene inspection when CJK is unavailable.
    pub fn initWithFonts(a: Allocator, io: std.Io, files: []const []const u8) !*SceneRenderer {
        return initText(a, io, files, .isolated);
    }
    fn initText(a: Allocator, io: std.Io, files: []const []const u8, registry: fonts.Registry) !*SceneRenderer {
        if (Backend == void) return error.UnsupportedPlatform;
        const self = try a.create(SceneRenderer);
        errdefer a.destroy(self);
        self.a = a;
        self.device = null;
        self.runtime = try .init(a, io, .{});
        errdefer self.runtime.deinit();
        self.backend = try fonts.createBackend(Backend, a, io, registry);
        errdefer self.backend.deinit();
        self.system = try .init(a, io, self.backend.platform());
        errdefer self.system.deinit();
        try self.system.addFonts(files);
        self.cx = try App.init(a, io);
        errdefer self.cx.deinit();
        const local = self.runtime.scheduler().foreground();
        defer local.deinit();
        try @import("../animation.zig").install(&self.cx, local);
        try @import("../svg.zig").SvgServices.register(&self.cx, .empty, null, &self.system);
        return self;
    }
    pub fn deinit(self: *SceneRenderer) void {
        self.cx.deinit();
        self.system.deinit();
        self.backend.deinit();
        self.runtime.deinit();
        if (comptime uses_wgpu) {
            if (self.device) |ctx| ctx.release();
        }
        self.a.destroy(self);
    }
    /// Read every frame, in order, from a fresh headless window.
    pub fn render(self: *SceneRenderer, scene: s.SceneSpec, variant: s.Variant) ![]RenderedImage {
        return self.renderWith(scene, variant, .{});
    }
    /// The caller releases the returned slice with freeImages.
    pub fn renderWith(self: *SceneRenderer, scene: s.SceneSpec, variant: s.Variant, options: RenderOptions) ![]RenderedImage {
        var driver = try openDriver(self.a, &self.device);
        defer driver.deinit();
        var session = try Session.init(self, scene, scene.size, variant, options, driver.spriteAtlas());
        defer session.deinit();
        try session.settle();
        const images = try self.a.alloc(RenderedImage, scene.frames.len);
        errdefer self.a.free(images);
        var count: usize = 0;
        errdefer for (images[0..count]) |*image| image.deinit();
        for (images, scene.frames) |*image, frame| {
            try session.prepare(frame);
            const stem = try variant.fileStem(self.a, scene, frame);
            errdefer self.a.free(stem);
            image.* = .{ .frame = frame.name, .file_stem = stem, .image = try session.capture(&driver) };
            count += 1;
        }
        return images;
    }
    /// Replace views without replacing the window or atlas. No frame actions are applied.
    pub fn renderInSequence(self: *SceneRenderer, scenes: []const s.SceneSpec, variant: s.Variant) ![]Image {
        if (scenes.len == 0) return error.NoScenes;
        var extent = g.size(g.px(1), g.px(1));
        for (scenes) |scene| {
            extent.width.value = @max(extent.width.value, scene.size.width.value);
            extent.height.value = @max(extent.height.value, scene.size.height.value);
        }
        var driver = try openDriver(self.a, &self.device);
        defer driver.deinit();
        var session = try Session.init(self, scenes[0], extent, variant, .{}, driver.spriteAtlas());
        defer session.deinit();
        const images = try self.a.alloc(Image, scenes.len);
        errdefer self.a.free(images);
        var count: usize = 0;
        errdefer for (images[0..count]) |*image| image.deinit();
        for (images, scenes, 0..) |*image, spec, i| {
            if (i != 0) try session.replace(spec);
            try session.settle();
            image.* = try session.capture(&driver);
            count += 1;
        }
        return images;
    }
    /// Paint into the real Window and headless atlas without submitting GPU work.
    /// The callback may inspect the window and its borrowed scene until it returns.
    pub fn inspect(self: *SceneRenderer, spec: s.SceneSpec, variant: s.Variant, options: RenderOptions, observer: anytype) !void {
        var session = try Session.init(self, spec, spec.size, variant, options, null);
        defer session.deinit();
        try session.settle();
        for (spec.frames) |frame| {
            try session.prepare(frame);
            try session.deliverFrame();
            try @import("../element/common.zig").unwrap(@import("../entity.zig").invoke(observer, .{ spec, frame, session.window }));
        }
    }
};

const Session = struct {
    owner: *SceneRenderer,
    window: *W,
    view: AnyView,
    palette: s.Palette,
    options: RenderOptions,
    fn init(owner: *SceneRenderer, spec: s.SceneSpec, size: Size, variant: s.Variant, options: RenderOptions, atlas: ?@import("../atlas.zig").PlatformAtlas) !Session {
        const extent = g.size(size.width.add(options.offset.x), size.height.add(options.offset.y));
        const initial = options.initial_window;
        const viewport = if (initial == .larger) extent.add(initial.larger) else extent;
        const w = try W.create(&owner.cx, &owner.system, .{ .viewport = viewport, .sprite_atlas = atlas, .root_view = .fromU64(std.math.maxInt(u64)), .subpixel_supported = false });
        errdefer w.destroy();
        // TestAppContext::open_headless_window is hidden and unfocused.
        // A standalone Zig Window otherwise starts with the pointer at (0, 0).
        w.keyboard.setActive(false, .{}, .{});
        w.pointer.active = false;
        w.pointer.setHovered(false);
        _ = w.pointer.pointer.leave();
        const palette = variant.backdrop.palette();
        var view = try spec.build(palette, w, &owner.cx);
        errdefer view.deinit();
        try w.resize(viewport, if (initial == .at_scale) initial.at_scale else variant.scale);
        var session = Session{ .owner = owner, .window = w, .view = view, .palette = palette, .options = options };
        if (initial != .as_captured) {
            const original = w.remSize();
            if (initial == .with_rem_size) w.setRemSize(initial.with_rem_size);
            try session.settle();
            if (initial == .with_rem_size) w.setRemSize(original) else try w.resize(extent, variant.scale);
            try session.drawWhenNeeded();
        }
        return session;
    }
    fn replace(self: *Session, spec: s.SceneSpec) !void {
        const next = try spec.build(self.palette, self.window, &self.owner.cx);
        self.view.deinit();
        self.view = next;
        try self.owner.cx.flush();
    }
    fn deinit(self: *Session) void {
        self.window.destroy();
        self.view.deinit();
        self.owner.cx.startUpdate();
        self.owner.cx.finishUpdate();
    }
    pub fn call(self: *Session, _: *W, cx: *App) !@import("../div.zig").Div(W) {
        var root = (try @import("../div.zig").div(W, cx.allocator)).sizeFull().pl(self.options.offset.x).pt(self.options.offset.y).bg(self.palette.background).textColor(self.palette.text).fontFamily(fonts.UI_FONT).textSize(g.px(13));
        errdefer root.deinit();
        root.textStyle().font_fallbacks = fonts.fallbackFonts(&.{});
        const view = try self.view.clone();
        return if (self.options.caching == .cached) root.child(view.cached(@import("cells.zig").fullSize())) else root.child(view);
    }
    fn draw(self: *Session, refresh: bool) anyerror!void {
        if (refresh) self.window.refresh();
        _ = try self.window.render(self);
        try self.pump();
    }
    fn drain(self: *Session) !void {
        try self.owner.runtime.scheduler().run();
        try self.owner.cx.checkEffects();
    }
    /// Deliver at most one scheduled display tick. In particular, a callback
    /// that requests the following frame cannot advance the animation clock.
    fn deliverFrame(self: *Session) !void {
        if (!self.window.dirty) return;
        _ = try self.window.render(self);
        try self.owner.cx.checkEffects();
    }
    fn pump(self: *Session) anyerror!void {
        try self.drain();
        if (self.window.dirty) {
            try self.deliverFrame();
            try self.drain();
        }
    }
    fn drawWhenNeeded(self: *Session) !void {
        try self.drain();
        // Hover can require another layout. Bound the loop for animations.
        for (0..8) |_| {
            if (!self.window.dirty) break;
            try self.deliverFrame();
            try self.drain();
        }
    }
    fn settle(self: *Session) !void {
        try self.draw(true);
        try self.draw(true);
    }
    fn prepare(self: *Session, frame: s.Frame) !void {
        var cx = FrameContext{ .window = self.window, .view = &self.view, .offset = self.options.offset, .session = self };
        try frame.prepare(&cx);
        switch (self.options.redraw) {
            .forced => try self.draw(true),
            .when_needed => try self.drawWhenNeeded(),
        }
        if (self.options.caching == .cached) {
            try self.window.markViewDirty(self.window.root_view);
            try self.draw(false);
        }
    }
    fn capture(self: *Session, driver: *Driver) !Image {
        // TestAppContext::capture_screenshot delivers a scheduled tick,
        // without draining ready tasks or advancing virtual time.
        try self.deliverFrame();
        const extent = self.window.viewportSize().toDevicePixels(self.window.scaleFactor());
        const headless = if (os == .linux or os == .freebsd) driver.* else driver;
        var bgra = try headless.renderSceneToImage(self.window.scene(), extent);
        defer bgra.deinit();
        var result = try Image.init(self.owner.a, @intCast(extent.width.value), @intCast(extent.height.value));
        errdefer result.deinit();
        if (result.pixels.len != bgra.pixels().len) return error.InvalidReadback;
        for (result.pixels, bgra.pixels()) |*dst, src| dst.* = .{ src[2], src[1], src[0], src[3] };
        return result;
    }
};

// Read back actual CPU atlas texels along with the frame's GPU records.
// Ignore texture slot/packing choices, which legitimately change after eviction.
const atlas_api = @import("../atlas.zig");
const t = std.testing;
fn digest(a: Allocator, session: *Session, atlas: *atlas_api.PackedAtlas) !u64 {
    const scene = session.window.scene();
    var hasher = std.hash.Wyhash.init(17);
    inline for (.{ "quads", "shadows", "underlines" }) |name| hasher.update(std.mem.sliceAsBytes(@field(scene, name).items));
    for (scene.paths.items) |item| {
        hasher.update(std.mem.asBytes(&item.order));
        hasher.update(std.mem.asBytes(&item.paint));
        try t.expect(item.tileCount() != 0);
    }
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    inline for (.{ "monochrome_sprites", "subpixel_sprites", "polychrome_sprites" }) |name| {
        for (@field(scene, name).items) |sprite| {
            const tile = sprite.tile;
            try bytes.resize(a, tile.texture_id.kind.byteCount(tile.bounds.size.toGeometry()));
            try atlas.backend.readTile(tile, bytes.items);
            hasher.update(bytes.items);
            var stable = sprite;
            stable.tile.texture_id.index = 0;
            stable.tile.tile_id.value = 0;
            stable.tile.bounds.origin = .{ .x = .ZERO, .y = .ZERO };
            hasher.update(std.mem.asBytes(&stable));
        }
    }
    return hasher.final();
}

test "visual offscreen window matches TestWindow flags and delivers one scheduled frame at a time" {
    const owner = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer owner.deinit();
    const spec = s.catalog()[0];
    var session = try Session.init(owner, spec, spec.size, .{ .scale = 1.25, .backdrop = .light }, .{}, null);
    defer session.deinit();
    const window = session.window;
    try t.expect(!window.isWindowActive() and !window.keyboard.active);
    try t.expect(!window.pointer.hovered and window.pointer.pointer.position() == null);
    try t.expect(!window.sprite_options.subpixel_supported);
    try t.expectEqual(.@"opaque", window.sprite_options.background_appearance);
    try session.settle();
    try t.expectEqual(0, window.scene().subpixel_sprites.items.len);

    const Tick = struct {
        calls: *usize,
        pub fn call(self: *@This(), w: *W, _: *App) anyerror!void {
            self.calls.* += 1;
            if (self.calls.* == 1) try w.onNextFrame(self.*);
        }
    };
    var count: usize = 0;
    const time = owner.runtime.scheduler().clock();
    const now = time.now();
    try window.onNextFrame(Tick{ .calls = &count });
    try session.pump();
    try t.expectEqual(1, count);
    try t.expectEqual(1, window.next_frame.items.len);
    try session.deliverFrame();
    try t.expectEqual(2, count);
    try t.expectEqual(0, window.next_frame.items.len);
    try t.expectEqual(now, time.now());
}

test "visual opacity_blend shares a cached square across anonymous rows and replays its parent exactly" {
    const owner = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer owner.deinit();
    const spec = for (s.catalog()) |candidate| {
        if (candidate.kind == .opacity_blend) break candidate;
    } else return error.MissingOpacityScene;
    for ([_]ViewCaching{ .uncached, .cached }) |caching| {
        var session = try Session.init(owner, spec, spec.size, .{ .scale = 1, .backdrop = .light }, .{ .caching = caching }, null);
        defer session.deinit();
        try session.settle();
        try session.prepare(spec.frames[0]);
        // Each mount owns one recording and inherits its row's opacity.
        // Replaying the second row must not paint the first one again.
        var first: usize = 0;
        var second: usize = 0;
        for (session.window.scene().quads.items) |q| {
            if (q.bounds.origin.x.value != 640 or q.bounds.size.width.value != 40 or q.bounds.size.height.value != 40) continue;
            if (q.background.solid.eql(session.palette.accent.opacity(0.5))) first += 1;
            if (q.background.solid.eql(session.palette.accent.opacity(0.2))) second += 1;
        }
        try t.expectEqual(1, first);
        try t.expectEqual(1, second);
    }
}

test "visual CPU atlas and paint records repeat and replay with cached views" {
    const owner = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer owner.deinit();
    for (s.catalog()) |spec| {
        errdefer std.debug.print("scene {s}\n", .{spec.name});
        var hashes: [7]u64 = undefined;
        for ([_]ViewCaching{ .uncached, .cached }) |caching| {
            var atlas = try atlas_api.PackedAtlas.init(t.allocator);
            defer atlas.deinit();
            var session = try Session.init(owner, spec, spec.size, .{ .scale = 1.5, .backdrop = .light }, .{ .caching = caching }, atlas.platform());
            defer session.deinit();
            try session.settle();
            var erased = try session.view.clone();
            var view = try erased.downcast(@import("cells.zig").SceneView);
            defer view.deinit();
            for (spec.frames, 0..) |frame, i| {
                errdefer std.debug.print("frame {s} {s}\n", .{ frame.name, @tagName(caching) });
                try session.prepare(frame);
                const before = try digest(t.allocator, &session, &atlas);
                const renders = view.read(&owner.cx).renders;
                try session.draw(caching == .uncached);
                const after = try digest(t.allocator, &session, &atlas);
                try t.expectEqual(before, after);
                if (caching == .uncached) {
                    hashes[i] = before;
                    if (i > 0) try t.expect(before != hashes[i - 1]);
                } else {
                    try t.expectEqual(hashes[i], before);
                    if (spec.kind.? != .animation_frames) try t.expectEqual(renders, view.read(&owner.cx).renders);
                }
            }
        }
    }
}

test "visual CPU atlas pressure preserves sprite and glyph texels" {
    const owner = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer owner.deinit();
    for (s.catalog()) |spec| {
        switch (spec.kind.?) {
            .sprites, .text_shaping, .kitchen_sink => {},
            else => continue,
        }
        var atlas = try atlas_api.PackedAtlas.init(t.allocator);
        defer atlas.deinit();
        var session = try Session.init(owner, spec, .init(g.px(@max(800, spec.size.width.value)), g.px(800)), .{ .scale = 1.5, .backdrop = .light }, .{}, atlas.platform());
        defer session.deinit();
        try session.settle();
        const before = try digest(t.allocator, &session, &atlas);
        for (0..3) |seed| {
            try session.replace(s.atlasFiller(@intCast(seed)));
            try session.settle();
            try t.expectEqual(16, session.window.scene().polychrome_sprites.items.len);
            _ = try digest(t.allocator, &session, &atlas);
        }
        try session.replace(spec);
        try session.settle();
        try t.expectEqual(before, try digest(t.allocator, &session, &atlas));
    }
}

test "visual translation moves both hit targets and painted quads by whole device pixels" {
    const owner = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer owner.deinit();
    for (s.catalog()) |spec| {
        if (spec.kind != .states and spec.kind != .quad_corners) continue;
        for (s.SCALE_FACTORS) |scale| {
            const variant = s.Variant{ .scale = scale, .backdrop = .light };
            var original = try Session.init(owner, spec, spec.size, variant, .{}, null);
            defer original.deinit();
            var moved = try Session.init(owner, spec, spec.size, variant, .{ .offset = @import("cells.zig").point(4, 4) }, null);
            defer moved.deinit();
            try original.settle();
            try moved.settle();
            for (spec.frames) |frame| {
                errdefer std.debug.print("{s}.{s} at {d}x\n", .{ spec.name, frame.name, scale });
                try original.prepare(frame);
                try moved.prepare(frame);
                const before = original.window.scene().quads.items;
                const after = moved.window.scene().quads.items;
                try t.expectEqual(before.len, after.len);
                try t.expect(before.len > 1);
                // The host backdrop alone expands with the viewport.
                try t.expectEqual(before[0].bounds.size.width.value + 4 * scale, after[0].bounds.size.width.value);
                for (before[1..], after[1..]) |a, b| {
                    try t.expectEqual(a.bounds.origin.x.value + 4 * scale, b.bounds.origin.x.value);
                    try t.expectEqual(a.bounds.origin.y.value + 4 * scale, b.bounds.origin.y.value);
                    try t.expectEqual(a.bounds.size, b.bounds.size);
                    try t.expectEqual(a.background.solid, b.background.solid);
                    try t.expectEqual(a.border_color, b.border_color);
                }
            }
        }
    }
}

test "visual frame callbacks propagate errors, check view types and release failed windows" {
    const owner = try SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer owner.deinit();
    const variant = s.Variant{ .scale = 1, .backdrop = .dark };
    try t.expectError(error.NoScenes, owner.renderInSequence(&.{}, variant));
    const Actions = struct {
        fn unexpected(_: *u32, _: *W, _: *@import("../app.zig").Context(u32)) void {
            unreachable;
        }
        fn check(w: *W, cx: *App) !void {
            try t.expect(w.app == cx);
            try t.expectEqual(@as(f32, 1), w.scaleFactor());
        }
        fn prepare(ctx: *FrameContext) !void {
            try ctx.updateWindow(check);
            try t.expectError(error.TypeMismatch, ctx.updateView(u32, unexpected));
            return error.PrepareFailed;
        }
        fn inspect(_: s.SceneSpec, _: s.Frame, _: *W) !void {
            return error.InspectionFailed;
        }
        fn build(_: s.Palette, _: *W, _: *App) !AnyView {
            return error.BuildFailed;
        }
    };
    const first = s.catalog()[0];
    const custom = s.SceneSpec.custom("custom", "", first.size, Actions.build);
    try t.expectError(error.BuildFailed, owner.inspect(custom, variant, .{}, Actions.inspect));
    const frames = [_]s.Frame{.init("failure", Actions.prepare)};
    try t.expectError(error.PrepareFailed, owner.inspect(first.withFrames(&frames), variant, .{}, Actions.inspect));
    try t.expectError(error.InspectionFailed, owner.inspect(first, variant, .{}, Actions.inspect));
}
