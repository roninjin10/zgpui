//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland/client.rs
//! and the XKB key translation shared with linux/platform.rs.
const std = @import("std");
const sys = @import("../linux_platform/unix.zig").system;
const k = @import("../keystroke.zig");
const w = @import("protocol.zig");
const n = @import("native.zig");
const Allocator = std.mem.Allocator;
const Ptr = *anyopaque;
extern fn xkb_context_new(u32) ?Ptr;
extern fn xkb_context_unref(Ptr) void;
extern fn xkb_keymap_new_from_buffer(Ptr, [*]const u8, usize, u32, u32) ?Ptr;
extern fn xkb_keymap_unref(Ptr) void;
extern fn xkb_keymap_layout_get_name(Ptr, u32) ?[*:0]const u8;
extern fn xkb_state_new(Ptr) ?Ptr;
extern fn xkb_state_unref(Ptr) void;
extern fn xkb_state_get_keymap(Ptr) Ptr;
extern fn xkb_state_serialize_layout(Ptr, u32) u32;
extern fn xkb_state_update_mask(Ptr, u32, u32, u32, u32, u32, u32) u32;
extern fn xkb_state_mod_name_is_active(Ptr, [*:0]const u8, u32) c_int;
extern fn xkb_state_key_get_one_sym(Ptr, u32) u32;
extern fn xkb_state_key_get_utf32(Ptr, u32) u32;
extern fn xkb_state_key_get_utf8(Ptr, u32, [*]u8, usize) c_int;
extern fn xkb_keysym_get_name(u32, [*]u8, usize) c_int;
extern fn xkb_compose_table_new_from_locale(Ptr, [*:0]const u8, u32) ?Ptr;
extern fn xkb_compose_table_unref(Ptr) void;
extern fn xkb_compose_state_new(Ptr, u32) ?Ptr;
extern fn xkb_compose_state_unref(Ptr) void;
extern fn xkb_compose_state_feed(Ptr, u32) c_int;
extern fn xkb_compose_state_get_status(Ptr) c_int;
extern fn xkb_compose_state_get_one_sym(Ptr) u32;
extern fn xkb_compose_state_get_utf8(Ptr, [*]u8, usize) c_int;
extern fn xkb_compose_state_reset(Ptr) void;

