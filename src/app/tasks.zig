//! Application and entity foreground closures, ported from app.rs,
//! app/async_context.rs and app/context.rs, Apache-2.0.
const std = @import("std");
const app = @import("../app.zig");
const e = @import("../entity.zig");
const s = @import("../scheduler.zig");
const capture = @import("../window_context/callback.zig").capture;
const common = @import("../element/common.zig");

fn FactoryResult(comptime Weak: type, comptime Cb: type) type {
    const prefix = if (Weak == void) .{} else .{@as(*const Weak, undefined)};
    return common.Payload(@TypeOf(@as(*Cb, undefined).runOwned(prefix ++ .{@as(*app.AsyncApp, undefined)})));
}

fn Output(comptime Weak: type, comptime F: type, comptime Cb: type) type {
    // Preserve the existing direct future form, including fallible outputs.
    if (Weak == void and std.meta.hasFn(F, "poll")) return F.Output;
    const T = FactoryResult(Weak, Cb);
    return if (std.meta.hasFn(T, "poll")) T.Output else T;
}

fn submit(owner: anytype, priority: s.Priority, weak: anytype, f: anytype) !s.Task(Output(@TypeOf(weak), @TypeOf(f), @TypeOf(capture(f)))) {
    const Weak = @TypeOf(weak);
    const Cb = @TypeOf(capture(f));
    const R = Output(Weak, @TypeOf(f), Cb);
    if (owner.cell == null) return error.NoApplication;
    var context = owner.toAsync();
    errdefer context.deinit();
    const foreground = try context.foregroundExecutor();
    defer foreground.deinit();
    if (comptime Weak == void and std.meta.hasFn(@TypeOf(f), "poll")) {
        const task = try foreground.spawnWithPriority(priority, f);
        context.deinit();
        return task;
    }
    const T = FactoryResult(Weak, Cb);
    const async_result = std.meta.hasFn(T, "poll");
    const Job = struct {
        pub const Output = R;
        cx: app.AsyncApp,
        entity: Weak,
        callback: Cb,
        future: if (async_result) ?T else void = if (async_result) null else {},

        fn start(self: *@This()) anyerror!T {
            const prefix = if (Weak == void) .{} else .{@as(*const Weak, &self.entity)};
            return self.callback.runOwned(prefix ++ .{&self.cx});
        }

        pub fn poll(self: *@This(), waker: s.Waker) s.Poll(R) {
            if (async_result) {
                if (self.future == null) self.future = self.start() catch |err| return .{ .failed = err };
                return self.future.?.poll(waker);
            }
            return .{ .ready = self.start() catch |err| return .{ .failed = err } };
        }

        pub fn deinit(self: *@This()) void {
            // The future may borrow the factory, weak entity and context.
            const allocator = self.cx.cell.?.allocator;
            if (async_result) if (self.future) |*future| common.drop(allocator, future);
            self.callback.deinit(allocator);
            if (Weak != void) self.entity.deinit();
            self.cx.deinit();
        }
    };
    return foreground.spawnWithPriority(priority, Job{ .cx = context, .entity = weak, .callback = capture(f) });
}

pub fn spawn(owner: anytype, f: anytype) !s.Task(Output(void, @TypeOf(f), @TypeOf(capture(f)))) {
    return submit(owner, .medium, {}, f);
}
pub fn spawnWithPriority(owner: anytype, priority: s.Priority, f: anytype) !s.Task(Output(void, @TypeOf(f), @TypeOf(capture(f)))) {
    return submit(owner, priority, {}, f);
}
pub fn spawnEntity(context: anytype, f: anytype) !s.Task(Output(@TypeOf(context.weakEntity()), @TypeOf(f), @TypeOf(capture(f)))) {
    var weak = context.weakEntity();
    errdefer weak.deinit();
    return submit(context.app, .medium, weak, f);
}

