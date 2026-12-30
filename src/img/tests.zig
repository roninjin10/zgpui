const std = @import("std");
const t = std.testing;
const g = @import("../geometry.zig");
const px = g.px;
const W = @import("../window.zig").Window;
const App = @import("../app.zig").App;
const ts = @import("../text_system.zig");
const ac = @import("../asset_cache.zig");
const assets = @import("../assets.zig");
const image_source = @import("../image_source.zig");
const ImageSource = image_source.ImageSource;
const loader = @import("../image_loader.zig");
const caches = @import("../image_cache.zig");
const d = @import("../div.zig");
const c = @import("../color.zig");
const atlas = @import("../atlas.zig");
const scene = @import("../scene.zig");
const api = @import("../img.zig");
const Img = api.Img(W);
const a = t.allocator;

const Harness = struct {
    runtime: @import("../asset_cache/testing.zig").Harness,
    fonts: ts.NoopTextSystem,
    system: ts.TextSystem,
    window: *W,
    cx: *App,

    fn init(self: *Harness) !void {
        self.runtime = try .init();
        errdefer self.runtime.deinit();
        self.cx = self.runtime.cx;
        const local = self.runtime.queue.foreground();
        defer local.deinit();
        try @import("../animation.zig").install(self.cx, local);
        self.fonts = ts.NoopTextSystem.init();
        self.system = try ts.TextSystem.init(a, t.io, .init(&self.fonts));
        errdefer self.system.deinit();
        self.window = try W.create(self.cx, &self.system, .{ .viewport = .init(px(100), px(100)) });
    }
    fn deinit(self: *Harness) void {
        self.window.destroy();
        self.system.deinit();
        self.runtime.deinit();
    }
    fn draw(self: *Harness, element: anytype) !scene.PolychromeSprite {
        const frame = try self.window.draw(element);
        try t.expectEqual(1, frame.polychrome_sprites.items.len);
        return frame.polychrome_sprites.items[0];
    }
};

test "img: direct images, zero frames and scaled display size" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var empty = try assets.RenderImage.forTest(a, 0, 1, 1);
    defer empty.deinit();
    const blank = try h.window.draw((try api.img(W, a, &empty)).id("empty"));
    try t.expectEqual(0, blank.polychrome_sprites.items.len);
    var data = try assets.RenderImage.forTest(a, 1, 24, 16);
    defer data.deinit();
    data.scale_factor = 2;
    const sprite = try h.draw((try api.img(W, a, &data)).id("scaled").grayscale(true));
    try t.expectEqual(12, sprite.bounds.size.width.value);
    try t.expectEqual(8, sprite.bounds.size.height.value);
    try t.expectEqual(.yes, sprite.grayscale);
    try t.expectEqual(1, h.window.rendered_frame.painted_images.items.len);
}

test "img: all fit modes, source texel crops, opacity and clamped radii" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try assets.RenderImage.forTest(a, 1, 200, 100);
    defer data.deinit();
    const full = try h.draw((try Img.init(a, data)).sizeFull().objectFit(.fill));
    const covered = try h.draw((try Img.init(a, &data)).sizeFull().objectFit(.cover).rounded(px(100)).opacity(0.5));
    try t.expectEqual(full.tile.texture_id, covered.tile.texture_id);
    try t.expectEqual(100, covered.bounds.size.width.value);
    try t.expectEqual(100, covered.bounds.size.height.value);
    try t.expectEqual(50, covered.tile.bounds.origin.x.value - full.tile.bounds.origin.x.value);
    try t.expectEqual(0, covered.tile.bounds.origin.y.value - full.tile.bounds.origin.y.value);
    try t.expectEqual(atlas.deviceSize(100, 100), covered.tile.bounds.size.toGeometry());
    try t.expectEqual(50, covered.corner_radii.top_left.value);
    try t.expectEqual(0.5, covered.opacity);
    for ([_]@import("../style.zig").ObjectFit{ .contain, .scale_down }) |mode| {
        const sprite = try h.draw((try Img.init(a, data)).sizeFull().objectFit(mode));
        try t.expectEqual(25, sprite.bounds.origin.y.value);
        try t.expectEqual(50, sprite.bounds.size.height.value);
        try t.expectEqual(atlas.deviceSize(200, 100), sprite.tile.bounds.size.toGeometry());
    }
    const none = try h.draw((try Img.init(a, &data)).sizeFull().objectFit(.none));
    try t.expectEqual(0, none.tile.bounds.origin.x.value - full.tile.bounds.origin.x.value);
    try t.expectEqual(atlas.deviceSize(100, 100), none.tile.bounds.size.toGeometry());

    var tiny = try assets.RenderImage.forTest(a, 1, 1, 4);
    defer tiny.deinit();
    const narrow = try h.draw((try Img.init(a, tiny)).w(px(2)).h(px(32)).objectFit(.cover));
    try t.expectEqual(atlas.deviceSize(1, 4), narrow.tile.bounds.size.toGeometry());
}

