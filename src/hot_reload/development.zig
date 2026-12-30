//! Native developer connection. Zig rewrite of crates/gpui/src/hot_reload.rs
//! at 8033604e6b36, Apache-2.0. Message fields follow dioxus-devtools-types
//! and subsecond-types 0.7.10. The network worker neither accesses the App
//! nor loads code. Only an explicitly installed host can supply typed code.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const s = @import("../scheduler.zig");
const app = @import("../app.zig");
const hot = @import("../hot_reload.zig");
const socket = @import("socket.zig");
const Target = hot.Target;
const worker_allocator = std.heap.page_allocator;

pub const JumpTable = struct {
    lib: []const u8,
    map: std.json.Value,
    aslr_reference: u64,
    new_base_address: u64,
    ifunc_count: u64,

    fn validate(self: JumpTable) !void {
        if (self.map != .object or std.mem.indexOfScalar(u8, self.lib, 0) != null) return error.InvalidJumpTable;
        var iter = self.map.object.iterator();
        while (iter.next()) |entry| {
            _ = std.fmt.parseInt(u64, entry.key_ptr.*, 10) catch return error.InvalidJumpTable;
            switch (entry.value_ptr.*) {
                .integer => |v| if (v < 0) return error.InvalidJumpTable,
                .number_string => |v| _ = std.fmt.parseInt(u64, v, 10) catch return error.InvalidJumpTable,
                else => return error.InvalidJumpTable,
            }
        }
    }
};

const Notice = struct {
    for_build_id: ?u64 = null,
    for_pid: ?u32 = null,
    jump_table: ?JumpTable = null,
};
const Envelope = struct { HotReload: ?Notice = null };
const Message = std.json.Parsed(Envelope);
const Event = union(enum) {
    patch: Message,
    restart,
    failure: anyerror,

    fn deinit(self: *Event) void {
        if (self.* == .patch) self.patch.deinit();
    }
};

fn parse(a: Allocator, bytes: []const u8, target: Target) !?Event {
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const data = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (data.len > 0 and data[0] == '"') {
        var command = try std.json.parseFromSlice([]const u8, a, data, opts);
        defer command.deinit();
        if (std.mem.eql(u8, command.value, "FullReloadCommand")) return .restart;
        return null;
    }
    var owned = try std.json.parseFromSlice(Envelope, a, data, opts);
    errdefer owned.deinit();
    if (owned.value.HotReload) |reload| {
        if (target.matches(reload.for_build_id, reload.for_pid)) {
            if (reload.jump_table) |table| {
                try table.validate();
                return .{ .patch = owned };
            }
        }
    }
    owned.deinit();
    return null;
}

/// Callbacks run between foreground updates. All message fields are
/// borrowed for the duration of prepare. Use the build system's trusted
/// code registry to resolve an artifact and fill a fresh Patch. Never
/// cast untrusted wire values to Zig function pointers.
pub const Host = struct {
    context: ?*anyopaque = null,
    prepare: *const fn (?*anyopaque, *const JumpTable, *hot.Patch) anyerror!void,
    restart: ?*const fn (?*anyopaque) void = null,
    failed: ?*const fn (?*anyopaque, anyerror) void = null,

    fn report(self: Host, err: anyerror) void {
        if (self.failed) |callback| callback(self.context, err) else std.log.warn("development connection: {s}", .{@errorName(err)});
    }
};

