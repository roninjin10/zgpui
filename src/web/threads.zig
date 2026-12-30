//! Optional shared-memory wasm32-wasi dispatcher. The document owns worker
//! objects. Only the document spawns a prepared instance and reclaims its
//! stack after wasi_thread_start has returned. Work stays in GPUI queues.
const std = @import("std");
const h = @import("host.zig");
const heap = @import("heap.zig");
const core = @import("../scheduler/core.zig");
const s = @import("../scheduler.zig");
const Receiver = @import("../queue.zig").PriorityQueueReceiver(s.Runnable);
const A = std.mem.Allocator;
pub const enabled = heap.enabled;

pub fn onMain() bool {
    return !enabled or std.Thread.getCurrentId() == 0;
}

pub fn install(io: *std.Io.VTable) void {
    if (!enabled) return;
    io.futexWait = wait;
    io.futexWaitUncancelable = waitForever;
    io.futexWake = wake;
}
fn wait(_: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
    // A browser window must never park. Mutex acquisition will retry.
    if (onMain()) return std.atomic.spinLoopHint();
    const ns: i64 = if (timeout.toDurationFromNow(@import("entry.zig").io())) |t|
        @intCast(std.math.clamp(t.raw.nanoseconds, 0, std.math.maxInt(i64)))
    else
        -1;
    asm volatile (
        \\local.get %[ptr]
        \\local.get %[expected]
        \\local.get %[timeout]
        \\memory.atomic.wait32 0
        \\drop
        :
        : [ptr] "r" (ptr),
          [expected] "r" (expected),
          [timeout] "r" (ns),
        : .{ .memory = true });
}
fn waitForever(ctx: ?*anyopaque, ptr: *const u32, expected: u32) void {
    wait(ctx, ptr, expected, .none) catch unreachable;
}
fn wake(_: ?*anyopaque, ptr: *const u32, count: u32) void {
    asm volatile (
        \\local.get %[ptr]
        \\local.get %[count]
        \\memory.atomic.notify 0
        \\drop
        :
        : [ptr] "r" (ptr),
          [count] "r" (count),
        : .{ .memory = true });
}

// Zig 0.17.1's WASI bootstrap sets the downward-growing stack pointer
// one page above its allocation base. Give the stack a private 1.5 MiB
// prefix. The standard library lays out and initializes each thread's TLS.
const Stack = struct {
    const prefix = 1536 * 1024;
    const allocator = A{ .ptr = undefined, .vtable = &.{ .alloc = allocate, .resize = A.noResize, .remap = A.noRemap, .free = free } };
    fn allocate(_: *anyopaque, size: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const base = heap.allocator.rawAlloc(size +| prefix, alignment, ra) orelse return null;
        return base + prefix;
    }
    fn free(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        heap.allocator.rawFree((buf.ptr - prefix)[0 .. buf.len + prefix], alignment, ra);
    }
};
const Record = struct {
    thread: std.Thread,
    control: ?s.ThreadControl,
};
const Job = union(enum) { background: Receiver, dedicated: s.ThreadBody };
// One browser instance, matching web.entry.bind. The final dispatcher
// handle can be released before the final worker's completion message.
var active: ?*Pool = null;

