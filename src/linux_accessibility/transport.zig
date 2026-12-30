//! Native AT-SPI2 D-Bus transport. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
//! Reuse the platform's dynamically loaded libdbus ABI for private
//! connections and message iterators. There is no external GPUI adapter.
const std = @import("std");
const unix = @import("../linux_platform/unix.zig");
const sys = unix.system;
const db = @import("../linux_platform/bus.zig");
const w = @import("wire.zig");
const service = @import("service.zig");
const Factory = @import("factory.zig").Factory;
const Allocator = std.mem.Allocator;
const Ptr = *anyopaque;
const Z = [*:0]const u8;
const Duration = std.Io.Duration;
const Timestamp = std.Io.Timestamp;
const status = "org.a11y.Status";
const a11y = "org.a11y.Bus";
const bus_path = "/org/a11y/bus";
const registry = "org.a11y.atspi.Registry";
const socket = "org.a11y.atspi.Socket";
const dbus = "org.freedesktop.DBus";
const Extra = struct {
    connection_open_private: *const fn (Z, ?Ptr) callconv(.c) ?Ptr,
    bus_register: *const fn (Ptr, ?Ptr) callconv(.c) c_int,
    bus_get_unique_name: *const fn (Ptr) callconv(.c) ?Z,
    connection_get_unix_fd: *const fn (Ptr, *c_int) callconv(.c) c_int,
    connection_has_messages_to_send: *const fn (Ptr) callconv(.c) c_int,
    connection_get_outgoing_size: *const fn (Ptr) callconv(.c) c_long,
    message_get_type: *const fn (Ptr) callconv(.c) c_int,
    message_get_no_reply: *const fn (Ptr) callconv(.c) c_int,
    message_get_reply_serial: *const fn (Ptr) callconv(.c) u32,
    message_get_interface: *const fn (Ptr) callconv(.c) ?Z,
    message_get_member: *const fn (Ptr) callconv(.c) ?Z,
    message_new_method_return: *const fn (Ptr) callconv(.c) ?Ptr,
    message_new_error: *const fn (Ptr, Z, Z) callconv(.c) ?Ptr,
    message_new_signal: *const fn (Z, Z, Z) callconv(.c) ?Ptr,
    fn load(lib: *db.Library) !Extra {
        var api: Extra = undefined;
        inline for (@typeInfo(Extra).@"struct".field_names) |field| {
            @field(api, field) = lib.handle.lookup(@FieldType(Extra, field), "dbus_" ++ field) orelse return error.MissingNativeSymbol;
        }
        return api;
    }
};
/// Fail initialization synchronously when the ABI is unavailable. Loss of
/// a running service is recoverable and handled by the worker retry loop.
pub fn checkLibrary() !void {
    var lib = try db.Library.init();
    defer lib.deinit();
    _ = try Extra.load(&lib);
}

