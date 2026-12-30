//! Zig rewrite under Apache-2.0 of crates/gpui/src/assets/image_cache.rs
//! and crates/gpui/src/elements/image_cache.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Register each live window with registerWindow and unregister before
//! destroying it or its atlas. Call finishFrame after frame publication.
//! Scopes work on the concrete Window without adding fields. For Div's
//! optional provider API expose ImageCache = AnyImageCache, pushImageCache
//! and popImageCache on Window. resolveImageCache returns an owned handle.
//!
//! Build an imageCache(W, allocator, retainAll(id)) inside the draw arena.
//! The ID borrows names for the frame. Window state owns the persistent
//! entity. The retain-all policy has no capacity or recency eviction.

const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("app.zig");
const App = app.App;
const entity = @import("entity.zig");
const Entity = entity.Entity;
const assets = @import("assets.zig");
const atlas = @import("atlas.zig");
const ac = @import("asset_cache.zig");
const loader = @import("image_loader.zig");
const e = @import("element.zig");
const div = @import("div.zig");
const Callback = @import("div/callback.zig").Callback;
const common = @import("element/common.zig");
const g = @import("geometry.zig");
const Bounds = g.Bounds(g.Pixels);
const style_api = @import("style.zig");
const t = std.testing;

pub const Resource = ac.Resource;
pub const ImageResult = loader.ImageResult;
pub const ImageCacheError = loader.ImageCacheError;

/// Structural cache interface. load(resource, window, app) returns a
/// possibly fallible ?ImageResult. An implementation owns its eviction policy.
pub fn ImageCache(comptime T: type) type {
    if (!@hasDecl(T, "load")) @compileError("image caches must implement load");
    return T;
}

/// A type-erased, strong entity handle with checked window dispatch.
pub const AnyImageCache = struct {
    handle: entity.AnyEntity,
    window_type: entity.TypeId,
    load_fn: *const fn (*const entity.AnyEntity, *const Resource, *anyopaque, *App) anyerror!?ImageResult,

    /// Borrow an Entity(T) pointer and take an independent reference.
    pub fn fromEntity(comptime W: type, handle: anytype) !AnyImageCache {
        const T = ImageCache(@TypeOf(handle.*).Value);
        const Adapter = struct {
            source: *const Resource,
            window: *W,
            pub fn call(self: *@This(), value: *T, context: *app.Context(T)) anyerror!?ImageResult {
                return value.load(self.source, self.window, context.app);
            }
            fn load(erased: *const entity.AnyEntity, source: *const Resource, window: *anyopaque, cx: *App) anyerror!?ImageResult {
                var copy = try erased.clone();
                defer copy.deinit();
                var typed = try copy.downcast(T);
                defer typed.deinit();
                var update = @This(){ .source = source, .window = @ptrCast(@alignCast(window)) };
                return cx.updateEntity(&typed, &update);
            }
        };
        var copy = try handle.clone();
        return .{ .handle = copy.intoAny(), .window_type = .of(W), .load_fn = Adapter.load };
    }

    pub fn clone(self: *const AnyImageCache) !AnyImageCache {
        var result = self.*;
        result.handle = try self.handle.clone();
        return result;
    }
    pub fn deinit(self: *AnyImageCache) void {
        self.handle.deinit();
    }
    pub fn provide(self: *const AnyImageCache, _: anytype, _: *App) !AnyImageCache {
        return self.clone();
    }
    pub fn load(self: *const AnyImageCache, resource: *const Resource, window: anytype, cx: *App) !?ImageResult {
        if (!self.window_type.is(@TypeOf(window.*))) return error.WrongWindowType;
        return self.load_fn(&self.handle, resource, window, cx);
    }
};

/// Window integration is separate from the lifetime of an image handle.
/// Active and idle windows stay registered, so nested window updates cannot
/// hide a window from an eviction. Frame records protect in-flight tiles.
const Binding = struct {
    serial: u64 = 0,
    window: *anyopaque,
    cache: *atlas.WindowImageAtlasCache,
    platform: atlas.PlatformAtlas,
    drop: *const fn (Binding, *const assets.RenderImage) void,
    invalidate: *const fn (*anyopaque, entity.EntityId) anyerror!void,
};

