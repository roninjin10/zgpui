//! Platform-owned controls inside a real GPUI window. Based on GPUI
//! window/native_view.rs at 8033604e6b36 (Apache-2.0).
//!
//! Native controls share the window's dispatch tree, pointer record and
//! scene. The platform receives the final placements in PlatformWindow.draw,
//! together with the GPUI drawing that opens holes above the controls.
//! NativeViews owns only the weak registry and the focus/keyboard policy.
const std = @import("std");
const App = @import("../app.zig").App;
const Window = @import("../window.zig").Window;
const WindowId = @import("../platform_types.zig").WindowId;
const div = @import("../div.zig");
const Element = @import("../element.zig");
const geo = @import("../geometry.zig");
const events = @import("../interactive.zig");
const api = @import("../native_view.zig");
const NativeView = api.NativeView;
const NativeViewId = api.NativeViewId;
const Bounds = geo.Bounds(geo.Pixels);
const Point = geo.Point(geo.Pixels);
const Div = div.Div(Window);
const Global = ?*const Element.GlobalElementId;
const Inspector = ?*const Window.E.InspectorElementId;

/// Require a live, unparented platform object (NSView on macOS). The caller
/// owns the returned handle and may release its original toolkit reference.
pub fn attachNativeView(w: *Window, view: *anyopaque) !NativeView {
    const host = w.host orelse return error.UnsupportedPlatform;
    if (host.closing) return error.WindowClosed;
    if (w.native_views == null) try installNativeViewAdapter(w, .{
        .context = w,
        .attach_native_view = attach,
        .set_focused_native_view = setFocus,
    });
    return NativeView.init(w.native_views.?, view);
}

/// Use a custom attachment and focus adapter on a hosted window, for
/// example to exercise embedded controls without a desktop compositor.
/// Install once before attaching views. The context must outlive the window.
/// The host owns event dispatch and presentation through PlatformWindow.draw.
pub fn installNativeViewAdapter(w: *Window, adapter: api.Backend) !void {
    const host = w.host orelse return error.UnsupportedPlatform;
    if (host.closing) return error.WindowClosed;
    if (w.native_views != null) return error.NativeViewAdapterInUse;
    if (adapter.present != null or adapter.set_callbacks != null or adapter.attach_native_view == null)
        return error.InvalidNativeViewAdapter;
    w.native_views = try api.NativeViews.init(w.allocator, &w.focus_state, adapter, .{
        .context = w,
        .defer_action = enqueue,
        .key_input = keyInput,
        .hit_test = hit,
    });
}

fn window(ptr: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(ptr.?));
}

fn attach(ptr: ?*anyopaque, id: NativeViewId, view: *anyopaque) !api.Attachment {
    const host = window(ptr).host orelse return error.WindowClosed;
    return host.native.attachNativeView(id, view) orelse error.UnsupportedPlatform;
}

fn setFocus(ptr: ?*anyopaque, id: ?NativeViewId) void {
    const host = window(ptr).host orelse return;
    if (!host.closing) host.native.setFocusedNativeView(id);
}

/// Register by ID even during the root view's constructor, before the host
/// has its root type. Never capture a window pointer in an app effect.
const Deferred = struct {
    id: WindowId,
    action: api.Deferred,

    pub fn call(self: *Deferred, cx: *App) void {
        const runtime = cx.runtime orelse return;
        const host = runtime.lookup(self.id) orelse return;
        if (host.closing) return;
        const previous = host.busy;
        host.busy = true;
        defer if (!previous) host.leave();
        switch (self.action) {
            .refresh => host.window.refresh(),
            .end_composition => {
                var handler = host.input_backend.takeInputHandler() orelse return;
                defer host.input_backend.setInputHandler(handler);
                handler.unmarkTextDuringUpdate(host.window, cx);
            },
        }
    }
};

fn enqueue(ptr: *anyopaque, action: api.Deferred) void {
    const w = window(ptr);
    const host = w.host orelse return;
    if (host.closing) return;
    if (w.app.depth == 0 and action == .refresh) return w.refresh();
    w.app.deferCallback(Deferred{ .id = host.id, .action = action }) catch |err| w.app.recordEffectError(err);
}

