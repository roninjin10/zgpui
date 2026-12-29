//! Offscreen rendering and GPU frame queries. Zig rewrite under Apache-2.0
//! of crates/gpui_renderer_d3d11/src/headless.rs, GPUI 8033604e.
const std = @import("std");
const api = @import("../d3d11.zig");
const n = @import("native.zig");
const Extent = @import("targets.zig").Extent;
const Devices = api.DirectXDevices;
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const Obj = *n.Object;
const clear_color = [4]f32{ 0, 0, 0, 1 };
const read_timeout = Duration.fromSeconds(30);

/// Uses the same scene and atlas as a window. Set measure before a run to
/// measure submitted frames. Synchronous image captures are never measured.
pub const D3D11HeadlessRenderer = struct {
    renderer: api.D3D11Renderer,
    measure: bool = false,
    profiler: Profiler = .{},

    pub fn init(allocator: Allocator) !D3D11HeadlessRenderer {
        return initWithOptions(allocator, .{});
    }

    pub fn initWithOptions(allocator: Allocator, options: api.Options) !D3D11HeadlessRenderer {
        if (!n.windows) return error.UnsupportedPlatform;
        var session = try api.D3D11Session.initWithOptions(allocator, options);
        defer session.deinit();
        return fromSession(session);
    }

    pub fn fromSession(session: api.D3D11Session) !D3D11HeadlessRenderer {
        return .{ .renderer = try session.createOffscreen(.headless()) };
    }

    pub fn deinit(self: *D3D11HeadlessRenderer) void {
        self.profiler.deinit(self.renderer.session.shared.allocator);
        self.renderer.deinit();
        self.* = undefined;
    }

    pub fn spriteAtlas(self: *D3D11HeadlessRenderer) api.PlatformAtlas {
        return self.renderer.spriteAtlas().platform();
    }

    pub fn platform(self: *D3D11HeadlessRenderer) api.PlatformHeadlessRenderer {
        return .init(self);
    }

    fn render(self: *D3D11HeadlessRenderer, scene: *const api.Scene, size: api.DeviceSize) !void {
        _ = try Extent.init(size, true);
        try self.renderer.tryResize(size);
        try self.renderer.render(scene, clear_color);
        try self.renderer.checkDevice();
    }

    pub fn renderSceneToImage(self: *D3D11HeadlessRenderer, scene: *const api.Scene, size: api.DeviceSize) !api.BgraImage {
        try self.render(scene, size);
        return self.renderer.readRenderTarget(.@"opaque");
    }

    /// Submit without waiting for the GPU. Close queries even if a resize,
    /// upload, or device check fails partway through a frame.
    pub fn renderScene(self: *D3D11HeadlessRenderer, scene: *const api.Scene, size: api.DeviceSize) !void {
        const snapshot = self.renderer.session;
        const allocator = snapshot.shared.allocator;
        const d = snapshot.devices;
        const frame = if (self.measure) try self.profiler.begin(allocator, d) else null;
        self.render(scene, size) catch |err| {
            if (frame) |queries| {
                queries.end(d.device_context);
                queries.deinit();
            }
            return err;
        };
        defer self.renderer.flush();
        if (frame) |queries| {
            queries.end(d.device_context);
            self.profiler.pending.pushBackAssumeCapacity(queries);
            try self.profiler.collect(allocator, d.device_context, false);
        }
    }

    /// Drain in submission order with a shared 30 second deadline. Caller
    /// deinitializes the returned arrays with the session allocator.
    pub fn takeGpuStats(self: *D3D11HeadlessRenderer) !api.GpuStats {
        const snapshot = self.renderer.session;
        try self.profiler.collect(snapshot.shared.allocator, snapshot.devices.device_context, true);
        try self.renderer.checkDevice();
        return self.profiler.samples.take(snapshot.shared.allocator);
    }
};

