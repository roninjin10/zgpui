//! Platform-owned views in GPUI windows. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/window/native_view.rs and the related
//! parts of window.rs, window/frame_records.rs, scene.rs and util.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//! The press routing and background selection also follow the portable
//! rules in crates/gpui_platform_macos/src/window/native_views.rs.
//!
//! Use one NativeViews per window on the UI thread. Attach with NativeView.init,
//! clone for each additional owner and deinit each owner. Neither the window
//! registry nor a cached frame keeps a view alive. The allocator and the
//! independent platform attachment must outlive the last handle.
//!
//! Build in prepaint order (including ordinary hitboxes), call preparePaint,
//! then paint in actual insertion order and finishFrame. Replay cached records
//! in the same two passes. Only the first surviving paint for a given view
//! opens a hole in the scene. Paints are opaque and ignore element transforms
//! and opacity. A platform shows the ordered openings beneath GPUI content
//! and hides attached views absent from the presented frame.

const std = @import("std");
const action = @import("action.zig");
const color = @import("color.zig");
const focus = @import("focus.zig");
const geo = @import("geometry.zig");
const input = @import("interactive.zig");
const dispatch = @import("key_dispatch.zig");
const Keystroke = @import("keystroke.zig").Keystroke;
const Allocator = std.mem.Allocator;
const FocusId = focus.FocusId;
const FocusHandle = focus.FocusHandle;
const Point = geo.Point(geo.Pixels);
const Bounds = geo.Bounds(geo.Pixels);
const ScaledBounds = geo.Bounds(geo.ScaledPixels);
const Hsla = color.Hsla;

const primitives = @import("scene.zig");
pub const NativeViewId = primitives.NativeViewId;
pub const HitboxId = primitives.HitboxId;
pub const PaintNativeView = primitives.PaintNativeView;
pub const ContentMask = primitives.ContentMask;

/// The platform owns the retained toolkit object and its container. This
/// token must be safe to release even after the window itself has closed.
pub const Attachment = struct {
    context: *anyopaque,
    release: *const fn (*anyopaque) void,

    pub fn deinit(self: *Attachment) void {
        self.release(self.context);
        self.* = undefined;
    }
};

/// Window callbacks are borrowed until set_callbacks(null). The backend must
/// uninstall them synchronously. A key returning false goes to the view and
/// may come back through normal input dispatch if the view leaves it unused.
pub const Callbacks = struct {
    context: *anyopaque,
    hit_test_native_view: *const fn (*anyopaque, Point) ?NativeViewId,
    on_native_view_focused: *const fn (*anyopaque, NativeViewId) void,
    key_down_before_native_view: *const fn (*anyopaque, input.KeyDownEvent) bool,
};

/// A missing attach function represents an unsupported platform. On success
/// the new attachment is hidden until presented. present receives a borrowed
/// back-to-front list, including an empty list to hide every view. An error
/// rejects the frame and leaves the previous frame in use.
pub const Backend = struct {
    context: ?*anyopaque = null,
    attach_native_view: ?*const fn (?*anyopaque, NativeViewId, *anyopaque) anyerror!Attachment = null,
    set_focused_native_view: ?*const fn (?*anyopaque, ?NativeViewId) void = null,
    set_callbacks: ?*const fn (?*anyopaque, ?Callbacks) void = null,
    present: ?*const fn (?*anyopaque, []const PaintNativeView) anyerror!void = null,
};

/// Queue on the owning window, discarding the work if it closes. Resolving
/// the handler at execution time lets the entity finish its current update.
/// The handler is temporarily removed and restored even if unmarking fails.
pub const Deferred = enum {
    refresh,
    end_composition,

    pub fn run(self: Deferred, window: anytype) !void {
        switch (self) {
            .refresh => window.refresh(),
            .end_composition => {
                var handler = window.takeInputHandler() orelse return;
                defer window.setInputHandler(handler);
                try handler.unmarkTextDuringUpdate(window);
            },
        }
    }
};

/// Borrow the rendered dispatch tree and the window's existing pending chord.
/// flush_pending_input performs the window's normal timeout replay and clears
/// that chord. dispatch_event takes the ordinary, complete key-down event.
pub const KeyInput = struct {
    tree: *const dispatch.DispatchTree,
    pending: ?struct { focus: ?FocusId, keystrokes: []const Keystroke } = null,
    context: *anyopaque,
    flush_pending_input: *const fn (*anyopaque) void,
    dispatch_event: *const fn (*anyopaque, input.PlatformInput) void,
};

/// The app may reject a platform callback during another window update.
/// begin_update and end_update bracket successful entries. Hook contexts and
/// the supplied WindowFocus must remain valid through NativeViews.deinit.
pub const WindowHooks = struct {
    context: *anyopaque,
    defer_action: *const fn (*anyopaque, Deferred) void,
    /// A shared renderer can insert each surviving opening among ordinary
    /// primitives here and return its draw order for this frame. This runs
    /// on replay too, since intervening layers may have changed. Without
    /// this hook the caller assigns order directly on every insertion.
    insert_native_view: ?*const fn (*anyopaque, PaintNativeView) anyerror!u32 = null,
    key_input: ?*const fn (*anyopaque) KeyInput = null,
    begin_update: ?*const fn (*anyopaque) anyerror!void = null,
    end_update: ?*const fn (*anyopaque) void = null,
    on_error: ?*const fn (*anyopaque, anyerror) void = null,
};

const NativeViewState = struct {
    allocator: Allocator,
    refs: usize = 1,
    window: ?*NativeViews,
    id: NativeViewId,
    focus_handle: FocusHandle,
    background: Hsla = Hsla.transparentBlack(),
    reserved_actions: std.AutoHashMapUnmanaged(*const action.Definition, void) = .empty,
    attachment: Attachment,
};

/// A strong, UI-thread handle. GPUI controls the platform view's parent,
/// visibility, frame and stacking until the last handle is released.
pub const NativeView = struct {
    state: *NativeViewState,

    /// view must be a live, unparented object accepted by the platform
    /// (an NSView on macOS). A failed attach consumes neither view nor ID.
    pub fn init(window: *NativeViews, view: *anyopaque) !NativeView {
        const attach = window.backend.attach_native_view orelse return error.UnsupportedPlatform;
        const view_id = window.next_native_view_id;
        const next = try view_id.nextChecked();
        const a = window.allocator;
        try window.views.ensureUnusedCapacity(a, 1);
        const state = try a.create(NativeViewState);
        errdefer a.destroy(state);
        var handle = try window.window_focus.registry.allocate();
        errdefer handle.deinit();
        const attachment = try attach(window.backend.context, view_id, view);
        state.* = .{
            .allocator = a,
            .window = window,
            .id = view_id,
            .focus_handle = handle,
            .attachment = attachment,
        };
        window.views.appendAssumeCapacity(state);
        window.next_native_view_id = next;
        return .{ .state = state };
    }

    pub fn clone(self: NativeView) NativeView {
        self.state.refs += 1;
        return self;
    }

    pub fn deinit(self: *NativeView) void {
        const state = self.state;
        self.* = undefined;
        state.refs -= 1;
        if (state.refs != 0) return;
        // Unlink before calling the platform. Reentrant focus notifications
        // during teardown must no longer be able to acquire this view.
        if (state.window) |window| {
            const i = std.mem.findScalar(*NativeViewState, window.views.items, state).?;
            _ = window.views.swapRemove(i);
        }
        state.focus_handle.deinit();
        state.reserved_actions.deinit(state.allocator);
        state.attachment.deinit();
        state.allocator.destroy(state);
    }

    pub fn id(self: NativeView) NativeViewId {
        return self.state.id;
    }

    /// The caller owns the returned focus handle (also usable via focus.focusHandle).
    pub fn focusHandle(self: NativeView, _: anytype) FocusHandle {
        return self.state.focus_handle.clone();
    }

    /// Fill any gap while the toolkit compositor catches up with a move.
    pub fn setBackground(self: NativeView, value: anytype) void {
        const background = Hsla.from(value);
        if (self.state.background.eql(background)) return;
        self.state.background = background;
        const window = self.state.window orelse return;
        window.hooks.defer_action(window.hooks.context, .refresh);
    }

    /// Reserve by action type, including every prefix of a longer binding.
    pub fn reserveAction(self: NativeView, comptime A: type) !void {
        try self.state.reserved_actions.put(self.state.allocator, action.definitionFor(A), {});
    }

    /// Retains an independent reference for the element's lifetime.
    pub fn intoElement(self: NativeView) NativeViewElement {
        return .{ .view = self.clone() };
    }

    /// Use the host's real interactive div when available. trackFocus
    /// borrows the handle and child takes ownership on success. The div
    /// supplies the outer layout node, focus listeners and tab traversal.
    pub fn mount(self: NativeView, div: anytype) !void {
        var handle = self.focusHandle({});
        defer handle.deinit();
        try div.trackFocus(handle);
        div.sizeFull();
        var leaf = NativeViewElement{ .view = self.clone(), .in_div = true };
        errdefer leaf.deinit();
        try div.child(leaf);
    }
};