fn keyInput(ptr: *anyopaque) api.KeyInput {
    const w = window(ptr);
    return .{
        .tree = &w.rendered_frame.dispatch_tree,
        .pending = if (w.keyboard.pendingInputKeystrokes()) |prefix| .{ .focus = w.focusedId(), .keystrokes = prefix } else null,
        .context = w,
        .flush_pending_input = flush,
        .dispatch_event = dispatch,
    };
}

fn flush(ptr: *anyopaque) void {
    const w = window(ptr);
    w.keyboard.flushPendingInput() catch |err| w.app.recordEffectError(err);
}

fn dispatch(ptr: *anyopaque, input: events.PlatformInput) void {
    const w = window(ptr);
    _ = w.dispatchEvent(&input) catch |err| w.app.recordEffectError(err);
}

pub fn dispatchKeyDownBeforeNativeView(w: *Window, event: events.KeyDownEvent) !bool {
    if (w.phase != .idle or w.invalid_frame) return false;
    const views = w.native_views orelse return false;
    return views.dispatchKeyDownBeforeNativeView(event);
}

pub fn focusNativeView(w: *Window, id: NativeViewId) void {
    if (w.native_views) |views| views.focusNativeView(id);
}

/// First blocker in the hovered prefix, independent of keyboard modality or
/// pointer capture. Reconciled native hitboxes always block the mouse.
fn hit(ptr: *anyopaque, point: Point) ?NativeViewId {
    const w = window(ptr);
    if (w.phase != .idle or w.invalid_frame or w.scene().native_views.items.len == 0) return null;
    var reverse = std.mem.reverseIterator(w.pointer.recordedHitboxes());
    while (reverse.next()) |box| {
        if (box.behavior != .normal and box.contains(point)) return box.native_id;
    }
    return null;
}

pub fn hitTestNativeView(w: *const Window, point: Point) ?NativeViewId {
    const views = w.native_views orelse return null;
    return views.hitTestNativeView(point);
}

/// Mount the full-size native child in a focus-tracking GPUI container.
/// Consumes the supplied handle even on failure.
pub fn intoElement(view: NativeView) !Div {
    const container = div.div(Window, view.state.allocator) catch |err| {
        var owned = view;
        owned.deinit();
        return err;
    };
    return mount(container, view);
}

pub fn mount(container: Div, view: NativeView) Div {
    return container.trackFocus(&view.state.focus_handle).sizeFull().child(Leaf{ .view = view });
}

const Leaf = struct {
    view: NativeView,
    pub const RequestLayoutState = void;
    pub const PrepaintState = ?api.Hitbox;

    pub fn deinit(self: *Leaf) void {
        self.view.deinit();
    }

    pub fn requestLayout(_: *Leaf, _: Global, _: Inspector, w: *Window, cx: *App) !Window.E.LayoutRequest(void) {
        const layout = try w.requestLayout(.{ .size = .full() }, &.{}, cx);
        return .{ .layout_id = layout, .state = {} };
    }

    pub fn prepaint(self: *Leaf, _: Global, _: Inspector, bounds: Bounds, _: *void, w: *Window, _: *App) !?api.Hitbox {
        const owner = self.view.state.window orelse return null;
        if (w.native_views != owner) return null;
        const box = try w.insertHitbox(bounds, .normal);
        if (!bounds.intersect(box.content_mask.bounds).isEmpty()) {
            try w.pointer.frame.markNativeView(self.view.id(), box.id);
        }
        return box;
    }

    pub fn paint(self: *Leaf, _: Global, _: Inspector, _: Bounds, _: *void, state: *?api.Hitbox, w: *Window, _: *App) !void {
        const box = state.* orelse return;
        const scale = w.scaleFactor();
        try w.rendered_frame.insertPrimitive(api.PaintNativeView{
            .order = 0,
            .id = self.view.id(),
            .hitbox_id = box.id,
            .bounds = api.snapBounds(box.bounds, scale),
            .content_mask = .{ .bounds = api.coverBounds(w.contentMask().bounds, scale) },
            .background = self.view.state.background,
        });
    }
};
