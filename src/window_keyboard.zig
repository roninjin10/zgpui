//! Window keyboard processing from GPUI's window.rs at 8033604e6b36.
//!
//! Keep the tree, focus state and hook context alive for the window lifetime.
//! Once the keyboard has a stable address call connectFocus, then dispatchEvent
//! for each platform input. The host should forward propagating real key events
//! to the platform as usual. Synthetic keystrokes and replay handle text here.
//!
//! Deliver timerFired on the UI thread with the token supplied to timer_changed,
//! or call pollTimeout in the event loop. A null ticket cancels the timer. Drain
//! flushDeferred after each outer App update. Destroy the keyboard before its
//! host, dispatch tree or focus state. All hook arguments are borrowed.
//! Install WindowTextInput to use a platform text handler, or supply the
//! text callbacks directly. Set tree.global_action to app.globalActionListener()
//! and query app.global_actions.has(definition) from has_global_listener.
const std = @import("std");
const Allocator = std.mem.Allocator;
const keys = @import("keystroke.zig");
const events = @import("interactive.zig");
const dispatch = @import("key_dispatch.zig");
const focus_module = @import("focus.zig");
const actions = @import("action.zig");
const keymap = @import("keymap.zig");
const subscriptions = @import("subscription.zig");
const EntityId = @import("entity.zig").EntityId;
const Action = actions.Action;
const KeyBinding = keymap.KeyBinding;
const KeyContext = keymap.KeyContext;
const Keystroke = keys.Keystroke;
const Modifiers = keys.Modifiers;
const FocusId = focus_module.FocusId;
const FocusHandle = focus_module.FocusHandle;
const WindowFocus = focus_module.WindowFocus;
const DispatchNodeId = dispatch.DispatchNodeId;
const Propagation = dispatch.Propagation;
const Subscription = subscriptions.Subscription;

pub const WindowTextInput = @import("window_keyboard/text_input.zig").WindowTextInput;

pub const InputPreference = enum { character_input, key_bindings };
pub const InputModality = enum { mouse, keyboard, touch };
pub const CursorHideMode = enum {
    never,
    on_typing,
    on_typing_and_action,
    pub const default: CursorHideMode = .on_typing_and_action;
    pub fn hidesOnTyping(self: CursorHideMode) bool {
        return self != .never;
    }
};

pub const DispatchEventResult = struct {
    propagate: bool = true,
    default_prevented: bool = false,
};

pub const KeystrokeEvent = struct {
    keystroke: Keystroke,
    input_preference: InputPreference,
    action: ?Action = null,
    context_stack: []const KeyContext,
};

pub const pending_input_timeout_ns: u64 = std.time.ns_per_s;

/// Absolute deadlines use the same monotonic nanosecond clock as Hooks.now_ns.
pub const TimerTicket = struct {
    token: u64,
    deadline_ns: u64,
};

/// This snapshot remains queryable even after a chord advances.
pub const PendingInputTimeoutStatus = struct {
    duration_ns: u64 = pending_input_timeout_ns,
    remaining_ns: u64 = pending_input_timeout_ns,
    started_at_ns: ?u64,

    pub fn isPaused(self: PendingInputTimeoutStatus) bool {
        return self.started_at_ns == null;
    }
    pub fn remaining(self: PendingInputTimeoutStatus, now_ns: u64) u64 {
        const started = self.started_at_ns orelse return self.remaining_ns;
        return self.remaining_ns -| (now_ns -| started);
    }
};

/// The stroke slice is valid until the next keyboard or focus update.
pub const PendingInputStatus = struct {
    keystrokes: []const Keystroke,
    timeout: ?PendingInputTimeoutStatus,
};

const Timeout = struct {
    status: PendingInputTimeoutStatus,
    token: u64,
    pause_owner: ?EntityId = null,
    subscription: Subscription = .{},

    fn ticket(self: Timeout) ?TimerTicket {
        const start = self.status.started_at_ns orelse return null;
        return .{ .token = self.token, .deadline_ns = start +| self.status.remaining_ns };
    }
};

const Pending = struct {
    result: dispatch.DispatchResult,
    focus: ?FocusId,
    timeout: ?Timeout = null,

    fn deinit(self: *Pending) void {
        if (self.timeout) |*timeout| timeout.subscription.deinit();
        self.result.deinit();
        self.* = undefined;
    }
};

const DeferredAction = struct {
    focus: ?FocusId,
    action: Action,
    preceding_notifications: usize,
};

