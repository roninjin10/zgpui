const std = @import("std");
const p = @import("../window_pointer.zig");
const g = @import("../geometry.zig");
const input = @import("../interactive.zig");
const dispatch = @import("../key_dispatch.zig");
const kb = @import("../window_keyboard.zig");
const entity = @import("../entity.zig");
const CursorStyle = @import("../style.zig").CursorStyle;
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqual;
const a = testing.allocator;
const Allocator = std.mem.Allocator;
const ms = std.time.ns_per_ms;
const px = g.px;
const Point = g.Point(g.Pixels);
const Size = g.Size(g.Pixels);
const Rect = g.Bounds(g.Pixels);
const Window = p.WindowPointer;
const Phase = dispatch.DispatchPhase;
const Id = @import("../platform_types/popup.zig").WindowId;
const Input = input.PlatformInput;
const Mouse = input.MouseEvent;
const Hitbox = p.Hitbox;
const String = []const u8;

fn pos(x: f32, y: f32) Point {
    return .init(px(x), px(y));
}
fn size(w: f32, h: f32) Size {
    return .init(px(w), px(h));
}
fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .init(pos(x, y), size(w, h));
}
const full = rect(0, 0, 100, 100);

const Host = struct {
    now: u64 = 0,
    cursor: ?CursorStyle = null,
    timer: ?p.LongPressTicket = null,
    frames: usize = 0,
    refreshes: u64 = 0,
    recorded: usize = 0,
    draws: usize = 0,
    activations: usize = 0,
    can_drag: bool = true,
    accept_drag: bool = true,
    payloads: usize = 0,
    promotions: usize = 0,
    moves: usize = 0,
    moves_before_promotion: usize = 0,
    releases: usize = 0,
    clicks: usize = 0,
    aux: usize = 0,
    last_click: input.ClickEvent = .default,
    received: usize = 0,
    last_position: Point = .{},
    drag_value: ?p.AnyDrag = null,
    drag_offers: usize = 0,
    presses: usize = 0,
    release_claim: bool = false,
    claim_drag: bool = false,
    claim_press: bool = false,
    scrolls: usize = 0,
    last_delta: Point = .{},
    history: [1024]u8 = undefined,
    n: usize = 0,

    fn window(self: *Host, allocator: Allocator) Window {
        return .init(allocator, full.size, .{
            .context = self,
            .now_ns = time,
            .refresh = refresh,
            .draw_if_dirty = draw,
            .activate = activate,
            .set_cursor_style = setCursor,
            .can_start_external_drag = can,
            .start_external_drag = start,
            .long_press_timer_changed = timerChanged,
            .request_next_frame = frame,
            .update_count = updates,
            .record_input = record,
        });
    }
    fn from(ctx: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn time(ctx: ?*anyopaque) u64 {
        return from(ctx).now;
    }
    fn refresh(ctx: ?*anyopaque) void {
        from(ctx).refreshes += 1;
    }
    fn updates(ctx: ?*anyopaque) u64 {
        return from(ctx).refreshes;
    }
    fn record(ctx: ?*anyopaque, _: u64) void {
        from(ctx).recorded += 1;
    }
    fn draw(ctx: ?*anyopaque) void {
        from(ctx).draws += 1;
    }
    fn activate(ctx: ?*anyopaque) void {
        from(ctx).activations += 1;
    }
    fn setCursor(ctx: ?*anyopaque, cursor: CursorStyle) void {
        from(ctx).cursor = cursor;
    }
    fn timerChanged(ctx: ?*anyopaque, timer: ?p.LongPressTicket) void {
        from(ctx).timer = timer;
    }
    fn frame(ctx: ?*anyopaque) void {
        from(ctx).frames += 1;
    }
    fn can(ctx: ?*anyopaque) bool {
        return from(ctx).can_drag;
    }
    fn start(ctx: ?*anyopaque, payload: *const input.ExternalDragPayload) bool {
        const host = from(ctx);
        host.promotions += 1;
        host.moves_before_promotion = host.moves;
        std.debug.assert(payload.files.entries().len == 1);
        std.debug.assert(std.Io.Dir.path.isAbsolute(payload.files.entries()[0].path));
        return host.accept_drag;
    }
    fn push(self: *Host, c: u8) void {
        self.history[self.n] = c;
        self.n += 1;
    }
    fn trace(self: *Host, expected: String) !void {
        try testing.expectEqualStrings(expected, self.history[0..self.n]);
        self.n = 0;
    }
    fn click(ctx: ?*anyopaque, event: input.ClickEvent, _: *Window) void {
        const h = from(ctx);
        h.clicks += 1;
        h.last_click = event;
    }
    fn auxiliary(ctx: ?*anyopaque, event: input.ClickEvent, _: *Window) void {
        const h = from(ctx);
        h.aux += 1;
        h.last_click = event;
    }
    fn startDrag(ctx: ?*anyopaque, offset: Point, _: *Window) ?p.AnyDrag {
        const h = from(ctx);
        h.last_position = offset;
        defer h.drag_value = null;
        return h.drag_value;
    }
    fn release(ctx: ?*anyopaque) void {
        from(ctx).releases += 1;
    }
};

test "hitboxes keep independent hover and scroll cutoffs and honor clipping" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    const bottom = try w.insertHitbox(full, .normal);
    const wall = try w.insertHitbox(rect(10, 10, 20, 20), .block_mouse);
    const parent = try w.insertHitbox(full, .normal);
    const overlay = try w.insertHitbox(full, .block_mouse_except_scroll);
    w.content_mask = .{ .bounds = rect(10, 10, 10, 10) };
    const top = try w.insertHitbox(full, .normal);
    try w.dispatchMouseMove(pos(15, 15));
    try expect(!bottom.shouldHandleScroll(&w));
    try expect(wall.shouldHandleScroll(&w) and parent.shouldHandleScroll(&w));
    try expect(!wall.isHovered(&w) and !parent.isHovered(&w));
    try expect(overlay.isHovered(&w) and top.isHovered(&w));
    try eq(2, w.mouse_hit_test.hover_hitbox_count);
    try eq(4, w.mouse_hit_test.ids.len);
    try expect(!top.isHoveredAt(pos(20, 15), &w));
    try expect(!parent.isHoveredAt(pos(15, 15), &w));
    try eq(0, bottom.id.value);
    try expect(w.frame.findHitbox(top.id).?.id.eql(top.id));
    var hit = try w.hitTest(a, pos(15, 15));
    defer hit.deinit(a);
    try expect(w.mouse_hit_test.eql(&hit));
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = .{ .key = "x" } } });
    try expect(!top.isHovered(&w));
    try expect(top.id.isHoveredIgnoringLastInput(&w));
    try expect(top.shouldHandleScroll(&w));
    w.capturePointer(bottom.id);
    try expect(bottom.isHovered(&w));
    try expect(!bottom.shouldHandleScroll(&w));
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = pos(19, 17) } });
    try expect(w.capturedHitbox() == null);
    try expect(top.isHovered(&w));
}

