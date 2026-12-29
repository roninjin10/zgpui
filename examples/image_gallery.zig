//! GPUI examples/image_gallery.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const fixtures = @import("media/fixtures.zig");
pub const options = fixtures.options;
const page_size = 30;
const Manual = gpui.RetainAllImageCache;

/// A small bounded LRU. Moving a record to the front moves its request with
/// it. This keeps the order and retained images in sync even when a load fails.
const Lru = struct {
    const Entry = struct {
        resource: gpui.Resource,
        item: gpui.ImageCacheItem,
        fn discard(self: *Entry, w: ?*Window, cx: ?*gpui.App) void {
            if (cx) |app| self.item.removeFromWindows(w, app);
            self.item.deinit();
            self.resource.deinit();
        }
    };
    max_items: usize,
    entries: [page_size]Entry = undefined,
    len: usize = 0,
    fn create(cx: *gpui.App, capacity: usize) !gpui.Entity(Lru) {
        if (capacity == 0 or capacity > page_size) return error.InvalidCacheCapacity;
        var handle = try cx.create(Lru{ .max_items = capacity });
        errdefer handle.deinit();
        var listener = try cx.observeRelease(&handle, release);
        listener.detach();
        return handle;
    }
    fn clear(self: *Lru, cx: ?*gpui.App) void {
        for (self.entries[0..self.len]) |*entry| entry.discard(null, cx);
        self.len = 0;
    }
    fn release(self: *Lru, cx: *gpui.App) void {
        self.clear(cx);
    }
    pub fn deinit(self: *Lru) void {
        self.clear(null);
    }
    fn touch(self: *Lru, src: *const gpui.Resource, w: *Window, cx: *gpui.App) !*gpui.ImageCacheItem {
        for (self.entries[0..self.len], 0..) |entry, i| {
            if (!entry.resource.eql(src.*)) continue;
            std.mem.copyBackwards(Entry, self.entries[1 .. i + 1], self.entries[0..i]);
            self.entries[0] = entry;
            return &self.entries[0].item;
        }
        const request = try gpui.ImageCacheItem.init(src, cx);
        if (self.len == self.max_items) {
            self.len -= 1;
            self.entries[self.len].discard(w, cx);
        }
        std.mem.copyBackwards(Entry, self.entries[1 .. self.len + 1], self.entries[0..self.len]);
        self.entries[0] = .{ .resource = src.clone(), .item = request };
        self.len += 1;
        return &self.entries[0].item;
    }
    pub fn load(self: *Lru, src: *const gpui.Resource, w: *Window, cx: *gpui.App) !?gpui.ImageResult {
        return (try self.touch(src, w, cx)).useImage(w);
    }
};
const LruProvider = struct {
    const Handle = gpui.Entity(Lru);
    id: gpui.ElementId,
    max_items: usize,
    const State = struct {
        cx: *gpui.App,
        max_items: usize,
        pub fn call(self: *State, slot: *?Handle, _: *Window) !gpui.AnyImageCache {
            if (slot.* == null or slot.*.?.read(self.cx).max_items != self.max_items) {
                const next = try Lru.create(self.cx, self.max_items);
                if (slot.*) |*old| old.deinit();
                slot.* = next;
            }
            return gpui.AnyImageCache.fromEntity(Window, &slot.*.?);
        }
    };
    const Scope = struct {
        state: State,
        pub fn call(self: *Scope, id: *const gpui.GlobalElementId, w: *Window) !gpui.AnyImageCache {
            return w.withElementStateMut(Handle, id, &self.state);
        }
    };
    pub fn provide(self: *const LruProvider, w: *Window, cx: *gpui.App) !gpui.AnyImageCache {
        var scope = Scope{ .state = .{ .cx = cx, .max_items = self.max_items } };
        return w.withGlobalId(self.id, &scope);
    }
};
const Gallery = struct {
    const Cx = gpui.Context(Gallery);
    cache: gpui.Entity(Manual),
    total_count: usize = 0,
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(Gallery) {
        var cache = try Manual.init(cx);
        errdefer cache.deinit();
        return cx.create(Gallery{ .cache = cache });
    }
    pub fn deinit(self: *Gallery) void {
        self.cache.deinit();
    }
    fn next(self: *Gallery, _: *const gpui.ClickEvent, w: *Window, cx: *Cx) !void {
        const Clear = struct {
            window: *Window,
            pub fn call(body: *@This(), cache: *Manual, context: *gpui.Context(Manual)) void {
                cache.clear(body.window, context.app);
            }
        };
        var clear = Clear{ .window = w };
        try self.cache.update(cx.app, &clear);
        self.total_count += page_size;
        cx.notify();
    }
    fn gallery(self: *Gallery, a: std.mem.Allocator) !Div {
        var row = (try div(Window, a)).id("image-gallery").flex().flexRow().flexWrap().wFull().flexNone().gapX4().gapY2().justifyAround();
        errdefer row.deinit();
        for (0..page_size) |i| {
            var buf: [96]u8 = undefined;
            row = row.child((try gpui.img(Window, a, try fixtures.url(&buf, self.total_count + i))).size20());
        }
        return row;
    }
    fn header(self: *Gallery, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var row = (try div(Window, a)).wFull().flex().flexRow().justifyBetween();
        errdefer row.deinit();
        row = row.child(try media.label(a, "Example to show images and test memory usage (Rendered: {d} images).", .{self.total_count}));
        return row.child((try div(Window, a)).id("btn").py1().px4().bg(gpui.black()).cursorPointer()
            .hover(gpui.styled(gpui.StyleRefinement{}).opacity(0.8).finish()).textColor(gpui.white())
            .textCenter().w40().child("Next Photos").onClick(media.listen(cx, next)));
    }
    fn panel(a: std.mem.Allocator, comptime id: []const u8) !Div {
        return (try div(Window, a)).id(id).bg(rgb(0xe9e9e9)).textColor(gpui.black())
            .overflowYScroll().p4().sizeFull().flex().flexCol().itemsCenter().gap2();
    }
    pub fn render(self: *Gallery, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).flex().flexCol().sizeFull().bg(gpui.black()).textColor(gpui.white()).child("Manually managed image cache:");
        errdefer root.deinit();
        {
            var manual = try gpui.imageCache(Window, a, try self.cache.clone());
            errdefer manual.deinit();
            manual.style().* = gpui.styled(gpui.StyleRefinement{}).flex1().wFull().minH0().finish();
            const body = blk: {
                var page = try panel(a, "manual");
                errdefer page.deinit();
                page = page.child(try self.header(cx));
                break :blk page.child(try self.gallery(a));
            };
            _ = try manual.child(body);
            root = root.child(manual);
        }
        root = root.child("Automatically managed image cache:");
        var auto = try gpui.imageCache(Window, a, LruProvider{ .id = .from("lru-cache"), .max_items = page_size });
        errdefer auto.deinit();
        auto.style().* = gpui.styled(gpui.StyleRefinement{}).flex1().wFull().minH0().finish();
        const body = blk: {
            var page = try panel(a, "automatic");
            errdefer page.deinit();
            break :blk page.child(try self.gallery(a));
        };
        _ = try auto.child(body);
        return root.child(auto);
    }
};
fn checkLru(cx: *gpui.App, w: *Window) !void {
    var cache = Lru{ .max_items = 2 };
    defer cache.clear(cx);
    for ([_][]const u8{ "app-icon.png", "color.svg", "app-icon.png", "arrow_circle.svg" }) |key| {
        var resource = try gpui.Resource.fromEmbedded(cx.allocator, key);
        defer resource.deinit();
        _ = try cache.touch(&resource, w, cx);
    }
    if (cache.len != 2 or !std.mem.eql(u8, cache.entries[1].resource.bytes(), "app-icon.png") or
        !std.mem.eql(u8, cache.entries[0].resource.bytes(), "arrow_circle.svg")) return error.LruEvictionFailed;
}
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try fixtures.menu(cx, "Image Gallery");
    // Hold workers until eviction so cancellation is exercised deterministically.
    if (headless) _ = try fixtures.testClock(cx);
    var opts = media.centered(cx, 1100, 860);
    opts.titlebar = .{ .title = .newStatic("Image Gallery") };
    const h = try cx.openWindow(opts, Gallery.create);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    if ((try h.read(cx)).cache.read(cx).len() != page_size) return error.PageNotCached;
    for (w.scene().quads.items) |q| {
        if (q.background.tag != .solid or !q.background.solid.eql(gpui.black()) or q.bounds.size.height.value > 100 * w.scaleFactor()) continue;
        const p = q.bounds.center();
        try media.click(w, media.point(p.x.value / w.scaleFactor(), p.y.value / w.scaleFactor()));
        break;
    } else return error.MissingNextButton;
    if ((try h.read(cx)).total_count != page_size or !(try h.read(cx)).cache.read(cx).isEmpty()) return error.CacheNotCleared;
    try host.draw(true);
    if ((try h.read(cx)).cache.read(cx).len() != page_size) return error.PageNotRepopulated;
    try checkLru(cx, w);
}
