//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/keyboard.rs
//! and window/events.rs, zed-industries/gpui 8033604e.
//! Keystroke strings borrow the event's Scratch until dispatch returns.
const std = @import("std");
const w = @import("win32.zig");
const k = @import("../keystroke.zig");
const events = @import("../interactive.zig");
const Allocator = std.mem.Allocator;
extern "user32" fn GetKeyboardState(*[256]u8) callconv(w.cc) i32;
extern "user32" fn GetKeyboardLayoutNameW(*[9]u16) callconv(w.cc) i32;
extern "user32" fn MapVirtualKeyW(u32, u32) callconv(w.cc) u32;
extern "user32" fn ToUnicode(u32, u32, *const [256]u8, *[8]u16, i32, u32) callconv(w.cc) i32;
extern "advapi32" fn RegGetValueW(isize, [*:0]const u16, [*:0]const u16, u32, ?*u32, ?*anyopaque, *u32) callconv(w.cc) i32;
pub fn currentModifiers() k.Modifiers {
    return .{ .control = w.GetKeyState(17) < 0, .alt = w.GetKeyState(18) < 0, .shift = w.GetKeyState(16) < 0, .platform = w.GetKeyState(91) < 0 or w.GetKeyState(92) < 0 };
}
pub fn currentCapslock() k.Capslock {
    return .{ .on = w.GetKeyState(20) & 1 != 0 };
}
fn control(c: u16) bool {
    return c < 32 or (c >= 127 and c <= 159);
}
const Text = struct {
    bytes: [24]u8 = undefined,
    len: u8 = 0,
    fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
    fn set(self: *Text, units: []const u16, filter: bool) bool {
        self.len = 0;
        if (units.len == 0 or (filter and control(units[0]))) return false;
        self.len = @intCast(std.unicode.utf16LeToUtf8(&self.bytes, units) catch return false);
        return true;
    }
    fn normal(self: *Text, vk: u16) bool {
        const code = MapVirtualKeyW(vk, 2);
        if (code == 0) return false;
        const c: u16 = @truncate(code);
        return self.set(&.{if (c < 128) std.ascii.toLower(@intCast(c)) else c}, false);
    }
    fn shifted(self: *Text, vk: u16, scan: u32) bool {
        var state: [256]u8 = @splat(0);
        state[16] = 128;
        var buf: [8]u16 = undefined;
        const n = ToUnicode(vk, scan, &state, &buf, 8, 5);
        return @abs(n) <= 8 and self.set(buf[0..@abs(n)], n > 0);
    }
};
const candidates = [_]u16{ 192, 189, 187, 219, 220, 221, 186, 222, 188, 190, 191, 226, 223, 193, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57 };
const us_plain = "`-=[\\];',./\x00\x00\x000123456789";
const us_shift = "~_+{|}:\"<>?\x00\x00\x00)!@#$%^&*(";
fn immutable(vk: u16) ?[]const u8 {
    @setEvalBranchQuota(50000);
    return switch (vk) {
        32 => "space",
        8 => "backspace",
        13 => "enter",
        9 => "tab",
        38 => "up",
        40 => "down",
        39 => "right",
        37 => "left",
        36 => "home",
        35 => "end",
        33 => "pageup",
        34 => "pagedown",
        166 => "back",
        167 => "forward",
        27 => "escape",
        45 => "insert",
        46 => "delete",
        93 => "menu",
        inline 112...135 => |n| std.fmt.comptimePrint("f{d}", .{n - 111}),
        else => null,
    };
}
pub const WindowsKeyboardMapper = struct {
    const Entry = struct { plain: Text = .{}, shift: Text = .{} };
    entries: [candidates.len]Entry = @splat(.{}),
    pub fn init() WindowsKeyboardMapper {
        var mapper: WindowsKeyboardMapper = .{};
        for (candidates, &mapper.entries) |vk, *entry| {
            _ = entry.plain.normal(vk);
            const scan = MapVirtualKeyW(vk, 0);
            if (scan != 0) _ = entry.shift.shifted(vk, scan);
        }
        return mapper;
    }
    pub fn platform(self: *const WindowsKeyboardMapper) k.PlatformKeyboardMapper {
        return .{ .context = self, .map_fn = map };
    }
    fn map(ctx: ?*const anyopaque, a: Allocator, stroke: k.Keystroke, use_us: bool) Allocator.Error!k.KeybindingKeystroke {
        const self: *const WindowsKeyboardMapper = @ptrCast(@alignCast(ctx.?));
        return self.mapKeyEquivalent(a, stroke, use_us);
    }
    pub fn mapKeyEquivalent(self: *const WindowsKeyboardMapper, a: Allocator, stroke: k.Keystroke, use_us: bool) Allocator.Error!k.KeybindingKeystroke {
        // Last insertion wins when multiple virtual keys have the same output.
        var i: usize = candidates.len;
        while (i > 0 and stroke.key.len > 0) {
            i -= 1;
            const entry = &self.entries[i];
            const upper = if (use_us) us_shift[i .. i + 1] else entry.shift.slice();
            const lower = if (use_us) us_plain[i .. i + 1] else entry.plain.slice();
            if (use_us and lower[0] == 0) continue;
            const shifted = std.mem.eql(u8, stroke.key, upper);
            if (!shifted and !std.mem.eql(u8, stroke.key, lower)) continue;
            var display = stroke.modifiers;
            display.shift = shifted or display.shift;
            var inner = stroke;
            inner.modifiers.shift = false;
            const target = if (display.shift) entry.shift.slice() else entry.plain.slice();
            if (entry.plain.len == 0 or target.len == 0) return .fromKeystroke(a, inner);
            inner.key = target;
            return .init(a, inner, display, entry.plain.slice());
        }
        return .fromKeystroke(a, stroke);
    }
};
pub const WindowsKeyboardLayout = struct {
    id: [8]u8 = "unknown\x00".*,
    name: []const u8 = "unknown",
    allocator: ?Allocator = null,
    mapper: WindowsKeyboardMapper = .{},
    pub fn unknown() WindowsKeyboardLayout {
        return .{ .mapper = if (w.windows) .init() else .{} };
    }
    pub fn init(a: Allocator) !WindowsKeyboardLayout {
        if (!w.windows) return error.UnsupportedPlatform;
        var layout = unknown();
        var id: [9]u16 = undefined;
        if (GetKeyboardLayoutNameW(&id) == 0) return error.KeyboardLayoutUnavailable;
        for (id[0..8], &layout.id) |c, *byte| {
            if (c > 127) return error.InvalidLayout;
            byte.* = @intCast(c);
        }
        const prefix = w.wide("System\\CurrentControlSet\\Control\\Keyboard Layouts\\");
        var path: [prefix.len + 8:0]u16 = undefined;
        @memcpy(path[0..prefix.len], prefix);
        @memcpy(path[prefix.len..], id[0..8]);
        path[path.len] = 0;
        var bytes: u32 = 0;
        const hk_local_machine = -2147483646;
        const key = w.wide("Layout Text");
        if (RegGetValueW(hk_local_machine, &path, key, 2, null, null, &bytes) != 0 or bytes < 2) return error.KeyboardLayoutUnavailable;
        const buf = try a.alloc(u16, (bytes +| 1) / 2);
        defer a.free(buf);
        if (RegGetValueW(hk_local_machine, &path, key, 2, null, buf.ptr, &bytes) != 0) return error.KeyboardLayoutUnavailable;
        layout.name = try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(buf[0 .. bytes / 2], 0));
        layout.allocator = a;
        return layout;
    }
    pub fn deinit(self: *WindowsKeyboardLayout) void {
        if (self.allocator) |a| a.free(self.name);
        self.* = undefined;
    }
    pub fn platform(self: *const WindowsKeyboardLayout) k.PlatformKeyboardLayout {
        return .{ .id = std.mem.sliceTo(&self.id, 0), .name = self.name, .mapper = self.mapper.platform() };
    }
};