test "pointer exit runs hovered listeners once and remains outside after geometry changes" {
    const Observer = struct {
        fn call(ctx: ?*anyopaque, event: Mouse, phase: Phase, box: ?Hitbox, window: *Window) void {
            if (event == .mouse_exited and phase == .bubble and box.?.isHovered(window))
                Host.from(ctx).push('x');
        }
    };
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    const hit = try w.insertHitbox(full, .normal);
    try w.onElementMouseEvent(hit, .{ .context = &h, .call = Observer.call });
    try w.dispatchMouseMove(pos(12, 15));
    _ = try w.dispatchEvent(&.{ .mouse_exited = .{ .position = pos(110, 15) } });
    try expect(w.pointer.position() == null);
    try eq(pos(12, 15), w.mousePosition());
    try expect(!hit.isHovered(&w));
    const before = h.refreshes;
    _ = try w.dispatchEvent(&.{ .mouse_exited = .{} });
    try eq(before, h.refreshes);
    try h.trace("x");
    w.pointer.syncPosition(pos(20, 20));
    try w.finishFrame();
    try expect(!hit.isHovered(&w));
    try eq(pos(20, 20), w.mousePosition());
    try w.dispatchMouseMove(pos(10, 12));
    try expect(hit.isHovered(&w));
    try eq(1, h.recorded);
}

const Trace = struct {
    h: *Host,
    ch: u8,
    stop: ?Phase = null,
    release_count: usize = 0,
    fn listen(self: *Trace) p.MouseListener {
        return .{ .context = self, .call = call, .release = release };
    }
    fn call(ctx: ?*anyopaque, _: Mouse, phase: Phase, _: ?Hitbox, w: *Window) void {
        const self: *Trace = @ptrCast(@alignCast(ctx.?));
        self.h.push(if (phase == .capture) self.ch else std.ascii.toUpper(self.ch));
        if (phase == self.stop) {
            w.stopPropagation();
            w.preventDefault();
        }
    }
    fn release(ctx: ?*anyopaque) void {
        const self: *Trace = @ptrCast(@alignCast(ctx.?));
        self.release_count += 1;
    }
};

test "replayed child records interleave with parent listeners, cursor overrides and window controls" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    var x = Trace{ .h = &h, .ch = 'x' };
    var y = Trace{ .h = &h, .ch = 'y' };
    var z = Trace{ .h = &h, .ch = 'z' };
    try w.onMouseEvent(x.listen());
    const start = w.frame.mark();
    const hit = try w.insertHitbox(full, .normal);
    try w.onElementMouseEvent(hit, y.listen());
    try w.setCursorStyle(.crosshair, hit);
    try w.insertWindowControlHitbox(.drag, hit.id);
    var saved = try w.frame.recordSince(a, start);
    try w.onMouseEvent(z.listen());
    try w.dispatchMouseMove(pos(12, 12));
    try h.trace("xyzZYX");
    w.beginFrame();
    try eq(1, x.release_count);
    try eq(0, y.release_count);
    try eq(1, z.release_count);
    try w.replayPrepaint(&saved);
    try w.finishPrepaint();
    try w.onMouseEvent(x.listen());
    try w.replayPaint(&saved);
    try w.onMouseEvent(z.listen());
    saved.deinit(a);
    try eq(0, y.release_count);
    try w.finishFrame();
    try eq(.drag, (try w.hitTestWindowControl(pos(77, 11))).?);
    try eq(.crosshair, h.cursor.?);
    y.stop = .capture;
    const result = try w.dispatchEvent(&.{ .mouse_move = .{} });
    try expect(!result.propagate and result.default_prevented);
    try h.trace("xy");
    y.stop = .bubble;
    try w.dispatchMouseMove(pos(30, 30));
    try h.trace("xyzZY");
    w.beginFrame();
    try eq(1, y.release_count);
    try eq(2, z.release_count);
    try eq(2, x.release_count);
}

test "redrawing during capture retains current callbacks and dispatches bubble on the new frame" {
    const Swap = struct {
        fn call(ctx: ?*anyopaque, _: Mouse, phase: Phase, _: ?Hitbox, w: *Window) void {
            const h = Host.from(ctx);
            if (phase == .bubble) return;
            h.push('a');
            w.beginFrame();
            std.debug.assert(h.releases == 0);
            w.onMouseEvent(.{ .context = h, .call = after }) catch unreachable;
        }
        fn after(ctx: ?*anyopaque, _: Mouse, phase: Phase, _: ?Hitbox, _: *Window) void {
            Host.from(ctx).push(if (phase == .capture) 'b' else 'B');
        }
    };
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    var trace = Trace{ .h = &h, .ch = 't' };
    try w.onMouseEvent(.{ .context = &h, .call = Swap.call, .release = Host.release });
    try w.onMouseEvent(trace.listen());
    try w.dispatchMouseMove(.{});
    try h.trace("atB");
    try eq(1, h.releases);
    try eq(1, trace.release_count);
    try w.dispatchMouseMove(.{});
    try h.trace("bB");
}

test "native-view prepaint predicts first placement and reconciliation follows kept scene copies" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    const base = try w.insertHitbox(full, .normal);
    const start = w.frame.mark();
    const first = try w.insertHitbox(rect(0, 0, 50, 100), .normal);
    try w.frame.markNativeView(.FIRST, first.id);
    const second = try w.insertHitbox(rect(50, 0, 50, 100), .block_mouse);
    try w.frame.markNativeView(.FIRST, second.id);
    try w.finishPrepaint();
    try expect(!base.isHoveredAt(pos(15, 10), &w));
    try expect(base.isHoveredAt(pos(55, 10), &w));
    var record = try w.frame.recordSince(a, start);
    defer record.deinit(a);
    try expect(try w.reconcileNativeViewHitboxes(&.{second.id}));
    try expect(!try w.reconcileNativeViewHitboxes(&.{second.id}));
    try expect(base.isHovered(&w));
    try expect(!base.isHoveredAt(pos(65, 10), &w));
    w.beginFrame();
    _ = try w.insertHitbox(full, .normal);
    const replacement = try w.insertHitbox(full, .normal);
    try w.replayPrepaint(&record);
    try w.finishPrepaint();
    try expect(!replacement.isHovered(&w));
    try expect(replacement.isHoveredAt(pos(55, 10), &w));
    try testing.expectError(error.InvalidHitbox, w.frame.markNativeView(.FIRST, .{ .value = 99 }));
}