const Connection = struct {
    allocator: Allocator,
    bus: db.Bus,
    api: Extra,
    fd: i32,

    fn init(allocator: Allocator, address: ?w.Z) !Connection {
        var lib = try db.Library.init();
        errdefer lib.deinit();
        const api = try Extra.load(&lib);
        if (lib.api.threads_init_default() == 0) return error.OutOfMemory;
        const conn = if (address) |addr| blk: {
            if (!localAddress(addr)) return error.NonLocalBus;
            break :blk api.connection_open_private(addr.ptr, null) orelse return error.BusUnavailable;
        } else lib.api.bus_get_private(0, null) orelse return error.BusUnavailable;
        errdefer {
            lib.api.connection_close(conn);
            lib.api.connection_unref(conn);
        }
        lib.api.connection_set_exit_on_disconnect(conn, 0);
        if (address != null and api.bus_register(conn, null) == 0) return error.RegistrationFailed;
        var fd: i32 = -1;
        if (api.connection_get_unix_fd(conn, &fd) == 0) return error.NoDescriptor;
        return .{ .allocator = allocator, .bus = .{ .lib = lib, .connection = conn }, .api = api, .fd = fd };
    }
    fn deinit(self: *Connection) void {
        self.bus.deinit();
    }
    fn owned(self: *Connection, ptr: ?Ptr) !db.Message {
        return .{ .api = &self.bus.lib.api, .ptr = ptr orelse return error.OutOfMemory };
    }
    fn pollFd(self: *Connection) sys.pollfd {
        var events: i16 = sys.POLL.IN;
        if (self.api.connection_has_messages_to_send(self.bus.connection) != 0) events |= sys.POLL.OUT;
        return .{ .fd = self.fd, .events = events, .revents = 0 };
    }
    fn send(self: *Connection, msg: db.Message, serial: ?*u32) !void {
        if (self.api.connection_get_outgoing_size(self.bus.connection) > 16 * 1024 * 1024) return error.SlowBus;
        if (self.bus.lib.api.connection_send(self.bus.connection, msg.ptr, serial) == 0) return error.OutOfMemory;
    }
    fn signal(ctx: *anyopaque, s: service.Signal) !void {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        const msg = try self.owned(self.api.message_new_signal(s.path, s.interface, s.member));
        defer msg.deinit();
        try write(self.allocator, msg, s.args);
        try self.send(msg, null);
    }
    fn reply(self: *Connection, svc: *service.Service, request: db.Message) !void {
        var arena: std.heap.ArenaAllocator = .init(svc.allocator);
        defer arena.deinit();
        const no_reply = self.api.message_get_no_reply(request.ptr) != 0;
        const msg = self.answer(svc, arena.allocator(), request) catch |err| blk: {
            if (no_reply) return;
            break :blk try self.owned(self.api.message_new_error(request.ptr, errorName(err), @errorName(err)));
        };
        defer msg.deinit();
        if (!no_reply) try self.send(msg, null);
    }
    fn answer(self: *Connection, svc: *service.Service, a: Allocator, request: db.Message) !db.Message {
        const iface = std.mem.span(self.api.message_get_interface(request.ptr) orelse return error.UnknownInterface);
        const member = std.mem.span(self.api.message_get_member(request.ptr) orelse return error.UnknownMethod);
        const args = try read(a, request);
        const result = try svc.call(a, request.path(), iface, member, args);
        const msg = try self.owned(self.api.message_new_method_return(request.ptr));
        errdefer msg.deinit();
        try write(a, msg, result);
        return msg;
    }
};

fn localAddress(address: w.Str) bool {
    var parts = std.mem.splitScalar(u8, address, ';');
    while (parts.next()) |part| {
        if (!std.mem.startsWith(u8, part, "unix:")) return false;
    }
    return true;
}
fn errorName(err: anyerror) Z {
    const prefix = dbus ++ ".Error.";
    return switch (err) {
        error.UnknownObject => prefix ++ "UnknownObject",
        error.UnknownProperty => prefix ++ "UnknownProperty",
        error.NotSupported => prefix ++ "NotSupported",
        error.PropertyReadOnly => prefix ++ "PropertyReadOnly",
        error.UnknownMethod => prefix ++ "UnknownMethod",
        error.UnknownInterface => prefix ++ "UnknownInterface",
        error.InvalidArgs, error.InvalidBusMessage => prefix ++ "InvalidArgs",
        error.OutOfMemory => prefix ++ "NoMemory",
        else => prefix ++ "Failed",
    };
}
fn write(a: Allocator, msg: db.Message, args: w.Args) !void {
    var out = msg.writer();
    for (args) |v| try append(a, &out, v);
}
fn append(a: Allocator, out: *db.Writer, v: w.Value) anyerror!void {
    switch (v) {
        .i => |n| try out.basic('i', n),
        .n => |n| try out.basic('n', n),
        .u => |n| try out.basic('u', n),
        .d => |n| try out.basic('d', n),
        .b => |b| try out.basic('b', @as(u32, @intFromBool(b))),
        .s, .o => |s| {
            if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidString;
            // No embedded NULs are permitted on D-Bus. Replace each NUL
            // with a single printable byte to keep scalar offsets stable.
            var stack: [256]u8 = undefined;
            const bytes = if (s.len < stack.len) stack[0 .. s.len + 1] else try a.alloc(u8, s.len + 1);
            defer if (s.len >= stack.len) a.free(bytes);
            for (s, 0..) |byte, i| bytes[i] = if (byte == 0) ' ' else byte;
            bytes[s.len] = 0;
            try out.basic(if (v == .o) 'o' else 's', bytes.ptr);
        },
        .record, .entry, .array, .variant => {
            var container = try out.open(switch (v) {
                .record => 'r',
                .entry => 'e',
                .array => 'a',
                .variant => 'v',
                else => unreachable,
            }, switch (v) {
                .array => v.array.element,
                .variant => v.variant.signature,
                else => null,
            });
            if (v == .variant) try append(a, &container, v.variant.value.*) else {
                const items = switch (v) {
                    .record => v.record,
                    .entry => v.entry,
                    .array => v.array.items,
                    else => unreachable,
                };
                for (items) |child| try append(a, &container, child);
            }
            try out.close(&container);
        },
    }
}
fn scalar(r: *db.Reader) !w.Value {
    return switch (r.kind()) {
        'i' => .{ .i = try r.basic('i', i32) },
        'u' => .{ .u = try r.basic('u', u32) },
        'b' => .{ .b = try r.basic('b', u32) != 0 },
        'd' => .{ .d = try r.basic('d', f64) },
        's' => .{ .s = try r.string() },
        else => error.InvalidArgs,
    };
}
fn read(a: Allocator, msg: db.Message) !w.Args {
    var r = msg.reader();
    var args: std.ArrayList(w.Value) = .empty;
    while (r.kind() != 0) {
        if (args.items.len >= 7) return error.InvalidArgs;
        if (r.kind() == 'v') {
            var child = try r.child('v');
            const v = try scalar(&child);
            const sig: w.Z = switch (v) {
                .i => "i",
                .d => "d",
                else => return error.InvalidArgs,
            };
            try args.append(a, try v.boxed(a, sig));
        } else try args.append(a, try scalar(&r));
    }
    return args.items;
}