const StackEntry = struct { window: *anyopaque, cache: AnyImageCache };
/// Kept in the app, independently of clearable user globals. Window and
/// atlas addresses remain valid until the owning window unregisters.
pub const Windows = struct {
    bindings: std.ArrayList(Binding) = .empty,
    stack: std.ArrayList(StackEntry) = .empty,

    serial: u64 = 0,

    fn add(self: *Windows, a: Allocator, binding: Binding) !void {
        const slot = try self.bindings.addOne(a);
        self.serial += 1;
        slot.* = binding;
        slot.serial = self.serial;
    }

    // As with app.Dependencies, the host can close windows or register new
    // ones from a callback. Reacquire the ordered list each time and only
    // visit registrations that were live at the start of this dispatch.
    const Cursor = struct {
        end: u64,
        last: u64 = 0,
        index: usize = 0,

        fn next(self: *Cursor, windows: *const Windows) ?Binding {
            const items = windows.bindings.items;
            while (self.index > 0 and (self.index > items.len or items[self.index - 1].serial > self.last)) self.index -= 1;
            if (self.index == items.len or items[self.index].serial > self.end) return null;
            const binding = items[self.index];
            self.last = binding.serial;
            self.index += 1;
            return binding;
        }
    };

    pub fn invalidate(self: *const Windows, cx: *App, id: entity.EntityId) void {
        var cursor = Cursor{ .end = self.serial };
        while (cursor.next(self)) |binding|
            binding.invalidate(binding.window, id) catch |err| cx.recordEffectError(err);
    }
    pub fn deinit(self: *Windows, a: Allocator) void {
        std.debug.assert(self.stack.items.len == 0 and self.bindings.items.len == 0);
        self.stack.deinit(a);
        self.bindings.deinit(a);
    }
};

/// Borrows a pinned Window, its atlas cache and backend until unregister.
/// A host-provided ViewInvalidator takes precedence over the default routing.
pub fn registerWindow(window: anytype, cache: *atlas.WindowImageAtlasCache, platform: atlas.PlatformAtlas) !void {
    const W = @TypeOf(window.*);
    const Adapter = struct {
        fn drop(binding: Binding, image: *const assets.RenderImage) void {
            const win: *W = @ptrCast(@alignCast(binding.window));
            const frame = &win.rendered_frame;
            binding.cache.dropImage(image.atlasSource(), binding.platform, frame.painted_images.items, &frame.records);
        }
        fn invalidate(raw: *anyopaque, id: entity.EntityId) !void {
            const win: *W = @ptrCast(@alignCast(raw));
            var path = win.rendered_frame.dispatch_tree.viewPathReversed(id);
            if (id.eql(win.root_view) or path.next() != null)
                win.markViewDirty(id) catch |err| {
                    win.refresh();
                    return err;
                };
        }
    };
    const cx = window.app;
    const windows = &cx.image_windows;
    for (windows.bindings.items) |binding| if (binding.window == @as(*anyopaque, window)) return error.WindowAlreadyRegistered;
    try windows.add(cx.allocator, .{
        .window = window,
        .cache = cache,
        .platform = platform,
        .drop = Adapter.drop,
        .invalidate = Adapter.invalidate,
    });
}

pub fn unregisterWindow(window: anytype) void {
    const list = &window.app.image_windows.bindings;
    for (list.items, 0..) |binding, i| if (binding.window == @as(*anyopaque, window)) {
        _ = list.orderedRemove(i);
        return;
    };
}

/// Publish actual painted frame keys, including replayed records, and reap
/// images whose final RenderImage owner disappeared without explicit removal.
pub fn finishFrame(window: anytype) !void {
    for (window.app.image_windows.bindings.items) |binding| if (binding.window == @as(*anyopaque, window)) {
        const frame = &window.rendered_frame;
        binding.cache.reapDroppedImages(binding.platform, frame.painted_images.items, &frame.records);
        if (comptime @hasField(@TypeOf(window.*), "sprite_painter")) {
            if (binding.cache == &window.sprite_painter.image_atlas_cache)
                return window.sprite_painter.finishRecordedFrame(frame.painted_images.items);
        }
        return binding.cache.finishFrame(binding.platform, frame.painted_images.items);
    };
    return error.WindowNotRegistered;
}

