//! Synchronous native capture and deferred GPU query resolution. renderScene
//! incurs no CPU/GPU wait. takeGpuStats maps only after the caller requests it.
const std = @import("std");
const c = @import("api.zig").c;
const resources = @import("resources.zig");
const Context = @import("context.zig").WgpuContext;
const BgraImage = @import("../assets.zig").BgraImage;
const GpuStats = @import("../platform_types.zig").GpuStats;
const Allocator = std.mem.Allocator;

/// Validation may report an error while recording or return a non-null
/// error object from finish. Neither may reach the queue or a blocking map.
pub fn submit(ctx: *Context, encoder: c.WGPUCommandEncoder, generation: *u64) !void {
    try ctx.check(generation);
    const cmd = ctx.api.commandEncoderFinish(encoder, null) orelse return error.CommandCreationFailed;
    defer ctx.api.commandBufferRelease(cmd);
    try ctx.check(generation);
    ctx.api.queueSubmit(ctx.queue, 1, @ptrCast(&cmd));
    try ctx.check(generation);
}

const MapRequest = struct {
    status: std.atomic.Value(u32) = .init(0),
    fn complete(status: c.WGPUMapAsyncStatus, _: c.WGPUStringView, ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const self: *MapRequest = @ptrCast(@alignCast(ptr.?));
        self.status.store(status, .release);
    }
};

fn map(ctx: *Context, buffer: c.WGPUBuffer, size: usize) ![]const u8 {
    if (ctx.api.native == null) return error.NativeReadbackRequired;
    var request = MapRequest{};
    _ = ctx.api.native.?.bufferMapAsync(buffer, c.WGPUMapMode_Read, 0, size, .{ .mode = c.WGPUCallbackMode_AllowSpontaneous, .callback = &MapRequest.complete, .userdata1 = &request });
    while (request.status.load(.acquire) == 0) ctx.poll(true);
    if (request.status.load(.acquire) != c.WGPUMapAsyncStatus_Success) return error.BufferMappingFailed;
    errdefer ctx.api.native.?.bufferUnmap(buffer);
    const ptr: [*]const u8 = @ptrCast(ctx.api.native.?.bufferGetConstMappedRange(buffer, 0, size) orelse return error.BufferMappingFailed);
    return ptr[0..size];
}

pub fn image(a: Allocator, ctx: *Context, target: resources.Texture, unpremultiply: bool) !BgraImage {
    if (ctx.api.native == null) return error.NativeReadbackRequired;
    const g = &ctx.api;
    const row = try std.math.mul(usize, target.width, 4);
    const pitch = std.mem.alignForward(usize, row, 256);
    const size = try std.math.mul(usize, pitch, target.height);
    const buffer = try resources.buffer(ctx, "gpui_readback", size, c.WGPUBufferUsage_CopyDst | c.WGPUBufferUsage_MapRead);
    defer g.bufferRelease(buffer);
    var generation = ctx.errors.currentGeneration();
    const encoder = g.deviceCreateCommandEncoder(ctx.device, null) orelse return error.CommandCreationFailed;
    defer g.commandEncoderRelease(encoder);
    g.native.?.commandEncoderCopyTextureToBuffer(encoder, &.{ .texture = target.texture, .aspect = c.WGPUTextureAspect_All }, &.{ .buffer = buffer, .layout = .{ .bytesPerRow = @intCast(pitch), .rowsPerImage = target.height } }, &.{ .width = target.width, .height = target.height, .depthOrArrayLayers = 1 });
    try submit(ctx, encoder, &generation);
    const data = try map(ctx, buffer, size);
    defer g.native.?.bufferUnmap(buffer);
    const pixels = try a.alloc(u8, row * target.height);
    errdefer a.free(pixels);
    for (0..target.height) |y| @memcpy(pixels[y * row ..][0..row], data[y * pitch ..][0..row]);
    if (target.format == c.WGPUTextureFormat_RGBA8Unorm) {
        for (std.mem.bytesAsSlice([4]u8, pixels)) |*pixel| std.mem.swap(u8, &pixel[0], &pixel[2]);
    }
    if (unpremultiply) return BgraImage.fromPremultipliedBgra(a, target.width, target.height, pixels);
    return BgraImage.fromBgra(a, target.width, target.height, pixels);
}