test "control hit tests use message position, insertion order and the scroll cutoff" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    try expect(try w.hitTestWindowControl(pos(75, 15)) == null);
    const drag = try w.insertHitbox(rect(50, 0, 50, 25), .normal);
    try w.insertWindowControlHitbox(.drag, drag.id);
    const close = try w.insertHitbox(rect(60, 0, 40, 25), .block_mouse_except_scroll);
    try w.insertWindowControlHitbox(.close, close.id);
    try eq(.drag, (try w.hitTestWindowControl(pos(75, 15))).?);
    try expect(try w.hitTestWindowControl(pos(15, 15)) == null);
    _ = try w.insertHitbox(rect(70, 0, 10, 25), .block_mouse);
    try expect(try w.hitTestWindowControl(pos(75, 15)) == null);
    try eq(pos(0, 0), w.mousePosition());
}

test "cursor resolution ranks window overrides, ignores modality and respects web-only off-canvas updates" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    const box = try w.insertHitbox(full, .normal);
    try w.setCursorStyle(.open_hand, box);
    try w.setCursorStyle(.pointing_hand, box);
    try w.finishFrame();
    try eq(.pointing_hand, h.cursor.?);
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = .{ .key = "a" } } });
    try expect(!box.isHovered(&w));
    try eq(.pointing_hand, w.cursorStyle().?);
    try w.setWindowCursorStyle(.arrow);
    try w.setWindowCursorStyle(.closed_hand);
    try w.setCursorStyle(.i_beam, box);
    try eq(.closed_hand, w.cursorStyle().?);
    w.setHovered(false);
    w.hooks.web = false;
    w.resetCursorStyle();
    try eq(.pointing_hand, h.cursor.?);
    w.hooks.web = true;
    w.resetCursorStyle();
    try eq(.closed_hand, h.cursor.?);
    w.active = false;
    try w.setWindowCursorStyle(.arrow);
    w.resetCursorStyle();
    try eq(.closed_hand, h.cursor.?);
}

test "tooltip layout prefers after, then before, then flush against the viewport edge" {
    const place = p.AnyTooltip.place;
    try eq(rect(11, 11, 20, 20), place(pos(10, 10), size(20, 20), full.size));
    try eq(rect(74, 74, 20, 20), place(pos(95, 95), size(20, 20), full.size));
    try eq(rect(20, 20, 80, 80), place(pos(50, 50), size(80, 80), full.size));
    try eq(rect(0, 0, 110, 120), place(pos(50, 50), size(110, 120), full.size));
    try eq(rect(5, 64, 95, 30), place(pos(25, 95), size(95, 30), full.size));
}

test "tooltips try topmost first, skip hidden requests and yield to prompts and drag previews" {
    const Tooltip = struct {
        fn visible(ctx: ?*anyopaque, b: Rect, _: *Window) bool {
            Host.from(ctx).push('v');
            return b.origin.x.value < 20;
        }
        fn pre(ctx: ?*anyopaque, _: Rect, _: *Window) void {
            Host.from(ctx).push('r');
        }
        fn paint(ctx: ?*anyopaque, _: Rect, _: *Window) void {
            Host.from(ctx).push('p');
        }
    };
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    const tip = p.AnyTooltip{ .context = &h, .mouse_position = pos(5, 5), .size = size(20, 20), .check_visible_and_update = Tooltip.visible, .prepaint = Tooltip.pre, .paint = Tooltip.paint, .release = Host.release };
    const lower = try w.setTooltip(tip);
    var hidden = tip;
    hidden.mouse_position = pos(40, 40);
    const upper = try w.setTooltip(hidden);
    try w.dispatchMouseMove(pos(10, 10));
    w.prepaintOverlay();
    try expect(lower.isHovered(&w));
    try expect(!upper.isHovered(&w));
    w.paintOverlay();
    try h.trace("vvrp");
    w.prompt_active = true;
    w.prepaintOverlay();
    try expect(w.tooltip_bounds == null);
    w.prompt_active = false;
    w.startLocalDrag(try .init(a, @as(u64, 42)));
    w.prepaintOverlay();
    try expect(w.tooltip_bounds == null and w.drag_preview != null);
    w.paintOverlay();
    try h.trace("");
    w.beginFrame();
    try eq(2, h.releases);
    try expect(w.stopActiveDrag());
}

fn down(w: *Window, button: input.MouseButton, position: Point) !void {
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = position, .button = button, .first_mouse = true } });
}
fn up(w: *Window, button: input.MouseButton, position: Point) !void {
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = position, .button = button, .click_count = 2 } });
}
fn move(w: *Window, position: Point) !void {
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = position, .pressed_button = .left } });
}

test "mouse clicks use release data and clear presses during capture, even for consumed releases" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    var state = p.ClickState{ .context = &h, .on_click = Host.click, .on_aux_click = Host.auxiliary };
    const hit = try w.insertHitbox(full, .normal);
    try w.onElementMouseEvent(hit, state.mouseListener());
    try down(&w, .left, pos(5, 5));
    try up(&w, .left, pos(9, 6));
    try eq(1, h.clicks);
    try eq(2, h.last_click.clickCount());
    try expect(h.last_click.firstFocus());
    try eq(pos(9, 6), h.last_click.position());
    try down(&w, .right, pos(5, 5));
    try up(&w, .right, pos(9, 6));
    try eq(1, h.aux);
    try expect(h.last_click.isRightClick());
    try down(&w, .left, pos(5, 5));
    try up(&w, .left, pos(110, 5));
    try expect(state.pending_mouse_down == null);
    try eq(1, h.clicks);
    var trace = Trace{ .h = &h, .ch = 'a' };
    try w.onMouseEvent(trace.listen());
    try down(&w, .left, pos(5, 5));
    trace.stop = .bubble;
    try up(&w, .left, pos(5, 5));
    try expect(state.pending_mouse_down == null);
    trace.stop = null;
    try up(&w, .left, pos(5, 5));
    try eq(1, h.clicks);
    try down(&w, .left, pos(5, 5));
    w.capturePointer(hit.id);
    try up(&w, .left, pos(110, 5));
    try eq(2, h.clicks);
    try expect(w.capturedHitbox() == null);
}