/// A full-size focus-tracking container with a full-size anonymous leaf.
/// The leaf has no element identity or inspector source location.
pub const NativeViewElement = struct {
    view: NativeView,
    in_div: bool = false,
    pub const size = geo.Size(geo.Length).full();
    pub const id = null;
    pub const source_location = null;

    pub fn deinit(self: *NativeViewElement) void {
        self.view.deinit();
    }

    /// requestLayout takes a size and a slice of child layout IDs.
    pub fn requestLayout(self: NativeViewElement, layout: anytype) @TypeOf(layout.requestLayout(size, &.{})) {
        const leaf = try layout.requestLayout(size, &.{});
        if (self.in_div) return leaf;
        return layout.requestLayout(size, &.{leaf});
    }

    /// Call on the container's active dispatch node, as for div().track_focus().
    pub fn trackFocus(self: NativeViewElement, tree: anytype) !void {
        try tree.setFocusId(self.view.state.focus_handle.id);
    }

    /// A clipped occurrence still has a normal hitbox. Only a visible one
    /// participates in predicting which copy will block the mouse.
    pub fn prepaint(self: NativeViewElement, frame: *Frame, bounds: Bounds, mask: Bounds) !?Hitbox {
        if (self.view.state.window != frame.window) return null;
        const visible = !bounds.intersect(mask).isEmpty();
        return try frame.insert(bounds, mask, .normal, if (visible) self.view.id() else null);
    }

    /// Supply the current paint mask and the scene's draw order. The return
    /// value can be cached even when an earlier duplicate wins this frame.
    pub fn paint(self: NativeViewElement, frame: *Frame, prepainted: ?Hitbox, mask: Bounds, order: u32) !?PaintNativeView {
        const hitbox = prepainted orelse return null;
        if (self.view.state.window != frame.window) return null;
        const primitive: PaintNativeView = .{
            .order = order,
            .id = self.view.id(),
            .hitbox_id = hitbox.id,
            .bounds = snapBounds(hitbox.bounds, frame.scale_factor),
            .content_mask = .{ .bounds = coverBounds(mask, frame.scale_factor) },
            .background = self.view.state.background,
        };
        try frame.insertPrimitive(primitive);
        return primitive;
    }
};

