//! Thread and callback ownership for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const ax = @import("../a11y.zig");
const service = @import("service.zig");
const transport = @import("transport.zig");
const Geometry = @import("tree.zig").Geometry;
const Allocator = std.mem.Allocator;
const Callbacks = service.Callbacks;
const WindowId = service.WindowId;

const Command = struct {
    next: ?*Command = null,
    owner: *Handle,
    payload: union(enum) {
        add,
        remove,
        focus: bool,
        bounds: Geometry,
        frame: struct { update: ax.TreeUpdate, epoch: u64 },
    },
    fn drop(self: *Command) void {
        if (self.payload == .frame) self.payload.frame.update.deinit();
    }
};
const Handle = struct {
    factory: *Factory,
    backend: union(enum) { x11: u32, wayland: WindowId },
    next: ?*Handle = null,
    window: service.Window,
    add: Command = undefined,
    remove: Command = undefined,

    fn send(self: *Handle, payload: @FieldType(Command, "payload")) void {
        const f = self.factory;
        const cmd = f.allocator.create(Command) catch {
            var lost = Command{ .owner = self, .payload = payload };
            lost.drop();
            return;
        };
        cmd.* = .{ .owner = self, .payload = payload };
        f.enqueue(cmd);
    }
    fn update(self: *Handle, frame: ax.TreeUpdate) void {
        const epoch = self.window.epoch.load(.acquire);
        if (epoch & 1 == 0) return discard(frame);
        self.send(.{ .frame = .{ .update = frame, .epoch = epoch } });
    }
    fn destroy(self: *Handle) void {
        const f = self.factory;
        var link = &f.windows;
        while (link.*) |h| : (link = &h.next) if (h == self) {
            link.* = h.next;
            break;
        };
        self.window.close();
        f.enqueue(&self.remove);
    }
    fn from(ctx: *anyopaque) *Handle {
        return @ptrCast(@alignCast(ctx));
    }
    fn wlFocus(ctx: *anyopaque, value: bool) void {
        from(ctx).send(.{ .focus = value });
    }
    fn wlUpdate(ctx: *anyopaque, frame: ax.TreeUpdate) void {
        from(ctx).update(frame);
    }
    fn wlDestroy(ctx: *anyopaque) void {
        from(ctx).destroy();
    }
};
fn discard(value: anytype) void {
    var owned = value;
    owned.deinit();
}

