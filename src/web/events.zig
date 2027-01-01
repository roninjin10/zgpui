//! DOM packet translation. All string fields live only through the callback.
const std = @import("std");
const h = @import("host.zig");
const e = @import("../interactive.zig");
const p = @import("../platform.zig");
const g = @import("../geometry.zig");
const keys = @import("../keystroke.zig");
const tr = @import("event_translation.zig");
const mirror = @import("ime_mirror.zig");
const R = @import("../input.zig").UTF16Range;
const Str = []const u8;
const eq = struct {
    fn is(a: Str, b: Str) bool {
        return std.mem.eql(u8, a, b);
    }
}.is;
pub const State = struct {
    mouse: p.Point = .{},
    mods: keys.Modifiers = .{},
    caps: keys.Capslock = .{},
    pressed: ?e.MouseButton = null,
    clicks: tr.ClickState = .{},
    ids: tr.TouchIds = .{},
    tap: ?struct { id: u32, pos: p.Point, height: f64 } = null,
    ime: mirror.ImeMirror = .{},
    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.ids.deinit(a);
        self.ime.deinit(a);
    }
};
fn send(w: anytype, event: e.PlatformInput) p.DispatchEventResult {
    return w.callbacks.input.invoke(.{&event}) orelse .{};
}
fn keyboard(w: anytype, op: h.Event, packet: h.Packet, mods: keys.Modifiers) !bool {
    const s = &w.events;
    const caps = keys.Capslock{ .on = packet.flags & 16 != 0 };
    if (!std.meta.eql(s.mods, mods) or caps.on != s.caps.on) {
        s.mods = mods;
        s.caps = caps;
        _ = send(w, .{ .modifiers_changed = .{ .modifiers = mods, .capslock = caps } });
    }
    const key = tr.keyName(packet.data);
    if (tr.modifierOnly(key)) return false;
    const apple = tr.appleKeyboard(w.owner.info.os);
    const ch = if (mods.control and apple) null else tr.keyChar(packet.text, mods);
    const stroke = keys.Keystroke{ .key = key, .key_char = ch, .modifiers = tr.keystrokeModifiers(key, mods, packet.flags & 128 != 0) };
    if (op == .key_up) return !send(w, .{ .key_up = .{ .keystroke = stroke } }).propagate;
    if (w.touch and s.ime.virtual and w.handler.value != null and !mods.platform and !mods.control and !mods.alt and
        (ch != null or eq(key, "backspace") or eq(key, "delete") or eq(key, "enter"))) return false;
    const result = send(w, .{
        .key_down = .{
            .keystroke = stroke,
            .is_held = packet.flags & 32 != 0,
            // Firefox also reports Option as AltGraph on Apple keyboards.
            .prefer_character_input = !apple and mods.alt and packet.flags & 256 != 0,
        },
    });
    defer w.syncIme();
    if (!result.propagate or s.ime.composing or packet.flags & 64 != 0) return true;
    if (tr.hardwareTextInput(mods, w.owner.info.os)) if (ch) |text| {
        if (w.borrowEditor()) |value| {
            var access = value;
            defer access.deinit();
            try access.handler.replaceTextInRange(null, text);
        }
        return true;
    };
    return false;
}
fn touch(w: anytype, op: h.Event, packet: h.Packet, position: p.Point) !bool {
    const s = &w.events;
    if (op == .down and packet.flags & 128 != 0 and s.ime.virtual) {
        s.ime.virtual = false;
        w.viewport.release(w.host);
        w.host.send(.ime, .{ .flags = 6 });
    }
    const id = switch (op) {
        .down => try s.ids.start(w.a, packet.id),
        .motion => s.ids.active(packet.id) orelse return true,
        .up, .cancel => s.ids.end(packet.id) orelse return true,
        else => return false,
    };
    if (op == .down and s.tap == null) s.tap = .{ .id = packet.id, .pos = position, .height = packet.extra };
    var completed = false;
    if (s.tap) |candidate| if (candidate.id == packet.id) {
        const dx = candidate.pos.x.value - position.x.value;
        const dy = candidate.pos.y.value - position.y.value;
        completed = op == .up and candidate.height == packet.extra;
        if (op == .cancel or op == .up or dx * dx + dy * dy > 64) s.tap = null;
    };
    const result = w.callbacks.input.invoke(.{&e.PlatformInput{ .touch = .{
        .id = id,
        .phase = switch (op) {
            .down => .started,
            .up => .ended,
            .cancel => .cancelled,
            else => .moved,
        },
        .position = position,
        .predicted_position = if (op == .motion and packet.flags & 64 != 0) .init(g.px(h.f(packet.w)), g.px(h.f(packet.h))) else null,
        .timestamp = if (packet.time > 0) h.timestamp(packet.time) else null,
    } }});
    if (completed and result != null and !result.?.default_prevented) {
        const show = blk: {
            var access = w.borrowEditor() orelse break :blk false;
            defer access.deinit();
            if (!access.handler.queryAcceptsTextInput() or !access.box.current()) break :blk false;
            const rect = access.handler.elementBounds() orelse break :blk false;
            break :blk access.box.current() and rect.contains(position);
        };
        if (show) w.showSoftKeyboard();
    }
    if (op == .up) w.syncIme();
    return true;
}
// A query or a commit can synchronously repaint the field. Keep the old
// editor alive, but do not issue further edits after it is superseded.
fn finishComposition(w: anytype, text: Str) !void {
    var access = w.borrowEditor() orelse return;
    defer access.deinit();
    if (access.handler.markedTextRange() != null and access.box.current())
        try access.handler.replaceTextInRange(null, text);
    if (access.box.current()) access.handler.unmarkText();
}

