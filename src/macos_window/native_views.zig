//! NSView hosting, clipping, focus and responder routing. Zig rewrite under
//! Apache-2.0 of crates/gpui_platform_macos/src/window/native_views.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const n = @import("native.zig");
const api = @import("../native_view.zig");
const g = @import("../geometry.zig");
const input = @import("../interactive.zig");
const color = @import("../color.zig");
const text = @import("text.zig");
const W = @import("../macos_window.zig").MacWindow;
const Id = n.Id;
const Sel = n.Sel;
const send = n.send;
const Allocator = std.mem.Allocator;
const ViewId = api.NativeViewId;
const Paint = api.PaintNativeView;
const DeviceRect = g.Bounds(g.ScaledPixels);

pub const Placement = struct {
    container: n.Rect,
    view: n.Rect,
    fn frame(rect: DeviceRect, scale: f64, gpui: n.Rect) n.Rect {
        const height = rect.size.height.value / scale;
        return .{
            .origin = .{ .x = gpui.origin.x + rect.origin.x.value / scale, .y = gpui.origin.y + gpui.size.height - rect.origin.y.value / scale - height },
            .size = .{ .width = rect.size.width.value / scale, .height = height },
        };
    }
    pub fn init(bounds: DeviceRect, mask: DeviceRect, scale: f64, gpui: n.Rect) ?Placement {
        const clipped = bounds.intersect(mask);
        if (clipped.isEmpty()) return null;
        const container = frame(clipped, scale, gpui);
        var view = frame(bounds, scale, gpui);
        view.origin.x -= container.origin.x;
        view.origin.y -= container.origin.y;
        return .{ .container = container, .view = view };
    }
};

/// The token can outlive the window. Unlink it before any AppKit call that
/// might change focus and synchronously release another attachment.
const Entry = struct {
    allocator: Allocator,
    owner: ?*W,
    id: ViewId,
    view: Id,
    container: Id,
    placement: ?Placement = null,

    fn detach(self: *Entry, w: *W) void {
        self.owner = null;
        const view = self.view;
        const container = self.container;
        if (!w.closed) giveUp(w, view);
        send(void, container, "removeFromSuperview", .{});
        send(void, view, "removeFromSuperview", .{});
        n.release(view);
        n.release(container);
    }
    fn drop(ctx: Id) void {
        const self: *Entry = @ptrCast(@alignCast(ctx));
        defer self.allocator.destroy(self);
        const w = self.owner orelse return;
        // A sibling may drop its token during final removal. At that
        // point the last reference is already being consumed by release.
        const pin = !w.disposed;
        if (pin) w.retain();
        defer if (pin) w.release();
        const views = &w.views;
        const index = std.mem.findScalar(*Entry, views.entries.items, self).?;
        _ = views.entries.orderedRemove(index);
        if (same(views.focused, self.id)) views.focused = null;
        self.detach(w);
    }
};
fn same(a: ?ViewId, b: ?ViewId) bool {
    return std.meta.eql(a, b);
}

const Holder = union(enum) { window, gpui, native: ViewId, other };
const Focused = struct { id: ViewId, shown: bool, declined: bool = false };

