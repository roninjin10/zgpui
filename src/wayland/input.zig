//! Zig rewrite under Apache-2.0 of pointer and text-input-v3 handling in
//! crates/gpui_platform_linux/src/linux/wayland/client.rs.
const std = @import("std");
const p = @import("../platform.zig");
const ev = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const px = @import("../geometry.zig").px;
const w = @import("protocol.zig");
const m = @import("model.zig");
const n = @import("native.zig");
const Range = @import("../input.zig").UTF16Range;
pub const Edit = union(enum) {
    insert: []const u8,
    pointer_commit: []const u8,
    /// An empty string cancels marked text without editing the selection.
    mark: struct { text: []const u8, selection: ?Range = null },
    unmark,
    delete,
};
/// Bind an application's concrete PlatformInputHandler through AnyInputHandler.
/// The handler remains owned by the window during each synchronous operation.
pub const InputBridge = struct {
    accepts: *const fn (p.AnyInputHandler) bool,
    area: *const fn (p.AnyInputHandler) ?p.Bounds,
    edit: *const fn (p.AnyInputHandler, Edit) anyerror!void,
    pub fn forHandler(comptime Handler: type) InputBridge {
        const Adapter = struct {
            fn accepts(h: p.AnyInputHandler) bool {
                return (h.get(Handler) orelse return false).queryAcceptsTextInput();
            }
            fn area(h: p.AnyInputHandler) ?p.Bounds {
                return (h.get(Handler) orelse return null).imeCandidateBounds();
            }
            fn edit(h: p.AnyInputHandler, value: Edit) !void {
                const target = h.get(Handler) orelse return error.WrongInputHandler;
                switch (value) {
                    .insert => |text| try target.replaceTextInRange(null, text),
                    .pointer_commit => |text| try target.commitTextOnPointerPress(text),
                    .mark => |v| {
                        if (v.text.len != 0) {
                            try target.replaceAndMarkTextInRange(null, v.text, v.selection);
                        } else if (target.markedTextRange() != null) {
                            // Cancelling composition is not a document deletion.
                            try target.replaceAndMarkTextInRange(null, "", null);
                        }
                    },
                    .unmark => target.unmarkText(),
                    .delete => if (target.markedTextRange()) |range| try target.replaceTextInRange(range, ""),
                }
            }
        };
        return .{ .accepts = Adapter.accepts, .area = Adapter.area, .edit = Adapter.edit };
    }
};
pub fn utf8ByteRangeToUtf16Range(text: []const u8, begin: i32, end: i32) ?Range {
    if (begin < 0 or end < begin or end > text.len) return null;
    if (!std.unicode.utf8ValidateSlice(text[0..@intCast(begin)]) or !std.unicode.utf8ValidateSlice(text[@intCast(begin)..@intCast(end)])) return null;
    const start = std.unicode.calcUtf16LeLen(text[0..@intCast(begin)]) catch return null;
    const len = std.unicode.calcUtf16LeLen(text[@intCast(begin)..@intCast(end)]) catch return null;
    return .init(start, start + len);
}
/// zwp_text_input_v3.content_hint. Version 1 has no action-key hint.
pub fn contentHint(config: @import("../input.zig").TextInputConfiguration) u32 {
    const completion = 1;
    const spellcheck = 2;
    var hint: u32 = switch (config.autocapitalize) {
        .none => 0,
        .words => 32, // titlecase
        .sentences => 4, // auto_capitalization
        .characters => 16, // uppercase
    };
    if (config.autocorrect or config.suggestions) hint |= spellcheck;
    if (config.suggestions) hint |= completion;
    return hint;
}

