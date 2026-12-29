//! Zig rewrite under Apache-2.0 of crates/gpui/src/assets/image_source.rs
//! in zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Construct with ImageSource.from, fromPath, or initCustom. Inputs are
//! borrowed except for callback values. Resolve an optional scoped cache
//! with image_cache.resolveImageCache before useData or getData. A non-null
//! result owns its image or diagnostic. Image convenience operations are
//! free functions here because assets.Image is defined in image_format.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("app.zig").App;
const assets = @import("assets.zig");
const ac = @import("asset_cache.zig");
const loader = @import("image_loader.zig");
const caches = @import("image_cache.zig");
const entity = @import("entity.zig");
const Callback = @import("div/callback.zig").Callback;
const SharedString = @import("shared_string.zig").SharedString;
const SharedUri = @import("shared_uri.zig").SharedUri;
const Url = @import("http_client.zig").Url;
const Image = assets.Image;
const RenderImage = assets.RenderImage;
const ResourceLoader = loader.ImgResourceLoader;
const MemoryLoader = loader.LoggedMemoryImageLoader;
const t = std.testing;

pub const Resource = ac.Resource;
pub const ImageResult = loader.ImageResult;
pub const AnyImageCache = caches.AnyImageCache;

/// Only classification uses the parsed URL. The provider receives the
/// original spelling, including whitespace, case and escapes.
pub fn isUri(a: Allocator, text: []const u8) !bool {
    if (std.mem.findScalar(u8, text, ':') == null) return false;
    var url = Url.parse(a, text) catch |err| switch (err) {
        error.InvalidUrl => return false,
        error.OutOfMemory => return err,
    };
    defer url.deinit();
    return true;
}

const Custom = struct {
    const Call = Callback(struct { *anyopaque, *App }, ?ImageResult);
    window_type: entity.TypeId,
    callback: Call,

    fn clone(self: *const Custom) Custom {
        return .{ .window_type = self.window_type, .callback = self.callback.clone() };
    }
    fn deinit(self: *Custom) void {
        self.callback.deinit();
    }
    fn load(self: *const Custom, window: anytype, cx: *App) !?ImageResult {
        if (!self.window_type.is(@TypeOf(window.*))) return error.WrongWindowType;
        return self.callback.call(.{ window, cx });
    }
};

/// A reusable source. Render handles are already decoded. Only resources
/// participate in an explicit or inherited image cache.
pub const ImageSource = union(enum) {
    resource: Resource,
    render: RenderImage,
    image: Image,
    custom: Custom,

    /// String inputs are URLs or embedded names. Use fromPath for a file.
    /// Explicit SharedUri values bypass classification.
    pub fn from(a: Allocator, value: anytype) !ImageSource {
        const T = @TypeOf(value);
        if (T == *const Image or T == *Image or T == *const RenderImage or T == *RenderImage or
            T == *const Resource or T == *Resource or T == *const SharedUri or T == *SharedUri or
            T == *const SharedString or T == *SharedString)
            return from(a, value.*);
        if (T == Resource) return .{ .resource = value.clone() };
        if (T == Image) return .{ .image = value.clone() };
        if (T == RenderImage) return .{ .render = value.clone() };
        if (T == SharedUri) return .{ .resource = .{ .uri = value.clone() } };
        var name = try SharedString.from(a, value);
        errdefer name.deinit();
        return .{ .resource = if (try isUri(a, name.asStr()))
            .{ .uri = .fromString(name) }
        else
            .{ .embedded = name } };
    }
    pub fn fromPath(a: Allocator, path: []const u8) !ImageSource {
        return .{ .resource = try .fromPath(a, path) };
    }
    /// A function, pointer, or owned object with call(window, app). A value
    /// is consumed even on allocation failure. Clones share the capture.
    pub fn initCustom(comptime W: type, a: Allocator, callback: anytype) !ImageSource {
        const Adapter = struct {
            fn call(f: anytype, args: anytype) anyerror!?ImageResult {
                const window: *W = @ptrCast(@alignCast(args[0]));
                return entity.invoke(f, .{ window, args[1] });
            }
        };
        return .{ .custom = .{ .window_type = .of(W), .callback = try Custom.Call.initMapped(a, callback, Adapter.call) } };
    }
    pub fn clone(self: *const ImageSource) ImageSource {
        switch (self.*) {
            inline else => |*v, tag| return @unionInit(ImageSource, @tagName(tag), v.clone()),
        }
    }
    pub fn deinit(self: *ImageSource) void {
        switch (self.*) {
            inline else => |*v| v.deinit(),
        }
    }

    /// Starts a load on a miss and subscribes the requesting view.
    pub fn useData(self: *const ImageSource, cache: ?*const AnyImageCache, window: anytype, cx: *App) !?ImageResult {
        return self.data(true, cache, window, cx);
    }
    /// Starts a load without subscribing in the app-wide cache. A supplied
    /// cache owns subscription behavior for both lookups, as in GPUI.
    pub fn getData(self: *const ImageSource, cache: ?*const AnyImageCache, window: anytype, cx: *App) !?ImageResult {
        return self.data(false, cache, window, cx);
    }
    fn data(self: *const ImageSource, comptime subscribe: bool, cache: ?*const AnyImageCache, window: anytype, cx: *App) !?ImageResult {
        switch (self.*) {
            .resource => |*source| {
                if (cache) |provider| return provider.load(source, window, cx);
                if (subscribe) return ac.useAsset(ResourceLoader, source, window, cx);
                return ac.getAsset(ResourceLoader, source, cx);
            },
            .image => |*image| {
                if (subscribe) return ac.useAsset(MemoryLoader, image, window, cx);
                return ac.getAsset(MemoryLoader, image, cx);
            },
            .render => |*render| return ImageResult{ .ok = render.clone() },
            .custom => |*custom| return custom.load(window, cx),
        }
    }
    /// Remove this source from the app-wide asset table only.
    pub fn removeAsset(self: *const ImageSource, cx: *App) !void {
        switch (self.*) {
            .resource => |*v| try ac.removeAsset(ResourceLoader, v, cx),
            .image => |*v| try ac.removeAsset(MemoryLoader, v, cx),
            .custom, .render => {},
        }
    }
    pub fn isAssetCached(self: *const ImageSource, cx: *const App) bool {
        return switch (self.*) {
            .resource => |*v| ac.hasAsset(ResourceLoader, v, cx),
            .image => |*v| ac.hasAsset(MemoryLoader, v, cx),
            .custom, .render => false,
        };
    }
};

