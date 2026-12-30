//! External, main-thread access to GPUI. Rewritten from app/cell.rs,
//! app/async_context.rs and ApplicationHandle in app.rs under Apache-2.0.
//!
//! An ApplicationHandle keeps the App alive. An AsyncApp holds only a weak
//! reference and may outlive shutdown. Both are single-owner values. Use
//! clone and deinit instead of bitwise copies. Borrowed pointers passed into
//! read/update callbacks must not escape into other event-loop turns.
const std = @import("std");
const e = @import("../entity.zig");
const App = @import("../app.zig").App;
const invoke = e.invoke;
const Location = std.builtin.SourceLocation;

pub const AppAccessError = error{ Released, Quitting, Borrowed };
pub const ApplicationHandle = Handle(false);
pub const AsyncApp = Handle(true);
pub const BorrowOrigin = struct { location: Location, kind: enum { shared, mutable } };
pub const BorrowConflict = struct { origin: BorrowOrigin, attempted: BorrowOrigin };

pub const Cell = struct {
    allocator: std.mem.Allocator,
    app: App,
    // AsyncApp keeps its scheduler session, never the platform, windows or
    // text system. This field remains alive past the last strong reference.
    session: ?@import("../executor.zig").ForegroundExecutor = null,
    strong: usize = 1,
    // One implicit weak reference remains through the last strong release.
    weak: usize = 1,
    readers: usize = 0,
    origin: ?BorrowOrigin = null,
    last_conflict: ?BorrowConflict = null,
    quitting: bool = false,
    pending_power: bool = false,
    after_update: std.ArrayList(DeferredDrop) = .empty,
    draining_drops: bool = false,

    // Set only when runEmbedded transfers the application's owner to
    // its caller. The hook consumes the last strong reference.
    finalize: ?*const fn (*App) void = null,

    pub const DeferredDrop = struct {
        ptr: *anyopaque,
        run: *const fn (*anyopaque) void,
    };

    pub fn drainDrops(self: *Cell) void {
        if (self.origin != null or self.app.depth != 0 or self.draining_drops or self.after_update.items.len == 0) return;
        self.draining_drops = true;
        self.strong += 1;
        defer self.release();
        defer self.draining_drops = false;
        // Callbacks may enqueue more guards and reallocate the list.
        var i: usize = 0;
        while (i < self.after_update.items.len) : (i += 1) {
            const job = self.after_update.items[i];
            job.run(job.ptr);
        }
        self.after_update.clearRetainingCapacity();
    }
    pub fn toAsync(self: *Cell) AsyncApp {
        self.weak += 1;
        return .{ .cell = self };
    }

    fn releaseWeak(self: *Cell) void {
        self.weak -= 1;
        if (self.weak == 0) {
            if (self.session) |session| session.deinit();
            self.allocator.destroy(self);
        }
    }

    fn release(self: *Cell) void {
        if (self.strong == 1) {
            if (self.finalize) |finalize| {
                self.finalize = null;
                return finalize(&self.app);
            }
        }
        self.strong -= 1;
        if (self.strong != 0) return;
        std.debug.assert(self.origin == null);
        self.after_update.deinit(self.allocator);
        self.app.deinit();
        self.releaseWeak();
    }

    fn begin(self: *Cell, request: BorrowOrigin) AppAccessError!void {
        if (self.strong == 0) return error.Released;
        if (self.quitting) return error.Quitting;
        if (self.origin) |origin| {
            if (origin.kind == .mutable or request.kind == .mutable) {
                self.last_conflict = .{ .origin = origin, .attempted = request };
                return error.Borrowed;
            }
        } else self.origin = request;
        if (request.kind == .shared) self.readers += 1;
        // The user callback may drop even the handle making this call.
        self.strong += 1;
    }

    fn end(self: *Cell) void {
        if (self.origin.?.kind == .shared) self.readers -= 1;
        if (self.readers == 0) {
            self.origin = null;
            self.drainDrops();
            if (self.app.runtime) |rt| {
                rt.glyphs.resumeAfterBorrow();
                if (@import("../hot_reload.zig").enabled) {
                    if (self.app.hot_reload.connection) |connection| connection.resumeAfterBorrow();
                }
                if (self.pending_power) {
                    self.pending_power = false;
                    rt.events.resumePower(rt);
                }
            }
        }
        self.release();
    }
};

fn Checked(comptime R: type) type {
    return switch (@typeInfo(R)) {
        .error_union => |info| (AppAccessError || info.error_set)!info.payload,
        else => AppAccessError!R,
    };
}