test "img: explicit aspect ratio resolves both automatic axes and percentages" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.window.resize(.init(px(240), px(180)), 1);
    var data = try assets.RenderImage.forTest(a, 1, 40, 80);
    defer data.deinit();
    for (0..4) |i| {
        const base = (try Img.init(a, &data)).aspectRatio(4.0 / 3.0).objectFit(.fill);
        const child = switch (i) {
            0 => base.w(g.relative(0.5)),
            1 => base.h(g.relative(0.5)),
            2 => base.w(px(120)),
            else => base.h(px(90)),
        };
        const sprite = try h.draw((try d.div(W, a)).sizeFull().child(child));
        try t.expectEqual(120, sprite.bounds.size.width.value);
        try t.expectEqual(90, sprite.bounds.size.height.value);
    }
    const explicit = try h.draw((try d.div(W, a)).size(px(100)).overflowHidden().child((try Img.init(a, &data)).sizeFull().aspectSquare().objectFit(.contain)));
    try t.expectEqual(25, explicit.bounds.origin.x.value);
    try t.expectEqual(50, explicit.bounds.size.width.value);
    try t.expectEqual(100, explicit.bounds.size.height.value);
    const by_height = try h.draw((try Img.init(a, &data)).h(g.rems(4)));
    try t.expectEqual(32, by_height.bounds.size.width.value);
    const by_width = try h.draw((try Img.init(a, &data)).w(px(35)));
    try t.expectEqual(70, by_width.bounds.size.height.value);
}

fn animation() !assets.RenderImage {
    var frames: [3]assets.ImageFrame = undefined;
    var count: usize = 0;
    errdefer for (frames[0..count]) |*frame| frame.deinit();
    for (&frames, [_]i64{ 100, 50, 200 }) |*frame, delay| {
        const bytes = try a.dupe(u8, &.{ 0x45, 0x22, 0xf0, 0xff });
        errdefer a.free(bytes);
        frame.* = try .fromBgra(a, 1, 1, bytes, .fromMilliseconds(delay));
        count += 1;
    }
    return .fromFrames(a, &frames);
}
fn expectFrame(h: *Harness, source: anytype, index: usize, request_next: bool) !void {
    _ = try h.draw((try Img.init(a, source)).id("animated"));
    const keys = h.window.rendered_frame.painted_images.items;
    try t.expectEqual(1, keys.len);
    try t.expectEqual(index, keys[0].frame.frame_index);
    try t.expectEqual(request_next, h.window.dirty);
}

test "img: animation carries overshoot, advances once per frame and pauses on inactivity or reduced motion" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try animation();
    defer data.deinit();
    const clock = h.runtime.queue;
    for ([_]i64{ 0, 99, 41, 10, 500, 0 }, [_]usize{ 0, 0, 1, 2, 0, 1 }) |ms, index| {
        try clock.advanceClock(.fromMilliseconds(ms));
        try expectFrame(&h, &data, index, true);
    }
    h.window.pointer.active = false;
    try expectFrame(&h, &data, 1, false);
    try clock.advanceClock(.fromMilliseconds(900));
    h.window.pointer.active = true;
    try expectFrame(&h, &data, 1, true);
    try clock.advanceClock(.fromMilliseconds(50));
    try expectFrame(&h, &data, 2, true);
    try h.cx.setReduceMotion(true);
    try clock.advanceClock(.fromMilliseconds(1000));
    try expectFrame(&h, &data, 2, false);
    try h.cx.setReduceMotion(false);
    try expectFrame(&h, &data, 2, true);
    var still = try assets.RenderImage.forTest(a, 1, 2, 2);
    defer still.deinit();
    try expectFrame(&h, &still, 0, false);
    for (0..2) |_| {
        _ = try h.draw(try Img.init(a, &data));
        try t.expectEqual(0, h.window.rendered_frame.painted_images.items[0].frame.frame_index);
        try t.expect(!h.window.dirty);
    }
}

const Provider = struct {
    status: enum { pending, failed, ready } = .pending,
    data: *const assets.RenderImage,
    calls: usize = 0,
    pub fn call(self: *Provider, _: *W, _: *App) !?loader.ImageResult {
        self.calls += 1;
        return switch (self.status) {
            .pending => null,
            .failed => .failure(error.ImageUnavailable),
            .ready => .{ .ok = self.data.clone() },
        };
    }
};
const Replacement = struct {
    calls: usize = 0,
    pub fn call(self: *Replacement) !d.Div(W) {
        self.calls += 1;
        return (try d.div(W, a)).size(px(12)).bg(c.red());
    }
};

