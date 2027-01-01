//! Window pointer input, hit testing and portable touch dispatch. Zig rewrite
//! under Apache-2.0 of crates/gpui/src/window.rs and window/pointer.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Keep a WindowPointer per window. Assign keyboard to route all platform
//! inputs through dispatchEvent exactly once, including modifier cancellation.
//! During drawing call beginFrame, register clipped hitboxes and tooltips,
//! prepaintOverlay, finishPrepaint, register paint listeners, paintOverlay,
//! and finishFrame. After scene deduplication reconcile native hitboxes.
//!
//! When reusing a subtree, save frame.recordSince(allocator, mark) after
//! recording each pass. Replay the saved prepaint and paint at their original
//! traversal points. All registrations transfer ownership on success. A null
//! release hook means the capture must outlive every record using it.
//!
//! Supply a monotonic clock matching TouchEvent.timestamp. Enqueue a timer
//! for each long_press_timer_changed ticket or pollLongPress in the UI loop.
//! A null ticket cancels it. Call tickMomentum on the requested next frame.
//! Hooks enqueue future work, and do not synchronously fire timers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const scene = @import("scene.zig");
const g = @import("geometry.zig");
const style = @import("style.zig");
const inputs = @import("interactive.zig");
const gestures = @import("gestures.zig");
const keyboard_module = @import("window_keyboard.zig");
const frame_module = @import("window_pointer/frame.zig");
const drag = @import("window_pointer/drag.zig");
const clicks = @import("window_pointer/click.zig");
const WindowId = @import("platform_types/popup.zig").WindowId;
const EntityId = @import("entity.zig").EntityId;
const Modifiers = @import("keystroke.zig").Modifiers;
const Point = g.Point(g.Pixels);
const Size = g.Size(g.Pixels);
const Rect = g.Bounds(g.Pixels);
const CursorStyle = style.CursorStyle;
const PlatformInput = inputs.PlatformInput;
const MouseEvent = inputs.MouseEvent;
const DispatchEventResult = keyboard_module.DispatchEventResult;

pub const HitboxId = scene.HitboxId;
pub const Hitbox = frame_module.Hitbox;
pub const HitboxBehavior = frame_module.HitboxBehavior;
pub const HitTest = frame_module.HitTest;
pub const PointerRecord = frame_module.PointerRecord;
pub const MouseListener = frame_module.MouseListener;
pub const CursorStyleRequest = frame_module.CursorStyleRequest;
pub const WindowControlHitbox = frame_module.WindowControlHitbox;
pub const WindowControlArea = frame_module.WindowControlArea;
pub const TooltipId = frame_module.TooltipId;
pub const TooltipBounds = frame_module.TooltipBounds;
pub const TooltipRequest = frame_module.TooltipRequest;
pub const AnyTooltip = frame_module.AnyTooltip;
pub const DragState = drag.DragState;
pub const DragValue = drag.DragValue;
pub const AnyDrag = drag.AnyDrag;
pub const DragPreview = drag.DragPreview;
pub const DragView = drag.DragView;
pub const DragLayer = drag.DragLayer;
pub const ExternalDragPayloadSource = drag.ExternalDragPayloadSource;
pub const DropListener = drag.DropListener;
pub const ClickState = clicks.ClickState;
pub const BackGestureListener = clicks.BackGestureListener;

/// Outside retains the last position, but never participates in hit testing.
pub const Pointer = union(enum) {
    inside: Point,
    outside: Point,

    pub fn position(self: Pointer) ?Point {
        return if (self == .inside) self.inside else null;
    }
    pub fn lastPosition(self: Pointer) Point {
        return switch (self) {
            inline else => |p| p,
        };
    }
    pub fn moveTo(self: *Pointer, p: Point) void {
        self.* = .{ .inside = p };
    }
    pub fn leave(self: *Pointer) bool {
        if (self.* == .outside) return false;
        const last = self.inside;
        self.* = .{ .outside = last };
        return true;
    }
    pub fn syncPosition(self: *Pointer, p: Point) void {
        switch (self.*) {
            inline else => |*pos| pos.* = p,
        }
    }
};

