//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/xim_handler.rs
//! and the IME delivery paths of x11/{client,window}.rs. Xlib owns XIM wire
//! negotiation and filtering. Preedit deltas are indexed by characters.
const std = @import("std");
const n = @import("native.zig");
const p = @import("../platform.zig");
const Allocator = std.mem.Allocator;
pub const IM = opaque {};
const IC = opaque {};
const Callback = extern struct { client_data: *anyopaque, callback: *const fn (*IC, *anyopaque, ?*anyopaque) callconv(.c) c_int };
const Text = extern struct { length: u16, feedback: ?[*]c_ulong, wide: c_int, string: extern union { mb: ?[*]const u8, wc: ?[*]const u32 } };
const Draw = extern struct { caret: c_int, first: c_int, length: c_int, text: ?*Text };
const Point = extern struct { x: i16, y: i16 };
extern fn XOpenIM(*n.Display, ?*anyopaque, ?[*:0]const u8, ?[*:0]const u8) ?*IM;
extern fn XCloseIM(*IM) c_int;
extern fn XSetIMValues(*IM, ...) ?[*:0]const u8;
extern fn XSetLocaleModifiers([*:0]const u8) ?[*:0]const u8;
extern fn XCreateIC(*IM, ...) ?*IC;
extern fn XDestroyIC(*IC) void;
extern fn XSetICFocus(*IC) void;
extern fn XUnsetICFocus(*IC) void;
extern fn XSetICValues(*IC, ...) ?[*:0]const u8;
extern fn XGetICValues(*IC, ...) ?[*:0]const u8;
extern fn Xutf8ResetIC(*IC) ?[*:0]u8;
extern fn XVaCreateNestedList(c_int, ...) ?*anyopaque;
extern fn Xutf8LookupString(*IC, *n.Key, [*]u8, c_int, *c_ulong, *c_int) c_int;
pub extern fn XFilterEvent(*n.Event, n.Xid) c_int;
const end: ?*anyopaque = null;

pub const Edit = union(enum) {
    insert: []const u8,
    mark: []const u8,
    commit_on_pointer: []const u8,
    clear_marked,
    unmark,
    delete_marked,
    pub fn preedit(text: []const u8) Edit {
        return if (text.len == 0) .clear_marked else .{ .mark = text };
    }
};
/// p.AnyInputHandler holds a concrete input.PlatformInputHandler specialized
/// for the application. Recover that exact type before dispatching edits.
pub const InputBridge = struct {
    edit: *const fn (p.AnyInputHandler, Edit) anyerror!void,
    area: *const fn (p.AnyInputHandler) ?p.Bounds,
    pub fn forHandler(comptime Handler: type) InputBridge {
        const Ops = struct {
            fn apply(any: p.AnyInputHandler, change: Edit) !void {
                const h = any.get(Handler) orelse return error.WrongInputHandler;
                switch (change) {
                    .insert => |text| try h.replaceTextInRange(null, text),
                    .mark => |text| try h.replaceAndMarkTextInRange(null, text, null),
                    .commit_on_pointer => |text| try h.commitTextOnPointerPress(text),
                    .clear_marked => if (h.markedTextRange() != null) try h.replaceAndMarkTextInRange(null, "", null),
                    .delete_marked => if (h.markedTextRange()) |range| try h.replaceTextInRange(range, ""),
                    .unmark => h.unmarkText(),
                }
            }
            fn bounds(any: p.AnyInputHandler) ?p.Bounds {
                const h = any.get(Handler) orelse return null;
                const selection = h.selectedTextRange(true) orelse return null;
                return h.boundsForRange(selection.range);
            }
        };
        return .{ .edit = Ops.apply, .area = Ops.bounds };
    }
};