test "img: 200 ms delay, cancellation, fallback, anonymous sources and repeated loading" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try assets.RenderImage.forTest(a, 1, 10, 20);
    defer data.deinit();
    var provider = Provider{ .data = &data };
    var loading = Replacement{};
    var fallback = Replacement{};
    var source = try ImageSource.initCustom(W, a, &provider);
    defer source.deinit();
    const clock = h.runtime.queue;
    const blank = try h.window.draw((try Img.init(a, &source)).withLoading(&loading));
    try t.expectEqual(0, blank.quads.items.len);
    try clock.advanceClock(.fromSeconds(1));
    try t.expectEqual(0, loading.calls);
    const timer = try @import("../animation/runtime.zig").Runtime.ensure(h.cx);
    const states = [_]@FieldType(Provider, "status"){ .pending, .pending, .pending, .pending, .failed, .ready, .pending, .ready, .pending, .pending };
    for (states, [_]i64{ 0, 199, 1, 1, 0, 0, 0, 90, 0, 201 }, [_]usize{ 0, 0, 0, 1, 1, 0, 0, 0, 0, 1 }) |status, elapsed, quads| {
        provider.status = status;
        try clock.advanceClock(.fromMilliseconds(elapsed));
        const frame = try h.window.draw((try Img.init(a, source)).id("async").withLoading(&loading).withFallback(&fallback));
        try t.expectEqual(quads, frame.quads.items.len);
        try t.expectEqual(status == .pending, timer.mounts.first != null);
        try t.expectEqual(@as(usize, @intFromBool(status == .ready)), frame.polychrome_sprites.items.len);
    }
    try t.expectEqual(2, loading.calls);
    try t.expectEqual(1, fallback.calls);
    try t.expectEqual(22, provider.calls);
    provider.status = .failed;
    _ = try h.window.draw((try Img.init(a, &source)).withFallback(&fallback));
    try t.expectEqual(2, fallback.calls);
}

test "img: provider publishing fewer frames between measurement and paint is safe" {
    const Changing = struct {
        initial: *const assets.RenderImage,
        final: *const assets.RenderImage,
        pub fn call(self: *@This(), win: *W, _: *App) !?loader.ImageResult {
            return .{ .ok = if (win.phase == .paint) self.final.clone() else self.initial.clone() };
        }
    };
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try assets.RenderImage.forTest(a, 3, 2, 2);
    defer data.deinit();
    var still = try assets.RenderImage.forTest(a, 1, 2, 2);
    defer still.deinit();
    var source = try ImageSource.initCustom(W, a, Changing{ .initial = &data, .final = &still });
    defer source.deinit();
    for (0..4) |_| try expectFrame(&h, &source, 0, true);
}

test "img: supported extensions and decoder overrides" {
    const Decoder = struct {
        pub fn extensions(_: *const @This()) []const []const u8 {
            return &.{ "custom", "v2" };
        }
        pub fn decode(_: *const @This(), _: []const u8, _: ?*const assets.ImageFormat, _: assets.ImageDecodeLimits) !?assets.RenderImage {
            return null;
        }
    };
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var defaults = Img.extensionsFor(h.cx);
    for (Img.extensions()) |extension| try t.expectEqualStrings(extension, defaults.next().?);
    try t.expect(defaults.next() == null);
    const decoder = Decoder{};
    try h.cx.setGlobal(loader.Services{ .decoder = .init(&decoder) });
    var custom = Img.extensionsFor(h.cx);
    for ([_][]const u8{ "custom", "v2", "svg" }) |suffix| try t.expectEqualStrings(suffix, custom.next().?);
    try t.expect(custom.next() == null);
}

