//! Asynchronous assets. Zig rewrite under Apache-2.0 of crates/gpui/src/asset_cache.rs
//! and the corresponding App and Window operations in app.rs and window.rs,
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Call install from an ApplicationHandle update. Only the foreground task
//! accesses the weak App and subscribers. A loader declares Source, Output,
//! Future and load(*const Source, *App) !Future. It snapshots all worker inputs
//! before returning. A regular Future follows scheduler.zig. A blocking one
//! declares blocking = true and run(*Self, *const Cancellation) Output.
//! With pollable = true, wantsPolling() may instead select
//! pollWithCancellation(waker, token) for asynchronous sources.
//! The allocator and worker captures must be thread-safe. Heap-owning sources
//! and results implement infallible clone and deinit. Returned results belong
//! to the caller. Null denotes a pending load, including a worker result that
//! has not yet reached the UI thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const arc = @import("arc_cow.zig");
const entity = @import("entity.zig");
const EntityId = entity.EntityId;
const app = @import("app.zig");
const App = app.App;
const executor = @import("executor.zig");
const scheduler = @import("scheduler.zig");
const Fx = @import("asset_cache/fx.zig").Fx;
const ElementId = @import("element/id.zig").ElementId;
const SharedString = @import("shared_string.zig").SharedString;
const SharedUri = @import("shared_uri.zig").SharedUri;
const testing = std.testing;

/// URI and embedded names preserve their exact spelling. File paths may
/// contain non-UTF-8 bytes and use POSIX component equality, like Path.
pub const Resource = union(enum) {
    uri: SharedUri,
    path: arc.Arc([]const u8),
    embedded: SharedString,

    pub fn fromPath(a: Allocator, path: []const u8) !Resource {
        return .{ .path = try .init(a, path) };
    }
    pub fn fromUri(uri: *const SharedUri) Resource {
        return .{ .uri = uri.clone() };
    }
    pub fn fromEmbedded(a: Allocator, name: []const u8) !Resource {
        return .{ .embedded = try .init(a, name) };
    }
    pub fn clone(self: *const Resource) Resource {
        switch (self.*) {
            inline else => |*v, tag| return @unionInit(Resource, @tagName(tag), v.clone()),
        }
    }
    pub fn deinit(self: *Resource) void {
        switch (self.*) {
            inline else => |*v| v.deinit(),
        }
    }
    pub fn bytes(self: *const Resource) []const u8 {
        return switch (self.*) {
            .path => |v| v.asRef(),
            inline .uri, .embedded => |*v| v.asStr(),
        };
    }
    pub fn eql(self: *const Resource, other: Resource) bool {
        if (std.meta.activeTag(self.*) != std.meta.activeTag(other)) return false;
        if (self.* == .path)
            return (ElementId{ .path = self.bytes() }).eql(.{ .path = other.bytes() });
        return std.mem.eql(u8, self.bytes(), other.bytes());
    }
    pub fn hash(self: *const Resource) u64 {
        var h: Fx = .{};
        h.word(@backingInt(std.meta.activeTag(self.*)));
        if (self.* == .path) h.path(self.bytes()) else h.string(self.bytes());
        return h.final();
    }
    pub const Context = struct {
        pub fn hash(_: @This(), key: Resource) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: Resource, b: Resource) bool {
            return a.eql(b);
        }
    };
};

/// Fast in-process identifier. Hash collisions are checked against the key.
pub fn hash(value: anytype) u64 {
    const T = @TypeOf(value);
    var h: Fx = .{};
    if (T == SharedUri or T == SharedString) {
        h.string(value.asStr());
        return h.final();
    }
    if (T == @import("image_format.zig").Image) {
        h.word(value.id());
        return h.final();
    }
    if (comptime std.meta.hasFn(T, "hash")) return value.hash();
    switch (@typeInfo(T)) {
        .int => |info| {
            const bits = @as(@Int(.unsigned, info.bits), @bitCast(value));
            h.word(if (info.bits > 64) @truncate(bits) else bits);
            if (info.bits > 64) h.word(@intCast(bits >> 64));
        },
        .comptime_int => return hash(@as(i64, value)),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8 or
                p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8)
                h.string(value)
            else
                std.hash.autoHashStrat(&h, value, .Deep);
        },
        else => std.hash.autoHashStrat(&h, value, .Deep),
    }
    return h.final();
}

