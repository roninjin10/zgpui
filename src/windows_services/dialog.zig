//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/dialog.rs.
//! The foreground executor queues requests. A dedicated STA owns each modal
//! loop. Its lease survives receiver cancellation until the native call exits.
const std = @import("std");
const p = @import("../platform.zig");
const s = @import("../scheduler.zig");
const ex = @import("../executor.zig");
const native = @import("dialog_native.zig");
const Allocator = std.mem.Allocator;
const Fg = ex.ForegroundExecutor;
const t = std.testing;
const Atomic = std.atomic.Value;

const Waiter = struct {
    link: std.DoublyLinkedList.Node = .{},
    queued: bool = false,
    waker: ?s.Waker = null,

    fn remove(self: *Waiter, owner: *DialogOwner) void {
        if (!self.queued) return;
        owner.queue.remove(&self.link);
        self.queued = false;
    }
    fn abandon(self: *Waiter, owner: *DialogOwner) void {
        owner.mutex.lockUncancelable(owner.io);
        self.remove(owner);
        const old = self.waker;
        self.waker = null;
        owner.unlockAndWake();
        if (old) |w| w.deinit();
    }
};

/// One retained owner per native window. close() cancels present and future
/// requests. Await whenIdle() before destroying the HWND, then deinit().
pub const DialogOwner = struct {
    allocator: Allocator,
    io: std.Io,
    hwnd: usize,
    refs: Atomic(usize) = .init(1),
    closed: Atomic(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    queue: std.DoublyLinkedList = .{},
    busy: bool = false,

    pub fn init(a: Allocator, io: std.Io, hwnd: usize) !*DialogOwner {
        const owner = try a.create(DialogOwner);
        owner.* = .{ .allocator = a, .io = io, .hwnd = hwnd };
        return owner;
    }
    pub fn clone(self: *DialogOwner) *DialogOwner {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn deinit(self: *DialogOwner) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(!self.busy and self.queue.first == null);
        self.allocator.destroy(self);
    }
    pub fn close(self: *DialogOwner) void {
        self.closed.store(true, .release);
    }
    pub fn isIdle(self: *DialogOwner) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !self.busy;
    }
    fn unlockAndWake(self: *DialogOwner) void {
        var next: ?s.Waker = null;
        if (!self.busy) if (self.queue.first) |first| {
            const waiting: *Waiter = @fieldParentPtr("link", first);
            next = waiting.waker;
            waiting.waker = null;
        };
        self.mutex.unlock(self.io);
        if (next) |w| w.wake();
    }
    fn acquire(self: *DialogOwner, waiter: *Waiter, waker: s.Waker, idle_only: bool) s.Poll(void) {
        const w = waker.clone();
        self.mutex.lockUncancelable(self.io);
        const old = waiter.waker;
        defer if (old) |previous| previous.deinit();
        const cancelled = !idle_only and self.closed.load(.acquire);
        if (!cancelled and (self.busy or (self.queue.first != null and self.queue.first != &waiter.link))) {
            if (!waiter.queued) {
                self.queue.append(&waiter.link);
                waiter.queued = true;
            }
            waiter.waker = w;
            self.mutex.unlock(self.io);
            return .pending;
        }
        waiter.waker = null;
        waiter.remove(self);
        if (!cancelled and !idle_only) self.busy = true;
        self.unlockAndWake();
        w.deinit();
        return if (cancelled) .cancelled else .{ .ready = {} };
    }
    /// End the current native lease and wake the head of the owner queue.
    fn finish(self: *DialogOwner) void {
        self.mutex.lockUncancelable(self.io);
        std.debug.assert(self.busy);
        self.busy = false;
        self.unlockAndWake();
    }
    pub const Idle = struct {
        owner: *DialogOwner,
        waiter: Waiter = .{},
        pub const Output = void;
        pub fn poll(self: *Idle, w: s.Waker) s.Poll(void) {
            return self.owner.acquire(&self.waiter, w, true);
        }
        pub fn deinit(self: *Idle) void {
            self.waiter.abandon(self.owner);
            self.owner.deinit();
        }
    };
    /// Owned, pinned future. Spawn it locally or poll it until ready.
    pub fn whenIdle(self: *DialogOwner) Idle {
        return .{ .owner = self.clone() };
    }
    /// An absent task indicates that the request could not be submitted.
    pub fn prompt(self: *DialogOwner, fg: Fg, level: p.types.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const p.types.PromptButton) ?p.PromptTask {
        const spec = native.Prompt.init(self.allocator, level, message, detail, answers) catch return null;
        return showDialog(self.allocator, self, fg, spec) catch null;
    }
};

