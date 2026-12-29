//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/xdg_desktop_portal.rs.
//! Read the rendering mode first. A connection owns a listener and generation
//! so delayed events cannot repaint windows in a different session.
const std = @import("std");
const db = @import("bus.zig");
const t = @import("../platform_types.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
pub const RenderingMode = enum { grayscale, subpixel };
pub const Event = union(enum) {
    window_appearance: t.WindowAppearance,
    cursor_theme: []const u8,
    cursor_size: u32,
    button_layout: []const u8,
    text_scale_factor: f32,
    text_rendering_mode: RenderingMode,

    pub fn clone(self: Event, a: Allocator) !Event {
        return switch (self) {
            .cursor_theme => |s| .{ .cursor_theme = try a.dupe(u8, s) },
            .button_layout => |s| .{ .button_layout = try a.dupe(u8, s) },
            else => self,
        };
    }
    pub fn deinit(self: Event, a: Allocator) void {
        switch (self) {
            .cursor_theme, .button_layout => |s| a.free(s),
            else => {},
        }
    }
};

pub fn textScaleFactor(value: f64) ?f32 {
    if (!std.math.isFinite(value) or value <= 0) return null;
    return @floatCast(std.math.clamp(value, 0.5, 3.0));
}

pub fn textRenderingMode(antialiasing: []const u8, order: ?[]const u8) ?RenderingMode {
    if (eq(u8, antialiasing, "none") or eq(u8, antialiasing, "grayscale")) return .grayscale;
    if (!eq(u8, antialiasing, "rgba")) return null;
    const subpixels = order orelse return .subpixel;
    for ([_][]const u8{ "bgr", "vrgb", "vbgr" }) |unsupported| {
        if (eq(u8, subpixels, unsupported)) return .grayscale;
    }
    return .subpixel;
}

pub const name = "org.freedesktop.portal.Desktop";
pub const path = "/org/freedesktop/portal/desktop";
pub fn service(comptime interface: []const u8) db.Service {
    return .{ .name = name, .path = path, .interface = "org.freedesktop.portal." ++ interface };
}
const gnome = "org.gnome.desktop.interface";
const Key = struct { group: [:0]const u8 = gnome, name: [:0]const u8 };
const aa: Key = .{ .name = "font-antialiasing" };
const rgba: Key = .{ .name = "font-rgba-order" };
const settings = [_]Key{
    .{ .group = "org.freedesktop.appearance", .name = "color-scheme" },
    .{ .name = "cursor-theme" },
    .{ .name = "cursor-size" },
    .{ .group = "org.gnome.desktop.wm.preferences", .name = "button-layout" },
    .{ .name = "text-scaling-factor" },
};

fn read(bus: *db.Bus, key: Key) !db.Message {
    const method = try bus.method(service("Settings"), "Read");
    defer method.deinit();
    var args = method.writer();
    try args.string(key.group);
    try args.string(key.name);
    return bus.call(method, 1500);
}

fn readString(msg: db.Message) ![]const u8 {
    var r = msg.reader();
    var value = try r.value();
    return value.string();
}

fn rendering(bus: *db.Bus, sink: anytype) void {
    const antialias = read(bus, aa) catch return;
    defer antialias.deinit();
    const order = read(bus, rgba) catch null;
    defer if (order) |msg| msg.deinit();
    const mode = textRenderingMode(readString(antialias) catch return, if (order) |msg| readString(msg) catch null else null) orelse return;
    sink.postSetting(.{ .text_rendering_mode = mode });
}

fn deliver(sink: anytype, key: Key, args: *db.Reader) !void {
    var value = try args.value();
    if (eq(u8, key.name, "color-scheme")) {
        sink.postSetting(.{ .window_appearance = if (try value.basic('u', u32) == 1) .dark else .light });
    } else if (eq(u8, key.name, "cursor-theme")) {
        sink.postSetting(.{ .cursor_theme = try value.string() });
    } else if (eq(u8, key.name, "cursor-size")) {
        sink.postSetting(.{ .cursor_size = @bitCast(try value.basic('i', i32)) });
    } else if (eq(u8, key.name, "button-layout")) {
        sink.postSetting(.{ .button_layout = try value.string() });
    } else if (eq(u8, key.name, "text-scaling-factor")) {
        if (textScaleFactor(try value.basic('d', f64))) |scale| sink.postSetting(.{ .text_scale_factor = scale });
    }
}

pub fn listen(listener: *db.Listener, sink: anytype) !void {
    var bus = try db.Bus.init(false);
    defer bus.deinit();
    try bus.subscribe("type='signal',sender='" ++ name ++ "',path='" ++ path ++ "',interface='org.freedesktop.portal.Settings',member='SettingChanged'");
    rendering(&bus, sink);
    for (settings) |key| {
        if (!listener.running()) return;
        const reply = read(&bus, key) catch continue;
        defer reply.deinit();
        var args = reply.reader();
        deliver(sink, key, &args) catch continue;
    }
    while (listener.running()) {
        const msg = try bus.next(100) orelse continue;
        defer msg.deinit();
        if (!msg.signal(service("Settings").interface, "SettingChanged")) continue;
        var args = msg.reader();
        const group = args.string() catch continue;
        const setting = args.string() catch continue;
        if (eq(u8, group, gnome) and (eq(u8, setting, aa.name) or eq(u8, setting, rgba.name))) {
            rendering(&bus, sink);
            continue;
        }
        for (settings) |key| {
            if (eq(u8, key.group, group) and eq(u8, key.name, setting)) deliver(sink, key, &args) catch break;
        }
    }
}

test "linux desktop portal scale and horizontal RGB settings" {
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |v| try std.testing.expect(textScaleFactor(v) == null);
    try std.testing.expectEqual(0.5, textScaleFactor(0.1).?);
    try std.testing.expectEqual(1.25, textScaleFactor(1.25).?);
    try std.testing.expectEqual(3, textScaleFactor(1e200).?);
    for ([_][]const u8{ "rgb", "bgr", "vrgb", "vbgr" }) |order| {
        try std.testing.expectEqual(.grayscale, textRenderingMode("none", order).?);
        try std.testing.expectEqual(.grayscale, textRenderingMode("grayscale", order).?);
        try std.testing.expectEqual(if (eq(u8, order, "rgb")) RenderingMode.subpixel else .grayscale, textRenderingMode("rgba", order).?);
    }
    try std.testing.expectEqual(.subpixel, textRenderingMode("rgba", null).?);
    try std.testing.expectEqual(.subpixel, textRenderingMode("rgba", "other").?);
    try std.testing.expect(textRenderingMode("subpixel", "rgb") == null);
}
