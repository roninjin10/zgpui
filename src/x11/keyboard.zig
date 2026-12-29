//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/client.rs
//! (XKB state and composition) and linux/platform.rs (key normalization).
const std = @import("std");
const n = @import("native.zig");
const keys = @import("../keystroke.zig");
const event = @import("event.zig");
const Context = opaque {};
const State = opaque {};
const Map = opaque {};
const Compose = opaque {};
const Table = opaque {};
extern fn xkb_context_new(u32) ?*Context;
extern fn xkb_context_unref(*Context) void;
extern fn xkb_x11_get_core_keyboard_device_id(*n.Connection) i32;
extern fn xkb_x11_keymap_new_from_device(*Context, *n.Connection, i32, u32) ?*Map;
extern fn xkb_x11_state_new_from_device(*Map, *n.Connection, i32) ?*State;
extern fn xkb_keymap_unref(*Map) void;
extern fn xkb_state_new(*Map) ?*State;
extern fn xkb_state_unref(*State) void;
extern fn xkb_state_update_mask(*State, u32, u32, u32, u32, u32, u32) u32;
extern fn xkb_state_serialize_mods(*State, u32) u32;
extern fn xkb_state_serialize_layout(*State, u32) u32;
extern fn xkb_keymap_layout_get_name(*Map, u32) ?[*:0]const u8;
extern fn xkb_state_key_get_one_sym(*State, u32) u32;
extern fn xkb_state_key_get_utf32(*State, u32) u32;
extern fn xkb_state_key_get_utf8(*State, u32, [*]u8, usize) c_int;
extern fn xkb_keysym_get_name(u32, [*]u8, usize) c_int;
extern fn xkb_compose_table_new_from_locale(*Context, [*:0]const u8, u32) ?*Table;
extern fn xkb_compose_table_unref(*Table) void;
extern fn xkb_compose_state_new(*Table, u32) ?*Compose;
extern fn xkb_compose_state_unref(*Compose) void;
extern fn xkb_compose_state_reset(*Compose) void;
extern fn xkb_compose_state_feed(*Compose, u32) c_int;
extern fn xkb_compose_state_get_status(*Compose) c_int;
extern fn xkb_compose_state_get_utf8(*Compose, [*]u8, usize) c_int;
extern fn xkb_compose_state_get_one_sym(*Compose) u32;

pub fn depressed(mask: u32, latched: u32, locked: u32) u32 {
    return (mask & 255) & ~(latched | locked);
}
pub fn isRepeat(release: n.Key, press: n.Key) bool {
    return release.window == press.window and release.code == press.code and @as(u32, @truncate(press.time -% release.time)) <= 20;
}
fn guess(code: u32, shift: bool) ?u8 {
    return switch (code) {
        24...35 => (if (shift) "qwertyuiop{}" else "qwertyuiop[]")[code - 24],
        38...49 => (if (shift) "asdfghjkl:\"~" else "asdfghjkl;'\x60")[code - 38],
        51...61 => (if (shift) "|zxcvbnm<>?" else "\\zxcvbnm,./")[code - 51],
        else => null,
    };
}
fn dead(sym: u32) ?[]const u8 {
    const names = [_][]const u8{ "`", "´", "^", "~", "¯", "˘", "˙", "¨", "˚", "˝", "ˇ", "¸", "˛", "ͅ", "゙", "゚", "̣̣", "̡", "̛", "̶̶", "̓̓", "ʽ", "̏", "˳", "̱", "ꞈ", "̰", "̮", "̤", "̯", "̦" };
    return switch (sym) {
        0xfe50...0xfe6e => names[sym - 0xfe50],
        0xfe8a => "ə",
        0xfe8b => "Ə",
        else => null,
    };
}
fn modifier(sym: u32) bool {
    return switch (sym) {
        0xffe1...0xffee, 0xfe01...0xfe13, 0xff7e, 0xff7f => true,
        else => false,
    };
}