const Page = struct {
    const frames = 2048;
    timestamps: c.WGPUQuerySet = null,
    statistics: c.WGPUQuerySet = null,
    used: u32 = 0,

    fn init(ctx: *Context, time: bool) !Page {
        var generation = ctx.errors.currentGeneration();
        var result = Page{};
        errdefer result.deinit(ctx);
        if (time) {
            result.timestamps = ctx.api.native.?.deviceCreateQuerySet(ctx.device, &.{ .type = c.WGPUQueryType_Timestamp, .count = frames * 2 }) orelse return error.QueryCreationFailed;
            try ctx.check(&generation);
        }
        if (ctx.statistics) {
            const names = [_]c.WGPUPipelineStatisticName{ c.WGPUPipelineStatisticName_VertexShaderInvocations, c.WGPUPipelineStatisticName_FragmentShaderInvocations };
            var extras = c.WGPUQuerySetDescriptorExtras{ .chain = .{ .sType = c.WGPUSType_QuerySetDescriptorExtras }, .pipelineStatisticCount = names.len, .pipelineStatistics = &names };
            result.statistics = ctx.api.native.?.deviceCreateQuerySet(ctx.device, &.{ .nextInChain = &extras.chain, .type = c.WGPUNativeQueryType_PipelineStatistics, .count = frames }) orelse return error.QueryCreationFailed;
            try ctx.check(&generation);
        }
        return result;
    }
    fn deinit(self: *Page, ctx: *Context) void {
        if (self.timestamps != null) ctx.api.native.?.querySetRelease(self.timestamps);
        if (self.statistics != null) ctx.api.native.?.querySetRelease(self.statistics);
        self.* = undefined;
    }

    fn read(self: Page, ctx: *Context, period: f64, times: []std.Io.Duration, vertex: []u64, fragment: []u64, index: usize) !void {
        if (self.used == 0) return;
        const g = &ctx.api;
        const block = std.mem.alignForward(usize, @as(usize, self.used) * 16, 256);
        const size = if (self.statistics != null and self.timestamps != null) block * 2 else block;
        const offset = if (self.timestamps != null) block else 0;
        const resolved = try resources.buffer(ctx, "gpui_resolve", size, c.WGPUBufferUsage_QueryResolve | c.WGPUBufferUsage_CopySrc);
        defer g.bufferRelease(resolved);
        const staging = try resources.buffer(ctx, "gpui_staging", size, c.WGPUBufferUsage_CopyDst | c.WGPUBufferUsage_MapRead);
        defer g.bufferRelease(staging);
        var generation = ctx.errors.currentGeneration();
        const encoder = g.deviceCreateCommandEncoder(ctx.device, null) orelse return error.CommandCreationFailed;
        defer g.commandEncoderRelease(encoder);
        if (self.timestamps != null) g.native.?.commandEncoderResolveQuerySet(encoder, self.timestamps, 0, self.used * 2, resolved, 0);
        if (self.statistics != null) g.native.?.commandEncoderResolveQuerySet(encoder, self.statistics, 0, self.used, resolved, offset);
        g.native.?.commandEncoderCopyBufferToBuffer(encoder, resolved, 0, staging, 0, size);
        try submit(ctx, encoder, &generation);
        const bytes = try map(ctx, staging, size);
        defer g.native.?.bufferUnmap(staging);
        for (0..self.used) |i| {
            if (self.timestamps != null) {
                const start = std.mem.readInt(u64, bytes[i * 16 ..][0..8], .little);
                const end = std.mem.readInt(u64, bytes[i * 16 + 8 ..][0..8], .little);
                const nanos = @as(f64, @floatFromInt(end -| start)) * period;
                times[index + i] = .fromNanoseconds(@intFromFloat(nanos));
            }
            if (self.statistics != null) {
                vertex[index + i] = std.mem.readInt(u64, bytes[offset + i * 16 ..][0..8], .little);
                fragment[index + i] = std.mem.readInt(u64, bytes[offset + i * 16 + 8 ..][0..8], .little);
            }
        }
    }
};

