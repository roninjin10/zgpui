//! Shared offscreen setup for the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform/benches/{realistic_ui,dashboard_table,inspector_render}.rs
//! in zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const context = @import("../../bench_context.zig");
const g = @import("../../geometry.zig");
pub const Window = @import("../../window.zig").Window;
pub const App = @import("../../app.zig").App;
pub const Context = @import("../../app.zig").Context;
pub const Entity = @import("../../entity.zig").Entity;
pub const Cx = context.BenchAppContext;
pub const Win = context.BenchWindowContext;
pub const String = @import("../../shared_string.zig").SharedString;
pub const Div = @import("../../div.zig").Div(Window);
pub const px = g.px;
pub const point = g.point;
pub const Size = g.Size(g.Pixels);
pub const Point = g.Point(g.Pixels);
pub const Bounds = g.Bounds(g.Pixels);
pub const rgb = @import("../../color.zig").rgb;
pub const input = @import("../../interactive.zig");
pub const Style = @import("../../style.zig").StyleRefinement;
pub const stats = @import("../../randomized_element_tree.zig").reportSceneStats;
pub const font_files = [_][]const u8{
    @embedFile("../../visual_tests/fonts/ibm-plex-sans/IBMPlexSans-Regular.ttf"),
    @embedFile("../../visual_tests/fonts/ibm-plex-sans/IBMPlexSans-SemiBold.ttf"),
    @embedFile("../../visual_tests/fonts/ibm-plex-sans/IBMPlexSans-Italic.ttf"),
    @embedFile("../../visual_tests/fonts/lilex/Lilex-Regular.ttf"),
    @embedFile("../../visual_tests/fonts/lilex/Lilex-Bold.ttf"),
    @embedFile("../../visual_tests/fonts/lilex/Lilex-Italic.ttf"),
};

pub fn div(w: *Window, comptime source: std.lang.SourceLocation) !Div {
    return @import("../../div.zig").divAt(Window, w.allocator, source);
}

pub fn background(hex: u32) Style {
    return .{ .background = .from(rgb(hex)) };
}

pub fn format(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !String {
    var buf: [128]u8 = undefined;
    return .init(a, try std.fmt.bufPrint(&buf, fmt, args));
}

/// The reference installs inert click listeners on decorative controls so
/// hit testing and event registration contribute to the frame workload.
pub fn click(_: *const input.ClickEvent, _: *Window, _: *App) void {}
pub fn move(w: *Window, position: Point) !void {
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = position } });
}
pub fn refresh(w: *Window, _: *App) void {
    w.refresh();
}
pub fn redraw(win: *Win) !void {
    try win.update(refresh);
    try win.runUntilIdle();
}
pub fn scene(win: *Win) !*const @import("../../scene.zig").Scene {
    return win.update(struct {
        fn read(w: *Window, _: *App) *const @import("../../scene.zig").Scene {
            return w.scene();
        }
    }.read);
}

pub fn viewport(w: *Window, _: *App) Size {
    return w.viewportSize();
}

/// TestPlatform also supports windows with only a sprite atlas. Reject
/// those at setup so even a smoke measurement submits real GPU work.
pub fn emptyWindow(cx: *Cx) !Win {
    const win = try cx.addEmptyWindow();
    var simulated = cx.platform.window(win.windowHandle().id) orelse return error.WindowClosed;
    defer simulated.deinit();
    if (simulated.state.renderer == null) return error.NoHeadlessRenderer;
    return win;
}

/// App.create takes ownership on success. Release partially built models on
/// a failed insertion as well, including nested entity handles.
pub fn create(cx: *App, value: anytype) !Entity(@TypeOf(value)) {
    var owned = value;
    errdefer if (comptime std.meta.hasFn(@TypeOf(value), "deinit")) owned.deinit();
    return cx.create(owned);
}

/// Install the view and drain its initial frame before returning an owned handle.
pub fn mount(win: *Win, comptime T: type, param: anytype) !Entity(T) {
    const Build = struct {
        param: @TypeOf(param),
        pub fn call(self: *const @This(), _: *Window, cx: *App) !Entity(T) {
            return create(cx, try T.init(cx.allocator, self.param));
        }
    };
    var view = try win.replaceRoot(&Build{ .param = param });
    errdefer view.deinit();
    try win.runUntilIdle();
    return view;
}