/// The returned slices borrow this event-local buffer through input dispatch.
pub const Buffer = struct {
    name: [256]u8 = undefined,
    text: [256]u8 = undefined,
    single: [1]u8 = undefined,
    fn keyName(self: *Buffer, sym: u32, code: u32, shift: bool, name: []const u8, text: []const u8, scalar: u32) []const u8 {
        switch (sym) {
            0xff0d => return "enter",
            0xff55, 0xff9a => return "pageup",
            0xff56, 0xff9b => return "pagedown",
            0xfe20 => return "tab",
            0x1008ff26 => return "back",
            0x1008ff27 => return "forward",
            0x1008ff58 => return "cut",
            0x1008ff57 => return "copy",
            0x1008ff6d => return "paste",
            0x1008ff68 => return "new",
            0x1008ff6b => return "open",
            0x1008ff77 => return "save",
            0xff08, 0xff09, 0xff1b, 0xffff, 0xff50...0xff54, 0xff57, 0xff63, 32 => return name,
            0xff80...0xff99, 0xff9c...0xffbd => return if (std.mem.startsWith(u8, name, "kp_")) name[3..] else name,
            33...47, 58...64, 91...96, 123...126 => self.single[0] = @intCast(sym),
            else => {
                if (text.len == 1 and text[0] < 128) {
                    if (text[0] >= 33 and text[0] < 127) self.single[0] = std.ascii.toLower(text[0]) else if (scalar < 32 and (name.len == 0 or !std.ascii.isDigit(name[0]))) self.single[0] = std.ascii.toLower(@intCast(scalar + 64)) else return name;
                } else self.single[0] = guess(code, shift) orelse return name;
            },
        }
        return &self.single;
    }
    fn symbolName(self: *Buffer, sym: u32) []u8 {
        const len = xkb_keysym_get_name(sym, &self.name, self.name.len);
        return if (len < 1 or len >= self.name.len) self.name[0..0] else self.name[0..@intCast(len)];
    }
    fn translate(self: *Buffer, state: *State, sym: u32, code: u32, mask: u32) keys.Keystroke {
        var mods = event.modifiersFromState(mask);
        const name = self.symbolName(sym);
        for (name) |*ch| ch.* = std.ascii.toLower(ch.*);
        const scalar = xkb_state_key_get_utf32(state, code);
        const len = xkb_state_key_get_utf8(state, code, &self.text, self.text.len);
        const text = self.text[0..if (len > 0 and len < self.text.len) @as(usize, @intCast(len)) else 0];
        const key = self.keyName(sym, code, mods.shift, name, text, scalar);
        if (key.len == 1 and !std.ascii.isAlphabetic(key[0])) mods.shift = false;
        return .{ .key = key, .modifiers = mods, .key_char = if (!(mods.control and mods.alt) and scalar >= 32 and scalar != 127 and text.len > 0) text else null };
    }
};

const Mapping = struct {
    map: *Map,
    server: *State,
    local: *State,
    fn init(ctx: *Context, c: *n.Connection) !Mapping {
        const id = xkb_x11_get_core_keyboard_device_id(c);
        if (id < 0) return error.KeyboardUnavailable;
        const map = xkb_x11_keymap_new_from_device(ctx, c, id, 0) orelse return error.KeymapUnavailable;
        errdefer xkb_keymap_unref(map);
        const server = xkb_x11_state_new_from_device(map, c, id) orelse return error.KeyboardUnavailable;
        errdefer xkb_state_unref(server);
        return .{ .map = map, .server = server, .local = xkb_state_new(map) orelse return error.KeyboardUnavailable };
    }
    fn deinit(self: Mapping) void {
        xkb_state_unref(self.local);
        xkb_state_unref(self.server);
        xkb_keymap_unref(self.map);
    }
    fn forEvent(self: Mapping, mask: u32) *State {
        const latched = xkb_state_serialize_mods(self.server, 2);
        const locked = xkb_state_serialize_mods(self.server, 4);
        _ = xkb_state_update_mask(self.local, depressed(mask, latched, locked), latched, locked, xkb_state_serialize_layout(self.server, 16), xkb_state_serialize_layout(self.server, 32), xkb_state_serialize_layout(self.server, 64));
        return self.local;
    }
};

