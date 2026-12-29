//! Window, frame and pointer helpers. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs (8033604e6b36262fd4548998ff5d0091d824ff37).
//!
//! Frame.beginFrame clears instance counters and hitbox IDs. Pass rootSize
//! to the main root, prepaint the panel immediately after the main root,
//! paint it before deferred draws, and paintInspectorHitbox last. The caller
//! owns the optional panel element on every path, including failed frames.
//!
//! The pinned Window owns both the inspector and its pointer hooks. Closing
//! it drops the per-window state and releases the frame maps immediately.
const std = @import("std");
const api = @import("../inspector.zig");
const common = @import("../element/common.zig");
const Inspector = api.Inspector;
const Id = api.InspectorElementId;
const Path = api.InspectorElementPath;
const App = @import("../app.zig").App;
const entity = @import("../entity.zig");
const Window = @import("../window.zig").Window;
const pointer = @import("../window_pointer.zig");
const MouseEvent = @import("../interactive.zig").MouseEvent;
const FrameInspector = @import("../frame_records/metadata.zig").Inspector;
const Paint = @import("../window/paint.zig");
const Patch = @import("../style.zig").StyleRefinement;
const g = @import("../geometry.zig");
const px = g.px;
const Size = g.Size(g.Pixels);

/// A per-window strong view handle. Frame bookkeeping stays in Frame.inspector.
pub const WindowInspector = struct {
    view: ?entity.Entity(Inspector) = null,
    rendering_panel: bool = false,
    state_lease: ?*const Inspector = null,

    pub fn deinit(self: *WindowInspector) void {
        if (self.view) |*handle| handle.deinit();
        self.* = .{};
    }

    pub fn toggleInspector(self: *WindowInspector, window: *Window, cx: *App) !void {
        if (cx != window.app) return error.WrongContext;
        if (self.rendering_panel) return error.InspectorBusy;
        // An observeNew callback can toggle the inspector itself. Publish
        // the handle and invalidate before delivering creation or release.
        cx.startUpdate();
        defer cx.finishUpdate();
        if (self.view != null) {
            self.deinit();
            window.rendered_frame.inspector.deinit(window.allocator);
        } else {
            self.view = try cx.create(Inspector.init(cx.allocator));
        }
        window.refresh();
    }

    /// Also false during panel construction, to exclude the inspector itself.
    pub fn inspectorEnabled(self: *const WindowInspector) bool {
        return self.view != null and !self.rendering_panel;
    }

    fn read(self: *const WindowInspector, cx: *App) !?*const Inspector {
        if (!self.inspectorEnabled()) return null;
        if (self.state_lease) |inspector| return inspector;
        return try cx.entities.tryRead(&self.view.?);
    }

    pub fn isInspectorPicking(self: *const WindowInspector, cx: *App) bool {
        const inspector = self.read(cx) catch |err| {
            cx.recordEffectError(err);
            return false;
        };
        return if (inspector) |value| value.isPicking() else false;
    }

    pub fn withInspectorState(self: *WindowInspector, comptime T: type, id: ?*const Id, window: *Window, cx: *App, callback: anytype) anyerror!?common.Payload(@TypeOf(entity.invoke(callback, .{ @as(*?T, undefined), window }))) {
        if (cx != window.app) return error.WrongContext;
        if (id == null or !self.inspectorEnabled()) return null;
        // A callback may close the window's inspector. Hold the entity until
        // its lease has been returned to the app.
        if (self.state_lease != null) return error.InspectorStateInUse;
        cx.startUpdate();
        defer cx.finishUpdate();
        var handle = try self.view.?.clone();
        defer handle.deinit();
        var lease = try cx.entities.tryLease(&handle);
        defer cx.entities.endLease(&lease);
        const inspector = lease.getMut();
        if (!inspector.matches(id)) return null;
        self.state_lease = inspector;
        defer self.state_lease = null;
        return try inspector.withActiveElementState(T, window, callback);
    }

    /// Layout captures the initial style. Prepaint only updates known state.
    pub fn divInspectorState(self: *WindowInspector, id: ?*const Id, base: ?Patch, cx: *App) !?*api.DivInspectorState {
        if (id == null or !self.inspectorEnabled()) return null;
        if (self.state_lease != null) return error.InspectorStateInUse;
        var lease = try cx.entities.tryLease(&self.view.?);
        defer cx.entities.endLease(&lease);
        return lease.getMut().divInspectorState(id, base);
    }

    /// Assign instance numbers in request-layout order, independently of
    /// the dynamic child prepaint order. The returned ID owns its path.
    pub fn buildInspectorElementId(self: *const WindowInspector, window: *Window, path: *const Path) !Id {
        if (!self.inspectorEnabled()) return error.InspectorClosed;
        return window.rendered_frame.inspector.build(window.allocator, path);
    }

    pub fn insertInspectorHitbox(self: *const WindowInspector, window: *Window, hitbox: pointer.HitboxId, id: ?*const Id, cx: *App) !void {
        if (cx != window.app) return error.WrongContext;
        if (id == null) return;
        const inspector = try self.read(cx) orelse return;
        try window.rendered_frame.inspector.insert(window.allocator, hitbox, id, inspector.isPicking());
    }

    pub fn rootSize(self: *const WindowInspector, window: *const Window) Size {
        var size = window.viewportSize();
        if (self.inspectorEnabled()) size.width = px(@max(0, size.width.value - window.remSize().value * 30));
        return size;
    }

    pub fn prepaintInspector(self: *WindowInspector, window: *Window, cx: *App) anyerror!?Window.AnyElement {
        if (!self.inspectorEnabled()) return null;
        self.rendering_panel = true;
        defer self.rendering_panel = false;
        const width = window.remSize().mul(30);
        const viewport = window.viewportSize();
        const origin = g.point(viewport.width.sub(width), px(0));
        const space = Window.AvailableSpace.fromSize(.init(width, viewport.height));
        var panel = try Window.Views.AnyView.from(try self.view.?.clone()).intoAnyElement();
        errdefer panel.deinit();
        if (try panel.prepaintAsRoot(origin, space, window, cx)) |focus| {
            var owned = focus;
            owned.deinit();
        }
        return panel;
    }

    pub fn paintInspector(_: *WindowInspector, panel: *?Window.AnyElement, window: *Window, cx: *App) !void {
        if (panel.*) |*element| try element.paint(window, cx);
    }

    /// The pointer record is the concrete Window's authoritative hitbox list,
    /// including Div hitboxes which are written directly via WindowPointer.
    pub fn paintInspectorHitbox(self: *const WindowInspector, window: *Window, cx: *App) !void {
        const inspector = try self.read(cx) orelse return;
        var pick = hovered(inspector, window) orelse return;
        defer pick.id.deinit();
        var iter = std.mem.reverseIterator(window.pointer.recordedHitboxes());
        while (iter.next()) |hit| {
            if (hit.id.eql(pick.hitbox))
                return window.paintQuad(Paint.fill(hit.bounds, @import("../color.zig").rgba(0x61afef4d)));
        }
        if (window.rendered_frame.records.findHitbox(pick.hitbox)) |hit|
            try window.paintQuad(Paint.fill(hit.bounds, @import("../color.zig").rgba(0x61afef4d)));
    }

    fn hovered(inspector: *const Inspector, window: *Window) ?FrameInspector.Pick {
        return window.rendered_frame.inspector.hovered(window.pointer.mouse_hit_test.ids, inspector.pick_depth);
    }

    /// Called after pointerHitTest. WindowPointer handles cursor reset and
    /// suppresses *all* ordinary dispatch while picking, even for ignored input.
    pub fn handleInspectorMouseEvent(self: *WindowInspector, window: *Window, event: MouseEvent, cx: *App) !void {
        if (!self.inspectorEnabled() or self.state_lease != null) return;
        switch (event) {
            .mouse_move, .mouse_down, .scroll => {},
            else => return,
        }
        cx.startUpdate();
        defer cx.finishUpdate();
        var lease = try cx.entities.tryLease(&self.view.?);
        defer cx.entities.endLease(&lease);
        const inspector = lease.getMut();
        if (!inspector.isPicking()) return;
        if (event == .scroll) {
            // Three X11 lines or one page equals one layer. Count all hitboxes
            // before skipping unregistered layers, as in hovered_inspector_hitbox.
            const layer = px(36);
            const delta = event.scroll.delta.pixelDelta(px(12), .init(layer, layer));
            const depth = &inspector.pick_depth.?;
            depth.* += delta.y.value / layer.value;
            const max_depth = @as(f32, @floatFromInt(window.pointer.mouse_hit_test.ids.len)) - 0.5;
            if (depth.* < 0) {
                depth.* = 0;
            } else if (depth.* > max_depth) {
                // The original empty hit test can yield -0.5. The subsequent
                // lookup saturates its skip count to zero.
                depth.* = max_depth;
            }
        }
        var pick = hovered(inspector, window) orelse return;
        defer pick.id.deinit();
        switch (event) {
            .mouse_move => inspector.hover(&pick.id, window),
            .mouse_down => inspector.select(&pick.id, window),
            .scroll => _ = inspector.setActiveElementId(&pick.id, window),
            else => unreachable,
        }
    }
};