/// Per-window registry, frame state and platform callback bridge. The weak
/// registry unlinks a state immediately on its last release, so focus lookup
/// never observes an expired entry.
pub const NativeViews = struct {
    allocator: Allocator,
    window_focus: *focus.WindowFocus,
    previous_hooks: focus.WindowFocus.Hooks,
    backend: Backend,
    hooks: WindowHooks,
    views: std.ArrayList(*NativeViewState) = .empty,
    next_native_view_id: NativeViewId = .FIRST,
    next_hitbox_id: HitboxId = .FIRST,
    rendered: Frame,
    building: Frame,
    in_callback: bool = false,

    /// Stable address for the borrowed callbacks. Existing focus hooks keep
    /// their original context and are restored when the bridge is removed.
    pub fn init(a: Allocator, window_focus: *focus.WindowFocus, backend: Backend, hooks: WindowHooks) !*NativeViews {
        const self = try a.create(NativeViews);
        self.* = .{
            .allocator = a,
            .window_focus = window_focus,
            .previous_hooks = window_focus.hooks,
            .backend = backend,
            .hooks = hooks,
            .rendered = .{ .window = self },
            .building = .{ .window = self },
        };
        window_focus.hooks = .{
            .context = self,
            .end_composition_before_focus = beforeFocus,
            .sync_native_view_focus = syncFocus,
            .clear_pending_keystrokes = clearPending,
            .refresh = refresh,
        };
        if (backend.set_callbacks) |install| install(backend.context, .{
            .context = self,
            .hit_test_native_view = onHitTest,
            .on_native_view_focused = onFocused,
            .key_down_before_native_view = onKeyDown,
        });
        return self;
    }

    pub fn deinit(self: *NativeViews) void {
        if (self.backend.set_callbacks) |install| install(self.backend.context, null);
        self.window_focus.hooks = self.previous_hooks;
        for (self.views.items) |state| state.window = null;
        self.views.deinit(self.allocator);
        self.rendered.deinit();
        self.building.deinit();
        self.allocator.destroy(self);
    }

    fn fromContext(ctx: ?*anyopaque) *NativeViews {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn beforeFocus(ctx: ?*anyopaque, target: FocusId) void {
        const self = fromContext(ctx);
        const old = self.previous_hooks;
        if (old.end_composition_before_focus) |call| call(old.context, target);
        self.endCompositionBeforeFocusingNativeView(target);
    }

    fn syncFocus(ctx: ?*anyopaque, target: ?FocusId) void {
        const self = fromContext(ctx);
        const old = self.previous_hooks;
        if (old.sync_native_view_focus) |call| call(old.context, target);
        self.syncNativeViewFocus(target);
    }

    fn clearPending(ctx: ?*anyopaque) void {
        const old = fromContext(ctx).previous_hooks;
        if (old.clear_pending_keystrokes) |call| call(old.context);
    }

    fn refresh(ctx: ?*anyopaque) void {
        const old = fromContext(ctx).previous_hooks;
        if (old.refresh) |call| call(old.context);
    }

    fn viewForFocus(self: *const NativeViews, target: FocusId) ?*NativeViewState {
        for (self.views.items) |state| if (state.focus_handle.id == target) return state;
        return null;
    }

    fn viewForId(self: *const NativeViews, id: NativeViewId) ?*NativeViewState {
        for (self.views.items) |state| if (state.id.eql(id)) return state;
        return null;
    }

    pub fn syncNativeViewFocus(self: *NativeViews, target: ?FocusId) void {
        if (self.views.items.len == 0) return;
        const set = self.backend.set_focused_native_view orelse return;
        const state = if (target) |current| self.viewForFocus(current) else null;
        set(self.backend.context, if (state) |view| view.id else null);
    }

    pub fn endCompositionBeforeFocusingNativeView(self: *NativeViews, target: FocusId) void {
        if (self.viewForFocus(target) != null) self.hooks.defer_action(self.hooks.context, .end_composition);
    }

    /// A click or assistive technology moved platform input into a view.
    pub fn focusNativeView(self: *NativeViews, id: NativeViewId) void {
        const state = self.viewForId(id) orelse return;
        var view = (NativeView{ .state = state }).clone();
        defer view.deinit();
        self.window_focus.focus(state.focus_handle);
    }

    /// Returns true once GPUI owns the key, even when no listener acts on it.
    /// Only a continuation, the winning complete binding, or a possible longer
    /// reserved binding preempts the focused view.
    pub fn dispatchKeyDownBeforeNativeView(self: *NativeViews, event: input.KeyDownEvent) !bool {
        const target = self.window_focus.current orelse return false;
        const state = self.viewForFocus(target) orelse return false;
        const get_input = self.hooks.key_input orelse return false;
        var view = (NativeView{ .state = state }).clone();
        defer view.deinit();
        const keys = get_input(self.hooks.context);
        const pending = if (keys.pending) |p| if (p.focus == target) p.keystrokes else null else null;
        if (pending == null and state.reserved_actions.count() == 0) return false;
        const tree = keys.tree;
        const node = tree.focusableNodeId(target) orelse tree.rootNodeId();
        const a = self.allocator;
        const path = try tree.dispatchPath(a, node);
        defer a.free(path);
        const continues = if (pending) |prefix| blk: {
            const strokes = try a.alloc(Keystroke, prefix.len + 1);
            defer a.free(strokes);
            @memcpy(strokes[0..prefix.len], prefix);
            strokes[prefix.len] = event.keystroke;
            var matches = try tree.bindingsForInput(strokes, path);
            defer matches.deinit();
            break :blk matches.pending or matches.bindings.len != 0;
        } else false;
        const reserved = !continues and try isReserved(a, state, tree, path, event.keystroke);
        if (pending != null and !continues) keys.flush_pending_input(keys.context);
        if (!continues and !reserved) return false;
        keys.dispatch_event(keys.context, .{ .key_down = event });
        return true;
    }

    fn isReserved(a: Allocator, state: *const NativeViewState, tree: *const dispatch.DispatchTree, path: []const dispatch.DispatchNodeId, stroke: Keystroke) !bool {
        if (state.reserved_actions.count() == 0) return false;
        const strokes = &[_]Keystroke{stroke};
        var matches = try tree.bindingsForInput(strokes, path);
        defer matches.deinit();
        if (matches.bindings.len != 0 and state.reserved_actions.contains(matches.bindings[0].action.definition)) return true;
        const next = try tree.possibleNextBindingsForInput(a, strokes, matches.context_stack);
        defer a.free(next);
        for (next) |binding| if (state.reserved_actions.contains(binding.action.definition)) return true;
        return false;
    }

    fn enter(self: *NativeViews) !void {
        if (self.in_callback) return error.WindowBusy;
        self.in_callback = true;
        errdefer self.in_callback = false;
        if (self.hooks.begin_update) |begin| try begin(self.hooks.context);
    }

    fn leave(self: *NativeViews) void {
        self.in_callback = false;
        if (self.hooks.end_update) |end| end(self.hooks.context);
    }

    fn report(self: *NativeViews, err: anyerror) void {
        if (self.hooks.on_error) |call| call(self.hooks.context, err);
    }

    fn onHitTest(ctx: *anyopaque, position: Point) ?NativeViewId {
        const self = fromContext(ctx);
        self.enter() catch return null;
        defer self.leave();
        return self.hitTestNativeView(position);
    }

    fn onFocused(ctx: *anyopaque, id: NativeViewId) void {
        const self = fromContext(ctx);
        self.enter() catch |err| return self.report(err);
        defer self.leave();
        self.focusNativeView(id);
    }

    fn onKeyDown(ctx: *anyopaque, event: input.KeyDownEvent) bool {
        const self = fromContext(ctx);
        self.enter() catch return false;
        defer self.leave();
        return self.dispatchKeyDownBeforeNativeView(event) catch |err| {
            self.report(err);
            return false;
        };
    }

    /// Discards any unfinished attempt. The last completed frame remains
    /// queryable throughout preparation, including on allocation failure.
    pub fn beginFrame(self: *NativeViews, scale_factor: f32) !*Frame {
        if (!std.math.isFinite(scale_factor) or scale_factor <= 0) return error.InvalidScaleFactor;
        self.building.reset(scale_factor);
        return &self.building;
    }

    /// Finalize once. On presentation failure this can be retried, or the
    /// unfinished frame can be discarded by calling beginFrame again.
    pub fn finishFrame(self: *NativeViews) !void {
        const frame = &self.building;
        if (frame.phase == .paint) frame.finish();
        if (frame.phase != .ready) return error.InvalidFramePhase;
        if (self.backend.present) |present| try present(self.backend.context, frame.native_views.items);
        std.mem.swap(Frame, &self.rendered, &self.building);
        self.building.phase = .idle;
    }

    /// Explicit position tests ignore modality and pointer capture.
    pub fn hitTestNativeView(self: *const NativeViews, position: Point) ?NativeViewId {
        const id = self.rendered.hitTestNativeView(position) orelse return null;
        return if (self.viewForId(id) != null) id else null;
    }
};

pub const HitboxBehavior = enum {
    normal,
    block_mouse,
    block_mouse_except_scroll,
};

pub const Hitbox = struct {
    id: HitboxId,
    bounds: Bounds,
    content_mask: ContentMask(geo.Pixels),
    behavior: HitboxBehavior = .normal,
    /// Present only for logically visible native occurrences. Keeping the
    /// association on the record makes replay independent of its new index.
    native_id: ?NativeViewId = null,

    pub fn contains(self: Hitbox, position: Point) bool {
        return self.bounds.intersect(self.content_mask.bounds).contains(position);
    }

    pub fn isHoveredAt(self: Hitbox, frame: *const Frame, position: Point) bool {
        var hits = frame.hits(position);
        while (hits.next()) |box| {
            if (box.id.eql(self.id)) return true;
            if (box.behavior == .block_mouse_except_scroll) break;
        }
        return false;
    }
};

/// Front-to-back IDs. Hover stops at the first scroll-through blocker, while
/// scrolling continues as far as the first fully blocking hitbox, inclusive.
pub const HitTest = struct {
    ids: []const HitboxId = &.{},
    hover_hitbox_count: usize = 0,

    pub fn isHoveredIgnoringLastInput(self: HitTest, id: HitboxId, captured: ?HitboxId) bool {
        if (captured) |hit| if (hit.eql(id)) return true;
        for (self.ids[0..self.hover_hitbox_count]) |hit| if (hit.eql(id)) return true;
        return false;
    }

    pub fn isHovered(self: HitTest, id: HitboxId, captured: ?HitboxId, last_input_was_keyboard: bool) bool {
        if (captured) |hit| if (hit.eql(id)) return true;
        return !last_input_was_keyboard and self.isHoveredIgnoringLastInput(id, null);
    }

    pub fn shouldHandleScroll(self: HitTest, id: HitboxId) bool {
        for (self.ids) |hit| if (hit.eql(id)) return true;
        return false;
    }

    /// For integration with a scene owned by the window renderer.
    pub fn nativeView(self: HitTest, scene: []const PaintNativeView) ?NativeViewId {
        if (self.hover_hitbox_count > self.ids.len) return null;
        for (scene) |primitive| {
            if (self.isHoveredIgnoringLastInput(primitive.hitbox_id, null)) return primitive.id;
        }
        return null;
    }
};

const HitIterator = struct {
    remaining: []const Hitbox,
    position: Point,

    fn next(self: *HitIterator) ?*const Hitbox {
        while (self.remaining.len != 0) {
            const last = self.remaining.len - 1;
            const box = &self.remaining[last];
            self.remaining.len = last;
            if (!box.contains(self.position)) continue;
            if (box.behavior == .block_mouse) self.remaining.len = 0;
            return box;
        }
        return null;
    }
};

fn roundToDevicePixel(logical: geo.Pixels, scale: f32) f32 {
    const value = logical.value * scale;
    return std.math.copysign(@ceil(@abs(value) - 0.5), value);
}

/// Round each edge independently, breaking half-pixel ties toward zero.
pub fn snapBounds(bounds: Bounds, scale: f32) ScaledBounds {
    const left = roundToDevicePixel(bounds.left(), scale);
    const top = roundToDevicePixel(bounds.top(), scale);
    const right = @max(left, roundToDevicePixel(bounds.right(), scale));
    const bottom = @max(top, roundToDevicePixel(bounds.bottom(), scale));
    return .fromCorners(.init(.init(left), .init(top)), .init(.init(right), .init(bottom)));
}

/// Masks round outward, unless empty, in which case they stay empty.
pub fn coverBounds(bounds: Bounds, scale: f32) ScaledBounds {
    const left = @floor(bounds.left().value * scale);
    const top = @floor(bounds.top().value * scale);
    const origin: geo.Point(geo.ScaledPixels) = .init(.init(left), .init(top));
    if (bounds.isEmpty()) return .init(origin, .{});
    const right = @max(left, @ceil(bounds.right().value * scale));
    const bottom = @max(top, @ceil(bounds.bottom().value * scale));
    return .fromCorners(origin, .init(.init(right), .init(bottom)));
}

/// A flat traversal of the window's prepaint records plus the native portion
/// of its scene. Cache Hitbox and PaintNativeView by value, never a pointer
/// into this frame. Each cached record belongs to one window and scale.
pub const Frame = struct {
    window: *NativeViews,
    phase: enum { idle, prepaint, paint, ready } = .idle,
    scale_factor: f32 = 1,
    hitboxes: std.ArrayList(Hitbox) = .empty,
    native_indices: std.ArrayList(usize) = .empty,
    native_views: std.ArrayList(PaintNativeView) = .empty,
    chosen: std.AutoHashMapUnmanaged(NativeViewId, HitboxId) = .empty,
    pointer_position: ?Point = null,
    pointer_ids: std.ArrayList(HitboxId) = .empty,
    mouse_hit_test: HitTest = .{},

    fn deinit(self: *Frame) void {
        const a = self.window.allocator;
        self.hitboxes.deinit(a);
        self.native_indices.deinit(a);
        self.native_views.deinit(a);
        self.chosen.deinit(a);
        self.pointer_ids.deinit(a);
        self.* = undefined;
    }

    fn reset(self: *Frame, scale_factor: f32) void {
        self.hitboxes.clearRetainingCapacity();
        self.native_indices.clearRetainingCapacity();
        self.native_views.clearRetainingCapacity();
        self.chosen.clearRetainingCapacity();
        self.pointer_position = null;
        self.mouse_hit_test = .{};
        self.scale_factor = scale_factor;
        self.phase = .prepaint;
    }

    /// Insert ordinary GPUI content in the same stream as native views.
    pub fn insertHitbox(self: *Frame, bounds: Bounds, mask: Bounds, behavior: HitboxBehavior) !Hitbox {
        return self.insert(bounds, mask, behavior, null);
    }

    fn insert(self: *Frame, bounds: Bounds, mask: Bounds, behavior: HitboxBehavior, native_id: ?NativeViewId) !Hitbox {
        const box: Hitbox = .{
            .id = self.window.next_hitbox_id,
            .bounds = bounds,
            .content_mask = .{ .bounds = mask },
            .behavior = behavior,
            .native_id = native_id,
        };
        try self.replayHitbox(box);
        self.window.next_hitbox_id = box.id.next();
        return box;
    }

    /// Reinsert a cached record at its new position. Its prior prediction
    /// is discarded before the merged traversal is evaluated.
    pub fn replayHitbox(self: *Frame, box: Hitbox) !void {
        if (self.phase != .prepaint) return error.InvalidFramePhase;
        const a = self.window.allocator;
        try self.hitboxes.ensureUnusedCapacity(a, 1);
        var copy = box;
        if (box.native_id != null) {
            try self.native_indices.append(a, self.hitboxes.items.len);
            copy.behavior = .normal;
        }
        self.hitboxes.appendAssumeCapacity(copy);
    }

    pub const Checkpoint = struct { hitboxes: usize, native_indices: usize };

    pub fn checkpoint(self: *const Frame) Checkpoint {
        std.debug.assert(self.phase == .prepaint);
        return .{ .hitboxes = self.hitboxes.items.len, .native_indices = self.native_indices.items.len };
    }

    /// Roll back a speculative prepaint, without recycling hitbox IDs.
    pub fn rollback(self: *Frame, mark: Checkpoint) void {
        std.debug.assert(self.phase == .prepaint);
        self.hitboxes.shrinkRetainingCapacity(mark.hitboxes);
        self.native_indices.shrinkRetainingCapacity(mark.native_indices);
    }

    /// Predict blocking after all prepaint rounds, before hover-dependent
    /// painting. A null pointer position means the pointer is outside.
    pub fn preparePaint(self: *Frame, position: ?Point) !void {
        if (self.phase != .prepaint) return error.InvalidFramePhase;
        const a = self.window.allocator;
        try self.pointer_ids.resize(a, self.hitboxes.items.len);
        self.chosen.clearRetainingCapacity();
        for (self.native_indices.items) |index| {
            const box = &self.hitboxes.items[index];
            const entry = try self.chosen.getOrPut(a, box.native_id.?);
            box.behavior = if (entry.found_existing) .normal else .block_mouse;
            if (!entry.found_existing) entry.value_ptr.* = box.id;
        }
        self.chosen.clearRetainingCapacity();
        self.phase = .paint;
        self.updatePointer(position);
    }

    /// Replay a cached primitive, or insert a freshly painted one. Choose
    /// before sorting because disjoint primitives can reorder during batching.
    pub fn insertPrimitive(self: *Frame, primitive: PaintNativeView) !void {
        if (self.phase != .paint) return error.InvalidFramePhase;
        if (primitive.clippedBounds().isEmpty() or self.chosen.contains(primitive.id)) return;
        const a = self.window.allocator;
        // Reserve local storage first. Once the renderer accepts an opening
        // we must be able to commit its matching hitbox without failing.
        try self.native_views.ensureUnusedCapacity(a, 1);
        try self.chosen.ensureUnusedCapacity(a, 1);
        var recorded = primitive;
        const hooks = self.window.hooks;
        if (hooks.insert_native_view) |insert_native_view| {
            recorded.order = try insert_native_view(hooks.context, primitive);
        }
        self.chosen.putAssumeCapacity(primitive.id, primitive.hitbox_id);
        self.native_views.appendAssumeCapacity(recorded);
    }

    fn finish(self: *Frame) void {
        std.mem.sort(PaintNativeView, self.native_views.items, {}, PaintNativeView.before);
        var changed = false;
        for (self.native_indices.items) |index| {
            const box = &self.hitboxes.items[index];
            const kept = std.meta.eql(self.chosen.get(box.native_id.?), @as(?HitboxId, box.id));
            const behavior: HitboxBehavior = if (kept) .block_mouse else .normal;
            changed = changed or behavior != box.behavior;
            box.behavior = behavior;
        }
        if (changed) self.updatePointer(self.pointer_position);
        self.phase = .ready;
    }

    /// Last nontransparent backing color for opaque window compositors.
    pub fn background(self: *const Frame) ?Hsla {
        var i = self.native_views.items.len;
        while (i > 0) {
            i -= 1;
            const value = self.native_views.items[i].background;
            if (value.a > 0) return value;
        }
        return null;
    }

    fn hits(self: *const Frame, position: Point) HitIterator {
        return .{ .remaining = self.hitboxes.items, .position = position };
    }

    /// The returned IDs borrow scratch, which must fit all frame hitboxes.
    pub fn hitTest(self: *const Frame, position: Point, scratch: []HitboxId) HitTest {
        std.debug.assert(scratch.len >= self.hitboxes.items.len);
        var iter = self.hits(position);
        var count: usize = 0;
        var hover_count: ?usize = null;
        while (iter.next()) |box| {
            scratch[count] = box.id;
            count += 1;
            if (hover_count == null and box.behavior == .block_mouse_except_scroll) hover_count = count;
        }
        return .{ .ids = scratch[0..count], .hover_hitbox_count = hover_count orelse count };
    }

    pub fn updatePointer(self: *Frame, position: ?Point) void {
        std.debug.assert(self.phase != .prepaint);
        self.pointer_position = position;
        self.mouse_hit_test = if (position) |p| self.hitTest(p, self.pointer_ids.items) else .{};
    }

    /// Allocation-free equivalent of hitTest(...).nativeView(...) after
    /// reconciliation. A surviving native hitbox is always a full blocker.
    pub fn hitTestNativeView(self: *const Frame, position: Point) ?NativeViewId {
        if (self.native_views.items.len == 0) return null;
        var iter = self.hits(position);
        while (iter.next()) |box| {
            if (box.behavior != .normal) return box.native_id;
        }
        return null;
    }
};

/// Optional routing helper for backends without platform mouse capture.
/// A press goes through ordinary window dispatch first. Its return value
/// determines the recipient of the native press and its entire drag. The
/// window is owed a release even when the platform took the press.
pub const MouseRouter = struct {
    targets: [input.MouseButton.all().len]?NativeViewId = @splat(null),

    fn index(button: input.MouseButton) usize {
        for (input.MouseButton.all(), 0..) |candidate, i| if (candidate.eql(button)) return i;
        unreachable;
    }

    /// dispatchEvent receives PlatformInput and returns a result with
    /// propagate and default_prevented. Forward to the returned ID, if any.
    pub fn press(self: *MouseRouter, views: *const NativeViews, event: input.MouseDownEvent, window: anytype) ?NativeViewId {
        const candidate = views.hitTestNativeView(event.position);
        const result = window.dispatchEvent(input.PlatformInput{ .mouse_down = event });
        const target = if (result.propagate and !result.default_prevented) candidate else null;
        self.targets[index(event.button)] = target;
        return live(views, target);
    }

    /// Null means the window receives the move. Scroll and plain pointer
    /// movement use the hovered prefix, independently of any held button.
    pub fn move(self: *const MouseRouter, views: *const NativeViews, event: input.MouseMoveEvent) ?NativeViewId {
        if (event.pressed_button) |button| return live(views, self.targets[index(button)]);
        return views.hitTestNativeView(event.position);
    }

    pub fn release(self: *MouseRouter, views: *const NativeViews, event: input.MouseUpEvent, window: anytype) ?NativeViewId {
        const button = index(event.button);
        const target = self.targets[button];
        self.targets[button] = null;
        _ = window.dispatchEvent(input.PlatformInput{ .mouse_up = event });
        return live(views, target);
    }

    fn live(views: *const NativeViews, target: ?NativeViewId) ?NativeViewId {
        const id = target orelse return null;
        return if (views.viewForId(id) != null) id else null;
    }
};

const testing = std.testing;
const alloc = testing.allocator;
const keymap = @import("keymap.zig");
const Reserved = action.UnitAction("native::Reserved");
const Ordinary = action.UnitAction("native::Ordinary");

fn at(x: f32, y: f32) Point {
    return .init(geo.px(x), geo.px(y));
}

fn rect(x: f32, y: f32, width: f32, height: f32) Bounds {
    return .init(at(x, y), .init(geo.px(width), geo.px(height)));
}

const tile = rect(0, 0, 100, 100);
const other_tile = rect(200, 0, 100, 100);
const viewport = rect(0, 0, 400, 400);

/// A window that holds deferred work until explicitly drained. Its platform
/// counts retained objects separately from the window's weak registry.
const TestHost = struct {
    registry: focus.FocusRegistry = undefined,
    window_focus: focus.WindowFocus = undefined,
    views: *NativeViews = undefined,
    callbacks: ?Callbacks = null,
    attach_error: bool = false,
    present_error: bool = false,
    attached: usize = 0,
    releases: usize = 0,
    last_attached_id: ?NativeViewId = null,
    shown: usize = 0,
    presentations: usize = 0,
    scene: [8]enum { quad, native_view } = undefined,
    draw_count: u32 = 0,
    reject_opening: bool = false,
    focused: ?NativeViewId = null,
    focus_calls: usize = 0,
    refreshes: usize = 0,
    clears: usize = 0,
    unmarks: usize = 0,
    unmark_error: bool = false,
    handler: ?Handler = .{},
    tasks: [32]Deferred = undefined,
    task_count: usize = 0,
    busy: bool = false,
    updates: usize = 0,
    last_error: ?anyerror = null,
    keys: ?*TestKeys = null,

    const Handler = struct {
        fn unmarkTextDuringUpdate(_: *Handler, window: *TestHost) !void {
            try testing.expect(window.handler == null);
            window.unmarks += 1;
            if (window.unmark_error) return error.UnmarkFailed;
        }
    };

    fn takeInputHandler(self: *TestHost) ?Handler {
        const handler = self.handler;
        self.handler = null;
        return handler;
    }

    fn setInputHandler(self: *TestHost, handler: Handler) void {
        self.handler = handler;
    }

    fn init(self: *TestHost, a: Allocator) !void {
        self.* = .{};
        self.registry = try .init(a, testing.io);
        errdefer self.registry.deinit();
        self.window_focus = try .init(a, &self.registry, .{
            .context = self,
            .refresh = onRefresh,
            .clear_pending_keystrokes = clear,
        });
        errdefer self.window_focus.deinit();
        self.views = try NativeViews.init(a, &self.window_focus, .{
            .context = self,
            .attach_native_view = attach,
            .set_callbacks = callbacksChanged,
            .set_focused_native_view = setFocused,
            .present = present,
        }, .{
            .context = self,
            .defer_action = enqueue,
            .key_input = keyInput,
            .begin_update = enter,
            .end_update = leave,
            .on_error = report,
        });
    }

    fn deinit(self: *TestHost) void {
        self.views.deinit();
        self.window_focus.deinit();
        self.registry.deinit();
    }

    fn from(ctx: ?*anyopaque) *TestHost {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn attach(ctx: ?*anyopaque, id: NativeViewId, object: *anyopaque) !Attachment {
        const self = from(ctx);
        if (self.attach_error) return error.AttachFailed;
        try testing.expect(object == ctx.?);
        self.attached += 1;
        self.last_attached_id = id;
        return .{ .context = object, .release = release };
    }

    fn release(ctx: *anyopaque) void {
        const self = from(ctx);
        self.attached -= 1;
        self.releases += 1;
    }

    fn callbacksChanged(ctx: ?*anyopaque, callbacks: ?Callbacks) void {
        from(ctx).callbacks = callbacks;
    }

    fn setFocused(ctx: ?*anyopaque, id: ?NativeViewId) void {
        const self = from(ctx);
        self.focus_calls += 1;
        self.focused = id;
    }

    fn present(ctx: ?*anyopaque, scene: []const PaintNativeView) !void {
        const self = from(ctx);
        if (self.present_error) return error.PresentFailed;
        self.shown = scene.len;
        self.presentations += 1;
    }

    fn paintQuad(self: *TestHost) void {
        self.scene[self.draw_count] = .quad;
        self.draw_count += 1;
    }

    fn insertOpening(ctx: *anyopaque, primitive: PaintNativeView) !u32 {
        const self = from(ctx);
        if (self.reject_opening) return error.RendererBusy;
        try testing.expect(!primitive.clippedBounds().isEmpty());
        const order = self.draw_count;
        self.scene[order] = .native_view;
        self.draw_count += 1;
        return order;
    }

    fn onRefresh(ctx: ?*anyopaque) void {
        from(ctx).refresh();
    }

    fn refresh(self: *TestHost) void {
        self.refreshes += 1;
    }

    fn clear(ctx: ?*anyopaque) void {
        from(ctx).clears += 1;
    }

    fn enqueue(ctx: *anyopaque, task: Deferred) void {
        const self = from(ctx);
        self.tasks[self.task_count] = task;
        self.task_count += 1;
    }

    fn drain(self: *TestHost) !void {
        while (self.task_count != 0) {
            const task = self.tasks[0];
            self.task_count -= 1;
            std.mem.copyForwards(Deferred, self.tasks[0..self.task_count], self.tasks[1..][0..self.task_count]);
            try task.run(self);
        }
    }

    fn keyInput(ctx: *anyopaque) KeyInput {
        return from(ctx).keys.?.snapshot();
    }

    fn enter(ctx: *anyopaque) !void {
        const self = from(ctx);
        if (self.busy) return error.BorrowedWindow;
        self.busy = true;
    }

    fn leave(ctx: *anyopaque) void {
        const self = from(ctx);
        self.updates += 1;
        self.busy = false;
    }

    fn report(ctx: *anyopaque, err: anyerror) void {
        from(ctx).last_error = err;
    }

    fn newView(self: *TestHost) !NativeView {
        return NativeView.init(self.views, self);
    }

    fn hit(self: *TestHost, position: Point) ?NativeViewId {
        const cb = self.callbacks.?;
        return cb.hit_test_native_view(cb.context, position);
    }

    fn platformFocus(self: *TestHost, id: NativeViewId) void {
        const cb = self.callbacks.?;
        cb.on_native_view_focused(cb.context, id);
    }

    fn keyDown(self: *TestHost, event: input.KeyDownEvent) bool {
        const cb = self.callbacks.?;
        return cb.key_down_before_native_view(cb.context, event);
    }
};

test "native view attachment is fallible, window local and released only by the last owner" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    const backend = host.views.backend;
    host.views.backend.attach_native_view = null;
    try testing.expectError(error.UnsupportedPlatform, host.newView());
    host.views.backend = backend;
    host.attach_error = true;
    try testing.expectError(error.AttachFailed, host.newView());
    host.attach_error = false;
    try testing.expectEqual(0, host.views.views.items.len);
    try testing.expectEqual(0, host.attached);
    var first = try host.newView();
    const first_id = first.id();
    try testing.expectEqual(NativeViewId.FIRST, first_id);
    try testing.expectEqual(first_id, host.last_attached_id);
    var clone = first.clone();
    var element = first.intoElement();
    var handle = focus.focusHandle(first, {});
    defer handle.deinit();
    first.deinit();
    var second = try host.newView();
    defer second.deinit();
    try testing.expectEqual(try first_id.nextChecked(), second.id());
    try testing.expectEqual(2, host.attached);
    clone.deinit();
    try testing.expectEqual(2, host.attached);
    element.deinit();
    try testing.expectEqual(1, host.attached);
    try testing.expectEqual(1, host.releases);
    host.platformFocus(first_id);
    try testing.expectEqual(null, host.window_focus.current);
    handle.focus(&host.window_focus);
    try testing.expectEqual(null, host.focused);
    host.views.next_native_view_id = .{ .value = std.math.maxInt(u64) };
    try testing.expectError(error.NativeViewIdExhausted, host.newView());
    try testing.expectEqual(1, host.attached);
}

test "native view outlives its window, severs deferred work and cannot migrate" {
    var host: TestHost = undefined;
    try host.init(alloc);
    var native = try host.newView();
    defer native.deinit();
    var element = native.intoElement();
    defer element.deinit();
    host.views.deinit();
    try testing.expectEqual(null, host.callbacks);
    try testing.expect(host.window_focus.hooks.context == @as(*anyopaque, &host));
    host.window_focus.blur();
    try testing.expectEqual(1, host.refreshes);
    host.window_focus.deinit();
    host.registry.deinit();
    native.setBackground(color.green());
    try testing.expectEqual(0, host.task_count);
    try testing.expectEqual(1, host.attached);
    var other: TestHost = undefined;
    try other.init(alloc);
    defer other.deinit();
    const frame = try other.views.beginFrame(1);
    const box = try element.prepaint(frame, tile, viewport);
    try testing.expectEqual(null, box);
    try frame.preparePaint(null);
    try testing.expectEqual(null, try element.paint(frame, box, viewport, 0));
    try other.views.finishFrame();
    try testing.expectEqual(0, other.shown);
    try testing.expectEqual(0, other.views.rendered.hitboxes.items.len);
}

test "native view focus, blur, platform entry, disabled focus and deferred composition" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var other = try host.registry.allocate();
    defer other.deinit();
    other.focus(&host.window_focus);
    try testing.expectEqual(0, host.focus_calls);
    var native = try host.newView();
    defer native.deinit();
    var handle = native.focusHandle({});
    defer handle.deinit();
    handle.focus(&host.window_focus);
    handle.focus(&host.window_focus);
    try testing.expectEqual(native.id(), host.focused);
    try testing.expectEqual(1, host.focus_calls);
    try testing.expectEqual(0, host.unmarks);
    try testing.expectEqual(1, host.task_count);
    try host.drain();
    try testing.expectEqual(1, host.unmarks);
    try testing.expect(host.handler != null);
    other.focus(&host.window_focus);
    try testing.expectEqual(null, host.focused);
    try testing.expectEqual(0, host.task_count);
    host.platformFocus(native.id());
    try testing.expect(handle.isFocused(&host.window_focus));
    try testing.expectEqual(native.id(), host.focused);
    host.unmark_error = true;
    try testing.expectError(error.UnmarkFailed, host.drain());
    try testing.expect(host.handler != null);
    host.window_focus.blur();
    try testing.expectEqual(null, host.focused);
    host.handler = null;
    host.platformFocus(native.id());
    try host.drain();
    try testing.expectEqual(2, host.unmarks);
    host.window_focus.disableFocus();
    host.platformFocus(native.id());
    try testing.expectEqual(null, host.window_focus.current);
    try testing.expectEqual(null, host.focused);
    try testing.expectEqual(7, host.clears);
    try testing.expectEqual(7, host.refreshes);
}