/// Validate a loader at compile time without erasing its worker type.
pub fn Asset(comptime A: type) type {
    if (A.Future.Output != A.Output or !@hasDecl(A, "load")) @compileError("invalid asset loader");
    return A;
}

/// Optional host hook for routing entity notifications to live windows.
/// The App always delivers its own observer notifications as well.
pub const ViewInvalidator = struct {
    invalidate: *const fn (*App, EntityId) void,
};

pub const WaitingViews = struct {
    allocator: Allocator,
    ids: std.AutoHashMapUnmanaged(EntityId, void) = .empty,

    pub fn deinit(self: *WaitingViews) void {
        self.ids.deinit(self.allocator);
    }
    pub fn call(self: *WaitingViews, cx: *App) void {
        var it = self.ids.keyIterator();
        while (it.next()) |id| {
            if (cx.tryGlobal(ViewInvalidator)) |hook| hook.invalidate(cx, id.*) else cx.image_windows.invalidate(cx, id.*);
            cx.notify(id.*);
        }
    }
};

/// Ref-counted separately from the UI state. Blocking providers can check
/// this between reads and before expensive work even after eviction.
pub const Cancellation = struct {
    allocator: Allocator,
    refs: std.atomic.Value(u8) = .init(2),
    cancelled: std.atomic.Value(bool) = .init(false),

    pub fn isCancelled(self: *const Cancellation) bool {
        return self.cancelled.load(.acquire);
    }
    fn release(self: *Cancellation) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
};

fn isBlocking(comptime F: type) bool {
    return @hasDecl(F, "blocking") and F.blocking;
}

// A blocking loader can opt into cooperative polling for sources such as
// browser URLs. Keep the same cancellation contract for both paths.
fn canPollBlocking(comptime F: type) bool {
    return isBlocking(F) and @hasDecl(F, "pollable") and F.pollable;
}

fn dropFuture(f: anytype) void {
    if (comptime std.meta.hasFn(@TypeOf(f.*), "deinit")) f.deinit();
}

/// Logs once per failed worker, including for non-subscribing fetches.
/// An inner future may supply logFailure(*const Output) for rich diagnostics.
pub fn AssetLogger(comptime A: type) type {
    return struct {
        pub const Source = A.Source;
        pub const Output = A.Output;
        pub const Future = struct {
            inner: A.Future,
            pub const Output = A.Output;
            pub const blocking = isBlocking(A.Future);
            pub const pollable = canPollBlocking(A.Future);

            pub fn wantsPolling(self: *const @This()) bool {
                return self.inner.wantsPolling();
            }
            pub fn pollWithCancellation(self: *@This(), w: scheduler.Waker, cancel: *const Cancellation) scheduler.Poll(A.Output) {
                const result = self.inner.pollWithCancellation(w, cancel);
                if (result == .ready and !cancel.isCancelled()) self.inspect(&result.ready);
                return result;
            }

            fn inspect(self: *@This(), result: *const A.Output) void {
                if (comptime @hasDecl(A.Future, "logFailure")) return self.inner.logFailure(result);
                if (@typeInfo(A.Output) == .error_union) {
                    _ = result.* catch |err| std.log.err("Failed to load asset: {t}", .{err});
                } else if (result.* == .err) std.log.err("Failed to load asset: {any}", .{result.err});
            }
            pub fn poll(self: *@This(), w: scheduler.Waker) scheduler.Poll(A.Output) {
                const result = self.inner.poll(w);
                if (result == .ready) self.inspect(&result.ready);
                if (result == .failed) std.log.err("Failed to load asset: {t}", .{result.failed});
                return result;
            }
            pub fn run(self: *@This(), cancel: *const Cancellation) A.Output {
                const result = self.inner.run(cancel);
                if (!cancel.isCancelled()) self.inspect(&result);
                return result;
            }
            pub fn deinit(self: *@This()) void {
                dropFuture(&self.inner);
            }
        };
        pub fn load(source: *const Source, cx: *App) !Future {
            return .{ .inner = try A.load(source, cx) };
        }
    };
}