pub const Cancellation = struct {
    owner: ?*DialogOwner,
    requested: Atomic(bool) = .init(false),
    pub fn isRequested(self: *const Cancellation) bool {
        return self.requested.load(.acquire) or
            (if (self.owner) |owner| owner.closed.load(.acquire) else false);
    }
};

fn Runner(comptime Spec: type) type {
    return struct {
        const Self = @This();
        pub const Output = Spec.Output;
        const Request = struct {
            a: Allocator,
            refs: Atomic(usize) = .init(1),
            cancellation: Cancellation,
            spec: Spec,

            fn release(self: *Request) void {
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                self.spec.deinit();
                if (self.cancellation.owner) |owner| owner.deinit();
                self.a.destroy(self);
            }
        };
        const Factory = struct {
            request: *Request,
            pub const Future = struct {
                request: *Request,
                pub const Output = Spec.Output;
                pub fn poll(self: *@This(), _: s.Waker) s.Poll(Spec.Output) {
                    const req = self.request;
                    const cancel = &req.cancellation;
                    if (cancel.isRequested()) return failure(error.DialogCancelled);
                    var result = req.spec.run(cancel) catch |err| return failure(err);
                    if (cancel.isRequested()) {
                        if (Spec.Output != usize) result.deinit();
                        return failure(error.DialogCancelled);
                    }
                    return .{ .ready = result };
                }
            };
            pub fn start(self: *Factory, _: s.LocalExecutor) Future {
                return .{ .request = self.request };
            }
            pub fn deinit(self: *Factory) void {
                // Called on worker exit even if the task never reached poll.
                if (self.request.cancellation.owner) |owner| owner.finish();
                self.request.release();
            }
        };
        request: *Request,
        background: ex.BackgroundExecutor,
        waiter: Waiter = .{},
        worker: ?s.Task(Output) = null,

        fn failure(err: anyerror) s.Poll(Output) {
            if (Output == usize) {
                if (err != error.DialogCancelled and err != error.DialogOwnerClosed)
                    std.log.warn("Native prompt failed ({s})", .{@errorName(err)});
                return .cancelled;
            }
            return .{ .ready = .{ .failure = err } };
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(Output) {
            if (self.worker == null) {
                if (self.request.cancellation.owner) |owner| {
                    switch (owner.acquire(&self.waiter, w, false)) {
                        .ready => {},
                        .pending => return .pending,
                        else => return failure(error.DialogOwnerClosed),
                    }
                }
                _ = self.request.refs.fetchAdd(1, .monotonic);
                var factory = Factory{ .request = self.request };
                self.worker = self.background.dedicated().name("windows-native-dialog").spawn(factory) catch |err| {
                    factory.deinit();
                    return failure(err);
                };
            }
            return switch (self.worker.?.poll(w)) {
                .failed => |err| failure(err),
                .cancelled => failure(error.DialogCancelled),
                else => |result| result,
            };
        }
        pub fn deinit(self: *Self) void {
            if (self.worker) |*worker| {
                self.request.cancellation.requested.store(true, .release);
                worker.detach();
            } else if (self.request.cancellation.owner) |owner| self.waiter.abandon(owner);
            self.request.release();
            self.background.deinit();
        }
    };
}

/// Consume a self-contained prompt or picker and bridge the worker task to
/// the UI session. Dropping that task cancels only this request.
fn showDialog(a: Allocator, owner: ?*DialogOwner, fg: Fg, spec: anytype) !s.Task(@TypeOf(spec).Output) {
    const R = Runner(@TypeOf(spec));
    const request = a.create(R.Request) catch |err| {
        var owned = spec;
        owned.deinit();
        return err;
    };
    request.* = .{ .a = a, .spec = spec, .cancellation = .{ .owner = if (owner) |o| o.clone() else null } };
    var runner = R{ .request = request, .background = fg.backgroundExecutor() };
    errdefer runner.deinit();
    return fg.spawn(runner);
}

/// Copy path options for an owned or ownerless open dialog.
pub fn promptForPaths(owner: ?*DialogOwner, fg: Fg, options: p.types.PathPromptOptions) p.PathsTask {
    if (owner) |o| if (o.closed.load(.acquire)) return .ready(.{ .failure = error.DialogOwnerClosed });
    const scheduler = fg.scheduler();
    const spec = native.Open.init(scheduler.allocator, scheduler.io, options) catch |err| return .ready(.{ .failure = err });
    return showDialog(scheduler.allocator, owner, fg, spec) catch |err| return .ready(.{ .failure = err });
}

/// Copy the directory and optional proposed file name for a save dialog.
pub fn promptForNewPath(owner: ?*DialogOwner, fg: Fg, directory: []const u8, suggested_name: ?[]const u8) p.NewPathTask {
    if (owner) |o| if (o.closed.load(.acquire)) return .ready(.{ .failure = error.DialogOwnerClosed });
    const scheduler = fg.scheduler();
    const spec = native.Save.init(scheduler.allocator, scheduler.io, directory, suggested_name) catch |err| return .ready(.{ .failure = err });
    return showDialog(scheduler.allocator, owner, fg, spec) catch |err| return .ready(.{ .failure = err });
}

test "dialog owner serializes only its own requests, retains the active lease and cancels queued work" {
    const owner = try DialogOwner.init(t.allocator, t.io, 1);
    defer owner.deinit();
    const other = try DialogOwner.init(t.allocator, t.io, 2);
    defer other.deinit();
    var a: Waiter = .{};
    var b: Waiter = .{};
    var c: Waiter = .{};
    try t.expect(owner.acquire(&a, .noop, false) == .ready);
    try t.expect(owner.acquire(&b, .noop, false) == .pending);
    try t.expect(other.acquire(&c, .noop, false) == .ready);
    other.finish();
    var first: Cancellation = .{ .owner = owner };
    const second: Cancellation = .{ .owner = owner };
    var no_owner: Cancellation = .{ .owner = null };
    first.requested.store(true, .release);
    try t.expect(first.isRequested() and !second.isRequested());
    owner.close();
    owner.close();
    try t.expect(second.isRequested() and !no_owner.isRequested());
    no_owner.requested.store(true, .release);
    try t.expect(no_owner.isRequested());
    var idle = owner.whenIdle();
    defer idle.deinit();
    try t.expect(idle.poll(.noop) == .pending);
    try t.expect(owner.acquire(&b, .noop, false) == .cancelled);
    try t.expect(!owner.isIdle());
    owner.finish();
    try t.expect(idle.poll(.noop) == .ready);
    try t.expect(owner.acquire(&a, .noop, false) == .cancelled);
}

test "closed dialog owner rejects all native prompt kinds without starting a modal loop" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = Fg.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const owner = try DialogOwner.init(t.allocator, t.io, 0);
    defer owner.deinit();
    owner.close();
    var open = promptForPaths(owner, fg, .{ .files = true, .directories = false, .multiple = true, .starting_directory = "fixture" });
    defer open.deinit();
    var save = promptForNewPath(owner, fg, "fixture", "temp.rs");
    defer save.deinit();
    try t.expect(open.isReady() and save.isReady());
    var prompt = owner.prompt(fg, .critical, "message", "detail", &.{.initOk(.newStatic("ok"))}).?;
    defer prompt.deinit();
    try rt.scheduler().run();
    try t.expectEqual(error.DialogOwnerClosed, open.poll(.noop).ready.failure);
    try t.expectEqual(error.DialogOwnerClosed, save.poll(.noop).ready.failure);
    try t.expect(prompt.poll(.noop) == .cancelled);
}