fn successful(maybe: ?ImageResult) ?RenderImage {
    var result = maybe orelse return null;
    if (result == .ok) return result.ok;
    result.deinit();
    return null;
}

pub fn useRenderImage(image: *const Image, window: anytype, cx: *App) !?RenderImage {
    return successful(try ac.useAsset(MemoryLoader, image, window, cx));
}
pub fn getRenderImage(image: *const Image, _: anytype, cx: *App) !?RenderImage {
    return successful(try ac.getAsset(MemoryLoader, image, cx));
}
pub fn removeAsset(image: *const Image, cx: *App) !void {
    try ac.removeAsset(MemoryLoader, image, cx);
}
pub fn isAssetCached(image: *const Image, cx: *const App) bool {
    return ac.hasAsset(MemoryLoader, image, cx);
}

const ImageAssetClaims = struct {
    allocator: Allocator,
    counts: std.AutoHashMapUnmanaged(u64, usize) = .empty,

    pub fn deinit(self: *ImageAssetClaims) void {
        self.counts.deinit(self.allocator);
    }
};

/// Claims do not initiate decoding. Separate handles with one image ID
/// share a count in this App only.
pub fn claimAsset(image: *const Image, cx: *App) !void {
    if (!cx.hasGlobal(ImageAssetClaims)) try cx.setGlobal(ImageAssetClaims{ .allocator = cx.allocator });
    const claims = try cx.globalMut(ImageAssetClaims);
    const entry = try claims.counts.getOrPut(cx.allocator, image.id());
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* = try std.math.add(usize, entry.value_ptr.*, 1);
}

/// An unclaimed release also evicts. Keep the last claim intact if the
/// deferred retry notification cannot be scheduled.
pub fn releaseAsset(image: *const Image, cx: *App) !void {
    if (cx.hasGlobal(ImageAssetClaims)) {
        const claims = try cx.globalMut(ImageAssetClaims);
        if (claims.counts.getPtr(image.id())) |count| {
            if (count.* > 1) {
                count.* -= 1;
                return;
            }
            try removeAsset(image, cx);
            _ = claims.counts.remove(image.id());
            return;
        }
    }
    try removeAsset(image, cx);
}

const Harness = @import("asset_cache/testing.zig").Harness;
const View = struct {
    view: entity.EntityId = .fromU64(23),
    pub fn currentView(self: *@This()) entity.EntityId {
        return self.view;
    }
};