pub const Status = struct {
    enabled: bool = false,
    reader: bool = false,
    pub fn requested(self: Status) bool {
        return self.enabled or self.reader;
    }
    fn parse(msg: db.Message) !Status {
        var r = msg.reader();
        var dict = try r.child('a');
        var result: Status = .{};
        while (dict.kind() != 0) {
            var pair = try dict.child('e');
            const key = try pair.string();
            if (!w.eq(key, "IsEnabled") and !w.eq(key, "ScreenReaderEnabled")) continue;
            var v = try pair.child('v');
            const value = try v.basic('b', u32) != 0;
            if (w.eq(key, "IsEnabled")) result.enabled = value else result.reader = value;
        }
        return result;
    }
};
fn millis(d: Duration) i32 {
    return @intCast(std.math.clamp(@divTrunc(d.nanoseconds, std.time.ns_per_ms), 1, 60_000));
}
fn getStatus(session: *Connection, timeout: Duration) !Status {
    const msg = try session.bus.method(.{ .name = a11y, .path = bus_path, .interface = w.properties }, "GetAll");
    defer msg.deinit();
    var out = msg.writer();
    try out.string(status);
    const reply = try session.bus.call(msg, millis(timeout));
    defer reply.deinit();
    return Status.parse(reply);
}
fn openAtSpi(session: *Connection, timeout: Duration) !Connection {
    const msg = try session.bus.method(.{ .name = a11y, .path = bus_path, .interface = a11y }, "GetAddress");
    defer msg.deinit();
    const reply = try session.bus.call(msg, millis(timeout));
    defer reply.deinit();
    var r = reply.reader();
    var conn = try Connection.init(session.allocator, try r.string());
    errdefer conn.deinit();
    try conn.bus.watchOwner(registry);
    return conn;
}

