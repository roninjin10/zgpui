//! Public libdbus-1 ABI used by the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{power,system_notifications,xdg_desktop_portal,platform}.rs.
//! A private connection and its message owners belong to one worker. Never
//! pass a borrowed message string across a thread or past Message.deinit.
const std = @import("std");
const native = @import("native.zig");
const Ptr = *anyopaque;
const Z = [*:0]const u8;
const Error = extern struct {
    name: ?Z = null,
    message: ?Z = null,
    flags: u32 = 0,
    padding: ?Ptr = null,
};
/// DBusMessageIter is opaque. The public ABI fits in 16 pointer-sized
/// slots on Linux LP64 and 16 64-bit slots on ILP32.
const Iter = extern struct { storage: [16]u64 = undefined };
const Api = struct {
    threads_init_default: *const fn () callconv(.c) c_int,
    bus_get_private: *const fn (c_int, ?*Error) callconv(.c) ?Ptr,
    bus_add_match: *const fn (Ptr, Z, ?*Error) callconv(.c) void,
    connection_set_exit_on_disconnect: *const fn (Ptr, c_int) callconv(.c) void,
    connection_close: *const fn (Ptr) callconv(.c) void,
    connection_unref: *const fn (Ptr) callconv(.c) void,
    connection_read_write: *const fn (Ptr, c_int) callconv(.c) c_int,
    connection_pop_message: *const fn (Ptr) callconv(.c) ?Ptr,
    connection_send_with_reply_and_block: *const fn (Ptr, Ptr, c_int, ?*Error) callconv(.c) ?Ptr,
    connection_send: *const fn (Ptr, Ptr, ?*u32) callconv(.c) c_int,
    connection_flush: *const fn (Ptr) callconv(.c) void,
    error_init: *const fn (*Error) callconv(.c) void,
    error_free: *const fn (*Error) callconv(.c) void,
    message_new_method_call: *const fn (Z, Z, Z, Z) callconv(.c) ?Ptr,
    message_is_signal: *const fn (Ptr, Z, Z) callconv(.c) c_int,
    message_get_path: *const fn (Ptr) callconv(.c) ?Z,
    message_get_sender: *const fn (Ptr) callconv(.c) ?Z,
    message_set_no_reply: *const fn (Ptr, c_int) callconv(.c) void,
    message_unref: *const fn (Ptr) callconv(.c) void,
    message_iter_init_append: *const fn (Ptr, *Iter) callconv(.c) void,
    message_iter_append_basic: *const fn (*Iter, c_int, *const anyopaque) callconv(.c) c_int,
    message_iter_open_container: *const fn (*Iter, c_int, ?Z, *Iter) callconv(.c) c_int,
    message_iter_close_container: *const fn (*Iter, *Iter) callconv(.c) c_int,
    message_iter_init: *const fn (Ptr, *Iter) callconv(.c) c_int,
    message_iter_get_arg_type: *const fn (*Iter) callconv(.c) c_int,
    message_iter_get_basic: *const fn (*Iter, Ptr) callconv(.c) void,
    message_iter_next: *const fn (*Iter) callconv(.c) c_int,
    message_iter_recurse: *const fn (*Iter, *Iter) callconv(.c) void,
};
pub const Library = native.Library(Api, "libdbus-1.so.3", "dbus_");
pub const Service = struct { name: Z, path: Z, interface: Z };
pub const Bus = struct {
    lib: Library,
    connection: Ptr,
    pub fn init(system: bool) !Bus {
        var lib = try Library.init();
        errdefer lib.deinit();
        if (lib.api.threads_init_default() == 0) return error.OutOfMemory;
        const conn = lib.api.bus_get_private(@intFromBool(system), null) orelse return error.BusUnavailable;
        lib.api.connection_set_exit_on_disconnect(conn, 0);
        return .{ .lib = lib, .connection = conn };
    }
    pub fn deinit(self: *Bus) void {
        self.lib.api.connection_close(self.connection);
        self.lib.api.connection_unref(self.connection);
        self.lib.deinit();
    }
    pub fn subscribe(self: *Bus, rule: Z) !void {
        var err: Error = .{};
        const api = &self.lib.api;
        api.error_init(&err);
        defer api.error_free(&err);
        api.bus_add_match(self.connection, rule, &err);
        if (err.name != null) return error.SubscriptionFailed;
    }
    pub fn watchOwner(self: *Bus, comptime name: []const u8) !void {
        try self.subscribe("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ name ++ "'");
    }
    pub fn method(self: *Bus, service: Service, name: Z) !Message {
        return Message.init(&self.lib.api, service, name);
    }
    pub fn call(self: *Bus, message: Message, timeout_ms: i32) !Message {
        var err: Error = .{};
        const api = &self.lib.api;
        api.error_init(&err);
        defer api.error_free(&err);
        const reply = api.connection_send_with_reply_and_block(self.connection, message.ptr, timeout_ms, &err) orelse {
            if (err.name) |z| {
                const name = std.mem.span(z);
                if (std.mem.endsWith(u8, name, "ServiceUnknown") or std.mem.endsWith(u8, name, "UnknownMethod") or std.mem.endsWith(u8, name, "UnknownInterface")) return error.PortalNotFound;
                if (std.mem.endsWith(u8, name, "NoReply") or std.mem.endsWith(u8, name, "Timeout")) return error.Timeout;
            }
            return error.BusMethodFailed;
        };
        return .{ .api = api, .ptr = reply };
    }
    pub fn send(self: *Bus, message: Message) !void {
        self.lib.api.message_set_no_reply(message.ptr, 1);
        if (self.lib.api.connection_send(self.connection, message.ptr, null) == 0) return error.OutOfMemory;
        self.lib.api.connection_flush(self.connection);
    }
    pub fn next(self: *Bus, timeout_ms: i32) !?Message {
        const api = &self.lib.api;
        const c = self.connection;
        if (api.connection_pop_message(c)) |ptr| return .{ .api = api, .ptr = ptr };
        if (api.connection_read_write(c, timeout_ms) == 0) return error.BusDisconnected;
        return .{ .api = api, .ptr = api.connection_pop_message(c) orelse return null };
    }
};

pub const Message = struct {
    api: *const Api,
    ptr: Ptr,
    pub fn init(api: *const Api, service: Service, name: Z) !Message {
        return .{ .api = api, .ptr = api.message_new_method_call(service.name, service.path, service.interface, name) orelse return error.OutOfMemory };
    }
    pub fn deinit(self: Message) void {
        self.api.message_unref(self.ptr);
    }
    pub fn writer(self: Message) Writer {
        var result: Writer = .{ .api = self.api };
        self.api.message_iter_init_append(self.ptr, &result.iter);
        return result;
    }
    pub fn reader(self: Message) Reader {
        var result: Reader = .{ .api = self.api };
        _ = self.api.message_iter_init(self.ptr, &result.iter);
        return result;
    }
    pub fn signal(self: Message, interface: Z, member: Z) bool {
        return self.api.message_is_signal(self.ptr, interface, member) != 0;
    }
    pub fn path(self: Message) []const u8 {
        return std.mem.span(self.api.message_get_path(self.ptr) orelse return "");
    }
    pub fn sender(self: Message) []const u8 {
        return std.mem.span(self.api.message_get_sender(self.ptr) orelse return "");
    }
    /// A replaced service cannot finish requests made through its predecessor.
    pub fn lostOwner(self: Message, name: []const u8, owner: []const u8) bool {
        if (!self.signal("org.freedesktop.DBus", "NameOwnerChanged") or !std.mem.eql(u8, self.sender(), "org.freedesktop.DBus")) return false;
        var args = self.reader();
        return std.mem.eql(u8, args.string() catch return false, name) and std.mem.eql(u8, args.string() catch return false, owner);
    }
};

pub const Writer = struct {
    api: *const Api,
    iter: Iter = .{},
    pub fn basic(self: *Writer, kind: u8, value: anytype) !void {
        if (self.api.message_iter_append_basic(&self.iter, kind, @ptrCast(&value)) == 0) return error.OutOfMemory;
    }
    pub fn string(self: *Writer, value: [:0]const u8) !void {
        if (!std.unicode.utf8ValidateSlice(value) or std.mem.findScalar(u8, value, 0) != null) return error.InvalidString;
        try self.basic('s', value.ptr);
    }
    pub fn open(self: *Writer, kind: u8, signature: ?Z) !Writer {
        var child: Writer = .{ .api = self.api };
        if (self.api.message_iter_open_container(&self.iter, kind, signature, &child.iter) == 0) return error.OutOfMemory;
        return child;
    }
    pub fn close(self: *Writer, child: *Writer) !void {
        if (self.api.message_iter_close_container(&self.iter, &child.iter) == 0) return error.OutOfMemory;
    }
    /// Append one {sv} entry. File paths are NUL-terminated byte arrays,
    /// independent of the UTF-8 requirement on D-Bus string arguments.
    pub fn option(self: *Writer, name: [:0]const u8, value: union(enum) { text: [:0]const u8, bytes: [:0]const u8, boolean: bool }) !void {
        var entry = try self.open('e', null);
        try entry.string(name);
        var variant = try entry.open('v', switch (value) {
            .text => "s",
            .bytes => "ay",
            .boolean => "b",
        });
        switch (value) {
            .text => |v| try variant.string(v),
            .boolean => |v| try variant.basic('b', @as(u32, @intFromBool(v))),
            .bytes => |v| {
                var array = try variant.open('a', "y");
                for (v.ptr[0 .. v.len + 1]) |byte| try array.basic('y', byte);
                try variant.close(&array);
            },
        }
        try entry.close(&variant);
        try self.close(&entry);
    }
};

pub const Reader = struct {
    api: *const Api,
    iter: Iter = .{},
    pub fn kind(self: *Reader) c_int {
        return self.api.message_iter_get_arg_type(&self.iter);
    }
    pub fn next(self: *Reader) void {
        _ = self.api.message_iter_next(&self.iter);
    }
    pub fn child(self: *Reader, expected: u8) !Reader {
        if (self.kind() != expected) return error.InvalidBusMessage;
        var out: Reader = .{ .api = self.api };
        self.api.message_iter_recurse(&self.iter, &out.iter);
        self.next();
        return out;
    }
    pub fn basic(self: *Reader, comptime expected: u8, comptime T: type) !T {
        if (self.kind() != expected) return error.InvalidBusMessage;
        var out: T = undefined;
        self.api.message_iter_get_basic(&self.iter, @ptrCast(&out));
        self.next();
        return out;
    }
    pub fn string(self: *Reader) ![:0]const u8 {
        return std.mem.span(try self.basic('s', Z));
    }
    pub fn value(self: *Reader) !Reader {
        var out = self.*;
        while (out.kind() == 'v') out = try out.child('v');
        return out;
    }
};

test "linux libdbus in-memory nested variants, arrays and UTF-8" {
    if (@import("builtin").os.tag != .linux or !@import("builtin").link_libc) return error.SkipZigTest;
    var lib = try Library.init();
    defer lib.deinit();
    const msg = try Message.init(&lib.api, .{ .name = "org.example.Test", .path = "/test", .interface = "org.example.Test" }, "OpenFile");
    defer msg.deinit();
    var writer = msg.writer();
    try writer.string("á");
    var opts = try writer.open('a', "{sv}");
    try opts.option("modal", .{ .boolean = true });
    try opts.option("current_folder", .{ .bytes = "/\xff" });
    try writer.close(&opts);
    var r = msg.reader();
    try std.testing.expectEqualStrings("á", try r.string());
    var options = try r.child('a');
    var first = try options.child('e');
    try std.testing.expectEqualStrings("modal", try first.string());
    var b = try first.value();
    try std.testing.expectEqual(1, try b.basic('b', u32));
    var second = try options.child('e');
    try std.testing.expectEqualStrings("current_folder", try second.string());
    var variant = try second.value();
    var bytes = try variant.child('a');
    for ("/\xff\x00") |c| try std.testing.expectEqual(c, try bytes.basic('y', u8));
}

/// One cancellable subscription group per lifetime. The platform joins it
/// before freeing its event sink. read_write timeouts bound idle shutdown.
pub const Listener = struct {
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn start(self: *Listener, sink: anytype, comptime listen: anytype) void {
        if (self.thread != null) return;
        self.stop.store(false, .release);
        const Runner = struct {
            fn run(listener: *Listener, target: @TypeOf(sink)) void {
                listen(listener, target) catch |err| std.log.debug("desktop listener stopped ({t})", .{err});
            }
        };
        self.thread = std.Thread.spawn(.{}, Runner.run, .{ self, sink }) catch return;
    }

    pub fn deinit(self: *Listener) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    pub fn running(self: *Listener) bool {
        return !self.stop.load(.acquire);
    }
};