pub const Pool = struct {
    a: A,
    io: std.Io,
    host: h.Host,
    live: *core.LiveTasks,
    queue: @import("../queue.zig").PriorityQueue(s.Runnable, s.Priority).Endpoints,
    mutex: std.Io.Mutex = .init,
    closing: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(usize) = .init(1),
    pending: std.AutoHashMapUnmanaged(u32, s.ThreadBody) = .empty,
    serial: u32 = 0,
    // These handles are touched exclusively on the document thread.
    running: std.AutoHashMapUnmanaged(i32, Record) = .empty,

    pub fn create(a: A, io: std.Io, host: h.Host) !?*Pool {
        if (!enabled) return null;
        const count = host.call(.worker_count, .{});
        if (!(count >= 1 and count <= 256)) return null;
        if (active != null) return error.AlreadyStarted;
        const self = try a.create(Pool);
        {
            errdefer a.destroy(self);
            const live = try core.LiveTasks.init(a, io);
            errdefer live.release();
            self.* = .{ .a = a, .io = io, .host = host, .queue = try Receiver.init(a, io), .live = live };
        }
        active = self;
        errdefer {
            self.close();
            self.release();
        }
        for (0..@as(usize, @intFromFloat(count))) |_| {
            var receiver = self.queue.receiver.clone();
            errdefer receiver.deinit();
            try self.launch(.{ .background = receiver });
        }
        return self;
    }
    pub fn release(self: *Pool) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.live.release();
        self.queue.receiver.deinit();
        self.pending.deinit(self.a);
        self.running.deinit(self.a);
        self.a.destroy(self);
    }
    fn launch(self: *Pool, job: Job) !void {
        // A fast worker must not finish before Thread.spawn publishes its
        // tid. The worker crosses this same barrier before invoking user code.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire)) return error.DispatcherClosed;
        try self.running.ensureUnusedCapacity(self.a, 1);
        const control = if (job == .dedicated) job.dedicated.control() else null;
        errdefer if (control) |c| c.deinit();
        const thread = try std.Thread.spawn(.{ .allocator = Stack.allocator, .stack_size = std.wasm.page_size }, run, .{ self, job });
        _ = self.refs.fetchAdd(1, .monotonic);
        self.running.putAssumeCapacityNoClobber(thread.getHandle(), .{ .thread = thread, .control = control });
    }
    fn run(self: *Pool, job: Job) void {
        self.mutex.lockUncancelable(self.io);
        self.mutex.unlock(self.io);
        switch (job) {
            .dedicated => |body| body.run(),
            .background => |receiver| {
                var rx = receiver;
                defer rx.deinit();
                while (true) {
                    const r = rx.pop() catch return;
                    if (self.closing.load(.acquire)) r.deinit() else r.run();
                }
            },
        }
    }
    pub fn dispatch(self: *Pool, r: s.Runnable, priority: s.Priority) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire) or !self.live.track(r, .backend)) return error.DispatcherClosed;
        const level: s.Priority = if (priority == .realtime_audio) .high else priority;
        if (onMain()) try self.queue.sender.spinSend(level, r) else try self.queue.sender.send(level, r);
    }
    pub fn dedicated(self: *Pool, name: []const u8, body: s.ThreadBody) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing.load(.acquire)) return error.DispatcherClosed;
        while (true) {
            self.serial +%= 1;
            if (self.serial != 0 and !self.pending.contains(self.serial)) break;
        }
        try self.pending.putNoClobber(self.a, self.serial, body);
        if (self.host.call(.worker_request, .{ .id = self.serial, .text = name }) == 0) {
            _ = self.pending.remove(self.serial);
            return error.SystemResources;
        }
    }
    pub fn close(self: *Pool) void {
        self.mutex.lockUncancelable(self.io);
        if (self.closing.swap(true, .acq_rel)) {
            self.mutex.unlock(self.io);
            return;
        }
        var jobs = self.pending;
        self.pending = .empty;
        self.queue.sender.deinit();
        self.mutex.unlock(self.io);
        self.live.close();
        var pending = jobs.valueIterator();
        while (pending.next()) |item| item.deinit();
        jobs.deinit(self.a);
        var it = self.running.valueIterator();
        while (it.next()) |item| if (item.control) |control| control.stop();
        if (self.running.count() == 0) active = null;
    }
};

pub fn exportHost() void {
    if (!enabled) return;
    @export(&prepare, .{ .name = "gpui_worker_prepare" });
    @export(&completed, .{ .name = "gpui_worker_completed" });
    @export(&quiesce, .{ .name = "gpui_worker_close" });
}
fn prepare(id: u32, ready: u32) callconv(.c) u32 {
    const self = active orelse return 0;
    self.mutex.lockUncancelable(self.io);
    const pending = self.pending.fetchRemove(id);
    self.mutex.unlock(self.io);
    const body = (pending orelse return 0).value;
    if (ready == 0) {
        body.deinit();
        return 0;
    }
    self.launch(.{ .dedicated = body }) catch {
        body.deinit();
        return 0;
    };
    return 1;
}
fn completed(tid: i32) callconv(.c) void {
    const self = active orelse return;
    const record = (self.running.fetchRemove(tid) orelse return).value;
    // The worker sent this notification *after* returning from the WASI
    // entry point, so the tid is already zero and join never blocks.
    record.thread.join();
    if (record.control) |control| control.deinit();
    if (self.closing.load(.acquire) and self.running.count() == 0) active = null;
    self.release();
}
fn quiesce() callconv(.c) void {
    if (active) |pool| pool.close();
}