const Disjoint = extern struct {
    frequency: u64,
    disjoint: i32,

    fn elapsed(self: Disjoint, start: u64, end: u64) ?Duration {
        if (self.disjoint != 0 or self.frequency == 0 or end < start) return null;
        const ns = @as(u128, end - start) * std.time.ns_per_s;
        return .fromNanoseconds(@intCast((ns + self.frequency / 2) / self.frequency));
    }
};
const Statistics = extern struct {
    ia_vertices: u64,
    ia_primitives: u64,
    vs_invocations: u64,
    gs_invocations: u64,
    gs_primitives: u64,
    c_invocations: u64,
    c_primitives: u64,
    ps_invocations: u64,
    hs_invocations: u64,
    ds_invocations: u64,
    cs_invocations: u64,
};
comptime {
    if (@sizeOf(Disjoint) != 16 or @sizeOf(Statistics) != 88 or @offsetOf(Statistics, "ps_invocations") != 56)
        @compileError("D3D11 query layout mismatch");
}
const Sample = struct { time: ?Duration, vs: u64, ps: u64 };

fn query(device: *n.Device, kind: @FieldType(n.QueryDesc, "query")) !Obj {
    var out: ?Obj = null;
    return n.created(device.v.create_query(device, &.{ .query = kind }, &out), &out);
}

fn readQuery(comptime T: type, ctx: *n.Context, object: Obj, flush: bool) !?T {
    var value: T = undefined;
    const hr = ctx.v.get_data(ctx, object, &value, @sizeOf(T), @intFromBool(!flush));
    try n.check(hr);
    // S_FALSE is successful, but the destination is still uninitialized.
    return if (hr == 0) value else null;
}

const Queries = struct {
    disjoint: Obj,
    start: Obj,
    stop: Obj,
    statistics: Obj,

    fn init(device: *n.Device) !Queries {
        const disjoint = try query(device, .disjoint);
        errdefer disjoint.release();
        const start = try query(device, .timestamp);
        errdefer start.release();
        const stop = try query(device, .timestamp);
        errdefer stop.release();
        return .{ .disjoint = disjoint, .start = start, .stop = stop, .statistics = try query(device, .statistics) };
    }

    fn deinit(self: Queries) void {
        self.disjoint.release();
        self.start.release();
        self.stop.release();
        self.statistics.release();
    }

    fn begin(self: Queries, ctx: *n.Context) void {
        ctx.v.begin(ctx, self.disjoint);
        ctx.v.end(ctx, self.start);
        ctx.v.begin(ctx, self.statistics);
    }

    fn end(self: Queries, ctx: *n.Context) void {
        ctx.v.end(ctx, self.statistics);
        ctx.v.end(ctx, self.stop);
        ctx.v.end(ctx, self.disjoint);
    }

    fn read(self: Queries, ctx: *n.Context, flush: bool) !?Sample {
        const clock = try readQuery(Disjoint, ctx, self.disjoint, flush) orelse return null;
        const start = try readQuery(u64, ctx, self.start, flush) orelse return null;
        const stop = try readQuery(u64, ctx, self.stop, flush) orelse return null;
        const counts = try readQuery(Statistics, ctx, self.statistics, flush) orelse return null;
        return .{ .time = clock.elapsed(start, stop), .vs = counts.vs_invocations, .ps = counts.ps_invocations };
    }
};

const Samples = struct {
    times: std.ArrayList(Duration) = .empty,
    vs: std.ArrayList(u64) = .empty,
    ps: std.ArrayList(u64) = .empty,

    fn deinit(self: *Samples, allocator: Allocator) void {
        self.times.deinit(allocator);
        self.vs.deinit(allocator);
        self.ps.deinit(allocator);
    }

    fn record(self: *Samples, allocator: Allocator, sample: Sample) !void {
        try self.vs.ensureUnusedCapacity(allocator, 1);
        try self.ps.ensureUnusedCapacity(allocator, 1);
        if (sample.time) |time| try self.times.append(allocator, time);
        self.vs.appendAssumeCapacity(sample.vs);
        self.ps.appendAssumeCapacity(sample.ps);
    }

    fn take(self: *Samples, allocator: Allocator) !api.GpuStats {
        const view: api.GpuStats = .{
            .frame_times = self.times.items,
            .vertex_shader_invocations = self.vs.items,
            .fragment_shader_invocations = self.ps.items,
        };
        const result = try view.clone(allocator);
        self.times.clearRetainingCapacity();
        self.vs.clearRetainingCapacity();
        self.ps.clearRetainingCapacity();
        return result;
    }
};

