//! Shared benchmark dispatcher and native profiling hooks. Zig rewrite of
//! crates/gpui/src/app/bench_context.rs under Apache-2.0.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sim = @import("../test_platform.zig");
const platform = @import("../platform.zig");
const Profiler = @import("../platform_scheduler.zig").Profiler;
const ThreadedDispatcher = @import("../threaded_dispatcher.zig").ThreadedDispatcher;
const scheduler = @import("../scheduler.zig");
const prof = @import("../profiler.zig");
const journal = prof.journal;

threadlocal var pool: ?*Pool = null;

/// The shared dispatcher is pinned until the last platform reference on
/// the thread goes away. Keep the platform across calibration and samples.
const Pool = struct {
    a: Allocator,
    io: std.Io,
    refs: usize = 1,
    in_use: bool = false,
    dispatcher: *ThreadedDispatcher = undefined,
    owner: std.Thread.Id,
    runnables: *journal.ForegroundRunnableCounter,
    stack: std.ArrayList(prof.TaskTiming) = .empty,
    missed: usize = 0,
    failure: ?anyerror = null,

    fn acquire(a: Allocator, io: std.Io, workers: usize) !*Pool {
        if (pool) |existing| {
            // An Allocator's ptr may be undefined for a stateless allocator.
            // Never inspect it. The dispatcher keeps its original backing.
            if (existing.io.vtable != io.vtable or existing.io.userdata != io.userdata) return error.IncompatibleBenchmarkRuntime;
            existing.refs += 1;
            return existing;
        }
        const self = try a.create(Pool);
        errdefer a.destroy(self);
        self.* = .{ .a = a, .io = io, .owner = std.Thread.getCurrentId(), .runnables = journal.foregroundRunnableCounter() };
        try self.stack.ensureTotalCapacity(a, 4);
        errdefer self.stack.deinit(a);
        self.dispatcher = try ThreadedDispatcher.initWithOptions(a, io, .{
            .workers = workers,
            .profiler = .{ .context = self, .queued = queued, .begin = begin, .end = end },
        });
        pool = self;
        return self;
    }
    fn release(self: *Pool) void {
        std.debug.assert(pool == self);
        self.refs -= 1;
        if (self.refs != 0) return;
        std.debug.assert(!self.in_use);
        self.dispatcher.deinit();
        pool = null;
        self.stack.deinit(self.a);
        self.a.destroy(self);
    }
    fn get(raw: *anyopaque) *Pool {
        return @ptrCast(@alignCast(raw));
    }
    fn queued(raw: *anyopaque) void {
        get(raw).runnables.queued();
    }
    fn begin(raw: *anyopaque, _: Profiler.Kind, meta: *const scheduler.RunnableMeta) void {
        const self = get(raw);
        if (std.Thread.getCurrentId() != self.owner) return;
        if (self.missed != 0) {
            self.missed += 1;
            return;
        }
        self.stack.append(self.a, .{
            .location = .from(meta.location orelse @src()),
            .spawned = meta.spawned.instant,
            .start = .now(self.io, .awake),
            .end = undefined,
        }) catch |err| {
            self.missed = 1;
            self.failure = err;
            return;
        };
        journal.beginForegroundTurn();
    }
    fn end(raw: *anyopaque, _: Profiler.Kind) void {
        const self = get(raw);
        if (std.Thread.getCurrentId() != self.owner) return;
        if (self.missed != 0) {
            self.missed -= 1;
            self.runnables.finished();
            return;
        }
        var timing = self.stack.pop().?;
        timing.end = .now(self.io, .awake);
        journal.recordTaskPoll(timing);
    }
};