/// One session epoch. Read status again on a signal instead of trusting
/// the signal payload. Every reconnect gets a fresh bus name and desktop.
const Session = struct {
    factory: *Factory,
    session: Connection,
    at: ?Connection = null,
    embed_serial: u32 = 0,
    embed_started: Timestamp = .zero,
    desktop: ?db.Message = null,
    fn init(f: *Factory) !Session {
        var c = try Connection.init(f.allocator, f.service.options.session_address);
        errdefer c.deinit();
        try c.bus.watchOwner(a11y);
        try c.bus.subscribe("type='signal',sender='" ++ a11y ++ "',path='" ++ bus_path ++ "',interface='" ++ w.properties ++ "',member='PropertiesChanged',arg0='" ++ status ++ "'");
        return .{ .factory = f, .session = c };
    }
    fn closeAt(self: *Session) void {
        const c = if (self.at) |*b| b else return;
        const svc = &self.factory.service;
        svc.setEnabled(false);
        if (self.desktop != null) self.socketRequest("Unembed", null) catch {};
        // Give final destruction events and Unembed a bounded write drain.
        // dbus_connection_flush has no deadline when the peer stops reading.
        const start = Timestamp.now(self.factory.io, .awake);
        while (c.api.connection_has_messages_to_send(c.bus.connection) != 0) {
            if (start.untilNow(self.factory.io, .awake).toMilliseconds() >= 100) break;
            if (c.bus.lib.api.connection_read_write(c.bus.connection, 5) == 0) break;
        }
        if (self.desktop) |reply| reply.deinit();
        self.desktop = null;
        svc.sink = null;
        svc.resync = false;
        svc.desktop_name = "";
        svc.desktop_path = w.null_path;
        svc.bus_name = "";
        svc.application_id = -1;
        c.deinit();
        self.at = null;
    }
    fn socketRequest(self: *Session, member: Z, serial: ?*u32) !void {
        const c = &self.at.?;
        const msg = try c.bus.method(.{ .name = registry, .path = w.root, .interface = socket }, member);
        defer msg.deinit();
        if (serial == null) msg.api.message_set_no_reply(msg.ptr, 1);
        const name = std.mem.span(c.api.bus_get_unique_name(c.bus.connection) orelse return error.NoUniqueName);
        var out = msg.writer();
        var obj = try out.open('r', null);
        try obj.string(name);
        try obj.basic('o', @as(Z, w.root));
        try out.close(&obj);
        try c.send(msg, serial);
    }
    fn refresh(self: *Session) !void {
        const svc = &self.factory.service;
        const state = try getStatus(&self.session, svc.options.timeout);
        if (!state.requested()) return self.closeAt();
        if (self.at != null or self.factory.stop.load(.acquire)) return;
        self.at = try openAtSpi(&self.session, svc.options.timeout);
        errdefer self.closeAt();
        const c = &self.at.?;
        svc.bus_name = std.mem.span(c.api.bus_get_unique_name(c.bus.connection) orelse return error.NoUniqueName);
        svc.sink = .{ .context = c, .send = Connection.signal };
        // Embed is asynchronous. The registry is free to call Set(Id) or
        // query the application while the reply is still outstanding.
        try self.socketRequest("Embed", &self.embed_serial);
        self.embed_started = .now(self.factory.io, .awake);
    }
    fn dispatch(self: *Session, msg: db.Message) !void {
        var owned = true;
        defer if (owned) msg.deinit();
        const svc = &self.factory.service;
        const c = &self.at.?;
        const kind = c.api.message_get_type(msg.ptr);
        if (kind == 1) return c.reply(svc, msg);
        if (kind == 4) {
            if (ownerLost(msg, registry)) return error.RegistryLost;
            return;
        }
        if (self.desktop != null or c.api.message_get_reply_serial(msg.ptr) != self.embed_serial) return;
        if (kind != 2) return error.EmbedFailed;
        var input = msg.reader();
        var pair = try input.child('r');
        const name = try pair.string();
        const path = std.mem.span(try pair.basic('o', Z));
        if (name.len == 0 or pair.kind() != 0 or input.kind() != 0) return error.InvalidBusMessage;
        self.desktop = msg;
        owned = false;
        svc.desktop_name = name;
        svc.desktop_path = path;
        svc.setEnabled(true);
    }
    fn loop(self: *Session) !void {
        const f = self.factory;
        defer self.closeAt();
        if (f.stop.load(.acquire)) return;
        try self.refresh();
        while (!f.stop.load(.acquire)) {
            f.drain();
            if (f.service.first == null) return;
            if (f.service.resync) return error.ResyncRequired;
            // Bound each batch so a busy AT cannot starve window teardown.
            var dirty = false;
            var again = false;
            for (0..64) |_| {
                const msg = try self.session.bus.next(0) orelse break;
                defer msg.deinit();
                if (ownerLost(msg, a11y)) return error.AccessibilityBusLost;
                if (msg.signal(w.properties, "PropertiesChanged") and w.eq(msg.path(), bus_path)) dirty = true;
            } else again = true;
            if (dirty) try self.refresh();
            var wait: i32 = -1;
            if (self.at) |*c| {
                for (0..128) |_| {
                    const msg = try c.bus.next(0) orelse break;
                    try self.dispatch(msg);
                } else again = true;
                if (self.desktop == null) {
                    const elapsed = self.embed_started.untilNow(f.io, .awake);
                    wait = millis(f.service.options.timeout) - @as(i32, @intCast(@min(elapsed.toMilliseconds(), 60_000)));
                    if (wait <= 0) return error.EmbedTimeout;
                }
            }
            if (f.service.resync) return error.ResyncRequired;
            if (!again) try poll(f, &self.session, if (self.at) |*c| c else null, wait);
        }
        f.drain();
    }
};
fn ownerLost(msg: db.Message, name: w.Str) bool {
    if (!msg.signal(dbus, "NameOwnerChanged") or !w.eq(msg.sender(), dbus)) return false;
    var r = msg.reader();
    return w.eq(r.string() catch return false, name) and (r.string() catch return false).len > 0;
}
fn poll(f: *Factory, session: ?*Connection, at: ?*Connection, timeout: i32) !void {
    const none = sys.pollfd{ .fd = -1, .events = 0, .revents = 0 };
    var fds = [_]sys.pollfd{ .{ .fd = f.wake_fd, .events = sys.POLL.IN, .revents = 0 }, if (session) |c| c.pollFd() else none, if (at) |c| c.pollFd() else none };
    const rc = sys.poll(&fds, fds.len, timeout);
    switch (sys.errno(rc)) {
        .SUCCESS => {},
        .INTR => return,
        else => return error.PollFailed,
    }
    if (fds[0].revents & sys.POLL.IN != 0) {
        var value: u64 = 0;
        _ = sys.read(f.wake_fd, std.mem.asBytes(&value), 8);
    }
    for (fds) |fd| if (fd.revents & (sys.POLL.HUP | sys.POLL.ERR | sys.POLL.NVAL) != 0) return error.BusDisconnected;
}
fn connect(f: *Factory) !void {
    var s = try Session.init(f);
    defer s.session.deinit();
    try s.loop();
}
pub fn run(f: *Factory) void {
    while (!f.stop.load(.acquire)) {
        f.drain();
        // No adapter exists in a force-disabled application. Keep the
        // desktop untouched until a window actually transfers callbacks.
        if (f.service.first == null) {
            poll(f, null, null, -1) catch |err| {
                f.service.report(err);
                return;
            };
            continue;
        }
        connect(f) catch |err| {
            f.service.report(err);
            const start = Timestamp.now(f.io, .awake);
            const delay = millis(f.service.options.retry);
            while (!f.stop.load(.acquire)) {
                f.drain();
                const elapsed = start.untilNow(f.io, .awake).toMilliseconds();
                if (elapsed >= delay) break;
                poll(f, null, null, delay - @as(i32, @intCast(elapsed))) catch break;
            }
        };
    }
    f.drain();
}