pub const LongPressTicket = struct {
    token: u64,
    touch_id: inputs.TouchId,
    deadline_ns: u64,
};

/// Six invalidating inputs within 100 ms sustain presentation for one second.
/// Only the six newest timestamps can affect the threshold. The ring avoids
/// allocating on input dispatch, even during very long pointer gestures.
pub const InputRateTracker = struct {
    const Instant = std.Io.Timestamp;
    const period = std.Io.Duration.fromMilliseconds(100);
    const sustain = std.Io.Duration.fromSeconds(1);
    timestamps: [6]Instant = undefined,
    count: usize = 0,
    cursor: usize = 0,
    sustain_until: ?Instant = null,

    pub fn recordInput(self: *InputRateTracker, at: Instant) void {
        self.timestamps[self.cursor] = at;
        self.cursor = (self.cursor + 1) % self.timestamps.len;
        self.count = @min(self.count + 1, self.timestamps.len);
        if (self.count == self.timestamps.len and
            self.timestamps[self.cursor].durationTo(at).nanoseconds <= period.nanoseconds)
            self.sustain_until = .fromNanoseconds(at.nanoseconds +| sustain.nanoseconds);
    }

    pub fn isHighRate(self: *const InputRateTracker, at: Instant) bool {
        return at.nanoseconds < (self.sustain_until orelse return false).nanoseconds;
    }
};