/// Window exposes these methods directly. Its pointer hooks borrow the
/// pinned Window while the rest of the platform hooks retain their context.
pub fn WindowMethods(comptime W: type) type {
    return struct {
        /// Only the inspector callbacks change context. The window must
        /// remain pinned while these pointer callbacks are installed.
        pub fn connectPointer(w: *W) void {
            w.pointer.hooks.inspector_context = w;
            w.pointer.hooks.inspector_picking = pointerPicking;
            w.pointer.hooks.inspect_mouse = inspectMouse;
        }
        pub fn toggleInspector(w: *W, cx: *App) !void {
            if (!api.enabled) return error.InspectorDisabled;
            try w.inspector.toggleInspector(w, cx);
        }
        pub fn inspectorEnabled(w: *const W) bool {
            return api.enabled and w.inspector.inspectorEnabled();
        }
        pub fn isInspectorPicking(w: *const W, cx: *App) bool {
            return api.enabled and w.app == cx and w.inspector.isInspectorPicking(cx);
        }
        pub fn withInspectorState(w: *W, comptime T: type, id: ?*const Id, cx: *App, callback: anytype) anyerror!?common.Payload(@TypeOf(entity.invoke(callback, .{ @as(*?T, undefined), w }))) {
            return w.inspector.withInspectorState(T, id, w, cx, callback);
        }
        pub fn buildInspectorElementId(w: *W, path: *const Path) !Id {
            return w.inspector.buildInspectorElementId(w, path);
        }
        pub fn divInspectorState(w: *W, id: ?*const Id, patch: ?Patch) !?*api.DivInspectorState {
            return w.inspector.divInspectorState(id, patch, w.app);
        }
        pub fn insertInspectorHitbox(w: *W, hitbox: pointer.HitboxId, id: ?*const Id, cx: *App) !void {
            try w.inspector.insertInspectorHitbox(w, hitbox, id, cx);
        }
        pub fn pointerPicking(ctx: ?*anyopaque) bool {
            const w: *W = @ptrCast(@alignCast(ctx.?));
            return isInspectorPicking(w, w.app);
        }
        pub fn inspectMouse(ctx: ?*anyopaque, event: MouseEvent, _: *pointer.WindowPointer) void {
            const w: *W = @ptrCast(@alignCast(ctx.?));
            w.inspector.handleInspectorMouseEvent(w, event, w.app) catch |err| w.app.recordEffectError(err);
        }
    };
}