test "AT-SPI transport accepts only local private addresses and bounded timeouts" {
    const t = std.testing;
    try t.expect(localAddress("unix:path=/run/test/bus,guid=0000;unix:abstract=/tmp/dbus-test"));
    try t.expect(!localAddress("unix:path=/run/test/bus;tcp:host=example"));
    try t.expect(!localAddress("autolaunch:"));
    try t.expectEqual(1, millis(.zero));
    try t.expectEqual(60_000, millis(.max));
}

test "AT-SPI Linux libdbus status, signals, cache and typed request encoding in memory" {
    if (!unix.desktop or !@import("builtin").link_libc) return error.SkipZigTest;
    const t = std.testing;
    var lib = try db.Library.init();
    defer lib.deinit();
    const api = try Extra.load(&lib);
    try t.expect(lib.api.threads_init_default() != 0);
    const signature = lib.handle.lookup(*const fn (Ptr) callconv(.c) Z, "dbus_message_get_signature") orelse return error.MissingNativeSymbol;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const V = w.Value;
    const msg = try db.Message.init(&lib.api, .{ .name = a11y, .path = bus_path, .interface = w.properties }, "GetAll");
    defer msg.deinit();
    var out = msg.writer();
    var entries = try out.open('a', "{sv}");
    try entries.option("IsEnabled", .{ .boolean = false });
    try entries.option("ScreenReaderEnabled", .{ .boolean = true });
    try out.close(&entries);
    const state = try Status.parse(msg);
    try t.expect(!state.enabled and state.reader and state.requested());
    const event = db.Message{ .api = &lib.api, .ptr = api.message_new_signal(w.root, "org.a11y.atspi.Event.Object", "ChildrenChanged") orelse return error.OutOfMemory };
    defer event.deinit();
    try write(a, event, &.{ V.string("add"), V.int(1), V.int(0), try (try V.reference(a, ":1.23", w.root)).boxed(a, "(so)"), V.list("{sv}", &.{}) });
    try t.expectEqualStrings("siiva{sv}", std.mem.span(signature(event.ptr)));
    var svc = service.Service{ .allocator = t.allocator, .options = .{ .application_name = &@as([300]u8, @splat(65)) }, .bus_name = ":1.23" };
    const items = try svc.call(a, w.cache, w.Interface.cache.name(), "GetItems", &.{});
    const cached = db.Message{ .api = &lib.api, .ptr = api.message_new_signal(w.cache, w.Interface.cache.name(), "TestItems") orelse return error.OutOfMemory };
    defer cached.deinit();
    try write(a, cached, items);
    try t.expectEqualStrings("a" ++ w.item, std.mem.span(signature(cached.ptr)));
    const set = try db.Message.init(&lib.api, .{ .name = registry, .path = w.root, .interface = w.properties }, "Set");
    defer set.deinit();
    try write(a, set, &.{ V.string(w.Interface.value.name()), V.string("CurrentValue"), try V.number(12.25).boxed(a, "d") });
    const args = try read(a, set);
    try t.expect(w.check(args, "ssv"));
    try t.expectEqual(12.25, args[2].variant.value.d);
}

