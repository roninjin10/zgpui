//! Zig rewrite under Apache-2.0 of keyboard text delivery and IMM32 handling
//! in crates/gpui_platform_windows/src/window/events.rs (8033604e).
const std = @import("std");
const p = @import("../platform.zig");
const w = @import("win32.zig");
const Item = @import("../clipboard.zig").ClipboardItem;
const Range = @import("../input.zig").UTF16Range;
const H = w.Handle;
const Allocator = std.mem.Allocator;
const Handler = p.AnyInputHandler;
extern "imm32" fn ImmGetContext(H) callconv(w.cc) ?H;
extern "imm32" fn ImmReleaseContext(H, H) callconv(w.cc) i32;
extern "imm32" fn ImmGetCompositionStringW(H, u32, ?H, u32) callconv(w.cc) i32;
extern "imm32" fn ImmSetCompositionWindow(H, *const Composition) callconv(w.cc) i32;
extern "imm32" fn ImmSetCandidateWindow(H, *const Candidate) callconv(w.cc) i32;
extern "imm32" fn ImmAssociateContextEx(H, ?H, u32) callconv(w.cc) i32;
extern "imm32" fn ImmNotifyIME(H, u32, u32, u32) callconv(w.cc) i32;
const Composition = extern struct { style: u32 = 2, position: w.Point, area: w.Rect = .{} };
const Candidate = extern struct { index: u32 = 0, style: u32 = 0x40, position: w.Point, area: w.Rect = .{} };