/// Single-owner task handle. The worker cannot reach the map, the App or
/// another entry's state, even when its source is removed and immediately reused.
pub fn CachedLoad(comptime T: type) type {
    return struct {
        const Self = @This();
        state: *State,
        publisher: executor.Task(void),

        // The scheduler drops abandoned outputs via deinit. Wrap even Zig
        // error unions so a successful owning payload is released on cancel.
        const Result = struct {
            value: T,

            fn copy(self: *const Result) T {
                if (@typeInfo(T) == .error_union) {
                    const value = self.value catch |err| return err;
                    return arc.cloneValue(value);
                }
                return arc.cloneValue(self.value);
            }
            pub fn deinit(self: *Result) void {
                if (@typeInfo(T) == .error_union) {
                    if (self.value) |*v| arc.deinitValue(v) else |_| {}
                } else arc.deinitValue(&self.value);
            }
        };

        const State = struct {
            refs: u2 = 2,
            worker: executor.Task(Result),
            cancel: ?*Cancellation,
            views: WaitingViews,
            result: ?Result = null,
            failure: ?anyerror = null,

            fn release(self: *State) void {
                self.refs -= 1;
                if (self.refs != 0) return;
                self.worker.deinit();
                if (self.cancel) |token| token.release();
                if (self.result) |*v| v.deinit();
                const a = self.views.allocator;
                self.views.deinit();
                a.destroy(self);
            }
        };

        const Publisher = struct {
            state: *State,
            cx: app.AsyncApp,
            pub const Output = void;

            pub fn poll(self: *Publisher, w: scheduler.Waker) scheduler.Poll(void) {
                const s = self.state;
                if (s.result == null and s.failure == null) {
                    switch (s.worker.poll(w)) {
                        .pending => return .pending,
                        .cancelled => s.failure = error.TaskCancelled,
                        .failed => |err| s.failure = err,
                        .ready => |value| s.result = value,
                    }
                }
                // Take the set before callbacks. Observers can synchronously
                // evict this very entry or destroy the last application handle.
                var views = s.views;
                s.views = .{ .allocator = views.allocator };
                defer views.deinit();
                if (views.ids.count() != 0) self.cx.tryUpdate(&views) catch |err| switch (err) {
                    error.Released, error.Quitting => {},
                    error.Borrowed => {
                        std.mem.swap(WaitingViews, &views, &s.views);
                        w.wakeByRef();
                        return .pending;
                    },
                };
                return .{ .ready = {} };
            }
            pub fn deinit(self: *Publisher) void {
                self.cx.deinit();
                self.state.release();
            }
        };

        fn Worker(comptime F: type) type {
            return struct {
                inner: F,
                cancel: ?*Cancellation,
                pub const Output = Result;
                pub fn poll(self: *@This(), w: scheduler.Waker) scheduler.Poll(Result) {
                    const result = if (comptime canPollBlocking(F)) self.inner.pollWithCancellation(w, self.cancel.?) else self.inner.poll(w);
                    return switch (result) {
                        .ready => |v| .{ .ready = .{ .value = v } },
                        .pending => .pending,
                        .failed => |err| .{ .failed = err },
                        .cancelled => .cancelled,
                    };
                }
                pub fn run(self: *@This()) Result {
                    return .{ .value = self.inner.run(self.cancel.?) };
                }
                pub fn deinit(self: *@This()) void {
                    dropFuture(&self.inner);
                    if (self.cancel) |token| token.release();
                }
            };
        }

        /// Consumes future even if allocating or submitting either task fails.
        pub fn init(future: anytype, cx: *App) !Self {
            const F = @TypeOf(future);
            const a = cx.allocator;
            const s = blk: {
                var work = Worker(F){ .inner = future, .cancel = null };
                errdefer work.deinit();
                const cache = cx.tryGlobal(AssetCache) orelse return error.AssetCacheNotInstalled;
                if (cx.cell == null) return error.ApplicationHandleRequired;
                const s = try a.create(State);
                errdefer a.destroy(s);
                const bg = cache.foreground.backgroundExecutor();
                defer bg.deinit();
                if (comptime isBlocking(F)) {
                    const token = try a.create(Cancellation);
                    token.* = .{ .allocator = a };
                    work.cancel = token;
                }
                errdefer if (work.cancel) |c| c.release();
                s.* = .{
                    .worker = if (comptime isBlocking(F)) select: {
                        if (comptime canPollBlocking(F)) {
                            if (work.inner.wantsPolling()) break :select try bg.spawn(work);
                        }
                        break :select try bg.spawnBlocking(work);
                    } else try bg.spawn(work),
                    .cancel = work.cancel,
                    .views = .{ .allocator = a },
                };
                break :blk s;
            };
            var publisher = Publisher{ .state = s, .cx = cx.toAsync() };
            errdefer {
                if (s.cancel) |token| token.cancelled.store(true, .release);
                publisher.deinit();
                s.release();
            }
            return .{ .state = s, .publisher = try cx.global(AssetCache).foreground.spawn(publisher) };
        }
        pub fn deinit(self: *Self) void {
            const s = self.state;
            if (s.cancel) |token| token.cancelled.store(true, .release);
            s.worker.cancel();
            if (s.result != null or s.failure != null) self.publisher.detach() else self.publisher.deinit();
            s.release();
            self.* = undefined;
        }
        pub fn get(self: *const Self) anyerror!?T {
            if (self.state.failure) |err| return err;
            if (self.state.result) |*v| return v.copy();
            return null;
        }
        pub fn useBy(self: *const Self, view: EntityId) anyerror!?T {
            if (self.state.result != null or self.state.failure != null) return self.get();
            const views = &self.state.views;
            try views.ids.put(views.allocator, view, {});
            return null;
        }
        pub fn takeWaitingViews(self: *const Self) WaitingViews {
            const views = self.state.views;
            self.state.views = .{ .allocator = views.allocator };
            return views;
        }
    };
}