test "shared keyboard dispatch activates focused clicks and cancels modifier taps on pointer input" {
    const focus = @import("../focus.zig");
    const App = @import("../app.zig").App;
    var host = Host{};
    var app = try App.init(a, testing.io);
    defer app.deinit();
    var handles = try focus.FocusRegistry.init(a, testing.io);
    defer handles.deinit();
    var target = try handles.allocate();
    defer target.deinit();
    var other = try handles.allocate();
    defer other.deinit();
    var focused = try focus.WindowFocus.init(a, &handles, .{});
    defer focused.deinit();
    focused.focus(target);
    var tree = dispatch.DispatchTree.init(a, &app.keymap, &app.actions);
    defer tree.deinit();
    const node = try tree.pushNode();
    try tree.setFocusId(target.id);
    try tree.publish(node);
    const observe = struct {
        fn call(ctx: ?*anyopaque, event: kb.KeystrokeEvent, _: *dispatch.Propagation) void {
            if (event.keystroke.isModifierKey()) Host.from(ctx).push('m');
        }
    };
    var keyboard = try kb.WindowKeyboard.init(a, &tree, &focused, .{ .os = .mac, .context = &host, .now_ns = Host.time, .refresh = Host.refresh, .observe = observe.call });
    defer keyboard.deinit();
    keyboard.connectFocus();
    var w = host.window(a);
    defer w.deinit();
    w.keyboard = &keyboard;
    var state = p.ClickState{ .context = &host, .on_click = Host.click };
    const hit = try w.insertHitbox(full, .normal);
    try state.listenForKeyboardClicks(&w, hit);
    const enter = Input{ .key_down = .{ .keystroke = .{ .key = "enter" } } };
    const release = Input{ .key_up = .{ .keystroke = .{ .key = "enter" } } };
    _ = try w.dispatchEvent(&enter);
    try expect(w.lastInputWasKeyboard());
    _ = try w.dispatchEvent(&release);
    try eq(1, host.clicks);
    try expect(host.last_click.isKeyboard());
    try eq(full.bottomLeft(), host.last_click.position());
    _ = try w.dispatchEvent(&enter);
    focused.focus(other);
    focused.focus(target);
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = .{ .key = "enter" }, .is_held = true } });
    _ = try w.dispatchEvent(&release);
    try eq(1, host.clicks);
    _ = try w.dispatchEvent(&enter);
    _ = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = .{ .key = "x" } } });
    _ = try w.dispatchEvent(&release);
    try eq(1, host.clicks);
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = .{ .key = "space", .modifiers = .altKey() } } });
    _ = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = .{ .key = "space" } } });
    try eq(1, host.clicks);
    _ = try w.dispatchEvent(&.{ .modifiers_changed = .{ .modifiers = .shiftKey() } });
    try down(&w, .left, pos(10, 10));
    try expect(hit.isHovered(&w));
    _ = try w.dispatchEvent(&.{ .modifiers_changed = .{} });
    try host.trace("");
    _ = try w.dispatchEvent(&.{ .modifiers_changed = .{ .modifiers = .shiftKey() } });
    _ = try w.dispatchEvent(&.{ .modifiers_changed = .{} });
    try host.trace("m");
    try expect(!hit.isHovered(&w));
}

const Payload = struct {
    host: *Host,
    pub fn deinit(self: *Payload) void {
        self.host.releases += 1;
    }
    fn make(host: *Host, allocator: Allocator) !p.AnyDrag {
        var value = try p.AnyDrag.init(allocator, Payload{ .host = host });
        value.external_payload_source = resolve;
        value.prepaint = preview;
        value.paint = paint;
        return value;
    }
    fn resolve(value: p.DragValue, window: *Window) anyerror!?input.ExternalDragPayload {
        value.get(Payload).?.host.payloads += 1;
        return .{ .files = try .init(window.allocator, testing.io, &.{.{ .path = "relative/file", .is_directory = false }}) };
    }
    fn preview(value: p.DragValue, offset: Point, window: *Window) void {
        const h = value.get(Payload).?.host;
        std.debug.assert(!window.hasActiveDrag());
        h.last_position = offset;
        h.push('p');
    }
    fn paint(value: p.DragValue, _: Point, _: *Window) void {
        value.get(Payload).?.host.push('r');
    }
    fn styling(value: p.DragValue, w: *Window) void {
        std.debug.assert(!w.hasActiveDrag());
        value.get(Payload).?.host.push('s');
    }
    fn drop(value: p.DragValue, w: *Window) void {
        std.debug.assert(!w.hasActiveDrag());
        value.get(Payload).?.host.push('d');
    }
    fn accept(ctx: ?*anyopaque, _: p.DragValue, w: *Window) bool {
        std.debug.assert(!w.hasActiveDrag());
        Host.from(ctx).push('a');
        return true;
    }
    fn reject(ctx: ?*anyopaque, _: p.DragValue, w: *Window) bool {
        std.debug.assert(!w.hasActiveDrag());
        Host.from(ctx).push('n');
        return false;
    }
    fn receive(_: ?*anyopaque, value: p.DragValue, w: *Window) void {
        drop(value, w);
    }
    fn observe(ctx: ?*anyopaque, event: Mouse, phase: Phase, _: ?Hitbox, _: *Window) void {
        if (event == .mouse_move and phase == .capture) Host.from(ctx).moves += 1;
    }
};

test "a left drag starts strictly beyond two pixels and its cursor and preview precede the next paint" {
    var h: Host = .{};
    var w = h.window(a);
    defer w.deinit();
    var state = p.ClickState{ .context = &h, .on_click = Host.click, .on_drag = Host.startDrag, .drag_cursor_style = .closed_hand };
    const hit = try w.insertHitbox(rect(5, 6, 30, 30), .normal);
    try w.setCursorStyle(.pointing_hand, hit);
    try w.onElementMouseEvent(hit, state.mouseListener());
    try down(&w, .left, pos(7, 8));
    try move(&w, pos(9, 8));
    try expect(!w.hasActiveDrag());
    h.drag_value = try Payload.make(&h, a);
    try move(&w, pos(10, 8));
    try expect(w.hasActiveDrag() and state.pending_mouse_down == null);
    try eq(.closed_hand, h.cursor.?);
    try eq(pos(5, 2), h.last_position);
    try expect(w.activeDragValue().?.is(Payload));
    try expect(w.activeDragValue().?.get(u8) == null);
    try expect(w.setActiveDragCursorStyle(.drag_copy));
    try eq(.drag_copy, w.dragState().styleDragOver(&w, Payload.styling).?.?);
    try move(&w, pos(20, 28));
    w.prepaintOverlay();
    try eq(pos(15, 26), h.last_position);
    w.paintOverlay();
    try h.trace("spr");
    try up(&w, .left, pos(20, 28));
    try expect(!w.hasActiveDrag());
    try eq(0, h.clicks);
    try eq(.pointing_hand, h.cursor.?);
    try eq(0, h.releases);
    w.beginFrame();
    try eq(1, h.releases);
    try expect(!w.setActiveDragCursorStyle(.arrow));
    try expect(!w.stopActiveDrag());
}