pub const Ime = struct {
    proxy: ?w.Obj = null,
    enabled: ?bool = null,
    sent_hint: u32 = 0,
    composing: bool = false,
    last_rect: ?m.Rect = null,
    // Preedit and done are separate protocol events. The seat's keyboard
    // focus can change, or its surface can disappear, between them.
    pending: ?Pending = null,
    const Pending = struct {
        owner: ?*anyopaque,
        text: ?[]u8 = null,
        selection: ?Range = null,
    };

    pub fn deinit(self: *Ime, a: std.mem.Allocator) void {
        self.cancelPreedit(a);
        w.release(self.proxy, 0);
        self.* = .{};
    }
    pub fn cancelPreedit(self: *Ime, a: std.mem.Allocator) void {
        self.composing = false;
        if (self.pending) |*value| {
            if (value.text) |text| a.free(text);
            // Consume the stale done without deleting another field's mark.
            value.* = .{ .owner = null };
        }
    }
    fn preedit(self: *Ime, a: std.mem.Allocator, focus: ?*anyopaque, value: ?[]const u8, begin: i32, end: i32) !void {
        self.cancelPreedit(a);
        self.pending = .{ .owner = null };
        const owner = focus orelse return;
        const text = if (value) |bytes| try a.dupe(u8, bytes) else null;
        self.pending = .{
            .owner = owner,
            .text = text,
            .selection = if (text) |bytes| utf8ByteRangeToUtf16Range(bytes, begin, end) else null,
        };
        self.composing = if (text) |bytes| bytes.len != 0 else false;
    }
    fn done(self: *Ime, c: anytype) ?p.Bounds {
        const pending = self.pending;
        self.pending = null;
        defer if (pending) |value| {
            if (value.text) |text| c.a.free(text);
        };
        const win = c.key_focus orelse {
            self.composing = false;
            return null;
        };
        if (pending) |value| {
            if (value.owner != @as(*anyopaque, win)) {
                self.composing = false;
                return null;
            }
            if (value.text) |text| {
                win.edit(.{ .mark = .{ .text = text, .selection = if (text.len == 0) null else value.selection } });
                return if (c.key_focus == win) win.imeArea() else null;
            }
        }
        self.composing = false;
        win.edit(.delete);
        return null;
    }
    fn transition(self: *Ime, a: std.mem.Allocator, enabled: bool, hint: u32, force: bool) bool {
        if (!force and self.enabled == enabled) {
            // A redundant enable restarts the IME and loses the preedit.
            if (!enabled or self.sent_hint == hint or self.composing) return false;
        }
        if (!enabled) self.cancelPreedit(a);
        self.enabled = enabled;
        self.sent_hint = if (enabled) hint else 0;
        self.last_rect = null;
        return true;
    }
    pub fn update(self: *Ime, c: anytype, enabled: bool, hint: u32) void {
        if (self.transition(c.a, enabled, hint, false)) self.sendState(c);
    }
    pub fn enable(self: *Ime, c: anytype, enabled: bool) void {
        const hint = if (c.key_focus) |win| win.content_hint else 0;
        if (self.transition(c.a, enabled, hint, true)) self.sendState(c);
    }
    fn sendState(self: *Ime, c: anytype) void {
        const obj = self.proxy orelse return;
        if (self.enabled.?) {
            w.send(obj, 1, &.{});
            w.send(obj, 5, &.{ .{ .u = self.sent_hint }, .{ .u = 0 } });
            if (c.key_focus) |win| if (win.imeArea()) |area| {
                self.last_rect = m.Rect.from(area);
                w.send(obj, 6, &self.last_rect.?.args());
            };
        } else {
            w.send(obj, 2, &.{});
        }
        w.send(obj, 7, &.{});
    }
    /// An unmatched done serial updates pending state only. The next matching
    /// serial must still commit the new rectangle.
    fn cursorRectangle(self: *Ime, area: p.Bounds, commit: bool) ?m.Rect {
        const r = m.Rect.from(area);
        if (commit) {
            if (self.last_rect) |old| if (std.meta.eql(old, r)) return null;
            self.last_rect = r;
        }
        return r;
    }
    pub fn position(self: *Ime, area: p.Bounds, commit: bool) void {
        const obj = self.proxy orelse return;
        const r = self.cursorRectangle(area, commit) orelse return;
        w.send(obj, 6, &r.args());
        if (commit) w.send(obj, 7, &.{});
    }
    pub fn event(self: *Ime, c: anytype, op: u32, args: [*]w.Arg) !void {
        switch (op) {
            0, 1 => self.enable(c, op == 0),
            2 => try self.preedit(c.a, c.key_focus, if (args[0].s != null) args[0].str() else null, args[1].i, args[2].i),
            3 => {
                self.composing = false;
                const win = c.key_focus orelse return;
                if (args[0].s == null) return;
                const text = args[0].str();
                if (text.len == 1) win.input(.{ .key_down = .{ .keystroke = .{ .key = text, .key_char = text } } }) else win.edit(.{ .insert = text });
            },
            5 => {
                const prev = c.serials.get(.input_method);
                c.serials.update(.input_method, args[0].u, null);
                if (self.done(c)) |area| self.position(area, prev == args[0].u);
            },
            else => {},
        }
    }
};
pub fn button(code: u32) ?ev.MouseButton {
    return switch (code) {
        0x110 => .left,
        0x111 => .right,
        0x112 => .middle,
        0x113, 0x116 => .{ .navigate = .back },
        0x114, 0x115 => .{ .navigate = .forward },
        else => null,
    };
}
pub fn point(x: w.Arg, y: w.Arg) p.Point {
    return .init(px(x.fixed()), px(y.fixed()));
}
pub const Pointer = struct {
    location: p.Point = .{},
    pressed: ?ev.MouseButton = null,
    first: bool = false,
    last_button: ?ev.MouseButton = null,
    last_position: p.Point = .{},
    last_at: std.Io.Timestamp = .zero,
    count: usize = 0,
    source: u32 = 0,
    lines: ?@import("../geometry.zig").Point(f32) = null,
    pixels: ?p.Point = null,
    pinch_scale: f32 = 1,
    pub fn click(self: *Pointer, b: ev.MouseButton, now: std.Io.Timestamp) void {
        const delta = self.location.sub(self.last_position);
        if (self.last_button != null and self.last_button.?.eql(b) and now.nanoseconds - self.last_at.nanoseconds < 400 * std.time.ns_per_ms and @abs(delta.x.value) <= 5 and @abs(delta.y.value) <= 5) {
            self.count +|= 1;
        } else self.count = 1;
        self.last_at = now;
        self.last_button = b;
        self.last_position = self.location;
        self.pressed = b;
    }
    pub fn axis(self: *Pointer, op: u32, axis_id: u32, value: w.Arg, shift: bool) void {
        if (axis_id > 1) return;
        const horizontal = shift or axis_id == 1;
        if (op == 4) {
            if (self.source == 0) return;
            var v = self.pixels orelse p.Point{};
            const amount = value.fixed() * -3;
            if (horizontal) v.x.value += amount else v.y.value += amount;
            self.pixels = v;
        } else {
            var v = self.lines orelse @import("../geometry.zig").Point(f32){};
            const amount = @as(f32, @floatFromInt(value.i)) * -3 / (if (op == 9) @as(f32, 120) else 1);
            if (horizontal) v.x += amount else v.y += amount;
            self.lines = v;
        }
    }
    pub fn scroll(self: *Pointer) ?ev.ScrollDelta {
        defer {
            self.lines = null;
            self.pixels = null;
        }
        if (self.pixels) |v| return .{ .pixels = v };
        if (self.lines) |v| return .{ .lines = v };
        return null;
    }
    pub fn pinch(self: *Pointer, c: anytype, op: u32, args: [*]w.Arg) void {
        const win = c.mouse_focus orelse return;
        const scale = if (op == 1) args[3].fixed() else 1;
        const delta = if (op == 1) scale - self.pinch_scale else 0;
        self.pinch_scale = scale;
        win.input(.{ .pinch = .{ .position = self.location, .modifiers = c.keyboard.mods, .delta = delta, .phase = switch (op) {
            0 => .started,
            1 => .moved,
            else => .ended,
        } } });
    }
    pub fn event(self: *Pointer, c: anytype, op: u32, args: [*]w.Arg) void {
        const mods = c.keyboard.mods;
        switch (op) {
            0 => {
                c.serials.update(.mouse_enter, args[0].u, null);
                self.location = point(args[2], args[3]);
                self.pressed = null;
                c.mouse_focus = c.fromSurface(args[1].o);
                const win = c.mouse_focus orelse return;
                self.first = false;
                c.cursor.hidden = false;
                c.applyCursor();
                win.hover(true);
                if (c.mouse_focus == win) win.input(.{ .mouse_move = .{ .position = self.location, .modifiers = mods } });
            },
            1 => {
                const win = c.mouse_focus orelse return;
                var guard = win.handle.clone();
                defer guard.deinit();
                c.mouse_focus = null;
                c.cursor.hidden = false;
                const old = self.location;
                const held = self.pressed;
                self.location = .{};
                self.pressed = null;
                win.input(.{ .mouse_exited = .{ .position = old, .pressed_button = held, .modifiers = mods } });
                win.hover(false);
            },
            2 => {
                const win = c.mouse_focus orelse return;
                self.location = point(args[1], args[2]);
                c.restoreCursor();
                if (win.blocked()) {
                    c.cursor.style = .arrow;
                    c.applyCursor();
                }
                if (c.key_focus == win) self.first = false;
                win.input(.{ .mouse_move = .{ .position = self.location, .pressed_button = self.pressed, .modifiers = mods } });
            },
            3 => {
                if (args[3].u == 1) c.serials.update(.mouse_press, args[0].u, if (c.mouse_focus) |win| win.surface else null);
                const b = button(args[2].u) orelse return;
                const win = c.mouse_focus orelse return;
                if (args[3].u == 1) {
                    if (c.key_focus) |focused| {
                        if (c.ime.composing and c.ime.proxy != null) {
                            c.ime.enable(c, false);
                            c.ime.enable(c, true);
                            if (c.key_focus == focused) focused.edit(.unmark);
                        } else c.keyboard.commitOnClick(c, focused);
                    }
                    if (c.mouse_focus != win) return;
                    self.click(b, n.now());
                    const first = self.first;
                    self.first = false;
                    win.input(.{ .mouse_down = .{ .position = self.location, .button = b, .click_count = self.count, .first_mouse = first, .modifiers = mods } });
                } else if (args[3].u == 0) {
                    self.pressed = null;
                    win.input(.{ .mouse_up = .{ .position = self.location, .button = b, .click_count = self.count, .modifiers = mods } });
                }
            },
            4 => self.axis(op, args[1].u, args[2], mods.shift),
            5 => if (self.scroll()) |delta| {
                if (c.mouse_focus) |win| win.input(.{ .scroll = .{ .position = self.location, .modifiers = mods, .delta = delta } });
            },
            6 => self.source = args[0].u,
            8, 9 => self.axis(op, args[0].u, args[1], mods.shift),
            else => {},
        }
    }
};
test "Wayland UTF-8 preedit byte boundaries convert to UTF-16 including surrogate pairs" {
    const convert = utf8ByteRangeToUtf16Range;
    try std.testing.expectEqual(Range.init(1, 4), convert("a猫😀a", 1, 8).?);
    try std.testing.expectEqual(Range.caret(2), convert("😀", 4, 4).?);
    try std.testing.expectEqual(Range.init(0, 3), convert("abc", 0, 3).?);
    for ([_][2]i32{ .{ -1, 0 }, .{ 0, -1 }, .{ 0, 4 }, .{ 2, 1 }, .{ 0, 1 }, .{ 1, 3 } }) |pair| try std.testing.expect(convert("猫", pair[0], pair[1]) == null);
}
test "Wayland IME deduplicates committed protocol coordinates across done serials" {
    var ime: Ime = .{};
    var area = p.Bounds.init(.init(px(10.25), px(20.25)), .init(px(1), px(18.75)));
    const initial = ime.cursorRectangle(area, true).?;
    try std.testing.expectEqual(m.Rect{ .x = 10, .y = 20, .width = 1, .height = 18 }, initial);
    area.origin.x = px(10.75);
    try std.testing.expect(ime.cursorRectangle(area, true) == null);
    area.origin.x = px(20);
    try std.testing.expectEqual(20, ime.cursorRectangle(area, false).?.x);
    try std.testing.expectEqual(initial, ime.last_rect.?);
    try std.testing.expectEqual(20, ime.cursorRectangle(area, true).?.x);
    try std.testing.expect(ime.cursorRectangle(area, true) == null);
}
test "Wayland fractional wheel, shifted continuous precedence, click distance and time" {
    var state: Pointer = .{};
    state.axis(9, 0, .{ .i = 60 }, false);
    state.axis(4, 0, .{ .i = 256 }, false);
    try std.testing.expectEqual(-1.5, state.scroll().?.lines.y);
    state.source = 1;
    state.axis(8, 1, .{ .i = 2 }, false);
    state.axis(4, 0, .{ .i = 128 }, true);
    try std.testing.expectEqual(-1.5, state.scroll().?.pixels.x.value);
    try std.testing.expect(state.scroll() == null);
    state.click(.left, .zero);
    state.location = .init(px(5), px(-5));
    state.click(.left, .fromNanoseconds(399999999));
    try std.testing.expectEqual(2, state.count);
    state.click(.left, .fromNanoseconds(799999999));
    try std.testing.expectEqual(1, state.count);
    try std.testing.expect(button(0x113).?.eql(.{ .navigate = .back }) and button(1) == null);
}