/// Pinned until cancellation joins the worker. The app owns this state.
/// The host's context must remain valid through disconnect or app teardown.
pub const Connection = struct {
    io: Io,
    endpoint: socket.Endpoint,
    host: Host,
    buffer: [16]Event = undefined,
    queue: Io.Queue(Event),
    guard: Io.Mutex = .init,
    stream: ?Io.net.Stream = null,
    closing: bool = false,
    waiting: ?s.Waker = null,
    blocked: ?s.Waker = null,
    worker: ?Io.Future(void) = null,
    task: ?s.Task(void) = null,

    pub fn opened(self: *Connection, stream: Io.net.Stream) !void {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        if (self.closing) return error.Closed;
        self.stream = stream;
    }

    pub fn closed(self: *Connection) void {
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        self.stream = null;
    }

    fn wake(self: *Connection) void {
        self.guard.lockUncancelable(self.io);
        const waiting = self.waiting;
        self.waiting = null;
        self.guard.unlock(self.io);
        if (waiting) |w| w.wake();
    }

    pub fn resumeAfterBorrow(self: *Connection) void {
        const blocked = self.blocked orelse return;
        self.blocked = null;
        blocked.wake();
    }

    pub fn text(self: *Connection, data: []const u8) !void {
        var event = try parse(worker_allocator, data, self.endpoint.target) orelse return;
        errdefer event.deinit();
        try self.queue.putOne(self.io, event);
        self.wake();
    }

    fn run(self: *Connection) void {
        defer self.wake();
        defer self.queue.close(self.io);
        socket.receive(worker_allocator, self.io, self.endpoint, self) catch |err| {
            self.queue.putOne(self.io, .{ .failure = err }) catch return;
        };
    }

    pub fn destroy(self: *Connection) void {
        self.queue.close(self.io);
        // Interrupt an in-flight upgrade or read even on backends which
        // cannot cancel a blocking socket operation. Only the worker closes
        // the descriptor, after clearing it under this same lock.
        self.guard.lockUncancelable(self.io);
        self.closing = true;
        if (self.stream) |stream| stream.shutdown(self.io, .both) catch {};
        self.guard.unlock(self.io);
        if (self.worker) |*job| job.cancel(self.io);
        if (self.task) |*task| task.deinit();
        if (self.waiting) |w| w.deinit();
        if (self.blocked) |w| w.deinit();
        while (self.queue.getOneUncancelable(self.io)) |item| {
            var event = item;
            event.deinit();
        } else |_| {}
        worker_allocator.destroy(self);
    }

    fn deliver(self: *Connection, cx: *app.App, event: Event) !void {
        const host = self.host;
        switch (event) {
            .failure => |err| host.report(err),
            .restart => if (host.restart) |restart| restart(host.context) else std.log.warn("development server requested a full restart", .{}),
            .patch => |notice| {
                const target = self.endpoint.target;
                const generation = cx.hot_reload.generation;
                var patch = hot.Patch.init(cx.allocator);
                defer patch.deinit();
                try host.prepare(host.context, &notice.value.HotReload.?.jump_table.?, &patch);
                // prepare can disconnect or even reconnect at the same address.
                if (cx.hot_reload.generation != generation or cx.hot_reload.connection != self) return;
                const revision = try std.math.add(u64, cx.hot_reload.revision, 1);
                _ = try hot.publish(cx, target.build_id, target.process_id, revision, &patch);
            },
        }
    }

    fn next(self: *Connection, waker: s.Waker) error{Closed}!?Event {
        // Register under the same lock observed by the producer after it
        // enqueues. No wake can be lost between an empty check and parking.
        self.guard.lockUncancelable(self.io);
        defer self.guard.unlock(self.io);
        var batch: [1]Event = undefined;
        if (try self.queue.getUncancelable(self.io, &batch, 0) == 1) return batch[0];
        if (self.waiting) |old| old.deinit();
        self.waiting = waker.clone();
        return null;
    }
};

const Delivery = struct {
    event: Event,
    pub fn call(self: Delivery, cx: *app.App) void {
        const connection = cx.hot_reload.connection orelse return;
        const host = connection.host;
        const generation = cx.hot_reload.generation;
        connection.deliver(cx, self.event) catch |err| {
            if (cx.hot_reload.generation == generation and cx.hot_reload.connection == connection) host.report(err);
        };
    }
};

const Pump = struct {
    pub const Output = void;
    handle: app.AsyncApp,
    generation: u64,
    pub fn deinit(self: *Pump) void {
        self.handle.deinit();
    }
    pub fn poll(self: *Pump, w: s.Waker) s.Poll(void) {
        const cell = self.handle.cell orelse return .{ .ready = {} };
        if (cell.strong == 0 or cell.quitting) return .{ .ready = {} };
        const state = &cell.app.hot_reload;
        if (state.generation != self.generation) return .{ .ready = {} };
        const connection = state.connection orelse return .{ .ready = {} };
        if (cell.origin != null) {
            if (connection.blocked) |old| old.deinit();
            connection.blocked = w.clone();
            return .pending;
        }
        var event = (connection.next(w) catch return .{ .ready = {} }) orelse return .pending;
        defer event.deinit();
        self.handle.tryUpdate(Delivery{ .event = event }) catch return .{ .ready = {} };
        w.wakeByRef();
        return .pending;
    }
};

pub fn connect(cx: *app.App, endpoint: socket.Endpoint, host: Host) !void {
    if (!hot.enabled) return error.HotReloadDisabled;
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.UnsupportedPlatform;
    const runtime = cx.runtime orelse return error.NoApplication;
    if (runtime.shutting_down) return error.Quitting;
    const state = &cx.hot_reload;
    if (state.connection != null) return error.AlreadyConnected;
    const previous = state.target;
    try hot.install(cx, endpoint.target);
    errdefer state.target = previous;
    const stream = try worker_allocator.create(Connection);
    stream.* = .{ .io = cx.io, .endpoint = endpoint, .host = host, .queue = .init(&stream.buffer) };
    errdefer stream.destroy();
    stream.worker = try cx.io.concurrent(Connection.run, .{stream});
    state.generation +%= 1;
    var pump = Pump{ .handle = cx.toAsync(), .generation = state.generation };
    errdefer pump.deinit();
    stream.task = try runtime.foreground.spawn(pump);
    state.connection = stream;
}