fn targetForFocus(focus: ?Focused, current: Holder) ?Holder {
    if (current == .other) return null;
    const target: Holder = if (focus) |f| (if (f.shown and !f.declined) .{ .native = f.id } else .gpui) else .gpui;
    return if (std.meta.eql(current, target)) null else target;
}
fn mayTake(request: Holder, current: Holder, focus: ?Focused, clicked: ?ViewId, voice_over: bool) bool {
    return switch (request) {
        .gpui => !(focus != null and focus.?.shown and current == .native and current.native.eql(focus.?.id)),
        .native => |id| (focus != null and focus.?.id.eql(id)) or same(clicked, id) or voice_over,
        .window, .other => true,
    };
}
fn inside(obj: ?Id, view: Id) bool {
    return n.is(obj, "NSView") and send(n.Bool, obj.?, "isDescendantOf:", .{view}) != n.boolean(false);
}
fn giveUp(w: *W, view: Id) void {
    if (inside(n.get(w.window, "firstResponder"), view)) _ = send(n.Bool, w.window, "makeFirstResponder:", .{w.view});
}
fn findId(ids: []const ViewId, id: ViewId) ?usize {
    for (ids, 0..) |value, i| if (value.eql(id)) return i;
    return null;
}
const Stacking = struct {
    views: *const Views,
    gpui: Id,
    snapshot: Id,
    fn rank(self: Stacking, obj: Id) u128 {
        const group: u128 = 1 << 64;
        if (obj == self.gpui) return 3 * group;
        for (self.views.entries.items) |entry| if (entry.container == obj) {
            if (findId(self.views.stacking.items, entry.id)) |i| return 2 * group + i;
            return group;
        };
        const index = send(usize, self.snapshot, "indexOfObjectIdenticalTo:", .{obj});
        const root = send(usize, self.snapshot, "indexOfObjectIdenticalTo:", .{self.gpui});
        return if (index > root) 4 * group + index else index;
    }
    fn compare(a: Id, b: Id, ctx: *const Stacking) callconv(.c) isize {
        return switch (std.math.order(ctx.rank(a), ctx.rank(b))) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
    }
};
const Change = struct { id: ViewId, placement: ?Placement };
/// Planning allocates everything before changes become observable. Each
/// AppKit operation may detach a view, so only retained objects cross it.
pub const Layout = struct {
    allocator: Allocator,
    changes: std.ArrayList(Change) = .empty,
    order: std.ArrayList(ViewId) = .empty,
    restack: bool = false,
    check_pointer: bool = false,
    pub fn deinit(self: *Layout) void {
        self.changes.deinit(self.allocator);
        self.order.deinit(self.allocator);
    }
    pub fn apply(self: *Layout, w: *W) void {
        const views = &w.views;
        views.drew_since_check = self.check_pointer;
        if (self.changes.items.len == 0 and !self.restack) return;
        if (self.restack) std.mem.swap(std.ArrayList(ViewId), &self.order, &views.stacking);
        for (self.changes.items) |change| {
            if (views.find(change.id)) |entry| entry.placement = change.placement;
        }
        for (self.changes.items) |change| {
            if (w.closed) return;
            const entry = views.find(change.id) orelse continue;
            const container = n.retain(entry.container);
            defer n.release(container);
            const view = n.retain(entry.view);
            defer n.release(view);
            if (change.placement) |pos| {
                send(void, container, "setFrame:", .{pos.container});
                send(void, view, "setFrame:", .{pos.view});
                send(void, container, "setHidden:", .{n.boolean(false)});
            } else {
                giveUp(w, view);
                send(void, container, "setHidden:", .{n.boolean(true)});
            }
        }
        if (self.restack and views.stacking.items.len > 1) {
            if (n.get(w.view, "superview")) |parent| {
                const snapshot = n.get(n.get(parent, "subviews"), "copy").?;
                defer n.release(snapshot);
                const stack: Stacking = .{ .views = views, .gpui = w.view, .snapshot = snapshot };
                send(void, parent, "sortSubviewsUsingFunction:context:", .{ &Stacking.compare, &stack });
            }
        }
        views.reconcile(w);
    }
};
pub fn background(paints: []const Paint) ?color.Rgba {
    var i = paints.len;
    while (i > 0) {
        i -= 1;
        if (paints[i].background.a > 0) return paints[i].background.toRgb();
    }
    return null;
}
pub fn setColor(w: *W, c: color.Rgba, alpha: f64) void {
    const value = send(Id, n.class("NSColor"), "colorWithSRGBRed:green:blue:alpha:", .{ @as(f64, c.r), @as(f64, c.g), @as(f64, c.b), alpha });
    send(void, w.window, "setBackgroundColor:", .{value});
}

