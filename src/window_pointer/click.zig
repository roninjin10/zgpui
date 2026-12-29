//! Stateful click and drag initiation from elements/interactivity.rs in
//! zed-industries/gpui at 8033604e6b36.
const std = @import("std");
const input = @import("../interactive.zig");
const dispatch = @import("../key_dispatch.zig");
const focus = @import("../focus.zig");
const keys = @import("../window_keyboard.zig");
const window_pointer = @import("../window_pointer.zig");
const WindowPointer = window_pointer.WindowPointer;
const Hitbox = window_pointer.Hitbox;
const Phase = dispatch.DispatchPhase;
const MouseListener = window_pointer.MouseListener;
const AnyDrag = window_pointer.AnyDrag;
const g = @import("../geometry.zig");
const Point = g.Point(g.Pixels);

/// An interactive element retains this state across draws. The state and
/// its callback contexts must outlive registered mouse and key listeners.
/// Each callback can fan out to multiple listeners on the element.
pub const ClickState = struct {
    context: ?*anyopaque = null,
    on_click: ?Click = null,
    on_aux_click: ?Click = null,
    /// Return an owned drag including its preview and optional payload source.
    /// The offset is the current pointer relative to the hitbox origin.
    on_drag: ?*const fn (?*anyopaque, Point, *WindowPointer) ?AnyDrag = null,
    drag_cursor_style: ?@import("../style.zig").CursorStyle = null,
    pending_mouse_down: ?input.MouseDownEvent = null,
    captured_mouse_down: ?input.MouseDownEvent = null,
    pending_keyboard_down: ?focus.FocusGeneration = null,

    const Click = *const fn (?*anyopaque, input.ClickEvent, *WindowPointer) void;
    pub const drag_threshold: f64 = 2;

    pub fn mouseListener(self: *ClickState) MouseListener {
        return .{ .context = self, .call = mouse };
    }

    pub fn clear(self: *ClickState) void {
        self.pending_mouse_down = null;
        self.captured_mouse_down = null;
        self.pending_keyboard_down = null;
    }

    fn mouse(ctx: ?*anyopaque, event: input.MouseEvent, phase: Phase, hitbox: ?Hitbox, window: *WindowPointer) void {
        const self: *ClickState = @ptrCast(@alignCast(ctx.?));
        self.handleMouseEvent(event, phase, hitbox.?, window);
    }

    pub fn handleMouseEvent(self: *ClickState, event: input.MouseEvent, phase: Phase, hitbox: Hitbox, window: *WindowPointer) void {
        switch (event) {
            .mouse_down => |down| {
                if (phase != .bubble or (down.button != .left and self.on_aux_click == null)) return;
                if (!hitbox.isHovered(window)) return;
                self.pending_mouse_down = down.*;
                window.refresh();
            },
            .mouse_move => |move| {
                if (phase != .bubble) return;
                const start = self.on_drag orelse return;
                const down = self.pending_mouse_down orelse return;
                if (down.button != .left or window.hasActiveDrag()) return;
                if (move.position.sub(down.position).magnitude() <= drag_threshold) return;
                const offset = move.position.sub(hitbox.bounds.origin);
                var active = start(self.context, offset, window) orelse return;
                active.cursor_offset = offset;
                if (self.drag_cursor_style) |cursor| active.cursor_style = cursor;
                window.startLocalDrag(active);
                self.pending_mouse_down = null;
                window.refresh();
                window.stopPropagation();
            },
            .mouse_up => |up| switch (phase) {
                // Clear in capture even if a child consumes the bubble event.
                .capture => {
                    self.captured_mouse_down = null;
                    const down = self.pending_mouse_down orelse return;
                    self.pending_mouse_down = null;
                    if (hitbox.isHovered(window)) self.captured_mouse_down = down;
                    window.refresh();
                },
                .bubble => {
                    const down = self.captured_mouse_down orelse return;
                    self.captured_mouse_down = null;
                    const callback = if (down.button == .left) self.on_click else self.on_aux_click;
                    if (callback) |call| call(self.context, .{ .mouse = .{ .down = down, .up = up.* } }, window);
                },
            },
            else => {},
        }
    }

    /// Register on the currently active dispatch node while focused. A
    /// repeated keydown cannot start activation after focus has changed.
    pub fn listenForKeyboardClicks(self: *ClickState, window: *WindowPointer, hitbox: Hitbox) !void {
        const keyboard = window.keyboard orelse return error.MissingKeyboard;
        const registration = try window.allocator.create(KeyRegistration);
        errdefer window.allocator.destroy(registration);
        registration.* = .{ .allocator = window.allocator, .state = self, .window = window, .hitbox = hitbox, .keyboard = keyboard };
        try keyboard.tree.onKeyEvent(.{ .context = registration, .call = KeyRegistration.call, .release = KeyRegistration.release });
    }

    const KeyRegistration = struct {
        allocator: std.mem.Allocator,
        state: *ClickState,
        window: *WindowPointer,
        keyboard: *keys.WindowKeyboard,
        hitbox: Hitbox,

        fn call(ctx: ?*anyopaque, event: input.KeyEvent, phase: Phase, propagation: *dispatch.Propagation) void {
            const r: *@This() = @ptrCast(@alignCast(ctx.?));
            if (phase != .bubble or r.keyboard.default_prevented) return;
            r.window.propagating = propagation.active;
            r.state.handleKeyEvent(event, r.keyboard.focus.focusGeneration(), r.hitbox, r.window);
            propagation.active = r.window.propagating;
        }

        fn release(ctx: ?*anyopaque) void {
            const r: *@This() = @ptrCast(@alignCast(ctx.?));
            r.allocator.destroy(r);
        }
    };

    /// Handle an unconsumed bubble event from a focused element. Comparing
    /// generations also detects focus leaving and returning to the same node.
    pub fn handleKeyEvent(self: *ClickState, event: input.KeyEvent, generation: focus.FocusGeneration, hitbox: Hitbox, window: *WindowPointer) void {
        const stroke = switch (event) {
            .key_down => |down| down.keystroke,
            .key_up => |up| up.keystroke,
            .modifiers_changed => return,
        };
        const button: ?input.KeyboardButton = if (stroke.modifiers.modified()) null else if (std.mem.eql(u8, stroke.key, "enter")) .enter else if (std.mem.eql(u8, stroke.key, "space")) .space else null;
        if (event == .key_down) {
            if (button != null and event.key_down.is_held) return;
            self.pending_keyboard_down = if (button != null) generation else null;
            return;
        }
        const pending = self.pending_keyboard_down;
        self.pending_keyboard_down = null;
        if (pending != generation or button == null) return;
        if (self.on_click) |call| call(self.context, .{ .keyboard = .{ .button = button.?, .bounds = hitbox.bounds } }, window);
    }
};

/// The innermost listener at the initial position claims all back phases.
pub const BackGestureListener = struct {
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque, *const input.BackGestureEvent, *WindowPointer) void,

    pub fn mouseListener(self: *BackGestureListener) MouseListener {
        return .{ .context = self, .call = mouse };
    }

    fn mouse(ctx: ?*anyopaque, event: input.MouseEvent, phase: Phase, hitbox: ?Hitbox, window: *WindowPointer) void {
        if (phase != .bubble or event != .back_gesture or !hitbox.?.isHovered(window)) return;
        const self: *BackGestureListener = @ptrCast(@alignCast(ctx.?));
        self.call(self.context, event.back_gesture, window);
        window.preventDefault();
        window.stopPropagation();
    }
};