const Vector = struct {
    calls: *usize,
    fail: bool = false,
    pub fn rasterizeForPaint(self: *const Vector, requested: atlas.DeviceSize) !atlas.AtlasData {
        self.calls.* += 1;
        if (self.fail) return error.SvgRendererFailed;
        const bytes = try a.alloc(u8, atlas.AtlasTextureKind.polychrome.byteCount(requested));
        @memset(bytes, 0x80);
        return .{ .size = requested, .bytes = bytes, .owner = a };
    }
    fn image(self: Vector) !assets.RenderImage {
        var data = try assets.RenderImage.forTest(a, 1, 24, 24);
        errdefer data.deinit();
        data.svg = try .init(a, self);
        return data;
    }
};
test "img: vector rerasterization caps allocations without affecting layout and falls back to original bitmap" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var calls: usize = 0;
    var data = try (Vector{ .calls = &calls }).image();
    defer data.deinit();
    try h.window.resize(.init(px(1280), px(1280)), 4);
    const huge = try h.draw((try Img.init(a, &data)).sizeFull().objectFit(.fill));
    try t.expectEqual(5120, huge.bounds.size.width.value);
    try t.expectEqual(5120, huge.bounds.size.height.value);
    try t.expectEqual(atlas.deviceSize(4096, 4096), huge.tile.bounds.size.toGeometry());
    try h.window.resize(.init(px(1), px(10_000)), 1);
    const thin = try h.draw((try Img.init(a, &data)).sizeFull().objectFit(.fill));
    try t.expectEqual(atlas.deviceSize(1, 8192), thin.tile.bounds.size.toGeometry());
    try t.expectEqual(2, calls);
    var failed = try (Vector{ .calls = &calls, .fail = true }).image();
    defer failed.deinit();
    try h.window.resize(.init(px(100), px(100)), 1);
    const fallback = try h.draw((try Img.init(a, &failed)).sizeFull());
    try t.expectEqual(atlas.deviceSize(24, 24), fallback.tile.bounds.size.toGeometry());
    try t.expect(h.window.rendered_frame.painted_images.items[0] == .frame);
}

test "img: nine vector sizes per scale reuse tiles until explicit drop leaves the active frame" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var calls: usize = 0;
    var data = try (Vector{ .calls = &calls }).image();
    defer data.deinit();
    for ([_]f32{ 1, 2 }, 1..) |scale, pass| {
        try h.window.resize(.init(px(256), px(40)), scale);
        var tiles: [9]atlas.AtlasTile = undefined;
        for (0..2) |round| {
            var root = (try d.div(W, a)).sizeFull().flex().flexRow();
            for (12..21) |side| {
                const child = (try Img.init(a, &data)).size(px(@floatFromInt(side))).objectFit(.fill);
                root = root.child(child);
            }
            const frame = try h.window.draw(root);
            try t.expectEqual(9, frame.polychrome_sprites.items.len);
            for (frame.polychrome_sprites.items, &tiles) |sprite, *tile| {
                try t.expectEqual(sprite.bounds.size.map(g.DevicePixels.from), sprite.tile.bounds.size.toGeometry());
                if (round == 0) tile.* = sprite.tile else try t.expect(tile.eql(sprite.tile));
            }
            try t.expectEqual(pass * 9, calls);
        }
    }
    const painter = &h.window.sprite_painter;
    const cache = &painter.image_atlas_cache;
    try t.expect(cache.hasImageAtlasEntry(painter.sprite_atlas, data.atlasSource()));
    caches.dropImage(&data, h.window, h.cx);
    try t.expect(cache.hasImageAtlasEntry(painter.sprite_atlas, data.atlasSource()));
    _ = try h.window.draw(W.E.Empty{});
    try t.expect(!cache.hasImageAtlasEntry(painter.sprite_atlas, data.atlasSource()));
}

test "img: SVG display scale and snapped cover clipping use the displayed size" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var renderer = @import("../svg_renderer.zig").SvgRenderer.init(a, .empty, &h.system);
    defer renderer.deinit();
    var data = try renderer.renderSingleFrame(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect x="4" y="4" width="16" height="16" fill="#f00"/></svg>
    , 1);
    defer data.deinit();
    try t.expect(data.svg != null);
    try t.expectEqual(2, data.scale_factor);
    for ([_]@import("../style.zig").ObjectFit{ .none, .scale_down }, [_]f32{ 0, 3 }) |mode, origin| {
        const native = try h.draw((try Img.init(a, &data)).size(px(30)).objectFit(mode));
        try t.expectEqual(24, native.bounds.size.width.value);
        try t.expectEqual(24, native.bounds.size.height.value);
        try t.expectEqual(origin, native.bounds.origin.x.value);
        try t.expectEqual(origin, native.bounds.origin.y.value);
    }
    for ([_]f32{ 1.25, 1.5 }) |scale| {
        try h.window.resize(.init(px(100), px(100)), scale);
        for ([_]f32{ 20.4, 17.3, 21.1 }) |width| {
            const sprite = try h.draw((try Img.init(a, &data)).w(px(width)).h(px(13)).objectFit(.cover).rounded(px(100)));
            try t.expectEqual(sprite.bounds.size.map(g.DevicePixels.from), sprite.tile.bounds.size.toGeometry());
            try t.expect(sprite.corner_radii.top_left.value * 2 <= sprite.bounds.size.height.value);
            try t.expect(sprite.corner_radii.bottom_right.value * 2 <= sprite.bounds.size.width.value);
            try t.expect(h.window.rendered_frame.painted_images.items[0] == .svg);
        }
    }
}

