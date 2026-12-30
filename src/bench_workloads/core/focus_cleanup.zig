//! Zig rewrite under Apache-2.0 of crates/gpui_platform/benches/focus_cleanup.rs.
//! The task drops handles and creates every entity inside one app update.
//! Ownership of the output lasts through measurement and foreground tracing.
const std = @import("std");
const driver = @import("driver.zig");
const ctx = @import("../../bench_context.zig");
const app = @import("../../app.zig");
const entity = @import("../../entity.zig");
const focus = @import("../../focus.zig");
const sched = @import("../../scheduler.zig");
const Window = @import("../../window.zig").Window;
const Subscription = @import("../../subscription.zig").Subscription;
const Cx = ctx.BenchAppContext;
const App = app.App;
const Handle = focus.FocusHandle;
const Weak = focus.WeakFocusHandle;
const Allocator = std.mem.Allocator;
const entity_count = 10_000;
const CreatedEntity = struct {};
const Entity = entity.Entity(CreatedEntity);

const Observed = struct {
    ids: std.ArrayList(entity.EntityId),
    failure: ?anyerror = null,

    const Observer = struct {
        observed: *Observed,
        pub fn call(self: *const Observer, _: *CreatedEntity, _: ?*anyopaque, cx: *app.Context(CreatedEntity)) !void {
            if (self.observed.ids.items.len >= entity_count) return error.ExcessNotifications;
            self.observed.ids.appendAssumeCapacity(cx.entityId());
        }
    };
    pub fn call(self: *Observed, cx: *App) !Subscription {
        return cx.observeNew(CreatedEntity, Observer{ .observed = self });
    }
};

fn release(a: Allocator, items: anytype) void {
    for (items) |*item| item.deinit();
    a.free(items);
}

const Handles = struct {
    a: Allocator,
    items: []Handle = &.{},
    pub fn deinit(self: *Handles) void {
        release(self.a, self.items);
        self.items = &.{};
    }
};

const Prepare = struct {
    count: usize,
    windows: []ctx.BenchWindowContext,

    const Build = struct {
        setup: *const Prepare,
        pub fn call(self: *const Build, cx: *App) !Handles {
            const a = cx.allocator;
            const handles = try a.alloc(Handle, self.setup.count);
            var initialized: usize = 0;
            errdefer {
                for (handles[0..initialized]) |*handle| handle.deinit();
                a.free(handles);
            }
            for (handles) |*handle| {
                handle.* = try cx.focusHandle();
                initialized += 1;
            }
            for (self.setup.windows, 0..) |*win, i| {
                const host = try win.windowHandle().resolve(cx);
                if (host.busy) return error.WindowBusy;
                host.busy = true;
                defer host.leave();
                try host.window.focus(&handles[i], cx);
                var current = host.window.focus_state.focused() orelse return error.FocusSetupFailed;
                defer current.deinit();
                if (!current.eql(handles[i])) return error.WrongFocusedHandle;
            }
            return .{ .a = a, .items = handles };
        }
    };
    pub fn call(self: *const Prepare, cx: *Cx) !Handles {
        return cx.update(&Build{ .setup = self });
    }
};

const CompletedBatch = struct {
    a: Allocator,
    entities: []Entity,
    dropped: []Weak,
    observed: *Observed,

    fn validate(self: *CompletedBatch) !void {
        if (self.entities.len != entity_count or self.observed.ids.items.len != entity_count) return error.WrongNotificationCount;
        for (self.entities, self.observed.ids.items) |*handle, id| if (!handle.entityId().eql(id)) return error.WrongNotificationOrder;
        for (self.dropped) |weak| if (weak.upgrade()) |live| {
            var unexpected = live;
            unexpected.deinit();
            return error.DroppedFocusAlive;
        };
    }
    pub fn deinit(self: *CompletedBatch) void {
        self.validate() catch |err| {
            self.observed.failure = err;
        };
        self.observed.ids.clearRetainingCapacity();
        release(self.a, self.entities);
        release(self.a, self.dropped);
    }
};

