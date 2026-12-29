//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/drawable_request.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! One outstanding nextDrawable per window. A request owns a lazy dedicated
//! executor. The mailbox may outlive the window while Metal holds the worker.
//! Only the window thread submits, takes and discards. The worker only acquires
//! and releases retained objects, never touching AppKit or configuring layers.

const std = @import("std");
const native = @import("native.zig");
const scheduler = @import("../scheduler.zig");
const Object = native.Object;
const Size = native.Size;
const send = native.send;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const BackgroundExecutor = scheduler.BackgroundExecutor;
const cold_budget: Io.Duration = .fromMilliseconds(2);
const t = std.testing;

pub const DrawableRequest = Request(Metal);
pub const Acquired = DrawableRequest.Result;

const Metal = struct {
    const retain = native.retain;
    const release = native.release;

    fn drawableSize(layer: Object) Size {
        return send(Size, layer, "drawableSize", .{});
    }

    fn nextDrawable(layer: Object) ?Object {
        const value = send(?Object, layer, "nextDrawable", .{}) orelse return null;
        return retain(value);
    }

    fn matches(drawable: Object, size: Size) bool {
        const pool = native.Pool.init();
        defer pool.deinit();
        const texture = send(Object, drawable, "texture", .{});
        return send(usize, texture, "width", .{}) == dimension(size.width) and
            send(usize, texture, "height", .{}) == dimension(size.height);
    }
};