fn Handle(comptime weak: bool) type {
    return struct {
        const Self = @This();
        cell: ?*Cell,

        /// Create an embedded application with stable storage.
        pub fn init(a: std.mem.Allocator, io: std.Io) !Self {
            if (weak) @compileError("create a weak application with toAsync");
            const cell = try a.create(Cell);
            errdefer a.destroy(cell);
            cell.* = .{ .allocator = a, .app = try App.init(a, io) };
            cell.app.cell = cell;
            return .{ .cell = cell };
        }

        pub fn clone(self: *const Self) Self {
            const cell = self.cell.?;
            if (weak) cell.weak += 1 else cell.strong += 1;
            return .{ .cell = cell };
        }

        pub fn deinit(self: *Self) void {
            const cell = self.cell orelse return;
            self.cell = null;
            if (weak) cell.releaseWeak() else cell.release();
        }

        pub fn toAsync(self: *const Self) AsyncApp {
            return self.cell.?.toAsync();
        }

        pub fn lastConflict(self: *const Self) ?BorrowConflict {
            const cell = self.cell orelse return null;
            return cell.last_conflict;
        }

        fn borrow(self: *const Self, origin: BorrowOrigin) AppAccessError!*Cell {
            const cell = self.cell orelse return error.Released;
            try cell.begin(origin);
            return cell;
        }

        pub fn tryReadAt(self: *const Self, comptime src: Location, callback: anytype) Checked(@TypeOf(invoke(callback, .{@as(*const App, undefined)}))) {
            const cell = try self.borrow(.{ .kind = .shared, .location = src });
            defer cell.end();
            return invoke(callback, .{@as(*const App, &cell.app)});
        }

        pub fn tryRead(self: *const Self, callback: anytype) Checked(@TypeOf(invoke(callback, .{@as(*const App, undefined)}))) {
            return self.tryReadAt(@src(), callback);
        }

        pub const read = tryRead;
        pub const readApp = tryRead;

        pub fn tryUpdateAt(self: *const Self, comptime src: Location, callback: anytype) Checked(@TypeOf(invoke(callback, .{@as(*App, undefined)}))) {
            const cell = try self.borrow(.{ .kind = .mutable, .location = src });
            defer cell.end();
            return cell.app.update(callback);
        }

        pub fn tryUpdate(self: *const Self, callback: anytype) Checked(@TypeOf(invoke(callback, .{@as(*App, undefined)}))) {
            return self.tryUpdateAt(@src(), callback);
        }

        pub const update = tryUpdate;
        pub const updateApp = tryUpdate;

        const gp = @import("../application.zig");

        /// Open immediately between turns of the native loop. During a
        /// mutable callback use the App provided to the callback.
        pub fn openWindow(self: *const Self, options: @import("../platform_types.zig").WindowOptions, builder: anytype) anyerror!gp.WindowHandle(gp.RootType(@TypeOf(builder))) {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            return cell.app.openWindow(options, builder);
        }

        /// Asynchronous counterpart of openWindow. Fails on conflicting
        /// access before consuming the builder or scheduling a task.
        pub fn openWindowTask(self: *const Self, options: @import("../platform_types.zig").WindowOptions, builder: anytype) !@import("../scheduler.zig").Task(gp.WindowHandle(gp.RootType(@TypeOf(builder)))) {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            return cell.app.openWindowTask(options, builder);
        }

        fn runtime(self: *const Self) !*gp.Runtime {
            const cell = self.cell orelse return error.Released;
            if (cell.strong == 0) return error.Released;
            if (cell.quitting) return error.Quitting;
            return cell.app.runtime orelse error.NoApplication;
        }
        /// Owned executors. These do not borrow the app and remain accessible
        /// to weak handles after shutdown, even though app access has ended.
        pub fn foregroundExecutor(self: *const Self) !@import("../executor.zig").ForegroundExecutor {
            const cell = self.cell orelse return error.Released;
            const session = cell.session orelse return error.NoApplication;
            return session.clone();
        }
        pub fn backgroundExecutor(self: *const Self) !@import("../executor.zig").BackgroundExecutor {
            const cell = self.cell orelse return error.Released;
            const session = cell.session orelse return error.NoApplication;
            return session.backgroundExecutor();
        }
        /// Borrowed. A strong handle must outlive its use.
        pub fn textSystem(self: *const Self) !*@import("../text_system.zig").TextSystem {
            return &(try self.runtime()).text_system;
        }

        pub fn readEntity(self: *const Self, entity: anytype, callback: anytype) Checked(@TypeOf(@as(*const App, undefined).readEntity(entity, callback))) {
            const cell = try self.borrow(.{ .kind = .shared, .location = @src() });
            defer cell.end();
            return cell.app.readEntity(entity, callback);
        }

        pub fn updateEntity(self: *const Self, entity: anytype, callback: anytype) Checked(@TypeOf(@as(*App, undefined).updateEntity(entity, callback))) {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            return cell.app.updateEntity(entity, callback);
        }

        pub fn new(self: *const Self, comptime T: type, build: anytype) !e.Entity(T) {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            return cell.app.new(T, build);
        }

        pub fn readGlobal(self: *const Self, comptime T: type, callback: anytype) Checked(@TypeOf(invoke(callback, .{ @as(*const T, undefined), @as(*const App, undefined) }))) {
            const cell = try self.borrow(.{ .kind = .shared, .location = @src() });
            defer cell.end();
            const app: *const App = &cell.app;
            return invoke(callback, .{ app.global(T), app });
        }

        pub fn tryReadGlobal(self: *const Self, comptime T: type, callback: anytype) ?@TypeOf(invoke(callback, .{ @as(*const T, undefined), @as(*const App, undefined) })) {
            const cell = self.borrow(.{ .kind = .shared, .location = @src() }) catch return null;
            defer cell.end();
            const app: *const App = &cell.app;
            return invoke(callback, .{ app.tryGlobal(T) orelse return null, app });
        }

        pub fn updateGlobal(self: *const Self, comptime T: type, callback: anytype) @TypeOf(@as(*App, undefined).updateGlobal(T, callback)) {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            return cell.app.updateGlobal(T, callback);
        }

        pub const spawn = @import("tasks.zig").spawn;
        pub const spawnWithPriority = @import("tasks.zig").spawnWithPriority;
        pub const onDrop = @import("tasks.zig").onDrop;

        pub fn refresh(self: *const Self) !void {
            return self.tryUpdate(App.refreshWindows);
        }

        pub fn isTest(self: *const Self) bool {
            const bg = self.backgroundExecutor() catch return false;
            defer bg.deinit();
            return bg.isTest();
        }

        pub fn hasGlobal(self: *const Self, comptime T: type) !bool {
            const cell = try self.borrow(.{ .kind = .shared, .location = @src() });
            defer cell.end();
            return cell.app.hasGlobal(T);
        }

        pub fn readDefaultGlobal(self: *const Self, comptime T: type, callback: anytype) anyerror!@import("../element/common.zig").Payload(@TypeOf(invoke(callback, .{ @as(*const T, undefined), @as(*const App, undefined) }))) {
            // AsyncApp::read_default_global upgrades once. Keep that owner
            // across both borrows: a notification can drop the last external
            // handle, including the one through which this method was called.
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            cell.strong += 1;
            defer cell.release();
            {
                defer cell.end();
                cell.app.startUpdate();
                defer cell.app.finishUpdate();
                _ = try cell.app.defaultGlobal(T);
            }
            try cell.begin(.{ .kind = .shared, .location = @src() });
            defer cell.end();
            const app: *const App = &cell.app;
            return invoke(callback, .{ app.tryGlobal(T) orelse return error.MissingGlobal, app });
        }

        /// Activate the listener before releasing this outer borrow.
        pub fn subscribe(self: *const Self, entity: anytype, comptime E: type, callback: anytype) !@import("../subscription.zig").Subscription {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            cell.app.startUpdate();
            defer cell.app.finishUpdate();
            return cell.app.subscribe(entity, E, callback);
        }

        /// Subsequent external reads and updates report Quitting. The caller
        /// drives any asynchronous shutdown work before dropping its last handle.
        pub fn beginShutdown(self: *const Self) AppAccessError!void {
            const cell = try self.borrow(.{ .kind = .mutable, .location = @src() });
            defer cell.end();
            cell.quitting = true;
        }
    };
}