test "native view callbacks reject busy updates and preserve fallback behavior" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var native = try host.newView();
    defer native.deinit();
    var element = native.intoElement();
    defer element.deinit();
    const frame = try host.views.beginFrame(1);
    const box = try element.prepaint(frame, tile, viewport);
    try frame.preparePaint(null);
    _ = try element.paint(frame, box, viewport, 0);
    try host.views.finishFrame();
    host.busy = true;
    try testing.expectEqual(null, host.hit(at(20, 10)));
    try testing.expect(!host.keyDown(.{ .keystroke = .{ .key = "x" } }));
    try testing.expectEqual(null, host.last_error);
    host.platformFocus(native.id());
    try testing.expectEqual(error.BorrowedWindow, host.last_error.?);
    try testing.expectEqual(null, host.window_focus.current);
    try testing.expectEqual(0, host.updates);
    host.busy = false;
    try host.views.enter();
    try testing.expectEqual(null, host.hit(at(20, 10)));
    host.views.leave();
    try testing.expectEqual(native.id(), host.hit(at(20, 10)));
    try testing.expectEqual(2, host.updates);
}

test "native view snap rounds ties toward zero and masks cover without inflating empties" {
    const bounds = rect(-1.25, 0.25, 3, 1);
    const snapped = snapBounds(bounds, 2);
    try testing.expectEqual(-2, snapped.left().value);
    try testing.expectEqual(0, snapped.top().value);
    try testing.expectEqual(3, snapped.right().value);
    try testing.expectEqual(2, snapped.bottom().value);
    const mask = coverBounds(bounds, 2);
    try testing.expectEqual(-3, mask.left().value);
    try testing.expectEqual(0, mask.top().value);
    try testing.expectEqual(4, mask.right().value);
    try testing.expectEqual(3, mask.bottom().value);
    try testing.expect(coverBounds(rect(1.3, 2.7, 0, 10), 1).size.isZero());
    try testing.expect(coverBounds(rect(1.3, 2.7, 10, -1), 1).size.isZero());
    try testing.expect(snapBounds(rect(1.3, 2.7, -1, -1), 1).size.isZero());
}

