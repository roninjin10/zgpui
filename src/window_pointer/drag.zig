//! Local drag ownership and platform handoff. Based on app/drag.rs and
//! window.rs in zed-industries/gpui at 8033604e6b36.
//!
//! Keep one DragState per App, shared by all of its windows. Window-close
//! cleanup belongs to the source window, including while a foreign window
//! hosts a file-only fallback for the same gesture.
const std = @import("std");
const input = @import("../interactive.zig");
const entity = @import("../entity.zig");
const g = @import("../geometry.zig");
const WindowPointer = @import("../window_pointer.zig").WindowPointer;
const WindowId = @import("../platform_types/popup.zig").WindowId;
const CursorStyle = @import("../style.zig").CursorStyle;
const Point = g.Point(g.Pixels);
const Allocator = std.mem.Allocator;

/// One main-thread reference. Keep payloads beyond a callback with clone().
/// init moves its argument on success, using its deinit() or deinit(allocator)
/// when the last reference is released. Slice fields without a deinit are borrowed.
pub const DragValue = struct {
    header: *Header,
    const Header = struct {
        refs: usize = 1,
        allocator: Allocator,
        type_id: entity.TypeId,
        value: *const anyopaque,
        destroy: *const fn (*Header) void,
    };

    pub fn init(a: Allocator, value: anytype) !DragValue {
        const T = @TypeOf(value);
        const Box = struct {
            header: Header,
            value: T,

            fn destroy(header: *Header) void {
                const box: *@This() = @alignCast(@fieldParentPtr("header", header));
                const allocator = header.allocator;
                if (comptime std.meta.hasFn(T, "deinit")) {
                    if (comptime @typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2) {
                        box.value.deinit(allocator);
                    } else box.value.deinit();
                }
                allocator.destroy(box);
            }
        };
        const box = try a.create(Box);
        box.* = .{
            .header = .{
                .allocator = a,
                .type_id = .of(T),
                .value = &box.value,
                .destroy = Box.destroy,
            },
            .value = value,
        };
        return .{ .header = &box.header };
    }

    pub fn clone(self: DragValue) DragValue {
        self.header.refs += 1;
        return self;
    }

    pub fn deinit(self: *DragValue) void {
        const header = self.header;
        self.* = undefined;
        header.refs -= 1;
        if (header.refs == 0) header.destroy(header);
    }

    pub fn is(self: DragValue, comptime T: type) bool {
        return self.header.type_id.eql(.of(T));
    }

    pub fn get(self: DragValue, comptime T: type) ?*const T {
        if (!self.is(T)) return null;
        return @ptrCast(@alignCast(self.header.value));
    }
};

/// The payload source runs at most once per gesture and returns an owned
/// payload allocated with the window allocator. The platform borrows it.
pub const ExternalDragPayloadSource = *const fn (DragValue, *WindowPointer) anyerror!?input.ExternalDragPayload;
const PreviewCallback = *const fn (DragValue, Point, *WindowPointer) void;

/// A retained view factory, independent of the drag data. Each window
/// receives a fresh, frame-local element in prepaint. A layer may outlive
/// the gesture if the drag finishes between prepaint and paint.
pub const DragView = struct {
    context: *anyopaque,
    prepaint: *const fn (*anyopaque, Point, *WindowPointer) ?DragLayer,
    release: *const fn (*anyopaque) void,
};

/// Owns the prepared element. Retain during paint in case a callback
/// starts a new frame and clears the current overlay.
pub const DragLayer = struct {
    context: *anyopaque,
    retain: *const fn (*anyopaque) void,
    release: *const fn (*anyopaque) void,
    paint: *const fn (*anyopaque, *WindowPointer) void,
};

pub const AnyDrag = struct {
    value: DragValue,
    cursor_offset: Point = .{},
    cursor_style: ?CursorStyle = null,
    external_payload_source: ?ExternalDragPayloadSource = null,
    /// A mutable closure can outlive its source element. It takes precedence
    /// over the stateless variant. Release runs once, after invocation or on
    /// destruction of an unpromoted drag.
    external_payload_context: ?*anyopaque = null,
    external_payload_release: ?*const fn (?*anyopaque) void = null,
    external_payload_with_context: ?*const fn (?*anyopaque, DragValue, *WindowPointer) anyerror!?input.ExternalDragPayload = null,
    view: ?DragView = null,
    prepaint: ?PreviewCallback = null,
    paint: ?PreviewCallback = null,

    pub fn init(a: Allocator, value: anytype) !AnyDrag {
        return .{ .value = try .init(a, value) };
    }

    pub fn deinit(self: *AnyDrag) void {
        if (self.external_payload_release) |release| release(self.external_payload_context);
        if (self.view) |view| view.release(view.context);
        self.value.deinit();
        self.* = undefined;
    }
};

