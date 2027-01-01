const std = @import("std");
const keyboard = @import("../window_keyboard.zig");
const dispatch = @import("../key_dispatch.zig");
const focus = @import("../focus.zig");
const actions = @import("../action.zig");
const keymap = @import("../keymap.zig");
const events = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const entity = @import("../entity.zig");
const subscriptions = @import("../subscription.zig");
const testing = std.testing;
const alloc = testing.allocator;
const Allocator = std.mem.Allocator;
const Action = actions.Action;
const alpha = Action.unit("test::Alpha");
const beta = Action.unit("test::Beta");
const gamma = Action.unit("test::Gamma");
const second = keyboard.pending_input_timeout_ns;
const String = []const u8;

const Fixture = struct {
    allocator: Allocator,
    registry: actions.ActionRegistry,
    map: keymap.Keymap,
    tree: dispatch.DispatchTree,
    handles: focus.FocusRegistry,
    focused: focus.FocusHandle,
    window: focus.WindowFocus,
    input: keyboard.WindowKeyboard,
    node: dispatch.DispatchNodeId,
    now: u64 = 0,
    timer: ?keyboard.TimerTicket = null,
    action_count: [3]usize = .{ 0, 0, 0 },
    observations: usize = 0,
    interceptions: usize = 0,
    pending_changes: usize = 0,
    raw: usize = 0,
    hide_count: usize = 0,
    refresh_count: usize = 0,
    changes_requested: usize = 0,
    last_context_count: usize = 0,
    last_action: ?*const actions.Definition = null,
    last_preference: ?keyboard.InputPreference = null,
    first_preference: ?keyboard.InputPreference = null,
    consume_intercept: bool = false,
    consume_raw: bool = false,
    toggle_accept: bool = false,
    accepts: bool = false,
    suppress_default: bool = false,
    last_key: [64]u8 = undefined,
    last_key_len: usize = 0,
    chars: std.ArrayList(u8) = .empty,
    sub: subscriptions.Subscription = .{},
    watches: usize = 0,

    fn init(self: *Fixture, a: Allocator) !void {
        self.* = .{ .allocator = a, .map = .init(a), .registry = try actions.ActionRegistry.init(a), .handles = undefined, .focused = undefined, .window = undefined, .input = undefined, .tree = undefined, .node = undefined };
        errdefer self.registry.deinit();
        errdefer self.map.deinit();
        try self.registry.register(actions.UnitAction("test::Alpha"));
        try self.registry.register(actions.UnitAction("test::Beta"));
        try self.registry.register(actions.UnitAction("test::Gamma"));
        self.handles = try focus.FocusRegistry.init(a, testing.io);
        errdefer self.handles.deinit();
        self.focused = try self.handles.allocate();
        errdefer self.focused.deinit();
        self.window = try focus.WindowFocus.init(a, &self.handles, .{});
        errdefer self.window.deinit();
        self.window.focus(self.focused);
        self.tree = dispatch.DispatchTree.init(a, &self.map, &self.registry);
        errdefer self.tree.deinit();
        self.node = try self.tree.pushNode();
        var terminal = try keymap.KeyContext.parse(a, "Terminal");
        defer terminal.deinit(a);
        try self.tree.setKeyContext(terminal);
        try self.tree.setFocusId(self.focused.id);
        try self.tree.onAction(alpha.definition, .{ .context = self, .call = act });
        try self.tree.onAction(beta.definition, .{ .context = self, .call = act });
        try self.tree.onKeyEvent(.{ .context = self, .call = rawKey });
        self.tree.global_action = .{ .context = self, .call = global };
        try self.tree.publish(self.node);
        self.input = try keyboard.WindowKeyboard.init(a, &self.tree, &self.window, .{
            .context = self,
            .os = .mac,
            .now_ns = clock,
            .timer_changed = changed,
            .request_deferred = wake,
            .watch_release = watch,
            .refresh = refresh,
            .hide_cursor_until_mouse_moves = hide,
            .intercept = intercept,
            .observe = observe,
            .has_global_listener = hasGlobal,
            .accepts_text_input = acceptsText,
            .prefers_ime_for_printable_keys = acceptsText,
            .dispatch_input = commit,
        });
        errdefer self.input.deinit();
        self.input.connectFocus();
        self.sub = try self.input.observePendingInput(.{ .context = self, .call = pending });
    }

    fn deinit(self: *Fixture) void {
        self.sub.deinit();
        self.input.deinit();
        self.tree.deinit();
        self.window.deinit();
        self.focused.deinit();
        self.handles.deinit();
        self.registry.deinit();
        self.map.deinit();
        self.chars.deinit(self.allocator);
    }

    fn get(ctx: ?*anyopaque) *Fixture {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn clock(ctx: ?*anyopaque) u64 {
        return get(ctx).now;
    }
    fn changed(ctx: ?*anyopaque, ticket: ?keyboard.TimerTicket) void {
        get(ctx).timer = ticket;
    }
    fn wake(ctx: ?*anyopaque) void {
        get(ctx).changes_requested += 1;
    }
    fn refresh(ctx: ?*anyopaque) void {
        get(ctx).refresh_count += 1;
    }
    fn hide(ctx: ?*anyopaque) void {
        get(ctx).hide_count += 1;
    }
    fn acceptsText(ctx: ?*anyopaque) bool {
        return get(ctx).accepts;
    }
    fn commit(ctx: ?*anyopaque, text: String) Allocator.Error!bool {
        const self = get(ctx);
        if (!self.accepts) return false;
        try self.chars.appendSlice(self.allocator, text);
        return true;
    }
    fn pending(ctx: ?*anyopaque, _: *keyboard.WindowKeyboard) bool {
        get(ctx).pending_changes += 1;
        return true;
    }
    fn watch(ctx: ?*anyopaque, _: entity.EntityId) Allocator.Error!subscriptions.Subscription {
        const cancel = struct {
            fn callback(ptr: **Fixture) void {
                ptr.*.watches -= 1;
            }
        };
        const self = get(ctx);
        const sub = try subscriptions.Subscription.init(self.allocator, self, cancel.callback);
        self.watches += 1;
        return sub;
    }
    fn intercept(ctx: ?*anyopaque, event: keyboard.KeystrokeEvent, propagation: *dispatch.Propagation) void {
        const self = get(ctx);
        self.interceptions += 1;
        self.first_preference = event.input_preference;
        if (self.consume_intercept) propagation.stop();
        if (self.toggle_accept) self.accepts = !self.accepts;
    }
    fn observe(ctx: ?*anyopaque, event: keyboard.KeystrokeEvent, _: *dispatch.Propagation) void {
        const self = get(ctx);
        self.observations += 1;
        self.last_context_count = event.context_stack.len;
        self.last_preference = event.input_preference;
        self.last_action = if (event.action) |action| action.definition else null;
        self.last_key_len = event.keystroke.key.len;
        @memcpy(self.last_key[0..self.last_key_len], event.keystroke.key);
    }
    fn rawKey(ctx: ?*anyopaque, _: events.KeyEvent, phase: dispatch.DispatchPhase, propagation: *dispatch.Propagation) void {
        const self = get(ctx);
        self.raw += 1;
        if (self.suppress_default) self.input.preventDefault();
        if (phase == .bubble and self.consume_raw) propagation.stop();
    }
    fn act(ctx: ?*anyopaque, action: Action, phase: dispatch.DispatchPhase, _: *dispatch.Propagation) void {
        if (phase == .capture) return;
        const i: usize = if (action.eql(alpha)) 0 else 1;
        get(ctx).action_count[i] += 1;
    }
    fn hasGlobal(_: ?*anyopaque, def: *const actions.Definition) bool {
        return def == gamma.definition;
    }
    fn global(ctx: ?*anyopaque, action: Action, phase: dispatch.DispatchPhase, p: *dispatch.Propagation) void {
        if (action.eql(gamma) and phase == .bubble) {
            get(ctx).action_count[2] += 1;
            p.stop();
        }
    }
    fn bind(self: *Fixture, src: String, action: Action) !void {
        var item = try keymap.KeyBinding.init(self.allocator, src, action, "Terminal");
        defer item.deinit(self.allocator);
        try self.map.addBindings(&.{item});
    }
    fn typeKey(self: *Fixture, src: String) !bool {
        var k = try keys.Keystroke.parse(self.allocator, src);
        defer k.deinit(self.allocator);
        return self.input.dispatchKeystroke(k);
    }
    fn modifiers(self: *Fixture, mods: keys.Modifiers) !void {
        _ = try self.input.dispatchEvent(&.{ .modifiers_changed = .{ .modifiers = mods } });
    }
    fn tap(self: *Fixture, mods: keys.Modifiers) !void {
        try self.modifiers(mods);
        try self.modifiers(.{});
    }
    fn advance(self: *Fixture, delta: u64) !void {
        self.now += delta;
        _ = try self.input.pollTimeout();
        try self.input.flushDeferred();
    }
    fn status(self: *Fixture) keyboard.PendingInputTimeoutStatus {
        return self.input.pendingInput().?.timeout.?;
    }
};

test "standalone modifier taps enter keymap dispatch on release only" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("shift", alpha);
    try f.modifiers(.shiftKey());
    try testing.expectEqual(0, f.interceptions);
    try f.modifiers(.{});
    try testing.expectEqual(1, f.action_count[0]);
    try testing.expect(f.last_action == alpha.definition and f.last_context_count == 1);
    try testing.expect(f.input.lastInputWasKeyboard());
    f.consume_intercept = true;
    try f.tap(.shiftKey());
    try testing.expectEqual(1, f.observations);
    try testing.expectEqual(1, f.action_count[0]);
    f.consume_intercept = false;
    f.map.clear();
    for ([_]keys.Modifiers{ .shiftKey(), .controlKey(), .command(), .altKey(), .functionKey() }, [_]String{ "shift", "control", "platform", "alt", "function" }) |mods, label| {
        try f.tap(mods);
        try testing.expectEqualStrings(label, f.last_key[0..f.last_key_len]);
        try testing.expect(f.last_action == null);
    }
}