test "img: SVGs with embedded bitmaps in groups or nested masks reuse their decoded tile" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var renderer = @import("../svg_renderer.zig").SvgRenderer.init(a, .empty, &h.system);
    defer renderer.deinit();
    const header =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">
    ;
    const bitmap =
        \\<image width="8" height="8" href="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="/>
    ;
    const masks =
        \\<defs>
        \\<mask id="a" mask="url(#b)"><rect width="8" height="8" fill="white"/></mask>
        \\<mask id="b" mask="url(#c)"><rect width="8" height="8" fill="white"/></mask>
        \\<mask id="c">
    ;
    const end_masks =
        \\</mask></defs><rect width="8" height="8" mask="url(#a)"/></svg>
    ;
    for ([_][]const u8{
        header ++ "<g opacity=\".8\">" ++ bitmap ++ "</g></svg>",
        header ++ masks ++ bitmap ++ end_masks,
    }) |bytes| {
        var data = try renderer.renderSingleFrame(bytes, 1);
        defer data.deinit();
        try t.expect(data.svg == null);
        const root = (try d.div(W, a)).flex().flexRow().sizeFull()
            .child((try Img.init(a, &data)).size(px(32)))
            .child((try Img.init(a, &data)).size(px(64)));
        const frame = try h.window.draw(root);
        const sprites = frame.polychrome_sprites.items;
        try t.expectEqual(2, sprites.len);
        try t.expect(sprites[0].tile.eql(sprites[1].tile));
        try t.expect(h.window.rendered_frame.painted_images.items[0] == .frame);
        try t.expectEqual(data.size(0), sprites[0].tile.bounds.size.toGeometry());
    }
}

test "img: pending timers invalidate only mounted views and are cancelled on unmount" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try assets.RenderImage.forTest(a, 1, 12, 12);
    defer data.deinit();
    var provider = Provider{ .data = &data };
    var source = try ImageSource.initCustom(W, a, &provider);
    defer source.deinit();
    const animation_api = @import("../animation.zig");
    const clock = h.runtime.queue;
    _ = try h.window.draw((try Img.init(a, &source)).id("pending"));
    try t.expect(animation_api.nextDeadline(h.cx) != null);
    try t.expect(!h.window.dirty);
    try clock.advanceClock(.fromMilliseconds(199));
    try t.expect(!h.window.dirty);
    try clock.advanceClock(.fromMilliseconds(1));
    try t.expect(h.window.dirty);
    try t.expect(animation_api.nextDeadline(h.cx) == null);
    _ = try h.window.draw(W.E.Empty{});
    _ = try h.window.draw((try Img.init(a, &source)).id("pending"));
    try t.expect(animation_api.nextDeadline(h.cx) != null);
    _ = try h.window.draw(W.E.Empty{});
    try t.expect(animation_api.nextDeadline(h.cx) == null);
    try clock.advanceClock(.fromSeconds(5));
    try t.expect(!h.window.dirty);
}