/// Optional additional App hook for windows managed outside this registry.
/// The image is borrowed. Clone it if the platform must defer the drop.
pub const ImageDrop = struct {
    context: *anyopaque,
    drop: *const fn (*anyopaque, *const assets.RenderImage, ?*anyopaque) void,
};

pub fn dropImage(image: *const assets.RenderImage, current_window: ?*anyopaque, cx: *App) void {
    var cursor = Windows.Cursor{ .end = cx.image_windows.serial };
    while (cursor.next(&cx.image_windows)) |binding| binding.drop(binding, image);
    if (cx.tryGlobal(ImageDrop)) |hook| hook.drop(hook.context, image, current_window);
}

/// Borrow a cache for a balanced synchronous window scope. The caller
/// releases the handle after pop, matching Div's CacheScope convention.
pub fn pushImageCache(window: anytype, cache: AnyImageCache) !void {
    if (!cache.window_type.is(@TypeOf(window.*))) return error.WrongWindowType;
    try window.app.image_windows.stack.append(window.app.allocator, .{ .window = window, .cache = cache });
}
pub fn popImageCache(window: anytype) void {
    const stack = &window.app.image_windows.stack;
    const last = stack.pop().?;
    std.debug.assert(last.window == @as(*anyopaque, window));
}

/// Null leaves the outer scope in effect. The caller owns the supplied
/// cache through the callback. Errors unwind the scope before returning.
pub fn withImageCache(window: anytype, cache: ?*const AnyImageCache, callback: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(callback, .{window}))) {
    if (cache) |value| try pushImageCache(window, value.*);
    defer if (cache != null) popImageCache(window);
    return entity.invoke(callback, .{window});
}

/// Explicit cache first, then the innermost provider for this window.
pub fn resolveImageCache(window: anytype, explicit: ?*const AnyImageCache) !?AnyImageCache {
    if (explicit) |cache| return try cache.clone();
    const stack = window.app.image_windows.stack.items;
    var i = stack.len;
    while (i > 0) {
        i -= 1;
        if (stack[i].window == @as(*anyopaque, window)) return try stack[i].cache.clone();
    }
    return null;
}

/// One independently cancellable request. A custom policy must call
/// removeFromWindows before discarding a completed item.
pub const ImageCacheItem = struct {
    pending: ac.CachedLoad(ImageResult),

    pub fn init(source: *const Resource, cx: *App) !ImageCacheItem {
        return .{ .pending = try .init(try loader.ImgResourceLoader.load(source, cx), cx) };
    }
    pub fn deinit(self: *ImageCacheItem) void {
        self.pending.deinit();
    }
    pub fn get(self: *const ImageCacheItem) !?ImageResult {
        return self.pending.get();
    }
    pub fn useImage(self: *const ImageCacheItem, window: anytype) !?ImageResult {
        return self.pending.useBy(window.currentView());
    }
    pub fn removeFromWindows(self: *const ImageCacheItem, window: ?*anyopaque, cx: *App) void {
        var result = (self.get() catch return) orelse return;
        defer result.deinit();
        if (result == .ok) dropImage(&result.ok, window, cx);
    }
    pub fn format(self: ImageCacheItem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var result = (self.get() catch |err| return w.print("ImageCacheItem {{ result: {t} }}", .{err})) orelse
            return w.writeAll("ImageCacheItem { result: None }");
        defer result.deinit();
        switch (result) {
            .ok => |v| try w.print("ImageCacheItem {{ result: Ok({f}) }}", .{v}),
            .err => |v| try w.print("ImageCacheItem {{ result: Err({f}) }}", .{v}),
        }
    }
};