pub fn dispatch(w: anytype, op: h.Event, packet: h.Packet) !bool {
    const s = &w.events;
    const mods: keys.Modifiers = @bitCast(@as(u5, @truncate(packet.flags & 15)));
    switch (op) {
        .key_down, .key_up => return keyboard(w, op, packet, mods),
        .down, .up, .cancel, .motion, .leave, .wheel, .enter => {
            const pos = p.Point.init(g.px(h.f(packet.x)), g.px(h.f(packet.y)));
            s.mouse = pos;
            if (packet.flags & 32 != 0) return touch(w, op, packet, pos);
            s.mods = mods;
            switch (op) {
                .down => {
                    s.pressed = tr.button(packet.flags >> 8);
                    _ = send(w, .{ .mouse_down = .{ .button = s.pressed.?, .position = pos, .modifiers = mods, .click_count = s.clicks.register(pos, packet.time) } });
                    w.host.send(.focus, .{});
                },
                .up => {
                    s.pressed = null;
                    _ = send(w, .{ .mouse_up = .{ .button = tr.button(packet.flags >> 8), .position = pos, .modifiers = mods, .click_count = s.clicks.count } });
                    w.syncIme();
                },
                .motion => {
                    _ = send(w, .{ .mouse_move = .{ .position = pos, .pressed_button = s.pressed, .modifiers = mods } });
                },
                .leave => {
                    _ = send(w, .{ .mouse_exited = .{ .position = pos, .pressed_button = s.pressed, .modifiers = mods } });
                    w.hover(false);
                },
                .enter => w.hover(true),
                .cancel => s.pressed = null,
                .wheel => {
                    _ = send(w, .{ .scroll = .{ .position = pos, .modifiers = mods, .delta = tr.wheelScrollDelta(packet.id, h.f(packet.w), h.f(packet.h)) } });
                },
                else => unreachable,
            }
            return op != .enter and op != .leave;
        },
        .composition_start => s.ime.composing = true,
        .composition_update => {
            s.ime.composing = true;
            if (w.borrowEditor()) |value| {
                var access = value;
                defer access.deinit();
                try access.handler.replaceAndMarkTextInRange(null, packet.text, null);
            }
        },
        .composition_end => {
            s.ime.composing = false;
            try finishComposition(w, packet.data);
            try s.ime.adopt(w.a, packet.text, .init(@intFromFloat(packet.x), @intFromFloat(packet.y)));
            w.syncIme();
        },
        .before => {
            if (!s.ime.composing and (eq(packet.text, "insertLineBreak") or eq(packet.text, "insertParagraph"))) {
                const stroke = keys.Keystroke{ .key = "enter" };
                _ = send(w, .{ .key_down = .{ .keystroke = stroke } });
                _ = send(w, .{ .key_up = .{ .keystroke = stroke } });
                w.syncIme();
                return true;
            }
        },
        .sync, .input, .selection => {
            if (s.ime.composing or packet.flags & 64 != 0) return false;
            const sel = R.init(@intFromFloat(packet.x), @intFromFloat(packet.y));
            if (w.borrowEditor()) |value| {
                var access = value;
                var retry = false;
                defer if (retry) w.syncIme();
                defer access.deinit();
                switch (op) {
                    .input => try s.ime.importEdit(w.a, access.handler, packet.text, sel),
                    .selection => if (!s.ime.importSelection(access.handler, packet.text, sel)) {
                        s.ime.rejected = true;
                        retry = true;
                    },
                    .sync => try s.ime.sync(w.a, w.host, access.handler, packet.text, sel),
                    else => unreachable,
                }
            } else if (op == .sync) s.ime.clear(w.a, w.host);
        },
        .touch_end => if (s.ime.virtual) {
            w.host.send(.focus, .{});
        },
        else => {},
    }
    return false;
}

test "web input ownership stops composition after a reentrant editor change" {
    const t = std.testing;
    const Slot = @import("../input/slot.zig").HandlerSlot(p.AnyInputHandler);
    const Window = struct {
        slot: Slot = .{},
        replace_on_query: bool,
        drops: usize = 0,
        edits: usize = 0,
        unmarks: usize = 0,

        const Editor = struct {
            window: *ThisWindow,
            pub fn deinit(self: *@This()) void {
                self.window.drops += 1;
            }
            fn markedTextRange(self: *@This()) ?R {
                if (self.window.replace_on_query) std.debug.assert(self.window.slot.take() == null);
                return .init(0, 2);
            }
            fn replaceTextInRange(self: *@This(), _: ?R, text: Str) !void {
                try t.expectEqualStrings("😀", text);
                self.window.edits += 1;
                self.window.slot.replace(try .init(t.allocator, self.*));
                try t.expectEqual(0, self.window.drops);
            }
            fn unmarkText(self: *@This()) void {
                self.window.unmarks += 1;
            }
        };
        const Access = struct {
            handler: *Editor,
            box: Slot.Borrow,
            fn deinit(self: *@This()) void {
                self.box.deinit();
            }
        };
        fn borrowEditor(self: *@This()) ?Access {
            const box = self.slot.borrow() orelse return null;
            return .{ .handler = box.value.get(Editor).?, .box = box };
        }
        const ThisWindow = @This();
    };
    for ([_]bool{ true, false }) |during_query| {
        var w = Window{ .replace_on_query = during_query };
        defer w.slot.deinit();
        w.slot.replace(try .init(t.allocator, Window.Editor{ .window = &w }));
        try finishComposition(&w, "😀");
        try t.expectEqual(1, w.drops);
        try t.expectEqual(@intFromBool(!during_query), w.edits);
        try t.expectEqual(0, w.unmarks);
        try t.expectEqual(!during_query, w.slot.value != null);
    }
}
