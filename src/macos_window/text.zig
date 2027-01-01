//! NSTextInputClient and key dispatch. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform_macos/src/window.rs.
const std = @import("std");
const n = @import("native.zig");
const W = @import("../macos_window.zig").MacWindow;
const input = @import("../input.zig");
const events = @import("../macos_events.zig");
const interactive = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const Id = n.Id;
const Sel = n.Sel;
const Range = input.UTF16Range;
const Allocator = std.mem.Allocator;
const send = n.send;

/// Move-only type erasure of input.PlatformInputHandler for AppKit IMPs.
/// init moves the supplied handler on success. take recovers its original type.
pub const InputHandler = struct {
    context: Id,
    allocator: Allocator,
    vtable: *const VTable,
    fn identity(comptime T: type) *u8 {
        const Identity = struct {
            const Handler = T;
            var tag: u8 = 0;
        };
        return &Identity.tag;
    }
    const VTable = struct {
        identity: *u8,
        drop: *const fn (Id, Allocator) void,
        selected: *const fn (Id) ?input.UTF16Selection,
        marked: *const fn (Id) ?Range,
        bounds: *const fn (Id, Range) ?input.Bounds,
        index: *const fn (Id, input.Point) ?usize,
        text: *const fn (Id, Allocator, Range, *?Range) Allocator.Error!?[]u8,
        replace: *const fn (Id, ?Range, []const u8) Allocator.Error!void,
        mark: *const fn (Id, ?Range, []const u8, ?Range) Allocator.Error!void,
        unmark: *const fn (Id) void,
        hold: *const fn (Id) bool,
        prefer: *const fn (Id, ?*const keys.Keystroke) bool,
    };
    fn table(comptime T: type) *const VTable {
        const Adapter = struct {
            fn cast(ctx: Id) *T {
                return @ptrCast(@alignCast(ctx));
            }
            fn drop(ctx: Id, a: Allocator) void {
                cast(ctx).deinit();
                a.destroy(cast(ctx));
            }
            fn selected(ctx: Id) ?input.UTF16Selection {
                return cast(ctx).selectedTextRange(false);
            }
            fn marked(ctx: Id) ?Range {
                return cast(ctx).markedTextRange();
            }
            fn bounds(ctx: Id, r: Range) ?input.Bounds {
                return cast(ctx).boundsForRange(r);
            }
            fn index(ctx: Id, p: input.Point) ?usize {
                return cast(ctx).characterIndexForPoint(p);
            }
            fn text(ctx: Id, a: Allocator, r: Range, adj: *?Range) Allocator.Error!?[]u8 {
                return cast(ctx).textForRange(a, r, adj);
            }
            fn replace(ctx: Id, r: ?Range, v: []const u8) Allocator.Error!void {
                try cast(ctx).replaceTextInRange(r, v);
            }
            fn mark(ctx: Id, r: ?Range, v: []const u8, s: ?Range) Allocator.Error!void {
                try cast(ctx).replaceAndMarkTextInRange(r, v, s);
            }
            fn unmark(ctx: Id) void {
                cast(ctx).unmarkText();
            }
            fn hold(ctx: Id) bool {
                return cast(ctx).applePressAndHoldEnabled();
            }
            fn prefer(ctx: Id, key: ?*const keys.Keystroke) bool {
                return if (key) |k| cast(ctx).queryPrefersImeForKeystroke(k) else cast(ctx).queryPrefersImeForPrintableKeys();
            }
            const methods: VTable = .{
                .identity = identity(T),
                .drop = drop,
                .selected = selected,
                .marked = @This().marked,
                .bounds = bounds,
                .index = index,
                .text = text,
                .replace = replace,
                .mark = mark,
                .unmark = @This().unmark,
                .hold = hold,
                .prefer = prefer,
            };
        };
        return &Adapter.methods;
    }
    pub fn init(a: Allocator, handler: anytype) !InputHandler {
        const box = try a.create(@TypeOf(handler));
        box.* = handler;
        return .{ .context = box, .allocator = a, .vtable = table(@TypeOf(handler)) };
    }
    /// Adopt an existing platform box without allocating on each keystroke.
    pub fn fromBox(allocator: Allocator, ptr: anytype) InputHandler {
        return .{ .context = ptr, .allocator = allocator, .vtable = table(@TypeOf(ptr.*)) };
    }
    pub fn releaseBox(self: *InputHandler, comptime T: type) ?*T {
        if (self.vtable.identity != identity(T)) return null;
        const ptr: *T = @ptrCast(@alignCast(self.context));
        self.* = undefined;
        return ptr;
    }
    pub fn take(self: *InputHandler, comptime T: type) ?T {
        if (self.vtable.identity != identity(T)) return null;
        const box: *T = @ptrCast(@alignCast(self.context));
        const result = box.*;
        self.allocator.destroy(box);
        self.* = undefined;
        return result;
    }
    pub fn deinit(self: *InputHandler) void {
        self.vtable.drop(self.context, self.allocator);
        self.* = undefined;
    }
    pub fn markedTextRange(self: InputHandler) ?Range {
        return self.vtable.marked(self.context);
    }
    pub fn unmarkText(self: InputHandler) void {
        self.vtable.unmark(self.context);
    }
    pub fn replaceTextInRange(self: InputHandler, r: ?Range, v: []const u8) Allocator.Error!void {
        try self.vtable.replace(self.context, r, v);
    }
    pub fn applePressAndHoldEnabled(self: InputHandler) bool {
        return self.vtable.hold(self.context);
    }
    pub fn queryPrefersImeForKeystroke(self: InputHandler, key: *const keys.Keystroke) bool {
        return self.vtable.prefer(self.context, key);
    }
    pub fn queryPrefersImeForPrintableKeys(self: InputHandler) bool {
        return self.vtable.prefer(self.context, null);
    }
};