/// Retains successes, failures and outstanding requests until clear,
/// targeted removal, or the final entity release.
pub const RetainAllImageCache = struct {
    const Self = @This();
    const Map = std.HashMapUnmanaged(Resource, ImageCacheItem, Resource.Context, 80);
    allocator: Allocator,
    items: Map = .empty,

    pub fn init(cx: *App) !Entity(Self) {
        var result = try cx.create(Self{ .allocator = cx.allocator });
        errdefer result.deinit();
        var listener = try cx.observeRelease(&result, release);
        listener.detach();
        return result;
    }
    fn release(self: *Self, cx: *App) void {
        self.drain(null, cx);
    }
    pub fn deinit(self: *Self) void {
        // Shutdown may destroy the App after its release listeners are gone.
        self.drain(null, null);
    }
    fn drain(self: *Self, window: ?*anyopaque, cx: ?*App) void {
        var old = self.items;
        self.items = .empty;
        defer old.deinit(self.allocator);
        var it = old.iterator();
        while (it.next()) |entry| {
            if (cx) |context| entry.value_ptr.removeFromWindows(window, context);
            entry.value_ptr.deinit();
            entry.key_ptr.deinit();
        }
    }
    pub fn load(self: *Self, source: *const Resource, window: anytype, cx: *App) !?ImageResult {
        const entry = try self.items.getOrPut(self.allocator, source.*);
        if (!entry.found_existing) {
            entry.value_ptr.* = ImageCacheItem.init(source, cx) catch |err| {
                self.items.removeByPtr(entry.key_ptr);
                return err;
            };
            entry.key_ptr.* = source.clone();
        }
        return entry.value_ptr.useImage(window);
    }
    pub fn clear(self: *Self, window: anytype, cx: *App) void {
        self.drain(window, cx);
    }
    pub fn remove(self: *Self, source: *const Resource, window: anytype, cx: *App) void {
        var entry = self.items.fetchRemove(source.*) orelse return;
        defer entry.key.deinit();
        defer entry.value.deinit();
        entry.value.removeFromWindows(window, cx);
    }
    pub fn len(self: *const Self) usize {
        return self.items.count();
    }
    pub fn isEmpty(self: *const Self) bool {
        return self.len() == 0;
    }
    pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("HashMapImageCache {{ num_images: {d} }}", .{self.len()});
    }
};

pub fn retainAll(id: anytype) RetainAllImageCacheProvider {
    return .{ .id = .from(id) };
}

/// Persistent per-element cache scoped by the full element path and state
/// type. ElementStates owns the handle and retains it across frame replays.
pub const RetainAllImageCacheProvider = struct {
    id: e.ElementId,

    pub fn provide(self: *const @This(), window: anytype, cx: *App) !AnyImageCache {
        const W = @TypeOf(window.*);
        const Handle = Entity(RetainAllImageCache);
        const State = struct {
            cx: *App,
            pub fn call(body: *@This(), slot: *?Handle, _: *W) !AnyImageCache {
                if (slot.* == null) slot.* = try RetainAllImageCache.init(body.cx);
                return AnyImageCache.fromEntity(W, &slot.*.?);
            }
        };
        const Scope = struct {
            state: State,
            pub fn call(body: *@This(), id: *const e.GlobalElementId, win: *W) !AnyImageCache {
                return win.withElementStateMut(Handle, id, &body.state);
            }
        };
        var scope = Scope{ .state = .{ .cx = cx } };
        return window.withGlobalId(self.id, &scope);
    }
};

/// Accepts an Entity(T), provider.provide(window, app), or callable.
/// Values transfer ownership, including on allocation failure. Pointers borrow.
pub fn ImageCacheProvider(comptime W: type) type {
    const Call = Callback(struct { *W, *App }, AnyImageCache);
    return struct {
        callback: Call,
        fn provideMapped(value: anytype, args: anytype) anyerror!AnyImageCache {
            if (comptime std.meta.hasMethod(@TypeOf(value), "provide")) return value.provide(args[0], args[1]);
            if (comptime std.meta.hasMethod(@TypeOf(value), "intoAny")) return AnyImageCache.fromEntity(W, value);
            return entity.invoke(value, args);
        }
        pub fn init(a: Allocator, provider: anytype) !@This() {
            return .{ .callback = try Call.initMapped(a, provider, provideMapped) };
        }
        pub fn deinit(self: *@This()) void {
            self.callback.deinit();
        }
        pub fn provide(self: *@This(), window: *W, cx: *App) !AnyImageCache {
            return self.callback.call(.{ window, cx });
        }
    };
}

pub fn imageCache(comptime W: type, a: Allocator, provider: anytype) !ImageCacheElement(W) {
    return .init(a, provider);
}