// Rust's floating-to-usize conversion truncates and saturates.
fn dimension(value: f64) usize {
    if (!(value > 0)) return 0;
    if (value >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
    return @intFromFloat(value);
}

fn sameSize(a: Size, b: Size) bool {
    return a.width == b.width and a.height == b.height;
}

fn Request(comptime Backend: type) type {
    return struct {
        const Self = @This();

        /// A drawable is a retained CAMetalDrawable. Release it with deinit
        /// after rendering, or transfer its +1 ownership to the renderer.
        pub const Result = union(enum) {
            drawable: Object,
            synchronous,
            pending,
            failed,

            pub fn deinit(self: *Result) void {
                if (self.* == .drawable) Backend.release(self.drawable);
                self.* = undefined;
            }
        };

        const State = union(enum) {
            idle,
            queued: struct { size: Size, layer: Object },
            acquiring: struct { size: Size, discard: bool = false },
            complete: struct { size: Size, drawable: ?Object },

            fn requestedSize(self: State) ?Size {
                return switch (self) {
                    .idle => null,
                    inline else => |request| request.size,
                };
            }

            fn release(self: State) void {
                switch (self) {
                    .queued => |q| Backend.release(q.layer),
                    .complete => |c| if (c.drawable) |d| Backend.release(d),
                    .idle => {},
                    .acquiring => unreachable,
                }
            }
        };

        const Mailbox = struct {
            allocator: Allocator,
            io: Io,
            refs: std.atomic.Value(usize) = .init(1),
            mutex: Io.Mutex = .init,
            completed: Io.Condition = .init,
            state: State = .idle,
            generation: u64 = 0,

            fn retain(self: *Mailbox) *Mailbox {
                _ = self.refs.fetchAdd(1, .monotonic);
                return self;
            }

            fn release(self: *Mailbox) void {
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                std.debug.assert(self.state == .idle);
                self.allocator.destroy(self);
            }

            fn lock(self: *Mailbox) void {
                self.mutex.lockUncancelable(self.io);
            }
            fn unlock(self: *Mailbox) void {
                self.mutex.unlock(self.io);
            }

            /// Called under the lock. A stale job from a cancelled queue
            /// entry cannot consume or cancel its replacement.
            fn queue(self: *Mailbox, layer: Object, size: Size) u64 {
                std.debug.assert(self.state == .idle);
                self.generation +%= 1;
                self.state = .{ .queued = .{ .size = size, .layer = Backend.retain(layer) } };
                return self.generation;
            }

            fn begin(self: *Mailbox, generation: u64) ?Acquisition {
                self.lock();
                defer self.unlock();
                if (self.state != .queued or generation != self.generation) return null;
                const queued = self.state.queued;
                self.state = .{ .acquiring = .{ .size = queued.size } };
                return .{ .mailbox = self.retain(), .layer = queued.layer };
            }

            /// Only Acquisition can transition out of acquiring. All releases
            /// happen after unlocking, including unwanted late Metal objects.
            fn finish(self: *Mailbox, drawable: ?Object) void {
                self.lock();
                const acquiring = self.state.acquiring;
                self.state = if (acquiring.discard) .idle else .{
                    .complete = .{ .size = acquiring.size, .drawable = drawable },
                };
                self.unlock();
                self.completed.signal(self.io);
                if (acquiring.discard) {
                    if (drawable) |d| Backend.release(d);
                }
            }

            fn discard(self: *Mailbox) void {
                self.lock();
                if (self.state == .acquiring) {
                    self.state.acquiring.discard = true;
                    self.unlock();
                } else {
                    const unused = self.state;
                    self.state = .idle;
                    self.unlock();
                    unused.release();
                }
            }

            /// Enter and leave with the lock held. Animation never waits on a
            /// prefetch. A transaction must not race an active nextDrawable.
            fn take(self: *Mailbox, synchronous: bool, cold: bool, budget: ?Io.Duration) !?State {
                if (synchronous) {
                    while (self.state == .acquiring) self.completed.waitUncancelable(self.io, &self.mutex);
                } else {
                    if (cold and self.state != .complete) {
                        if (budget) |duration| {
                            self.completed.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = duration, .clock = .awake } }) catch |err| switch (err) {
                                error.Timeout => {},
                                error.Canceled => return err,
                            };
                        }
                    }
                    if (self.state != .complete) return null;
                }
                const taken = self.state;
                self.state = .idle;
                return taken;
            }
        };

        /// Always defer deinit. If acquisition returns early the transaction
        /// still wakes and observes a failed result instead of another timeout.
        const Acquisition = struct {
            mailbox: *Mailbox,
            layer: Object,
            result: ?Object = null,

            fn run(self: *Acquisition) void {
                self.result = Backend.nextDrawable(self.layer);
            }

            fn deinit(self: *Acquisition) void {
                self.mailbox.finish(self.result);
                Backend.release(self.layer);
                self.mailbox.release();
                self.* = undefined;
            }
        };

        const Job = struct {
            mailbox: *Mailbox,
            generation: u64,
            polled: bool = false,

            pub const Output = void;
            pub fn poll(self: *Job, _: scheduler.Waker) scheduler.Poll(void) {
                self.polled = true;
                const pool = native.Pool.init();
                defer pool.deinit();
                if (self.mailbox.begin(self.generation)) |value| {
                    var acquisition = value;
                    defer acquisition.deinit();
                    acquisition.run();
                }
                return .{ .ready = {} };
            }

            pub fn deinit(self: *Job) void {
                defer self.mailbox.release();
                if (!self.polled) {
                    // The executor can cancel a detached job before its poll.
                    const pool = native.Pool.init();
                    defer pool.deinit();
                    if (self.mailbox.begin(self.generation)) |value| {
                        var acquisition = value;
                        acquisition.deinit();
                    }
                }
            }
        };

        mailbox: *Mailbox,
        worker: ?scheduler.DedicatedExecutor = null,

        /// The thread-safe allocator and Io must survive the last worker.
        pub fn init(allocator: Allocator, io: Io) !Self {
            const mailbox = try allocator.create(Mailbox);
            mailbox.* = .{ .allocator = allocator, .io = io };
            return .{ .mailbox = mailbox };
        }

        /// Closing the window never waits for Metal. An in-flight call owns
        /// both its layer and mailbox until finish publishes or discards.
        pub fn deinit(self: *Self) void {
            self.discard();
            if (self.worker) |worker| worker.deinit();
            self.mailbox.release();
            self.* = undefined;
        }

        // No mailbox lock across scheduling: a rejecting executor may drop
        // the future synchronously. On error no job owns this generation.
        fn spawnWorker(self: *Self, generation: u64, executor: BackgroundExecutor) !void {
            errdefer self.mailbox.discard();
            if (self.worker == null) {
                self.worker = try executor.dedicated().name("gpui-metal-drawable").priority(.user_interactive).executor();
            }
            const mailbox = self.mailbox.retain();
            errdefer mailbox.release();
            var task = try self.worker.?.spawn(Job{ .mailbox = mailbox, .generation = generation });
            task.detach();
        }

        pub fn prefetch(self: *Self, layer: Object, executor: BackgroundExecutor) !void {
            const m = self.mailbox;
            m.lock();
            if (m.state != .idle) {
                m.unlock();
                return;
            }
            const generation = m.queue(layer, Backend.drawableSize(layer));
            m.unlock();
            try self.spawnWorker(generation, executor);
        }

        pub fn discard(self: *Self) void {
            self.mailbox.discard();
        }

        /// Renderer supplies layer() returning a borrowed optional CAMetalLayer
        /// and presentsWithTransaction() returning bool.
        pub fn forDraw(self: *Self, renderer: anytype, executor: BackgroundExecutor) !Result {
            const layer: ?Object = renderer.layer();
            return self.forLayer(layer orelse return error.MissingMetalLayer, renderer.presentsWithTransaction(), executor);
        }

        pub fn forLayer(self: *Self, layer: Object, presents_with_transaction: bool, executor: BackgroundExecutor) !Result {
            const size = Backend.drawableSize(layer);
            const m = self.mailbox;
            const taken = blk: {
                m.lock();
                const resized = if (m.state.requestedSize()) |previous| !sameSize(previous, size) else false;
                const synchronous = presents_with_transaction or resized;
                var cold = false;
                switch (m.state) {
                    .idle => {
                        if (synchronous) {
                            m.unlock();
                            return .synchronous;
                        }
                        const generation = m.queue(layer, size);
                        m.unlock();
                        try self.spawnWorker(generation, executor);
                        m.lock();
                        cold = true;
                    },
                    .acquiring => |*a| {
                        // A new draw can reclaim an occluded frame.
                        cold = a.discard;
                        a.discard = false;
                    },
                    .queued, .complete => {},
                }
                defer m.unlock();
                break :blk try m.take(synchronous, cold, if (executor.isTest()) null else cold_budget) orelse return .pending;
            };
            switch (taken) {
                .complete => |complete| {
                    const drawable = complete.drawable orelse return .failed;
                    // Even a stale request may have acquired the new size.
                    if (Backend.matches(drawable, size)) return .{ .drawable = drawable };
                },
                .queued => {},
                .idle, .acquiring => unreachable,
            }
            taken.release();
            return .synchronous;
        }
    };
}

