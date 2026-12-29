//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/power.rs
//! and linux/platform.rs logind PrepareForSleep handling.
const std = @import("std");
const db = @import("bus.zig");
const Mode = @import("../platform_types.zig").PowerMode;
const eq = std.mem.eql;
pub const Event = union(enum) { sleep, wake, mode_changed: Mode };

const properties = "org.freedesktop.DBus.Properties";
const profiles = [_]db.Service{
    .{ .name = "org.freedesktop.UPower.PowerProfiles", .path = "/org/freedesktop/UPower/PowerProfiles", .interface = properties },
    .{ .name = "net.hadess.PowerProfiles", .path = "/net/hadess/PowerProfiles", .interface = properties },
};

pub fn powerMode(profile: []const u8) Mode {
    if (eq(u8, profile, "power-saver")) return .low_power;
    if (eq(u8, profile, "balanced")) return .balanced;
    if (eq(u8, profile, "performance")) return .high_power;
    return .unknown;
}

fn query(bus: *db.Bus, service: db.Service) !Mode {
    const get = try bus.method(service, "Get");
    defer get.deinit();
    var args = get.writer();
    try args.string(std.mem.span(service.name));
    try args.string("ActiveProfile");
    const response = try bus.call(get, 1500);
    defer response.deinit();
    var r = response.reader();
    var variant = try r.value();
    return powerMode(try variant.string());
}

/// Always bypass cached properties. An unfamiliar value from the modern
/// service is authoritative. Only transport errors fall back to net.hadess.
fn current(source: anytype, comptime read: anytype) Mode {
    for (profiles) |service| return read(source, service) catch continue;
    return .unknown;
}

pub fn monitorPowerMode(listener: *db.Listener, sink: anytype) !void {
    var bus = try db.Bus.init(true);
    defer bus.deinit();
    defer sink.postPower(.{ .mode_changed = .unknown });
    for (profiles) |service| {
        var buf: [320]u8 = undefined;
        try bus.subscribe(try std.fmt.bufPrintSentinel(&buf, "type='signal',sender='{s}',path='{s}',interface='" ++ properties ++ "',member='PropertiesChanged'", .{ service.name, service.path }, 0));
        try bus.subscribe(try std.fmt.bufPrintSentinel(&buf, "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='{s}'", .{service.name}, 0));
    }
    var previous: ?Mode = null;
    while (listener.running()) {
        const mode = current(&bus, query);
        if (previous != mode) sink.postPower(.{ .mode_changed = mode });
        previous = mode;
        while (listener.running()) {
            const msg = try bus.next(100) orelse continue;
            defer msg.deinit();
            if (msg.signal(properties, "PropertiesChanged") or msg.signal("org.freedesktop.DBus", "NameOwnerChanged")) break;
        }
    }
}

pub fn listenForSleep(listener: *db.Listener, sink: anytype) !void {
    var bus = try db.Bus.init(true);
    defer bus.deinit();
    try bus.subscribe("type='signal',sender='org.freedesktop.login1',path='/org/freedesktop/login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'");
    while (listener.running()) {
        const msg = try bus.next(100) orelse continue;
        defer msg.deinit();
        if (!msg.signal("org.freedesktop.login1.Manager", "PrepareForSleep")) continue;
        var arg = msg.reader();
        sink.postPower(if (try arg.basic('b', u32) != 0) .sleep else .wake);
    }
}

test "linux power service restarts, uncached fallback and unknown profile" {
    const Mock = struct {
        modern: ?[]const u8 = null,
        legacy: ?[]const u8 = null,
        fn get(self: @This(), service: db.Service) !Mode {
            const value = if (eq(u8, std.mem.span(service.name), std.mem.span(profiles[0].name))) self.modern else self.legacy;
            return powerMode(value orelse return error.NoOwner);
        }
    };
    var state = Mock{};
    try std.testing.expectEqual(.unknown, current(state, Mock.get));
    state.legacy = "power-saver";
    try std.testing.expectEqual(.low_power, current(state, Mock.get));
    state.modern = "performance";
    try std.testing.expectEqual(.high_power, current(state, Mock.get));
    state.modern = "custom";
    try std.testing.expectEqual(.unknown, current(state, Mock.get));
    state.modern = null;
    try std.testing.expectEqual(.low_power, current(state, Mock.get));
    state.legacy = null;
    try std.testing.expectEqual(.unknown, current(state, Mock.get));
    state.modern = "balanced";
    try std.testing.expectEqual(.balanced, current(state, Mock.get));
}