test "Wayland typed AnyInputHandler bridge edits marked ranges only and retains ownership" {
    const Handler = struct {
        const Self = @This();
        marked: ?Range = null,
        edits: usize = 0,
        deleted: ?Range = null,
        last: []const u8 = "",
        fn queryAcceptsTextInput(_: *Self) bool {
            return true;
        }
        fn imeCandidateBounds(_: *Self) ?p.Bounds {
            return .{ .origin = .init(px(7), px(3)) };
        }
        fn markedTextRange(self: *Self) ?Range {
            return self.marked;
        }
        fn replaceTextInRange(self: *Self, range: ?Range, text: []const u8) !void {
            self.edits += 1;
            self.last = text;
            self.deleted = range;
            self.marked = null;
        }
        fn replaceAndMarkTextInRange(self: *Self, _: ?Range, text: []const u8, selection: ?Range) !void {
            self.edits += 1;
            self.last = text;
            self.marked = selection;
        }
        fn unmarkText(self: *Self) void {
            self.marked = null;
        }
        fn commitTextOnPointerPress(self: *Self, text: []const u8) !void {
            try self.replaceTextInRange(null, text);
        }
    };
    const bridge = InputBridge.forHandler(Handler);
    var owned = try p.AnyInputHandler.init(std.testing.allocator, Handler{});
    defer owned.deinit();
    const handler = owned.get(Handler).?;
    try std.testing.expect(bridge.accepts(owned) and bridge.area(owned).?.origin.x.value == 7);
    try bridge.edit(owned, .delete);
    try bridge.edit(owned, .{ .mark = .{ .text = "", .selection = .init(0, 0) } });
    try std.testing.expectEqual(0, handler.edits);
    try bridge.edit(owned, .{ .mark = .{ .text = "kan", .selection = .init(0, 3) } });
    try bridge.edit(owned, .{ .mark = .{ .text = "", .selection = .init(0, 0) } });
    try std.testing.expectEqual(2, handler.edits);
    try std.testing.expect(handler.marked == null and handler.deleted == null);
    try std.testing.expectEqualStrings("", handler.last);
    try bridge.edit(owned, .{ .mark = .{ .text = "" } });
    try std.testing.expectEqual(2, handler.edits);
    try bridge.edit(owned, .{ .mark = .{ .text = "😀", .selection = .init(0, 2) } });
    try bridge.edit(owned, .delete);
    try std.testing.expectEqual(Range.init(0, 2), handler.deleted.?);
    try bridge.edit(owned, .{ .pointer_commit = "´" });
    try std.testing.expectEqualStrings("´", handler.last);
    var wrong = try p.AnyInputHandler.init(std.testing.allocator, struct {}{});
    defer wrong.deinit();
    try std.testing.expectError(error.WrongInputHandler, bridge.edit(wrong, .unmark));
}