/// The scope is active during layout and paint only. Provider invocation,
/// scope unwinding, child storage and layout state follow Elements(W).
pub fn ImageCacheElement(comptime W: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    const Id = ?*const e.GlobalElementId;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = div.DivFrameState(W);
        pub const PrepaintState = void;
        pub const child = UI.ParentElement(Self).child;
        pub const children = UI.ParentElement(Self).children;
        allocator: Allocator,
        provider: ImageCacheProvider(W),
        patch: style_api.StyleRefinement = .{},
        items: std.ArrayList(UI.AnyElement) = .empty,

        pub fn init(a: Allocator, provider: anytype) !Self {
            return .{ .allocator = a, .provider = try .init(a, provider) };
        }
        pub fn deinit(self: *Self) void {
            self.provider.deinit();
            for (self.items.items) |*item| item.deinit();
            self.items.deinit(self.allocator);
        }
        pub fn extend(self: *Self, values: []const UI.AnyElement) !void {
            try self.items.appendSlice(self.allocator, values);
        }
        pub fn style(self: *Self) *style_api.StyleRefinement {
            return &self.patch;
        }
        pub fn id(_: *const Self) ?e.ElementId {
            return null;
        }
        pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
            return null;
        }
        pub fn requestLayout(self: *Self, _: Id, _: Inspector, window: *W, cx: *App) anyerror!UI.LayoutRequest(RequestLayoutState) {
            var cache = try self.provider.provide(window, cx);
            defer cache.deinit();
            try pushImageCache(window, cache);
            defer popImageCache(window);
            const ids = try cx.allocator.alloc(W.LayoutId, self.items.items.len);
            errdefer cx.allocator.free(ids);
            for (self.items.items, ids) |*item, *layout| layout.* = try item.requestLayout(window, cx);
            const resolved = style_api.Style.refined(.{}, self.patch);
            return .{ .layout_id = try window.requestLayout(resolved, ids, cx), .state = .{ .child_layout_ids = ids } };
        }
        pub fn prepaint(self: *Self, _: Id, _: Inspector, _: Bounds, _: *RequestLayoutState, window: *W, cx: *App) anyerror!void {
            for (self.items.items) |*item| {
                var focus = try item.prepaint(window, cx);
                if (focus) |*handle| handle.deinit();
            }
        }
        pub fn paint(self: *Self, _: Id, _: Inspector, _: Bounds, _: *RequestLayoutState, _: *void, window: *W, cx: *App) anyerror!void {
            var cache = try self.provider.provide(window, cx);
            defer cache.deinit();
            try pushImageCache(window, cache);
            defer popImageCache(window);
            for (self.items.items) |*item| try item.paint(window, cx);
        }
    };
}

const Harness = @import("asset_cache/testing.zig").Harness;
const Window = @import("window.zig").Window;
const ts = @import("text_system.zig");
const Files = struct {
    reads: usize = 0,
    pub fn read(self: *@This(), a: Allocator, path: []const u8, _: @import("file_system.zig").ReadLimit) ![]u8 {
        self.reads += 1;
        if (std.mem.eql(u8, path, "failure")) return error.FileNotFound;
        return a.dupe(u8, path);
    }
    pub fn decode(_: *const @This(), _: []const u8, _: ?*const assets.ImageFormat, _: assets.ImageDecodeLimits) !?assets.RenderImage {
        return try assets.RenderImage.forTest(t.allocator, 2, 2, 1);
    }
    fn services(self: *Files) loader.Services {
        return .{ .file_system = .init(self), .decoder = .init(self), .log = expectedError };
    }
    fn expectedError(err: *const ImageCacheError) void {
        std.debug.assert(err.io == error.FileNotFound);
    }
};

