//! Window scheduling, presentation and inspection from GPUI window.rs,
//! window/a11y.rs and app/async_context.rs at 8033604e6b36, Apache-2.0.
const std = @import("std");
const Window = @import("../../window.zig").Window;
const g = @import("../../geometry.zig");
const scene = @import("../../scene.zig");
const ax = @import("../../a11y.zig");
const s = @import("../../scheduler.zig");
const tasks = @import("../../window_context/tasks.zig");
const capture = @import("../../window_context/callback.zig").capture;
const rendering = @import("../../test_context/rendering.zig");
const Update = @import("dispatch.zig").Update;
const platform = @import("../../platform.zig");

/// Borrow the platform window handle on its owning thread. This is distinct
/// from the typed GPUI root returned by windowHandle. Do not retain it
/// across window teardown or native surface replacement.
pub fn nativeWindowHandle(w: *const Window) !platform.NativeWindowHandle {
    const host = w.host orelse return error.HandleUnavailable;
    if (host.closing) return error.WindowClosed;
    return host.native.windowHandle();
}

/// The display handle has the same lifetime as the native window handle.
pub fn nativeDisplayHandle(w: *const Window) !platform.NativeDisplayHandle {
    const host = w.host orelse return error.HandleUnavailable;
    if (host.closing) return error.WindowClosed;
    return host.native.displayHandle();
}

/// Start a foreground closure with a pinned, weak WindowContext. The job
/// retains its captures through future teardown and consumes them on success.
pub fn spawn(w: *const Window, factory: anytype) !s.Task(tasks.Output(void, @TypeOf(capture(factory)))) {
    return spawnWithPriority(w, .medium, factory);
}

pub fn spawnWithPriority(w: *const Window, priority: s.Priority, factory: anytype) !s.Task(tasks.Output(void, @TypeOf(capture(factory)))) {
    if (w.host) |host| if (host.closing) return error.WindowClosed;
    var context = try w.windowContext();
    defer context.deinit();
    return context.spawnWithPriority(priority, factory);
}

/// Submit the last published scene without redrawing. A deferred draw
/// keeps presentation demand alive, just as it does in the frame pacer.
pub fn presentIfNeeded(w: *Window) !void {
    const host = w.host orelse return error.NoPlatformWindow;
    if (host.closing) return error.WindowClosed;
    if (!host.pacer.needs_present) return;
    if (host.drawInProgress() or host.servicing_frame) return error.FrameInProgress;
    var lease = Update.init(w);
    defer lease.deinit();
    host.rendering = true;
    defer host.rendering = false;
    // A synchronous native request may raise new demand inside present.
    host.pacer.needs_present = false;
    const outcome = host.present() catch |err| {
        host.pacer.needs_present = true;
        host.wakePlatform();
        return err;
    };
    if (outcome == .deferred) host.pacer.needs_present = true;
    if (host.pacer.needs_present) host.wakePlatform();
}

/// Copies survive subsequent draws. Release each returned slice with a.free.
pub fn paintedQuads(w: *const Window, a: std.mem.Allocator) ![]scene.Quad {
    return a.dupe(scene.Quad, w.scene().quads.items);
}

pub fn paintedUnderlines(w: *const Window, a: std.mem.Allocator) ![]scene.Underline {
    return a.dupe(scene.Underline, w.scene().underlines.items);
}

pub fn debugBounds(w: *const Window, selector: []const u8) ?g.Bounds(g.Pixels) {
    return w.rendered_frame.debug_bounds.get(selector);
}

/// Borrowed through the next capture. Use clone to retain the update.
pub fn lastA11yTreeUpdate(w: *const Window) ?*const ax.TreeUpdate {
    return w.a11y.lastA11yTreeUpdate();
}

/// Publish an isolated element with the same input, focus, deferred-draw
/// and layout paths as a frame. The caller owns both returned states and
/// must call deinit. The builder receives (*Window, *App).
pub fn drawElementForTest(w: *Window, origin: g.Point(g.Pixels), space: anytype, builder: anytype) !rendering.Painted(@TypeOf(builder)) {
    var job = rendering.Draw(@TypeOf(builder)).init(origin, space, builder);
    return job.call(w, w.app);
}

test "isolated window drawing retains typed states and owned snapshots without dispatching callbacks" {
    const t = std.testing;
    const px = g.px;
    const App = @import("../../app.zig").App;
    var f: @import("../../element_primitives/testing.zig").Fixture = undefined;
    try f.init(.init(px(144), px(90)), 1);
    defer f.deinit();
    const w = f.window;
    const Probe = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), _: *Window, _: *App) void {
            self.calls += 1;
        }
        fn build(_: *Window, cx: *App) !@import("../../div.zig").Div(Window) {
            return (try @import("../../div.zig").div(Window, cx.allocator)).size(px(40)).debugSelector("panel").bg(@import("../../color.zig").red());
        }
    };
    var probe: Probe = .{};
    try w.onNextFrame(&probe);
    const origin = g.point(px(7), px(12));
    var states = try w.drawElementForTest(origin, w.viewportSize(), Probe.build);
    defer states.deinit();
    try t.expectEqual(0, states.request.child_layout_ids.len);
    try t.expectEqual(0, probe.calls);
    try t.expectEqual(origin, w.debugBounds("panel").?.origin);
    try t.expect(w.debugBounds("missing") == null);
    try t.expectEqual(w.a11y.lastA11yTreeUpdate(), w.lastA11yTreeUpdate());
    const quads = try w.paintedQuads(t.allocator);
    defer t.allocator.free(quads);
    const underlines = try w.paintedUnderlines(t.allocator);
    defer t.allocator.free(underlines);
    try t.expectEqual(1, quads.len);
    try t.expectEqual(0, underlines.len);
    _ = try w.draw(Window.E.Empty{});
    try t.expectEqual(1, probe.calls);
    try t.expectEqual(0, w.scene().quads.items.len);
    try t.expectEqual(40, quads[0].bounds.size.width.value);
    try t.expect(w.debugBounds("panel") == null);
    try t.expectError(error.HandleUnavailable, w.nativeDisplayHandle());
    try t.expectError(error.HandleUnavailable, w.nativeWindowHandle());
    try t.expectError(error.NoPlatformWindow, w.boundsChanged());
    try t.expectError(error.NoPlatformWindow, w.presentIfNeeded());
    try w.requestResize(.init(px(60), px(50)));
    try t.expectEqual(px(60), w.viewportSize().width);
}