test "dragging, gestures, typed keys, combined modifiers and Caps Lock cancel modifier taps" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("shift", alpha);
    const cancel = [_]events.PlatformInput{
        .{ .mouse_down = .{} },
        .{ .mouse_up = .{} },
        .{ .mouse_move = .{ .pressed_button = .left } },
        .{ .scroll = .{} },
        .{ .pinch = .{} },
        .{ .file_drop = .{ .pending = .{ .position = .{} } } },
        .{ .file_drop = .{ .submit = .{ .position = .{} } } },
        .{ .key_down = .{ .keystroke = .{ .key = "a", .modifiers = .shiftKey() } } },
        .{ .modifiers_changed = .{ .modifiers = .{ .shift = true, .alt = true } } },
        .{ .modifiers_changed = .{ .modifiers = .shiftKey(), .capslock = .{ .on = true } } },
    };
    for (&cancel) |*event| {
        try f.modifiers(.shiftKey());
        _ = try f.input.dispatchEvent(event);
        try f.modifiers(.shiftKey());
        try f.modifiers(.{});
        try testing.expectEqual(0, f.action_count[0]);
    }
    f.input.setActive(false, .{}, .{});
    try f.tap(.shiftKey());
    f.input.setActive(true, .shiftKey(), .{});
    try f.modifiers(.{});
    try testing.expectEqual(0, f.action_count[0]);
    try f.modifiers(.shiftKey());
    _ = try f.input.dispatchEvent(&.{ .mouse_move = .{} });
    _ = try f.input.dispatchEvent(&.{ .mouse_exited = .{} });
    try f.modifiers(.{});
    try testing.expectEqual(1, f.action_count[0]);
}

