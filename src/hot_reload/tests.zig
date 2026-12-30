const std = @import("std");
const t = std.testing;
const hot = @import("../hot_reload.zig");
const Window = @import("../window.zig").Window;
const App = @import("../app.zig").App;
const Context = @import("../app.zig").Context;
const text = @import("../text_system.zig");
const g = @import("../geometry.zig");
const color = @import("../color.zig");
const div = @import("../div.zig");
const Div = div.Div(Window);
const Entity = @import("../entity.zig").Entity;

const Counter = struct {
    value: i32 = 7,
    renders: usize = 0,
    revised: usize = 0,

    pub fn render(self: *Counter, w: *Window, _: *Context(Counter)) !Div {
        self.renders += 1;
        return (try div.div(Window, w.allocator)).size(g.px(20)).bg(color.red());
    }

    fn replace(self: *Counter, w: *Window, _: *Context(Counter)) anyerror!Window.AnyElement {
        self.revised += 1;
        return Window.E.intoAnyElement((try div.div(Window, w.allocator)).size(g.px(20)).bg(color.blue()));
    }
};

const Component = struct {
    hits: *usize,
    pub fn render(self: Component, w: *Window, _: *App) !Div {
        self.hits.* += 1;
        return div.div(Window, w.allocator);
    }

    fn replace(self: Component, w: *Window, cx: *App) anyerror!Window.AnyElement {
        var table = hot.Patch.init(w.allocator);
        defer table.deinit();
        try t.expectError(error.FrameInProgress, hot.publish(cx, 22, 41, 3, &table));
        self.hits.* += 10;
        return Window.E.intoAnyElement(try div.div(Window, w.allocator));
    }
};

fn draw(w: *Window, handle: *const Entity(Counter), erased: bool) !void {
    const style = @import("../style.zig").StyleRefinement{ .size = .{ .width = .from(g.px(20)), .height = .from(g.px(20)) } };
    const scene = if (erased)
        try w.draw(Window.Views.AnyView.from(try handle.clone()).cached(style))
    else
        try w.draw(Window.Views.cached(try handle.clone(), style));
    try t.expectEqual(1, scene.quads.items.len);
}

test "hot reload refreshes typed and erased mounts, retains entities and rejects mid-frame changes" {
    for ([_]bool{ false, true }) |erased| {
        var cx = try App.init(t.allocator, t.io);
        defer cx.deinit();
        var backend = text.NoopTextSystem.init();
        var fonts = try text.TextSystem.init(t.allocator, t.io, .init(&backend));
        defer fonts.deinit();
        var value = try cx.create(Counter{});
        defer value.deinit();
        const w = try Window.create(&cx, &fonts, .{ .viewport = g.size(g.px(80), g.px(80)) });
        defer w.destroy();
        try draw(w, &value, erased);
        try draw(w, &value, erased);
        try t.expectEqual(1, value.read(&cx).renders);

        const target = hot.Target{ .build_id = 22, .process_id = 41 };
        try hot.install(&cx, target);
        var table = hot.Patch.init(t.allocator);
        defer table.deinit();
        try table.view(Counter, Counter.replace);
        try table.component(Component, Component.replace);
        try t.expect(try hot.publish(&cx, 22, 41, 1, &table));
        try hot.install(&cx, target);
        try draw(w, &value, erased);
        try draw(w, &value, erased);
        try t.expectEqual(1, value.read(&cx).revised);
        try t.expectEqual(7, value.read(&cx).value);
        var hits: usize = 0;
        _ = try w.draw(Component{ .hits = &hits });
        try t.expectEqual(10, hits);
        try t.expect(try hot.publish(&cx, 22, 41, 2, &table));
        _ = try w.draw(Component{ .hits = &hits });
        try t.expectEqual(11, hits);
        try draw(w, &value, erased);
        try t.expectEqual(2, value.read(&cx).renders);
    }
}

test "hot reload ignores missing and stale destinations without consuming the table" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var table = hot.Patch.init(t.allocator);
    defer table.deinit();
    try t.expectError(error.NoDevelopmentHost, hot.publish(&cx, 1, 2, 1, &table));
    try hot.install(&cx, .{ .build_id = 1, .process_id = 2 });
    try t.expectError(error.HostAlreadyInstalled, hot.install(&cx, .{ .build_id = 2, .process_id = 2 }));
    try table.view(Counter, Counter.replace);
    try t.expectError(error.DuplicateRenderer, table.view(Counter, Counter.replace));
    try t.expect(!try hot.publish(&cx, null, 2, 1, &table));
    try t.expect(!try hot.publish(&cx, 1, null, 1, &table));
    try t.expect(!try hot.publish(&cx, 2, 2, 1, &table));
    try t.expect(!try hot.publish(&cx, 1, 3, 1, &table));
    try t.expectEqual(1, table.entries.count());
    try t.expect(try hot.publish(&cx, 1, 2, 18, &table));
    try t.expectEqual(0, table.entries.count());
    try t.expect(!try hot.publish(&cx, 1, 2, 17, &table));
    try t.expect(!try hot.publish(&cx, 1, 2, 18, &table));
    try t.expectEqual(18, cx.hot_reload.revision);
}