test "native view frame changes, background, restacking, hiding and presentation rollback" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var a = try host.newView();
    defer a.deinit();
    var b = try host.newView();
    defer b.deinit();
    var first = a.intoElement();
    defer first.deinit();
    var second = b.intoElement();
    defer second.deinit();
    const w = host.views;
    try testing.expectError(error.InvalidScaleFactor, w.beginFrame(0));
    try testing.expectError(error.InvalidScaleFactor, w.beginFrame(std.math.nan(f32)));
    try testing.expectError(error.InvalidFramePhase, w.finishFrame());
    const initial = try w.beginFrame(2);
    const a_box = try first.prepaint(initial, tile, viewport);
    const b_box = try second.prepaint(initial, other_tile, viewport);
    try testing.expectError(error.InvalidFramePhase, first.paint(initial, a_box, viewport, 0));
    try initial.preparePaint(null);
    try testing.expectError(error.InvalidFramePhase, first.prepaint(initial, tile, viewport));
    const raw = (try first.paint(initial, a_box, viewport, 9)).?;
    _ = try second.paint(initial, b_box, viewport, 4);
    try testing.expectEqual(200, raw.bounds.size.width.value);
    try testing.expect(raw.background.eql(color.transparentBlack()));
    try w.finishFrame();
    try testing.expectEqual(2, host.shown);
    try testing.expectEqual(b.id(), w.rendered.native_views.items[0].id);
    try testing.expectEqual(a.id(), w.rendered.native_views.items[1].id);
    try testing.expectEqual(null, w.rendered.background());
    a.setBackground(color.rgb(0x00ff00));
    first.view.setBackground(color.rgb(0x00ff00).toHsla());
    b.setBackground(color.blue());
    try testing.expectEqual(0, host.refreshes);
    try testing.expectEqual(2, host.task_count);
    try host.drain();
    try testing.expectEqual(2, host.refreshes);
    const moved = try w.beginFrame(1);
    const next = try first.prepaint(moved, other_tile, viewport);
    const back = try second.prepaint(moved, tile, viewport);
    try moved.preparePaint(at(40, 40));
    _ = try second.paint(moved, back, viewport, 5);
    _ = try first.paint(moved, next, viewport, 5);
    host.present_error = true;
    try testing.expectError(error.PresentFailed, w.finishFrame());
    try testing.expectEqual(a.id(), host.hit(at(40, 40)));
    try testing.expectEqual(1, host.presentations);
    host.present_error = false;
    try w.finishFrame();
    try testing.expectEqual(b.id(), host.hit(at(40, 40)));
    try testing.expectEqual(a.id(), host.hit(at(240, 40)));
    try testing.expect(w.rendered.background().?.eql(color.rgb(0x00ff00).toHsla()));
    try testing.expect(w.rendered.native_views.items[0].background.eql(color.blue()));
    const empty = try w.beginFrame(1);
    try empty.preparePaint(null);
    try w.finishFrame();
    try testing.expectEqual(0, host.shown);
    try testing.expectEqual(2, host.attached);
    try testing.expectEqual(null, host.hit(at(40, 40)));
    try testing.expectEqual(null, w.rendered.background());
}