test "raw key dispatch separates propagation and default prevention, tracks modality" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    _ = try f.input.dispatchEvent(&.{ .touch = .{} });
    try testing.expect(f.input.lastInputWasTouch());
    const down = events.PlatformInput{ .key_down = .{ .keystroke = .{ .key = "x" } } };
    f.suppress_default = true;
    const result = try f.input.dispatchEvent(&down);
    try testing.expect(result.propagate and result.default_prevented);
    try testing.expect(f.input.lastInputWasKeyboard());
    try testing.expectEqual(1, f.observations);
    try testing.expectEqual(2, f.raw);
    f.suppress_default = false;
    f.consume_raw = true;
    const stopped = try f.input.dispatchEvent(&down);
    try testing.expect(!stopped.propagate and !stopped.default_prevented);
    try testing.expectEqual(1, f.observations);
    f.consume_raw = false;
    _ = try f.input.dispatchEvent(&.{ .key_up = .{ .keystroke = .{ .key = "x" } } });
    try testing.expectEqual(6, f.raw);
    try testing.expectEqual(2, f.interceptions);
    try testing.expectEqual(1, f.observations);
    _ = try f.input.dispatchEvent(&.{ .mouse_move = .{ .modifiers = .altKey() } });
    try testing.expectEqual(.mouse, f.input.last_input_modality);
    try testing.expect(f.input.modifiers.alt);
    try testing.expectEqual(3, f.refresh_count);
}

test "AltGr character preference is rechecked after interception and native text stays with the platform" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("ctrl-alt-a", alpha);
    var event = events.PlatformInput{ .key_down = .{
        .keystroke = .{ .key = "a", .key_char = "ą", .modifiers = .{ .control = true, .alt = true } },
        .prefer_character_input = true,
    } };
    try testing.expect(!(try f.input.dispatchEvent(&event)).propagate);
    try testing.expectEqual(.key_bindings, f.last_preference.?);
    try testing.expectEqual(1, f.action_count[0]);
    f.toggle_accept = true;
    try testing.expect((try f.input.dispatchEvent(&event)).propagate);
    try testing.expectEqual(.key_bindings, f.first_preference.?);
    try testing.expectEqual(.character_input, f.last_preference.?);
    try testing.expectEqual(0, f.chars.items.len);
    try testing.expect(f.last_action == null);
    try testing.expect(!(try f.input.dispatchEvent(&event)).propagate);
    try testing.expectEqual(.character_input, f.first_preference.?);
    try testing.expectEqual(.key_bindings, f.last_preference.?);
    try testing.expectEqual(2, f.action_count[0]);
    f.toggle_accept = false;
    f.accepts = true;
    event.key_down.prefer_character_input = false;
    try testing.expect(!(try f.input.dispatchEvent(&event)).propagate);
    try testing.expectEqual(3, f.action_count[0]);
    f.consume_intercept = true;
    try testing.expect(!(try f.input.dispatchEvent(&event)).propagate);
    try testing.expectEqual(3, f.action_count[0]);
    try testing.expectEqual(4, f.observations);
    try testing.expectEqual(3, f.raw);
    try testing.expectEqual(4, f.pending_changes);
}

test "real text, simulated input and actions respect the cursor policy" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    f.accepts = true;
    try f.bind("ctrl-k", alpha);
    f.input.textInput("", false);
    f.input.textInput("x", true);
    try testing.expectEqual(0, f.hide_count);
    f.input.textInput("x", false);
    try testing.expect(try f.typeKey("ctrl-k"));
    try testing.expectEqual(2, f.hide_count);
    f.input.cursor_hide_mode = .on_typing;
    try testing.expect(try f.typeKey("ctrl-k"));
    try testing.expectEqual(2, f.hide_count);
    try testing.expect(try f.typeKey("a"));
    try testing.expectEqual(3, f.hide_count);
    f.input.cursor_hide_mode = .never;
    f.input.textInput("x", false);
    try testing.expect(try f.typeKey("b"));
    try testing.expectEqual(3, f.hide_count);
    try testing.expectEqualStrings("ab", f.chars.items);
    try testing.expect(!try f.typeKey("ctrl-z"));
}