/// Owns the optional factory on successful construction. The text system
/// is borrowed. Each successful takeGpuStats returns slices owned by the
/// platform allocator, or by gpu_allocator when explicitly supplied. The
/// first platform's allocator and Io back the shared worker pool and must
/// outlive every platform and executor on the thread.
pub const BenchPlatform = struct {
    shared: *Pool,
    app_allocator: Allocator,
    text_system: ?platform.PlatformTextSystem,
    factory: ?sim.RendererFactory,
    gpu_allocator: Allocator,

    pub const Options = struct {
        workers: usize = 0,
        text_system: ?platform.PlatformTextSystem = null,
        renderer_factory: ?sim.RendererFactory = null,
        gpu_allocator: ?Allocator = null,
    };
    pub fn init(a: Allocator, runtime_io: std.Io, options: Options) !BenchPlatform {
        return .{
            .shared = try Pool.acquire(a, runtime_io, options.workers),
            .app_allocator = a,
            .text_system = options.text_system,
            .factory = options.renderer_factory,
            .gpu_allocator = options.gpu_allocator orelse a,
        };
    }
    pub fn deinit(self: *BenchPlatform) void {
        if (self.factory) |*factory| factory.deinit();
        self.shared.release();
        self.* = undefined;
    }
    pub fn dispatcher(self: *const BenchPlatform) *ThreadedDispatcher {
        return self.shared.dispatcher;
    }
    pub fn allocator(self: *const BenchPlatform) Allocator {
        return self.app_allocator;
    }
    pub fn io(self: *const BenchPlatform) std.Io {
        return self.shared.io;
    }
    pub fn acquire(self: *BenchPlatform) !void {
        if (!self.dispatcher().isMainThread()) return error.WrongThread;
        if (self.shared.in_use) return error.BenchmarkContextAlreadyRunning;
        self.shared.in_use = true;
        self.shared.failure = null;
    }
    pub fn release(self: *BenchPlatform) void {
        self.shared.in_use = false;
    }
    pub fn check(self: *BenchPlatform) !void {
        if (self.shared.failure) |err| return err;
    }
    pub fn borrowedFactory(self: *const BenchPlatform) ?sim.RendererFactory {
        var copy = self.factory orelse return null;
        copy.destroy = null;
        return copy;
    }
};

pub fn benchPlatform(a: Allocator, io: std.Io, factory: ?sim.RendererFactory, text: ?platform.PlatformTextSystem) !BenchPlatform {
    return .init(a, io, .{ .renderer_factory = factory, .text_system = text });
}

/// Optional Apple backend for benchmarks. The factory and GPU stats use a.
/// Move the factory into BenchPlatform.Options.renderer_factory on success.
/// The native Metal image owns the same straight-alpha BGRA bytes as the
/// platform image, so image capture transfers the allocation without a copy.
pub fn metalRendererFactory(a: Allocator) !sim.RendererFactory {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .ios) return error.MetalUnavailable;
    const Renderer = struct {
        renderer: @import("../metal.zig").MetalHeadlessRenderer,

        pub fn spriteAtlas(self: *@This()) platform.PlatformAtlas {
            return self.renderer.spriteAtlas();
        }
        pub fn renderScene(self: *@This(), scene: *const platform.Scene, size: platform.DeviceSize) !void {
            return self.renderer.renderScene(scene, size);
        }
        pub fn renderSceneToImage(self: *@This(), scene: *const platform.Scene, size: platform.DeviceSize) !platform.BgraImage {
            var image = try self.renderer.renderSceneToImage(scene, size);
            const alloc = image.allocator;
            const dimensions = image.size();
            return .{ .allocator = alloc, .dimensions = dimensions, .data = image.intoBytes() };
        }
        pub fn takeGpuStats(self: *@This()) !platform.types.GpuStats {
            return self.renderer.takeGpuStats();
        }
        pub fn deinit(self: *@This()) void {
            // An early window close or failed workload may have pending frames.
            if (self.renderer.pending.items.len != 0) self.renderer.renderer.flush() catch |err| {
                std.log.warn("benchmark GPU flush failed ({t})", .{err});
            };
            self.renderer.deinit();
        }
        fn create(raw: *anyopaque) !?platform.PlatformHeadlessRenderer {
            const alloc: *Allocator = @ptrCast(@alignCast(raw));
            var value = @This(){ .renderer = try .init(alloc.*) };
            errdefer value.deinit();
            value.renderer.measure = true;
            return try platform.PlatformHeadlessRenderer.initOwned(alloc.*, value);
        }
        fn destroy(raw: *anyopaque) void {
            const alloc: *Allocator = @ptrCast(@alignCast(raw));
            alloc.destroy(alloc);
        }
    };
    const context = try a.create(Allocator);
    context.* = a;
    return .{ .context = context, .create = Renderer.create, .destroy = Renderer.destroy };
}