pub const DragPreview = struct {
    value: DragValue,
    offset: Point,
    paint_callback: ?PreviewCallback,
    layer: ?DragLayer = null,

    pub fn deinit(self: *DragPreview) void {
        if (self.layer) |layer| layer.release(layer.context);
        self.value.deinit();
    }

    pub fn paint(self: DragPreview, window: *WindowPointer) void {
        if (self.layer) |layer| {
            layer.retain(layer.context);
            defer layer.release(layer.context);
            layer.paint(layer.context, window);
            return;
        }
        if (self.paint_callback) |call| call(self.value, self.offset, window);
    }
};

const PlatformDrag = struct {
    source_window: WindowId,
    /// Null while restored in the source. A drop listener may consume the
    /// active value before the OS finishes that session.
    suspended: ?AnyDrag,
};

pub const DragState = struct {
    active: ?AnyDrag = null,
    platform: ?PlatformDrag = null,

    pub fn deinit(self: *DragState) void {
        self.clearActive();
        self.clearPlatform();
        self.* = .{};
    }

    fn clearActive(self: *DragState) void {
        var drag = self.takeActive() orelse return;
        drag.deinit();
    }

    fn clearPlatform(self: *DragState) void {
        var drag = self.platform orelse return;
        self.platform = null;
        if (drag.suspended) |*owned| owned.deinit();
    }

    fn takeActive(self: *DragState) ?AnyDrag {
        defer self.active = null;
        return self.active;
    }

    pub fn hasActiveDrag(self: *const DragState) bool {
        return self.active != null;
    }

    pub fn activeDragCursorStyle(self: *const DragState) ?CursorStyle {
        return (self.active orelse return null).cursor_style;
    }

    /// Borrowed until the drag changes. Clone before calling out to user code.
    pub fn activeDragValue(self: *const DragState) ?DragValue {
        return (self.active orelse return null).value;
    }

    pub fn startLocalDrag(self: *DragState, drag: AnyDrag) void {
        self.clearActive();
        self.active = drag;
    }

    pub fn stopActiveDrag(self: *DragState, window: *WindowPointer) bool {
        if (self.active == null) return false;
        self.clearActive();
        if (self.platform) |platform| {
            if (platform.source_window == window.hooks.window_id and platform.suspended == null)
                self.clearPlatform();
        }
        window.refresh();
        return true;
    }

    pub fn setActiveDragCursorStyle(self: *DragState, cursor: CursorStyle, window: *WindowPointer) bool {
        if (self.active == null) return false;
        self.active.?.cursor_style = cursor;
        window.refresh();
        return true;
    }

    /// Preview rendering and styling hide the active drag from callbacks so
    /// that the preview itself cannot pick up drag-over styles.
    pub fn prepaintDragPreview(self: *DragState, window: *WindowPointer) ?DragPreview {
        const drag = self.takeActive() orelse return null;
        defer self.startLocalDrag(drag);
        const offset = window.mousePosition().sub(drag.cursor_offset);
        if (drag.view) |view| {
            const layer = view.prepaint(view.context, offset, window);
            return .{ .value = drag.value.clone(), .offset = offset, .paint_callback = null, .layer = layer };
        }
        if (drag.prepaint) |call| call(drag.value, offset, window);
        return .{ .value = drag.value.clone(), .offset = offset, .paint_callback = drag.paint };
    }

    /// Null outer optional means no drag. Null inner optional means the active
    /// drag has no cursor override. callback(value, window) borrows both.
    pub fn styleDragOver(self: *DragState, window: *WindowPointer, callback: anytype) ??CursorStyle {
        const drag = self.takeActive() orelse return null;
        defer self.startLocalDrag(drag);
        entity.invoke(callback, .{ drag.value, window });
        return drag.cursor_style;
    }

    /// The predicate and drop handler both see the drag as consumed, even
    /// when the predicate rejects it.
    pub fn dispatchDragDrop(self: *DragState, window: *WindowPointer, callback: anytype) bool {
        var drag = self.takeActive() orelse return false;
        defer drag.deinit();
        entity.invoke(callback, .{ drag.value, window });
        return true;
    }

    pub fn finishMouseDrag(self: *DragState, window: *WindowPointer) void {
        if (!self.hasActiveDrag()) return;
        self.clearActive();
        window.refresh();
    }

    pub fn promoteActiveDrag(self: *DragState, window: *WindowPointer) !void {
        const start = window.hooks.start_external_drag orelse return;
        const drag = if (self.active) |*drag| drag else return;
        const source = drag.external_payload_source;
        const closure = drag.external_payload_with_context;
        if (source == null and closure == null) return;
        const ctx = drag.external_payload_context;
        const drop = drag.external_payload_release;
        // Detach before calling out. The source may synchronously cancel the
        // drag or re-enter promotion while it builds the payload.
        drag.external_payload_source = null;
        drag.external_payload_with_context = null;
        drag.external_payload_context = null;
        drag.external_payload_release = null;
        var value = drag.value.clone();
        defer value.deinit();
        defer if (drop) |release| release(ctx);
        var payload = (if (closure) |call| try call(ctx, value, window) else try source.?(value, window)) orelse return;
        defer payload.deinit(window.allocator);
        if (!start(window.hooks.context, &payload)) return;
        const suspended = self.takeActive() orelse return;
        self.clearPlatform();
        self.platform = .{ .source_window = window.hooks.window_id, .suspended = suspended };
        window.refresh();
    }

    pub fn enterPlatformFileDrag(self: *DragState, a: Allocator, id: WindowId, position: Point, paths: input.ExternalPaths) !void {
        if (self.platform) |*platform| {
            if (platform.source_window == id) {
                if (platform.suspended) |drag| {
                    platform.suspended = null;
                    self.startLocalDrag(drag);
                    return;
                }
            }
        }
        if (self.hasActiveDrag()) return;
        var copy = try paths.clone(a);
        errdefer copy.deinit(a);
        var drag = try AnyDrag.init(a, copy);
        drag.cursor_offset = position;
        self.startLocalDrag(drag);
    }

    pub fn exitPlatformFileDrag(self: *DragState, id: WindowId) void {
        var drag = self.takeActive() orelse return;
        if (self.platform) |*platform| {
            if (platform.source_window == id and platform.suspended == null) {
                platform.suspended = drag;
                return;
            }
        }
        drag.deinit();
    }

    pub fn endPlatformDrag(self: *DragState, source_window: WindowId) bool {
        if (self.platform == null or self.platform.?.source_window != source_window) return false;
        self.clearPlatform();
        self.clearActive();
        return true;
    }
};