/// The same dispatch path handles keys the view leaves and keys preempted
/// by the bridge. Keep the DispatchResult alive while its chord is pending.
const TestKeys = struct {
    tree: *dispatch.DispatchTree,
    target: FocusId,
    current: ?dispatch.DispatchResult = null,
    sent: usize = 0,
    last_event: ?input.KeyDownEvent = null,
    last_action: ?*const action.Definition = null,
    flushes: usize = 0,
    replayed: ?u8 = null,
    failure: ?anyerror = null,

    fn deinit(self: *TestKeys) void {
        if (self.current) |*previous| previous.deinit();
        self.current = null;
    }

    fn snapshot(self: *TestKeys) KeyInput {
        var keys: KeyInput = .{
            .tree = self.tree,
            .context = self,
            .flush_pending_input = flush,
            .dispatch_event = dispatchEvent,
        };
        if (self.current) |result| {
            if (result.pending.len != 0) keys.pending = .{ .focus = self.target, .keystrokes = result.pending };
        }
        return keys;
    }

    fn flush(ctx: *anyopaque) void {
        const self: *TestKeys = @ptrCast(@alignCast(ctx));
        self.replay() catch |err| {
            self.failure = err;
        };
    }

    fn path(self: *TestKeys) ![]dispatch.DispatchNodeId {
        return self.tree.dispatchPath(alloc, self.tree.focusableNodeId(self.target) orelse self.tree.rootNodeId());
    }

    fn replay(self: *TestKeys) !void {
        const nodes = try self.path();
        defer alloc.free(nodes);
        var batch = try self.tree.flushDispatch(self.current.?.pending, nodes);
        defer batch.deinit();
        try testing.expectEqual(1, batch.items.len);
        self.replayed = batch.items[0].keystroke.key[0];
        self.flushes += 1;
        self.deinit();
    }

    fn dispatchEvent(ctx: *anyopaque, event: input.PlatformInput) void {
        const self: *TestKeys = @ptrCast(@alignCast(ctx));
        self.send(event.key_down) catch |err| {
            self.failure = err;
        };
    }

    fn send(self: *TestKeys, event: input.KeyDownEvent) !void {
        const nodes = try self.path();
        defer alloc.free(nodes);
        const pending = if (self.current) |result| result.pending else &.{};
        const result = try self.tree.dispatchKey(pending, event.keystroke, nodes);
        self.deinit();
        self.current = result;
        self.sent += 1;
        self.last_event = event;
        self.last_action = if (result.bindings.len > 0) result.bindings[0].action.definition else null;
    }
};

fn key(value: []const u8, command: bool) input.KeyDownEvent {
    return .{ .keystroke = .{ .key = value, .modifiers = .{ .platform = command } } };
}

fn bind(map: *keymap.Keymap, sequence: []const u8, comptime A: type, context: ?[]const u8) !void {
    var binding = try keymap.KeyBinding.init(alloc, sequence, .unit(A.action_name), context);
    defer binding.deinit(alloc);
    try map.addBindings(&.{binding});
}

test "native view layout, focus path, binding precedence, reservation and pending replay" {
    const Layout = struct {
        requests: u32 = 0,

        fn requestLayout(self: *@This(), size: geo.Size(geo.Length), children: []const u32) !u32 {
            try testing.expect(size.eql(.full()));
            if (self.requests == 0) {
                try testing.expectEqual(0, children.len);
            } else {
                try testing.expectEqualSlices(u32, &.{1}, children);
            }
            self.requests += 1;
            return self.requests;
        }
    };
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var native = try host.newView();
    defer native.deinit();
    var element = native.intoElement();
    defer element.deinit();
    var layout: Layout = .{};
    try testing.expectEqual(2, try element.requestLayout(&layout));
    var registry = try action.ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = keymap.Keymap.init(alloc);
    defer map.deinit();
    try bind(&map, "cmd-r", Reserved, "Browser");
    try bind(&map, "cmd-o", Ordinary, null);
    try bind(&map, "cmd-k o", Ordinary, null);
    try bind(&map, "cmd-j a r", Reserved, null);
    try bind(&map, "cmd-k x y", Ordinary, null);
    try bind(&map, "cmd-w", Reserved, null);
    try bind(&map, "cmd-w", Ordinary, "Browser");
    try bind(&map, "cmd-b", Reserved, "Other");
    try bind(&map, "cmd-u", Ordinary, null);
    try bind(&map, "cmd-u t", Reserved, "Browser");
    var tree = dispatch.DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const root = try tree.pushNode();
    _ = try tree.pushNode();
    var context = try keymap.KeyContext.parse(alloc, "Browser");
    defer context.deinit(alloc);
    try tree.setKeyContext(context);
    try element.trackFocus(&tree);
    tree.popNode();
    tree.popNode();
    try tree.publish(root);
    var keys = TestKeys{ .tree = &tree, .target = native.state.focus_handle.id };
    defer keys.deinit();
    host.keys = &keys;
    const r = key("r", true);
    try testing.expect(!host.keyDown(r));
    host.platformFocus(native.id());
    try testing.expect(!host.keyDown(r));
    try native.reserveAction(Reserved);
    try element.view.reserveAction(Reserved);
    try testing.expectEqual(1, native.state.reserved_actions.count());
    var held = r;
    held.is_held = true;
    held.prefer_character_input = true;
    try testing.expect(host.keyDown(held));
    try testing.expect(keys.last_event.?.eql(held));
    try testing.expectEqual(action.definitionFor(Reserved), keys.last_action.?);
    try testing.expect(!host.keyDown(key("o", true)));
    try testing.expect(!host.keyDown(key("w", true)));
    try testing.expect(!host.keyDown(key("b", true)));
    try testing.expectEqual(1, keys.sent);

    // Ordinary prefix left by the view. A mismatch flushes only the prefix.
    const k = key("k", true);
    try testing.expect(!host.keyDown(k));
    try keys.send(k);
    try testing.expect(!host.keyDown(key("z", false)));
    try testing.expectEqual(1, keys.flushes);
    try testing.expectEqual('k', keys.replayed.?);
    try testing.expectEqual(2, keys.sent);
    try testing.expect(!host.keyDown(key("o", false)));
    try keys.send(key("z", false));
    try testing.expectEqual(3, keys.sent);

    try keys.send(k);
    try testing.expect(host.keyDown(key("o", false)));
    try testing.expectEqual(action.definitionFor(Ordinary), keys.last_action.?);
    try keys.send(k);
    try testing.expect(host.keyDown(key("x", false)));
    try testing.expect(host.keyDown(key("y", false)));
    try testing.expectEqual(action.definitionFor(Ordinary), keys.last_action.?);

    // An unrelated reserved key both ends the chord and starts a new one.
    try keys.send(k);
    try testing.expect(host.keyDown(key("j", true)));
    try testing.expectEqual(2, keys.flushes);
    try testing.expect(host.keyDown(key("a", false)));
    try testing.expect(host.keyDown(key("r", false)));
    try testing.expectEqual(action.definitionFor(Reserved), keys.last_action.?);
    try testing.expect(host.keyDown(key("u", true)));
    try testing.expect(host.keyDown(key("t", false)));

    var other = try host.registry.allocate();
    defer other.deinit();
    try keys.send(k);
    keys.target = other.id;
    try testing.expect(!host.keyDown(key("o", false)));
    try testing.expectEqual(2, keys.flushes);
    keys.deinit();
    keys.target = native.state.focus_handle.id;
    other.focus(&host.window_focus);
    try testing.expect(!host.keyDown(r));
    host.platformFocus(native.id());
    tree.freeNodes(&.{tree.focusableNodeId(keys.target).?});
    try testing.expect(!host.keyDown(r));
    try testing.expect(host.keyDown(key("w", true)));
    try testing.expectEqual(null, host.last_error);
    try testing.expectEqual(null, keys.failure);
}