const testing = std.testing;

test "nested reads share one origin and exclude writers, including effect delivery" {
    const Probe = struct {
        context: *const AsyncApp,
        fn query(_: *const App) usize {
            return 45;
        }
        fn noUpdate(_: *App) void {
            @panic("unexpected reentrant update");
        }
        pub fn call(self: *const @This(), _: *const App) !void {
            try testing.expectEqual(45, try self.context.tryRead(query));
            try testing.expectError(error.Borrowed, self.context.tryUpdateAt(@src(), noUpdate));
        }
        fn check(app: *App) !void {
            var cx = app.toAsync();
            defer cx.deinit();
            try testing.expectError(error.Borrowed, cx.tryRead(query));
            try app.deferCallback(duringEffects);
        }
        fn duringEffects(app: *App) !void {
            var cx = app.toAsync();
            defer cx.deinit();
            try testing.expectError(error.Borrowed, cx.tryUpdate(noUpdate));
        }
        fn confirm(app: *App) !void {
            try app.checkEffects();
        }
    };
    var owner = try ApplicationHandle.init(testing.allocator, testing.io);
    defer owner.deinit();
    var cx = owner.toAsync();
    defer cx.deinit();
    const src = @src();
    var probe = Probe{ .context = &cx };
    try owner.tryReadAt(src, &probe);
    const conflict = cx.lastConflict().?;
    try testing.expectEqual(src.line, conflict.origin.location.line);
    try testing.expectEqual(.mutable, conflict.attempted.kind);
    try owner.update(Probe.check);
    try owner.update(Probe.confirm);
    try testing.expectEqual(45, try cx.read(Probe.query));
    try owner.beginShutdown();
    try testing.expectError(error.Quitting, cx.read(Probe.query));
    try testing.expectError(error.Quitting, owner.tryUpdate(Probe.noUpdate));
    owner.deinit();
    try testing.expectError(error.Released, cx.read(Probe.query));
}