const Key = struct {
    token: *const u8,
    digest: u64,
    ptr: *const anyopaque,
    equal: *const fn (*const anyopaque, *const anyopaque) bool,

    fn of(comptime A: type, source: *const A.Source) Key {
        const Compare = struct {
            fn equal(left: *const anyopaque, right: *const anyopaque) bool {
                const a: *const A.Source = @ptrCast(@alignCast(left));
                const b: *const A.Source = @ptrCast(@alignCast(right));
                return arc.valueEql(a.*, b.*);
            }
        };
        return .{ .token = entity.TypeId.of(A).token, .digest = hash(source.*), .ptr = @ptrCast(source), .equal = Compare.equal };
    }
    const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            return std.hash.Wyhash.hash(key.digest, std.mem.asBytes(&key.token));
        }
        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.token == b.token and a.digest == b.digest and a.equal(a.ptr, b.ptr);
        }
    };
};

const Erased = struct {
    ptr: *anyopaque,
    destroy: *const fn (Allocator, *anyopaque) void,
};

fn Entry(comptime A: type) type {
    return struct {
        source: A.Source,
        load: CachedLoad(A.Output),

        const bytes = switch (@typeInfo(A.Source)) {
            .pointer => |p| p.size == .slice and p.child == u8,
            else => false,
        };

        fn retain(a: Allocator, source: A.Source) !A.Source {
            if (!bytes) return arc.cloneValue(source);
            const p = @typeInfo(A.Source).pointer;
            const copy = try a.allocWithOptions(u8, source.len, .fromByteUnitsOptional(p.attrs.@"align"), p.sentinel());
            @memcpy(copy, source);
            return copy;
        }
        fn release(self: *@This(), a: Allocator) void {
            if (bytes) a.free(self.source) else arc.deinitValue(&self.source);
        }
        fn destroy(a: Allocator, raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.load.deinit();
            self.release(a);
            a.destroy(self);
        }
    };
}