fn dead(sym: u32) ?[]const u8 {
    const marks = [_][]const u8{ "\x60", "´", "^", "~", "¯", "˘", "˙", "¨", "˚", "˝", "ˇ", "¸", "˛", "ͅ", "゙", "゚", "̣̣", "̡", "̛", "̶̶", "̓̓", "ʽ", "̏", "˳", "̱", "ꞈ", "̰", "̮", "̤", "̯", "̦" };
    return switch (sym) {
        0xfe50...0xfe6e => marks[sym - 0xfe50],
        0xfe8a => "ə",
        0xfe8b => "Ə",
        else => null,
    };
}
fn guess(code: u32, shift: bool) ?u8 {
    return switch (code) {
        24...35 => (if (shift) "qwertyuiop{}" else "qwertyuiop[]")[code - 24],
        38...49 => (if (shift) "asdfghjkl:\"~" else "asdfghjkl;'\x60")[code - 38],
        51...61 => (if (shift) "|zxcvbnm<>?" else "\\zxcvbnm,./")[code - 51],
        else => null,
    };
}
fn modifier(sym: u32) bool {
    return switch (sym) {
        0xffe1...0xffee, 0xfe01...0xfe13, 0xff7e, 0xff7f => true,
        else => false,
    };
}
const Key = struct {
    key: [256]u8 = undefined,
    chars: [256]u8 = undefined,
    composed: [256]u8 = undefined,
    fn translate(self: *Key, code: u32, sym: u32, name: []const u8, utf8: []const u8, utf32: u32, mods: k.Modifiers) k.Keystroke {
        var buf: [1]u8 = undefined;
        const raw: []const u8 = switch (sym) {
            0xff0d => "enter",
            0xff55, 0xff9a => "pageup",
            0xff56, 0xff9b => "pagedown",
            0xfe20 => "tab",
            0x1008ff26 => "back",
            0x1008ff27 => "forward",
            0x1008ff58 => "cut",
            0x1008ff57 => "copy",
            0x1008ff6d => "paste",
            0x1008ff68 => "new",
            0x1008ff6b => "open",
            0x1008ff77 => "save",
            0x20 => "space",
            0xff08 => "backspace",
            0xff09 => "tab",
            0xffff => "delete",
            0xff1b => "escape",
            0x21...0x2f, 0x3a...0x40, 0x5b...0x60, 0x7b...0x7e => blk: {
                buf[0] = @intCast(sym);
                break :blk &buf;
            },
            0xff80...0xff99, 0xff9c...0xffbd => if (std.ascii.startsWithIgnoreCase(name, "KP_")) name[3..] else name,
            else => blk: {
                if (utf8.len == 1 and utf8[0] < 128) {
                    if (utf8[0] >= 33 and utf8[0] < 127) break :blk utf8;
                    if (utf32 <= 31 and (name.len == 0 or !std.ascii.isDigit(name[0]))) {
                        buf[0] = @intCast(utf32 + 64);
                        break :blk &buf;
                    }
                } else if (guess(code, mods.shift)) |byte| {
                    buf[0] = byte;
                    break :blk &buf;
                }
                break :blk name;
            },
        };
        const key = std.ascii.lowerString(&self.key, raw);
        var result: k.Keystroke = .{ .modifiers = mods, .key = key };
        if (key.len == 1 and !std.ascii.isAlphabetic(key[0])) result.modifiers.shift = false;
        if (!(mods.control and mods.alt) and utf32 >= 32 and utf32 != 127 and utf8.len != 0) result.key_char = utf8;
        return result;
    }
    fn get(self: *Key, state: Ptr, code: u32, sym: u32, mods: k.Modifiers) k.Keystroke {
        var buf: [256]u8 = undefined;
        const len = xkb_keysym_get_name(sym, &buf, buf.len);
        const size = xkb_state_key_get_utf8(state, code, &self.chars, self.chars.len);
        const text = if (size > 0 and size < self.chars.len) self.chars[0..@intCast(size)] else "";
        const name = if (len > 0 and len < buf.len) buf[0..@intCast(len)] else "";
        return self.translate(code, sym, name, text, xkb_state_key_get_utf32(state, code), mods);
    }
};
fn readKeymap(a: Allocator, fd: i32, size: usize) ![]u8 {
    if (size == 0 or size > std.math.maxInt(i32)) return error.InvalidKeymapSize;
    const length = sys.lseek(fd, 0, 2);
    if (sys.errno(length) != .SUCCESS or length < 0 or size > length) return error.InvalidKeymapSize;
    const result = try a.alloc(u8, size);
    errdefer a.free(result);
    var i: usize = 0;
    while (i < size) {
        const count = sys.pread(fd, result[i..].ptr, size - i, @intCast(i));
        switch (sys.errno(count)) {
            .INTR => continue,
            .SUCCESS => if (count == 0) return error.ShortKeymap,
            else => return error.ReadFailed,
        }
        i += @intCast(count);
    }
    return result;
}
pub const Keyboard = struct {
    proxy: ?w.Obj = null,
    state: ?Ptr = null,
    compose: ?Ptr = null,
    mask: ?[4]u32 = null,
    mods: k.Modifiers = .{},
    caps: k.Capslock = .{},
    layout: ?[]u8 = null,
    marked: ?[]u8 = null,
    rate: u32 = 16,
    delay: std.Io.Duration = .fromMilliseconds(500),
    held: ?k.Keystroke = null,
    code: u32 = 0,
    next: std.Io.Timestamp = .zero,
    pub fn layoutName(self: *Keyboard) []const u8 {
        return self.layout orelse "unknown";
    }
    fn clearMap(self: *Keyboard) void {
        if (self.state) |ptr| xkb_state_unref(ptr);
        if (self.compose) |ptr| xkb_compose_state_unref(ptr);
        self.state = null;
        self.compose = null;
    }
    pub fn stop(self: *Keyboard, a: Allocator) void {
        if (self.held) |*key| key.deinit(a);
        self.held = null;
    }
    pub fn deinit(self: *Keyboard, a: Allocator) void {
        self.clearMap();
        self.stop(a);
        if (self.marked) |text| a.free(text);
        if (self.layout) |name| a.free(name);
        w.release(self.proxy, 0);
        self.* = .{};
    }
    fn load(self: *Keyboard, a: Allocator, format: u32, fd: i32, size: u32, locale: ?[:0]const u8, desktop_files: bool) !void {
        defer n.close(fd);
        self.clearMap();
        if (format != 1) return error.UnsupportedKeymap;
        const text = try readKeymap(a, fd, size);
        defer a.free(text);
        // Server keymaps are resolved. In isolation also ignore RMLVO environment defaults.
        const context = xkb_context_new(if (desktop_files) 1 else 3) orelse return error.ContextFailed;
        defer xkb_context_unref(context);
        const map = xkb_keymap_new_from_buffer(context, text.ptr, std.mem.sliceTo(text, 0).len, 1, 0) orelse return error.InvalidKeymap;
        defer xkb_keymap_unref(map);
        self.state = xkb_state_new(map) orelse return error.StateFailed;
        if (!desktop_files) return;
        for ([_]?[:0]const u8{ locale, "C" }) |maybe| {
            const loc = maybe orelse continue;
            const table = xkb_compose_table_new_from_locale(context, loc.ptr, 0) orelse continue;
            defer xkb_compose_table_unref(table);
            self.compose = xkb_compose_state_new(table, 0);
            if (self.compose != null) break;
        }
    }
    fn updateLayout(self: *Keyboard, c: anytype) !void {
        const name: []const u8 = if (self.state) |state| std.mem.span(xkb_keymap_layout_get_name(xkb_state_get_keymap(state), xkb_state_serialize_layout(state, 128)) orelse "unknown") else "unknown";
        if (std.mem.eql(u8, name, self.layoutName())) return;
        const copy = try c.a.dupe(u8, name);
        if (self.layout) |old| c.a.free(old);
        self.layout = copy;
        if (c.hooks.layout_changed) |cb| cb(c.hooks.context);
    }
    fn updateMods(self: *Keyboard, c: anytype) void {
        const mask = self.mask orelse return;
        const state = self.state orelse return;
        _ = xkb_state_update_mask(state, mask[0], mask[1], mask[2], 0, 0, mask[3]);
        self.mods = .{ .shift = xkb_state_mod_name_is_active(state, "Shift", 8) > 0, .alt = xkb_state_mod_name_is_active(state, "Mod1", 8) > 0, .control = xkb_state_mod_name_is_active(state, "Control", 8) > 0, .platform = xkb_state_mod_name_is_active(state, "Mod4", 8) > 0 };
        self.caps.on = xkb_state_mod_name_is_active(state, "Lock", 8) > 0;
        if (c.key_focus) |win| {
            win.focus(true);
            if (c.key_focus == win) win.input(.{ .modifiers_changed = .{ .modifiers = self.mods, .capslock = self.caps } });
        }
    }
    pub fn commitOnClick(self: *Keyboard, c: anytype, win: anytype) void {
        const text = self.marked orelse return;
        self.marked = null;
        defer c.a.free(text);
        if (self.compose) |v| xkb_compose_state_reset(v);
        win.edit(.{ .pointer_commit = text });
    }
    pub fn clearCompose(self: *Keyboard, a: Allocator) void {
        if (self.compose) |v| xkb_compose_state_reset(v);
        if (self.marked) |text| a.free(text);
        self.marked = null;
    }
    pub fn leave(self: *Keyboard, c: anytype) void {
        const win = c.key_focus;
        c.key_focus = null;
        c.pointer.first = false;
        self.mask = null;
        self.mods = .{};
        self.caps = .{};
        self.stop(c.a);
        c.restoreCursor();
        self.clearCompose(c.a);
        c.ime.cancelPreedit(c.a);
        if (win) |focused| {
            var guard = focused.handle.clone();
            defer guard.deinit();
            focused.edit(.delete);
            focused.focus(false);
        }
    }
    fn keyEvent(self: *Keyboard, c: anytype, serial: u32, key: u32, down: u32) !void {
        if (down == 1) c.serials.update(.key_press, serial, if (c.key_focus) |win| win.surface else null);
        const win = c.key_focus orelse return;
        const state = self.state orelse return;
        if (key > std.math.maxInt(u32) - 8 or down > 1) return;
        const code = key + 8;
        const sym = xkb_state_key_get_one_sym(state, code);
        if (modifier(sym)) return;
        var buffers: Key = .{};
        var stroke = buffers.get(state, code, sym, self.mods);
        if (down == 0) {
            if (self.code == code) self.stop(c.a);
            win.input(.{ .key_up = .{ .keystroke = stroke } });
            return;
        }
        if (self.compose) |compose| {
            _ = xkb_compose_state_feed(compose, sym);
            switch (xkb_compose_state_get_status(compose)) {
                1, 2 => |status| {
                    const count = xkb_compose_state_get_utf8(compose, &buffers.composed, buffers.composed.len);
                    const text: ?[]const u8 = if (count > 0 and count < buffers.composed.len) buffers.composed[0..@intCast(count)] else null;
                    if (self.marked) |old| c.a.free(old);
                    self.marked = null;
                    if (status == 1) {
                        stroke.key_char = null;
                        const preedit = text orelse dead(sym) orelse "";
                        self.marked = try c.a.dupe(u8, preedit);
                        win.edit(.{ .mark = .{ .text = preedit } });
                    } else {
                        stroke.key_char = text;
                        const composed = xkb_compose_state_get_one_sym(compose);
                        if (composed != 0) {
                            const len = xkb_keysym_get_name(composed, &buffers.key, buffers.key.len);
                            if (len > 0 and len < buffers.key.len) stroke.key = buffers.key[0..@intCast(len)];
                        }
                    }
                },
                3 => {
                    const old = self.marked;
                    self.marked = null;
                    defer if (old) |text| c.a.free(text);
                    _ = xkb_compose_state_feed(compose, sym);
                    if (old) |text| win.edit(.{ .insert = text });
                    if (c.key_focus != win) return;
                    if (dead(sym)) |mark| {
                        self.marked = try c.a.dupe(u8, mark);
                        win.edit(.{ .mark = .{ .text = mark } });
                    }
                },
                else => {},
            }
        }
        if (c.key_focus != win) return;
        self.stop(c.a);
        if (self.rate > 0) {
            self.held = try stroke.clone(c.a);
            self.code = code;
            self.next = n.now().addDuration(self.delay);
        }
        win.input(.{ .key_down = .{ .keystroke = stroke } });
    }
    pub fn tick(self: *Keyboard, c: anytype, now: std.Io.Timestamp) void {
        const held = self.held orelse return;
        const win = c.key_focus orelse return self.stop(c.a);
        if (self.rate == 0) return self.stop(c.a);
        if (self.next.nanoseconds > now.nanoseconds) return;
        self.next = self.next.addDuration(.fromNanoseconds(@max(1, std.time.ns_per_s / self.rate)));
        var copy = held.clone(c.a) catch return;
        defer copy.deinit(c.a);
        win.input(.{ .key_down = .{ .keystroke = copy, .is_held = true } });
    }
    pub fn event(self: *Keyboard, c: anytype, op: u32, args: [*]w.Arg) !void {
        switch (op) {
            0 => {
                self.load(c.a, args[0].u, args[1].h, args[2].u, c.locale, c.desktop_files) catch {
                    self.stop(c.a);
                    self.mods = .{};
                    self.caps = .{};
                    if (self.marked) |text| {
                        c.a.free(text);
                        self.marked = null;
                        if (c.key_focus) |win| win.edit(.delete);
                    }
                    return self.updateLayout(c);
                };
                self.updateMods(c);
                try self.updateLayout(c);
            },
            1 => {
                c.key_focus = c.fromSurface(args[1].o);
                c.pointer.first = true;
            },
            2 => self.leave(c),
            3 => try self.keyEvent(c, args[0].u, args[2].u, args[3].u),
            4 => {
                self.mask = .{ args[1].u, args[2].u, args[3].u, args[4].u };
                self.updateMods(c);
                try self.updateLayout(c);
            },
            5 => {
                self.rate = @intCast(@max(0, args[0].i));
                self.delay = .fromMilliseconds(@max(0, args[1].i));
                if (self.rate == 0) self.stop(c.a);
            },
            else => {},
        }
    }
};
test "Wayland keyboard separates Latin shortcuts, compose text and control codes" {
    var buf: Key = .{};
    const jp = buf.translate(24, 0x0100304b, "kana_KA", "か", 0x304b, .{});
    try std.testing.expectEqualStrings("q", jp.key);
    try std.testing.expectEqualStrings("か", jp.key_char.?);
    const ctrl = buf.translate(38, 'a', "a", "\x01", 1, .{ .control = true });
    try std.testing.expectEqualStrings("a", ctrl.key);
    try std.testing.expect(ctrl.key_char == null);
    try std.testing.expect(!buf.translate(10, '!', "exclam", "!", 33, .{ .shift = true }).modifiers.shift);
    try std.testing.expectEqualStrings("´", dead(0xfe51).?);
    try std.testing.expect(modifier(0xffe1) and !modifier('q'));
}