test "dialog task cancellation skips a queued request and later requests execute in order" {
    const Fake = struct {
        pub const Output = usize;
        sequence: *usize,
        expected: usize,
        pub fn deinit(_: *@This()) void {}
        pub fn run(self: *@This(), cancel: *const Cancellation) !usize {
            if (cancel.isRequested() or self.sequence.* != self.expected) return error.BadOrder;
            self.sequence.* += 1;
            return self.expected;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = Fg.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const owner = try DialogOwner.init(t.allocator, t.io, 1);
    defer owner.deinit();
    var seq: usize = 0;
    var first = try showDialog(t.allocator, owner, fg, Fake{ .sequence = &seq, .expected = 0 });
    defer first.deinit();
    var cancelled = try showDialog(t.allocator, owner, fg, Fake{ .sequence = &seq, .expected = 99 });
    cancelled.deinit();
    var last = try showDialog(t.allocator, owner, fg, Fake{ .sequence = &seq, .expected = 1 });
    defer last.deinit();
    try rt.scheduler().run();
    try t.expectEqual(0, first.poll(.noop).ready);
    try t.expectEqual(1, last.poll(.noop).ready);
    try t.expect(owner.isIdle());
}

test "whenIdle keeps a closed window alive until the active native loop releases its owner" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = Fg.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const owner = try DialogOwner.init(t.allocator, t.io, 123);
    var active: Waiter = .{};
    try t.expect(owner.acquire(&active, .noop, false) == .ready);
    owner.close();
    var idle = try fg.spawn(owner.whenIdle());
    defer idle.deinit();
    try rt.scheduler().run();
    try t.expect(!idle.isReady());
    owner.finish();
    owner.deinit();
    try rt.scheduler().run();
    try t.expect(idle.poll(.noop) == .ready);
}

test "abandoning a live dialog signals the dedicated worker and keeps its HWND leased until exit" {
    const Gate = struct {
        entered: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        cancelled: Atomic(bool) = .init(false),
    };
    const Blocking = struct {
        pub const Output = p.NewPathTask.Output;
        gate: *Gate,
        pub fn deinit(_: *@This()) void {}
        pub fn run(self: *@This(), cancel: *const Cancellation) !Output {
            self.gate.entered.set(t.io);
            self.gate.proceed.waitUncancelable(t.io);
            self.gate.cancelled.store(cancel.isRequested(), .release);
            // Even a late successful result must be disposed on cancellation.
            return .{ .success = try p.Path.init(t.allocator, "fixture") };
        }
    };
    var gate: Gate = .{};
    var rt = try s.NativeRuntime.init(t.allocator, t.io, .{ .workers = 1 });
    defer rt.deinit();
    defer gate.proceed.set(t.io);
    const fg = Fg.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const owner = try DialogOwner.init(t.allocator, t.io, 5);
    defer owner.deinit();
    var task = try showDialog(t.allocator, owner, fg, Blocking{ .gate = &gate });
    defer task.deinit();
    rt.scheduler().run();
    try gate.entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    task.deinit();
    rt.scheduler().run();
    var idle = owner.whenIdle();
    defer idle.deinit();
    try t.expect(idle.poll(.noop) == .pending);
    try t.expect(!owner.closed.load(.acquire));
    gate.proceed.set(t.io);
    try t.expect(try fg.scheduler().blockWithTimeout(null, .fromSeconds(5), &idle) != null);
    try t.expect(gate.cancelled.load(.acquire) and owner.isIdle());
}