test "IME prioritizes complete bindings and ignores stale focus or pending chords" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("a", alpha);
    try f.bind("j k", beta);
    var other = try f.handles.allocate();
    defer other.deinit();
    try testing.expect(!f.input.queryPrefersImeForPrintableKeys());
    f.accepts = true;
    try testing.expect(f.input.queryPrefersImeForPrintableKeys());
    try testing.expect(!try f.input.queryPrefersImeForKeystroke(f.focused.id, .{ .key = "a" }));
    try testing.expect(!try f.input.queryPrefersImeForKeystroke(other.id, .{ .key = "x" }));
    try testing.expect(try f.input.queryPrefersImeForKeystroke(null, .{ .key = "x" }));
    try testing.expect(try f.input.queryPrefersImeForKeystroke(f.focused.id, .{ .key = "j" }));
    try testing.expect(try f.typeKey("j"));
    try testing.expect(!f.input.queryPrefersImeForPrintableKeys());
    try testing.expect(!try f.input.queryPrefersImeForKeystroke(f.focused.id, .{ .key = "x" }));
    try f.advance(second / 2);
    f.consume_intercept = true;
    try f.tap(.shiftKey());
    f.consume_intercept = false;
    try testing.expectEqual(second, f.timer.?.deadline_ns);
    try testing.expect(try f.typeKey("k"));
    try testing.expectEqual(1, f.action_count[1]);
    try testing.expect(f.input.queryPrefersImeForPrintableKeys());
    try testing.expect(f.timer == null);
    try testing.expectEqual(0, f.chars.items.len);
}

test "failed and timed-out printable chords replay text once through raw key handlers" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("j k", alpha);
    f.accepts = true;
    try testing.expect(try f.typeKey("j"));
    try testing.expect(try f.typeKey("x"));
    try testing.expectEqualStrings("jx", f.chars.items);
    try testing.expectEqual(1, f.observations);
    try testing.expectEqual(4, f.raw);
    try testing.expect(try f.typeKey("j"));
    try f.advance(second - 1);
    try testing.expectEqualStrings("jx", f.chars.items);
    try f.advance(1);
    try testing.expectEqualStrings("jxj", f.chars.items);
    try testing.expectEqual(1, f.observations);
    f.consume_raw = true;
    try testing.expect(try f.typeKey("j"));
    try f.advance(second);
    try testing.expectEqualStrings("jxj", f.chars.items);
    try testing.expectEqual(8, f.raw);
    try testing.expect(!f.input.hasPendingKeystrokes());
}

test "prefixes without competing bindings or a text handler wait indefinitely" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("ctrl-b h", beta);
    try f.bind("ctrl-b h j", gamma);
    try testing.expect(try f.typeKey("ctrl-b"));
    try testing.expect(f.timer == null);
    try testing.expect(f.input.pendingInput().?.timeout == null);
    try testing.expect(!try f.input.setPendingInputTimeoutPaused(.fromU64(1), true));
    try f.advance(3 * second);
    try testing.expectEqual(1, f.input.pendingInputKeystrokes().?.len);
    try testing.expect(try f.typeKey("h"));
    try testing.expectEqual(2, f.input.pendingInputKeystrokes().?.len);
    try testing.expectEqual(4 * second, f.timer.?.deadline_ns);
    try f.advance(second / 2);
    try testing.expect(try f.typeKey("j"));
    try testing.expectEqual(1, f.action_count[2]);
    try testing.expect(f.timer == null);
    try testing.expectEqual(3, f.pending_changes);
    try testing.expectEqual(1, f.observations);
}

test "advancing an ambiguous chord replaces its ticket and timeout dispatches the longest prefix" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try f.bind("ctrl-b h j", gamma);
    try testing.expect(try f.typeKey("ctrl-b"));
    const first = f.timer.?;
    try testing.expect(!try f.input.timerFired(first.token));
    try f.advance(second * 8 / 10);
    try testing.expectEqual(second / 5, f.status().remaining(f.now));
    try testing.expect(try f.typeKey("h"));
    try testing.expect(first.token != f.timer.?.token);
    try testing.expectEqual(second, f.status().remaining(f.now));
    try f.advance(second - 1);
    try testing.expect(!try f.input.timerFired(first.token));
    try testing.expectEqual(0, f.observations);
    try f.advance(1);
    try testing.expectEqual(0, f.action_count[0]);
    try testing.expectEqual(1, f.action_count[1]);
    try testing.expect(f.last_action == beta.definition);
    try testing.expectEqual(0, f.last_context_count);
    try testing.expectEqual(.key_bindings, f.last_preference.?);
    try testing.expect(!f.input.hasPendingKeystrokes());
    try testing.expect(f.timer == null);
    try f.advance(2 * second);
    try testing.expectEqual(1, f.observations);
}

test "standalone modifier prefixes always time out, even without text input" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("shift shift", alpha);
    try f.tap(.shiftKey());
    try testing.expectEqual(second, f.timer.?.deadline_ns);
    try f.advance(second);
    try testing.expect(!f.input.hasPendingKeystrokes());
    try f.tap(.shiftKey());
    try testing.expectEqual(0, f.action_count[0]);
    try f.advance(second - 1);
    try f.tap(.shiftKey());
    try testing.expectEqual(1, f.action_count[0]);
    try testing.expect(!f.input.hasPendingKeystrokes());
}