fn checkConversions(a: Allocator) !void {
    const raw = "  HTTPS://EXAMPLE.invalid/a%2fB?q=words here ";
    var source = try ImageSource.from(a, raw);
    defer source.deinit();
    try t.expect(source.resource.uri.eqlStr(raw));
    var copy = source.clone();
    defer copy.deinit();
    try t.expect(copy.resource.eql(source.resource));
    var name = try SharedString.init(a, "a sufficiently long name for an embedded icon");
    defer name.deinit();
    var embedded = try ImageSource.from(a, &name);
    defer embedded.deinit();
    try t.expect(embedded.resource.embedded.eql(name));
    var path = try ImageSource.fromPath(a, raw);
    defer path.deinit();
    try t.expectEqualStrings(raw, path.resource.path.asRef());
}

test "image source ownership, URI classification and allocation rollback" {
    try t.checkAllAllocationFailures(t.allocator, checkConversions, .{});
    for ([_][]const u8{ "https://example.invalid/x", "data:image/svg+xml,abc", "file:///tmp/example", "mailto:user@example.invalid", "custom:a", "http:host" }) |text| {
        var source = try ImageSource.from(t.allocator, text);
        defer source.deinit();
        try t.expect(source.resource.uri.eqlStr(text));
    }
    for ([_][]const u8{ "", "icons/flower", "a b:c", "https://", "http://[", "//example.invalid/file", "/absolute.png", "http://host:99999" }) |text| {
        var source = try ImageSource.from(t.allocator, text);
        defer source.deinit();
        try t.expect(source.resource.embedded.eqlStr(text));
    }
    var explicit = try ImageSource.from(t.allocator, SharedUri.newStatic("opaque"));
    defer explicit.deinit();
    try t.expect(explicit.resource.uri.eqlStr("opaque"));
    try t.expectError(error.InvalidUtf8, ImageSource.from(t.allocator, "\xff"));
}

const SourceDecoder = struct {
    hits: usize = 0,
    pub fn decode(self: *const @This(), bytes: []const u8, declared: ?*const assets.ImageFormat, _: assets.ImageDecodeLimits) !?RenderImage {
        @constCast(self).hits += 1;
        if (std.mem.eql(u8, bytes, "bad")) return error.InvalidImage;
        return try RenderImage.forTest(t.allocator, 1, if (declared != null) 2 else 1, 1);
    }
    pub fn load(_: *const @This(), _: []const u8) !?assets.AssetBytes {
        return .fromBorrowed("icon");
    }
    pub fn list(_: *const @This(), _: []const u8) !assets.AssetList {
        return .fromBorrowed(&.{});
    }
    fn expected(err: *const loader.ImageCacheError) void {
        std.debug.assert(err.other.cause == error.InvalidImage);
    }
    fn services(self: *@This()) loader.Services {
        return .{ .asset_source = .init(self), .decoder = .init(self), .log = expected };
    }
};

test "image source memory claims, explicit eviction, error caching and independent result lifetime" {
    var decoder: SourceDecoder = .{};
    var h = try Harness.init();
    defer h.deinit();
    try h.cx.setGlobal(decoder.services());
    var win: View = .{};
    var image = try Image.fromBytes(t.allocator, assets.ImageFormat.PNG, "abc");
    defer image.deinit();
    var same = try Image.fromBytes(t.allocator, assets.ImageFormat.PNG, "abc");
    defer same.deinit();
    var source = try ImageSource.from(t.allocator, &image);
    defer source.deinit();
    try claimAsset(&image, h.cx);
    try claimAsset(&same, h.cx);
    try t.expect(!source.isAssetCached(h.cx));
    try t.expect(try getRenderImage(&same, &win, h.cx) == null);
    try t.expect(isAssetCached(&image, h.cx));
    try t.expect(try useRenderImage(&image, &win, h.cx) == null);
    try releaseAsset(&image, h.cx);
    try t.expect(source.isAssetCached(h.cx));
    try h.queue.run();
    var rendered = (try useRenderImage(&same, &win, h.cx)).?;
    defer rendered.deinit();
    var from_source = (try source.getData(null, &win, h.cx)).?;
    defer from_source.deinit();
    try t.expectEqual(rendered.id(), from_source.ok.id());
    try t.expectEqual(1, decoder.hits);
    try releaseAsset(&same, h.cx);
    try t.expect(!source.isAssetCached(h.cx));
    try t.expectEqual(2, rendered.size(0).width.value);
    _ = try source.useData(null, &win, h.cx);
    try releaseAsset(&image, h.cx);
    try t.expect(!source.isAssetCached(h.cx));
    try h.queue.run();
    try t.expectEqual(1, decoder.hits);
    var bad = try Image.fromBytes(t.allocator, assets.ImageFormat.PNG, "bad");
    defer bad.deinit();
    try t.expect(try getRenderImage(&bad, &win, h.cx) == null);
    try h.queue.run();
    try t.expect(try getRenderImage(&bad, &win, h.cx) == null);
    try t.expect(isAssetCached(&bad, h.cx));
    try removeAsset(&bad, h.cx);
    try t.expectEqual(2, decoder.hits);
}

