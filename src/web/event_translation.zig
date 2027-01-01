const std = @import("std");
const e = @import("../interactive.zig");
const keys = @import("../keystroke.zig");
const g = @import("../geometry.zig");
const p = @import("../platform.zig");
const Str = []const u8;
const A = std.mem.Allocator;
pub const TouchIds = struct {
    next: u64 = 0,
    ids: std.AutoHashMapUnmanaged(u32, e.TouchId) = .empty,
    pub fn start(self: *TouchIds, a: A, pointer: u32) !e.TouchId {
        if (self.next == std.math.maxInt(u64)) return error.TouchIdExhausted;
        const id = e.TouchId.init(self.next);
        try self.ids.put(a, pointer, id);
        self.next += 1;
        return id;
    }
    pub fn active(self: *TouchIds, pointer: u32) ?e.TouchId {
        return self.ids.get(pointer);
    }
    pub fn end(self: *TouchIds, pointer: u32) ?e.TouchId {
        return (self.ids.fetchRemove(pointer) orelse return null).value;
    }
    pub fn deinit(self: *TouchIds, a: A) void {
        self.ids.deinit(a);
    }
};
pub const ClickState = struct {
    position: p.Point = .{},
    time: f64 = 0,
    count: usize = 0,
    pub fn register(self: *ClickState, pos: p.Point, ms: f64) usize {
        const dx = pos.x.value - self.position.x.value;
        const dy = pos.y.value - self.position.y.value;
        self.count = if (ms - self.time < 400 and dx * dx + dy * dy < 25) self.count +| 1 else 1;
        self.position = pos;
        self.time = ms;
        return self.count;
    }
};
pub fn wheelScrollDelta(mode: u32, x: f32, y: f32) e.ScrollDelta {
    return switch (mode) {
        1 => .{ .lines = .init(-x, -y) },
        2 => .{ .pages = .init(-x, -y) },
        else => .{ .pixels = .init(g.px(-x), g.px(-y)) },
    };
}
pub fn button(code: u32) e.MouseButton {
    return switch (code) {
        1 => .middle,
        2 => .right,
        3 => .{ .navigate = .back },
        4 => .{ .navigate = .forward },
        else => .left,
    };
}
pub fn keyName(lower: Str) Str {
    if (std.mem.eql(u8, lower, " ")) return "space";
    if (std.mem.eql(u8, lower, "meta")) return "platform";
    if (std.mem.startsWith(u8, lower, "arrow")) return lower[5..];
    return lower;
}
pub fn modifierOnly(key: Str) bool {
    for ([_]Str{ "control", "alt", "shift", "platform", "capslock", "compose", "process" }) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}
pub fn keystrokeModifiers(key: Str, mods: keys.Modifiers, has_case: bool) keys.Modifiers {
    var result = mods;
    if (result.shift and !has_case and (std.unicode.utf8CountCodepoints(key) catch 0) == 1) result.shift = false;
    return result;
}
pub fn appleKeyboard(os: keys.OperatingSystem) bool {
    return os == .mac or os == .ios;
}
pub fn hardwareTextInput(mods: keys.Modifiers, os: keys.OperatingSystem) bool {
    return insertsText(mods, appleKeyboard(os));
}
pub fn insertsText(mods: keys.Modifiers, mac: bool) bool {
    if (mac) return !mods.platform and !mods.control;
    return (!mods.control and !mods.alt and !mods.platform and !mods.function) or (mods.control and mods.alt);
}
pub fn keyChar(raw: Str, mods: keys.Modifiers) ?Str {
    if ((mods.platform or mods.control) and !(mods.control and mods.alt)) return null;
    return if (raw.len == 1) raw else null;
}
pub fn platformInfo(ua: Str, platform: Str, touches: u32) keys.PlatformInfo {
    const has = struct {
        fn contains(s: Str, x: Str) bool {
            return std.mem.find(u8, s, x) != null;
        }
    }.contains;
    const os: keys.OperatingSystem =
        if (has(ua, "Android")) .android else if (has(ua, "iPhone") or has(ua, "iPad") or has(ua, "iPod") or (has(platform, "Mac") and touches > 1)) .ios else if (has(ua, "Mac") or has(platform, "Mac")) .mac else if (has(ua, "Windows") or has(platform, "Win")) .windows else if (has(ua, "FreeBSD") or has(platform, "FreeBSD")) .freebsd else if (has(ua, "Linux") or has(platform, "Linux") or has(ua, "CrOS")) .linux else .unknown;
    return .{ .os = os, .target = .web };
}
test "web: touches, wheel units, symbol bindings and user agent precedence" {
    const t = std.testing;
    var ids = TouchIds{};
    defer ids.deinit(t.allocator);
    const id = try ids.start(t.allocator, 7);
    try t.expect(id != try ids.start(t.allocator, 8));
    try t.expectEqual(id, ids.end(7).?);
    try t.expect(ids.active(7) == null);
    try t.expect(id != try ids.start(t.allocator, 7));
    try t.expectEqual(1, wheelScrollDelta(1, 2, -1).lines.y);
    try t.expectEqual(-0.5, wheelScrollDelta(2, 0.5, 4).pages.x);
    try t.expectEqual(-3, wheelScrollDelta(0, 3, 4).pixels.x.value);
    try t.expect(!keystrokeModifiers("!", .{ .shift = true }, false).shift);
    try t.expect(keystrokeModifiers("tab", .{ .shift = true }, false).shift);
    try t.expect(keystrokeModifiers("a", .{ .shift = true }, true).shift);
    try t.expectEqual(.ios, platformInfo("Mac", "MacIntel", 5).os);
    try t.expect(hardwareTextInput(.{ .alt = true }, .ios));
    try t.expect(hardwareTextInput(.{ .alt = true }, .mac));
    try t.expect(!hardwareTextInput(.{ .alt = true }, .windows));
    try t.expect(hardwareTextInput(.{ .alt = true, .control = true }, .windows));
    try t.expect(!hardwareTextInput(.{ .alt = true, .control = true }, .ios));
    try t.expectEqual(.android, platformInfo("Android Linux", "Linux", 2).os);
}