test "pause freezes only the remaining duration and rejects conflicting owners" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    const owner = entity.EntityId.fromU64(1);
    const other = entity.EntityId.fromU64(2);
    try testing.expect(!try f.input.setPendingInputTimeoutPaused(owner, true));
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try testing.expect(try f.typeKey("ctrl-b"));
    const first = f.timer.?;
    try f.advance(7 * second / 10);
    try testing.expect(try f.input.setPendingInputTimeoutPaused(owner, true));
    try testing.expect(!try f.input.setPendingInputTimeoutPaused(owner, true));
    try testing.expect(!try f.input.setPendingInputTimeoutPaused(other, true));
    try testing.expect(!try f.input.setPendingInputTimeoutPaused(other, false));
    try testing.expect(!f.input.ownerReleased(other));
    try testing.expectEqual(1, f.watches);
    try testing.expectEqual(1, f.pending_changes);
    try testing.expectEqual(1, f.changes_requested);
    try testing.expect(f.timer == null);
    try f.advance(2 * second);
    try testing.expectEqual(2, f.pending_changes);
    try testing.expect(f.status().isPaused());
    try testing.expectEqual(3 * second / 10, f.status().remaining(f.now));
    try testing.expect(!try f.input.timerFired(first.token));
    try testing.expect(try f.input.setPendingInputTimeoutPaused(owner, false));
    try testing.expect(!try f.input.setPendingInputTimeoutPaused(owner, false));
    try testing.expectEqual(0, f.watches);
    try testing.expect(!f.status().isPaused());
    try testing.expectEqual(3 * second, f.timer.?.deadline_ns);
    try f.advance(3 * second / 10 - 1);
    try testing.expectEqual(0, f.action_count[0]);
    try f.advance(1);
    try testing.expectEqual(1, f.action_count[0]);
    try testing.expectEqual(4, f.pending_changes);
}

test "a paused chord stays paused across strokes and resets to its full duration" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    const owner = entity.EntityId.fromU64(17);
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try f.bind("ctrl-b h j", gamma);
    try testing.expect(try f.typeKey("ctrl-b"));
    try f.advance(second / 2);
    try testing.expect(try f.input.setPendingInputTimeoutPaused(owner, true));
    try testing.expect(try f.typeKey("h"));
    try f.advance(3 * second);
    try testing.expectEqual(1, f.watches);
    try testing.expect(f.status().isPaused());
    try testing.expectEqual(second, f.status().remaining(f.now));
    try testing.expect(f.input.ownerReleased(owner));
    try testing.expect(!f.input.ownerReleased(owner));
    try testing.expectEqual(0, f.watches);
    try f.advance(second - 1);
    try testing.expectEqual(0, f.action_count[1]);
    try f.advance(1);
    try testing.expectEqual(1, f.action_count[1]);
    try testing.expect(!f.input.hasPendingKeystrokes());
}

test "invalid continuation while paused replays the prefix before dispatching a fresh action" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try f.bind("x", gamma);
    try testing.expect(try f.typeKey("ctrl-b"));
    try testing.expect(try f.input.setPendingInputTimeoutPaused(.fromU64(1), true));
    try testing.expect(try f.typeKey("x"));
    try testing.expectEqual(0, f.watches);
    try testing.expectEqual(1, f.action_count[0]);
    try testing.expectEqual(1, f.action_count[2]);
    try testing.expectEqual(2, f.observations);
    try testing.expect(f.last_action == gamma.definition);
    try testing.expectEqual(1, f.last_context_count);
    try testing.expect(!f.input.hasPendingKeystrokes());
}

test "focus transitions discard pending keys immediately and notify at the effect boundary" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    var other = try f.handles.allocate();
    defer other.deinit();
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try testing.expect(try f.typeKey("ctrl-b"));
    const first = f.timer.?;
    f.window.focus(f.focused);
    try testing.expect(f.input.hasPendingKeystrokes());
    f.window.focus(other);
    try testing.expect(!f.input.hasPendingKeystrokes());
    try testing.expect(f.timer == null);
    try testing.expectEqual(1, f.pending_changes);
    try f.advance(2 * second);
    try testing.expectEqual(2, f.pending_changes);
    try testing.expect(!try f.input.timerFired(first.token));
    f.window.focus(f.focused);
    try testing.expect(try f.typeKey("ctrl-b"));
    try testing.expect(try f.input.setPendingInputTimeoutPaused(.fromU64(1), true));
    f.window.blur();
    try testing.expectEqual(0, f.watches);
    try testing.expect(!f.input.hasPendingKeystrokes());
    try f.input.flushDeferred();
    try testing.expectEqual(5, f.pending_changes);
    try testing.expectEqual(0, f.action_count[0]);
}

test "App entity release resumes a paused input timeout" {
    const App = @import("../app.zig").App;
    var app = try App.init(alloc, testing.io);
    defer app.deinit();
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    var owner = try app.create(@as(usize, 42));
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try testing.expect(try f.typeKey("ctrl-b"));
    try f.advance(3 * second / 4);
    try testing.expect(try f.input.setPendingInputTimeoutPausedFor(&owner, true, &app));
    try f.advance(2 * second);
    try testing.expect(f.status().isPaused());
    owner.deinit();
    try app.flush();
    try testing.expect(!f.status().isPaused());
    try testing.expectEqual(second / 4, f.status().remaining(f.now));
    try f.advance(second / 4);
    try testing.expectEqual(1, f.action_count[0]);
}

test "shortcut display skips unavailable actions and respects global listeners" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("cmd-a", alpha);
    try f.bind("cmd-a", Action.unit("test::Unhandled"));
    try testing.expect(try f.input.highestPrecedenceBindingForAction(alpha) != null);
    try testing.expect(try f.input.highestPrecedenceBindingForActionIn(alpha, f.focused) != null);
    try f.bind("cmd-a", gamma);
    try testing.expect(try f.input.highestPrecedenceBindingForAction(alpha) == null);
}