pub const Scratch = struct {
    key: Text = .{},
    character: Text = .{},
    fn process(self: *Scratch, vk: u16, scan: u16) bool {
        self.character.len = 0;
        var state: [256]u8 = undefined;
        if (GetKeyboardState(&state) == 0) return false;
        var out: [8]u16 = undefined;
        const n = ToUnicode(vk, scan, &state, &out, 8, 4);
        if (n == 0 or @abs(n) > 8) return false;
        const valid = self.character.set(out[0..@abs(n)], true);
        if (n < 0) return true;
        if (!valid or (state[17] | state[18] | state[91] | state[92]) & 128 == 0) return false;
        for ([_]usize{ 17, 162, 163, 18, 164, 165, 91, 92 }) |i| state[i] = 0;
        var plain: [8]u16 = undefined;
        const m = ToUnicode(vk, scan, &state, &plain, 8, 4);
        return n != m or !std.mem.eql(u16, out[0..@abs(n)], plain[0..@abs(n)]);
    }
    pub fn parseNormalKey(self: *Scratch, vk: u16, lp: isize, mods: k.Modifiers) ?events.KeyDownEvent {
        const scan = w.low(lp >> 16);
        const prefer = self.process(vk, scan);
        var modifiers = mods;
        const key = immutable(vk) orelse blk: {
            if (modifiers.shift and std.mem.indexOfScalar(u16, &candidates, vk) != null) {
                if (!self.key.shifted(vk, scan & 255)) return null;
                modifiers.shift = false;
            } else if (!self.key.normal(vk)) return null;
            break :blk self.key.slice();
        };
        return .{ .is_held = lp & 0x40000000 != 0, .prefer_character_input = prefer, .keystroke = .{ .key = key, .modifiers = modifiers, .key_char = if (self.character.len > 0) self.character.slice() else null } };
    }
};
pub const State = struct {
    last_modifiers: ?k.Modifiers = null,
    last_caps: ?bool = null,
    high: ?u16 = null,
    pub fn event(self: *State, vk: u16, lp: isize, down: bool, scratch: *Scratch) ?events.PlatformInput {
        const mods = currentModifiers();
        const caps = currentCapslock();
        switch (vk) {
            16, 17, 18, 164, 165, 91, 92 => {
                if (self.last_modifiers) |prev| if (prev.eql(mods)) return null;
                self.last_modifiers = mods;
            },
            20 => {
                if (self.last_caps == caps.on) return null;
                self.last_caps = caps.on;
            },
            231 => return null,
            else => {
                const parsed = scratch.parseNormalKey(vk, lp, mods) orelse return null;
                return if (down) .{ .key_down = parsed } else .{ .key_up = .{ .keystroke = parsed.keystroke } };
            },
        }
        return .{ .modifiers_changed = .{ .modifiers = mods, .capslock = caps } };
    }
    pub fn character(self: *State, c: u16, buf: *[4]u8) ?[]const u8 {
        const high = self.high;
        self.high = null;
        if (std.unicode.utf16IsHighSurrogate(c)) {
            self.high = c;
            return null;
        }
        if (control(c)) return null;
        const cp = if (std.unicode.utf16IsLowSurrogate(c)) std.unicode.utf16DecodeSurrogatePair(&.{ high orelse return null, c }) catch return null else @as(u21, c);
        return buf[0 .. std.unicode.utf8Encode(cp, buf) catch return null];
    }
};
test "keyboard mapper resolves US shift on the active layout and preserves unrelated keys" {
    const a = std.testing.allocator;
    var mapper: WindowsKeyboardMapper = .{};
    for (&mapper.entries, us_plain, us_shift) |*entry, c, upper| {
        _ = entry.plain.set(&.{c}, true);
        _ = entry.shift.set(&.{upper}, true);
    }
    for ([_]k.Keystroke{ .{ .key = "$", .modifiers = .controlKey() }, .{ .key = "$", .modifiers = .controlShift() }, .{ .key = "4", .modifiers = .controlShift() } }) |stroke| {
        for ([_]bool{ true, false }) |us| {
            var mapped = try mapper.platform().mapKeyEquivalent(a, stroke, us);
            defer mapped.deinit(a);
            try std.testing.expectEqualStrings("4", mapped.display_key);
            try std.testing.expectEqualStrings("$", mapped.inner.key);
            try std.testing.expect(mapped.inner.modifiers.eql(.controlKey()) and mapped.display_modifiers.eql(.controlShift()));
        }
    }
    var pass = try mapper.mapKeyEquivalent(a, .{ .key = "a" }, true);
    defer pass.deinit(a);
    try std.testing.expectEqualStrings("a", pass.inner.key);
    try std.testing.expectEqualStrings("f24", immutable(135).?);
}
test "WM_CHAR interleaved surrogate halves and control characters" {
    var state: State = .{};
    var buf: [4]u8 = undefined;
    for ([_]u16{ 0xdc00, 0xd800, 13, 0xdc00, 0x85, 0xd801, 0xd83d }) |c| try std.testing.expect(state.character(c, &buf) == null);
    try std.testing.expectEqualStrings("😀", state.character(0xde00, &buf).?);
    try std.testing.expectEqualStrings("あ", state.character(0x3042, &buf).?);
}