test "image source resource get versus use subscriptions and shared custom callbacks" {
    const Observer = struct {
        hits: usize = 0,
        pub fn call(self: *@This(), _: *const entity.Entity(u32), _: *App) void {
            self.hits += 1;
        }
    };
    const Provider = struct {
        calls: usize = 0,
        dropped: *usize,
        pub fn call(self: *@This(), _: *View, _: *App) !?ImageResult {
            self.calls += 1;
            if (self.calls == 1) return null;
            return ImageResult{ .ok = try RenderImage.forTest(t.allocator, 1, 1, 2) };
        }
        pub fn deinit(self: *@This()) void {
            self.dropped.* += 1;
        }
    };
    var decoder: SourceDecoder = .{};
    var h = try Harness.init();
    defer h.deinit();
    try h.cx.setGlobal(decoder.services());
    var view = try h.cx.create(@as(u32, 1));
    defer view.deinit();
    var win = View{ .view = view.entityId() };
    var observer: Observer = .{};
    var token = try h.cx.observe(&view, &observer);
    defer token.deinit();
    try h.cx.flush();
    var source = try ImageSource.from(t.allocator, "icons/icon");
    defer source.deinit();
    try t.expect(try source.getData(null, &win, h.cx) == null);
    try h.queue.run();
    try t.expectEqual(0, observer.hits);
    try source.removeAsset(h.cx);
    try t.expect(try source.useData(null, &win, h.cx) == null);
    try h.queue.run();
    try t.expectEqual(1, observer.hits);
    var result = (try source.getData(null, &win, h.cx)).?;
    defer result.deinit();
    try source.removeAsset(h.cx);
    var rendered = try ImageSource.from(t.allocator, &result.ok);
    defer rendered.deinit();
    var drops: usize = 0;
    var custom = try ImageSource.initCustom(View, t.allocator, Provider{ .dropped = &drops });
    var shared = custom.clone();
    try t.expect(try custom.useData(null, &win, h.cx) == null);
    custom.deinit();
    try t.expectEqual(0, drops);
    var local = (try shared.getData(null, &win, h.cx)).?;
    defer local.deinit();
    try t.expectEqual(2, local.ok.size(0).height.value);
    try shared.removeAsset(h.cx);
    try t.expect(!shared.isAssetCached(h.cx));
    shared.deinit();
    try t.expectEqual(1, drops);
    var direct = (try rendered.useData(null, &win, h.cx)).?;
    defer direct.deinit();
    try t.expectEqual(result.ok.id(), direct.ok.id());
    try rendered.removeAsset(h.cx);
    try t.expect(!rendered.isAssetCached(h.cx));
}

test "image source explicit cache handles both resource routes and bypasses encoded images" {
    const Policy = struct {
        count: usize = 0,
        pub fn load(self: *@This(), key: *const Resource, _: *View, _: *App) !?ImageResult {
            try t.expect(key.embedded.eqlStr("sample"));
            self.count += 1;
            return null;
        }
    };
    var decoder: SourceDecoder = .{};
    var h = try Harness.init();
    defer h.deinit();
    try h.cx.setGlobal(decoder.services());
    var win: View = .{};
    var handle = try h.cx.create(Policy{});
    defer handle.deinit();
    var explicit = try AnyImageCache.fromEntity(View, &handle);
    defer explicit.deinit();
    var resource = try ImageSource.from(t.allocator, "sample");
    defer resource.deinit();
    _ = try resource.getData(&explicit, &win, h.cx);
    _ = try resource.useData(&explicit, &win, h.cx);
    try t.expect(!resource.isAssetCached(h.cx));
    var source = try ImageSource.from(t.allocator, Image.empty());
    defer source.deinit();
    _ = try source.getData(&explicit, &win, h.cx);
    try t.expect(source.isAssetCached(h.cx));
    try t.expectEqual(2, handle.read(h.cx).count);
    try source.removeAsset(h.cx);
    try h.queue.run();
    try t.expectEqual(0, decoder.hits);
}