pub const Queries = struct {
    page: *Page,
    pub fn writes(self: Queries) ?c.WGPUPassTimestampWrites {
        if (self.page.timestamps == null) return null;
        return .{ .querySet = self.page.timestamps, .beginningOfPassWriteIndex = self.page.used * 2, .endOfPassWriteIndex = self.page.used * 2 + 1 };
    }
    pub fn begin(self: Queries, ctx: *Context, pass: c.WGPURenderPassEncoder) void {
        if (self.page.statistics != null) ctx.api.native.?.renderPassEncoderBeginPipelineStatisticsQuery(pass, self.page.statistics, self.page.used);
    }
    pub fn end(self: Queries, ctx: *Context, pass: c.WGPURenderPassEncoder) void {
        if (self.page.statistics != null) ctx.api.native.?.renderPassEncoderEndPipelineStatisticsQuery(pass);
    }
    pub fn commit(self: Queries) void {
        self.page.used += 1;
    }
};

pub const Profiler = struct {
    pages: std.ArrayList(Page) = .empty,
    period: f64,
    enabled: bool,

    pub fn init(ctx: *Context) Profiler {
        const nanos: f64 = if (ctx.timestamps) ctx.api.native.?.queueGetTimestampPeriod(ctx.queue) else 0;
        const period = if (nanos > 0 and std.math.isFinite(nanos)) nanos else 0;
        return .{ .period = period, .enabled = period > 0 or ctx.statistics };
    }
    pub fn deinit(self: *Profiler, a: Allocator, ctx: *Context) void {
        for (self.pages.items) |*p| p.deinit(ctx);
        self.pages.deinit(a);
        self.* = undefined;
    }
    pub fn reserve(self: *Profiler, a: Allocator, ctx: *Context) !?Queries {
        if (!self.enabled) return null;
        if (self.pages.items.len == 0 or self.pages.getLast().used == Page.frames) {
            try self.pages.ensureUnusedCapacity(a, 1);
            self.pages.appendAssumeCapacity(try Page.init(ctx, self.period > 0));
        }
        return .{ .page = &self.pages.items[self.pages.items.len - 1] };
    }
    pub fn take(self: *Profiler, a: Allocator, ctx: *Context) !GpuStats {
        if (!self.enabled) return error.GpuStatsUnsupported;
        var count: usize = 0;
        for (self.pages.items) |p| count += p.used;
        const times = try a.alloc(std.Io.Duration, if (self.period > 0) count else 0);
        errdefer a.free(times);
        const vertex = try a.alloc(u64, if (ctx.statistics) count else 0);
        errdefer a.free(vertex);
        const fragment = try a.alloc(u64, vertex.len);
        errdefer a.free(fragment);
        var index: usize = 0;
        for (self.pages.items) |p| {
            try p.read(ctx, self.period, times, vertex, fragment, index);
            index += p.used;
        }
        for (self.pages.items) |*p| p.deinit(ctx);
        self.pages.clearRetainingCapacity();
        return .{ .frame_times = times, .vertex_shader_invocations = vertex, .fragment_shader_invocations = fragment };
    }
};