test "Wayland Linux keymap descriptor validation and first NUL terminator" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const raw = sys.memfd_create("test-keymap", sys.MFD.CLOEXEC);
    if (sys.errno(raw) != .SUCCESS) return error.MemfdFailed;
    const fd: i32 = @intCast(raw);
    defer n.close(fd);
    const sample = "xkb_keymap {}\x00padding";
    try std.testing.expect(sys.write(fd, sample, sample.len) == sample.len);
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidKeymapSize, readKeymap(a, fd, 0));
    try std.testing.expectError(error.InvalidKeymapSize, readKeymap(a, fd, sample.len + 1));
    const bytes = try readKeymap(a, fd, sample.len);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("xkb_keymap {}", std.mem.sliceTo(bytes, 0));
}

test "Wayland repeat deadlines, focus loss and reentrant key release" {
    const a = std.testing.allocator;
    const Window = struct {
        keyboard: *Keyboard,
        count: usize = 0,
        fn input(self: *@This(), value: @import("../interactive.zig").PlatformInput) void {
            const down = value.key_down;
            if (self.count == 1) self.keyboard.stop(std.testing.allocator);
            // The event's copy survives even when a handler cancels the repeat.
            if (down.is_held and std.mem.eql(u8, down.keystroke.key, "a")) self.count += 1;
        }
    };
    const key = k.Keystroke{ .key = "a", .key_char = "a" };
    var board: Keyboard = .{ .rate = 20, .next = .fromNanoseconds(100), .held = try key.clone(a) };
    defer board.stop(a);
    var win: Window = .{ .keyboard = &board };
    var client: struct { a: Allocator, key_focus: ?*Window } = .{ .a = a, .key_focus = &win };
    board.tick(&client, .fromNanoseconds(99));
    try std.testing.expectEqual(0, win.count);
    board.tick(&client, .fromNanoseconds(100));
    try std.testing.expectEqual(1, win.count);
    try std.testing.expectEqual(50000100, board.next.nanoseconds);
    board.tick(&client, board.next);
    try std.testing.expect(win.count == 2 and board.held == null);
    board.held = try key.clone(a);
    client.key_focus = null;
    board.tick(&client, board.next);
    try std.testing.expect(win.count == 2 and board.held == null);
}