/// Bind once with InputMethods.forHandler(ApplicationPlatformInputHandler).
/// Focus identity is copied across a posted paste, never the handler pointer.
pub const InputMethods = struct {
    replace: *const fn (Handler, []const u8) anyerror!void,
    mark: *const fn (Handler, []const u8, ?Range) anyerror!void,
    caret: *const fn (Handler) ?p.Bounds,
    accepts: *const fn (Handler) bool,
    focus: *const fn (Handler) ?u64,
    paste: *const fn (Handler, u64, Item) anyerror!void,
    pub fn forHandler(comptime T: type) InputMethods {
        const Adapter = struct {
            fn replace(h: Handler, s: []const u8) !void {
                try (h.get(T) orelse return error.WrongInputHandler).replaceTextInRange(null, s);
            }
            fn mark(h: Handler, s: []const u8, r: ?Range) !void {
                try (h.get(T) orelse return error.WrongInputHandler).replaceAndMarkTextInRange(null, s, r);
            }
            fn caret(h: Handler) ?p.Bounds {
                const value = h.get(T) orelse return null;
                const sel = value.selectedTextRange(false) orelse return null;
                return value.boundsForRange(sel.range);
            }
            fn accepts(h: Handler) bool {
                return (h.get(T) orelse return false).queryAcceptsTextInput();
            }
            fn focus(h: Handler) ?u64 {
                const id = (h.get(T) orelse return null).focusId() orelse return null;
                return switch (@typeInfo(@TypeOf(id))) {
                    .@"enum" => @intCast(@backingInt(id)),
                    .int => @intCast(id),
                    else => @compileError("Supply InputMethods with a stable field ID"),
                };
            }
            fn paste(h: Handler, id: u64, item: Item) !void {
                if (focus(h) == id and h.get(T).?.queryAcceptsFocusedTextInput()) return h.get(T).?.paste(item);
                p.discard(item);
            }
        };
        return .{ .replace = Adapter.replace, .mark = Adapter.mark, .caret = Adapter.caret, .accepts = Adapter.accepts, .focus = Adapter.focus, .paste = Adapter.paste };
    }
};
pub const PendingPaste = struct { focus: u64, item: Item };
/// A synchronous input edit can repaint the window. Keep the old handler alive
/// until it returns, then respect replacement or explicit removal during the edit.
pub const State = struct {
    handler: ?Handler = null,
    methods: ?InputMethods = null,
    generation: u64 = 0,
    enabled: bool = true,
    pastes: std.ArrayList(PendingPaste) = .empty,
    pub fn take(self: *State) ?Handler {
        self.generation +%= 1;
        defer self.handler = null;
        return self.handler;
    }
    pub fn set(self: *State, value: Handler) void {
        const prev = self.take();
        self.handler = value;
        if (prev) |old| p.discard(old);
    }
    pub fn deinit(self: *State, a: Allocator) void {
        if (self.take()) |old| p.discard(old);
        for (self.pastes.items) |*pending| pending.item.deinit();
        self.pastes.deinit(a);
    }
    fn call(self: *State, comptime name: []const u8, args: anytype) ?@typeInfo(@typeInfo(@FieldType(InputMethods, name)).pointer.child).@"fn".return_type.? {
        const m = self.methods orelse return null;
        const h = self.handler orelse return null;
        self.handler = null;
        const gen = self.generation;
        defer if (self.generation == gen) {
            self.handler = h;
        } else {
            p.discard(h);
        };
        return @call(.auto, @field(m, name), .{h} ++ args);
    }
    pub fn replace(self: *State, s: []const u8) !bool {
        try (self.call("replace", .{s}) orelse return false);
        return true;
    }
    pub fn postPaste(self: *State, win: anytype) !bool {
        const focus = (self.call("focus", .{}) orelse return false) orelse return false;
        const platform = win.services.platform orelse return false;
        var item = platform.readClipboard(.standard) orelse return false;
        errdefer item.deinit();
        try self.pastes.append(win.allocator, .{ .focus = focus, .item = item });
        errdefer _ = self.pastes.pop();
        try win.post(.paste, 0);
        return true;
    }
    pub fn deliverPaste(self: *State) !void {
        if (self.pastes.items.len == 0) return;
        var paste = self.pastes.orderedRemove(0);
        try (self.call("paste", .{ paste.focus, paste.item }) orelse return paste.item.deinit());
    }
    pub fn setCaret(self: *State, hwnd: H, scale: f32) void {
        const b = (self.call("caret", .{}) orelse return) orelse return;
        position(hwnd, b, scale);
    }
    pub fn syncEnabled(self: *State, h: H) void {
        const enabled = self.call("accepts", .{}) orelse false;
        if (enabled == self.enabled) return;
        self.enabled = enabled;
        if (!enabled and w.GetFocus() == h) {
            if (ImmGetContext(h)) |ctx| {
                defer _ = ImmReleaseContext(h, ctx);
                _ = ImmNotifyIME(ctx, 0x15, 1, 0);
            }
        }
        _ = ImmAssociateContextEx(h, null, if (enabled) 16 else 0);
    }
    pub fn composition(self: *State, a: Allocator, hwnd: H, flags: u32) !bool {
        const ctx = ImmGetContext(hwnd) orelse return false;
        defer _ = ImmReleaseContext(hwnd, ctx);
        if (flags == 0) return self.replace("");
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const temp = arena.allocator();
        for ([_]u32{ 0x800, 8 }) |kind| {
            if (flags & kind == 0) continue;
            const raw = try readSized(temp, Reader{ .ctx = ctx, .kind = kind }) orelse return false;
            const s = try decode(temp, raw);
            if (kind == 0x800) {
                if (!try self.replace(s)) return false;
            } else {
                var range: ?Range = null;
                if (raw.len >= 2 and flags & 128 != 0) {
                    const cursor = ImmGetCompositionStringW(ctx, 128, null, 0);
                    const attrs = try readSized(temp, Reader{ .ctx = ctx, .kind = 16 });
                    range = .caret(cursorOffset(raw.len / 2, cursor, attrs orelse &.{}));
                }
                try (self.call("mark", .{ s, range }) orelse return false);
            }
        }
        return flags & 0x808 != 0;
    }
};
pub fn position(h: H, b: p.Bounds, scale: f32) void {
    const ctx = ImmGetContext(h) orelse return;
    defer _ = ImmReleaseContext(h, ctx);
    const pt: w.Point = .{ .x = w.coord(b.origin.x.value * scale), .y = w.coord(b.origin.y.value * scale) +| @divTrunc(w.coord(b.size.height.value * scale), 2) };
    _ = ImmSetCompositionWindow(ctx, &.{ .position = pt });
    _ = ImmSetCandidateWindow(ctx, &.{ .position = pt });
}
const Reader = struct {
    ctx: H,
    kind: u32,
    fn read(self: Reader, bytes: ?[]u8) i32 {
        return if (bytes) |buf| ImmGetCompositionStringW(self.ctx, self.kind, buf.ptr, @intCast(buf.len)) else ImmGetCompositionStringW(self.ctx, self.kind, null, 0);
    }
};
// Allocated in a temporary arena. A short second read never exposes unwritten bytes.
fn readSized(a: Allocator, reader: anytype) !?[]const u8 {
    const size = std.math.cast(usize, reader.read(null)) orelse return null;
    if (size == 0) return &.{};
    const data = try a.alloc(u8, size);
    const written = std.math.cast(usize, reader.read(data)) orelse return null;
    return data[0..@min(size, written)];
}
fn decode(a: Allocator, raw: []const u8) ![]u8 {
    const units = try a.alloc(u16, raw.len / 2);
    defer a.free(units);
    @memcpy(std.mem.sliceAsBytes(units), raw[0 .. units.len * 2]);
    const result = try std.unicode.wtf16LeToWtf8Alloc(a, units);
    std.unicode.wtf8ToUtf8Lossy(result, result) catch unreachable;
    return result;
}
fn cursorOffset(len: usize, cursor: i32, attrs: []const u8) usize {
    const i = std.math.cast(usize, cursor) orelse return len;
    return if (i <= len and ((i < attrs.len and attrs[i] == 0) or (i > 0 and i <= attrs.len and attrs[i - 1] == 0))) i else len;
}
test "IMM handles negative errors, short unaligned text, unmatched surrogate and converted segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Mock = struct {
        size: i32,
        result: i32,
        fn read(self: @This(), buf: ?[]u8) i32 {
            if (buf) |v| {
                @memset(v, 1);
                return self.result;
            }
            return self.size;
        }
    };
    try std.testing.expect(try readSized(a, Mock{ .size = -1, .result = 4 }) == null);
    try std.testing.expect(try readSized(a, Mock{ .size = 6, .result = -2 }) == null);
    try std.testing.expectEqual(2, (try readSized(a, Mock{ .size = 6, .result = 2 })).?.len);
    try std.testing.expectEqualStrings("あ�", try decode(a, (&[_]u8{ 0, 0x42, 0x30, 0, 0xd8, 4 })[1..]));
    try std.testing.expectEqual(1, cursorOffset(3, 1, &.{ 0, 1, 1 }));
    try std.testing.expectEqual(3, cursorOffset(3, 2, &.{ 0, 1, 1 }));
    try std.testing.expectEqual(3, cursorOffset(3, -1, &.{}));
}