test "native view occlusion, scroll-through, capture, watcher and outside presses" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var native = try host.newView();
    defer native.deinit();
    var element = native.intoElement();
    defer element.deinit();
    const frame = try host.views.beginFrame(1);
    const behind = try frame.insertHitbox(tile, viewport, .normal);
    const box = (try element.prepaint(frame, tile, viewport)).?;
    const watcher = try frame.insertHitbox(rect(50, 0, 20, 20), viewport, .normal);
    const scroll = try frame.insertHitbox(rect(80, 80, 20, 20), viewport, .block_mouse_except_scroll);
    const cover = try frame.insertHitbox(tile, rect(0, 0, 50, 50), .block_mouse);
    try frame.preparePaint(at(60, 10));
    const predicted = frame.mouse_hit_test;
    try testing.expectEqualSlices(HitboxId, &.{ watcher.id, box.id }, predicted.ids);
    try testing.expect(!predicted.isHovered(box.id, null, true));
    try testing.expect(predicted.isHoveredIgnoringLastInput(box.id, null));
    try testing.expect(predicted.isHovered(behind.id, behind.id, true));
    try testing.expect(!predicted.shouldHandleScroll(behind.id));
    _ = try element.paint(frame, box, viewport, 1);
    try host.views.finishFrame();
    const rendered = &host.views.rendered;
    try testing.expectEqual(native.id(), host.hit(at(75, 75)));
    try testing.expectEqual(null, host.hit(at(25, 25)));
    try testing.expectEqual(null, host.hit(at(150, 150)));
    try testing.expectEqual(native.id(), host.hit(at(60, 10)));
    try testing.expectEqual(null, host.hit(at(90, 90)));
    try testing.expectEqual(native.id(), host.hit(at(50, 0)));
    try testing.expectEqual(null, host.hit(at(100, 0)));
    try testing.expectEqual(null, host.hit(at(0, 100)));
    try testing.expect(!box.isHoveredAt(rendered, at(90, 90)));
    try testing.expect(box.isHoveredAt(rendered, at(50, 0)));
    rendered.updatePointer(at(90, 90));
    try testing.expectEqualSlices(HitboxId, &.{ scroll.id, box.id }, rendered.mouse_hit_test.ids);
    try testing.expectEqual(1, rendered.mouse_hit_test.hover_hitbox_count);
    try testing.expect(rendered.mouse_hit_test.shouldHandleScroll(box.id));
    try testing.expectEqual(null, rendered.mouse_hit_test.nativeView(rendered.native_views.items));
    rendered.updatePointer(at(25, 25));
    try testing.expectEqualSlices(HitboxId, &.{cover.id}, rendered.mouse_hit_test.ids);
    rendered.updatePointer(null);
    try testing.expectEqual(0, rendered.mouse_hit_test.ids.len);
    try testing.expectEqual(native.id(), host.hit(at(75, 75)));

    const MouseWindow = struct {
        frame: *Frame,
        behind: HitboxId,
        cover: HitboxId,
        presses_behind: usize = 0,
        outside_cover: usize = 0,
        releases: usize = 0,
        result: Result = .{},

        const Result = struct { propagate: bool = true, default_prevented: bool = false };

        fn dispatchEvent(self: *@This(), event: input.PlatformInput) Result {
            switch (event) {
                .mouse_down => |press| {
                    self.frame.updatePointer(press.position);
                    const hit = self.frame.mouse_hit_test;
                    if (hit.isHovered(self.behind, null, false)) self.presses_behind += 1;
                    if (!hit.isHovered(self.cover, null, false)) self.outside_cover += 1;
                },
                .mouse_up => self.releases += 1,
                else => unreachable,
            }
            return self.result;
        }
    };
    var window: MouseWindow = .{ .frame = rendered, .behind = behind.id, .cover = cover.id };
    var router = MouseRouter{};
    const press: input.MouseDownEvent = .{ .position = at(75, 75) };
    try testing.expectEqual(native.id(), router.press(host.views, press, &window));
    try testing.expectEqual(1, window.outside_cover);
    try testing.expectEqual(0, window.presses_behind);
    try testing.expectEqual(native.id(), router.move(host.views, .{ .position = at(1, 1), .pressed_button = .left }));
    try testing.expectEqual(null, router.move(host.views, .{ .position = at(1, 1) }));
    try testing.expectEqual(native.id(), router.move(host.views, .{ .position = at(60, 10) }));
    window.result = .{ .propagate = false };
    try testing.expectEqual(null, router.press(host.views, .{ .button = .right, .position = at(60, 10) }, &window));
    try testing.expectEqual(null, router.move(host.views, .{ .position = at(75, 75), .pressed_button = .right }));
    try testing.expectEqual(null, router.release(host.views, .{ .button = .right }, &window));
    try testing.expectEqual(native.id(), router.release(host.views, .{ .position = at(200, 20) }, &window));
    window.result = .{ .default_prevented = true };
    try testing.expectEqual(null, router.press(host.views, press, &window));
    try testing.expectEqual(null, router.release(host.views, .{}, &window));
    try testing.expectEqual(3, window.releases);
    try testing.expectEqual(0, window.presses_behind);
}

test "native view cached prepaint and paint reselect the first occurrence across frames" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var native = try host.newView();
    defer native.deinit();
    var element = native.intoElement();
    defer element.deinit();
    var cached_box: ?Hitbox = null;
    var cached_paint: ?PaintNativeView = null;
    for ([_]usize{ 0, 3, 1, 4 }, 0..) |extra, i| {
        const show_early = i % 2 == 0;
        const frame = try host.views.beginFrame(1);
        const root = try frame.insertHitbox(viewport, viewport, .normal);
        for (0..extra) |_| _ = try frame.insertHitbox(rect(0, 200, 10, 10), viewport, .block_mouse);
        const early = if (show_early) try element.prepaint(frame, tile, viewport) else null;
        if (cached_box) |box| {
            try frame.replayHitbox(box);
        } else {
            cached_box = try element.prepaint(frame, other_tile, viewport);
        }
        const later = at(240, 40);
        const earlier = at(40, 40);
        try frame.preparePaint(later);
        try testing.expectEqual(show_early, frame.mouse_hit_test.isHovered(root.id, null, false));
        _ = try element.paint(frame, early, viewport, 10);
        if (cached_paint) |primitive| {
            try frame.insertPrimitive(primitive);
        } else {
            cached_paint = try element.paint(frame, cached_box, viewport, 1);
        }
        try host.views.finishFrame();
        const rendered = &host.views.rendered;
        try testing.expectEqual(1, host.shown);
        try testing.expectEqual(if (show_early) @as(f32, 0) else 200, rendered.native_views.items[0].bounds.left().value);
        try testing.expectEqual(show_early, root.isHoveredAt(rendered, later));
        try testing.expectEqual(!show_early, root.isHoveredAt(rendered, earlier));
        try testing.expectEqual(show_early, std.meta.eql(host.hit(earlier), @as(?NativeViewId, native.id())));
        try testing.expectEqual(!show_early, std.meta.eql(host.hit(later), @as(?NativeViewId, native.id())));
        // Reuse the actual post-reconciliation record, including its old flag.
        cached_box = rendered.hitboxes.items[rendered.hitboxes.items.len - 1];
    }
}

test "native view deferred and invisible duplicates reconcile the current pointer after paint" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var native = try host.newView();
    defer native.deinit();
    var element = native.intoElement();
    defer element.deinit();
    for (0..3) |pass| {
        const frame = try host.views.beginFrame(1);
        const root = try frame.insertHitbox(viewport, viewport, .normal);
        const early = try element.prepaint(frame, tile, viewport);
        const late = try element.prepaint(frame, if (pass == 0) other_tile else tile, viewport);
        if (pass == 2) _ = try frame.insertHitbox(viewport, viewport, .block_mouse);
        try frame.preparePaint(at(40, 40));
        try testing.expect(!frame.mouse_hit_test.isHovered(root.id, null, false));
        // Prepaint of a deferred child can precede an earlier paint round.
        _ = try element.paint(frame, late, viewport, 20);
        if (pass != 0) _ = try element.paint(frame, early, viewport, 1);
        try host.views.finishFrame();
        const rendered = &host.views.rendered;
        try testing.expectEqual(1, host.shown);
        try testing.expectEqual(late.?.id, rendered.native_views.items[0].hitbox_id);
        try testing.expectEqual(pass == 0, rendered.mouse_hit_test.isHovered(root.id, null, false));
        try testing.expectEqual(pass == 1, std.meta.eql(host.hit(at(40, 40)), @as(?NativeViewId, native.id())));
        try testing.expectEqual(pass == 0, std.meta.eql(host.hit(at(240, 40)), @as(?NativeViewId, native.id())));
    }
}

test "native view clipped and subpixel copies, prepaint rollback, and overlapping views" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var first = try host.newView();
    defer first.deinit();
    var second = try host.newView();
    defer second.deinit();
    var a = first.intoElement();
    defer a.deinit();
    var b = second.intoElement();
    defer b.deinit();
    const frame = try host.views.beginFrame(1);
    host.views.next_hitbox_id = .{ .value = std.math.maxInt(u64) };
    const mark = frame.checkpoint();
    const rolled = (try a.prepaint(frame, tile, viewport)).?;
    frame.rollback(mark);
    const root = try frame.insertHitbox(viewport, viewport, .normal);
    try testing.expectEqual(rolled.id.next(), root.id);
    try testing.expectEqual(HitboxId.FIRST, root.id);
    const clipped = (try a.prepaint(frame, tile, other_tile)).?;
    try testing.expectEqual(null, clipped.native_id);
    const tiny = try a.prepaint(frame, rect(0, 0, 0.25, 10), viewport);
    const invisible = try a.prepaint(frame, tile, viewport);
    const shown = try a.prepaint(frame, other_tile, viewport);
    const top = try b.prepaint(frame, other_tile, rect(210, 10, 20, 20));
    try frame.preparePaint(at(0, 5));
    try testing.expect(!frame.mouse_hit_test.isHovered(root.id, null, false));
    _ = try a.paint(frame, clipped, other_tile, 0);
    _ = try a.paint(frame, tiny, viewport, 1);
    _ = try a.paint(frame, invisible, other_tile, 2);
    _ = try a.paint(frame, shown, viewport, 3);
    _ = try b.paint(frame, top, rect(210, 10, 20, 20), 4);
    try host.views.finishFrame();
    try testing.expectEqual(2, host.shown);
    try testing.expect(host.views.rendered.mouse_hit_test.isHovered(root.id, null, false));
    try testing.expectEqual(null, host.hit(at(0, 5)));
    try testing.expectEqual(null, host.hit(at(40, 40)));
    try testing.expectEqual(first.id(), host.hit(at(200, 0)));
    try testing.expectEqual(second.id(), host.hit(at(210, 10)));
    try testing.expectEqual(first.id(), host.hit(at(230, 30)));
    const primitive = host.views.rendered.native_views.items[1];
    try testing.expectEqual(100, primitive.bounds.size.width.value);
    try testing.expectEqual(20, primitive.clippedBounds().size.width.value);
}

test "native view detach during a drag invalidates stale frame and pointer targets" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var native = try host.newView();
    var element = native.intoElement();
    const frame = try host.views.beginFrame(1);
    const box = try element.prepaint(frame, tile, viewport);
    try frame.preparePaint(null);
    _ = try element.paint(frame, box, viewport, 0);
    try host.views.finishFrame();
    const Sink = struct {
        fn dispatchEvent(_: *@This(), _: input.PlatformInput) struct { propagate: bool = true, default_prevented: bool = false } {
            return .{};
        }
    };
    var sink = Sink{};
    var router = MouseRouter{};
    const point = at(50, 50);
    try testing.expectEqual(native.id(), router.press(host.views, .{ .position = point }, &sink));
    element.deinit();
    native.deinit();
    try testing.expectEqual(0, host.attached);
    try testing.expectEqual(null, host.hit(point));
    try testing.expectEqual(null, router.move(host.views, .{ .pressed_button = .left, .position = point }));
    try testing.expectEqual(null, router.release(host.views, .{ .position = point }, &sink));
}