fn fileEnter(w: *Window) !void {
    _ = try w.dispatchEvent(&.{ .file_drop = .{ .entered = .{ .position = pos(8, 8), .paths = .init(&.{"file"}) } } });
}

test "platform file handoff resolves once after listeners, suspends and restores only in the source" {
    var h: Host = .{};
    var state = p.DragState{};
    defer state.deinit();
    var src = h.window(a);
    defer src.deinit();
    src.hooks.window_id = @fromBackingInt(1);
    src.hooks.drag_state = &state;
    var dst = h.window(a);
    defer dst.deinit();
    dst.hooks.window_id = @fromBackingInt(2);
    dst.hooks.drag_state = &state;
    try src.onMouseEvent(.{ .context = &h, .call = Payload.observe });
    src.startLocalDrag(try Payload.make(&h, a));
    try move(&src, pos(98, 8));
    try eq(0, h.promotions);
    try move(&src, pos(100, 8));
    try eq(1, h.promotions);
    try eq(2, h.moves_before_promotion);
    try expect(!src.hasActiveDrag());
    try fileEnter(&dst);
    const paths = dst.activeDragValue().?.get(input.ExternalPaths).?;
    try testing.expectEqualStrings("file", paths.paths()[0]);
    try expect(!state.endPlatformDrag(dst.hooks.window_id));
    _ = try dst.dispatchEvent(&.{ .file_drop = .exited });
    try expect(!state.hasActiveDrag());
    try fileEnter(&src);
    try expect(src.activeDragValue().?.is(Payload));
    _ = try src.dispatchEvent(&.{ .file_drop = .exited });
    try expect(!src.hasActiveDrag());
    try fileEnter(&src);
    try move(&src, pos(104, 8));
    try eq(1, h.payloads);
    try eq(1, h.promotions);
    try expect(src.hasActiveDrag());
    const hit = try src.insertHitbox(full, .normal);
    var drop = p.DropListener{ .type_id = .of(Payload), .context = &h, .can_drop = Payload.accept, .call = Payload.receive };
    try src.onElementMouseEvent(hit, drop.mouseListener());
    const submit = try src.dispatchEvent(&.{ .file_drop = .{ .submit = .{ .position = pos(10, 8) } } });
    try expect(!submit.propagate);
    try h.trace("ad");
    try eq(1, h.activations);
    try expect(!src.hasActiveDrag());
    try eq(1, h.releases);
    try expect(state.platform != null);
    _ = try src.dispatchEvent(&.{ .file_drop = .ended });
    try expect(state.platform == null);
    try expect(!state.endPlatformDrag(src.hooks.window_id));
}

test "suspended source cancellation and teardown clean both drag states" {
    var h: Host = .{};
    var state = p.DragState{};
    defer state.deinit();
    var w = h.window(a);
    w.hooks.drag_state = &state;
    w.startLocalDrag(try Payload.make(&h, a));
    try move(&w, pos(-1, 50));
    try fileEnter(&w);
    try expect(w.stopActiveDrag());
    try expect(!state.endPlatformDrag(w.hooks.window_id));
    w.startLocalDrag(try Payload.make(&h, a));
    try move(&w, pos(-1, 50));
    try expect(state.platform != null);
    w.deinit();
    try expect(state.platform == null and state.active == null);
    try eq(2, h.releases);
}

test "declined platform promotion stays local, rejected drops consume once and do not stop propagation" {
    var h = Host{ .accept_drag = false, .can_drag = false };
    var w = h.window(a);
    defer w.deinit();
    const hit = try w.insertHitbox(full, .normal);
    var drop = p.DropListener{ .context = &h, .type_id = .of(Payload), .can_drop = Payload.reject, .call = Payload.receive };
    try w.onElementMouseEvent(hit, drop.mouseListener());
    w.startLocalDrag(try Payload.make(&h, a));
    try move(&w, pos(-1, 5));
    try eq(0, h.payloads);
    h.can_drag = true;
    try move(&w, pos(-2, 5));
    try move(&w, pos(-3, 5));
    try eq(1, h.promotions);
    try expect(w.hasActiveDrag());
    const result = try w.dispatchEvent(&.{ .mouse_up = .{ .position = pos(10, 10) } });
    try expect(result.propagate);
    try h.trace("n");
    try expect(!w.hasActiveDrag());
    try eq(1, h.releases);
    w.startLocalDrag(try Payload.make(&h, a));
    var copy = w.activeDragValue().?.clone();
    try expect(w.dragState().dispatchDragDrop(&w, Payload.drop));
    try expect(!w.dragState().dispatchDragDrop(&w, Payload.drop));
    try h.trace("d");
    try eq(1, h.releases);
    copy.deinit();
    try eq(2, h.releases);
}

fn touch(w: *Window, id: u64, phase: input.TouchPhase, x: f32) !void {
    _ = try w.dispatchEvent(&.{ .touch = .{ .id = .init(id), .phase = phase, .position = pos(x, 10) } });
}

fn observeGesture(ctx: ?*anyopaque, event: Mouse, phase: Phase, box: ?Hitbox, w: *Window) void {
    if (phase != .bubble) return;
    const host = Host.from(ctx);
    switch (event) {
        .touch_drag => |e| {
            if (!box.?.isHovered(w)) return;
            if (e.phase == .started) {
                host.drag_offers += 1;
                if (host.claim_drag) w.preventDefault();
            }
            if (host.claim_drag) {
                host.push(switch (e.phase) {
                    .started => 's',
                    .moved => 'm',
                    .ended => 'e',
                    .cancelled => 'c',
                });
                host.last_position = e.position;
            }
        },
        .long_press => |e| {
            host.presses += 1;
            host.push(switch (e.phase) {
                .started => 'S',
                .moved => 'M',
                .ended => 'E',
                .cancelled => 'C',
            });
            if (e.phase == .started) {
                w.captureLongPress(.fromU64(17));
                if (host.claim_press) w.preventDefault();
            } else {
                host.release_claim = w.hasLongPressCapture(.fromU64(17));
            }
        },
        .scroll => |e| {
            if (!box.?.shouldHandleScroll(w)) return;
            std.debug.assert(e.source == .touch);
            host.push(switch (e.touch_phase) {
                .started => '1',
                .moved => '2',
                .ended => '3',
                .cancelled => '4',
            });
            host.scrolls += 1;
            host.last_delta = e.delta.pixels;
            host.last_position = e.position;
        },
        .mouse_down => host.push('d'),
        .mouse_up => host.push('u'),
        else => {},
    }
}

fn watchGesture(w: *Window, h: *Host) !Hitbox {
    const hit = try w.insertHitbox(rect(0, 0, 20, 20), .normal);
    try w.onElementMouseEvent(hit, .{ .context = h, .call = observeGesture });
    return hit;
}