test "img: standalone custom providers schedule a next frame without an executor" {
    var app = try App.init(a, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    const window = try W.create(&app, &system, .{ .viewport = .init(px(40), px(40)) });
    defer window.destroy();
    var data = try assets.RenderImage.forTest(a, 1, 5, 5);
    defer data.deinit();
    var provider = Provider{ .data = &data };
    var source = try ImageSource.initCustom(W, a, &provider);
    defer source.deinit();
    _ = try window.draw((try Img.init(a, &source)).id("standalone"));
    try t.expect(window.dirty);
    provider.status = .ready;
    const frame = try window.draw((try Img.init(a, &source)).id("standalone"));
    try t.expectEqual(1, frame.polychrome_sprites.items.len);
    try t.expect(!window.dirty);
    try t.expect(@import("../animation.zig").nextDeadline(&app) == null);
}

const LocalImages = struct {
    reads: usize = 0,
    decodes: usize = 0,
    pub fn load(self: *const LocalImages, name: []const u8) !?assets.AssetBytes {
        @constCast(self).reads += 1;
        if (std.mem.eql(u8, name, "missing")) return null;
        return .fromBorrowed("test bytes");
    }
    pub fn list(_: *const LocalImages, _: []const u8) !assets.AssetList {
        return .fromBorrowed(&.{});
    }
    pub fn decode(self: *const LocalImages, data: []const u8, declared: ?*const assets.ImageFormat, _: assets.ImageDecodeLimits) !?assets.RenderImage {
        @constCast(self).decodes += 1;
        try t.expectEqualStrings("test bytes", data);
        return try assets.RenderImage.forTest(a, 1, if (declared == null) 10 else 11, 6);
    }
    fn expected(err: *const loader.ImageCacheError) void {
        std.debug.assert(err.* == .asset);
    }
    fn services(self: *LocalImages) loader.Services {
        return .{ .asset_source = .init(self), .decoder = .init(self), .log = expected };
    }
};
const Policy = struct {
    data: *const assets.RenderImage,
    hits: usize = 0,
    pub fn load(self: *Policy, key: *const ac.Resource, _: *W, _: *App) !?loader.ImageResult {
        try t.expect(key.embedded.eqlStr("logo"));
        self.hits += 1;
        return .{ .ok = self.data.clone() };
    }
};

test "img: explicit cache overrides enclosing policy during both phases, memory sources bypass it" {
    var local = LocalImages{};
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.cx.setGlobal(local.services());
    var first = try assets.RenderImage.forTest(a, 1, 18, 10);
    defer first.deinit();
    var second = try assets.RenderImage.forTest(a, 1, 25, 10);
    defer second.deinit();
    var outer = try h.cx.create(Policy{ .data = &first });
    defer outer.deinit();
    var inner = try h.cx.create(Policy{ .data = &second });
    defer inner.deinit();
    var override = try caches.AnyImageCache.fromEntity(W, &inner);
    defer override.deinit();

    for (0..3) |i| {
        var scope = try caches.imageCache(W, a, &outer);
        const child = try Img.init(a, "logo");
        _ = try scope.child(switch (i) {
            0 => child,
            1 => child.imageCache(&inner),
            else => child.imageCache(&override),
        });
        const sprite = try h.draw(scope);
        try t.expectEqual(if (i == 0) @as(f32, 18) else 25, sprite.bounds.size.width.value);
        try t.expect(try caches.resolveImageCache(h.window, null) == null);
    }
    try t.expectEqual(2, outer.read(h.cx).hits);
    try t.expectEqual(4, inner.read(h.cx).hits);
    var encoded = try assets.Image.fromBytes(a, assets.ImageFormat.PNG, "test bytes");
    defer encoded.deinit();
    _ = try h.window.draw((try Img.init(a, &encoded)).id("memory").imageCache(&inner));
    try h.runtime.queue.run();
    const loaded = try h.draw((try Img.init(a, &encoded)).id("memory").imageCache(&inner));
    try t.expectEqual(11, loaded.bounds.size.width.value);
    try t.expectEqual(4, inner.read(h.cx).hits);
    try t.expectEqual(0, local.reads);
    try t.expectEqual(1, local.decodes);
}

test "img: app cache shares an embedded decode across frames, caches errors and invalidates the requesting view" {
    var local = LocalImages{};
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.cx.setGlobal(local.services());
    var loading = Replacement{};
    var fallback = Replacement{};
    var source = try ImageSource.from(a, "logo");
    defer source.deinit();
    const pending = try h.window.draw((try Img.init(a, &source)).id("icon").withLoading(&loading));
    try t.expectEqual(0, pending.polychrome_sprites.items.len);
    try t.expect(source.isAssetCached(h.cx));
    try t.expect(!h.window.dirty);
    try h.runtime.queue.run();
    try t.expect(h.window.dirty);
    for (0..3) |_| {
        const sprite = try h.draw((try Img.init(a, "logo")).id("icon").withLoading(&loading));
        try t.expectEqual(10, sprite.bounds.size.width.value);
    }
    try t.expectEqual(1, local.reads);
    try t.expectEqual(1, local.decodes);
    try t.expectEqual(0, loading.calls);
    try source.removeAsset(h.cx);
    try t.expect(!source.isAssetCached(h.cx));
    _ = try h.window.draw((try Img.init(a, "missing")).id("icon").withFallback(&fallback));
    try h.runtime.queue.run();
    for (0..2) |_| {
        const failed = try h.window.draw((try Img.init(a, "missing")).id("icon").withFallback(&fallback));
        try t.expectEqual(1, failed.quads.items.len);
    }
    try t.expectEqual(2, fallback.calls);
    try t.expectEqual(2, local.reads);
    try t.expectEqual(1, local.decodes);
}

test "img: interactivity and accessibility are delegated to the same image element" {
    const Click = struct {
        count: usize = 0,
        pub fn call(self: *@This(), _: *const @import("../interactive.zig").ClickEvent, _: *W, _: *App) void {
            self.count += 1;
        }
    };
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var callbacks = h.window.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    var data = try assets.RenderImage.forTest(a, 1, 20, 20);
    defer data.deinit();
    var listener = Click{};
    var item = (try Img.initAt(a, &data, @src())).id("picture").role(.button).ariaLabel("Activate thumbnail").onClick(&listener);
    try t.expectEqual(@import("../inspector.zig").enabled, item.sourceLocation() != null);
    try item.check();
    _ = try h.draw(item);
    const key = @import("../element.zig").ElementId.from("picture").hash();
    try t.expectEqual(.button, h.window.tree_update.?.get(key).?.role);
    const pos = g.point(px(10), px(10));
    _ = try h.window.dispatchEvent(&.{ .mouse_down = .{ .button = .left, .position = pos } });
    _ = try h.window.dispatchEvent(&.{ .mouse_up = .{ .button = .left, .position = pos } });
    try t.expectEqual(1, listener.count);
}

fn failingAssembly(allocator: std.mem.Allocator) !void {
    const Builder = struct {
        value: *usize,
        pub fn call(_: *@This()) !d.Div(W) {
            return d.div(W, a);
        }
        pub fn deinit(self: *@This()) void {
            self.value.* += 1;
        }
    };
    var item = try Img.init(allocator, "a-fairly-long-local-name-for-an-embedded-image.png");
    var drops: usize = 0;
    defer t.expectEqual(3, drops) catch unreachable;
    defer item.deinit();
    item = item.withLoading(Builder{ .value = &drops }).withFallback(Builder{ .value = &drops }).withLoading(Builder{ .value = &drops });
    try item.check();
}
test "img: builder values and source handles are released on replacement or failed construction" {
    try t.checkAllAllocationFailures(a, failingAssembly, .{});
}

test "img: failures from a custom replacement unwind state, next frame succeeds" {
    const Broken = struct {
        fn build() !d.Div(W) {
            return error.BadReplacement;
        }
    };
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try assets.RenderImage.forTest(a, 1, 32, 24);
    defer data.deinit();
    var provider = Provider{ .status = .failed, .data = &data };
    var source = try ImageSource.initCustom(W, a, &provider);
    defer source.deinit();
    try t.expectError(error.BadReplacement, h.window.draw((try Img.init(a, &source)).id("replacement").withFallback(Broken.build)));
    provider.status = .ready;
    const loaded = try h.draw((try Img.init(a, &source)).id("replacement").withFallback(Broken.build));
    try t.expectEqual(32, loaded.bounds.size.width.value);
}

const PaintPair = struct {
    const Rect = g.Bounds(g.Pixels);
    full: Rect,
    clip: Rect,
    data: *const assets.RenderImage,

    fn prepare(_: Rect, _: *W, _: *App) void {}
    pub fn call(self: *PaintPair, _: Rect, _: void, window: *W, _: *App) !void {
        try window.paintImage(self.full, self.full, .{}, self.data, 0, false);
        try window.paintImage(self.clip, self.full, .{}, self.data, 0, false);
    }
    fn draw(self: PaintPair, window: *W) ![2]scene.PolychromeSprite {
        const canvas = @import("../canvas.zig").canvas;
        const frame = try window.draw((try canvas(W, a, prepare, self)).sizeFull());
        const sprites = frame.polychrome_sprites.items;
        try t.expectEqual(2, sprites.len);
        try t.expectEqual(sprites[0].tile.texture_id, sprites[1].tile.texture_id);
        return sprites[0..2].*;
    }
};

test "img: vector clips use snapped source edges at fractional scales" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var calls: usize = 0;
    var image = try (Vector{ .calls = &calls }).image();
    defer image.deinit();
    const fit = @import("../style.zig").ObjectFit.cover;
    for ([_]f32{ 1.25, 1.5 }) |scale| {
        try h.window.resize(.init(px(100), px(100)), scale);
        for ([_][3]f32{ .{ 0.3, 0.7, 20.4 }, .{ 1.5, 0.5, 17.3 }, .{ 2.7, 3.3, 21.1 } }) |box| {
            const clip = PaintPair.Rect.init(.init(px(box[0]), px(box[1])), .init(px(box[2]), px(13)));
            const full = fit.fit(clip, image.renderSize(0));
            const pair = PaintPair{ .data = &image, .full = full, .clip = clip };
            const sprites = try pair.draw(h.window);
            const expected = atlas.snapBounds(clip, scale);
            const origin = atlas.snapBounds(full, scale).origin;
            try t.expectEqual(expected, sprites[1].bounds);
            const first = sprites[0].tile.bounds.toGeometry();
            const second = sprites[1].tile.bounds.toGeometry();
            try t.expectEqual(expected.origin.sub(origin).map(g.DevicePixels.from), second.origin.sub(first.origin));
            try t.expectEqual(expected.size.map(g.DevicePixels.from), second.size);
        }
    }
}