const DrawProbe = struct {
    const Id = ?*const e.GlobalElementId;
    const Inspector = ?*const Window.E.InspectorElementId;
    pub const RequestLayoutState = void;
    pub const PrepaintState = void;
    data: *Drawing,

    fn check(self: *@This(), window: *Window, cx: *App) !void {
        var cache = (try resolveImageCache(window, null)) orelse return error.MissingScope;
        defer cache.deinit();
        if (self.data.cache_id) |id| try t.expect(id.eql(cache.handle.entityId())) else self.data.cache_id = cache.handle.entityId();
        var key = try Resource.fromPath(t.allocator, "/synthetic/icon");
        defer key.deinit();
        if (try cache.load(&key, window, cx)) |image| {
            var result = image;
            defer result.deinit();
            self.data.hits += 1;
            if (window.phase == .paint) {
                self.data.params = result.ok.params(1);
                const frame: *@import("frame_records.zig").Frame(Window.Payloads) = &window.rendered_frame;
                _ = (try self.data.cache.imageTileForPaint(result.ok.atlasSource(), 1, null, self.data.platform, &frame.records)).?;
                var scratch = atlas.PaintRecords.init(cx.allocator);
                defer scratch.deinit();
                _ = (try self.data.other_cache.imageTileForPaint(result.ok.atlasSource(), 1, null, self.data.other_platform, &scratch)).?;
                const tile_key = atlas.AtlasKey{ .image = self.data.params.? };
                try t.expect(self.data.other_platform.contains(tile_key));
                // Only the first window has journaled this image for paint.
                dropImage(&result.ok, window, cx);
                try t.expect(self.data.platform.contains(tile_key));
                try t.expect(!self.data.other_platform.contains(tile_key));
            }
        }
    }
    pub fn requestLayout(self: *@This(), _: Id, _: Inspector, win: *Window, cx: *App) !Window.E.LayoutRequest(void) {
        try self.check(win, cx);
        return .{ .layout_id = try win.requestLayout(.{}, &.{}, cx), .state = {} };
    }
    pub fn prepaint(_: *@This(), _: Id, _: Inspector, _: Bounds, _: *void, win: *Window, _: *App) !void {
        try t.expect(try resolveImageCache(win, null) == null);
    }
    pub fn paint(self: *@This(), _: Id, _: Inspector, _: Bounds, _: *void, _: *void, win: *Window, cx: *App) !void {
        try self.check(win, cx);
        if (self.data.fail) return error.ChildPaintFailed;
    }
};

const Drawing = struct {
    cache: *atlas.WindowImageAtlasCache,
    platform: atlas.PlatformAtlas,
    other_cache: *atlas.WindowImageAtlasCache,
    other_platform: atlas.PlatformAtlas,
    cache_id: ?entity.EntityId = null,
    params: ?atlas.RenderImageParams = null,
    hits: usize = 0,
    fail: bool = false,

    pub fn call(self: *@This(), _: *Window, cx: *App) !ImageCacheElement(Window) {
        // A changing label still addresses the same provider.
        var title = @import("text.zig").Text.init("feed", if (self.cache_id == null) "Loading" else "Feed");
        defer title.deinit();
        var root = try imageCache(Window, cx.allocator, retainAll(title.id().?));
        errdefer root.deinit();
        root.style().display = .flex;
        _ = try root.child(DrawProbe{ .data = self });
        _ = try root.child((try div.div(Window, cx.allocator)).w(g.px(4)).h(g.px(3)));
        return root;
    }
};

test "image cache element preserves state, invalidates a real Window and protects frame tiles" {
    var files: Files = .{};
    var h = try Harness.init();
    defer h.deinit();
    try h.cx.setGlobal(files.services());
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    var backend = try atlas.PackedAtlas.init(t.allocator);
    defer backend.deinit();
    backend.backend.max_dimension = .init(16);
    var other_backend = try atlas.PackedAtlas.init(t.allocator);
    defer other_backend.deinit();
    other_backend.backend.max_dimension = .init(16);
    const window = try Window.create(h.cx, &system, .{ .viewport = g.size(g.px(100), g.px(60)), .sprite_atlas = backend.platform() });
    defer window.destroy();
    const other = try Window.create(h.cx, &system, .{ .viewport = g.size(g.px(80), g.px(50)), .root_view = .fromU64(900), .sprite_atlas = other_backend.platform() });
    defer other.destroy();
    var drawing = Drawing{ .cache = &window.sprite_painter.image_atlas_cache, .platform = backend.platform(), .other_cache = &other.sprite_painter.image_atlas_cache, .other_platform = other_backend.platform() };
    try t.expectError(error.WindowAlreadyRegistered, registerWindow(window, drawing.cache, drawing.platform));
    _ = try window.render(&drawing);
    try t.expect(!window.dirty);
    try h.queue.run();
    try t.expect(window.dirty and window.isViewDirty(window.root_view));
    try t.expect(!other.isViewDirty(window.root_view));
    _ = try window.render(&drawing);
    try t.expectEqual(2, drawing.hits);
    try t.expectEqual(1, files.reads);
    const key = atlas.AtlasKey{ .image = drawing.params.? };
    try t.expect(drawing.platform.contains(key));
    try t.expectEqual(1, window.rendered_frame.painted_images.items.len);
    try t.expect(try resolveImageCache(window, null) == null);
    _ = try window.draw(Window.E.Empty{});
    try t.expect(!drawing.platform.contains(key));
    try t.expectEqual(0, window.element_states.count());
    drawing.cache_id = null;
    drawing.fail = true;
    try t.expectError(error.ChildPaintFailed, window.render(&drawing));
    try t.expect(try resolveImageCache(window, null) == null);
    try h.queue.run();
    try t.expectEqual(1, files.reads);
    try h.cx.checkEffects();
}