test "typed handler repaints during commit, preserves marked selection and cancels stale paste" {
    const a = std.testing.allocator;
    const Editor = struct {
        const Self = @This();
        state: *State,
        destroyed: *usize,
        id: u64,
        mark_range: ?Range = null,
        pastes: usize = 0,
        pub fn deinit(self: *Self) void {
            self.destroyed.* += 1;
        }
        pub fn focusId(self: *Self) ?u64 {
            return self.id;
        }
        pub fn selectedTextRange(_: *Self, _: bool) ?@import("../input.zig").UTF16Selection {
            return .{ .range = .caret(1) };
        }
        pub fn boundsForRange(_: *Self, _: Range) ?p.Bounds {
            return .{};
        }
        pub fn queryAcceptsTextInput(_: *Self) bool {
            return true;
        }
        pub fn queryAcceptsFocusedTextInput(_: *Self) bool {
            return true;
        }
        pub fn paste(self: *Self, item: Item) !void {
            defer p.discard(item);
            self.pastes += 1;
        }
        pub fn replaceAndMarkTextInRange(self: *Self, _: ?Range, _: []const u8, selection: ?Range) !void {
            self.mark_range = selection;
        }
        pub fn replaceTextInRange(self: *Self, _: ?Range, text: []const u8) !void {
            try std.testing.expectEqualStrings("雪", text);
            try std.testing.expect(self.state.handler == null);
            self.state.set(try Handler.init(std.testing.allocator, Self{ .state = self.state, .destroyed = self.destroyed, .id = 2 }));
            try std.testing.expectEqual(0, self.destroyed.*);
        }
    };
    var destroyed: usize = 0;
    var state: State = .{ .methods = InputMethods.forHandler(Editor) };
    defer state.deinit(a);
    state.set(try Handler.init(a, Editor{ .id = 1, .state = &state, .destroyed = &destroyed }));
    try std.testing.expect(try state.replace("雪"));
    try std.testing.expectEqual(1, destroyed);
    try (state.call("mark", .{ "😀", @as(?Range, .caret(2)) }) orelse return error.MissingHandler);
    const current = state.handler.?.get(Editor).?;
    try std.testing.expectEqual(Range.caret(2), current.mark_range.?);
    try state.pastes.ensureUnusedCapacity(a, 2);
    for ([_]u64{ 1, 2 }) |id| {
        state.pastes.appendAssumeCapacity(.{ .focus = id, .item = try Item.newString(a, "test") });
        try state.deliverPaste();
    }
    try std.testing.expectEqual(1, current.pastes);
    p.discard(state.take().?);
    try std.testing.expectEqual(2, destroyed);
    try std.testing.expect(!try state.replace("ignored"));
}