fn OnDrop(comptime T: type, comptime Cb: type) type {
    return struct {
        cx: app.AsyncApp,
        owner: e.WeakEntity(T),
        callback: Cb,
        active: bool = true,

        /// One-shot, including on callback failure or a released target.
        pub fn run(self: *@This()) anyerror!void {
            if (!self.active) return;
            const cell = self.cx.cell.?;
            if (cell.strong != 0 and !cell.quitting and (cell.origin != null or cell.app.depth != 0)) {
                if (cell.session) |session| {
                    const Guard = @This();
                    const Pending = struct {
                        guard: Guard,
                        pub const Output = void;
                        pub fn poll(job: *@This(), _: s.Waker) s.Poll(void) {
                            job.guard.execute() catch {};
                            return .{ .ready = {} };
                        }
                        pub fn deinit(job: *@This()) void {
                            job.guard.discard();
                        }
                    };
                    var task = try session.spawn(Pending{ .guard = self.* });
                    self.active = false;
                    task.detach();
                    return;
                }
                // Embedded handles without a platform have no event loop.
                try cell.after_update.ensureUnusedCapacity(cell.allocator, 1);
                const job = try cell.allocator.create(@This());
                job.* = self.*;
                self.active = false;
                cell.after_update.appendAssumeCapacity(.{ .ptr = job, .run = resumeDrop });
                return;
            }
            return self.execute();
        }
        fn discard(self: *@This()) void {
            if (!self.active) return;
            self.active = false;
            self.callback.deinit(self.cx.cell.?.allocator);
            self.owner.deinit();
            self.cx.deinit();
        }
        fn execute(self: *@This()) anyerror!void {
            self.active = false;
            defer self.cx.deinit();
            defer self.owner.deinit();
            defer self.callback.deinit(self.cx.cell.?.allocator);
            const Callback = struct {
                f: *Cb,
                pub fn call(job: @This(), value: *T, context: *app.Context(T)) anyerror!void {
                    try common.unwrap(job.f.runOwned(.{ value, context }));
                }
            };
            try self.owner.update(&self.cx, Callback{ .f = &self.callback });
        }
        fn resumeDrop(ptr: *anyopaque) void {
            const job: *@This() = @ptrCast(@alignCast(ptr));
            const allocator = job.cx.cell.?.allocator;
            defer allocator.destroy(job);
            job.deinit();
        }
        pub fn deinit(self: *@This()) void {
            self.run() catch self.discard();
        }
    };
}

pub fn onDrop(cx: anytype, owner: anytype, f: anytype) !OnDrop(@TypeOf(owner.*).Value, @TypeOf(capture(f))) {
    if (cx.cell == null) return error.Released;
    return .{ .cx = cx.toAsync(), .owner = owner.clone(), .callback = capture(f) };
}
pub fn onEntityDrop(context: anytype, f: anytype) !OnDrop(@TypeOf(context.handle.*).Value, @TypeOf(capture(f))) {
    if (context.app.cell == null) return error.NoApplication;
    return .{ .cx = context.app.toAsync(), .owner = context.weakEntity(), .callback = capture(f) };
}

const gp = @import("../application.zig");
const WindowOptions = @import("../platform_types.zig").WindowOptions;

/// Queue root creation on the application's foreground executor. Options
/// are retained. A successful submission owns a value builder and borrows
/// a pointer builder. Cancellation releases both the options and capture.
pub fn openWindowTask(owner: *app.App, options: WindowOptions, builder: anytype) !s.Task(gp.WindowHandle(gp.RootType(@TypeOf(builder)))) {
    if (owner.runtime == null) return error.NoApplication;
    if (owner.runtime.?.shutting_down) return error.Quitting;
    const V = gp.RootType(@TypeOf(builder));
    const B = @TypeOf(builder);
    const Builder = if (@typeInfo(B) == .@"fn") *const B else B;
    const Open = struct {
        request: WindowOptions,
        build: Builder,
        pub fn call(self: *@This(), cx: *app.AsyncApp) anyerror!gp.WindowHandle(V) {
            return cx.openWindow(self.request, if (@typeInfo(Builder) == .pointer) self.build else &self.build);
        }
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            common.drop(allocator, &self.build);
            self.request.deinit();
        }
    };
    var retained = options.clone();
    errdefer retained.deinit();
    return owner.spawn(Open{ .request = retained, .build = builder });
}