/// App-owned table. Entries have stable addresses across insertions.
pub const AssetCache = struct {
    allocator: Allocator,
    foreground: executor.ForegroundExecutor,
    entries: std.HashMapUnmanaged(Key, Erased, Key.Context, 80) = .empty,

    pub fn deinit(self: *AssetCache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.destroy(self.allocator, entry.ptr);
        self.entries.deinit(self.allocator);
        self.foreground.deinit();
    }
};

/// Retains the executor. Replacing an installation cancels its pending loads.
pub fn install(cx: *App, foreground: executor.ForegroundExecutor) !void {
    if (cx.cell == null) return error.ApplicationHandleRequired;
    var cache = AssetCache{ .allocator = cx.allocator, .foreground = foreground.clone() };
    errdefer cache.deinit();
    try cx.setGlobal(cache);
}

// A.load runs synchronously on the foreground thread and can request other
// assets, including from a newly installed cache. Keep this short-lived stack
// independent of the cache so replacement cannot invalidate a pending key.
const Loading = struct {
    threadlocal var current: ?*const Loading = null;

    cx: *App,
    key: Key,
    parent: ?*const Loading,
};

/// Borrows the entry until removal. Source handles and byte slice keys are
/// independently retained. A loader must own its captures beyond load() and
/// treat the key as immutable. Cyclic dependencies return RecursiveAssetLoad.
pub fn assetEntry(comptime A: type, source: *const A.Source, cx: *App) !*CachedLoad(A.Output) {
    comptime _ = Asset(A);
    const key = Key.of(A, source);
    if ((try cx.globalMut(AssetCache)).entries.get(key)) |erased| {
        const entry: *Entry(A) = @ptrCast(@alignCast(erased.ptr));
        return &entry.load;
    }
    var parent = Loading.current;
    while (parent) |active| : (parent = active.parent) {
        if (active.cx == cx and (Key.Context{}).eql(active.key, key)) return error.RecursiveAssetLoad;
    }
    const a = cx.allocator;
    const entry = try a.create(Entry(A));
    errdefer a.destroy(entry);
    entry.source = try Entry(A).retain(a, source.*);
    errdefer entry.release(a);
    const loading = Loading{ .cx = cx, .key = Key.of(A, &entry.source), .parent = Loading.current };
    Loading.current = &loading;
    defer Loading.current = loading.parent;
    entry.load = try .init(try A.load(&entry.source, cx), cx);
    errdefer entry.load.deinit();
    const table = &(try cx.globalMut(AssetCache)).entries;
    try table.putNoClobber(a, loading.key, .{ .ptr = entry, .destroy = Entry(A).destroy });
    return &entry.load;
}

pub fn fetchAsset(comptime A: type, source: *const A.Source, cx: *App) anyerror!?A.Output {
    return (try assetEntry(A, source, cx)).get();
}
pub const getAsset = fetchAsset;

pub fn useAsset(comptime A: type, source: *const A.Source, window: anytype, cx: *App) anyerror!?A.Output {
    return (try assetEntry(A, source, cx)).useBy(window.currentView());
}

pub fn hasAsset(comptime A: type, source: *const A.Source, cx: *const App) bool {
    const cache = cx.tryGlobal(AssetCache) orelse return false;
    return cache.entries.contains(Key.of(A, source));
}

/// The retry notification runs after drawing. If queuing it fails, keep both
/// the old load and its subscriptions intact so removal can be retried.
pub fn removeAsset(comptime A: type, source: *const A.Source, cx: *App) !void {
    if (!hasAsset(A, source, cx)) return;
    const table = &(try cx.globalMut(AssetCache)).entries;
    const key = Key.of(A, source);
    const erased = table.get(key).?;
    const entry: *Entry(A) = @ptrCast(@alignCast(erased.ptr));
    var views = entry.load.takeWaitingViews();
    if (views.ids.count() == 0) {
        views.deinit();
    } else {
        cx.deferCallback(views) catch |err| {
            entry.load.state.views = views;
            return err;
        };
    }
    std.debug.assert(table.remove(key));
    erased.destroy(cx.allocator, erased.ptr);
}