test "tap synthesis keeps touch modality, clears hover and draws before returning to native text services" {
    var h = Host{};
    var w = h.window(a);
    defer w.deinit();
    var click = p.ClickState{ .context = &h, .on_click = Host.click };
    const hit = try watchGesture(&w, &h);
    try w.onElementMouseEvent(hit, click.mouseListener());
    try touch(&w, 1, .started, 10);
    try expect(h.timer != null and w.lastInputWasTouch());
    try touch(&w, 1, .ended, 11);
    try expect(h.timer == null and !hit.isHovered(&w));
    try expect(w.pointer.position() == null);
    try eq(pos(11, 10), w.mousePosition());
    try eq(1, h.draws);
    try eq(1, h.last_click.clickCount());
    h.now += 100 * ms;
    try touch(&w, 2, .started, 10);
    try touch(&w, 2, .ended, 12);
    try eq(2, h.last_click.clickCount());
    try eq(2, h.clicks);
    try eq(2, h.draws);
    try h.trace("dudu");
}

test "a claimed direct touch drag keeps its original hit target through movement and release" {
    var h = Host{ .claim_drag = true };
    var w = h.window(a);
    defer w.deinit();
    const hit = try watchGesture(&w, &h);
    try touch(&w, 1, .started, 10);
    try expect(h.timer == null);
    try touch(&w, 1, .moved, 30);
    try eq(pos(30, 10), h.last_position);
    try touch(&w, 1, .ended, 40);
    try eq(pos(40, 10), h.last_position);
    try eq(pos(10, 10), w.mousePosition());
    try expect(!hit.isHovered(&w));
    try eq(0, h.draws);
    try eq(0, h.scrolls);
    try h.trace("sme");
}

test "long press must prevent default on start to receive the rest, even after a previous prevented event" {
    for ([_]bool{ false, true }) |claim| {
        var h = Host{ .claim_press = claim };
        var w = h.window(a);
        defer w.deinit();
        _ = try watchGesture(&w, &h);
        try touch(&w, 1, .started, 5);
        w.preventDefault();
        const ticket = h.timer.?;
        try eq(500 * ms, ticket.deadline_ns);
        try expect(!try w.longPressTimerFired(ticket.token));
        h.now = ticket.deadline_ns;
        try expect(try w.pollLongPress());
        try expect(h.timer == null and w.pointer.position() == null);
        try eq(claim, w.hasLongPressCapture(.fromU64(17)));
        try touch(&w, 1, .moved, 7);
        try touch(&w, 1, .ended, 8);
        try expect(w.long_press_capture == null);
        try eq(claim, h.release_claim);
        try h.trace(if (claim) "SME" else "Sdu");
    }
}

test "a canceled timer cannot claim a replacement contact even with the same touch ID" {
    var h = Host{ .claim_press = true };
    var w = h.window(a);
    defer w.deinit();
    _ = try watchGesture(&w, &h);
    try touch(&w, 1, .started, 5);
    const old = h.timer.?;
    h.now += 250 * ms;
    try touch(&w, 1, .cancelled, 5);
    try expect(h.timer == null);
    try touch(&w, 1, .started, 11);
    try expect(old.token != h.timer.?.token);
    h.now += 251 * ms;
    try expect(!try w.longPressTimerFired(old.token));
    try expect(!try w.pollLongPress());
    h.now += 250 * ms;
    try expect(try w.pollLongPress());
    try touch(&w, 1, .cancelled, 15);
    try expect(w.long_press_capture == null);
    try h.trace("SC");
    try touch(&w, 2, .started, 11);
    try touch(&w, 2, .moved, 35);
    try expect(h.timer == null);
    h.now += 1000 * ms;
    try expect(!try w.pollLongPress());
    try touch(&w, 2, .cancelled, 35);
    try h.trace("14");
}

test "native long presses obey capture cleanup and native touch drags keep the start position" {
    var h = Host{ .claim_press = true };
    var w = h.window(a);
    defer w.deinit();
    _ = try watchGesture(&w, &h);
    const started = try w.dispatchEvent(&.{ .long_press = .{ .phase = .started, .start_position = pos(5, 5), .position = pos(42, 9) } });
    try expect(started.default_prevented);
    try eq(pos(5, 5), w.mousePosition());
    try expect(w.hasLongPressCapture(.fromU64(17)));
    _ = try w.dispatchEvent(&.{ .long_press = .{ .phase = .moved, .start_position = pos(5, 5), .position = pos(42, 9) } });
    try eq(pos(42, 9), w.mousePosition());
    _ = try w.dispatchEvent(&.{ .long_press = .{ .phase = .ended, .start_position = pos(5, 5), .position = pos(48, 9) } });
    try expect(w.long_press_capture == null);
    _ = try w.dispatchEvent(&.{ .touch_drag = .{ .phase = .moved, .start_position = pos(7, 7), .position = pos(90, 9) } });
    try eq(pos(7, 7), w.mousePosition());
    try h.trace("SME");
}

test "touch pan prediction is switchable and momentum schedules one frame at a time" {
    for ([_]bool{ false, true }) |prediction| {
        var h = Host{};
        var w = h.window(a);
        defer w.deinit();
        const hit = try watchGesture(&w, &h);
        try expect(w.touchPredictionEnabled());
        w.setTouchPredictionEnabled(prediction);
        try touch(&w, 1, .started, 5);
        h.now += 10 * ms;
        _ = try w.dispatchEvent(&.{ .touch = .{ .id = .init(1), .phase = .moved, .position = pos(25, 10), .predicted_position = pos(35, 10) } });
        try eq(if (prediction) pos(22, 0) else pos(12, 0), h.last_delta);
        try eq(pos(5, 10), h.last_position);
        try expect(!hit.isHovered(&w));
        try expect(h.timer == null);
        h.now += 10 * ms;
        try touch(&w, 1, .moved, 45);
        h.now += 10 * ms;
        try touch(&w, 1, .moved, 65);
        h.now += 5 * ms;
        try touch(&w, 1, .ended, 65);
        try eq(1, h.frames);
        try h.trace("1223");
        h.now += 16 * ms;
        try expect(try w.tickMomentum());
        try eq(2, h.frames);
        try expect(h.last_delta.x.value > 0);
        h.now += 20_000 * ms;
        try expect(!try w.tickMomentum());
        try expect(!try w.tickMomentum());
        try eq(2, h.frames);
        try h.trace("23");
    }
}