pub fn disconnect(cx: *app.App) void {
    if (!hot.enabled) return;
    const state = &cx.hot_reload;
    const connection = state.connection orelse return;
    state.connection = null;
    connection.destroy();
}

const t = std.testing;
const table_json =
    \\{"lib":"patch.dylib","aslr_reference":0,"new_base_address":0,"ifunc_count":0,"map":{"1":2,"4294967296":18446744073709551615}}
;
const notification = "{\"HotReload\":{\"for_build_id\":9,\"for_pid\":7,\"templates\":[],\"assets\":[],\"ms_elapsed\":18,\"jump_table\":" ++ table_json ++ "}}";

test "hot reload filters Dioxus traffic by build and process before queuing a complete typed message" {
    const target = Target{ .build_id = 9, .process_id = 7 };
    for ([_][]const u8{
        "\"HotPatchStart\"",                                                      "\"Shutdown\"",                                                        "{\"HotReload\":{}}",
        "{\"HotReload\":{\"for_build_id\":9,\"for_pid\":7,\"jump_table\":null}}", "{\"HotReload\":{\"for_pid\":7,\"jump_table\":" ++ table_json ++ "}}", "{\"HotReload\":{\"for_build_id\":9,\"jump_table\":" ++ table_json ++ "}}",
    }) |msg| try t.expect(try parse(t.allocator, msg, target) == null);
    try t.expect(try parse(t.allocator, notification, .{ .build_id = 8, .process_id = 7 }) == null);
    try t.expect(try parse(t.allocator, notification, .{ .build_id = 9, .process_id = 6 }) == null);
    try t.expect((try parse(t.allocator, "\"FullReloadCommand\"", target)).? == .restart);
    var buffer: [notification.len]u8 = notification.*;
    var patch = (try parse(t.allocator, &buffer, target)).?;
    defer patch.deinit();
    @memset(&buffer, 0);
    const table = patch.patch.value.HotReload.?.jump_table.?;
    try t.expectEqualStrings("patch.dylib", table.lib);
    try t.expectEqual(2, table.map.object.count());
    const invalid = try std.mem.replaceOwned(u8, t.allocator, notification, "\"1\":2", "\"1\":-1");
    defer t.allocator.free(invalid);
    try t.expectError(error.InvalidJumpTable, parse(t.allocator, invalid, target));
}

test "hot reload endpoint handles missing environment, IPv4, IPv6 and a default build" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try t.expect(socket.Endpoint.fromEnvironment(&env, 7) == null);
    try env.put("DIOXUS_DEVSERVER_IP", "127.0.0.1");
    try env.put("DIOXUS_DEVSERVER_PORT", "8080");
    const first = socket.Endpoint.fromEnvironment(&env, 7).?;
    try t.expect(first.target.matches(0, 7));
    try t.expectEqual(8080, first.address.getPort());
    try env.put("DIOXUS_DEVSERVER_IP", "[::1]");
    try env.put("DIOXUS_BUILD_ID", "9");
    const second = socket.Endpoint.fromEnvironment(&env, 7).?;
    try t.expect(second.address == .ip6 and second.target.matches(9, 7));
    try env.put("DIOXUS_DEVSERVER_PORT", "65536");
    try t.expect(socket.Endpoint.fromEnvironment(&env, 7) == null);
}

