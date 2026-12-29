//! GPUI app.rs MissingGlyphCallbackSlot and foreground delivery, Apache-2.0.
//! Text shaping threads publish owned strings to the existing bounded queue.
//! Only the foreground driver touches application state or calls user code.
const std = @import("std");
const a = @import("../app.zig");
const App = a.App;
const Glyph = @import("../font.zig").MissingGlyph;
const text = @import("../text_system.zig");
const s = @import("../scheduler.zig");
const Subscription = @import("../subscription.zig").Subscription;
const common = @import("../element/common.zig");
const Allocator = std.mem.Allocator;

const Handler = struct {
    context: *anyopaque,
    invoke: *const fn (*anyopaque, []const Glyph, *App) anyerror!void,
    destroy: *const fn (*anyopaque, bool) void,

    fn init(allocator: Allocator, callback: anytype) !Handler {
        const F = @TypeOf(callback);
        const C = if (@typeInfo(F) == .@"fn") *const F else F;
        const Capture = struct {
            allocator: Allocator,
            value: C,
            fn call(raw: *anyopaque, batch: []const Glyph, cx: *App) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                const f = if (@typeInfo(C) == .pointer) self.value else &self.value;
                try common.unwrap(@import("../entity.zig").invoke(f, .{ batch, cx }));
            }
            fn drop(raw: *anyopaque, owned: bool) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (owned) common.drop(self.allocator, &self.value);
                self.allocator.destroy(self);
            }
        };
        const capture = try allocator.create(Capture);
        capture.* = .{ .allocator = allocator, .value = callback };
        return .{ .context = capture, .invoke = Capture.call, .destroy = Capture.drop };
    }
};

const Token = struct {
    app: a.AsyncApp,
    generation: u64,
    pub fn deinit(self: *Token) void {
        self.app.deinit();
    }
    fn cancel(self: *Token) void {
        const cell = self.app.cell orelse return;
        if (cell.strong == 0) return;
        const rt = cell.app.runtime orelse return;
        if (rt.glyphs.generation == self.generation) rt.glyphs.disable(&rt.text_system);
    }
};

pub const Registrations = struct {
    generation: u64 = 0,
    handler: ?Handler = null,
    receiver: ?text.MissingGlyphReceiver = null,
    task: ?s.Task(void) = null,
    waiting_for_borrow: ?s.Waker = null,

    fn disable(self: *Registrations, system: *text.TextSystem) void {
        self.generation +%= 1;
        const old = self.handler;
        self.handler = null;
        system.disableMissingGlyphReporting();
        if (old) |h| h.destroy(h.context, true);
    }

    pub fn deinit(self: *Registrations, system: *text.TextSystem) void {
        if (self.receiver != null) self.disable(system);
        if (self.waiting_for_borrow) |w| w.deinit();
        if (self.receiver) |*receiver| receiver.deinit();
        if (self.task) |*task| task.deinit();
        self.* = .{};
    }

    pub fn resumeAfterBorrow(self: *Registrations) void {
        const waiter = self.waiting_for_borrow orelse return;
        self.waiting_for_borrow = null;
        waiter.wake();
    }

    fn dispatch(self: *Registrations, batch: []const Glyph, cx: *App) void {
        const h = self.handler orelse return;
        self.handler = null;
        const id = self.generation;
        h.invoke(h.context, batch, cx) catch |err| cx.recordEffectError(err);
        // An in-flight callback can unsubscribe itself or install its
        // replacement. Never restore an older capture over a newer one.
        if (id == self.generation) self.handler = h else h.destroy(h.context, true);
    }
};

const Pump = struct {
    pub const Output = void;
    app: a.AsyncApp,

    pub fn deinit(self: *Pump) void {
        self.app.deinit();
    }

    pub fn poll(self: *Pump, waker: s.Waker) s.Poll(void) {
        const cell = self.app.cell orelse return .{ .ready = {} };
        if (cell.strong == 0 or cell.quitting) return .{ .ready = {} };
        const rt = cell.app.runtime orelse return .{ .ready = {} };
        if (rt.shutting_down) return .{ .ready = {} };
        const slot = &rt.glyphs;
        // A nested event loop may run while another App callback is active.
        // Avoid spinning the scheduler or discarding the pending reports.
        if (cell.origin != null) {
            if (slot.waiting_for_borrow) |old| old.deinit();
            slot.waiting_for_borrow = waker.clone();
            return .pending;
        }
        const receiver = &slot.receiver.?;
        const batch = (receiver.pollRecv(waker) catch |err| {
            if (err == error.Closed) return .{ .ready = {} };
            cell.app.recordEffectError(err);
            waker.wakeByRef();
            return .pending;
        }) orelse return .pending;
        // Capture the allocator before calling user code. The update can
        // release the last strong application handle and its text system.
        const allocator = receiver.channel.allocator;
        defer Glyph.deinitMany(allocator, batch);
        const Delivery = struct {
            batch: []const Glyph,
            pub fn call(job: @This(), cx: *App) void {
                cx.runtime.?.glyphs.dispatch(job.batch, cx);
            }
        };
        self.app.tryUpdate(Delivery{ .batch = batch }) catch return .{ .ready = {} };
        // Consume at most one bounded batch per turn, then rearm.
        waker.wakeByRef();
        return .pending;
    }
};

pub fn listen(cx: *App, callback: anytype) !Subscription {
    const rt = cx.runtime orelse return error.NoApplication;
    if (rt.shutting_down) return error.Quitting;
    const slot = &rt.glyphs;
    const h = try Handler.init(cx.allocator, callback);
    errdefer h.destroy(h.context, false);
    const next = slot.generation +% 1;
    var token = Token{ .app = cx.toAsync(), .generation = next };
    var sub = Subscription.init(cx.allocator, token, Token.cancel) catch |err| {
        token.deinit();
        return err;
    };
    errdefer sub.detach();
    if (slot.task == null) {
        // Keep the one-shot receiver even if task allocation fails. A
        // subsequent registration can then retry without losing the channel.
        if (slot.receiver == null) slot.receiver = rt.text_system.takeMissingGlyphReceiver() orelse return error.GlyphReceiverInUse;
        var pump = Pump{ .app = cx.toAsync() };
        errdefer pump.deinit();
        slot.task = try rt.foreground.spawn(pump);
    }
    const old = slot.handler;
    slot.generation = next;
    slot.handler = h;
    rt.text_system.enableMissingGlyphReporting();
    if (old) |previous| previous.destroy(previous.context, true);
    return sub;
}
