//! Concrete Window and asset-cache regressions for GPUI's SVG element.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../svg.zig");
const W = @import("../window.zig").Window;
const g = @import("../geometry.zig");
const px = g.px;
const c = @import("../color.zig");
const App = @import("../app.zig").App;
const ts = @import("../text_system.zig");
const tf = @import("../transformation.zig");

const root = "<svg viewBox='0 0 8 4'><path d='M0 0H4V4H0z'/></svg>";

test "SVG binary data paints through a concrete window without app services" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var app = try App.init(a, t.io);
    defer app.deinit();
    const win = try W.create(&app, &system, .{ .viewport = g.size(px(80), px(80)) });
    defer win.destroy();
    const item = (try api.svg(W, a)).id("icon").w(px(32)).h(px(32)).textColor(c.red()).path("missing").externalPath("missing.svg").data(root);
    const scene = try win.draw(item);
    try t.expectEqual(1, scene.monochrome_sprites.items.len);
    const sprite = scene.monochrome_sprites.items[0];
    try t.expectEqual(32, sprite.bounds.size.width.value);
    try t.expectEqual(16, sprite.bounds.size.height.value);
    try t.expectEqual(c.red(), sprite.color);
}

const Harness = @import("../asset_cache/testing.zig").Harness;
const cache = @import("../asset_cache.zig");
const loader = @import("../image_loader.zig");
const fs = @import("../file_system.zig");
const assets = @import("../assets.zig");
const SharedString = @import("../shared_string.zig").SharedString;

const Provider = struct {
    reads: usize = 0,
    embedded: usize = 0,

    pub fn read(self: *Provider, allocator: std.mem.Allocator, path: []const u8, limit: fs.ReadLimit) ![]u8 {
        self.reads += 1;
        if (std.mem.eql(u8, path, "virtual/icon.svg")) {
            try t.expect(limit == .unlimited);
            return allocator.dupe(u8, root);
        }
        if (std.mem.eql(u8, path, "virtual/image.svg")) {
            try t.expectEqual(loader.max_local_image_bytes, limit.bytes);
            return allocator.dupe(u8, root);
        }
        return error.FileNotFound;
    }
    pub fn load(self: *const Provider, path: []const u8) !?assets.AssetBytes {
        @constCast(self).embedded += 1;
        if (!std.mem.eql(u8, path, "icon.svg")) return null;
        return .fromBorrowed(root);
    }
    pub fn list(_: *const Provider, _: []const u8) !assets.AssetList {
        return error.NotADirectory;
    }
};

test "SVG asset cache snapshots providers, shares results and drains pending work before text teardown" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var provider: Provider = .{};
    var h = try Harness.init();
    defer h.deinit();
    try api.SvgServices.register(h.cx, .init(&provider), .init(&provider), &system);
    const services = h.cx.global(api.SvgServices);
    var bridge = try services.imageRenderer();
    defer bridge.deinit();
    try h.cx.setGlobal(loader.Services{ .svg_renderer = bridge.clone(), .file_system = .init(&provider) });
    var resource = try cache.Resource.fromPath(a, "virtual/image.svg");
    defer resource.deinit();
    const icon: SharedString = .newStatic("virtual/icon.svg");
    const missing: SharedString = .newStatic("virtual/not-found.svg");
    try t.expect(try cache.fetchAsset(api.SvgAsset, &icon, h.cx) == null);
    try t.expect(try cache.fetchAsset(api.SvgAsset, &missing, h.cx) == null);
    try t.expect(try cache.fetchAsset(loader.ImageAssetLoader, &resource, h.cx) == null);
    try h.queue.run();
    for (0..3) |_| {
        var result = (try cache.fetchAsset(api.SvgAsset, &icon, h.cx)).?;
        defer result.deinit();
        try t.expectEqualStrings("__external_svg__virtual/icon.svg", result.ok.atlas_path.asStr());
        try t.expectEqual(8, result.ok.document.intrinsicSize().width);
        var failure = (try cache.fetchAsset(api.SvgAsset, &missing, h.cx)).?;
        defer failure.deinit();
        try t.expectEqual(error.FileNotFound, failure.err);
        var image = (try cache.fetchAsset(loader.ImageAssetLoader, &resource, h.cx)).?;
        defer image.deinit();
        try t.expect(image.ok.hasSvg());
        try t.expectEqual(16, image.ok.size(0).width.value);
    }
    try t.expectEqual(3, provider.reads);
    const late: SharedString = .newStatic("virtual/never-opened.svg");
    try t.expect(try cache.fetchAsset(api.SvgAsset, &late, h.cx) == null);
    services.shutdown();
    try h.queue.run();
    var cancelled = (try cache.fetchAsset(api.SvgAsset, &late, h.cx)).?;
    defer cancelled.deinit();
    try t.expectEqual(error.Cancelled, cancelled.err);
    try t.expectError(error.Cancelled, bridge.renderSingleFrame(root, 1));
    try t.expectEqual(3, provider.reads);
}