pub const WindowPointer = struct {
    allocator: Allocator,
    viewport_size: Size,
    content_mask: style.ContentMask(g.Pixels),
    hooks: Hooks,
    keyboard: ?*keyboard_module.WindowKeyboard = null,
    pointer: Pointer,
    hovered: bool,
    hover_round: usize = 1,
    active: bool,
    modifiers: Modifiers = .{},
    last_input_modality: keyboard_module.InputModality = .mouse,
    input_rate: InputRateTracker = .{},
    captured_hitbox: ?HitboxId = null,
    long_press_capture: ?EntityId = null,
    mouse_hit_test: HitTest = .{},
    frame: PointerRecord = .{},
    next_hitbox_id: HitboxId = .FIRST,
    next_tooltip_id: usize = 0,
    tooltip_bounds: ?TooltipBounds = null,
    tooltip_snapshot: frame_module.Tooltips = .{},
    drag_preview: ?DragPreview = null,
    local_drag: DragState = .{},
    touch_gestures: gestures.TouchGestureRecognizer,
    touch_prediction_enabled: bool = true,
    long_press_timer: ?LongPressTicket = null,
    timer_counter: u64 = 0,
    momentum_requested: bool = false,
    propagating: bool = true,
    default_prevented: bool = false,
    prompt_active: bool = false,

    pub const Hooks = struct {
        context: ?*anyopaque = null,
        window_id: WindowId = @fromBackingInt(0),
        /// All windows in the same app should share a drag state. For one
        /// window the embedded state is sufficient.
        drag_state: ?*DragState = null,
        now_ns: *const fn (?*anyopaque) u64,
        initial_position: Point = .{},
        mouse_position: ?*const fn (?*anyopaque) Point = null,
        initially_hovered: bool = true,
        initially_active: bool = true,
        /// Web windows also set the page cursor while active off canvas.
        web: bool = @import("builtin").target.cpu.arch.isWasm(),
        tuning: gestures.GestureTuning = .{},
        refresh: ?*const fn (?*anyopaque) void = null,
        draw_if_dirty: ?*const fn (?*anyopaque) void = null,
        activate: ?*const fn (?*anyopaque) void = null,
        set_cursor_style: ?*const fn (?*anyopaque, CursorStyle) void = null,
        can_start_external_drag: ?*const fn (?*anyopaque) bool = null,
        start_external_drag: ?*const fn (?*anyopaque, *const inputs.ExternalDragPayload) bool = null,
        long_press_timer_changed: ?*const fn (?*anyopaque, ?LongPressTicket) void = null,
        request_next_frame: ?*const fn (?*anyopaque) void = null,
        /// Separate inspector receiver for a pinned window with platform hooks.
        /// Standalone pointer clients default to the ordinary hook context.
        inspector_context: ?*anyopaque = null,
        inspector_picking: ?*const fn (?*anyopaque) bool = null,
        inspect_mouse: ?*const fn (?*anyopaque, MouseEvent, *WindowPointer) void = null,
        /// Optional invalidation accounting shared with keyboard events.
        update_count: ?*const fn (?*anyopaque) u64 = null,
        record_input: ?*const fn (?*anyopaque, u64) void = null,
    };

    pub fn init(allocator: Allocator, viewport: Size, hooks: Hooks) WindowPointer {
        return .{
            .allocator = allocator,
            .viewport_size = viewport,
            .content_mask = .{ .bounds = .init(.{}, viewport) },
            .hooks = hooks,
            .pointer = if (hooks.initially_hovered) .{ .inside = hooks.initial_position } else .{ .outside = hooks.initial_position },
            .hovered = hooks.initially_hovered,
            .active = hooks.initially_active,
            .touch_gestures = .init(hooks.tuning),
        };
    }

    pub fn deinit(self: *WindowPointer) void {
        self.cancelLongPress();
        _ = self.dragState().endPlatformDrag(self.hooks.window_id);
        self.local_drag.deinit();
        self.clearOverlay();
        self.mouse_hit_test.deinit(self.allocator);
        self.frame.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn refresh(self: *WindowPointer) void {
        if (self.hooks.refresh) |call| call(self.hooks.context);
    }

    pub fn setHovered(self: *WindowPointer, hovered: bool) void {
        self.hovered = hovered;
        // Enter can arrive with no following move. Leave remains the job
        // of mouse_exited so listeners still see the last hover chain.
        if (hovered) {
            const position = if (self.hooks.mouse_position) |get| get(self.hooks.context) else self.mousePosition();
            self.pointer.moveTo(position);
        }
        self.refresh();
    }

    pub fn boundsChanged(self: *WindowPointer, viewport: Size, position: Point) void {
        self.viewport_size = viewport;
        self.pointer.syncPosition(position);
        self.refresh();
    }

    pub fn mousePosition(self: *const WindowPointer) Point {
        return self.pointer.lastPosition();
    }
    pub fn capturePointer(self: *WindowPointer, id: HitboxId) void {
        self.captured_hitbox = id;
    }
    pub fn releasePointer(self: *WindowPointer) void {
        self.captured_hitbox = null;
    }
    pub fn capturedHitbox(self: *const WindowPointer) ?HitboxId {
        return self.captured_hitbox;
    }
    pub fn captureLongPress(self: *WindowPointer, id: EntityId) void {
        self.long_press_capture = id;
    }
    pub fn hasLongPressCapture(self: *const WindowPointer, id: EntityId) bool {
        return (self.long_press_capture orelse return false).eql(id);
    }

    pub fn lastInputWasKeyboard(self: *const WindowPointer) bool {
        return if (self.keyboard) |kb| kb.lastInputWasKeyboard() else self.last_input_modality == .keyboard;
    }
    pub fn lastInputWasTouch(self: *const WindowPointer) bool {
        return if (self.keyboard) |kb| kb.lastInputWasTouch() else self.last_input_modality == .touch;
    }

    pub fn isPropagating(self: *const WindowPointer) bool {
        return self.propagating;
    }
    pub fn propagate(self: *WindowPointer) void {
        self.propagating = true;
    }
    pub fn stopPropagation(self: *WindowPointer) void {
        self.propagating = false;
    }
    pub fn preventDefault(self: *WindowPointer) void {
        self.default_prevented = true;
        if (self.keyboard) |kb| kb.preventDefault();
    }
    pub fn defaultPrevented(self: *const WindowPointer) bool {
        return self.default_prevented;
    }

    fn clearOverlay(self: *WindowPointer) void {
        self.tooltip_snapshot.deinit();
        self.tooltip_bounds = null;
        if (self.drag_preview) |*preview| preview.deinit();
        self.drag_preview = null;
    }

    pub fn beginFrame(self: *WindowPointer) void {
        self.clearOverlay();
        self.frame.clear();
        self.content_mask = .{ .bounds = .init(.{}, self.viewport_size) };
    }

    pub fn replayPrepaint(self: *WindowPointer, record: *const PointerRecord) !void {
        try self.frame.replayPrepaint(self.allocator, record, .{});
    }

    pub fn replayPaint(self: *WindowPointer, record: *const PointerRecord) !void {
        try self.frame.replayPaint(self.allocator, record, .{});
    }

    pub fn finishPrepaint(self: *WindowPointer) !void {
        try self.frame.prepareNativeViewHitboxes(self.allocator);
        try self.pointerHitTest();
    }

    pub fn finishFrame(self: *WindowPointer) !void {
        try self.pointerHitTest();
        self.frame.reconcileHover(self);
        self.resetCursorStyle();
    }

    pub fn reconcileNativeViewHitboxes(self: *WindowPointer, kept: []const HitboxId) !bool {
        if (!self.frame.reconcileNativeViewHitboxes(kept)) return false;
        try self.pointerHitTest();
        return true;
    }

    pub fn insertHitbox(self: *WindowPointer, bounds: Rect, behavior: HitboxBehavior) !Hitbox {
        const box = Hitbox{ .id = self.next_hitbox_id, .bounds = bounds, .behavior = behavior, .content_mask = self.content_mask };
        try self.recordHitbox(box);
        return box;
    }

    /// Append an immutable hitbox from another frame producer in the same
    /// window. Producers share one hitbox ID namespace.
    pub fn recordHitbox(self: *WindowPointer, hitbox: Hitbox) !void {
        try self.frame.hitboxes.append(self.allocator, hitbox);
        if (hitbox.id.value >= self.next_hitbox_id.value) self.next_hitbox_id = hitbox.id.next();
    }

    /// Borrow the ordered prepaint records until the next frame mutation.
    pub fn recordedHitboxes(self: *const WindowPointer) []const Hitbox {
        return self.frame.hitboxes.items;
    }

    /// Caller owns the result. The current pointer and focus are unchanged.
    pub fn hitTest(self: *const WindowPointer, a: Allocator, position: Point) !HitTest {
        var result: HitTest = .{};
        errdefer result.deinit(a);
        try result.update(a, self.frame.hitboxes.items, position);
        return result;
    }
    pub fn pointerHitTest(self: *WindowPointer) !void {
        return self.mouse_hit_test.update(self.allocator, self.frame.hitboxes.items, self.pointer.position());
    }
    pub fn isHoveredAt(self: *const WindowPointer, id: HitboxId, position: Point) bool {
        return self.frame.isHoveredAt(id, position);
    }

    pub fn onMouseEvent(self: *WindowPointer, listener: MouseListener) !void {
        try self.frame.pushListener(self.allocator, null, listener);
    }
    pub fn onElementMouseEvent(self: *WindowPointer, hitbox: Hitbox, listener: MouseListener) !void {
        try self.frame.pushListener(self.allocator, hitbox, listener);
    }

    pub fn insertWindowControlHitbox(self: *WindowPointer, area: WindowControlArea, id: HitboxId) !void {
        try self.frame.controls.append(self.allocator, .{ .area = area, .hitbox_id = id });
    }

    /// A native control query can precede its mouse move. Use the position
    /// supplied by the platform, independent of the current pointer.
    pub fn hitTestWindowControl(self: *const WindowPointer, position: Point) !?WindowControlArea {
        if (self.frame.controls.items.len == 0) return null;
        var hits = try self.hitTest(self.allocator, position);
        defer hits.deinit(self.allocator);
        for (self.frame.controls.items) |entry| if (hits.contains(entry.hitbox_id)) return entry.area;
        return null;
    }

    pub fn setCursorStyle(self: *WindowPointer, cursor: CursorStyle, hitbox: Hitbox) !void {
        try self.frame.cursors.append(self.allocator, .{ .hitbox_id = hitbox.id, .style = cursor });
    }
    pub fn setWindowCursorStyle(self: *WindowPointer, cursor: CursorStyle) !void {
        try self.frame.cursors.append(self.allocator, .{ .hitbox_id = null, .style = cursor });
    }

    pub fn cursorStyle(self: *const WindowPointer) ?CursorStyle {
        var current: ?CursorStyle = null;
        var i = self.frame.cursors.items.len;
        while (i != 0) {
            i -= 1;
            const request = self.frame.cursors.items[i];
            const id = request.hitbox_id orelse return request.style;
            if (current == null and id.isHoveredIgnoringLastInput(self)) current = request.style;
        }
        return current;
    }

    pub fn resetCursorStyle(self: *WindowPointer) void {
        if (!self.hovered and !(self.hooks.web and self.active)) return;
        const set = self.hooks.set_cursor_style orelse return;
        const cursor = self.dragState().activeDragCursorStyle() orelse self.cursorStyle() orelse .arrow;
        set(self.hooks.context, cursor);
    }

    pub fn setTooltip(self: *WindowPointer, tooltip: AnyTooltip) !TooltipId {
        const id: TooltipId = @fromBackingInt(self.next_tooltip_id);
        try self.frame.pushTooltip(self.allocator, .{ .id = id, .tooltip = tooltip });
        self.next_tooltip_id +%= 1;
        return id;
    }

    /// Prompts take precedence over drags, which in turn displace tooltips.
    pub fn prepaintOverlay(self: *WindowPointer) void {
        self.clearOverlay();
        if (self.prompt_active) return;
        self.drag_preview = self.dragState().prepaintDragPreview(self);
        if (self.drag_preview != null) return;
        var snapshot = self.frame.tooltips.snapshot();
        defer snapshot.deinit();
        const requests = snapshot.items();
        var i = requests.len;
        while (i != 0) {
            i -= 1;
            const request = requests[i].value;
            const tip = request.tooltip;
            const size = if (tip.layout) |layout| layout(tip.context, self) else tip.size;
            const bounds = AnyTooltip.place(tip.mouse_position, size, self.viewport_size);
            if (!tip.check_visible_and_update(tip.context, bounds, self)) continue;
            if (tip.prepaint) |prepaint| prepaint(tip.context, bounds, self);
            self.tooltip_bounds = .{ .id = request.id, .bounds = bounds };
            self.tooltip_snapshot = snapshot.snapshot();
            return;
        }
    }

    pub fn paintOverlay(self: *WindowPointer) void {
        if (self.drag_preview) |preview| {
            var retained = preview.value.clone();
            defer retained.deinit();
            preview.paint(self);
            return;
        }
        const bounds = self.tooltip_bounds orelse return;
        var snapshot = self.tooltip_snapshot.snapshot();
        defer snapshot.deinit();
        for (snapshot.items()) |entry| {
            if (entry.value.id != bounds.id) continue;
            const tip = entry.value.tooltip;
            if (tip.paint) |paint| paint(tip.context, bounds.bounds, self);
            return;
        }
    }

    pub fn dragState(self: *WindowPointer) *DragState {
        return self.hooks.drag_state orelse &self.local_drag;
    }
    pub fn startLocalDrag(self: *WindowPointer, value: AnyDrag) void {
        self.dragState().startLocalDrag(value);
    }
    pub fn hasActiveDrag(self: *WindowPointer) bool {
        return self.dragState().hasActiveDrag();
    }
    pub fn activeDragValue(self: *WindowPointer) ?DragValue {
        return self.dragState().activeDragValue();
    }
    pub fn setActiveDragCursorStyle(self: *WindowPointer, cursor: CursorStyle) bool {
        return self.dragState().setActiveDragCursorStyle(cursor, self);
    }
    pub fn stopActiveDrag(self: *WindowPointer) bool {
        return self.dragState().stopActiveDrag(self);
    }

    fn now(self: *const WindowPointer) u64 {
        return self.hooks.now_ns(self.hooks.context);
    }

    /// Read the monotonic clock used for pointer and gesture timestamps.
    pub fn instant(self: *const WindowPointer) gestures.Instant {
        return .fromNanoseconds(self.now());
    }

    fn trackInput(self: *WindowPointer, input: *const PlatformInput) void {
        const previous = self.last_input_modality;
        switch (input.*) {
            .key_down => self.last_input_modality = .keyboard,
            .mouse_down, .mouse_up, .mouse_move, .pinch => self.last_input_modality = .mouse,
            .file_drop => |drop| switch (drop) {
                .entered, .pending, .submit => self.last_input_modality = .mouse,
                else => {},
            },
            .touch => self.last_input_modality = .touch,
            else => {},
        }
        if (previous != self.last_input_modality) self.refresh();
        switch (input.*) {
            inline .mouse_move, .mouse_down, .mouse_up, .mouse_exited, .scroll, .pinch, .modifiers_changed => |event| self.modifiers = event.modifiers,
            else => {},
        }
    }

    pub fn dispatchMouseMove(self: *WindowPointer, position: Point) !void {
        _ = try self.dispatchEvent(&.{ .mouse_move = .{ .position = position, .modifiers = self.modifiers } });
    }

    /// Main event entry point. A keyboard attached to this window sees every
    /// input, including touch and file drags, before gesture synthesis.
    pub fn dispatchEvent(self: *WindowPointer, input: *const PlatformInput) !DispatchEventResult {
        const ctx = self.hooks.context;
        defer {
            self.hover_round +%= 1;
            self.frame.reconcileHover(self);
        }
        const before = if (self.hooks.update_count) |count| count(ctx) else 0;
        defer if (self.hooks.update_count) |count| {
            if (count(ctx) > before) {
                if (self.hooks.record_input) |record| record(ctx, self.now());
            }
        };
        self.default_prevented = false;
        self.propagate();
        if (self.keyboard) |kb| {
            const result = try kb.dispatchEvent(input);
            self.last_input_modality = kb.last_input_modality;
            self.modifiers = kb.modifiers;
            self.active = kb.active;
            if (input.keyboardEvent() != null) {
                self.default_prevented = result.default_prevented;
                self.propagating = result.propagate;
                return result;
            }
        } else self.trackInput(input);

        var left = false;
        var translated: PlatformInput = undefined;
        var event = input;
        switch (input.*) {
            inline .mouse_move, .mouse_down, .mouse_up, .scroll, .pinch => |e| self.pointer.moveTo(e.position),
            .mouse_exited => left = true,
            .file_drop => |drop| switch (drop) {
                .entered, .pending => {
                    const pos = if (drop == .entered) drop.entered.position else drop.pending.position;
                    self.pointer.moveTo(pos);
                    if (drop == .entered) {
                        try self.dragState().enterPlatformFileDrag(self.allocator, self.hooks.window_id, pos, drop.entered.paths);
                    }
                    translated = .{ .mouse_move = .{ .position = pos, .pressed_button = .left } };
                    event = &translated;
                },
                .submit => |submit| {
                    if (self.hooks.activate) |activate| activate(ctx);
                    self.pointer.moveTo(submit.position);
                    translated = .{ .mouse_up = .{ .position = submit.position, .button = .left, .click_count = 1 } };
                    event = &translated;
                },
                .exited => {
                    left = true;
                    self.dragState().exitPlatformFileDrag(self.hooks.window_id);
                    self.refresh();
                },
                .ended => {
                    _ = self.dragState().endPlatformDrag(self.hooks.window_id);
                    self.refresh();
                },
            },
            .long_press => |e| {
                self.pointer.moveTo(if (e.phase == .started) e.start_position else e.position);
                if (e.phase == .started) self.long_press_capture = null;
            },
            inline .touch_drag, .back_gesture => |e| self.pointer.moveTo(e.start_position),
            else => {},
        }
        if (event.mouseEvent()) |mouse| {
            try self.dispatchMouseEvent(mouse);
        } else if (event.touchEvent()) |touch| {
            try self.dispatchTouchEvent(touch);
        }
        // Exit callbacks still see the old hover chain.
        if (left and self.pointer.leave()) {
            self.mouse_hit_test.clear();
            self.refresh();
        }
        if (event.* == .long_press) self.finishLongPress(event.long_press.phase);
        // The final move reaches local listeners before the OS owns the drag.
        if (event.* == .mouse_move and event.mouse_move.dragging() and
            !Rect.init(.{}, self.viewport_size).contains(event.mouse_move.position))
        {
            if (self.hooks.can_start_external_drag) |can| {
                if (can(ctx)) try self.dragState().promoteActiveDrag(self);
            }
        }
        return .{ .propagate = self.propagating, .default_prevented = self.default_prevented };
    }

    fn dispatchMouseEvent(self: *WindowPointer, event: MouseEvent) !void {
        try self.pointerHitTest();
        if (self.hooks.inspector_picking) |picking| {
            const context = self.hooks.inspector_context orelse self.hooks.context;
            if (picking(context)) {
                self.resetCursorStyle();
                if (self.hooks.inspect_mouse) |inspect| inspect(context, event, self);
                return;
            }
        }
        self.frame.dispatch(event, .capture, self);
        if (self.isPropagating()) self.frame.dispatch(event, .bubble, self);
        if (event == .mouse_up) {
            self.dragState().finishMouseDrag(self);
            self.releasePointer();
        } else if (event == .mouse_move and self.hasActiveDrag()) self.refresh();
        self.resetCursorStyle();
    }

    pub fn touchPredictionEnabled(self: *const WindowPointer) bool {
        return self.touch_prediction_enabled;
    }
    pub fn setTouchPredictionEnabled(self: *WindowPointer, enabled: bool) void {
        self.touch_prediction_enabled = enabled;
    }

    fn dispatchTouchEvent(self: *WindowPointer, raw: *const inputs.TouchEvent) !void {
        var touch = raw.*;
        if (!self.touch_prediction_enabled) touch.predicted_position = null;
        const batch = self.touch_gestures.handleEventAt(&touch, self.instant());
        if (touch.phase == .started) {
            if (self.touch_gestures.offerTouchDrag(touch.id)) |offer| try self.dispatchRecognizedTouchGesture(offer);
            if (self.touch_gestures.pendingLongPressAt(self.instant()) != null) self.long_press_capture = null;
        }
        var tapped = false;
        for (batch.slice()) |gesture| {
            tapped = tapped or gesture == .tap;
            try self.dispatchRecognizedTouchGesture(gesture);
        }
        if (touch.phase == .started) {
            self.scheduleLongPress();
        } else if (self.touch_gestures.pendingLongPressAt(self.instant()) == null) self.cancelLongPress();
        // The platform queries focus and the text handler before returning
        // from a user gesture, e.g. when deciding to show a soft keyboard.
        if (tapped) {
            if (self.hooks.draw_if_dirty) |draw| draw(self.hooks.context);
        }
        self.scheduleMomentum();
    }

    fn finishLongPress(self: *WindowPointer, phase: inputs.TouchPhase) void {
        if (phase == .ended or phase == .cancelled or (phase == .started and !self.default_prevented))
            self.long_press_capture = null;
    }

    fn dispatchRecognizedTouchGesture(self: *WindowPointer, gesture: gestures.RecognizedTouchGesture) !void {
        defer {
            _ = self.pointer.leave();
            self.mouse_hit_test.clear();
        }
        self.propagate();
        switch (gesture) {
            .scroll => |scroll| {
                self.pointer.moveTo(scroll.position);
                try self.dispatchMouseEvent(.{ .scroll = &scroll });
            },
            .tap => |tap| {
                self.pointer.moveTo(tap.up.position);
                try self.dispatchMouseEvent(.{ .mouse_down = &tap.down });
                self.propagate();
                try self.dispatchMouseEvent(.{ .mouse_up = &tap.up });
            },
            .touch_drag => |event| {
                self.pointer.moveTo(event.start_position);
                self.default_prevented = false;
                try self.dispatchMouseEvent(.{ .touch_drag = &event });
                if (event.phase == .started) self.touch_gestures.resolveTouchDrag(self.default_prevented);
            },
            .long_press => |event| {
                self.pointer.moveTo(if (event.phase == .started) event.start_position else event.position);
                self.default_prevented = false;
                try self.dispatchMouseEvent(.{ .long_press = &event });
                if (event.phase == .started) self.touch_gestures.resolveLongPress(self.default_prevented);
                self.finishLongPress(event.phase);
            },
        }
    }

    fn timerChanged(self: *const WindowPointer) void {
        if (self.hooks.long_press_timer_changed) |notify| notify(self.hooks.context, self.long_press_timer);
    }
    fn cancelLongPress(self: *WindowPointer) void {
        if (self.long_press_timer == null) return;
        self.long_press_timer = null;
        self.timerChanged();
    }
    fn scheduleLongPress(self: *WindowPointer) void {
        self.cancelLongPress();
        const now_ns = self.now();
        const pending = self.touch_gestures.pendingLongPressAt(.fromNanoseconds(now_ns)) orelse return;
        self.timer_counter +%= 1;
        self.long_press_timer = .{
            .token = self.timer_counter,
            .touch_id = pending.id,
            .deadline_ns = now_ns +| (std.math.cast(u64, pending.duration.nanoseconds) orelse std.math.maxInt(u64)),
        };
        self.timerChanged();
    }

    /// Tokens distinguish successive contacts even if the OS reuses an ID.
    pub fn longPressTimerFired(self: *WindowPointer, token: u64) !bool {
        const ticket = self.long_press_timer orelse return false;
        if (ticket.token != token) return false;
        if (self.now() < ticket.deadline_ns) {
            self.timerChanged();
            return false;
        }
        self.cancelLongPress();
        const gesture = self.touch_gestures.offerLongPress(ticket.touch_id) orelse return false;
        try self.dispatchRecognizedTouchGesture(gesture);
        return true;
    }

    pub fn pollLongPress(self: *WindowPointer) !bool {
        const ticket = self.long_press_timer orelse return false;
        if (self.now() < ticket.deadline_ns) return false;
        return self.longPressTimerFired(ticket.token);
    }

    fn scheduleMomentum(self: *WindowPointer) void {
        if (self.momentum_requested or !self.touch_gestures.hasMomentum()) return;
        self.momentum_requested = true;
        if (self.hooks.request_next_frame) |schedule| schedule(self.hooks.context);
    }

    /// Deliver a scheduled frame. Returns whether the recognizer still needs
    /// momentum frames. Additional requests are coalesced until this call.
    pub fn tickMomentum(self: *WindowPointer) !bool {
        self.momentum_requested = false;
        if (self.touch_gestures.tickMomentumAt(self.instant())) |gesture|
            try self.dispatchRecognizedTouchGesture(gesture);
        self.scheduleMomentum();
        return self.momentum_requested;
    }
};

test {
    _ = frame_module;
    _ = @import("window_pointer/tests.zig");
}

test "pointer input rate matches a sliding 100 ms window through bursts and pauses" {
    var prng = std.Random.DefaultPrng.init(0x6075);
    var tracker: InputRateTracker = .{};
    var history: [2000]std.Io.Timestamp = undefined;
    var start: usize = 0;
    var active_until = std.Io.Timestamp.zero;
    var now = std.Io.Timestamp.zero;
    for (&history, 0..) |*event, index| {
        const gap = if (index % 37 == 0) 1100 else prng.random().intRangeAtMost(i64, 0, 40);
        now = now.addDuration(.fromMilliseconds(gap));
        try std.testing.expectEqual(now.nanoseconds < active_until.nanoseconds, tracker.isHighRate(now));
        event.* = now;
        while (history[start].durationTo(now).nanoseconds > 100 * std.time.ns_per_ms) start += 1;
        if (index + 1 - start >= 6) active_until = now.addDuration(.fromSeconds(1));
        tracker.recordInput(now);
        try std.testing.expectEqual(now.nanoseconds < active_until.nanoseconds, tracker.isHighRate(now));
    }
}