pub const Keyboard = struct {
    ctx: *Context,
    mapping: Mapping,
    compose: ?*Compose = null,
    event_base: c_int,
    pending: ?[]const u8 = null,
    pub fn init(d: *n.Display, c: *n.Connection) !Keyboard {
        var op: c_int = 0;
        var base: c_int = 0;
        var err: c_int = 0;
        var major: c_int = 1;
        var minor: c_int = 0;
        if (n.XkbQueryExtension(d, &op, &base, &err, &major, &minor) == 0 or n.XkbSelectEvents(d, 0x100, 7, 7) == 0) return error.XkbUnavailable;
        _ = n.XFlush(d);
        const ctx = xkb_context_new(1) orelse return error.ContextFailed;
        errdefer xkb_context_unref(ctx);
        var k: Keyboard = .{ .ctx = ctx, .mapping = try Mapping.init(ctx, c), .event_base = base };
        for ([_]?[*:0]const u8{ n.getenv("LC_CTYPE"), "C" }) |locale| {
            const table = xkb_compose_table_new_from_locale(ctx, locale orelse continue, 0) orelse continue;
            defer xkb_compose_table_unref(table);
            k.compose = xkb_compose_state_new(table, 0);
            if (k.compose != null) break;
        }
        return k;
    }
    pub fn deinit(self: *Keyboard) void {
        self.mapping.deinit();
        if (self.compose) |s| xkb_compose_state_unref(s);
        xkb_context_unref(self.ctx);
    }
    pub fn reload(self: *Keyboard, c: *n.Connection) !void {
        const next = try Mapping.init(self.ctx, c);
        self.mapping.deinit();
        self.mapping = next;
    }
    pub fn layout(self: *const Keyboard) []const u8 {
        const idx = xkb_state_serialize_layout(self.mapping.server, 128);
        return std.mem.span(xkb_keymap_layout_get_name(self.mapping.map, idx) orelse return "");
    }
    pub fn sync(self: *Keyboard, e: *const n.Event) u32 {
        const s = e.xkb;
        _ = xkb_state_update_mask(self.mapping.server, s.base_mods, s.latched_mods, s.locked_mods, @bitCast(s.base_group), @bitCast(s.latched_group), @bitCast(s.locked_group));
        return xkb_state_serialize_mods(self.mapping.server, 8);
    }
    pub fn reset(self: *Keyboard) void {
        if (self.compose) |state| xkb_compose_state_reset(state);
        self.pending = null;
    }
    pub fn key(self: *Keyboard, buffer: *Buffer, code: u32, mask: u32, down: bool, window: anytype) ?keys.Keystroke {
        const state = self.mapping.forEvent(mask);
        const sym = xkb_state_key_get_one_sym(state, code);
        if (modifier(sym)) return null;
        var stroke = buffer.translate(state, sym, code, mask);
        if (!down) return stroke;
        const compose = self.compose orelse return stroke;
        _ = xkb_compose_state_feed(compose, sym);
        switch (xkb_compose_state_get_status(compose)) {
            1 => {
                stroke.key_char = null;
                self.pending = dead(sym);
                window.edit(.{ .mark = self.pending orelse "" });
            },
            2 => {
                self.pending = null;
                const len = xkb_compose_state_get_utf8(compose, &buffer.text, buffer.text.len);
                stroke.key_char = if (len > 0 and len < buffer.text.len) buffer.text[0..@intCast(len)] else null;
                const result = xkb_compose_state_get_one_sym(compose);
                if (result != 0) stroke.key = buffer.symbolName(result);
            },
            3 => {
                const prev = self.pending;
                self.pending = dead(sym);
                _ = xkb_compose_state_feed(compose, sym);
                if (prev) |text| window.edit(.{ .insert = text });
                if (self.pending) |text| window.edit(.{ .mark = text });
            },
            else => {},
        }
        return stroke;
    }
};

test "per-event masks retain locks and latches without pointer bits" {
    for (0..256) |mods| {
        const mask: u32 = @intCast(mods);
        try std.testing.expectEqual(mask & ~@as(u32, 0x82), depressed(mask | 0xff00, 0x80, 2));
    }
    var buf: Buffer = .{};
    try std.testing.expectEqualStrings("a", buf.keyName(97, 38, false, "a", "\x01", 1));
    try std.testing.expectEqualStrings("1", buf.keyName(49, 10, false, "1", "\x1b", 27));
    try std.testing.expectEqualStrings("q", buf.keyName(0x6ca, 24, false, "cyrillic_shorti", "й", 1081));
    try std.testing.expectEqualStrings("{", buf.keyName('{', 34, true, "braceleft", "{", 123));
    try std.testing.expectEqualStrings("´", dead(0xfe51).?);
}