/// A synthetic status provider and registry on one disposable Linux bus.
/// Nothing here reads a desktop address or contacts the user's registry.
const TestPeer = struct {
    conn: Connection,
    addr: w.Z,
    fn init(addr: w.Z) !TestPeer {
        var c = try Connection.init(std.testing.allocator, addr);
        errdefer c.deinit();
        const request = c.bus.lib.handle.lookup(*const fn (Ptr, Z, u32, ?Ptr) callconv(.c) c_int, "dbus_bus_request_name") orelse return error.MissingNativeSymbol;
        if (request(c.bus.connection, a11y, 4, null) != 1 or request(c.bus.connection, registry, 4, null) != 1) return error.BusNotIsolated;
        return .{ .conn = c, .addr = addr };
    }
    fn next(self: *TestPeer, member: w.Str) !db.Message {
        const start = Timestamp.now(std.testing.io, .awake);
        while (start.untilNow(std.testing.io, .awake).toMilliseconds() < 3000) {
            const msg = try self.conn.bus.next(50) orelse continue;
            if (self.conn.api.message_get_type(msg.ptr) == 1 and w.eq(std.mem.span(self.conn.api.message_get_member(msg.ptr) orelse ""), member)) return msg;
            msg.deinit();
        }
        return error.Timeout;
    }
    fn respond(self: *TestPeer, request: db.Message, args: w.Args) !void {
        const msg = try self.conn.owned(self.conn.api.message_new_method_return(request.ptr));
        defer msg.deinit();
        try write(std.testing.allocator, msg, args);
        try self.conn.send(msg, null);
        msg.api.connection_flush(self.conn.bus.connection);
    }
    fn statusReply(self: *TestPeer, enabled: bool) !void {
        const msg = try self.next("GetAll");
        defer msg.deinit();
        var r = msg.reader();
        try std.testing.expectEqualStrings(status, try r.string());
        const flag = w.Value.boolean(enabled);
        const entry = w.Value{ .entry = &.{ w.Value.string("ScreenReaderEnabled"), .{ .variant = .{ .signature = "b", .value = &flag } } } };
        try self.respond(msg, &.{w.Value.list("{sv}", &.{entry})});
    }
    fn change(self: *TestPeer, enabled: bool) !void {
        const msg = try self.conn.owned(self.conn.api.message_new_signal(bus_path, w.properties, "PropertiesChanged"));
        defer msg.deinit();
        try write(std.testing.allocator, msg, &.{ w.Value.string(status), w.Value.list("{sv}", &.{}), w.Value.list("s", &.{w.Value.string("ScreenReaderEnabled")}) });
        try self.conn.send(msg, null);
        msg.api.connection_flush(self.conn.bus.connection);
        try self.statusReply(enabled);
    }
    fn embed(self: *TestPeer, a: Allocator) !w.Z {
        const address = try self.next("GetAddress");
        defer address.deinit();
        try self.respond(address, &.{w.Value.string(self.addr)});
        const request = try self.next("Embed");
        defer request.deinit();
        var r = request.reader();
        var ref = try r.child('r');
        const name = try a.dupeSentinel(u8, try ref.string(), 0);
        try std.testing.expectEqualStrings(request.sender(), name);
        try std.testing.expectEqualStrings(w.root, std.mem.span(try ref.basic('o', Z)));
        // Reentrant Set(Id) during Embed would deadlock a blocking adapter.
        const set = try self.conn.bus.method(.{ .name = name, .path = w.root, .interface = w.properties }, "Set");
        defer set.deinit();
        try write(a, set, &.{ w.Value.string(w.Interface.application.name()), w.Value.string("Id"), try w.Value.int(77).boxed(a, "i") });
        const set_reply = try self.conn.bus.call(set, 1500);
        set_reply.deinit();
        const desktop = std.mem.span(self.conn.api.bus_get_unique_name(self.conn.bus.connection).?);
        try self.respond(request, &.{try w.Value.reference(a, desktop, w.root)});
        return name;
    }
};