test "Wayland Linux XKB applies modifiers before first key and recovers after unusable keymaps" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const Keymap = struct {
        const sample =
            \\xkb_keymap {
            \\    xkb_keycodes "gpui" { <AC01> = 38; };
            \\    xkb_types "gpui" { type "TWO_LEVEL" { modifiers = Shift; map[Shift] = Level2; }; };
            \\    xkb_compat "gpui" { };
            \\    xkb_symbols "gpui" { key <AC01> { type = "TWO_LEVEL", [ a, A ] }; };
            \\};
        ;
        fn load(board: *Keyboard, format: u32, bytes: []const u8) !void {
            const raw = sys.memfd_create("test-keymap", sys.MFD.CLOEXEC);
            if (sys.errno(raw) != .SUCCESS) return error.MemfdFailed;
            const fd: i32 = @intCast(raw);
            if (sys.write(fd, bytes.ptr, bytes.len) != bytes.len) {
                n.close(fd);
                return error.ShortWrite;
            }
            return board.load(std.testing.allocator, format, fd, @intCast(bytes.len), null, false);
        }
        fn focus(_: *@This(), _: bool) void {}
        fn input(_: *@This(), _: @import("../interactive.zig").PlatformInput) void {}
    };
    var board: Keyboard = .{ .mask = .{ 1, 0, 0, 0 } };
    defer board.deinit(std.testing.allocator);
    var client: struct { key_focus: ?*Keymap = null } = .{};
    for ([_][]const u8{ "", "\x00", "\x00\x00\x00", "\x00padding" }, 0..) |padding, index| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ Keymap.sample, padding });
        defer std.testing.allocator.free(text);
        try Keymap.load(&board, 1, text);
        board.updateMods(&client);
        const state = board.state.?;
        var key: Key = .{};
        const stroke = key.get(state, 38, xkb_state_key_get_one_sym(state, 38), board.mods);
        try std.testing.expect(stroke.modifiers.shift);
        try std.testing.expectEqualStrings("A", stroke.key_char.?);
        switch (index) {
            0, 1 => try std.testing.expectError(error.UnsupportedKeymap, Keymap.load(&board, if (index == 0) 0 else 99, text)),
            2 => try std.testing.expectError(error.InvalidKeymap, Keymap.load(&board, 1, "invalid")),
            else => break,
        }
        try std.testing.expect(board.state == null);
    }
}