const Harness = @import("asset_cache/testing.zig").Harness;

const Probe = struct {
    const Source = struct {
        id: u32,
        events: *Events,
        pub fn hash(_: @This()) u64 {
            return 17; // deliberately collide
        }
        pub fn eql(self: @This(), other: @This()) bool {
            return self.id == other.id;
        }
    };
    const Events = struct {
        loads: usize = 0,
        polls: usize = 0,
        drops: usize = 0,
        logs: usize = 0,
        hold: bool = false,
    };
    const Output = error{Rejected}!usize;
    const Future = struct {
        events: *Events,
        sequence: usize,
        pub const Output = Probe.Output;
        pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(Probe.Output) {
            self.events.polls += 1;
            if (self.events.hold) return .pending;
            return .{ .ready = if (self.sequence % 2 == 0) error.Rejected else self.sequence };
        }
        pub fn logFailure(self: *@This(), result: *const Probe.Output) void {
            if (result.*) |_| {} else |_| self.events.logs += 1;
        }
        pub fn deinit(self: *@This()) void {
            self.events.drops += 1;
        }
    };
    pub fn load(source: *const Source, _: *App) !Future {
        source.events.loads += 1;
        return .{ .events = source.events, .sequence = source.events.loads };
    }
};

test "asset cache retains successes and errors, type separates loggers and handles collisions" {
    var events: Probe.Events = .{};
    var h = try Harness.init();
    defer h.deinit();
    const a = Probe.Source{ .id = 1, .events = &events };
    const b = Probe.Source{ .id = 2, .events = &events };
    const Logged = AssetLogger(Probe);
    try testing.expect(!hasAsset(Probe, &a, h.cx));
    try testing.expect(try fetchAsset(Probe, &a, h.cx) == null);
    try testing.expect(try fetchAsset(Probe, &a, h.cx) == null);
    try testing.expect(try fetchAsset(Logged, &a, h.cx) == null);
    try testing.expect(try fetchAsset(Probe, &b, h.cx) == null);
    try testing.expectEqual(3, events.loads);
    try h.queue.run();
    for (0..5) |_| {
        try testing.expectEqual(1, try (try fetchAsset(Probe, &a, h.cx)).?);
        try testing.expectError(error.Rejected, (try fetchAsset(Logged, &a, h.cx)).?);
        try testing.expectEqual(3, try (try fetchAsset(Probe, &b, h.cx)).?);
    }
    try testing.expectEqual(1, events.logs);
    try testing.expectEqual(3, events.drops);
}

test "asset cache cancellation before polling, while parked, and after worker completion" {
    for (0..18) |seed| {
        var events: Probe.Events = .{};
        var h = try Harness.initSeed(seed);
        defer h.deinit();
        const key = Probe.Source{ .id = 1, .events = &events };
        _ = try fetchAsset(Probe, &key, h.cx);
        switch (seed % 3) {
            0 => {},
            1 => {
                events.hold = true;
                try h.queue.run();
                events.hold = false;
            },
            2 => try testing.expect(try h.queue.tickBackgroundOnly()),
            else => unreachable,
        }
        try testing.expect(try fetchAsset(Probe, &key, h.cx) == null);
        try removeAsset(Probe, &key, h.cx);
        try testing.expect(!hasAsset(Probe, &key, h.cx));
        try testing.expect(try fetchAsset(Probe, &key, h.cx) == null);
        try h.queue.run();
        try testing.expectError(error.Rejected, (try fetchAsset(Probe, &key, h.cx)).?);
        try testing.expectEqual(2, events.drops);
        try testing.expectEqual(if (seed % 3 == 0) @as(usize, 1) else 2, events.polls);
    }
}