extern fn MTLCreateSystemDefaultDevice() ?Object;

const Renderer = struct {
    value: ?Object,
    transaction: bool = false,

    fn layer(self: Renderer) ?Object {
        return self.value;
    }
    fn presentsWithTransaction(self: Renderer) bool {
        return self.transaction;
    }
};

test "Apple display detached CAMetalLayer, native drawable ownership and transaction cancellation" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const layer = send(Object, native.class("CAMetalLayer"), "new", .{});
    defer native.release(layer);
    const device = MTLCreateSystemDefaultDevice();
    defer if (device) |d| native.release(d);
    if (device) |d| send(void, layer, "setDevice:", .{d});
    const size = Size{ .width = 64, .height = 64 };
    send(void, layer, "setDrawableSize:", .{size});
    try t.expectEqual(size, Metal.drawableSize(layer));
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var request = try DrawableRequest.init(t.allocator, t.io);
    defer request.deinit();
    try t.expectError(error.MissingMetalLayer, request.forDraw(Renderer{ .value = null }, bg));
    try request.prefetch(layer, bg);
    try t.expect(try request.forDraw(Renderer{ .value = layer, .transaction = true }, bg) == .synchronous);
    try rt.scheduler().run();
    try t.expect(request.mailbox.state == .idle);
    // A headless Mac can expose the layer API without a system Metal device.
    if (device == null) return;
    try request.prefetch(layer, bg);
    try t.expect(try request.forLayer(layer, false, bg) == .pending);
    try rt.scheduler().run();
    var acquired = try request.forDraw(Renderer{ .value = layer }, bg);
    defer acquired.deinit();
    try t.expect(acquired == .drawable);
    try t.expect(Metal.matches(acquired.drawable, size));
}