test "shortcut queries use the requested context and render the highest precedence sequence" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    var other = try f.handles.allocate();
    defer other.deinit();
    try f.bind("cmd-a", alpha);
    try f.bind("cmd-k h", alpha);
    const stack = try f.input.contextStack(alloc);
    defer keyboard.WindowKeyboard.freeContextStack(alloc, stack);
    try testing.expectEqual(1, stack.len);
    const active = try f.input.bindingsForAction(alloc, alpha);
    defer alloc.free(active);
    const by_focus = try f.input.bindingsForActionIn(alloc, alpha, f.focused);
    defer alloc.free(by_focus);
    const by_context = try f.input.bindingsForActionInContext(alloc, alpha, stack[0]);
    defer alloc.free(by_context);
    try testing.expectEqual(2, active.len);
    try testing.expectEqualSlices(*const keymap.KeyBinding, active, by_focus);
    try testing.expectEqualSlices(*const keymap.KeyBinding, active, by_context);
    try testing.expect(active[1] == try f.input.highestPrecedenceBindingForAction(alpha));
    try testing.expect(active[1] == try f.input.highestPrecedenceBindingForActionIn(alpha, f.focused));
    try testing.expect(active[1] == try f.input.highestPrecedenceBindingForActionInContext(alpha, stack[0]));
    try testing.expect(null == try f.input.highestPrecedenceBindingForActionIn(alpha, other));
    const missing = try f.input.bindingsForActionIn(alloc, alpha, other);
    defer alloc.free(missing);
    try testing.expectEqual(0, missing.len);
    const next = try f.input.possibleBindingsForInput(alloc, &.{.{ .key = "k", .modifiers = .command() }});
    defer alloc.free(next);
    try testing.expectEqual(1, next.len);
    try testing.expect(next[0] == active[1]);
    const shortcut = try f.input.keystrokeTextFor(alloc, alpha);
    defer alloc.free(shortcut);
    try testing.expectEqualStrings("⌘K H", shortcut);
    const unbound = try f.input.keystrokeTextFor(alloc, gamma);
    defer alloc.free(unbound);
    try testing.expectEqualStrings("test::Gamma", unbound);
}

test "available actions include global commands and respect rendered focus" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    var other = try f.handles.allocate();
    defer other.deinit();
    try testing.expect(f.input.isActionAvailable(alpha));
    try testing.expect(f.input.isActionAvailable(gamma));
    try testing.expect(!f.input.isActionAvailable(.unit("test::Missing")));
    try testing.expect(f.input.isActionAvailableIn(gamma, f.focused));
    try testing.expect(!f.input.isActionAvailableIn(gamma, other));
    const list = try f.input.availableActions(alloc);
    defer {
        for (list) |action| action.deinit(alloc);
        alloc.free(list);
    }
    try testing.expectEqual(3, list.len);
    for ([_]Action{ alpha, beta, gamma }) |action| {
        for (list) |item| {
            if (item.eql(action)) break;
        } else return error.MissingAction;
    }
}

test "deferred actions capture focus and preserve order with pending input notifications" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    const Trace = struct {
        items: [16]u8 = undefined,
        count: usize = 0,
        fn append(ctx: ?*anyopaque, item: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.items[self.count] = item;
            self.count += 1;
        }
        fn action(ctx: ?*anyopaque, _: Action, phase: dispatch.DispatchPhase, _: *dispatch.Propagation) void {
            if (phase == .bubble) append(ctx, 'a');
        }
        fn pending(ctx: ?*anyopaque, _: *keyboard.WindowKeyboard) bool {
            append(ctx, 'p');
            return true;
        }
    };
    var trace: Trace = .{};
    var child = try f.handles.allocate();
    defer child.deinit();
    _ = try f.tree.pushNode();
    try f.tree.setFocusId(child.id);
    try f.tree.onAction(alpha.definition, .{ .context = &trace, .call = Trace.action });
    try f.tree.publish(f.node);
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    f.window.focus(child);
    try testing.expect(try f.typeKey("ctrl-b"));
    var sub = try f.input.observePendingInput(.{ .context = &trace, .call = Trace.pending });
    defer sub.deinit();
    try testing.expect(try f.input.setPendingInputTimeoutPaused(.fromU64(1), true));
    try f.input.dispatchAction(alpha);
    f.window.focus(f.focused);
    try f.input.dispatchAction(alpha);
    try testing.expectEqual(0, trace.count);
    try testing.expectEqual(0, f.action_count[0]);
    try f.input.flushDeferred();
    try testing.expectEqualStrings("pap", trace.items[0..trace.count]);
    try testing.expectEqual(1, f.action_count[0]);
    try f.input.flushDeferred();
    try testing.expectEqual(1, f.action_count[0]);
}

test "App keymap and global listener drive window keyboard actions" {
    const App = @import("../app.zig").App;
    const Cmd = actions.UnitAction("test::Gamma");
    const Handler = struct {
        n: usize = 0,
        pub fn call(self: *@This(), _: *const Cmd, _: *App) void {
            self.n += 1;
        }
        fn has(ctx: ?*anyopaque, def: *const actions.Definition) bool {
            const app: *App = @ptrCast(@alignCast(ctx.?));
            return app.global_actions.has(def);
        }
        fn now(_: ?*anyopaque) u64 {
            return 0;
        }
    };
    var app = try App.init(alloc, testing.io);
    defer app.deinit();
    var handler: Handler = .{};
    try app.actions.register(Cmd);
    try app.onAction(Cmd, &handler);
    var binding = try keymap.KeyBinding.init(alloc, "alt-x", gamma, null);
    defer binding.deinit(alloc);
    try app.bindKeys(&.{binding});
    var tree = dispatch.DispatchTree.init(alloc, &app.keymap, &app.actions);
    defer tree.deinit();
    tree.global_action = app.globalActionListener();
    var handles = try focus.FocusRegistry.init(alloc, testing.io);
    defer handles.deinit();
    var window = try focus.WindowFocus.init(alloc, &handles, .{});
    defer window.deinit();
    var input = try keyboard.WindowKeyboard.init(alloc, &tree, &window, .{
        .os = .linux,
        .context = &app,
        .now_ns = Handler.now,
        .has_global_listener = Handler.has,
    });
    defer input.deinit();
    try testing.expect(input.isActionAvailable(gamma));
    try testing.expect(try input.dispatchKeystroke(.{ .key = "x", .modifiers = .altKey() }));
    try testing.expectEqual(1, handler.n);
    try input.dispatchAction(gamma);
    try input.flushDeferred();
    try testing.expectEqual(2, handler.n);
    try app.checkEffects();
}