test "img: last raster texel remains in the source tile" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var image = try assets.RenderImage.forTest(a, 1, 4, 4);
    defer image.deinit();
    const pair = PaintPair{
        .data = &image,
        .full = .init(.{}, .init(px(16), px(16))),
        .clip = .init(.init(px(14), px(14)), .init(px(2), px(2))),
    };
    const sprites = try pair.draw(h.window);
    const first = sprites[0].tile.bounds.toGeometry();
    const second = sprites[1].tile.bounds.toGeometry();
    try t.expectEqual(3, second.origin.x.value - first.origin.x.value);
    try t.expectEqual(3, second.origin.y.value - first.origin.y.value);
    try t.expectEqual(atlas.deviceSize(1, 1), second.size);
}

test "img: releasing the source evicts its atlas entry after the rendered frame" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const image_id = blk: {
        var image = try assets.RenderImage.forTest(a, 1, 4, 4);
        defer image.deinit();
        _ = try h.draw(try Img.init(a, &image));
        break :blk image.id();
    };
    const painter = &h.window.sprite_painter;
    const cache = &painter.image_atlas_cache;
    try t.expect(cache.hasImageFrameAtlasEntry(painter.sprite_atlas, image_id, 0));
    _ = try h.window.draw(W.E.Empty{});
    try t.expect(!cache.hasImageFrameAtlasEntry(painter.sprite_atlas, image_id, 0));
}