test "Wayland pinch reports deltas from successive absolute fixed-point scales" {
    const Receiver = struct {
        delta: f32 = 0,
        phase: ev.TouchPhase = .ended,
        pub fn input(self: *@This(), value: ev.PlatformInput) void {
            self.delta = value.pinch.delta;
            self.phase = value.pinch.phase;
        }
    };
    var receiver: Receiver = .{};
    const client = struct { mouse_focus: ?*Receiver, keyboard: struct { mods: keys.Modifiers = .{} } = .{} }{ .mouse_focus = &receiver };
    var pointer: Pointer = .{};
    var args: [5]w.Arg = @splat(.{ .i = 0 });
    pointer.pinch(&client, 0, &args);
    try std.testing.expectEqual(.started, receiver.phase);
    args[3].i = 320;
    pointer.pinch(&client, 1, &args);
    try std.testing.expectEqual(0.25, receiver.delta);
    args[3].i = 288;
    pointer.pinch(&client, 1, &args);
    try std.testing.expectEqual(-0.125, receiver.delta);
    pointer.pinch(&client, 2, &args);
    try std.testing.expectEqual(.ended, receiver.phase);
    try std.testing.expectEqual(1, pointer.pinch_scale);
}

test "Wayland IME preedit belongs to its focused window until done" {
    const t = std.testing;
    const Probe = struct {
        marks: usize = 0,
        deletes: usize = 0,
        selection: ?Range = null,
        fn edit(self: *@This(), value: Edit) void {
            switch (value) {
                .mark => |mark| {
                    self.marks += 1;
                    self.selection = mark.selection;
                },
                .delete => self.deletes += 1,
                else => unreachable,
            }
        }
        fn imeArea(_: *@This()) ?p.Bounds {
            return null;
        }
    };
    var a: Probe = .{};
    var b: Probe = .{};
    var client: struct { a: std.mem.Allocator, key_focus: ?*Probe } = .{ .a = t.allocator, .key_focus = &a };
    var ime: Ime = .{};
    defer ime.cancelPreedit(t.allocator);
    try ime.preedit(t.allocator, &a, "話😀", 3, 7);
    client.key_focus = &b;
    _ = ime.done(&client);
    try t.expectEqual(0, b.marks + b.deletes);
    try t.expect(!ime.composing and ime.pending == null);
    try ime.preedit(t.allocator, &b, "話😀", 3, 7);
    ime.cancelPreedit(t.allocator);
    _ = ime.done(&client);
    try t.expectEqual(0, b.marks + b.deletes);
    try ime.preedit(t.allocator, &b, "話😀", 3, 7);
    _ = ime.done(&client);
    try t.expectEqual(1, b.marks);
    try t.expectEqual(Range.init(1, 3), b.selection.?);
    try t.expect(ime.composing);
    try ime.preedit(t.allocator, &b, "", 0, 0);
    try t.expect(!ime.composing);
    _ = ime.done(&client);
    try t.expectEqual(2, b.marks);
    try t.expect(b.selection == null);
    try t.expectEqual(0, b.deletes);
    try ime.preedit(t.allocator, &b, null, -1, -1);
    try t.expect(!ime.composing);
    _ = ime.done(&client);
    try t.expectEqual(1, b.deletes);
    try t.expect(!ime.composing);
    try ime.preedit(t.allocator, &b, "x", 0, 1);
    client.key_focus = null;
    _ = ime.done(&client);
    try t.expect(!ime.composing and ime.pending == null);
}