test "native view randomized paint order and hit testing agree with a reverse scan of visible records" {
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    var elements: [4]NativeViewElement = undefined;
    var initialized: usize = 0;
    defer for (elements[0..initialized]) |*element| element.deinit();
    for (&elements) |*element| {
        var native = try host.newView();
        defer native.deinit();
        element.* = native.intoElement();
        initialized += 1;
    }
    const Record = struct {
        box: Hitbox,
        element: ?usize,
        kept: bool = false,

        fn coordinate(random: std.Random) f32 {
            return @floatFromInt(random.intRangeAtMost(i8, -3, 9));
        }

        fn bounds(random: std.Random) Bounds {
            return rect(coordinate(random), coordinate(random), coordinate(random), coordinate(random));
        }
    };
    var generator = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const random = generator.random();
    var records: [28]Record = undefined;
    var order: [records.len]usize = undefined;
    var scratch: [records.len]HitboxId = undefined;
    var expected: [records.len]HitboxId = undefined;
    for (0..180) |_| {
        const frame = try host.views.beginFrame(1);
        for (&records, &order, 0..) |*record, *draw, i| {
            draw.* = i;
            const bounds = Record.bounds(random);
            const mask = if (random.boolean()) viewport else Record.bounds(random);
            if (random.boolean()) {
                const index = random.uintLessThan(usize, elements.len);
                record.* = .{ .element = index, .box = (try elements[index].prepaint(frame, bounds, mask)).? };
            } else {
                const behavior = random.enumValue(HitboxBehavior);
                record.* = .{ .element = null, .box = try frame.insertHitbox(bounds, mask, behavior) };
            }
        }
        try frame.preparePaint(at(2, 2));
        random.shuffleWithIndex(usize, &order, usize);
        var seen: [elements.len]bool = @splat(false);
        var shown: usize = 0;
        for (order) |index| {
            const record = &records[index];
            const element = record.element orelse continue;
            if (random.uintLessThan(u8, 5) == 0) continue;
            const box = record.box;
            const mask = box.content_mask.bounds;
            _ = try elements[element].paint(frame, box, mask, random.uintLessThan(u32, 6));
            if (!seen[element] and !box.bounds.intersect(mask).isEmpty()) {
                record.kept = true;
                seen[element] = true;
                shown += 1;
            }
        }
        try host.views.finishFrame();
        try testing.expectEqual(shown, host.shown);
        const rendered = &host.views.rendered;
        for (0..20) |sample| {
            const point = if (sample == 0) at(2, 2) else at(Record.coordinate(random), Record.coordinate(random));
            var length: usize = 0;
            var hover: ?usize = null;
            var target: ?NativeViewId = null;
            var i: usize = records.len;
            while (i != 0) {
                i -= 1;
                const record = records[i];
                const box = record.box;
                if (!box.bounds.contains(point) or !box.content_mask.bounds.contains(point)) continue;
                expected[length] = box.id;
                length += 1;
                if (record.kept) {
                    if (hover == null) target = elements[record.element.?].view.id();
                    break;
                }
                if (box.behavior == .block_mouse) break;
                if (box.behavior == .block_mouse_except_scroll and hover == null) hover = length;
            }
            const actual = rendered.hitTest(point, &scratch);
            try testing.expectEqualSlices(HitboxId, expected[0..length], actual.ids);
            try testing.expectEqual(hover orelse length, actual.hover_hitbox_count);
            try testing.expectEqual(target, actual.nativeView(rendered.native_views.items));
            try testing.expectEqual(target, host.views.hitTestNativeView(point));
            if (sample == 0) {
                try testing.expectEqualSlices(HitboxId, actual.ids, rendered.mouse_hit_test.ids);
                try testing.expectEqual(actual.hover_hitbox_count, rendered.mouse_hit_test.hover_hitbox_count);
            }
        }
    }
}

fn exerciseNativeViews(a: Allocator) !void {
    var host: TestHost = undefined;
    try host.init(a);
    defer host.deinit();
    defer std.debug.assert(host.attached == 0);
    var native = try host.newView();
    defer native.deinit();
    try native.reserveAction(Reserved);
    var element = native.intoElement();
    defer element.deinit();
    host.platformFocus(native.id());
    try host.drain();
    const frame = try host.views.beginFrame(1);
    _ = try frame.insertHitbox(viewport, viewport, .normal);
    const box = try element.prepaint(frame, tile, viewport);
    try frame.preparePaint(at(0, 0));
    _ = try element.paint(frame, box, viewport, 0);
    try host.views.finishFrame();
    try testing.expectEqual(native.id(), host.hit(at(0, 0)));

    var registry = try action.ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = keymap.Keymap.init(alloc);
    defer map.deinit();
    try bind(&map, "cmd-j r", Reserved, null);
    var tree = dispatch.DispatchTree.init(a, &map, &registry);
    defer tree.deinit();
    const root = try tree.pushNode();
    tree.popNode();
    try tree.publish(root);
    var keys = TestKeys{ .tree = &tree, .target = native.state.focus_handle.id };
    defer keys.deinit();
    host.keys = &keys;
    try testing.expect(try host.views.dispatchKeyDownBeforeNativeView(key("j", true)));
    if (keys.failure) |err| return err;
    try testing.expect(try host.views.dispatchKeyDownBeforeNativeView(key("r", false)));
    if (keys.failure) |err| return err;
    try testing.expectEqual(action.definitionFor(Reserved), keys.last_action.?);
}

test "native view allocation failures unwind attachment, replay, key matching and frame ownership" {
    try testing.checkAllAllocationFailures(alloc, exerciseNativeViews, .{});
}

test "native view mounted in a focus-tracking div inserts one opening in the shared scene on each replay" {
    const Div = struct {
        tracked: ?FocusHandle = null,
        full: bool = false,
        leaf: ?NativeViewElement = null,
        reject: bool = true,

        fn deinit(self: *@This()) void {
            if (self.tracked) |*handle| handle.deinit();
            if (self.leaf) |*leaf| leaf.deinit();
        }

        fn trackFocus(self: *@This(), handle: FocusHandle) !void {
            if (self.tracked) |*old| old.deinit();
            self.tracked = handle.clone();
        }

        fn sizeFull(self: *@This()) void {
            self.full = true;
        }

        fn child(self: *@This(), leaf: NativeViewElement) !void {
            if (self.reject) return error.ChildRejected;
            self.leaf = leaf;
        }

        fn requestLayout(_: *@This(), size: geo.Size(geo.Length), children: []const u32) !u32 {
            try testing.expect(size.eql(.full()));
            try testing.expectEqual(0, children.len);
            return 1;
        }
    };
    var host: TestHost = undefined;
    try host.init(alloc);
    defer host.deinit();
    host.views.hooks.insert_native_view = TestHost.insertOpening;
    var native = try host.newView();
    defer native.deinit();
    var div = Div{};
    defer div.deinit();
    try testing.expectError(error.ChildRejected, native.mount(&div));
    try testing.expectEqual(1, native.state.refs);
    div.reject = false;
    try native.mount(&div);
    try testing.expect(div.full);
    try testing.expectEqual(native.state.focus_handle.id, div.tracked.?.id);
    const leaf = &div.leaf.?;
    try testing.expectEqual(1, try leaf.requestLayout(&div));
    const frame = try host.views.beginFrame(1);
    const box = (try leaf.prepaint(frame, tile, viewport)).?;
    const second = try leaf.prepaint(frame, other_tile, viewport);
    try frame.preparePaint(null);
    host.paintQuad();
    host.reject_opening = true;
    try testing.expectError(error.RendererBusy, leaf.paint(frame, box, viewport, 0));
    try testing.expectEqual(0, frame.native_views.items.len);
    host.reject_opening = false;
    const primitive = (try leaf.paint(frame, box, viewport, 0)).?;
    host.paintQuad();
    _ = try leaf.paint(frame, second, viewport, 0);
    try host.views.finishFrame();
    try testing.expectEqual(3, host.draw_count);
    try testing.expect(host.scene[0] == .quad and host.scene[1] == .native_view and host.scene[2] == .quad);
    try testing.expectEqual(1, host.views.rendered.native_views.items[0].order);

    host.draw_count = 0;
    const replay = try host.views.beginFrame(1);
    try replay.replayHitbox(box);
    try replay.preparePaint(null);
    host.paintQuad();
    host.paintQuad();
    try replay.insertPrimitive(primitive);
    try host.views.finishFrame();
    try testing.expectEqual(2, host.views.rendered.native_views.items[0].order);
    try testing.expectEqual(native.id(), host.hit(at(10, 10)));
}

test "native view simultaneous windows isolate equal local IDs and never paint a foreign element" {
    var a: TestHost = undefined;
    try a.init(alloc);
    defer a.deinit();
    var b: TestHost = undefined;
    try b.init(alloc);
    defer b.deinit();
    var first = try a.newView();
    defer first.deinit();
    var second = try b.newView();
    defer second.deinit();
    try testing.expectEqual(first.id(), second.id());
    var element = first.intoElement();
    defer element.deinit();
    const own = try a.views.beginFrame(1);
    const foreign = try b.views.beginFrame(1);
    const box = try element.prepaint(own, tile, viewport);
    try testing.expectEqual(null, try element.prepaint(foreign, tile, viewport));
    try own.preparePaint(null);
    try foreign.preparePaint(null);
    _ = try element.paint(own, box, viewport, 0);
    try testing.expectEqual(null, try element.paint(foreign, box, viewport, 0));
    try a.views.finishFrame();
    try b.views.finishFrame();
    try testing.expectEqual(1, a.shown);
    try testing.expectEqual(0, b.shown);
    b.platformFocus(second.id());
    try testing.expectEqual(null, a.focused);
    try testing.expectEqual(second.id(), b.focused);
}