// Deterministic Metal outcomes. Layer and texture references share a counter
// to detect premature destruction, overwritten results, and double releases.
const TestLayer = struct {
    size: Size = .{ .width = 64, .height = 64 },
    texture: Size = undefined,
    fail: bool = false,
    refs: std.atomic.Value(usize) = .init(1),
    calls: usize = 0,
    gate: ?*Gate = null,

    const Gate = struct {
        started: Io.Event = .unset,
        proceed: Io.Event = .unset,
    };

    fn get(raw: Object) *TestLayer {
        return @ptrCast(@alignCast(raw));
    }
    fn retain(raw: Object) Object {
        _ = get(raw).refs.fetchAdd(1, .monotonic);
        return raw;
    }
    fn release(raw: Object) void {
        const before = get(raw).refs.fetchSub(1, .acq_rel);
        std.debug.assert(before > 1);
    }
    fn drawableSize(raw: Object) Size {
        return get(raw).size;
    }
    fn nextDrawable(raw: Object) ?Object {
        const self = get(raw);
        self.calls += 1;
        if (self.gate) |gate| {
            gate.started.set(t.io);
            gate.proceed.waitUncancelable(t.io);
        }
        if (self.fail) return null;
        self.texture = self.size;
        return retain(raw);
    }
    fn matches(raw: Object, size: Size) bool {
        const texture = get(raw).texture;
        return dimension(texture.width) == dimension(size.width) and dimension(texture.height) == dimension(size.height);
    }
    fn checkRefs(self: *TestLayer, expected: usize) !void {
        try t.expectEqual(expected, self.refs.load(.acquire));
    }
};

const TestRequest = Request(TestLayer);

test "Apple display drawable prefetch, resize before and after acquisition, failure once and recovery" {
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var layer: TestLayer = .{};
    var request = try TestRequest.init(t.allocator, t.io);
    defer request.deinit();
    const renderer = Renderer{ .value = &layer };
    try t.expect(try request.forLayer(&layer, true, bg) == .synchronous);
    try t.expect(request.worker == null);
    try request.prefetch(&layer, bg);
    try request.prefetch(&layer, bg);
    try layer.checkRefs(2);
    try t.expect(try request.forDraw(renderer, bg) == .pending);
    try rt.scheduler().run();
    var first = try request.forDraw(renderer, bg);
    try t.expect(first == .drawable);
    try t.expectEqual(1, layer.calls);
    first.deinit();
    try layer.checkRefs(1);

    try request.prefetch(&layer, bg);
    try rt.scheduler().run();
    layer.size.width = 80;
    try t.expect(try request.forDraw(renderer, bg) == .synchronous);
    try layer.checkRefs(1);
    try request.prefetch(&layer, bg);
    layer.size.height = 96;
    try t.expect(try request.forDraw(renderer, bg) == .synchronous);
    try request.prefetch(&layer, bg);
    try rt.scheduler().run();
    var sized = try request.forLayer(&layer, true, bg);
    try t.expect(sized == .drawable);
    try t.expectEqual(layer.size, layer.texture);
    sized.deinit();
    try t.expectEqual(3, layer.calls);

    layer.fail = true;
    try request.prefetch(&layer, bg);
    try rt.scheduler().run();
    try t.expect(try request.forDraw(renderer, bg) == .failed);
    try layer.checkRefs(1);
    layer.fail = false;
    try t.expect(try request.forDraw(renderer, bg) == .pending);
    try rt.scheduler().run();
    var recovered = try request.forDraw(renderer, bg);
    try t.expect(recovered == .drawable);
    recovered.deinit();

    try request.prefetch(&layer, bg);
    var abandoned = request.mailbox.begin(request.mailbox.generation).?;
    abandoned.deinit();
    try t.expect(request.mailbox.state.complete.drawable == null);
    try t.expect(try request.forLayer(&layer, true, bg) == .failed);
    try request.prefetch(&layer, bg);
    try t.expect(try request.forLayer(&layer, true, bg) == .synchronous);
    try rt.scheduler().run();
    try t.expect(request.mailbox.state == .idle);
    try layer.checkRefs(1);
}