test "asset cache notifies once per view, defers eviction and forgets dropped entities" {
    const Listener = struct {
        count: usize = 0,
        pub fn call(self: *@This(), _: *const entity.Entity(u32), _: *App) void {
            self.count += 1;
        }
    };
    var events: Probe.Events = .{};
    var h = try Harness.init();
    defer h.deinit();
    var first = try h.cx.create(@as(u32, 1));
    defer first.deinit();
    var second = try h.cx.create(@as(u32, 2));
    defer second.deinit();
    var counters = [_]Listener{ .{}, .{} };
    var s1 = try h.cx.observe(&first, &counters[0]);
    defer s1.deinit();
    var s2 = try h.cx.observe(&second, &counters[1]);
    defer s2.deinit();
    try h.cx.flush();
    const key = Probe.Source{ .id = 8, .events = &events };
    for (0..3) |i| {
        const load = try assetEntry(Probe, &key, h.cx);
        for ([_]EntityId{ first.entityId(), first.entityId(), second.entityId() }) |id|
            try testing.expect(try load.useBy(id) == null);
        if (i == 0) {
            try removeAsset(Probe, &key, h.cx);
            try testing.expectEqual(0, counters[0].count);
            try h.cx.flush();
        }
        if (i == 2) {
            second.deinit();
            try h.cx.flush();
        }
        try h.queue.run();
        try testing.expectEqual(i + 1, counters[0].count);
        try testing.expectEqual(@min(2, i + 1), counters[1].count);
        try testing.expectEqual(0, h.cx.notifications.count());
        try removeAsset(Probe, &key, h.cx);
    }
}

test "asset cache resource lifetime and path equality" {
    var path = try Resource.fromPath(testing.allocator, "asset/./folder//\xff/");
    var copy = path.clone();
    defer copy.deinit();
    path.deinit();
    var same = try Resource.fromPath(testing.allocator, "asset/folder/\xff");
    defer same.deinit();
    try testing.expect(copy.eql(same));
    try testing.expectEqual(copy.hash(), same.hash());
    try testing.expect(!(Resource{ .uri = .newStatic("x") }).eql(.{ .embedded = .newStatic("x") }));
}

test "asset cache Fx word and tagged string hashing match the element identity implementation" {
    const text = "a name that is larger than an inline string";
    const res = Resource{ .embedded = .newStatic(text) };
    // ElementId.name and Resource.embedded both have discriminant two.
    try testing.expectEqual(ElementId.from(text).hash(), hash(res));
    try testing.expectEqual(hash(SharedUri.newStatic(text)), hash(text));
    try testing.expectEqual(hash(@as(i32, 42)), hash(@as(u64, 42)));
    try testing.expectEqual(hash(@as(u32, 0xffffffff)), hash(@as(i32, -1)));
}

test "asset cache partial submission and eviction failures roll back captures and subscriptions" {
    var failures: usize = 0;
    for (0..24) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        const a = failing.allocator();
        var events: Probe.Events = .{};
        var rt = try scheduler.TestRuntime.init(a, testing.io, .{});
        defer rt.deinit();
        var owner = try app.ApplicationHandle.init(a, testing.io);
        defer owner.deinit();
        const cx = &owner.cell.?.app;
        const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
        defer fg.deinit();
        try install(cx, fg);
        try cx.flush();
        const key = Probe.Source{ .id = 11, .events = &events };
        failing.fail_index = failing.alloc_index + index;
        const load = assetEntry(Probe, &key, cx) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(!hasAsset(Probe, &key, cx));
            try rt.scheduler().run();
            try testing.expectEqual(events.loads, events.drops);
            failures += 1;
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        _ = try load.useBy(.fromU64(7));
        failing.fail_index = failing.alloc_index;
        try testing.expectError(error.OutOfMemory, removeAsset(Probe, &key, cx));
        try testing.expect(hasAsset(Probe, &key, cx));
        try testing.expectEqual(1, load.state.views.ids.count());
        failing.fail_index = std.math.maxInt(usize);
        try removeAsset(Probe, &key, cx);
        try cx.flush();
        try rt.scheduler().run();
        try testing.expectEqual(1, events.drops);
        break;
    }
    try testing.expect(failures >= 5 and failures < 24);
}