test "AT-SPI isolated Linux private bus status activation Embed action and Unembed" {
    const builtin = @import("builtin");
    if (!unix.desktop or !builtin.link_libc) return error.SkipZigTest;
    const t = std.testing;
    const addr = t.environ.getPosix("ZGPUI_TEST_ATSPI_ADDRESS") orelse return error.SkipZigTest;
    if (!std.mem.startsWith(u8, addr, "unix:path=/tmp/zgpui-atspi-") or std.mem.findScalar(u8, addr, ';') != null or
        std.mem.find(u8, addr, "..") != null or !std.mem.endsWith(u8, addr, "/bus")) return error.BusNotIsolated;
    const ax = @import("../a11y.zig");
    const Capture = struct {
        initial: ax.TreeUpdate,
        active: std.atomic.Value(bool) = .init(false),
        clicked: std.atomic.Value(bool) = .init(false),
        fn get(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn activate(ctx: *anyopaque) ?ax.TreeUpdate {
            const self = get(ctx);
            self.active.store(true, .release);
            return self.initial.clone();
        }
        fn deactivate(ctx: *anyopaque) void {
            get(ctx).active.store(false, .release);
        }
        fn action(ctx: *anyopaque, r: ax.ActionRequest) void {
            if (r.action == .click and r.target_node == 2) get(ctx).clicked.store(true, .release);
        }
        fn wait(self: *@This(), enabled: bool) !void {
            const start = Timestamp.now(t.io, .awake);
            while (self.active.load(.acquire) != enabled) {
                if (start.untilNow(t.io, .awake).toMilliseconds() > 3000) return error.Timeout;
                try std.Io.sleep(t.io, .fromMilliseconds(2), .awake);
            }
        }
    };
    const Wayland = struct {
        context: *anyopaque,
        destroy: *const fn (*anyopaque) void,
        focus: *const fn (*anyopaque, bool) void,
        update: *const fn (*anyopaque, ax.TreeUpdate) void,
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var peer = try TestPeer.init(addr);
    defer peer.conn.deinit();
    var builder = ax.A11yNodeBuilder.init(t.allocator);
    defer builder.deinit();
    try builder.beginFrame("Window", null);
    _ = try builder.pushLeaf(2, .{ .role = .button, .label = "Open", .actions = .initOne(.click) });
    var capture = Capture{ .initial = try builder.finalize() };
    defer capture.initial.deinit();
    const f = try Factory.init(t.allocator, t.io, .{ .session_address = addr, .timeout = .fromSeconds(3) });
    defer f.deinit();
    const wl = try f.wayland(Wayland, @fromBackingInt(7), .{ .context = &capture, .activation = Capture.activate, .action = Capture.action, .deactivation = Capture.deactivate });
    defer wl.destroy(wl.context);
    wl.focus(wl.context, true);
    try peer.statusReply(false);
    try t.expect(!capture.active.load(.acquire));
    try peer.change(true);
    const name = try peer.embed(arena.allocator());
    try capture.wait(true);
    const click = try peer.conn.bus.method(.{ .name = name, .path = w.prefix ++ "1/2", .interface = w.Interface.action.name() }, "DoAction");
    defer click.deinit();
    try write(t.allocator, click, &.{w.Value.int(0)});
    const reply = try peer.conn.bus.call(click, 2000);
    defer reply.deinit();
    var result = reply.reader();
    try t.expectEqual(1, try result.basic('b', u32));
    try t.expect(capture.clicked.load(.acquire));
    try peer.change(false);
    try capture.wait(false);
    const unembed = try peer.next("Unembed");
    unembed.deinit();
    try peer.change(true);
    const second = try peer.embed(arena.allocator());
    try t.expect(!w.eq(name, second));
    try capture.wait(true);
}