test "Apple display drawable discard, reclaim and late acquisition during resize" {
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var layer: TestLayer = .{};
    var request = try TestRequest.init(t.allocator, t.io);
    defer request.deinit();
    const m = request.mailbox;
    try request.prefetch(&layer, bg);
    var late = m.begin(m.generation).?;
    request.discard();
    try request.prefetch(&layer, bg);
    try rt.scheduler().run();
    try t.expect(m.state.acquiring.discard);
    late.run();
    late.deinit();
    try t.expect(m.state == .idle);
    try layer.checkRefs(1);

    try request.prefetch(&layer, bg);
    var reclaimed = m.begin(m.generation).?;
    request.discard();
    try t.expect(try request.forLayer(&layer, false, bg) == .pending);
    try t.expect(!m.state.acquiring.discard);
    layer.size.width = 101;
    reclaimed.run();
    reclaimed.deinit();
    var result = try request.forLayer(&layer, false, bg);
    try t.expect(result == .drawable);
    result.deinit();
    try layer.checkRefs(1);

    try request.prefetch(&layer, bg);
    try rt.scheduler().run();
    request.discard();
    try layer.checkRefs(1);
    try request.prefetch(&layer, bg);
    request.discard();
    try rt.scheduler().run();
    try layer.checkRefs(1);
}

fn completeReclaimed(value: TestRequest.Acquisition, fail: bool) void {
    var acquisition = value;
    defer acquisition.deinit();
    const m = acquisition.mailbox;
    while (true) {
        m.lock();
        const discarded = m.state.acquiring.discard;
        m.unlock();
        if (!discarded) break;
        std.Thread.yield() catch {};
    }
    if (!fail) acquisition.run();
}

test "Apple display transactions and resizes wait for reclaimed drawable or guard failure" {
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var layer: TestLayer = .{};
    var request = try TestRequest.init(t.allocator, t.io);
    defer request.deinit();
    for ([_]bool{ false, true }) |transaction| {
        for ([_]bool{ false, true }) |fail| {
            try request.prefetch(&layer, bg);
            const acquisition = request.mailbox.begin(request.mailbox.generation).?;
            request.discard();
            if (!transaction) layer.size.width += 1;
            const thread = try std.Thread.spawn(.{}, completeReclaimed, .{ acquisition, fail });
            defer thread.join();
            var result = try request.forLayer(&layer, transaction, bg);
            defer result.deinit();
            try t.expect(if (fail) result == .failed else result == .drawable);
        }
    }
    try rt.scheduler().run();
    try layer.checkRefs(1);
}