test "SVG source priority, headless path caching and atlas isolation" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var provider: Provider = .{};
    var app = try App.init(a, t.io);
    defer app.deinit();
    try api.SvgServices.register(&app, .init(&provider), .init(&provider), &system);
    const win = try W.create(&app, &system, .{ .viewport = g.size(px(80), px(80)) });
    defer win.destroy();
    const make = struct {
        fn icon() !api.Svg(W) {
            return (try api.svg(W, a)).w(px(32)).h(px(32)).textColor(c.black());
        }
    }.icon;
    var first: ?@import("../atlas.zig").AtlasTile = null;
    for (0..2) |_| {
        const external = try win.draw((try make()).path("icon.svg").externalPath("virtual/icon.svg"));
        const tile = external.monochrome_sprites.items[0].tile;
        if (first) |previous| try t.expectEqual(previous, tile);
        first = tile;
    }
    try t.expectEqual(1, provider.reads);
    try t.expectEqual(0, provider.embedded);
    const embedded = try win.draw((try make()).path("icon.svg"));
    try t.expect(!std.meta.eql(first.?, embedded.monochrome_sprites.items[0].tile));
    try t.expectEqual(1, provider.embedded);
    _ = try win.draw((try make()).path("icon.svg"));
    try t.expectEqual(1, provider.embedded);
    _ = try win.draw((try make()).path("other.svg").externalPath("other.svg").data(root));
    try t.expectEqual(1, provider.reads);
    try t.expectEqual(1, provider.embedded);
    const invisible = try win.draw((try api.svg(W, a)).path("invisible.svg").w(px(32)).h(px(32)));
    try t.expectEqual(0, invisible.monochrome_sprites.items.len);
    try t.expectEqual(1, provider.embedded);
}

test "SVG scene animation advances without rerendering and reduced motion uses initial alpha" {
    var noop: ts.NoopTextSystem = .{};
    var system = try ts.TextSystem.init(a, t.io, .init(&noop));
    defer system.deinit();
    var app = try App.init(a, t.io);
    defer app.deinit();
    const win = try W.create(&app, &system, .{ .viewport = g.size(px(80), px(80)) });
    defer win.destroy();
    const start = (tf.Transformation{}).withAlpha(0.35);
    const timed = tf.TimedTransformation.init(.fromSeconds(1)).from(start).to(.{ .angle = g.turns(1) }).withMaxFps(30);
    const make = struct {
        fn icon() !api.Svg(W) {
            return (try api.svg(W, a)).w(px(32)).h(px(32)).data(root).textColor(c.red()).withTransformation(.{});
        }
    }.icon;
    const scene = try win.draw((try make()).withTimedTransformation(timed));
    const generation = win.generation;
    try t.expectEqual(timed.minFrameInterval(), scene.animationFrameInterval());
    const initial = scene.monochrome_sprites.items[0];
    win.advanceSceneAnimations(.{ .nanoseconds = 250_000_000 }, .{ .nanoseconds = 0 });
    const moved = scene.monochrome_sprites.items[0];
    try t.expect(!initial.transformation.eql(moved.transformation));
    try t.expectEqual(initial.tile, moved.tile);
    try t.expectEqual(initial.bounds, moved.bounds);
    try t.expectEqual(generation, win.generation);
    try app.setReduceMotion(true);
    const reduced = try win.draw((try make()).withTimedTransformation(timed));
    try t.expect(reduced.animationFrameInterval() == null);
    try t.expectEqual(c.red().opacity(0.35), reduced.monochrome_sprites.items[0].color);
    try t.expect(reduced.monochrome_sprites.items[0].transformation.eql(initial.transformation));
}

test "anonymous SVG projection matches identified icons and preserves clipping, tint and interaction" {
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(g.size(px(96), px(80)), 1);
    defer fixture.deinit();
    const win = fixture.window;
    const Icon = struct {
        fn make() !api.Svg(W) {
            return (try api.svg(W, a)).size(px(32)).overflowHidden().border2().borderColor(c.black())
                .cursorPointer().textColor(c.blue()).data(root);
        }
    };
    const named = try win.draw((try Icon.make()).id("icon"));
    try t.expectEqual(1, named.monochrome_sprites.items.len);
    const expected = named.monochrome_sprites.items[0];
    const direct = try win.draw(try Icon.make());
    try t.expectEqual(1, direct.monochrome_sprites.items.len);
    const actual = direct.monochrome_sprites.items[0];
    try t.expectEqual(expected.bounds, actual.bounds);
    try t.expectEqual(expected.content_mask, actual.content_mask);
    try t.expectEqual(c.blue(), actual.color);
    try win.pointer.dispatchMouseMove(.init(px(10), px(10)));
    try t.expectEqual(.pointing_hand, win.pointer.cursorStyle().?);
    const hover = @import("../style.zig").StyleRefinement{ .text = .{ .color = c.red() } };
    const highlighted = try win.draw((try Icon.make()).hover(hover));
    try t.expectEqual(1, highlighted.monochrome_sprites.items.len);
    try t.expectEqual(c.red(), highlighted.monochrome_sprites.items[0].color);

    const inherited = (try @import("../div.zig").div(W, a)).sizeFull().textColor(c.green());
    const uncolored = (try api.svg(W, a)).size(px(32)).data(root);
    try t.expectEqual(0, (try win.draw(inherited.child(uncolored))).monochrome_sprites.items.len);
}