const Profiler = struct {
    pending: std.Deque(Queries) = .empty,
    free: std.ArrayList(Queries) = .empty,
    samples: Samples = .{},

    fn deinit(self: *Profiler, allocator: Allocator) void {
        while (self.pending.popFront()) |frame| frame.deinit();
        for (self.free.items) |frame| frame.deinit();
        self.pending.deinit(allocator);
        self.free.deinit(allocator);
        self.samples.deinit(allocator);
    }

    fn begin(self: *Profiler, allocator: Allocator, d: Devices) !Queries {
        try self.pending.ensureUnusedCapacity(allocator, 1);
        const frame = self.free.pop() orelse try Queries.init(d.device);
        frame.begin(d.device_context);
        return frame;
    }

    fn collect(self: *Profiler, allocator: Allocator, ctx: *n.Context, wait: bool) !void {
        const start = if (wait) n.GetTickCount64() else 0;
        while (self.pending.front()) |frame| {
            const sample = try frame.read(ctx, wait) orelse {
                if (!wait) break;
                if (n.GetTickCount64() -% start >= read_timeout.toMilliseconds()) return error.GpuQueryTimeout;
                n.Sleep(0);
                continue;
            };
            try self.free.ensureUnusedCapacity(allocator, 1);
            try self.samples.record(allocator, sample);
            self.free.appendAssumeCapacity(self.pending.popFront().?);
        }
    }
};

fn recordSamples(allocator: Allocator) !void {
    var samples = Samples{};
    defer samples.deinit(allocator);
    try samples.record(allocator, .{ .time = .fromMilliseconds(2), .vs = 8, .ps = 12 });
    try samples.record(allocator, .{ .time = null, .vs = 16, .ps = 34 });
    var stats = try samples.take(allocator);
    defer stats.deinit(allocator);
    try std.testing.expectEqualSlices(u64, &.{ 8, 16 }, stats.vertex_shader_invocations);
    try std.testing.expectEqualSlices(u64, &.{ 12, 34 }, stats.fragment_shader_invocations);
    try std.testing.expectEqualSlices(Duration, &.{.fromMilliseconds(2)}, stats.frame_times);
    var next = try samples.take(allocator);
    defer next.deinit(allocator);
    try std.testing.expectEqual(0, next.frame_times.len);
    try std.testing.expectEqual(0, next.vertex_shader_invocations.len);
}

test "d3d11 GPU stats retain counts for disjoint frames and drain atomically" {
    const clock = Disjoint{ .frequency = 3, .disjoint = 0 };
    try std.testing.expectEqual(Duration.fromNanoseconds(666666667), clock.elapsed(1, 3).?);
    try std.testing.expect(clock.elapsed(100, 99) == null);
    try std.testing.expect((Disjoint{ .frequency = 0, .disjoint = 0 }).elapsed(1, 3) == null);
    try std.testing.expect((Disjoint{ .frequency = 3, .disjoint = 1 }).elapsed(1, 3) == null);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, recordSamples, .{});
}

test "d3d11 GetData distinguishes S_FALSE from valid zero and propagates device loss" {
    const Reader = struct {
        var result: n.Hr = 1;
        var last_flags: u32 = 0;
        fn getData(_: *anyopaque, _: Obj, data: *anyopaque, size: u32, flags: u32) callconv(n.cc) n.Hr {
            std.debug.assert(size == @sizeOf(u64));
            last_flags = flags;
            if (result == 0) @as(*u64, @ptrCast(@alignCast(data))).* = 0;
            return result;
        }
    };
    var table: @typeInfo(@FieldType(n.Context, "v")).pointer.child = undefined;
    table.get_data = Reader.getData;
    var ctx = n.Context{ .v = &table };
    var q: n.Object = undefined;
    try std.testing.expect(try readQuery(u64, &ctx, &q, false) == null);
    try std.testing.expectEqual(1, Reader.last_flags);
    Reader.result = 0;
    try std.testing.expectEqual(@as(?u64, 0), try readQuery(u64, &ctx, &q, true));
    try std.testing.expectEqual(0, Reader.last_flags);
    Reader.result = @bitCast(@as(u32, 0x887a0006));
    try std.testing.expectError(error.DeviceLost, readQuery(u64, &ctx, &q, true));
}