test "img: animation schedules its enclosing cached view and stops when playback pauses" {
    const Viewer = struct {
        image: *const assets.RenderImage,
        renders: usize = 0,
        pub fn render(self: *@This(), _: *W, cx: *@import("../app.zig").Context(@This())) !Img {
            self.renders += 1;
            return (try Img.init(cx.app.allocator, self.image)).id("play").sizeFull();
        }
    };
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try animation();
    defer data.deinit();
    var viewer = try h.cx.create(Viewer{ .image = &data });
    defer viewer.deinit();
    const style = @import("../style.zig").StyleRefinement{ .size = .{ .width = .from(px(28)), .height = .from(px(28)) } };
    for ([_]i64{ 0, 100, 50 }, 0..) |elapsed, index| {
        try h.runtime.queue.advanceClock(.fromMilliseconds(elapsed));
        // The host delivers the previous frame's callback while idle,
        // before the next cached-view layout pass.
        try h.window.runHostedCallbacks();
        _ = try h.draw(W.Views.cached(try viewer.clone(), style));
        try t.expectEqual(index, h.window.rendered_frame.painted_images.items[0].frame.frame_index);
        try t.expect(h.window.dirty);
        try t.expectEqual(index + 1, viewer.read(h.cx).renders);
    }
    try h.cx.setReduceMotion(true);
    try h.window.runHostedCallbacks();
    _ = try h.draw(W.Views.cached(try viewer.clone(), style));
    try t.expect(!h.window.dirty);
    try t.expectEqual(0, h.window.next_frame.items.len);
    try t.expectEqual(2, h.window.rendered_frame.painted_images.items[0].frame.frame_index);
    const paused = viewer.read(h.cx).renders;
    try h.runtime.queue.advanceClock(.fromSeconds(1));
    _ = try h.draw(W.Views.cached(try viewer.clone(), style));
    try t.expectEqual(paused, viewer.read(h.cx).renders);
    try t.expect(!h.window.dirty);
    try h.cx.setReduceMotion(false);
    try t.expect(h.window.dirty);
    _ = try h.draw(W.Views.cached(try viewer.clone(), style));
    try t.expect(h.window.dirty);
    try t.expectEqual(paused + 1, viewer.read(h.cx).renders);
}

test "img: invalid animated image scales use fallback without scheduling more frames" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var data = try assets.RenderImage.forTest(a, 2, 10, 20);
    defer data.deinit();
    var fallback = Replacement{};
    try expectFrame(&h, &data, 0, true);
    const timer = try @import("../animation/runtime.zig").Runtime.ensure(h.cx);
    for ([_]f32{ 0, -1, std.math.inf(f32), std.math.nan(f32) }) |scale| {
        data.scale_factor = scale;
        const frame = try h.window.draw((try Img.init(a, &data)).id("animated").sizeFull().objectFit(.fill).withFallback(&fallback));
        try t.expectEqual(0, h.window.next_frame.items.len);
        try t.expect(timer.mounts.first == null);
        try t.expectEqual(0, frame.polychrome_sprites.items.len);
        try t.expectEqual(1, frame.quads.items.len);
    }
    data.scale_factor = 1;
    try expectFrame(&h, &data, 0, true);
}