test "weak update pins app until callback completion even when the last owner drops" {
    const Drop = struct {
        owner: *ApplicationHandle,
        pub fn call(self: *@This(), app: *App) !void {
            self.owner.deinit();
            try app.setGlobal(@as(u8, 7));
        }
        fn read(_: *const App) void {
            @panic("app should have been released");
        }
    };
    var owner = try ApplicationHandle.init(testing.allocator, testing.io);
    defer owner.deinit();
    var weak = owner.toAsync();
    defer weak.deinit();
    var release = Drop{ .owner = &owner };
    try weak.tryUpdate(&release);
    try testing.expectError(error.Released, weak.tryRead(Drop.read));
}

test "lifetime parity: readDefaultGlobal holds the app across observer delivery and the read" {
    const Config = struct {
        answer: u32 = 42,
        fn read(config: *const @This(), _: *const App) u32 {
            return config.answer;
        }
    };
    const Release = struct {
        owner: *ApplicationHandle,
        pub fn call(self: *@This(), _: *App) void {
            self.owner.deinit();
        }
        fn register(self: *@This(), app: *App) !void {
            var listener = try app.observeGlobal(Config, self);
            listener.detach();
        }
    };
    var owner = try ApplicationHandle.init(testing.allocator, testing.io);
    defer owner.deinit();
    var weak = owner.toAsync();
    defer weak.deinit();
    var release = Release{ .owner = &owner };
    const Register = struct {
        release: *Release,
        pub fn call(self: *@This(), app: *App) !void {
            try self.release.register(app);
        }
    };
    var register = Register{ .release = &release };
    try owner.update(&register);
    try testing.expectEqual(42, try weak.readDefaultGlobal(Config, Config.read));
    try testing.expect(owner.cell == null);
    try testing.expectError(error.Released, weak.readDefaultGlobal(Config, Config.read));
}

test "lifetime parity: async window reads notify existing globals and respect removal by observers" {
    const Config = struct {
        count: u32 = 0,
        fn read(config: *const @This(), _: *const App) u32 {
            return config.count;
        }
        pub fn call(self: *@This(), app: *App) !void {
            self.count += 1;
            if (self.count == 2) _ = try app.removeGlobal(@This());
        }
    };
    var owner = try ApplicationHandle.init(testing.allocator, testing.io);
    defer owner.deinit();
    var weak = owner.toAsync();
    defer weak.deinit();
    var context = @import("../window_context.zig").WindowContext.newContext(&weak, .{
        .id = @fromBackingInt(1),
        .root_type = .of(void),
    });
    defer context.deinit();
    var probe: Config = .{};
    const app = &owner.cell.?.app;
    try app.setGlobal(Config{ .count = 9 });
    var listener = try app.observeGlobal(Config, &probe);
    defer listener.deinit();
    try app.flush();
    try testing.expectEqual(9, try context.readDefaultGlobal(Config, Config.read));
    try testing.expectEqual(1, probe.count);
    try testing.expectError(error.MissingGlobal, context.readDefaultGlobal(Config, Config.read));
    try app.checkEffects();
    try testing.expectEqual(3, probe.count);
    try testing.expectEqual(0, try context.readDefaultGlobal(Config, Config.read));
    try testing.expectEqual(4, probe.count);
}