test "wgpu invalid command buffers never submit and failed query pages can be retried" {
    const t = std.testing;
    const Mock = struct {
        const Self = @This();
        ctx: *Context,
        failure: enum { finish, queue, timestamps, statistics, none },
        finished: usize = 0,
        submitted: usize = 0,
        commands_released: usize = 0,
        queries_released: usize = 0,

        fn owner(handle: anytype) *Self {
            return @ptrCast(@alignCast(handle.?));
        }
        fn finish(handle: c.WGPUCommandEncoder, _: [*c]const c.WGPUCommandBufferDescriptor) callconv(.c) c.WGPUCommandBuffer {
            const self = owner(handle);
            self.finished += 1;
            if (self.failure == .finish) self.ctx.errors.record("invalid command buffer");
            return @ptrCast(self);
        }
        fn queue(handle: c.WGPUQueue, _: usize, _: [*c]const c.WGPUCommandBuffer) callconv(.c) void {
            const self = owner(handle);
            self.submitted += 1;
            if (self.failure == .queue) self.ctx.errors.record("queue rejected commands");
        }
        fn releaseCommand(handle: c.WGPUCommandBuffer) callconv(.c) void {
            owner(handle).commands_released += 1;
        }
        fn query(handle: c.WGPUDevice, desc: [*c]const c.WGPUQuerySetDescriptor) callconv(.c) c.WGPUQuerySet {
            const self = owner(handle);
            const time = desc.*.type == c.WGPUQueryType_Timestamp;
            if ((time and self.failure == .timestamps) or (!time and self.failure == .statistics)) self.ctx.errors.record("invalid query set");
            return @ptrCast(self);
        }
        fn releaseQuery(handle: c.WGPUQuerySet) callconv(.c) void {
            owner(handle).queries_released += 1;
        }
    };
    var ctx = Context{ .allocator = t.allocator, .api = undefined, .statistics = true };
    var mock = Mock{ .ctx = &ctx, .failure = .finish };
    ctx.device = @ptrCast(&mock);
    ctx.queue = @ptrCast(&mock);
    ctx.api.commandEncoderFinish = &Mock.finish;
    ctx.api.commandBufferRelease = &Mock.releaseCommand;
    ctx.api.queueSubmit = &Mock.queue;
    var native: @import("api.zig").Api.Native = undefined;
    native.deviceCreateQuerySet = &Mock.query;
    native.querySetRelease = &Mock.releaseQuery;
    ctx.api.native = native;

    var generation = ctx.errors.currentGeneration();
    const encoder: c.WGPUCommandEncoder = @ptrCast(&mock);
    ctx.errors.record("invalid encoder");
    try t.expectError(error.WebGpuError, submit(&ctx, encoder, &generation));
    try t.expectEqual(0, mock.finished);
    try t.expectError(error.WebGpuError, submit(&ctx, encoder, &generation));
    try t.expectEqual(1, mock.commands_released);
    try t.expectEqual(0, mock.submitted);
    mock.failure = .queue;
    try t.expectError(error.WebGpuError, submit(&ctx, encoder, &generation));
    try t.expectEqual(2, mock.commands_released);
    try t.expectEqual(1, mock.submitted);
    mock.failure = .none;
    try submit(&ctx, encoder, &generation);
    try t.expectEqual(3, mock.commands_released);
    try t.expectEqual(2, mock.submitted);

    {
        var profiler = Profiler{ .period = 1, .enabled = true };
        defer profiler.deinit(t.allocator, &ctx);
        mock.failure = .timestamps;
        try t.expectError(error.WebGpuError, profiler.reserve(t.allocator, &ctx));
        try t.expectEqual(1, mock.queries_released);
        mock.failure = .statistics;
        try t.expectError(error.WebGpuError, profiler.reserve(t.allocator, &ctx));
        try t.expectEqual(3, mock.queries_released);
        try t.expectEqual(0, profiler.pages.items.len);
        mock.failure = .none;
        const queries = (try profiler.reserve(t.allocator, &ctx)).?;
        try t.expectEqual(1, profiler.pages.items.len);
        try t.expectEqual(0, queries.page.used);
    }
    try t.expectEqual(5, mock.queries_released);
}