/// One factory per application. The platform thread owns the hook tables and
/// their handles. The worker owns the projections, the registry and both
/// private bus connections. Options strings are borrowed through deinit.
pub const Factory = struct {
    allocator: Allocator,
    io: std.Io,
    service: service.Service,
    windows: ?*Handle = null,
    serial: u64 = 0,
    mutex: std.Io.Mutex = .init,
    head: ?*Command = null,
    tail: ?*Command = null,
    stop: std.atomic.Value(bool) = .init(false),
    wake_fd: i32 = -1,
    thread: ?std.Thread = null,

    /// Create the application adapter. Missing dynamic library symbols
    /// fail immediately. An offline session bus is retried on the worker.
    pub fn init(allocator: Allocator, io: std.Io, options: service.Options) !*Factory {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (!builtin.link_libc or builtin.link_mode == .static) return error.DynamicLibcRequired;
        try transport.checkLibrary();
        const self = try initSynthetic(allocator, io, options, null);
        errdefer self.deinit();
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return error.EventFdUnavailable;
        self.wake_fd = @intCast(fd);
        self.thread = try std.Thread.spawn(.{}, transport.run, .{self});
        return self;
    }
    /// Deterministic in-process service. No socket, thread or environment
    /// access. Call pump after driving hooks to apply queued platform changes.
    pub fn initSynthetic(allocator: Allocator, io: std.Io, options: service.Options, sink: ?service.Sink) !*Factory {
        const self = try allocator.create(Factory);
        self.* = .{ .allocator = allocator, .io = io, .service = .{ .allocator = allocator, .options = options, .sink = sink } };
        return self;
    }
    /// Stop callbacks, join the worker and release all undelivered frames.
    pub fn deinit(self: *Factory) void {
        while (self.windows) |h| h.destroy();
        self.stop.store(true, .release);
        self.notify();
        if (self.thread) |thread| thread.join();
        if (builtin.os.tag == .linux and self.wake_fd >= 0) _ = linux.close(self.wake_fd);
        self.drain();
        std.debug.assert(self.service.first == null);
        self.allocator.destroy(self);
    }
    /// Apply queued hooks and borrow the single-threaded synthetic service.
    pub fn pump(self: *Factory) *service.Service {
        std.debug.assert(self.thread == null);
        self.drain();
        return &self.service;
    }
    fn notify(self: *Factory) void {
        if (builtin.os.tag != .linux or self.wake_fd < 0) return;
        const value: u64 = 1;
        while (linux.errno(linux.write(self.wake_fd, std.mem.asBytes(&value), 8)) == .INTR) {}
    }
    fn enqueue(self: *Factory, cmd: *Command) void {
        self.mutex.lockUncancelable(self.io);
        if (self.tail) |tail| {
            // Preserve intermediate changes even when the next frame
            // restores the earlier value before the worker can run.
            tail.next = cmd;
        } else self.head = cmd;
        self.tail = cmd;
        self.mutex.unlock(self.io);
        self.notify();
    }
    /// Worker only. Detach the FIFO before callbacks or allocator traffic.
    pub fn drain(self: *Factory) void {
        self.mutex.lockUncancelable(self.io);
        var pending = self.head;
        self.head = null;
        self.tail = null;
        self.mutex.unlock(self.io);
        while (pending) |cmd| {
            pending = cmd.next;
            const win = &cmd.owner.window;
            switch (cmd.payload) {
                .add => {
                    self.service.add(win);
                    continue;
                },
                .remove => {
                    self.service.remove(win);
                    self.allocator.destroy(cmd.owner);
                    continue;
                },
                .focus => |v| win.focus(&self.service, v) catch |err| self.service.report(err),
                .bounds => |v| win.bounds(&self.service, v),
                .frame => |v| win.update(&self.service, v.update, v.epoch) catch |err| self.service.report(err),
            }
            cmd.drop();
            self.allocator.destroy(cmd);
        }
    }
    fn create(self: *Factory, backend: @FieldType(Handle, "backend"), callbacks: Callbacks) !*Handle {
        if (self.serial == std.math.maxInt(u64)) return error.NoWindowIds;
        const h = try self.allocator.create(Handle);
        self.serial += 1;
        h.* = .{ .factory = self, .backend = backend, .next = self.windows, .window = .{ .io = self.io, .serial = self.serial, .callbacks = callbacks }, .add = .{ .owner = h, .payload = .add }, .remove = .{ .owner = h, .payload = .remove } };
        if (backend == .wayland) {
            // Wayland creates the replacement before dropping the old table.
            // Retire the old capture first in case both wrap one GPUI queue.
            var next = self.windows;
            while (next) |old| : (next = old.next) {
                if (old.backend == .wayland and old.backend.wayland == backend.wayland) old.window.close();
            }
        }
        self.windows = h;
        self.enqueue(&h.add);
        return h;
    }
    fn from(ctx: *anyopaque) *Factory {
        return @ptrCast(@alignCast(ctx));
    }
    fn findX(self: *Factory, id: u32) ?*Handle {
        var next = self.windows;
        while (next) |h| : (next = h.next) if (h.backend == .x11 and h.backend.x11 == id) return h;
        return null;
    }
    fn xInit(ctx: *anyopaque, id: u32, c: Callbacks) void {
        const f = from(ctx);
        if (f.findX(id)) |old| old.destroy();
        _ = f.create(.{ .x11 = id }, c) catch return discard(c);
    }
    fn xUpdate(ctx: *anyopaque, id: u32, frame: ax.TreeUpdate) void {
        const h = from(ctx).findX(id) orelse return discard(frame);
        h.update(frame);
    }
    fn xFocus(ctx: *anyopaque, id: u32, value: bool) void {
        if (from(ctx).findX(id)) |h| h.send(.{ .focus = value });
    }
    fn xBounds(ctx: *anyopaque, id: u32, outer: [4]f64, inner: [4]f64) void {
        if (from(ctx).findX(id)) |h| h.send(.{ .bounds = Geometry.init(outer, inner) orelse return });
    }
    fn xDestroy(ctx: *anyopaque, id: u32) void {
        if (from(ctx).findX(id)) |h| h.destroy();
    }
    /// For x11.Options.accessibility. init and update consume even on error.
    pub fn x11(self: *Factory) @import("../x11/window.zig").Accessibility {
        return self.x11As(@import("../x11/window.zig").Accessibility);
    }
    /// Construct the same hook table for an embedder with its own X11 types.
    pub fn x11As(self: *Factory, comptime Table: type) Table {
        return .{ .context = self, .init = xInit, .update = xUpdate, .focus = xFocus, .bounds = xBounds, .destroy = xDestroy };
    }
    /// Wayland transfers its callback capture only on success. Reinitializing
    /// the same WindowId creates an independent handle before the old drop.
    pub fn wayland(self: *Factory, comptime Table: type, id: WindowId, callbacks: Callbacks) !Table {
        const h = try self.create(.{ .wayland = id }, callbacks);
        return .{ .context = h, .focus = Handle.wlFocus, .update = Handle.wlUpdate, .destroy = Handle.wlDestroy };
    }
    /// Set accessibility_context to the factory and accessibility to this hook.
    pub fn waylandHook(comptime Table: type) *const fn (?*anyopaque, WindowId, Callbacks) anyerror!Table {
        return struct {
            fn hook(ctx: ?*anyopaque, id: WindowId, c: Callbacks) anyerror!Table {
                const f = from(ctx orelse return error.NoAccessibilityFactory);
                return f.wayland(Table, id, c);
            }
        }.hook;
    }
};