test "asset cache byte keys survive mutation, rehashing and reentrant removal during publication" {
    const Number = struct {
        const Source = []const u8;
        const Output = error{Invalid}!u8;
        const Future = struct {
            pub const Output = error{Invalid}!u8;
            byte: u8,
            pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(@This().Output) {
                return .{ .ready = self.byte };
            }
        };
        pub fn load(key: *const Source, _: *App) !Future {
            return .{ .byte = key.*[0] };
        }
    };
    const Logged = AssetLogger(Number);
    const Observer = struct {
        pub fn call(_: *@This(), _: *const entity.Entity(u8), cx: *App) !void {
            const key: []const u8 = "X";
            try testing.expectEqual(88, try (try fetchAsset(Logged, &key, cx)).?);
            try removeAsset(Logged, &key, cx);
        }
    };
    var h = try Harness.init();
    defer h.deinit();
    var view = try h.cx.create(@as(u8, 1));
    defer view.deinit();
    var sub = try h.cx.observe(&view, Observer{});
    defer sub.deinit();
    try h.cx.flush();
    var buffer: [1]u8 = .{0};
    const key: []const u8 = &buffer;
    for (0..128) |i| {
        buffer[0] = @intCast(i);
        const load = try assetEntry(Logged, &key, h.cx);
        if (i == 'X') _ = try load.useBy(view.entityId());
    }
    try h.queue.run();
    try h.cx.checkEffects();
    for (0..128) |i| {
        buffer[0] = @intCast(i);
        if (i == 'X') {
            try testing.expect(!hasAsset(Logged, &key, h.cx));
        } else try testing.expectEqual(i, try (try fetchAsset(Logged, &key, h.cx)).?);
    }
}

const ByteFuture = struct {
    pub const Output = u8;
    byte: u8,
    pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(u8) {
        return .{ .ready = self.byte };
    }
};

test "asset cache owns mutable, aligned and sentinel byte slice keys" {
    inline for (.{ []u8, []const u8, [:0]u8, [:0]const u8, []align(8) u8 }) |Slice| {
        const Byte = struct {
            const Source = Slice;
            const Output = u8;
            const Future = ByteFuture;
            pub fn load(key: *const Source, _: *App) !Future {
                return .{ .byte = key.*[0] };
            }
        };
        var h = try Harness.init();
        defer h.deinit();
        var original: [1:0]u8 align(8) = .{'X'};
        const first: Slice = &original;
        try testing.expect(try fetchAsset(Byte, &first, h.cx) == null);
        original[0] = 'Y';
        var lookup: [1:0]u8 align(8) = .{'X'};
        const second: Slice = &lookup;
        try testing.expect(hasAsset(Byte, &second, h.cx));
        try testing.expect(!hasAsset(Byte, &first, h.cx));
        try h.queue.run();
        try testing.expectEqual('X', (try fetchAsset(Byte, &second, h.cx)).?);
        try removeAsset(Byte, &second, h.cx);
    }
}

test "asset cache loaders can replace the installation and load dependencies without recursive insertion" {
    const Number = struct {
        const Source = u8;
        const Output = u8;
        const Future = ByteFuture;
        const Visited = struct { key: u8 };
        pub fn load(source: *const u8, cx: *App) anyerror!Future {
            if (source.* == 1) {
                if (cx.hasGlobal(Visited)) return error.DuplicateEntered;
                try cx.setGlobal(Visited{ .key = source.* });
                try testing.expectError(error.RecursiveAssetLoad, fetchAsset(@This(), source, cx));
                try install(cx, cx.global(AssetCache).foreground);
                try testing.expect(try fetchAsset(@This(), &2, cx) == null);
            }
            return .{ .byte = source.* };
        }
    };
    var h = try Harness.init();
    defer h.deinit();
    try testing.expect(try fetchAsset(Number, &1, h.cx) == null);
    try h.queue.run();
    try testing.expectEqual(1, (try fetchAsset(Number, &1, h.cx)).?);
    try testing.expectEqual(2, (try fetchAsset(Number, &2, h.cx)).?);
}