pub const Views = struct {
    entries: std.ArrayList(*Entry) = .empty,
    stacking: std.ArrayList(ViewId) = .empty,
    callbacks: ?api.Callbacks = null,
    focused: ?ViewId = null,
    clicked: ?ViewId = null,
    declined: ?ViewId = null,
    reconciling: bool = false,
    kept: bool = false,
    buttons: std.StaticBitSet(@bitSizeOf(usize)) = .empty,
    extra_buttons: std.ArrayList(isize) = .empty,
    taken: std.StaticBitSet(1 << 16) = .empty,
    over: bool = false,
    drew_since_check: bool = false,
    routing_equivalent: bool = false,
    delivering_key: bool = false,
    passed_up: ?Id = null,
    cached_background: ?color.Rgba = null,
    in_hit: bool = false,
    in_focus: bool = false,
    in_key: bool = false,

    pub fn deinit(self: *Views, w: *W) void {
        self.callbacks = null;
        while (self.entries.pop()) |entry| entry.detach(w);
        self.entries.deinit(w.allocator);
        self.stacking.deinit(w.allocator);
        self.extra_buttons.deinit(w.allocator);
        if (self.passed_up) |event| n.release(event);
        self.* = .{};
    }
    pub fn attach(self: *Views, w: *W, id: ViewId, view: Id) !api.Attachment {
        if (w.closed) return error.WindowClosed;
        if (!n.is(view, "NSView") or n.get(view, "superview") != null or n.get(view, "window") != null) return error.InvalidNativeView;
        if (self.find(id) != null) return error.DuplicateNativeView;
        const parent = n.get(w.view, "superview") orelse return error.ViewDetached;
        const entry = try w.allocator.create(Entry);
        errdefer w.allocator.destroy(entry);
        const container = n.get(n.class("GPUINativeViewContainer"), "new") orelse return error.ContainerCreationFailed;
        entry.* = .{ .allocator = w.allocator, .owner = w, .id = id, .view = n.retain(view), .container = container };
        errdefer entry.detach(w);
        if (n.responds(container, "setClipsToBounds:")) send(void, container, "setClipsToBounds:", .{n.boolean(true)});
        send(void, container, "setHidden:", .{n.boolean(true)});
        send(void, container, "addSubview:", .{view});
        send(void, parent, "addSubview:positioned:relativeTo:", .{ container, @as(isize, -1), w.view });
        if (w.closed) return error.WindowClosed;
        try self.entries.append(w.allocator, entry);
        return .{ .context = entry, .release = Entry.drop };
    }
    fn find(self: *const Views, id: ViewId) ?*Entry {
        for (self.entries.items) |entry| if (entry.id.eql(id)) return entry;
        return null;
    }
    fn shown(self: *const Views, id: ViewId) bool {
        return (self.find(id) orelse return false).placement != null;
    }
    fn showing(self: *const Views) bool {
        for (self.entries.items) |entry| if (entry.placement != null) return true;
        return false;
    }
    fn focusState(self: *const Views) ?Focused {
        const id = self.focused orelse return null;
        return .{ .id = id, .shown = self.shown(id), .declined = same(self.declined, id) };
    }
    fn containing(self: *const Views, obj: ?Id) ?ViewId {
        for (self.entries.items) |entry| if (inside(obj, entry.view)) return entry.id;
        return null;
    }
    fn holder(self: *const Views, w: *W, responder: ?Id) Holder {
        if (responder == null or responder == w.window) return .window;
        if (responder == w.view) return .gpui;
        return .{ .native = self.containing(responder) orelse return .other };
    }
    pub fn setFocused(self: *Views, w: *W, id: ?ViewId) void {
        if (!same(self.focused, id)) self.declined = null;
        self.focused = id;
        self.reconcile(w);
    }
    fn reconcile(self: *Views, w: *W) void {
        if (self.reconciling or w.closed) return;
        self.reconciling = true;
        defer self.reconciling = false;
        // A declined native request may require a second request for GPUI.
        for (0..2) |_| {
            const current = self.holder(w, n.get(w.window, "firstResponder"));
            const target = targetForFocus(self.focusState(), current) orelse break;
            const view = n.retain(if (target == .native) (self.find(target.native) orelse break).view else w.view);
            defer n.release(view);
            _ = send(n.Bool, w.window, "makeFirstResponder:", .{view});
            if (w.closed) break;
        }
    }
    pub fn plan(self: *Views, w: *W, paints: []const Paint) !Layout {
        var result: Layout = .{ .allocator = w.allocator, .check_pointer = self.over or paints.len != 0 };
        errdefer result.deinit();
        if (self.entries.items.len == 0) return result;
        const scale = w.scaleFactor();
        const gpui = n.frame(w.view);
        for (self.entries.items) |entry| {
            const placement = for (paints) |paint| {
                if (paint.id.eql(entry.id)) break Placement.init(paint.bounds, paint.content_mask.bounds, scale, gpui);
            } else null;
            if (!std.meta.eql(placement, entry.placement)) try result.changes.append(w.allocator, .{ .id = entry.id, .placement = placement });
        }
        // The common case (including repeated paints of a single view)
        // can be compared directly without allocating a scratch list.
        const current = self.stacking.items;
        var prefix: usize = 0;
        for (paints) |paint| {
            if (!result.restack) {
                if (findId(current[0..prefix], paint.id) != null) continue;
                if (prefix < current.len and current[prefix].eql(paint.id)) {
                    prefix += 1;
                    continue;
                }
                result.restack = true;
                try result.order.appendSlice(w.allocator, current[0..prefix]);
            }
            if (findId(result.order.items, paint.id) == null) try result.order.append(w.allocator, paint.id);
        }
        if (!result.restack and prefix != current.len) {
            result.restack = true;
            try result.order.appendSlice(w.allocator, current[0..prefix]);
        }
        return result;
    }
    pub fn updateBackground(self: *Views, w: *W, paints: []const Paint) void {
        if (w.background != .@"opaque") return;
        const c = background(paints);
        if (std.meta.eql(c, self.cached_background)) return;
        self.cached_background = c;
        setColor(w, c orelse .{}, 1);
    }
    fn hit(self: *Views, w: *W, point: n.Point) ?ViewId {
        if (self.in_hit or self.kept or !self.showing() or w.closed) return null;
        const cb = self.callbacks orelse return null;
        self.in_hit = true;
        defer self.in_hit = false;
        const id = cb.hit_test_native_view(cb.context, n.mousePoint(point, w.contentSize().height)) orelse return null;
        return if (self.shown(id)) id else null;
    }
    fn pointer(self: *Views, w: *W, point: n.Point) void {
        const over = self.hit(w, point) != null;
        if (over != self.over) {
            self.over = over;
            send(void, w.window, "invalidateCursorRectsForView:", .{w.view});
        }
    }
    pub fn afterFrame(self: *Views, w: *W) void {
        if (!self.drew_since_check or w.closed) return;
        self.drew_since_check = false;
        self.pointer(w, send(n.Point, w.window, "mouseLocationOutsideOfEventStream", .{}));
    }
    pub fn setsCursor(self: *const Views) bool {
        return self.over and self.showing();
    }
    fn offer(self: *Views, key: input.KeyDownEvent) bool {
        const cb = self.callbacks orelse return false;
        if (self.in_key) return false;
        self.in_key = true;
        defer self.in_key = false;
        return cb.key_down_before_native_view(cb.context, key);
    }
    fn nativeKey(self: *Views, w: *W, event: Id) ?input.PlatformInput {
        if (self.entries.items.len == 0 or send(usize, event, "type", .{}) != 10) return null;
        if (self.focused) |id| if (self.shown(id)) self.reconcile(w);
        _ = self.containing(n.get(w.window, "firstResponder")) orelse return null;
        return w.convert(event);
    }
    fn underPress(self: *Views, w: *W, point: n.Point) ?ViewId {
        _ = self.hit(w, point) orelse return null;
        const content = n.get(w.window, "contentView") orelse return null;
        const root = n.get(content, "superview") orelse content;
        return self.containing(send(?Id, root, "hitTest:", .{point}));
    }
    fn button(self: *Views, a: Allocator, number: isize, down: bool) Allocator.Error!bool {
        // NSEvent.buttonNumber is an NSInteger. Preserve unusual tablet or
        // synthetic codes even when pressedMouseButtons cannot represent them.
        if (number < 0 or number >= @bitSizeOf(usize)) {
            if (std.mem.findScalar(isize, self.extra_buttons.items, number)) |i| {
                if (!down) _ = self.extra_buttons.swapRemove(i);
                return true;
            }
            if (down) try self.extra_buttons.append(a, number);
            return false;
        }
        const index: usize = @intCast(number);
        const previous = self.buttons.isSet(index);
        self.buttons.setValue(index, down);
        return previous;
    }
};