/// Register as a mouse listener on the drop hitbox. A matching type consumes
/// the value before running the predicate. Rejected drops keep propagating.
pub const DropListener = struct {
    type_id: entity.TypeId,
    context: ?*anyopaque = null,
    can_drop: ?*const fn (?*anyopaque, DragValue, *WindowPointer) bool = null,
    call: *const fn (?*anyopaque, DragValue, *WindowPointer) void,

    pub fn mouseListener(self: *DropListener) @import("frame.zig").MouseListener {
        return .{ .context = self, .call = mouse };
    }

    fn mouse(ctx: ?*anyopaque, event: input.MouseEvent, phase: @import("../key_dispatch.zig").DispatchPhase, hitbox: ?@import("frame.zig").Hitbox, window: *WindowPointer) void {
        if (event != .mouse_up or phase != .bubble or !hitbox.?.isHovered(window)) return;
        const listener: *DropListener = @ptrCast(@alignCast(ctx.?));
        const state = window.dragState();
        const value = state.activeDragValue() orelse return;
        if (!listener.type_id.eql(value.header.type_id)) return;
        var drag = state.takeActive().?;
        defer drag.deinit();
        if (listener.can_drop) |accept| if (!accept(listener.context, drag.value, window)) return;
        listener.call(listener.context, drag.value, window);
        window.refresh();
        window.stopPropagation();
    }
};