const RuleNames = extern struct {
    rules: [*:0]const u8 = "evdev",
    model: [*:0]const u8 = "pc105",
    layout: [*:0]const u8,
    variant: [*:0]const u8 = "",
    options: [*:0]const u8 = "",
};
extern fn xkb_context_include_path_append(*Context, [*:0]const u8) c_int;
extern fn xkb_keymap_new_from_names(*Context, *const RuleNames, u32) ?*Map;
extern fn xkb_keymap_key_by_name(*Map, [*:0]const u8) u32;
fn testMapping(ctx: *Context, names: RuleNames) !Mapping {
    const map = xkb_keymap_new_from_names(ctx, &names, 0) orelse return error.KeymapUnavailable;
    errdefer xkb_keymap_unref(map);
    const server = xkb_state_new(map) orelse return error.StateFailed;
    errdefer xkb_state_unref(server);
    return .{ .map = map, .server = server, .local = xkb_state_new(map) orelse return error.StateFailed };
}
fn expectKey(mapping: Mapping, name: [*:0]const u8, mask: u32, expected: []const u8) !void {
    const code = xkb_keymap_key_by_name(mapping.map, name);
    const state = mapping.forEvent(mask);
    var buffer: Buffer = .{};
    const stroke = buffer.translate(state, xkb_state_key_get_one_sym(state, code), code, mask);
    try std.testing.expectEqualStrings(expected, stroke.key_char orelse return error.MissingCharacter);
}
test "Linux XKB isolated system keymaps preserve groups, caps and level-three latches" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    // Disable both default paths and environment defaults. Only system
    // xkeyboard-config fixtures are consulted, even with a user XKB tree.
    const ctx = xkb_context_new(3) orelse return error.ContextFailed;
    defer xkb_context_unref(ctx);
    if (xkb_context_include_path_append(ctx, if (@import("builtin").os.tag == .freebsd) "/usr/local/share/X11/xkb" else "/usr/share/X11/xkb") == 0) return error.SystemKeymapsRequired;
    const us = try testMapping(ctx, .{ .layout = "us" });
    defer us.deinit();
    try expectKey(us, "AE09", 1, "(");
    try expectKey(us, "AE09", 257, "(");
    try expectKey(us, "AD12", 1, "}");
    try expectKey(us, "AE09", 0, "9");
    try expectKey(us, "AC01", 0, "a");
    try expectKey(us, "SPCE", 0, " ");
    try expectKey(us, "AC02", 0, "s");
    try expectKey(us, "SPCE", 0, " ");
    try expectKey(us, "AC03", 0, "d");
    try std.testing.expectEqual(0, xkb_state_serialize_mods(us.server, 8));
    _ = xkb_state_update_mask(us.server, 0, 0, 2, 0, 0, 0);
    try expectKey(us, "AC01", 2, "A");
    try std.testing.expectEqual(2, xkb_state_serialize_mods(us.local, 4) & 2);
    const de = try testMapping(ctx, .{ .layout = "de" });
    defer de.deinit();
    try expectKey(de, "AE07", 0, "7");
    const neo = try testMapping(ctx, .{ .layout = "de", .variant = "neo" });
    defer neo.deinit();
    try expectKey(neo, "AD01", 128, "…");
    _ = xkb_state_update_mask(neo.server, 0, 128, 0, 0, 0, 0);
    try expectKey(neo, "AD01", 128, "…");
    try std.testing.expectEqual(128, xkb_state_serialize_mods(neo.local, 2) & 128);
    for ([_][*:0]const u8{ "us,ru", "us,cz" }) |layout_name| {
        const bilingual = try testMapping(ctx, .{ .layout = layout_name });
        defer bilingual.deinit();
        _ = xkb_state_update_mask(bilingual.server, 0, 0, 0, 0, 0, 1);
        try expectKey(bilingual, "SPCE", 0, " ");
        try std.testing.expectEqual(1, xkb_state_serialize_layout(bilingual.local, 128));
        _ = xkb_state_update_mask(bilingual.server, 0, 0, 0, 1, 0, 0);
        if (xkb_state_serialize_layout(bilingual.server, 128) != 1) _ = xkb_state_update_mask(bilingual.server, 0, 0, 0, 0, 1, 0);
        const keycode = xkb_keymap_key_by_name(bilingual.map, "AD01");
        const state = bilingual.forEvent(0);
        try std.testing.expectEqual(1, xkb_state_serialize_layout(state, 128));
        try std.testing.expectEqual(xkb_state_key_get_utf32(bilingual.server, keycode), xkb_state_key_get_utf32(state, keycode));
    }
}