test "Wayland content hints combine correction, suggestions and capitalization independently" {
    const t = std.testing;
    try t.expectEqual(0, contentHint(.{}));
    const caps = @import("../input.zig").Autocapitalize;
    for ([_]caps{ .none, .words, .sentences, .characters }, [_]u32{ 0, 32, 4, 16 }) |cap, mask| {
        for (0..4) |bits| {
            const expected = mask | ([_]u32{ 0, 2, 3, 3 })[bits];
            try t.expectEqual(expected, contentHint(.{
                .autocapitalize = cap,
                .autocorrect = bits & 1 != 0,
                .suggestions = bits & 2 != 0,
                .input_action = .send,
            }));
        }
    }
}

test "Wayland IME defers hint changes during composition but disables immediately" {
    const t = std.testing;
    var ime = Ime{};
    try t.expect(ime.transition(t.allocator, false, 0, false));
    try t.expectEqual(false, ime.enabled.?);
    try t.expect(ime.transition(t.allocator, true, 32, false));
    ime.last_rect = .{ .x = 4, .y = 5, .width = 1, .height = 2 };
    try t.expect(!ime.transition(t.allocator, true, 32, false));
    try t.expect(ime.last_rect != null);
    ime.composing = true;
    try t.expect(!ime.transition(t.allocator, true, 3, false));
    try t.expectEqual(32, ime.sent_hint);
    try t.expect(ime.last_rect != null);
    ime.composing = false;
    try t.expect(ime.transition(t.allocator, true, 3, false));
    try t.expectEqual(3, ime.sent_hint);
    try t.expect(ime.last_rect == null);
    ime.composing = true;
    try t.expect(ime.transition(t.allocator, false, 3, false));
    try t.expect(!ime.composing and !ime.enabled.?);
}