test "back gesture is claimed by the innermost hovered listener at the start position" {
    const Back = struct {
        fn outer(ctx: ?*anyopaque, _: *const input.BackGestureEvent, _: *Window) void {
            Host.from(ctx).push('o');
        }
        fn inner(ctx: ?*anyopaque, _: *const input.BackGestureEvent, _: *Window) void {
            Host.from(ctx).push('i');
        }
    };
    var h = Host{};
    var w = h.window(a);
    defer w.deinit();
    var outer = p.BackGestureListener{ .context = &h, .call = Back.outer };
    var inner = p.BackGestureListener{ .context = &h, .call = Back.inner };
    try w.onElementMouseEvent(try w.insertHitbox(full, .normal), outer.mouseListener());
    try w.onElementMouseEvent(try w.insertHitbox(rect(0, 0, 50, 50), .normal), inner.mouseListener());
    for ([_]f32{ 10, 80, 150 }, [_]bool{ true, true, false }) |x, claimed| {
        const result = try w.dispatchEvent(&.{ .back_gesture = .{ .start_position = pos(x, 10) } });
        try eq(claimed, result.default_prevented);
        try eq(!claimed, result.propagate);
    }
    try h.trace("io");
}

test "native hitbox records and hit-test scratch slices stay valid through growth, failure and reuse" {
    var h = Host{};
    var w = h.window(a);
    defer w.deinit();
    const external = p.Hitbox{ .id = .{ .value = 83 }, .bounds = full, .content_mask = .{ .bounds = full }, .native_id = .FIRST };
    try w.recordHitbox(external);
    try eq(external, w.recordedHitboxes()[0]);
    const above = try w.insertHitbox(full, .normal);
    try eq(84, above.id.value);
    const foreign = struct { hitboxes: std.ArrayList(Hitbox) }{ .hitboxes = w.frame.hitboxes };
    try expect(external.isHoveredAt(pos(1, 1), &foreign));
    var storage = testing.FailingAllocator.init(a, .{});
    const local = storage.allocator();
    var hits = p.HitTest{};
    defer hits.deinit(local);
    try hits.update(local, w.recordedHitboxes(), pos(1, 1));
    try eq(2, hits.ids.len);
    try expect(hits.ids.ptr == hits.storage.items.ptr);
    try expect(hits.isHovered(external.id, null, false));
    try expect(hits.isHovered(external.id, external.id, true));
    try expect(!hits.isHovered(external.id, null, true));
    try expect(hits.shouldHandleScroll(above.id));
    try expect(hits.nativeView(&.{.{ .id = .FIRST, .hitbox_id = external.id, .bounds = .{}, .content_mask = .{} }}) != null);
    for (0..500) |_| _ = try w.insertHitbox(full, .normal);
    storage.fail_index = storage.alloc_index;
    storage.resize_fail_index = storage.resize_index;
    try testing.expectError(error.OutOfMemory, hits.update(local, w.recordedHitboxes(), pos(1, 1)));
    try eq(0, hits.ids.len);
    try eq(0, hits.hovered().len);
    storage.fail_index = std.math.maxInt(usize);
    try hits.update(local, w.recordedHitboxes(), pos(1, 1));
    try eq(502, hits.ids.len);
    try expect(hits.ids.ptr == hits.storage.items.ptr);
    try eq(external.id, hits.ids[501]);
    try hits.update(local, w.recordedHitboxes(), null);
    try eq(0, hits.ids.len);
    const borrowed = p.HitTest{ .ids = &.{ external.id, above.id }, .hover_hitbox_count = 1 };
    try expect(borrowed.isHoveredIgnoringLastInput(external.id, null));
    try expect(!borrowed.isHoveredIgnoringLastInput(above.id, null));
    try expect(borrowed.shouldHandleScroll(above.id));
}

test "hover status entry without mouse move refreshes position while bounds changes alone leave the pointer outside" {
    const provider = struct {
        fn get(_: ?*anyopaque) Point {
            return pos(15, 15);
        }
    };
    var h = Host{};
    var w = h.window(a);
    defer w.deinit();
    w.hooks.mouse_position = provider.get;
    const hit = try w.insertHitbox(full, .normal);
    _ = try w.dispatchEvent(&.{ .mouse_exited = .{} });
    w.setHovered(false);
    w.boundsChanged(size(110, 110), pos(10, 10));
    try w.finishFrame();
    try expect(!hit.isHovered(&w));
    w.setHovered(true);
    try w.finishFrame();
    try expect(hit.isHovered(&w));
    try eq(pos(15, 15), w.mousePosition());
}

test "all overlap patterns agree with independent per-hitbox occlusion checks" {
    var h = Host{};
    var w = h.window(a);
    defer w.deinit();
    const behaviors = [_]p.HitboxBehavior{ .normal, .block_mouse, .block_mouse_except_scroll };
    for (0..243) |pattern| {
        w.beginFrame();
        var n = pattern;
        for (0..5) |i| {
            const x: f32 = @floatFromInt(i);
            w.content_mask = .{ .bounds = rect(0, 0, 30 + 5 * x, 80) };
            _ = try w.insertHitbox(rect(4 * x, 0, 25, 40), behaviors[n % 3]);
            n /= 3;
        }
        const boxes = w.recordedHitboxes();
        for ([_]f32{ -1, 0, 5, 12, 16, 25, 29, 35, 40, 50 }) |x| {
            const point = pos(x, 10);
            try w.dispatchMouseMove(point);
            for (boxes, 0..) |box, i| {
                var scroll = box.bounds.contains(point) and box.content_mask.bounds.contains(point);
                var hover = scroll;
                for (boxes[i + 1 ..]) |front| {
                    if (!front.bounds.contains(point) or !front.content_mask.bounds.contains(point)) continue;
                    if (front.behavior != .normal) hover = false;
                    if (front.behavior == .block_mouse) scroll = false;
                }
                try eq(hover, box.isHoveredAt(point, &w));
                try eq(hover, box.isHovered(&w));
                try eq(scroll, box.shouldHandleScroll(&w));
            }
        }
    }
}

fn exerciseFailure(allocator: Allocator) !void {
    var h = Host{};
    var trace = Trace{ .h = &h, .ch = 'q' };
    var w = h.window(allocator);
    defer w.deinit();
    const marker = w.frame.mark();
    const hit = try w.insertHitbox(full, .normal);
    try w.frame.markNativeView(.FIRST, hit.id);
    try w.onElementMouseEvent(hit, trace.listen());
    try w.setCursorStyle(.open_hand, hit);
    try w.insertWindowControlHitbox(.max, hit.id);
    const tooltip = struct {
        fn visible(_: ?*anyopaque, _: Rect, _: *Window) bool {
            return true;
        }
    };
    _ = try w.setTooltip(.{ .mouse_position = .{}, .check_visible_and_update = tooltip.visible });
    var cached = try w.frame.recordSince(allocator, marker);
    defer cached.deinit(allocator);
    var child = h.window(allocator);
    defer child.deinit();
    try child.replayPrepaint(&cached);
    try child.replayPaint(&cached);
    try child.finishPrepaint();
    child.prepaintOverlay();
    child.paintOverlay();
    try child.finishFrame();
    try eq(.max, (try child.hitTestWindowControl(pos(2, 1))).?);
    try w.dispatchMouseMove(pos(20, 20));
    w.startLocalDrag(try Payload.make(&h, allocator));
    try move(&w, pos(-1, 15));
    try fileEnter(&child);
    _ = try child.dispatchEvent(&.{ .file_drop = .exited });
    try fileEnter(&w);
    try expect(w.stopActiveDrag());
}