const TestPeer = struct {
    fn serve(server: *Io.net.Server) !void {
        const stream = try server.accept(t.io);
        defer stream.close(t.io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var rx = stream.reader(t.io, &input);
        var tx = stream.writer(t.io, &output);
        var http = std.http.Server.init(&rx.interface, &tx.interface);
        var request = try http.receiveHead();
        try t.expectEqualStrings("/_dioxus?aslr_reference=0&build_id=9&pid=7", request.head.target);
        const key = switch (request.upgradeRequested()) {
            .websocket => |key| key orelse return error.MissingKey,
            else => return error.NotWebSocket,
        };
        var ws = try request.respondWebSocket(.{ .key = key });
        try ws.writeMessage("\"HotPatchStart\"", .text);
        try ws.writeMessage("{\"HotReload\":{\"for_build_id\":10,\"for_pid\":7,\"jump_table\":" ++ table_json ++ "}}", .text);
        try ws.writeMessage(notification, .text);
        try ws.writeMessage("\"FullReloadCommand\"", .text);
        try ws.writeMessage("", .connection_close);
        const reply = try rx.interface.takeArray(6);
        try t.expectEqualSlices(u8, &.{ 0x88, 0x80 }, reply[0..2]);
    }
};

test "hot reload loopback WebSocket delivers on the foreground and tears down after close" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const Test = @import("../test_context.zig").TestAppContext;
    const Probe = struct {
        builds: usize = 0,
        restarts: usize = 0,
        failure: ?anyerror = null,
        fn get(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }
        fn prepare(raw: ?*anyopaque, table: *const JumpTable, _: *hot.Patch) !void {
            try t.expectEqualStrings("patch.dylib", table.lib);
            get(raw).builds += 1;
        }
        fn restart(raw: ?*anyopaque) void {
            get(raw).restarts += 1;
        }
        fn failed(raw: ?*anyopaque, err: anyerror) void {
            get(raw).failure = err;
        }
    };
    const address = Io.net.IpAddress{ .ip4 = .loopback(0) };
    var server = try address.listen(t.io, .{});
    defer server.deinit(t.io);
    var probe: Probe = .{};
    var session = try Test.single(t.allocator, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    const endpoint = socket.Endpoint{ .address = server.socket.address, .target = .{ .build_id = 9, .process_id = 7 } };
    const host = Host{ .context = &probe, .prepare = Probe.prepare, .failed = Probe.failed, .restart = Probe.restart };
    try connect(cx, endpoint, host);
    defer disconnect(cx);
    try t.expectError(error.AlreadyConnected, connect(cx, endpoint, host));
    try TestPeer.serve(&server);
    var stream = cx.hot_reload.connection.?;
    stream.worker.?.await(t.io);
    stream.worker = null;
    try t.expectEqual(0, probe.builds);
    try session.scheduler().run();
    if (probe.failure) |err| return err;
    try t.expectEqual(1, probe.builds);
    try t.expectEqual(1, probe.restarts);
    try t.expectEqual(1, cx.hot_reload.revision);
    disconnect(cx);
    try session.scheduler().run();
    try t.expect(cx.hot_reload.connection == null);
    try cx.checkEffects();
}

test "hot reload disconnect and app teardown interrupt a blocked WebSocket upgrade" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const Test = @import("../test_context.zig").TestAppContext;
    const Probe = struct {
        fn prepare(_: ?*anyopaque, _: *const JumpTable, _: *hot.Patch) !void {
            return error.UnexpectedReload;
        }
    };
    const address = Io.net.IpAddress{ .ip4 = .loopback(0) };
    var server = try address.listen(t.io, .{});
    defer server.deinit(t.io);
    const endpoint = socket.Endpoint{ .address = server.socket.address, .target = .{ .build_id = 9, .process_id = 7 } };
    // Keep both peers alive until after the app's final release.
    var peers: [2]?Io.net.Stream = .{ null, null };
    defer for (peers) |peer| {
        if (peer) |stream| stream.close(t.io);
    };
    var session = try Test.single(t.allocator, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    for (&peers, 0..) |*peer, index| {
        try connect(cx, endpoint, .{ .prepare = Probe.prepare });
        peer.* = try server.accept(t.io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var rx = peer.*.?.reader(t.io, &input);
        var tx = peer.*.?.writer(t.io, &output);
        var http = std.http.Server.init(&rx.interface, &tx.interface);
        _ = try http.receiveHead();
        try session.scheduler().run();
        if (index == 0) {
            disconnect(cx);
            try session.scheduler().run();
            try t.expect(cx.hot_reload.connection == null);
        }
    }
}

test "hot reload permits disconnect from prepare without publishing or using the retired host" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const Test = @import("../test_context.zig").TestAppContext;
    const Probe = struct {
        cx: *app.App,
        calls: usize = 0,
        failures: usize = 0,

        fn prepare(raw: ?*anyopaque, _: *const JumpTable, _: *hot.Patch) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            disconnect(self.cx);
            return error.Retired;
        }
        fn failed(raw: ?*anyopaque, _: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.failures += 1;
        }
    };
    const address = Io.net.IpAddress{ .ip4 = .loopback(0) };
    var server = try address.listen(t.io, .{});
    defer server.deinit(t.io);
    var session = try Test.single(t.allocator, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var probe = Probe{ .cx = cx };
    const endpoint = socket.Endpoint{ .address = server.socket.address, .target = .{ .build_id = 9, .process_id = 7 } };
    try connect(cx, endpoint, .{ .context = &probe, .prepare = Probe.prepare, .failed = Probe.failed });
    defer disconnect(cx);
    try TestPeer.serve(&server);
    var stream = cx.hot_reload.connection.?;
    stream.worker.?.await(t.io);
    stream.worker = null;
    try session.scheduler().run();
    try t.expectEqual(1, probe.calls);
    try t.expectEqual(0, probe.failures);
    try t.expectEqual(0, cx.hot_reload.revision);
    try t.expect(cx.hot_reload.connection == null);
}
