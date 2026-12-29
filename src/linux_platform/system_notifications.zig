//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/system_notifications.rs.
//! Each notification has a private session bus subscription. A response
//! carries application IDs, never server IDs or transport action names.
const std = @import("std");
const db = @import("bus.zig");
const native = @import("native.zig");
const t = @import("../platform_types.zig");
const Common = @import("common.zig").LinuxCommon;
const Allocator = std.mem.Allocator;
const service: db.Service = .{ .name = "org.freedesktop.Notifications", .path = "/org/freedesktop/Notifications", .interface = "org.freedesktop.Notifications" };
const prefix = "gpui-action-";

pub fn escapeMarkup(a: Allocator, text: []const u8) ![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    for (text) |c| switch (c) {
        '<' => try buf.appendSlice(a, "&lt;"),
        '>' => try buf.appendSlice(a, "&gt;"),
        '&' => try buf.appendSlice(a, "&amp;"),
        else => try buf.append(a, c),
    };
    return buf.toOwnedSliceSentinel(a, 0);
}

pub fn response(n: t.SystemNotification, action: []const u8) ?t.SystemNotificationResponse {
    if (std.mem.eql(u8, action, "default")) return .{ .tag = n.tag.clone() };
    if (!std.mem.startsWith(u8, action, prefix)) return null;
    const index = action[prefix.len..];
    if (index.len == 0 or (index.len > 1 and index[0] == '0')) return null;
    for (index) |c| if (!std.ascii.isDigit(c)) return null;
    const i = std.fmt.parseInt(usize, index, 10) catch return null;
    if (i >= n.actions.len) return null;
    return .{ .tag = n.tag.clone(), .action_id = n.actions[i].id.clone() };
}

fn readsMarkup(bus: *db.Bus) !bool {
    const method = try bus.method(service, "GetCapabilities");
    defer method.deinit();
    const caps = try bus.call(method, 2000);
    defer caps.deinit();
    var args = caps.reader();
    var list = try args.child('a');
    while (list.kind() != 0) if (std.mem.eql(u8, try list.string(), "body-markup")) return true;
    return false;
}

const Job = struct {
    common: *Common,
    notification: t.SystemNotification,
    id: ?[:0]u8,
    name: ?[:0]u8,
    pub const Output = void;
    pub fn deinit(self: *Job) void {
        const a = self.common.allocator;
        self.notification.deinit(a);
        if (self.id) |id| a.free(id);
        if (self.name) |name| a.free(name);
    }
    pub fn run(self: *Job) void {
        self.notify() catch |err| std.log.warn("system notification failed ({t})", .{err});
    }
    fn notify(self: *Job) !void {
        var bus = try db.Bus.init(false);
        defer bus.deinit();
        try bus.subscribe("type='signal',sender='org.freedesktop.Notifications',path='/org/freedesktop/Notifications',interface='org.freedesktop.Notifications'");
        try bus.watchOwner("org.freedesktop.Notifications");
        const method = try bus.method(service, "Notify");
        defer method.deinit();
        var arena = std.heap.ArenaAllocator.init(self.common.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const n = self.notification;
        const raw = n.body.asStr();
        const escape = std.mem.findAny(u8, raw, "&<>") != null and (readsMarkup(&bus) catch true);
        var args = method.writer();
        try args.string(if (self.name) |name| name else "");
        try args.basic('u', @as(u32, 0));
        try args.string("");
        try args.string(try native.string(a, n.title.asStr()));
        try args.string(if (escape) try escapeMarkup(a, raw) else try native.string(a, raw));
        var actions = try args.open('a', "s");
        try actions.string("default");
        try actions.string("default");
        for (n.actions, 0..) |action, i| {
            var buf: [48]u8 = undefined;
            try actions.string(try std.fmt.bufPrintSentinel(&buf, prefix ++ "{d}", .{i}, 0));
            try actions.string(try native.string(a, action.label.asStr()));
        }
        try args.close(&actions);
        var hints = try args.open('a', "{sv}");
        if (self.id) |id| try hints.option("desktop-entry", .{ .text = id });
        try args.close(&hints);
        try args.basic('i', @as(i32, -1));
        const reply = try bus.call(method, 5000);
        defer reply.deinit();
        var r = reply.reader();
        const server_id = try r.basic('u', u32);
        while (!self.common.closing.load(.acquire)) {
            const msg = try bus.next(100) orelse continue;
            defer msg.deinit();
            if (msg.lostOwner("org.freedesktop.Notifications", reply.sender())) return;
            if (!std.mem.eql(u8, msg.sender(), reply.sender())) continue;
            const closed = msg.signal(service.interface, "NotificationClosed");
            if (!closed and !msg.signal(service.interface, "ActionInvoked")) continue;
            var signal = msg.reader();
            if (try signal.basic('u', u32) != server_id) continue;
            if (!closed) {
                if (response(n, try signal.string())) |value| self.common.post(.{ .notification = value });
            }
            return;
        }
    }
};

pub fn show(common: *Common, n: t.SystemNotification) !void {
    const a = common.allocator;
    var job = Job{ .common = common, .notification = try n.clone(a), .id = null, .name = null };
    errdefer job.deinit();
    if (common.app_id) |id| job.id = try native.string(a, id);
    if (common.app_name) |name| job.name = try native.string(a, name);
    const bg = common.foreground_executor.backgroundExecutor();
    defer bg.deinit();
    var task = try bg.spawnBlocking(job);
    task.detach();
}

test "linux notification transport IDs never collide with caller IDs" {
    const a = std.testing.allocator;
    var n = try t.SystemNotification.init(a, "tag", "title", "body", &.{
        .{ .id = .newStatic("default"), .label = .newStatic("Open") },
        .{ .id = .newStatic("__closed"), .label = .newStatic("Close") },
    });
    defer n.deinit(a);
    for ([_][]const u8{ "unknown", "__closed", "gpui-action-", "gpui-action-00", "gpui-action-+1", "gpui-action-2" }) |bad| try std.testing.expect(response(n, bad) == null);
    var body = response(n, "default").?;
    defer body.deinit();
    try std.testing.expect(body.action_id == null);
    var first = response(n, "gpui-action-0").?;
    defer first.deinit();
    try std.testing.expectEqualStrings("default", first.action_id.?.asStr());
    var second = response(n, "gpui-action-1").?;
    defer second.deinit();
    try std.testing.expectEqualStrings("__closed", second.action_id.?.asStr());
    const text = try escapeMarkup(a, "a < b & c > d, Tom &amp; Jerry");
    defer a.free(text);
    try std.testing.expectEqualStrings("a &lt; b &amp; c &gt; d, Tom &amp;amp; Jerry", text);
}
