//! GPUI examples/paths_bench.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

// Build independent paths once. Every frame submits all 2,000 in paint order.
const star_count = 2000;
pub fn star(a: std.mem.Allocator, dy: f32) !gpui.Path {
    var builder = gpui.PathBuilder.fill(a);
    defer builder.deinit();
    const points = [_][2]f32{ .{ 350, 100 }, .{ 370, 160 }, .{ 430, 160 }, .{ 380, 200 }, .{ 400, 260 }, .{ 350, 220 }, .{ 300, 260 }, .{ 320, 200 }, .{ 270, 160 }, .{ 330, 160 }, .{ 350, 100 } };
    for (points, 0..) |xy, i| {
        const p = media.point(xy[0], xy[1] + dy);
        if (i == 0) try builder.moveTo(p) else try builder.lineTo(p);
    }
    return builder.build();
}
pub const gold = gpui.linearGradient(180, gpui.linearColorStop(rgb(0xfacc15), 0.7), gpui.linearColorStop(rgb(0xd56d0c), 1)).colorSpace(.oklab);

const Bench = struct {
    allocator: std.mem.Allocator,
    stars: []gpui.Path,
    fn create(w: *Window, cx: *gpui.App) !gpui.Entity(Bench) {
        try w.setWindowTitle("Vulkan");
        const paths = try cx.allocator.alloc(gpui.Path, star_count);
        var count: usize = 0;
        errdefer {
            for (paths[0..count]) |*path| path.deinit();
            cx.allocator.free(paths);
        }
        for (paths) |*path| {
            path.* = try star(cx.allocator, 0);
            count += 1;
        }
        return cx.create(Bench{ .allocator = cx.allocator, .stars = paths });
    }
    pub fn deinit(self: *Bench) void {
        for (self.stars) |*path| path.deinit();
        self.allocator.free(self.stars);
    }
    const Draw = struct {
        paths: []const gpui.Path,
        pub fn call(self: *@This(), _: media.Bounds, _: void, w: *Window, _: *gpui.App) !void {
            for (self.paths) |path| try w.paintPath(path, gold);
        }
    };
    pub fn render(self: *Bench, w: *Window, cx: *gpui.Context(Bench)) !Div {
        w.requestAnimationFrame();
        const a = cx.app.allocator;
        var root = (try div(Window, a)).sizeFull();
        errdefer root.deinit();
        return root.child((try gpui.canvas(Window, a, media.prepare, Draw{ .paths = self.stars })).sizeFull());
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(media.centered(cx, 1024, 768), Bench.create);
    if (!headless) return cx.activate(true);
    const host = try handle.erase().resolve(cx);
    for (0..2) |i| {
        if (i != 0) try host.draw(true);
        const paths = host.window.scene().paths.items;
        if (paths.len != star_count) return error.PathBatchTruncated;
        for (paths) |path| if (path.paint.color.color_space != .oklab) return error.MissingGradient;
    }
}