test "Apple display cold wait is bounded and closing a window does not join blocked Metal" {
    var gate: TestLayer.Gate = .{};
    var layer: TestLayer = .{ .gate = &gate };
    {
        var rt = try scheduler.NativeRuntime.init(t.allocator, t.io, .{ .workers = 1 });
        defer rt.deinit();
        const bg = rt.scheduler().background();
        defer bg.deinit();
        defer gate.proceed.set(t.io);
        var request = try TestRequest.init(t.allocator, t.io);
        defer request.deinit();
        try t.expect(try request.forLayer(&layer, false, bg) == .pending);
        try gate.started.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        try t.expect(try request.forLayer(&layer, false, bg) == .pending);
        request.discard();
        try t.expect(try request.forLayer(&layer, false, bg) == .pending);
        try layer.checkRefs(2);
        try t.expectEqual(1, layer.calls);
    }
    try layer.checkRefs(1);
}

fn allocationScenario(allocator: Allocator) !void {
    var layer: TestLayer = .{};
    defer std.debug.assert(layer.refs.load(.acquire) == 1);
    var rt = try scheduler.TestRuntime.init(allocator, t.io, .{});
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var request = try TestRequest.init(allocator, t.io);
    defer request.deinit();
    try request.prefetch(&layer, bg);
    try rt.scheduler().run();
    request.discard();
    try t.expect(try request.forLayer(&layer, false, bg) == .pending);
}

test "Apple display allocation failures roll back queued ownership and worker state" {
    try t.checkAllAllocationFailures(t.allocator, allocationScenario, .{});
    try t.expectEqual(0, dimension(std.math.nan(f64)));
    try t.expectEqual(0, dimension(-1));
    try t.expectEqual(18, dimension(18.9));
    try t.expectEqual(std.math.maxInt(usize), dimension(std.math.inf(f64)));
}

test "Apple display randomized queues, cancellations, resizes and consumption match a one-slot model" {
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{ .seed = 0xbe71 });
    defer rt.deinit();
    const bg = rt.scheduler().background();
    defer bg.deinit();
    var layer: TestLayer = .{};
    var request = try TestRequest.init(t.allocator, t.io);
    defer request.deinit();
    var rng = std.Random.DefaultPrng.init(0x1761fe);
    const random = rng.random();
    var queued_width: ?f64 = null;
    var completed_width: ?f64 = null;
    var failed = false;
    var calls: usize = 0;

    for (0..1000) |_| {
        switch (random.uintLessThan(u8, 7)) {
            0 => {
                try request.prefetch(&layer, bg);
                if (queued_width == null) queued_width = layer.size.width;
            },
            1 => {
                request.discard();
                queued_width = null;
                completed_width = null;
            },
            2 => layer.size.width = @floatFromInt(20 + random.uintLessThan(u8, 4)),
            3, 4 => {
                layer.fail = random.boolean();
                try rt.scheduler().run();
                if (queued_width != null and completed_width == null) {
                    completed_width = layer.size.width;
                    failed = layer.fail;
                    calls += 1;
                }
            },
            else => {
                const transaction = random.boolean();
                const current = layer.size.width;
                var result = try request.forLayer(&layer, transaction, bg);
                defer result.deinit();
                if (completed_width) |width| {
                    if (failed) {
                        try t.expect(result == .failed);
                    } else if (width == current) {
                        try t.expect(result == .drawable);
                    } else {
                        try t.expect(result == .synchronous);
                    }
                    queued_width = null;
                    completed_width = null;
                } else if (transaction or (queued_width != null and queued_width.? != current)) {
                    try t.expect(result == .synchronous);
                    queued_width = null;
                } else {
                    try t.expect(result == .pending);
                    queued_width = current;
                }
            },
        }
        try t.expectEqual(calls, layer.calls);
        const retained = queued_width != null and (completed_width == null or !failed);
        try layer.checkRefs(if (retained) 2 else 1);
    }
    request.discard();
    try rt.scheduler().run();
    try layer.checkRefs(1);
}