test "allocation failures unwind native frame replay, cursor and tooltip captures, and drag ownership" {
    try testing.checkAllAllocationFailures(a, exerciseFailure, .{});
}

test "mutable promotion closures take precedence and release once on cancellation, failure and reentry" {
    const Promotion = struct {
        calls: usize = 0,
        releases: usize = 0,
        fail: bool = false,
        fn drag(self: *@This(), host: *Host) !p.AnyDrag {
            var item = try Payload.make(host, a);
            item.external_payload_context = self;
            item.external_payload_release = release;
            item.external_payload_with_context = resolve;
            return item;
        }
        fn release(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.releases += 1;
        }
        fn resolve(ctx: ?*anyopaque, value: p.DragValue, w: *Window) anyerror!?input.ExternalDragPayload {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.fail) return error.PromotionFailed;
            try w.dragState().promoteActiveDrag(w);
            try expect(w.stopActiveDrag());
            try expect(value.is(Payload));
            return null;
        }
    };
    var h = Host{};
    var promotion = Promotion{};
    var w = h.window(a);
    defer w.deinit();
    w.startLocalDrag(try promotion.drag(&h));
    try expect(w.stopActiveDrag());
    try eq(1, promotion.releases);
    try eq(0, promotion.calls);
    w.startLocalDrag(try promotion.drag(&h));
    try move(&w, pos(-1, 10));
    try eq(2, promotion.releases);
    try eq(1, promotion.calls);
    promotion.fail = true;
    w.startLocalDrag(try promotion.drag(&h));
    try testing.expectError(error.PromotionFailed, move(&w, pos(-1, 10)));
    try move(&w, pos(-2, 10));
    try expect(w.hasActiveDrag());
    try expect(w.stopActiveDrag());
    try eq(3, promotion.releases);
    try eq(2, promotion.calls);
    try eq(3, h.releases);
    try eq(0, h.payloads);
    try eq(0, h.promotions);
}

test "appending listeners during capture preserves the phase snapshot" {
    const Registration = struct {
        h: *Host,
        extra: *Trace,
        added: bool = false,
        fn attach(ctx: ?*anyopaque, _: Mouse, phase: Phase, _: ?Hitbox, w: *Window) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.h.push(if (phase == .capture) 'a' else 'A');
            if (!self.added) {
                self.added = true;
                w.onMouseEvent(self.extra.listen()) catch unreachable;
            }
        }
    };
    var h = Host{};
    var trace = Trace{ .h = &h, .ch = 'b' };
    var registration = Registration{ .h = &h, .extra = &trace };
    var w = h.window(a);
    defer w.deinit();
    try w.onMouseEvent(.{ .context = &registration, .call = Registration.attach });
    try w.dispatchMouseMove(pos(5, 1));
    try h.trace("aBA");
    try w.dispatchMouseMove(pos(10, 6));
    try h.trace("abBA");
    w.beginFrame();
    try eq(1, trace.release_count);
}

test "inspector picking bypasses ordinary listeners while external drop restores mouse modality" {
    const Inspector = struct {
        fn picking(_: ?*anyopaque) bool {
            return true;
        }
        fn inspect(ctx: ?*anyopaque, event: Mouse, _: *Window) void {
            if (event == .pinch) Host.from(ctx).push('p');
        }
    };
    var h = Host{};
    var w = h.window(a);
    defer w.deinit();
    const hit = try w.insertHitbox(full, .normal);
    var trace = Trace{ .h = &h, .ch = 'z' };
    try w.onMouseEvent(trace.listen());
    w.hooks.inspector_picking = Inspector.picking;
    w.hooks.inspect_mouse = Inspector.inspect;
    _ = try w.dispatchEvent(&.{ .pinch = .{ .position = pos(15, 10), .modifiers = .altKey() } });
    try h.trace("p");
    try eq(pos(15, 10), w.mousePosition());
    try expect(w.modifiers.alt);
    w.hooks.inspector_picking = null;
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = .{ .key = "x" } } });
    try expect(!hit.isHovered(&w));
    try fileEnter(&w);
    try expect(hit.isHovered(&w));
    _ = try w.dispatchEvent(&.{ .file_drop = .{ .pending = .{ .position = pos(20, 5) } } });
    try eq(pos(20, 5), w.mousePosition());
    _ = try w.dispatchEvent(&.{ .file_drop = .{ .submit = .{ .position = pos(20, 5) } } });
    try expect(!w.hasActiveDrag());
    try h.trace("zZzZzZ");
}

test "retained drag layer can paint after gesture end and survives a reentrant frame reset" {
    const Owner = struct {
        refs: usize = 0,
        observed: usize = 0,
        view_drops: usize = 0,
        fn cast(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn retain(raw: *anyopaque) void {
            cast(raw).refs += 1;
        }
        fn release(raw: *anyopaque) void {
            cast(raw).refs -= 1;
        }
        fn releaseView(raw: *anyopaque) void {
            cast(raw).view_drops += 1;
        }
        fn prepaint(raw: *anyopaque, _: Point, _: *Window) ?p.DragLayer {
            retain(raw);
            return .{ .context = raw, .retain = retain, .release = release, .paint = paint };
        }
        fn paint(raw: *anyopaque, w: *Window) void {
            w.beginFrame();
            cast(raw).observed = cast(raw).refs;
        }
    };
    var owner = Owner{};
    var host = Host{};
    var w = host.window(a);
    defer w.deinit();
    var drag = try p.AnyDrag.init(a, @as(u32, 13));
    drag.view = .{ .context = &owner, .prepaint = Owner.prepaint, .release = Owner.releaseView };
    w.startLocalDrag(drag);
    w.prepaintOverlay();
    try eq(1, owner.refs);
    try expect(w.stopActiveDrag());
    try eq(1, owner.view_drops);
    w.paintOverlay();
    try eq(1, owner.observed);
    try eq(0, owner.refs);
    try eq(null, w.drag_preview);
}