fn byteOffset(text: []const u8, count: usize) usize {
    var i: usize = 0;
    for (0..count) |_| {
        if (i >= text.len) break;
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    return @min(i, text.len);
}
pub const Preedit = struct {
    bytes: std.ArrayList(u8) = .empty,
    changed: bool = false,
    pub fn replace(self: *Preedit, a: Allocator, first: usize, length: usize, text: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        const start = byteOffset(self.bytes.items, first);
        const len = byteOffset(self.bytes.items[start..], length);
        try self.bytes.replaceRange(a, start, len, text);
        self.changed = true;
    }
    pub fn clear(self: *Preedit) void {
        self.bytes.clearRetainingCapacity();
        self.changed = true;
    }
    pub fn deinit(self: *Preedit, a: Allocator) void {
        self.bytes.deinit(a);
    }
};

/// Each context is pinned inside its window. Never call into GPUI from
/// within Xlib. The event pump delivers buffered changes after XFilterEvent.
pub const XimHandler = struct {
    allocator: Allocator,
    ic: ?*IC = null,
    preedit: Preedit = .{},
    composing: bool = false,
    kept: ?[]u8 = null,
    pressed_at: u32 = 0,
    failure: ?anyerror = null,

    fn discardKept(self: *XimHandler) void {
        if (self.kept) |text| self.allocator.free(text);
        self.kept = null;
    }

    pub fn keepOnPress(self: *XimHandler, timestamp: u32) void {
        self.discardKept();
        self.pressed_at = timestamp;
        self.kept = self.preedit.bytes.toOwnedSlice(self.allocator) catch null;
    }

    pub fn keyReturned(self: *XimHandler, timestamp: u32) void {
        if (timestamp != 0 and @as(i32, @bitCast(timestamp -% self.pressed_at)) > 0) self.discardKept();
    }

    pub fn duplicateCommit(self: *XimHandler, text: []const u8) bool {
        defer self.discardKept();
        return std.mem.eql(u8, self.kept orelse return false, text);
    }

    /// The slot must stay at a stable address. An IM server disconnect
    /// invalidates the IM as well as its ICs without an explicit close.
    pub fn open(d: *n.Display, slot: *?*IM) void {
        _ = XSetLocaleModifiers("");
        slot.* = XOpenIM(d, null, null, null);
        const im = slot.* orelse return;
        var callback = extern struct {
            data: *?*IM,
            callback: *const fn (*IM, *?*IM, ?*anyopaque) callconv(.c) void,
        }{ .data = slot, .callback = disconnected };
        _ = XSetIMValues(im, "destroyCallback", &callback, end);
    }
    fn disconnected(_: *IM, slot: *?*IM, _: ?*anyopaque) callconv(.c) void {
        slot.* = null;
    }
    pub fn close(im: *IM) void {
        _ = XCloseIM(im);
    }
    pub fn attach(self: *XimHandler, im: *IM, win: u32) c_long {
        var begin = Callback{ .client_data = self, .callback = start };
        var update = Callback{ .client_data = self, .callback = draw };
        var finish = Callback{ .client_data = self, .callback = done };
        var cursor = Callback{ .client_data = self, .callback = caret };
        if (XVaCreateNestedList(0, "preeditStartCallback", &begin, "preeditDrawCallback", &update, "preeditDoneCallback", &finish, "preeditCaretCallback", &cursor, end)) |list| {
            defer _ = n.XFree(list);
            self.ic = XCreateIC(im, "inputStyle", @as(c_ulong, 0x402), "clientWindow", @as(n.Xid, win), "focusWindow", @as(n.Xid, win), "preeditAttributes", list, end);
        }
        // Some servers expose only XIMPreeditNothing. The local fallback
        // compose table is still available if neither style is accepted.
        if (self.ic == null) self.ic = XCreateIC(im, "inputStyle", @as(c_ulong, 0x408), "clientWindow", @as(n.Xid, win), "focusWindow", @as(n.Xid, win), end);
        var mask: c_long = 0;
        if (self.ic) |ic| {
            var death = Callback{ .client_data = self, .callback = destroyed };
            _ = XSetICValues(ic, "destroyCallback", &death, end);
            _ = XGetICValues(ic, "filterEvents", &mask, end);
        }
        return mask;
    }
    pub fn deinit(self: *XimHandler) void {
        if (self.ic) |ic| XDestroyIC(ic);
        self.discardKept();
        self.preedit.deinit(self.allocator);
    }
    pub fn focus(self: *XimHandler, active: bool) void {
        if (self.ic) |ic| if (active) XSetICFocus(ic) else XUnsetICFocus(ic);
    }
    pub fn reset(self: *XimHandler) void {
        if (self.ic) |ic| if (Xutf8ResetIC(ic)) |text| {
            _ = n.XFree(text);
        };
        self.composing = false;
        self.preedit.clear();
        self.preedit.changed = false;
    }
    pub fn position(self: *XimHandler, bounds: p.Bounds, scale: f32) void {
        const ic = self.ic orelse return;
        const point = bounds.origin.add(bounds.size.toPoint()).toDevicePixels(scale);
        var spot = Point{ .x = std.math.lossyCast(i16, point.x.value), .y = std.math.lossyCast(i16, point.y.value) };
        const nested = XVaCreateNestedList(0, "spotLocation", &spot, end) orelse return;
        defer _ = n.XFree(nested);
        _ = XSetICValues(ic, "preeditAttributes", nested, end);
    }
    /// XLookupBoth normally represents an unfiltered ordinary key. Let
    /// XKB supply its physical binding and GPUI decide whether to insert.
    pub fn lookup(self: *XimHandler, key: *n.Key) !?[]u8 {
        const ic = self.ic orelse return null;
        var buf: [128]u8 = undefined;
        var status: c_int = 0;
        var sym: c_ulong = 0;
        var count = Xutf8LookupString(ic, key, &buf, buf.len, &sym, &status);
        var large: ?[]u8 = null;
        defer if (large) |v| self.allocator.free(v);
        if (status == -1 and count > 0) {
            large = try self.allocator.alloc(u8, @intCast(count));
            count = Xutf8LookupString(ic, key, large.?.ptr, count, &sym, &status);
        }
        if (count <= 0 or (status != 2 and !(status == 4 and (self.composing or key.code == 0)))) return null;
        const buffer: []u8 = large orelse buf[0..];
        if (count > buffer.len) return error.XimOverflow;
        const data = buffer[0..@intCast(count)];
        if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidUtf8;
        self.composing = false;
        return try self.allocator.dupe(u8, data);
    }

    fn destroyed(_: *IC, ptr: *anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *XimHandler = @ptrCast(@alignCast(ptr));
        self.ic = null;
        self.composing = false;
        self.preedit.clear();
        return 0;
    }
    fn start(_: *IC, ptr: *anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *XimHandler = @ptrCast(@alignCast(ptr));
        self.composing = true;
        return -1;
    }
    fn done(_: *IC, ptr: *anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *XimHandler = @ptrCast(@alignCast(ptr));
        self.preedit.clear();
        self.composing = false;
        return 0;
    }
    fn caret(_: *IC, _: *anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        return 0;
    }
    fn draw(_: *IC, ptr: *anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const self: *XimHandler = @ptrCast(@alignCast(ptr));
        const change: *Draw = @ptrCast(@alignCast(data orelse return 0));
        self.apply(change) catch |err| {
            self.failure = err;
        };
        return 0;
    }
    fn apply(self: *XimHandler, change: *Draw) !void {
        var converted: std.ArrayList(u8) = .empty;
        defer converted.deinit(self.allocator);
        var text: []const u8 = "";
        if (change.text) |payload| {
            if (payload.wide != 0) {
                const chars = payload.string.wc orelse return;
                for (chars[0..payload.length]) |code| {
                    var buf: [4]u8 = undefined;
                    const len = try std.unicode.utf8Encode(std.math.cast(u21, code) orelse return error.InvalidCodepoint, &buf);
                    try converted.appendSlice(self.allocator, buf[0..len]);
                }
                text = converted.items;
            } else if (payload.string.mb) |mb| {
                // XIMText.length counts characters. Neither representation
                // needs to have a sentinel after the final character.
                var len: usize = 0;
                for (0..payload.length) |_| {
                    if (mb[len] == 0) break;
                    len += try std.unicode.utf8ByteSequenceLength(mb[len]);
                }
                text = mb[0..len];
            } else if (payload.feedback != null) return;
        }
        try self.preedit.replace(self.allocator, @intCast(@max(0, change.first)), @intCast(@max(0, change.length)), text);
        self.composing = self.preedit.bytes.items.len != 0;
        if (self.composing) self.discardKept();
    }
};

test "XIM splice counts Unicode scalars and preserves previous data on invalid input" {
    var pre: Preedit = .{};
    defer pre.deinit(std.testing.allocator);
    try pre.replace(std.testing.allocator, 0, 0, "a😀漢字");
    try pre.replace(std.testing.allocator, 1, 2, "ø");
    try std.testing.expectError(error.InvalidUtf8, pre.replace(std.testing.allocator, 0, 1, "\xff"));
    try std.testing.expectEqualStrings("aø字", pre.bytes.items);
    try pre.replace(std.testing.allocator, 0, 99, "");
    try std.testing.expect(Edit.preedit(pre.bytes.items) == .clear_marked);
}

test "XIM only suppresses one matching reset commit before a later key" {
    var handler = XimHandler{ .allocator = std.testing.allocator };
    defer handler.preedit.deinit(handler.allocator);
    defer handler.discardKept();
    try handler.preedit.replace(handler.allocator, 0, 0, "kana");
    handler.keepOnPress(0xffffffff);
    handler.keyReturned(0);
    try std.testing.expect(handler.duplicateCommit("kana"));
    try std.testing.expect(!handler.duplicateCommit("kana"));
    try handler.preedit.replace(handler.allocator, 0, 0, "kana");
    handler.keepOnPress(0xffffffff);
    handler.keyReturned(1);
    try std.testing.expect(!handler.duplicateCommit("kana"));
}

test "late XIM clear cannot erase a new selection" {
    const Field = struct {
        marked: bool = false,
        edits: usize = 0,
        pub fn markedTextRange(self: *@This()) ?usize {
            return if (self.marked) 1 else null;
        }
        pub fn selectedTextRange(_: *@This(), _: bool) ?struct { range: usize } {
            return .{ .range = 1 };
        }
        pub fn boundsForRange(_: *@This(), _: usize) ?p.Bounds {
            return .{};
        }
        pub fn replaceTextInRange(self: *@This(), _: ?usize, _: []const u8) !void {
            self.edits += 1;
            self.marked = false;
        }
        pub fn replaceAndMarkTextInRange(self: *@This(), _: ?usize, text: []const u8, _: ?usize) !void {
            self.edits += 1;
            self.marked = text.len > 0;
        }
        pub fn commitTextOnPointerPress(self: *@This(), text: []const u8) !void {
            try self.replaceTextInRange(null, text);
        }
        pub fn unmarkText(self: *@This()) void {
            self.marked = false;
        }
    };
    const ops = InputBridge.forHandler(Field);
    var handler = try p.AnyInputHandler.init(std.testing.allocator, Field{});
    defer handler.deinit();
    try ops.edit(handler, Edit.preedit("一"));
    try ops.edit(handler, .unmark);
    try ops.edit(handler, Edit.preedit(""));
    try std.testing.expectEqual(1, handler.get(Field).?.edits);
    try ops.edit(handler, Edit.preedit("二"));
    try ops.edit(handler, .delete_marked);
    try std.testing.expectEqual(3, handler.get(Field).?.edits);
    try std.testing.expect(ops.area(handler) != null);
}

test "counted XIM wide and multibyte draw callbacks splice without a sentinel" {
    var handler = XimHandler{ .allocator = std.testing.allocator };
    defer handler.preedit.deinit(handler.allocator);
    const scalars = [_]u32{ 'α', '😺', '!', 'x' };
    var payload = Text{ .length = 3, .feedback = null, .wide = 1, .string = .{ .wc = &scalars } };
    var draw = Draw{ .caret = 0, .first = 0, .length = 0, .text = &payload };
    try handler.apply(&draw);
    try std.testing.expectEqualStrings("α😺!", handler.preedit.bytes.items);
    const bytes = [_]u8{ 0xe6, 0xbc, 0xa2, 0x61, 0xff };
    payload.wide = 0;
    payload.string = .{ .mb = &bytes };
    payload.length = 2;
    draw.first = 1;
    draw.length = 1;
    try handler.apply(&draw);
    try std.testing.expectEqualStrings("α漢a!", handler.preedit.bytes.items);
    draw.text = null;
    draw.first = 0;
    draw.length = 4;
    try handler.apply(&draw);
    try std.testing.expect(!handler.composing and handler.preedit.changed);
}