test "image cache retain all deduplicates, clears failures, cancels loads and drops exactly once" {
    const Host = struct {
        app: *App,
        pub fn currentView(_: *@This()) entity.EntityId {
            return .fromU64(41);
        }
    };
    const Drops = struct {
        current: usize = 0,
        released: usize = 0,
        fn drop(raw: *anyopaque, image: *const assets.RenderImage, window: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(image.frameCount() == 2);
            if (window != null) self.current += 1 else self.released += 1;
        }
    };
    var drops: Drops = .{};
    var files: Files = .{};
    var h = try Harness.init();
    defer h.deinit();
    try h.cx.setGlobal(files.services());
    try h.cx.setGlobal(ImageDrop{ .context = &drops, .drop = Drops.drop });
    var window = Host{ .app = h.cx };
    var first = try RetainAllImageCache.init(h.cx);
    defer first.deinit();
    var second = try RetainAllImageCache.init(h.cx);
    defer second.deinit();
    var provider = try ImageCacheProvider(Host).init(t.allocator, &first);
    defer provider.deinit();
    var any = try provider.provide(&window, h.cx);
    defer any.deinit();
    var other = try AnyImageCache.fromEntity(Host, &second);
    defer other.deinit();
    const Inspect = struct {
        fn inspect(win: *Host) !entity.EntityId {
            var active = (try resolveImageCache(win, null)).?;
            defer active.deinit();
            return active.handle.entityId();
        }
        fn nested(win: *Host) !entity.EntityId {
            return withImageCache(win, null, inspect);
        }
    };
    try t.expect((try withImageCache(&window, &any, Inspect.nested)).eql(first.entityId()));
    try t.expect(try resolveImageCache(&window, null) == null);
    {
        try pushImageCache(&window, other);
        defer popImageCache(&window);
        try pushImageCache(&window, any);
        defer popImageCache(&window);
        var scoped = (try resolveImageCache(&window, null)).?;
        defer scoped.deinit();
        var explicit = (try resolveImageCache(&window, &other)).?;
        defer explicit.deinit();
        try t.expect(scoped.handle.entityId().eql(first.entityId()));
        try t.expect(explicit.handle.entityId().eql(second.entityId()));
    }
    var key = try Resource.fromPath(t.allocator, "sample");
    defer key.deinit();
    var bad = try Resource.fromPath(t.allocator, "failure");
    defer bad.deinit();
    try t.expect(try any.load(&key, &window, h.cx) == null);
    try t.expect(try any.load(&key, &window, h.cx) == null);
    try t.expect(try any.load(&bad, &window, h.cx) == null);
    try h.queue.run();
    var image = (try any.load(&key, &window, h.cx)).?;
    defer image.deinit();
    var failure = (try any.load(&bad, &window, h.cx)).?;
    defer failure.deinit();
    try t.expectEqual(error.FileNotFound, failure.err.io);
    try t.expectEqual(2, files.reads);
    {
        var lease = try h.cx.entities.tryLease(&first);
        defer h.cx.entities.endLease(&lease);
        const cache = lease.getMut();
        try t.expectEqual(2, cache.len());
        cache.remove(&key, &window, h.cx);
        cache.remove(&key, &window, h.cx);
        _ = try cache.load(&key, &window, h.cx);
        cache.clear(&window, h.cx);
        try t.expect(cache.isEmpty());
    }
    try h.queue.run();
    try t.expectEqual(2, files.reads);
    try t.expectEqual(1, drops.current);
    try t.expectEqual(2, image.ok.frameCount());
    _ = try other.load(&key, &window, h.cx);
    try h.queue.run();
    second.deinit();
    try h.cx.flush();
    try t.expectEqual(0, drops.released);
    other.deinit();
    try h.cx.flush();
    try t.expectEqual(1, drops.released);
}