fn makeFirst(obj: Id, cmd: Sel, responder: ?Id) callconv(.c) n.Bool {
    const parent = n.windowBase(obj);
    const w = W.acquire(obj) orelse return n.super(n.Bool, obj, parent, cmd, .{responder});
    defer w.release();
    const v = &w.views;
    if (v.entries.items.len == 0) return n.super(n.Bool, obj, parent, cmd, .{responder});
    const current = v.holder(w, n.get(obj, "firstResponder"));
    const requested = v.holder(w, responder);
    const focus = v.focusState();
    const voice = requested == .native and v.shown(requested.native) and n.yes(n.get(n.class("NSWorkspace"), "sharedWorkspace"), "isVoiceOverEnabled");
    if (!mayTake(requested, current, focus, v.clicked, voice)) return n.boolean(false);
    const result = n.super(n.Bool, obj, parent, cmd, .{responder});
    if (result == n.boolean(false) or w.closed) return result;
    if (requested == .native) {
        const id = requested.native;
        const took = same(v.containing(n.get(obj, "firstResponder")), id);
        if (!took) v.declined = id else if (same(v.declined, id)) v.declined = null;
        if (took and (focus == null or !focus.?.id.eql(id)) and !v.in_focus) {
            if (v.callbacks) |cb| {
                v.in_focus = true;
                defer v.in_focus = false;
                cb.on_native_view_focused(cb.context, id);
            }
        }
    }
    v.reconcile(w);
    return result;
}
fn hitTest(obj: Id, cmd: Sel, point: n.Point) callconv(.c) ?Id {
    if (W.acquire(obj)) |w| {
        defer w.release();
        if (n.get(obj, "superview")) |parent| {
            const location = send(n.Point, parent, "convertPoint:toView:", .{ point, n.nil });
            if (w.views.hit(w, location) != null) return null;
        }
    }
    return n.super(?Id, obj, n.class("NSView"), cmd, .{point});
}
fn responderTransition(obj: Id, cmd: Sel) callconv(.c) n.Bool {
    const result = n.super(n.Bool, obj, n.class("NSView"), cmd, .{});
    if (result == n.boolean(false)) return result;
    const w = W.acquire(obj) orelse return result;
    defer w.release();
    if (w.views.entries.items.len == 0) return result;
    const gain = cmd == n.sel("becomeFirstResponder");
    if (!gain) {
        text.unmark(w);
        text.discard(w);
    }
    w.accessibility.focus(w, gain and w.isActive());
    if (gain) w.enqueue(.modifiers);
    return result;
}
fn sendEvent(obj: Id, cmd: Sel, event: Id) callconv(.c) void {
    const parent = n.windowBase(obj);
    const w = W.acquire(obj) orelse return n.super(void, obj, parent, cmd, .{event});
    defer w.release();
    const v = &w.views;
    if (v.nativeKey(w, event)) |value| {
        var key = value;
        defer key.deinit(w.allocator);
        const code = send(u16, event, "keyCode", .{});
        const handled = v.offer(key.key_down);
        v.taken.setValue(code, handled);
        if (handled) return;
        const prev = v.delivering_key;
        v.delivering_key = true;
        defer v.delivering_key = prev;
        return n.super(void, obj, parent, cmd, .{event});
    }
    const kind = send(usize, event, "type", .{});
    switch (kind) {
        11 => {
            const code = send(u16, event, "keyCode", .{});
            if (v.taken.isSet(code)) {
                v.taken.unset(code);
                w.passConverted(event);
                return;
            }
        },
        12 => {
            n.super(void, obj, parent, cmd, .{event});
            if (v.containing(n.get(obj, "firstResponder")) != null) w.passConverted(event);
            return;
        },
        5 => v.pointer(w, send(n.Point, event, "locationInWindow", .{})),
        1, 3, 25 => if (v.underPress(w, send(n.Point, event, "locationInWindow", .{}))) |id| {
            const previous = v.clicked;
            const kept = v.kept;
            v.clicked = id;
            defer {
                v.clicked = previous;
                v.kept = kept;
            }
            const number = send(isize, event, "buttonNumber", .{});
            const result = if (w.convert(event)) |value| blk: {
                var press = value;
                defer press.deinit(w.allocator);
                break :blk w.dispatch(press);
            } else @as(@import("../window_keyboard.zig").DispatchEventResult, .{});
            if (!result.propagate or result.default_prevented) {
                v.clicked = null;
                v.kept = true;
            } else {
                _ = v.button(w.allocator, number, true) catch |err| {
                    w.report(err);
                    return n.super(void, obj, parent, cmd, .{event});
                };
            }
            return n.super(void, obj, parent, cmd, .{event});
        },
        2, 4, 26 => if (v.button(w.allocator, send(isize, event, "buttonNumber", .{}), false) catch unreachable) {
            var release = w.convert(event);
            n.super(void, obj, parent, cmd, .{event});
            if (release) |*value| {
                defer value.deinit(w.allocator);
                _ = w.pass(value.*);
            }
            return;
        },
        else => {},
    }
    n.super(void, obj, parent, cmd, .{event});
}
fn equivalent(obj: Id, cmd: Sel, event: Id) callconv(.c) n.Bool {
    const parent = n.windowBase(obj);
    const w = W.acquire(obj) orelse return n.super(n.Bool, obj, parent, cmd, .{event});
    defer w.release();
    const v = &w.views;
    var key = v.nativeKey(w, event) orelse return n.super(n.Bool, obj, parent, cmd, .{event});
    defer key.deinit(w.allocator);
    if (!v.delivering_key and v.offer(key.key_down)) {
        v.taken.set(send(u16, event, "keyCode", .{}));
        return n.boolean(true);
    }
    const performed = blk: {
        const previous = v.routing_equivalent;
        v.routing_equivalent = true;
        defer v.routing_equivalent = previous;
        if (v.containing(n.get(obj, "firstResponder"))) |id| {
            const view = n.retain(v.find(id).?.view);
            defer n.release(view);
            if (send(n.Bool, view, "performKeyEquivalent:", .{event}) != n.boolean(false)) break :blk n.boolean(true);
        }
        break :blk n.super(n.Bool, obj, parent, cmd, .{event});
    };
    if (v.delivering_key or performed != n.boolean(false)) return performed;
    if (v.passed_up) |old| n.release(old);
    v.passed_up = n.retain(event);
    return n.boolean(w.pass(key));
}
fn keyDown(obj: Id, cmd: Sel, event: Id) callconv(.c) void {
    const parent = n.windowBase(obj);
    const w = W.acquire(obj) orelse return n.super(void, obj, parent, cmd, .{event});
    defer w.release();
    var key = w.views.nativeKey(w, event) orelse return n.super(void, obj, parent, cmd, .{event});
    defer key.deinit(w.allocator);
    if (w.views.passed_up) |old| {
        w.views.passed_up = null;
        n.release(old);
        if (event == old) return;
    }
    _ = w.pass(key);
}
fn ignoreEquivalent(_: Id, _: Sel, _: Id) callconv(.c) n.Bool {
    return n.boolean(false);
}
pub fn addContainerMethods(c: Id) !void {
    try n.add(c, "performKeyEquivalent:", &ignoreEquivalent, n.b ++ "@:@");
}
pub fn addWindowMethods(c: Id) !void {
    try n.add(c, "makeFirstResponder:", &makeFirst, n.b ++ "@:@");
    try n.add(c, "sendEvent:", &sendEvent, "v@:@");
    try n.add(c, "performKeyEquivalent:", &equivalent, n.b ++ "@:@");
    try n.add(c, "keyDown:", &keyDown, "v@:@");
}
pub fn addViewMethods(c: Id) !void {
    try n.add(c, "hitTest:", &hitTest, "@@:" ++ n.point_encoding);
    try n.add(c, "becomeFirstResponder", &responderTransition, n.b ++ "@:");
    try n.add(c, "resignFirstResponder", &responderTransition, n.b ++ "@:");
}
fn cast(ctx: ?Id) *W {
    return @ptrCast(@alignCast(ctx.?));
}
fn install(ctx: ?Id, cb: ?api.Callbacks) void {
    cast(ctx).views.callbacks = cb;
}
fn attachView(ctx: ?Id, id: ViewId, view: Id) !api.Attachment {
    return cast(ctx).attachNativeView(id, view);
}
fn focusView(ctx: ?Id, id: ?ViewId) void {
    cast(ctx).setFocusedNativeView(id);
}
fn present(ctx: ?Id, paints: []const Paint) !void {
    const w = cast(ctx);
    if (w.closed) return error.WindowClosed;
    w.retain();
    defer w.release();
    var plan = try w.views.plan(w, paints);
    defer plan.deinit();
    w.views.updateBackground(w, paints);
    plan.apply(w);
}
/// With draw(), placement is delayed until Metal accepts the frame. A
/// standalone backend can also present a portable NativeViews frame directly.
pub fn backend(w: *W, standalone: bool) api.Backend {
    return .{
        .context = w,
        .attach_native_view = attachView,
        .set_callbacks = install,
        .set_focused_native_view = focusView,
        .present = if (standalone) present else null,
    };
}