const Job = struct {
    cx: *Cx,
    observed: *Observed,
    handles: Handles,
    pub const Output = CompletedBatch;

    fn build(_: *app.Context(CreatedEntity)) CreatedEntity {
        return .{};
    }
    // Called once, from the foreground poll below.
    pub fn call(self: *Job, cx: *App) ![]Entity {
        self.handles.deinit();
        const entities = try cx.allocator.alloc(Entity, entity_count);
        var initialized: usize = 0;
        errdefer {
            for (entities[0..initialized]) |*handle| handle.deinit();
            cx.allocator.free(entities);
        }
        for (entities) |*handle| {
            handle.* = try cx.new(CreatedEntity, build);
            initialized += 1;
        }
        return entities;
    }
    fn run(self: *Job) !CompletedBatch {
        if (self.observed.failure) |err| return err;
        const a = self.handles.a;
        const dropped = try a.alloc(Weak, self.handles.items.len);
        for (dropped, self.handles.items) |*weak, handle| weak.* = handle.downgrade();
        errdefer release(a, dropped);
        const entities = try self.cx.update(self);
        return .{ .a = a, .entities = entities, .dropped = dropped, .observed = self.observed };
    }
    pub fn poll(self: *Job, _: sched.Waker) sched.Poll(Output) {
        return .{ .ready = self.run() catch |err| return .{ .failed = err } };
    }
    pub fn deinit(self: *Job) void {
        self.handles.deinit();
    }
};

const Spawn = struct {
    job: Job,
    pub fn call(self: *const Spawn, cx: *const App) !sched.Task(CompletedBatch) {
        return cx.spawn(self.job);
    }
};

const DropHandles = struct {
    observed: *Observed,
    pub fn call(self: *const DropHandles, input: *Handles, cx: *Cx) !sched.Task(CompletedBatch) {
        const task = try cx.read(&Spawn{ .job = .{ .cx = cx, .observed = self.observed, .handles = input.* } });
        input.items = &.{};
        return task;
    }
};

const KeepHandles = struct {
    observed: *Observed,
    pub fn call(self: *const KeepHandles, cx: *Cx) !sched.Task(CompletedBatch) {
        return cx.read(&Spawn{ .job = .{ .cx = cx, .observed = self.observed, .handles = .{ .a = cx.shared.allocator() } } });
    }
};

const Case = struct {
    benchmark_name: []const u8,
    count: usize,
    final_drops: bool,
    windows: usize,

    fn checkBlur(w: *Window, _: *App) !void {
        if (w.focusedId() != null) return error.WindowStillFocused;
        if (w.focus_state.focused()) |handle| {
            var unexpected = handle;
            unexpected.deinit();
            return error.WindowStillFocused;
        }
    }
    pub fn sample(self: *const Case, cx: *Cx) !void {
        const a = cx.shared.allocator();
        if (self.windows > self.count) return error.TooManyWindows;
        const windows = try a.alloc(ctx.BenchWindowContext, self.windows);
        defer a.free(windows);
        for (windows) |*window| window.* = try cx.addEmptyWindow();
        var observed = Observed{ .ids = try .initCapacity(a, entity_count) };
        defer observed.ids.deinit(a);
        var subscription = try cx.update(&observed);
        defer subscription.deinit();
        // A cancelled foreground task may still own a result pointing at
        // observed. Drain it before the subscription and its storage go away.
        errdefer cx.dispatcher.runUntilIdle();
        const setup = Prepare{ .count = self.count, .windows = windows };
        if (self.final_drops) {
            try cx.benchBatchedTask(&setup, &DropHandles{ .observed = &observed });
            for (windows) |*window| try window.update(checkBlur);
        } else {
            var handles = try setup.call(cx);
            defer handles.deinit();
            try cx.benchTask(&KeepHandles{ .observed = &observed });
            for (handles.items) |handle| {
                var weak = handle.downgrade();
                defer weak.deinit();
                var copy = weak.upgrade() orelse return error.LiveFocusExpired;
                defer copy.deinit();
                if (!copy.eql(handle)) return error.WrongFocusHandle;
            }
        }
        if (observed.failure) |err| return err;
    }
};

fn cases(r: *driver.Runner, name: []const u8, inputs: []const usize, drops: bool, with_windows: bool) !void {
    for (inputs) |input| {
        var buffer: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&buffer, "{s}/{d}", .{ if (with_windows) "windows" else "handles", input });
        if (!try r.selected(label)) continue;
        try r.requireRelease();
        try r.app(label, Case{ .benchmark_name = name, .count = if (with_windows) 10_000 else input, .final_drops = drops, .windows = if (with_windows) input else 0 });
    }
}

pub fn noDrops(r: *driver.Runner) !void {
    try cases(r, "no_drops", &.{ 0, 100, 1_000, 10_000 }, false, false);
}
pub fn finalDrops(r: *driver.Runner) !void {
    try cases(r, "final_drops", &.{10_000}, true, false);
}
pub fn withWindows(r: *driver.Runner) !void {
    try cases(r, "final_drops_with_windows", &.{ 1, 10 }, true, true);
}