test "image cache visits only original live windows when callbacks unregister and register windows" {
    const Host = struct {
        app: *App,
        cache: *atlas.WindowImageAtlasCache,
        platform: atlas.PlatformAtlas,
        successor: ?*@This() = null,
        notifications: usize = 0,
        evictions: usize = 0,

        fn add(self: *@This()) !void {
            try self.app.image_windows.add(self.app.allocator, .{
                .window = self,
                .cache = self.cache,
                .platform = self.platform,
                .drop = drop,
                .invalidate = notify,
            });
        }
        fn notify(raw: *anyopaque, _: entity.EntityId) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.notifications += 1;
            if (self.successor) |next| {
                unregisterWindow(self);
                const list = &self.app.image_windows.bindings;
                try list.ensureTotalCapacity(self.app.allocator, list.capacity + 1);
                try next.add();
            }
        }
        fn drop(binding: Binding, _: *const assets.RenderImage) void {
            const self: *@This() = @ptrCast(@alignCast(binding.window));
            self.evictions += 1;
            unregisterWindow(self);
        }
    };
    var h = try Harness.init();
    defer h.deinit();
    var backend = try atlas.PackedAtlas.init(t.allocator);
    defer backend.deinit();
    var cache = atlas.WindowImageAtlasCache.init(t.allocator, 0);
    defer cache.deinit();
    var hosts: [4]Host = @splat(.{ .app = h.cx, .cache = &cache, .platform = backend.platform() });
    hosts[0].successor = &hosts[3];
    defer for (&hosts) |*host| unregisterWindow(host);
    for (hosts[0..3]) |*host| try host.add();
    h.cx.image_windows.invalidate(h.cx, .fromU64(7));
    try h.cx.checkEffects();
    for (&hosts, 0..) |*host, i| try t.expectEqual(@intFromBool(i < 3), host.notifications);
    var image = try assets.RenderImage.forTest(t.allocator, 1, 1, 1);
    defer image.deinit();
    dropImage(&image, null, h.cx);
    for (&hosts, 0..) |*host, i| try t.expectEqual(@intFromBool(i != 0), host.evictions);
    try t.expectEqual(0, h.cx.image_windows.bindings.items.len);
}

test "image cache completion reaches every still-mounted window sharing a subscribed view" {
    var h = try Harness.init();
    defer h.deinit();
    var files: Files = .{};
    try h.cx.setGlobal(files.services());
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const size = g.size(g.px(40), g.px(32));
    const left = try Window.create(h.cx, &system, .{ .viewport = size });
    defer left.destroy();
    const right = try Window.create(h.cx, &system, .{ .viewport = size, .root_view = left.root_view });
    defer right.destroy();
    const other = try Window.create(h.cx, &system, .{ .viewport = size, .root_view = .fromU64(777) });
    defer other.destroy();
    for ([_]*Window{ left, right, other }) |window| _ = try window.draw(Window.E.Empty{});
    var key = try Resource.fromPath(t.allocator, "shared");
    defer key.deinit();
    var item = try ImageCacheItem.init(&key, h.cx);
    defer item.deinit();
    try t.expect(try item.useImage(left) == null);
    try t.expect(try item.useImage(right) == null);
    {
        const closed = try Window.create(h.cx, &system, .{ .viewport = size, .root_view = left.root_view });
        defer closed.destroy();
        try t.expect(try item.useImage(closed) == null);
    }
    try h.queue.run();
    try h.cx.checkEffects();
    try t.expectEqual(1, files.reads);
    try t.expect(left.dirty and right.dirty and !other.dirty);
    try t.expect(left.isViewDirty(left.root_view) and right.isViewDirty(right.root_view));
}