test "macwindow first responder policy covers hidden, declined, clicked, external and VoiceOver targets" {
    const t = std.testing;
    const a = ViewId.forTest(1);
    const b = ViewId.forTest(2);
    const shown = Focused{ .id = a, .shown = true };
    const hidden = Focused{ .id = a, .shown = false };
    const declined = Focused{ .id = a, .shown = true, .declined = true };
    const first = Holder{ .native = a };
    const second = Holder{ .native = b };
    try t.expectEqual(first, targetForFocus(shown, .gpui).?);
    try t.expectEqual(first, targetForFocus(shown, second).?);
    try t.expect(targetForFocus(shown, first) == null);
    try t.expect(targetForFocus(shown, .other) == null);
    try t.expect(targetForFocus(null, .other) == null);
    try t.expectEqual(Holder.gpui, targetForFocus(null, second).?);
    try t.expectEqual(Holder.gpui, targetForFocus(hidden, first).?);
    try t.expectEqual(Holder.gpui, targetForFocus(declined, .window).?);
    try t.expect(targetForFocus(declined, .gpui) == null);
    try t.expect(!mayTake(.gpui, first, shown, null, false));
    try t.expect(mayTake(.gpui, first, hidden, null, false));
    try t.expect(mayTake(first, .gpui, shown, null, false));
    try t.expect(mayTake(first, .gpui, declined, null, false));
    try t.expect(!mayTake(second, .gpui, shown, null, false));
    try t.expect(mayTake(second, .gpui, shown, b, false));
    try t.expect(mayTake(second, .gpui, null, null, true));
    try t.expect(mayTake(.other, first, shown, null, false));
}

test "macwindow each native press owes one release independent of other buttons" {
    var views: Views = .{};
    var random = std.Random.DefaultPrng.init(0xde11);
    const allocator = std.testing.allocator;
    defer views.extra_buttons.deinit(allocator);
    var model: [100]bool = @splat(false);
    for (0..4096) |_| {
        const button_id = random.random().uintLessThan(usize, model.len);
        const down = random.random().boolean();
        try std.testing.expectEqual(model[button_id], try views.button(allocator, @as(isize, @intCast(button_id)) - 10, down));
        model[button_id] = down;
    }
    var empty: Views = .{};
    try std.testing.expectError(error.OutOfMemory, empty.button(std.testing.failing_allocator, 100, true));
    try std.testing.expect(!try empty.button(std.testing.failing_allocator, 100, false));
}