fn allocationFailures(a: Allocator) !void {
    var f: Fixture = undefined;
    try f.init(a);
    defer f.deinit();
    try f.bind("ctrl-b", alpha);
    try f.bind("ctrl-b h", beta);
    try testing.expect(try f.typeKey("ctrl-b"));
    try testing.expect(try f.input.setPendingInputTimeoutPaused(.fromU64(1), true));
    try f.input.dispatchAction(alpha);
    try testing.expect(f.input.ownerReleased(.fromU64(1)));
    try f.advance(second);
    try testing.expectEqual(2, f.action_count[0]);
    const shortcut = try f.input.keystrokeTextFor(a, alpha);
    defer a.free(shortcut);
    const list = try f.input.availableActions(a);
    defer {
        for (list) |action| action.deinit(a);
        a.free(list);
    }
    try testing.expectEqual(3, list.len);
    try testing.expect(try f.typeKey("ctrl-b"));
    try testing.expect(try f.typeKey("h"));
    try testing.expectEqual(1, f.action_count[1]);
}

test "allocation failures unwind pending timers, action queues, replay, and shortcut queries" {
    try testing.checkAllAllocationFailures(alloc, allocationFailures, .{});
}

test "painted platform text input receives replay, updates IME geometry and restores registration on failure" {
    const ime = @import("../input.zig");
    const Id = focus.FocusId;
    const Field = struct {
        pub const Window = struct {
            focus: ?Id,
            pub fn isFocused(self: *@This(), id: Id) bool {
                return self.focus == id;
            }
        };
        pub const App = @import("../app.zig").App;
        pub const ClipboardItem = void;

        fixture: *Fixture,
        fail_input: bool = false,

        pub fn acceptsTextInput(_: *@This(), _: *Window, _: *App) bool {
            return true;
        }
        pub fn prefersImeForPrintableKeys(_: *@This(), _: *Window, _: *App) bool {
            return true;
        }
        pub fn textInputConfiguration(_: *@This(), _: *Window, _: *App) ime.TextInputConfiguration {
            return .{ .autocorrect = true, .input_action = .send };
        }
        pub fn replaceTextInRange(self: *@This(), _: ?ime.UTF16Range, text: String, _: *Window, _: *App) Allocator.Error!void {
            if (self.fail_input) return error.OutOfMemory;
            try self.fixture.chars.appendSlice(self.fixture.allocator, text);
        }
        pub fn markedTextRange(_: *@This(), _: *Window, _: *App) ?ime.UTF16Range {
            return null;
        }
        pub fn selectedTextRange(_: *@This(), _: bool, _: *Window, _: *App) ?ime.UTF16Selection {
            return .{ .range = .caret(4) };
        }
        pub fn boundsForRange(_: *@This(), range: ime.UTF16Range, _: *Window, _: *App) ?ime.Bounds {
            return if (range.start == 4) .{} else null;
        }
        pub fn deinit(_: *@This()) void {}
    };
    const Handler = ime.PlatformInputHandler(Field, struct {}, Id);
    const Backend = struct {
        active: ?Handler = null,
        config: ime.TextInputConfiguration = .{},
        config_updates: usize = 0,
        changes: [8]ime.TextInputStateChange = undefined,
        changes_len: usize = 0,
        positions: usize = 0,

        pub fn setInputHandler(self: *@This(), value: Handler) void {
            std.debug.assert(self.active == null);
            self.active = value;
        }
        pub fn takeInputHandler(self: *@This()) ?Handler {
            defer self.active = null;
            return self.active;
        }
        pub fn setTextInputConfiguration(self: *@This(), config: ime.TextInputConfiguration) void {
            self.config = config;
            self.config_updates += 1;
        }
        pub fn textInputStateChanged(self: *@This(), change: ime.TextInputStateChange) void {
            self.changes[self.changes_len] = change;
            self.changes_len += 1;
        }
        pub fn updateImePosition(self: *@This(), _: ime.Bounds) void {
            self.positions += 1;
        }
    };
    var backend = Backend{};
    var app = try Field.App.init(alloc, testing.io);
    defer app.deinit();
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("j k", alpha);
    var other = try f.handles.allocate();
    defer other.deinit();
    var window = Field.Window{ .focus = f.window.current };
    var text = keyboard.WindowTextInput(Handler, Backend).init(&window, &app, &backend);
    text.connect(&f.input);
    try testing.expect(!f.input.acceptsTextInput());
    try testing.expect(text.handleInput(other.id, .init(.{}, .{ .fixture = &f })) == null);
    text.finishFrame(text.handleInput(f.focused.id, .init(.{}, .{ .fixture = &f })));
    try testing.expect(backend.active.?.focusId() == f.focused.id);
    try testing.expect(f.input.acceptsTextInput());
    try testing.expect(f.input.queryPrefersImeForPrintableKeys());
    try testing.expectEqual(.send, backend.config.input_action);
    try testing.expect(backend.config.autocorrect);
    text.finishFrame(text.beginFrame());
    try testing.expectEqual(1, backend.config_updates);
    text.notifyTextInputChanged(other.id);
    text.notifyTextInputChanged(f.focused.id);
    text.notifyTextSelectionChanged(f.focused.id);
    text.updateImePosition();
    try testing.expectEqual(1, backend.positions);
    try testing.expect(try f.typeKey("j"));
    try testing.expect(!f.input.queryPrefersImeForPrintableKeys());
    try f.advance(second);
    try testing.expectEqualStrings("j", f.chars.items);
    backend.active.?.handler.fail_input = true;
    try testing.expectError(error.OutOfMemory, f.typeKey("x"));
    backend.active.?.handler.fail_input = false;
    try testing.expect(try f.typeKey("a"));
    try testing.expectEqualStrings("ja", f.chars.items);
    f.window.focus(other);
    window.focus = f.window.current;
    text.notifyTextSelectionChanged(f.focused.id);
    var old = text.beginFrame().?;
    old.deinit();
    text.finishFrame(null);
    try testing.expectEqual(2, backend.config_updates);
    try testing.expect(backend.config.eql(.{}));
    try testing.expectEqualSlices(ime.TextInputStateChange, &.{
        .focus_gained, .content_changed, .selection_changed, .focus_lost,
    }, backend.changes[0..backend.changes_len]);
    try testing.expect(!f.input.acceptsTextInput());
    try testing.expect(!try f.typeKey("a"));
}