pub const PendingInputObserver = struct {
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque, *WindowKeyboard) bool,
    release: ?*const fn (?*anyopaque) void = null,

    pub fn deinit(self: *PendingInputObserver) void {
        if (self.release) |drop| drop(self.context);
    }

    fn visit(window: *WindowKeyboard, self: *PendingInputObserver) bool {
        return self.call(self.context, window);
    }
};

pub const WindowKeyboard = struct {
    allocator: Allocator,
    tree: *dispatch.DispatchTree,
    focus: *WindowFocus,
    hooks: Hooks,
    original_focus_hooks: ?WindowFocus.Hooks = null,
    active: bool = true,
    modifiers: Modifiers = .{},
    capslock: keys.Capslock = .{},
    last_input_modality: InputModality = .mouse,
    cursor_hide_mode: CursorHideMode = .default,
    default_prevented: bool = false,
    pending_modifier: events.ModifierState = .{},
    pending: ?Pending = null,
    next_ticket: u64 = 0,
    pending_observers: Observers,
    deferred_actions: std.Deque(DeferredAction) = .empty,
    deferred_notifications: usize = 0,
    draining: bool = false,

    const Observers = subscriptions.SingleSubscriberSet(PendingInputObserver);
    const EventHook = *const fn (?*anyopaque, KeystrokeEvent, *Propagation) void;

    /// Timer and wakeup hooks enqueue work and must not dispatch synchronously.
    /// A watch_release subscription must call ownerReleased when its owner dies.
    /// A host that already forwards release effects can omit watch_release.
    /// The App's global action phases run via DispatchTree.global_action.
    pub const Hooks = struct {
        context: ?*anyopaque = null,
        os: keys.OperatingSystem,
        now_ns: *const fn (?*anyopaque) u64,
        timer_changed: ?*const fn (?*anyopaque, ?TimerTicket) void = null,
        request_deferred: ?*const fn (?*anyopaque) void = null,
        watch_release: ?*const fn (?*anyopaque, EntityId) Allocator.Error!Subscription = null,
        draw_if_dirty: ?*const fn (?*anyopaque) void = null,
        /// A failed hosted draw leaves an unpublished tree. Stop before key matching.
        prepare_key: ?*const fn (?*anyopaque) anyerror!void = null,
        refresh: ?*const fn (?*anyopaque) void = null,
        hide_cursor_until_mouse_moves: ?*const fn (?*anyopaque) void = null,
        intercept: ?EventHook = null,
        observe: ?EventHook = null,
        has_global_listener: ?*const fn (?*anyopaque, *const actions.Definition) bool = null,
        /// When omitted, text callbacks use the main hook context.
        /// WindowTextInput.connect sets this to its stable address.
        text_input_context: ?*anyopaque = null,
        accepts_text_input: ?*const fn (?*anyopaque) bool = null,
        prefers_ime_for_printable_keys: ?*const fn (?*anyopaque) bool = null,
        /// Return true when a current text handler received the input.
        dispatch_input: ?*const fn (?*anyopaque, []const u8) Allocator.Error!bool = null,
    };

    pub fn init(allocator: Allocator, tree: *dispatch.DispatchTree, focus: *WindowFocus, hooks: Hooks) !WindowKeyboard {
        return .{ .allocator = allocator, .tree = tree, .focus = focus, .hooks = hooks, .pending_observers = try Observers.init(allocator) };
    }

    pub fn deinit(self: *WindowKeyboard) void {
        if (self.original_focus_hooks) |previous| self.focus.hooks = previous;
        if (self.takePending()) |pending| {
            var owned = pending;
            owned.deinit();
        }
        self.pending_observers.deinit();
        while (self.deferred_actions.popFront()) |entry| entry.action.deinit(self.allocator);
        self.deferred_actions.deinit(self.allocator);
        self.* = undefined;
    }

    /// Chain the window's existing focus hooks. This keyboard must keep its
    /// address from here until deinit. Install only one keyboard per window.
    pub fn connectFocus(self: *WindowKeyboard) void {
        if (self.original_focus_hooks != null) return;
        self.original_focus_hooks = self.focus.hooks;
        self.focus.hooks = .{
            .context = self,
            .clear_pending_keystrokes = FocusHooks.clear,
            .end_composition_before_focus = FocusHooks.end,
            .sync_native_view_focus = FocusHooks.sync,
            .refresh = FocusHooks.refresh,
        };
    }

    const FocusHooks = struct {
        fn window(ctx: ?*anyopaque) *WindowKeyboard {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn clear(ctx: ?*anyopaque) void {
            const keyboard = window(ctx);
            keyboard.clearPendingKeystrokes();
            const h = keyboard.original_focus_hooks.?;
            if (h.clear_pending_keystrokes) |call| call(h.context);
        }
        fn end(ctx: ?*anyopaque, id: FocusId) void {
            const h = window(ctx).original_focus_hooks.?;
            if (h.end_composition_before_focus) |call| call(h.context, id);
        }
        fn sync(ctx: ?*anyopaque, id: ?FocusId) void {
            const h = window(ctx).original_focus_hooks.?;
            if (h.sync_native_view_focus) |call| call(h.context, id);
        }
        fn refresh(ctx: ?*anyopaque) void {
            const h = window(ctx).original_focus_hooks.?;
            if (h.refresh) |call| call(h.context);
        }
    };

    pub fn setActive(self: *WindowKeyboard, active: bool, modifiers: Modifiers, capslock: keys.Capslock) void {
        self.active = active;
        self.modifiers = modifiers;
        self.capslock = capslock;
        self.pending_modifier.reset(modifiers);
        if (self.hooks.refresh) |call| call(self.hooks.context);
    }

    pub fn lastInputWasKeyboard(self: *const WindowKeyboard) bool {
        return self.last_input_modality == .keyboard;
    }
    pub fn lastInputWasTouch(self: *const WindowKeyboard) bool {
        return self.last_input_modality == .touch;
    }
    pub fn preventDefault(self: *WindowKeyboard) void {
        self.default_prevented = true;
    }

    fn changeModality(self: *WindowKeyboard, modality: InputModality) void {
        if (self.last_input_modality == modality) return;
        self.last_input_modality = modality;
        if (self.hooks.refresh) |call| call(self.hooks.context);
    }

    fn now(self: *const WindowKeyboard) u64 {
        return self.hooks.now_ns(self.hooks.context);
    }

    pub fn pendingInput(self: *const WindowKeyboard) ?PendingInputStatus {
        const pending = self.pending orelse return null;
        if (pending.focus != self.focus.current) return null;
        return .{
            .keystrokes = pending.result.pending,
            .timeout = if (pending.timeout) |t| t.status else null,
        };
    }

    pub fn pendingInputKeystrokes(self: *const WindowKeyboard) ?[]const Keystroke {
        return (self.pendingInput() orelse return null).keystrokes;
    }

    pub fn hasPendingKeystrokes(self: *const WindowKeyboard) bool {
        return self.pendingInput() != null;
    }

    pub fn observePendingInput(self: *WindowKeyboard, observer: PendingInputObserver) !Subscription {
        return self.pending_observers.insert(observer);
    }

    fn pendingChanged(self: *WindowKeyboard) void {
        self.pending_observers.retain(self, PendingInputObserver.visit) catch unreachable;
    }

    fn wake(self: *WindowKeyboard) void {
        if (self.hooks.request_deferred) |call| call(self.hooks.context);
    }

    fn deferPendingChanged(self: *WindowKeyboard) void {
        self.deferred_notifications += 1;
        self.wake();
    }

    pub fn timerTicket(self: *const WindowKeyboard) ?TimerTicket {
        const timeout = (self.pending orelse return null).timeout orelse return null;
        return timeout.ticket();
    }

    fn notifyTimer(self: *const WindowKeyboard) void {
        if (self.hooks.timer_changed) |call| call(self.hooks.context, self.timerTicket());
    }

    fn takePending(self: *WindowKeyboard) ?Pending {
        const owned = self.pending orelse return null;
        self.pending = null;
        if (owned.timeout) |timeout| if (!timeout.status.isPaused()) self.notifyTimer();
        return owned;
    }

    pub fn clearPendingKeystrokes(self: *WindowKeyboard) void {
        var owned = self.takePending() orelse return;
        owned.deinit();
        self.deferPendingChanged();
    }

    fn nextToken(self: *WindowKeyboard) u64 {
        self.next_ticket +%= 1;
        return self.next_ticket;
    }

    /// The event loop may deliver old timer callbacks after cancellation.
    /// A callback can only consume the current, running and expired ticket.
    pub fn timerFired(self: *WindowKeyboard, token: u64) !bool {
        const ticket = self.timerTicket() orelse return false;
        if (ticket.token != token) return false;
        if (self.now() < ticket.deadline_ns) {
            self.notifyTimer();
            return false;
        }
        // If preparing replay runs out of memory the input is still owned by
        // this keyboard. Ask the host for another chance to flush it.
        errdefer if (self.timerTicket()) |live| {
            if (live.token == token) self.notifyTimer();
        };
        try self.flushPendingInput();
        return true;
    }

    pub fn pollTimeout(self: *WindowKeyboard) !bool {
        const ticket = self.timerTicket() orelse return false;
        if (self.now() < ticket.deadline_ns) return false;
        return self.timerFired(ticket.token);
    }

    fn mayPause(self: *WindowKeyboard) bool {
        const status = self.pendingInput() orelse return false;
        const timeout = status.timeout orelse return false;
        return !timeout.isPaused();
    }

    /// Only the current pause owner can resume. The host either supplies a
    /// watch_release hook or forwards entity release effects to ownerReleased.
    pub fn setPendingInputTimeoutPaused(self: *WindowKeyboard, owner: EntityId, paused: bool) !bool {
        if (!paused) return self.resumeTimeout(owner);
        if (!self.mayPause()) return false;
        const subscription = if (self.hooks.watch_release) |watch| try watch(self.hooks.context, owner) else Subscription{};
        return self.pause(owner, subscription);
    }

    /// Direct integration with App.observeRelease. Keep the keyboard at a
    /// stable address until its release subscription has been cancelled.
    pub fn setPendingInputTimeoutPausedFor(self: *WindowKeyboard, owner: anytype, paused: bool, app: anytype) !bool {
        const id = owner.entityId();
        if (!paused) return self.resumeTimeout(id);
        if (!self.mayPause()) return false;
        const Release = struct {
            keyboard: *WindowKeyboard,
            id: EntityId,
            pub fn call(this: *@This(), _: *@TypeOf(owner.*).Value, _: @TypeOf(app)) void {
                _ = this.keyboard.ownerReleased(this.id);
            }
        };
        const subscription = try app.observeRelease(owner, Release{ .keyboard = self, .id = id });
        return self.pause(id, subscription);
    }

    fn pause(self: *WindowKeyboard, id: EntityId, subscription: Subscription) bool {
        if (!self.mayPause()) {
            var unused = subscription;
            unused.deinit();
            return false;
        }
        const timeout = &self.pending.?.timeout.?;
        timeout.status.remaining_ns = timeout.status.remaining(self.now());
        timeout.status.started_at_ns = null;
        timeout.pause_owner = id;
        timeout.subscription = subscription;
        self.notifyTimer();
        self.deferPendingChanged();
        return true;
    }

    fn resumeTimeout(self: *WindowKeyboard, id: EntityId) bool {
        if (self.pending == null or self.pending.?.timeout == null) return false;
        const timeout = &self.pending.?.timeout.?;
        const owner = timeout.pause_owner orelse return false;
        if (!owner.eql(id)) return false;
        var subscription = timeout.subscription.take();
        timeout.pause_owner = null;
        timeout.token = self.nextToken();
        timeout.status.started_at_ns = self.now();
        subscription.deinit();
        self.notifyTimer();
        self.deferPendingChanged();
        return true;
    }

    pub fn ownerReleased(self: *WindowKeyboard, id: EntityId) bool {
        return self.resumeTimeout(id);
    }

    fn targetFor(self: *const WindowKeyboard, id: ?FocusId) ?DispatchNodeId {
        if (id) |focus| if (self.tree.focusableNodeId(focus)) |node| return node;
        return self.tree.rootNodeId();
    }

    fn currentTarget(self: *const WindowKeyboard) ?DispatchNodeId {
        return self.targetFor(self.focus.current);
    }

    /// Snapshot the focused context. Release with freeContextStack.
    pub fn contextStack(self: *const WindowKeyboard, a: Allocator) ![]KeyContext {
        return self.contextFor(a, self.currentTarget());
    }

    fn contextFor(self: *const WindowKeyboard, a: Allocator, target: ?DispatchNodeId) ![]KeyContext {
        var path_buffer: dispatch.PathBuffer = .{};
        defer path_buffer.deinit(a);
        const path = try path_buffer.build(self.tree, a, target);
        var list: std.ArrayList(KeyContext) = .empty;
        errdefer {
            for (list.items) |*ctx| ctx.deinit(a);
            list.deinit(a);
        }
        for (path) |id| {
            if (self.tree.node(id).context) |ctx| {
                try list.ensureUnusedCapacity(a, 1);
                list.appendAssumeCapacity(try ctx.clone(a));
            }
        }
        return list.toOwnedSlice(a);
    }

    pub fn freeContextStack(a: Allocator, stack: []KeyContext) void {
        for (stack) |*ctx| ctx.deinit(a);
        a.free(stack);
    }

    /// An explicit input preference only takes effect when a text handler
    /// currently accepts input. Recheck after interceptors and replay.
    pub fn inputPreference(self: *const WindowKeyboard, event: events.KeyEvent) InputPreference {
        if (event == .key_down and event.key_down.prefer_character_input and self.acceptsTextInput()) return .character_input;
        return .key_bindings;
    }

    fn textContext(self: *const WindowKeyboard) ?*anyopaque {
        return self.hooks.text_input_context orelse self.hooks.context;
    }

    pub fn acceptsTextInput(self: *const WindowKeyboard) bool {
        const accepts = self.hooks.accepts_text_input orelse return false;
        return accepts(self.textContext());
    }

    pub fn queryPrefersImeForPrintableKeys(self: *const WindowKeyboard) bool {
        if (self.hasPendingKeystrokes()) return false;
        const prefers = self.hooks.prefers_ime_for_printable_keys orelse return false;
        return prefers(self.textContext());
    }

    /// Give complete shortcuts priority over the IME. A stale platform input
    /// handler must never commit into a field that no longer has focus.
    pub fn queryPrefersImeForKeystroke(self: *const WindowKeyboard, installed_focus: ?FocusId, stroke: Keystroke) !bool {
        if (!self.queryPrefersImeForPrintableKeys()) return false;
        if (installed_focus != null and installed_focus != self.focus.current) return false;
        const contexts = try self.contextStack(self.allocator);
        defer freeContextStack(self.allocator, contexts);
        const matches = try self.tree.keymap.bindingsForInput(self.allocator, &.{stroke}, contexts);
        defer matches.deinit(self.allocator);
        return matches.bindings.len == 0;
    }

    pub fn forwardText(self: *WindowKeyboard, stroke: Keystroke) Allocator.Error!bool {
        const text = stroke.key_char orelse return false;
        const send = self.hooks.dispatch_input orelse return false;
        return send(self.textContext(), text);
    }

    fn hideCursor(self: *WindowKeyboard) void {
        if (self.hooks.hide_cursor_until_mouse_moves) |hide| hide(self.hooks.context);
    }

    /// Inform cursor policy of a platform IME commit or marked-text update.
    /// Pointer-triggered commits should leave the cursor visible.
    pub fn textInput(self: *WindowKeyboard, text: []const u8, from_pointer: bool) void {
        if (!from_pointer and text.len != 0 and self.cursor_hide_mode.hidesOnTyping()) self.hideCursor();
    }

    /// Feed every platform event once so other input cancels modifier taps.
    /// Non-keyboard events continue to their normal host dispatch.
    pub fn dispatchEvent(self: *WindowKeyboard, input: *const events.PlatformInput) !DispatchEventResult {
        self.default_prevented = false;
        switch (input.*) {
            .key_down => self.changeModality(.keyboard),
            .mouse_down, .mouse_move, .mouse_up => self.changeModality(.mouse),
            .touch => self.changeModality(.touch),
            .file_drop => |drop| switch (drop) {
                .entered, .pending, .submit => {
                    self.changeModality(.mouse);
                    // GPUI translates these OS events into dragging and mouse-up.
                    self.pending_modifier.saw_other_input = true;
                },
                .exited, .ended => {},
            },
            else => {},
        }
        switch (input.*) {
            inline .mouse_move, .mouse_down, .mouse_up, .mouse_exited, .scroll, .pinch => |event| self.modifiers = event.modifiers,
            .modifiers_changed => |event| {
                if (self.capslock.on != event.capslock.on) self.pending_modifier.reset(event.modifiers);
                self.modifiers = event.modifiers;
                self.capslock = event.capslock;
            },
            else => {},
        }
        const event = input.keyboardEvent();
        if (event != null) {
            if (self.hooks.prepare_key) |prepare| try prepare(self.hooks.context);
            if (self.hooks.draw_if_dirty) |draw| draw(self.hooks.context);
        }
        const tap = self.pending_modifier.observe(input, self.active);
        if (tap != null) self.changeModality(.keyboard);
        var propagation: Propagation = .{};
        if (event) |key_event| try self.dispatchKeyEvent(key_event, tap, &propagation);
        return .{ .propagate = propagation.active, .default_prevented = self.default_prevented };
    }

    /// Simulate typing and deliver any unconsumed text to the current handler.
    pub fn dispatchKeystroke(self: *WindowKeyboard, stroke: Keystroke) !bool {
        var simulated = try stroke.withSimulatedIme(self.allocator);
        defer simulated.deinit(self.allocator);
        const result = try self.dispatchEvent(&.{ .key_down = .{ .keystroke = simulated } });
        return !result.propagate or try self.forwardText(simulated);
    }

    fn dispatchKeyEvent(self: *WindowKeyboard, event: events.KeyEvent, tap: ?Keystroke, propagation: *Propagation) !void {
        const target = self.currentTarget();
        var path_buffer: dispatch.PathBuffer = .{};
        defer path_buffer.deinit(self.allocator);
        const path = try path_buffer.build(self.tree, self.allocator, target);
        const stroke = if (event == .key_down) event.key_down.keystroke else tap orelse {
            try self.tree.dispatchKeyEventOnPath(path, event, propagation);
            return;
        };
        if (event == .key_down and stroke.key_char != null and self.cursor_hide_mode.hidesOnTyping()) self.hideCursor();
        const preference = self.inputPreference(event);
        if (self.hooks.intercept) |intercept| {
            const contexts = try self.contextStack(self.allocator);
            defer freeContextStack(self.allocator, contexts);
            intercept(self.hooks.context, .{ .keystroke = stroke, .input_preference = preference, .context_stack = contexts }, propagation);
            if (!propagation.active) {
                const updated = try self.contextStack(self.allocator);
                defer freeContextStack(self.allocator, updated);
                try self.finish(event, path, .{ .keystroke = stroke, .input_preference = preference, .context_stack = updated }, propagation);
                return;
            }
        }
        // Compute the next state first. Allocation failure leaves a pending
        // chord and its scheduled timer intact.
        const input = self.pendingInputKeystrokes() orelse &.{};
        var result = try self.tree.dispatchKey(input, stroke, path);
        var transferred = false;
        defer if (!transferred) result.deinit();
        var previous = self.takePending();
        defer if (previous) |*pending| pending.deinit();
        if (previous) |*pending| {
            if (pending.focus != self.focus.current) {
                pending.deinit();
                previous = null;
            }
        }
        if (result.to_replay.len != 0) try self.replayPendingInput(result.to_replay);
        if (result.pending.len != 0) {
            const text_timeout = event == .key_down and stroke.key_char != null and self.acceptsTextInput();
            const standalone = result.pending.len == 1 and result.pending[0].isModifierKey();
            const old = if (previous) |*pending| if (pending.timeout) |*timeout| timeout else null else null;
            const needs_timeout = old != null or result.pending_has_binding or text_timeout or standalone;
            var next = Pending{ .result = result, .focus = self.focus.current };
            if (needs_timeout) {
                if (old != null and old.?.status.isPaused()) {
                    next.timeout = old.?.*;
                    next.timeout.?.status = .{ .started_at_ns = null };
                    next.timeout.?.subscription = old.?.subscription.take();
                } else {
                    next.timeout = .{ .status = .{ .started_at_ns = self.now() }, .token = self.nextToken() };
                }
            }
            // A replay handler may itself have started a chord.
            if (self.takePending()) |nested| {
                var discarded = nested;
                discarded.deinit();
            }
            self.pending = next;
            transferred = true;
            if (self.timerTicket() != null) self.notifyTimer();
            self.pendingChanged();
            propagation.stop();
            return;
        }
        const updated = self.inputPreference(event);
        var observed = KeystrokeEvent{ .keystroke = stroke, .input_preference = updated, .context_stack = result.context_stack };
        if (updated == .key_bindings) {
            for (result.bindings) |binding| {
                propagation.active = try self.dispatchActionOnNode(target, binding.action);
                if (!propagation.active) {
                    observed.action = binding.action;
                    self.observe(observed, propagation);
                    self.pendingChanged();
                    return;
                }
            }
        }
        try self.finish(event, path, observed, propagation);
        self.pendingChanged();
    }

    fn finish(self: *WindowKeyboard, event: events.KeyEvent, path: []const DispatchNodeId, observed: KeystrokeEvent, propagation: *Propagation) !void {
        try self.tree.dispatchKeyEventOnPath(path, event, propagation);
        if (propagation.active) self.observe(observed, propagation);
    }

    fn observe(self: *WindowKeyboard, event: KeystrokeEvent, propagation: *Propagation) void {
        if (self.hooks.observe) |notify| notify(self.hooks.context, event, propagation);
    }

    pub fn flushPendingInput(self: *WindowKeyboard) !void {
        const input = self.pendingInputKeystrokes() orelse {
            if (self.takePending()) |stale| {
                var old = stale;
                old.deinit();
            }
            return;
        };
        var path_buffer: dispatch.PathBuffer = .{};
        defer path_buffer.deinit(self.allocator);
        const path = try path_buffer.build(self.tree, self.allocator, self.currentTarget());
        var replay = try self.tree.flushDispatch(input, path);
        defer replay.deinit();
        var owned = self.takePending().?;
        owned.deinit();
        self.pendingChanged();
        try self.replayPendingInput(replay.items);
    }

    fn replayPendingInput(self: *WindowKeyboard, replays: []const dispatch.Replay) !void {
        const target = self.currentTarget();
        var path_buffer: dispatch.PathBuffer = .{};
        defer path_buffer.deinit(self.allocator);
        const path = try path_buffer.build(self.tree, self.allocator, target);
        replay_loop: for (replays) |replay| {
            var propagation: Propagation = .{};
            for (replay.bindings) |binding| {
                propagation.active = try self.dispatchActionOnNode(target, binding.action);
                if (!propagation.active) {
                    self.observe(.{ .keystroke = replay.keystroke, .input_preference = .key_bindings, .action = binding.action, .context_stack = &.{} }, &propagation);
                    continue :replay_loop;
                }
            }
            const key_down: events.KeyDownEvent = .{ .keystroke = replay.keystroke, .prefer_character_input = true };
            try self.tree.dispatchKeyEventOnPath(path, .{ .key_down = &key_down }, &propagation);
            if (propagation.active) _ = try self.forwardText(replay.keystroke);
        }
    }

    /// Dispatch immediately on a rendered node. False means the action was consumed.
    pub fn dispatchActionOnNode(self: *WindowKeyboard, target: ?DispatchNodeId, action: Action) !bool {
        const propagate = try self.tree.dispatchAction(target, action);
        if (!propagate and self.cursor_hide_mode == .on_typing_and_action and self.lastInputWasKeyboard()) self.hideCursor();
        return propagate;
    }

    /// Capture focus and queue an owned action for the end of the update.
    pub fn dispatchAction(self: *WindowKeyboard, action: Action) !void {
        var focused = self.focus.focused();
        defer if (focused) |*handle| handle.deinit();
        const copy = try action.clone(self.allocator);
        errdefer copy.deinit(self.allocator);
        try self.deferred_actions.pushBack(self.allocator, .{
            .action = copy,
            .focus = if (focused) |handle| handle.id else null,
            .preceding_notifications = self.deferred_notifications,
        });
        self.deferred_notifications = 0;
        self.wake();
    }

    /// Preserve FIFO order between window-specific pending notifications and
    /// queued actions, including additional work enqueued by their callbacks.
    pub fn flushDeferred(self: *WindowKeyboard) !void {
        if (self.draining) return;
        self.draining = true;
        defer self.draining = false;
        while (true) {
            if (self.deferred_actions.popFront()) |entry| {
                defer entry.action.deinit(self.allocator);
                for (0..entry.preceding_notifications) |_| self.pendingChanged();
                _ = try self.dispatchActionOnNode(self.targetFor(entry.focus), entry.action);
            } else if (self.deferred_notifications != 0) {
                self.deferred_notifications -= 1;
                self.pendingChanged();
            } else break;
        }
    }

    fn hasGlobal(self: *const WindowKeyboard, definition: *const actions.Definition) bool {
        const query = self.hooks.has_global_listener orelse return false;
        return query(self.hooks.context, definition);
    }

    pub fn isActionAvailable(self: *const WindowKeyboard, action: Action) bool {
        var focused = self.focus.focused();
        defer if (focused) |*handle| handle.deinit();
        const target = self.targetFor(if (focused) |handle| handle.id else null);
        return self.tree.isActionAvailable(action, target) or self.hasGlobal(action.definition);
    }

    pub fn isActionAvailableIn(self: *const WindowKeyboard, action: Action, handle: FocusHandle) bool {
        const target = self.tree.focusableNodeId(handle.id) orelse return false;
        return self.tree.isActionAvailable(action, target) or self.hasGlobal(action.definition);
    }

    /// Deinit each action, then free the returned slice with a.
    pub fn availableActions(self: *const WindowKeyboard, a: Allocator) ![]Action {
        var result = std.ArrayList(Action).fromOwnedSlice(try self.tree.availableActions(a, self.currentTarget()));
        errdefer {
            for (result.items) |action| action.deinit(a);
            result.deinit(a);
        }
        const registry = self.tree.action_registry;
        if (self.hooks.has_global_listener != null) {
            for (registry.allActionNames()) |name| {
                const def = registry.lookup(name).?;
                if (!std.mem.eql(u8, def.name, name) or !self.hasGlobal(def)) continue;
                var i: usize = 0;
                while (i < result.items.len and @intFromPtr(result.items[i].definition) < @intFromPtr(def)) i += 1;
                if (i < result.items.len and result.items[i].definition == def) continue;
                const action = def.build(a, "{}") catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                errdefer action.deinit(a);
                try result.insert(a, i, action);
            }
        }
        return result.toOwnedSlice(a);
    }

    const Availability = struct {
        keyboard: *const WindowKeyboard,
        target: ?DispatchNodeId,
        pub fn handles(self: @This(), action: Action) bool {
            return self.keyboard.tree.isActionAvailable(action, self.target) or self.keyboard.hasGlobal(action.definition);
        }
    };

    /// The returned binding pointers borrow the keymap until mutation.
    /// Free the pointer slice with a.
    pub fn bindingsForAction(self: *const WindowKeyboard, a: Allocator, action: Action) ![]*const KeyBinding {
        const contexts = try self.contextStack(a);
        defer freeContextStack(a, contexts);
        return self.tree.keymap.bindingsForAvailableAction(a, action, contexts, Availability{ .keyboard = self, .target = self.currentTarget() });
    }

    pub fn highestPrecedenceBindingForAction(self: *const WindowKeyboard, action: Action) !?*const KeyBinding {
        const bindings = try self.bindingsForAction(self.allocator, action);
        defer self.allocator.free(bindings);
        return if (bindings.len == 0) null else bindings[bindings.len - 1];
    }

    pub fn bindingsForActionInContext(self: *const WindowKeyboard, a: Allocator, action: Action, context: KeyContext) ![]*const KeyBinding {
        return self.tree.bindingsForAction(a, action, &.{context});
    }

    pub fn highestPrecedenceBindingForActionInContext(self: *const WindowKeyboard, action: Action, context: KeyContext) !?*const KeyBinding {
        return self.tree.highestPrecedenceBindingForAction(action, &.{context});
    }

    pub fn bindingsForActionIn(self: *const WindowKeyboard, a: Allocator, action: Action, handle: FocusHandle) ![]*const KeyBinding {
        const node = self.tree.focusableNodeId(handle.id) orelse return &.{};
        const contexts = try self.contextFor(a, node);
        defer freeContextStack(a, contexts);
        return self.tree.keymap.bindingsForAvailableAction(a, action, contexts, Availability{ .keyboard = self, .target = node });
    }

    pub fn highestPrecedenceBindingForActionIn(self: *const WindowKeyboard, action: Action, handle: FocusHandle) !?*const KeyBinding {
        const bindings = try self.bindingsForActionIn(self.allocator, action, handle);
        defer self.allocator.free(bindings);
        return if (bindings.len == 0) null else bindings[bindings.len - 1];
    }

    pub fn possibleBindingsForInput(self: *const WindowKeyboard, a: Allocator, input: []const Keystroke) ![]*const KeyBinding {
        const contexts = try self.contextStack(a);
        defer freeContextStack(a, contexts);
        return self.tree.possibleNextBindingsForInput(a, input, contexts);
    }

    /// Owned display string, falling back to the action name if unbound.
    pub fn keystrokeTextFor(self: *const WindowKeyboard, a: Allocator, action: Action) ![]u8 {
        const binding = (try self.highestPrecedenceBindingForAction(action)) orelse return a.dupe(u8, action.name());
        var buf = std.Io.Writer.Allocating.init(a);
        defer buf.deinit();
        for (binding.keystrokes, 0..) |stroke, i| {
            if (i != 0) buf.writer.writeByte(' ') catch return error.OutOfMemory;
            stroke.display(self.hooks.os).format(&buf.writer) catch return error.OutOfMemory;
        }
        return buf.toOwnedSlice();
    }
};

test {
    _ = @import("window_keyboard/tests.zig");
}