/// handleEvent: can synchronously call doCommandBySelector: and may enter
/// another event loop. Nest command contexts on the Zig stack.
pub const Command = struct { stroke: ?keys.Keystroke, handled: ?bool = null };
pub const State = struct {
    handler: @import("../input/slot.zig").HandlerSlot(InputHandler) = .{},
    previous: ?interactive.KeyDownEvent = null,
    command: ?*Command = null,

    pub fn deinit(self: *State, a: Allocator) void {
        self.handler.deinit();
        if (self.previous) |*key| key.keystroke.deinit(a);
        self.* = .{};
    }
    fn duplicate(self: *State, a: Allocator, key: interactive.KeyDownEvent, equivalent: bool) !bool {
        const old = self.previous;
        self.previous = null;
        defer if (old) |value| {
            var stroke = value.keystroke;
            stroke.deinit(a);
        };
        if (!equivalent) return if (old) |previous| previous.eql(key) else false;
        var copy = key;
        copy.keystroke = try key.keystroke.clone(a);
        self.previous = copy;
        return false;
    }
};

pub fn discard(w: *W) void {
    if (n.get(w.view, "inputContext")) |context| send(void, context, "discardMarkedText", .{});
}
pub fn unmark(w: *W) void {
    var borrow = w.text.handler.borrow() orelse return;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    h.unmarkText();
}
pub fn click(w: *W, event: Id) void {
    const context = n.get(w.view, "inputContext") orelse return;
    if (send(n.Bool, context, "handleEvent:", .{event}) != n.boolean(false)) return;
    if (marked(w) != null) {
        send(void, context, "discardMarkedText", .{});
        unmark(w);
    }
}
fn sendToIme(w: *W, event: Id) bool {
    if (w.closed) return false;
    const ctx = n.get(w.view, "inputContext") orelse return false;
    return send(n.Bool, ctx, "handleEvent:", .{event}) != n.boolean(false);
}
fn imeFirst(w: *W, stroke: *const keys.Keystroke) bool {
    var borrow = w.text.handler.borrow();
    defer if (borrow) |*b| b.finish(!w.closed);
    const h: ?*InputHandler = if (borrow) |*b| &b.value else null;
    return events.shouldSendKeyToImeFirst(stroke, h);
}
fn insertUnhandled(w: *W, key: *const interactive.KeyDownEvent) !bool {
    var borrow = w.text.handler.borrow() orelse return false;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    return events.insertUnhandledKey(key, @as(?*InputHandler, h));
}
fn keyEvent(w: *W, native: Id, equivalent: bool) !bool {
    var event = (try events.platformInputFromNative(w.allocator, native, w.contentSize().height)) orelse return false;
    defer event.deinit(w.allocator);
    if (event == .key_up) return w.pass(event);
    if (event != .key_down) return false;
    const key = event.key_down;
    if (try w.text.duplicate(w.allocator, key, equivalent)) return false;
    if (imeFirst(w, &key.keystroke)) {
        var command: Command = .{ .stroke = key.keystroke };
        const prev = w.text.command;
        w.text.command = &command;
        const consumed = sendToIme(w, native);
        w.text.command = prev;
        return command.handled orelse (consumed or w.pass(event));
    }
    if (w.pass(event) or try insertUnhandled(w, &key)) return true;
    if (equivalent and !key.keystroke.modifiers.eql(.functionKey())) return false;
    return sendToIme(w, native);
}
fn keyEquivalent(obj: Id, _: Sel, event: Id) callconv(.c) n.Bool {
    const w = W.acquire(obj) orelse return n.boolean(false);
    defer w.release();
    if (w.views.routing_equivalent) return n.boolean(false);
    const handled = keyEvent(w, event, true) catch |err| {
        w.report(err);
        return n.boolean(false);
    };
    if (handled) w.loop.afterInput(w);
    return n.boolean(handled);
}
fn handleKey(obj: Id, cmd: Sel, event: Id) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    _ = keyEvent(w, event, false) catch |err| {
        w.report(err);
        return;
    };
    if (cmd == n.sel("keyDown:")) w.loop.afterInput(w);
}
fn doCommand(obj: Id, _: Sel, _: Sel) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    const command = w.text.command orelse return;
    const stroke = command.stroke orelse return;
    command.stroke = null;
    if (w.ready("input")) command.handled = w.pass(.{ .key_down = .{ .keystroke = stroke } });
}
fn attributes(_: Id, _: Sel) callconv(.c) Id {
    return n.get(n.class("NSArray"), "array").?;
}
fn marked(w: *W) ?Range {
    var borrow = w.text.handler.borrow() orelse return null;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    return h.markedTextRange();
}
fn markedRange(obj: Id, _: Sel) callconv(.c) n.Range {
    const w = W.acquire(obj) orelse return .{};
    defer w.release();
    return .from(marked(w));
}
fn hasMarked(obj: Id, cmd: Sel) callconv(.c) n.Bool {
    return n.boolean(markedRange(obj, cmd).location != n.not_found);
}
fn selectedRange(obj: Id, _: Sel) callconv(.c) n.Range {
    const w = W.acquire(obj) orelse return .{};
    defer w.release();
    var borrow = w.text.handler.borrow() orelse return .{};
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    return .from((h.vtable.selected(h.context) orelse return .{}).range);
}
fn inputFrame(w: *W) n.Rect {
    var frame = n.frame(w.window);
    if (w.styleMask() & (1 << 15) == 0) frame.origin.y -= frame.size.height - send(n.Rect, w.window, "contentLayoutRect", .{}).size.height;
    return frame;
}
fn firstRect(obj: Id, _: Sel, range: n.Range, _: ?*n.Range) callconv(.c) n.Rect {
    const w = W.acquire(obj) orelse return .{};
    defer w.release();
    var borrow = w.text.handler.borrow() orelse return .{};
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    const frame = inputFrame(w);
    return n.toRect(h.vtable.bounds(h.context, range.utf16() orelse return .{}) orelse return .{}, frame);
}
fn indexForPoint(obj: Id, _: Sel, p: n.Point) callconv(.c) usize {
    const w = W.acquire(obj) orelse return n.not_found;
    defer w.release();
    var borrow = w.text.handler.borrow() orelse return n.not_found;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    const frame = inputFrame(w);
    return h.vtable.index(h.context, .init(.init(@floatCast(p.x - frame.origin.x)), .init(@floatCast(frame.size.height - (p.y - frame.origin.y))))) orelse n.not_found;
}
fn plain(text: Id) []const u8 {
    return n.bytes(if (n.is(text, "NSAttributedString")) n.get(text, "string") else text);
}
fn insert(obj: Id, _: Sel, text: Id, replacement: n.Range) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    var borrow = w.text.handler.borrow() orelse return;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    h.replaceTextInRange(replacement.utf16(), plain(text)) catch |err| w.report(err);
}
fn setMarked(obj: Id, _: Sel, text: Id, selection: n.Range, replacement: n.Range) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    var borrow = w.text.handler.borrow() orelse return;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    h.vtable.mark(h.context, replacement.utf16(), plain(text), selection.utf16()) catch |err| w.report(err);
}
fn unmarkText(obj: Id, _: Sel) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    unmark(w);
}
fn substring(obj: Id, _: Sel, proposed: n.Range, actual: ?*n.Range) callconv(.c) ?Id {
    const range = proposed.utf16() orelse return null;
    if (range.start == range.end) return null;
    const w = W.acquire(obj) orelse return null;
    defer w.release();
    var borrow = w.text.handler.borrow() orelse return null;
    defer borrow.finish(!w.closed);
    const h = &borrow.value;
    var adjusted: ?Range = null;
    const text = (h.vtable.text(h.context, w.allocator, range, &adjusted) catch |err| {
        w.report(err);
        return null;
    }) orelse return null;
    defer w.allocator.free(text);
    const str = n.ns(text) catch |err| {
        w.report(err);
        return null;
    };
    if (actual) |out| if (adjusted) |value| {
        if (!std.meta.eql(value, range)) out.* = .from(value);
    };
    return n.get(send(?Id, n.alloc("NSAttributedString"), "initWithString:", .{str}), "autorelease");
}
pub fn addMethods(c: Id) !void {
    try n.protocol(c, "NSTextInputClient");
    try n.add(c, "performKeyEquivalent:", &keyEquivalent, n.b ++ "@:@");
    try n.add(c, "keyDown:", &handleKey, "v@:@");
    try n.add(c, "keyUp:", &handleKey, "v@:@");
    try n.add(c, "validAttributesForMarkedText", &attributes, "@@:");
    try n.add(c, "hasMarkedText", &hasMarked, n.b ++ "@:");
    try n.add(c, "markedRange", &markedRange, n.range_encoding ++ "@:");
    try n.add(c, "selectedRange", &selectedRange, n.range_encoding ++ "@:");
    try n.add(c, "firstRectForCharacterRange:actualRange:", &firstRect, n.rect_encoding ++ "@:" ++ n.range_encoding ++ "^" ++ n.range_encoding);
    try n.add(c, "insertText:replacementRange:", &insert, "v@:@" ++ n.range_encoding);
    try n.add(c, "setMarkedText:selectedRange:replacementRange:", &setMarked, "v@:@" ++ n.range_encoding ++ n.range_encoding);
    try n.add(c, "unmarkText", &unmarkText, "v@:");
    try n.add(c, "attributedSubstringForProposedRange:actualRange:", &substring, "@@:" ++ n.range_encoding ++ "^" ++ n.range_encoding);
    try n.add(c, "doCommandBySelector:", &doCommand, "v@::");
    try n.add(c, "characterIndexForPoint:", &indexForPoint, "Q@:" ++ n.point_encoding);
}

test "macOS input ownership respects an empty repaint during unmark" {
    const Probe = struct {
        window: *W,
        drops: usize = 0,
        fn callback(raw: Id) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(self.window.takeInputHandler() == null);
            std.debug.assert(self.drops == 0);
        }
        fn drop(raw: Id, _: Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drops += 1;
        }
    };
    var win: W = undefined;
    win.closed = false;
    win.text = .{};
    var probe = Probe{ .window = &win };
    var table: InputHandler.VTable = undefined;
    table.unmark = Probe.callback;
    table.drop = Probe.drop;
    win.setInputHandler(.{ .context = &probe, .vtable = &table, .allocator = std.testing.allocator });
    defer win.text.deinit(std.testing.allocator);
    unmark(&win);
    try std.testing.expectEqual(1, probe.drops);
    try std.testing.expect(win.takeInputHandler() == null);
}