test "modifier-specific handlers run after raw handlers and can suppress observation" {
    const Listener = struct {
        release: usize = 0,
        raw_count: usize = 0,
        consume: bool = true,
        fixture: *Fixture,
        fn changed(ctx: ?*anyopaque, event: *const events.ModifiersChangedEvent, _: dispatch.DispatchPhase, p: *dispatch.Propagation) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!event.modifiers.modified()) {
                self.release += 1;
                self.raw_count = self.fixture.raw;
                if (self.consume) p.stop();
            }
        }
        fn pass(_: ?*anyopaque, _: Action, _: dispatch.DispatchPhase, p: *dispatch.Propagation) void {
            p.propagate();
        }
    };
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    var listener = Listener{ .fixture = &f };
    const cmd = Action.unit("test::Ignored");
    try f.tree.onAction(cmd.definition, .{ .call = Listener.pass });
    try f.tree.onModifiersChanged(.{ .context = &listener, .call = Listener.changed });
    try f.bind("shift", cmd);
    try f.tap(.shiftKey());
    try testing.expectEqual(1, listener.release);
    try testing.expectEqual(4, listener.raw_count);
    try testing.expectEqual(0, f.observations);
    listener.consume = false;
    try f.tap(.shiftKey());
    try testing.expectEqual(2, listener.release);
    try testing.expectEqual(8, listener.raw_count);
    try testing.expectEqual(1, f.observations);
    try testing.expectEqualStrings("shift", f.last_key[0..f.last_key_len]);
    try testing.expect(f.last_action == null);
    try testing.expectEqual(1, f.last_context_count);
}

test "a pending modifier is observed once as its timeout action or the final chord stroke" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    try f.bind("shift", alpha);
    try f.bind("shift f1", beta);
    try f.tap(.shiftKey());
    try testing.expectEqual(0, f.observations);
    try f.advance(second);
    try testing.expectEqual(1, f.observations);
    try testing.expect(f.last_action == alpha.definition);
    try testing.expectEqual(0, f.last_context_count);
    try testing.expectEqualStrings("shift", f.last_key[0..f.last_key_len]);
    try f.tap(.shiftKey());
    try testing.expect(try f.typeKey("f1"));
    try testing.expectEqual(2, f.observations);
    try testing.expect(f.last_action == beta.definition);
    try testing.expectEqual(1, f.last_context_count);
    try testing.expectEqualStrings("f1", f.last_key[0..f.last_key_len]);
}

test "IME candidate priority includes modified characters and context-sensitive shortcuts" {
    var f: Fixture = undefined;
    try f.init(alloc);
    defer f.deinit();
    f.accepts = true;
    try f.bind("alt-z", alpha);
    try f.bind("alt-shift-l", alpha);
    try f.bind("alt-o x", alpha);
    try f.bind("j", alpha);
    var elsewhere = try keymap.KeyBinding.init(alloc, "alt-a", alpha, "Editor");
    defer elsewhere.deinit(alloc);
    try f.map.addBindings(&.{elsewhere});
    for ([_]String{ "alt-z->Ω", "alt-shift-l->Ò", "alt-o->ø", "alt-a->å", "j->j" }) |text| {
        var stroke = try keys.Keystroke.parse(alloc, text);
        defer stroke.deinit(alloc);
        if (try f.input.queryPrefersImeForKeystroke(f.focused.id, stroke)) {
            try testing.expect(try Fixture.commit(&f, stroke.key_char.?));
        } else {
            try testing.expect(!(try f.input.dispatchEvent(&.{ .key_down = .{ .keystroke = stroke } })).propagate);
        }
    }
    try testing.expectEqualStrings("øå", f.chars.items);
    try testing.expectEqual(3, f.action_count[0]);
}
