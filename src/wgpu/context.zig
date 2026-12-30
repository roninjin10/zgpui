//! Adapter selection, device ownership and shared device diagnostics.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const c = api.c;
const Allocator = std.mem.Allocator;
const GpuSpecs = @import("../platform.zig").GpuSpecs;

pub const DeviceErrorState = struct {
    pub const Message = struct {
        storage: [4096]u8 = undefined,
        len: usize = 0,
        pub fn bytes(self: *const Message) []const u8 {
            return self.storage[0..self.len];
        }
    };

    lock: std.atomic.Mutex = .unlocked,
    generation: std.atomic.Value(if (api.is_wasm) u32 else u64) = .init(0),
    lost: std.atomic.Value(bool) = .init(false),
    message: Message = .{},

    pub fn currentGeneration(self: *const DeviceErrorState) u64 {
        return self.generation.load(.acquire);
    }
    pub fn deviceLost(self: *const DeviceErrorState) bool {
        return self.lost.load(.acquire);
    }
    /// Safe in spontaneous driver callbacks. Does not allocate, call into the
    /// device, or require the renderer to be alive.
    pub fn record(self: *DeviceErrorState, text: []const u8) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        self.message.len = @min(text.len, self.message.storage.len);
        @memcpy(self.message.storage[0..self.message.len], text[0..self.message.len]);
        _ = self.generation.fetchAdd(1, .release);
    }
    pub fn markLost(self: *DeviceErrorState, text: []const u8) void {
        self.record(text);
        self.lost.store(true, .release);
    }
    pub fn observeError(self: *DeviceErrorState, generation: *u64) ?Message {
        if (generation.* == self.currentGeneration()) return null;
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        generation.* = self.currentGeneration();
        return self.message;
    }

    fn onLost(_: [*c]const c.WGPUDevice, reason: c.WGPUDeviceLostReason, text: c.WGPUStringView, ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        if (reason == c.WGPUDeviceLostReason_Destroyed or reason == c.WGPUDeviceLostReason_CallbackCancelled or reason == c.WGPUDeviceLostReason_FailedCreation) return;
        const state: *DeviceErrorState = @ptrCast(@alignCast(ptr.?));
        state.markLost(api.bytes(text));
    }
    fn onError(_: [*c]const c.WGPUDevice, kind: c.WGPUErrorType, text: c.WGPUStringView, ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const state: *DeviceErrorState = @ptrCast(@alignCast(ptr.?));
        if (kind != c.WGPUErrorType_NoError) state.record(api.bytes(text));
    }
};

pub const NativeSurface = union(enum) {
    xlib: struct { display: *anyopaque, window: u64, screen: c_int = 0 },
    xcb: struct { connection: *anyopaque, window: u32, screen: c_int = 0 },
    wayland: struct { display: *anyopaque, surface: *anyopaque },
    metal_layer: *anyopaque,
    hwnd: struct { hinstance: *anyopaque, hwnd: *anyopaque },
    android: *anyopaque,

    fn displayHandle(self: NativeSurface) c.WGPUNativeDisplayHandle {
        return switch (self) {
            .xlib => |v| .{ .type = c.WGPUNativeDisplayHandleType_Xlib, .data = .{ .xlib = .{ .display = v.display, .screen = v.screen } } },
            .xcb => |v| .{ .type = c.WGPUNativeDisplayHandleType_Xcb, .data = .{ .xcb = .{ .connection = v.connection, .screen = v.screen } } },
            .wayland => |v| .{ .type = c.WGPUNativeDisplayHandleType_Wayland, .data = .{ .wayland = .{ .display = v.display } } },
            else => .{},
        };
    }
};

pub const CompositorGpuHint = struct { vendor_id: u32, device_id: u32 };
pub const Options = struct {
    library_path: []const u8 = api.default_library,
    device_id: ?u32 = null,
    compositor_gpu: ?CompositorGpuHint = null,
    reject_software: bool = false,
    backends: c.WGPUInstanceBackend = c.WGPUInstanceBackend_All,
    force_texture_instances: bool = false,
    disable_dual_source: bool = false,
    /// Borrowed during creation. Contains the reason each adapter failed.
    diagnostics: ?*std.ArrayList(u8) = null,
};

pub fn parsePciId(text: []const u8) !u32 {
    var id = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (std.mem.startsWith(u8, id, "0x") or std.mem.startsWith(u8, id, "0X")) id = id[2..];
    if (id.len != 4) return error.InvalidPciId;
    for (id) |digit| if (!std.ascii.isHex(digit)) return error.InvalidPciId;
    return std.fmt.parseInt(u32, id, 16);
}
pub fn mesaVersion(driver: []const u8) ?[3]u32 {
    if (!std.mem.startsWith(u8, driver, "Mesa ")) return null;
    var end: usize = 5;
    while (end < driver.len and (std.ascii.isDigit(driver[end]) or driver[end] == '.')) end += 1;
    var it = std.mem.splitScalar(u8, driver[5..end], '.');
    var result: [3]u32 = undefined;
    for (&result) |*part| part.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    return result;
}

fn backendName(backend: c.WGPUBackendType) []const u8 {
    return switch (backend) {
        c.WGPUBackendType_Vulkan => "Vulkan",
        c.WGPUBackendType_OpenGL => "OpenGL",
        c.WGPUBackendType_OpenGLES => "OpenGL ES",
        c.WGPUBackendType_Metal => "Metal",
        c.WGPUBackendType_D3D12 => "DX12",
        c.WGPUBackendType_D3D11 => "DX11",
        else => "WebGPU",
    };
}

const Candidate = struct {
    adapter: c.WGPUAdapter,
    info: c.WGPUAdapterInfo,
    rank: u8,

    fn priority(info: c.WGPUAdapterInfo, opts: Options, windowed: bool) u8 {
        const known = info.deviceID != 0;
        const user = known and opts.device_id == info.deviceID;
        const compositor = known and if (opts.compositor_gpu) |hint| hint.vendor_id == info.vendorID and hint.device_id == info.deviceID else false;
        const kind: u8 = switch (info.adapterType) {
            c.WGPUAdapterType_DiscreteGPU => 0,
            c.WGPUAdapterType_IntegratedGPU => 1,
            c.WGPUAdapterType_CPU => 4,
            else => 2,
        };
        const secondary: u8 = switch (info.backendType) {
            c.WGPUBackendType_Metal, c.WGPUBackendType_Vulkan, c.WGPUBackendType_D3D12 => 0,
            else => 1,
        };
        var old = false;
        if (windowed and info.backendType == c.WGPUBackendType_Vulkan and (std.mem.eql(u8, api.bytes(info.vendor), "llvmpipe") or std.mem.indexOf(u8, api.bytes(info.device), "llvmpipe") != null)) {
            if (mesaVersion(api.bytes(info.description))) |v| old = std.mem.order(u32, &v, &.{ 24, 0, 2 }) == .lt;
        }
        return (@as(u8, @intFromBool(old)) << 6) | (@as(u8, @intFromBool(!user)) << 5) | (@as(u8, @intFromBool(!compositor)) << 4) | (kind << 1) | secondary;
    }

    fn lessThan(_: void, l: Candidate, r: Candidate) bool {
        return l.rank < r.rank;
    }
};

// The native C ABI has no adapter texture-format feature query. Test
// the same two usages as the atlas before committing to an adapter. Scope
// expected validation failures so they never reach a later frame.
const AtlasProbe = struct {
    ctx: *WgpuContext,
    device: c.WGPUDevice,

    const Result = struct {
        ready: std.atomic.Value(bool) = .init(false),
        status: c.WGPUPopErrorScopeStatus = undefined,
        kind: c.WGPUErrorType = undefined,

        fn complete(status: c.WGPUPopErrorScopeStatus, kind: c.WGPUErrorType, _: c.WGPUStringView, raw: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const result: *Result = @ptrCast(@alignCast(raw.?));
            result.status = status;
            result.kind = kind;
            result.ready.store(true, .release);
        }
    };

    fn supports(self: AtlasProbe, format: c.WGPUTextureFormat) !bool {
        const g = &self.ctx.api;
        const native = &g.native.?;
        var generation = self.ctx.errors.currentGeneration();
        var result = Result{};
        native.devicePushErrorScope(self.device, c.WGPUErrorFilter_Validation);
        const texture = g.deviceCreateTexture(self.device, &.{
            .label = api.string("gpui atlas format probe"),
            .usage = c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = 1, .height = 1, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        defer if (texture != null) g.textureRelease(texture);
        _ = native.devicePopErrorScope(self.device, .{
            .mode = c.WGPUCallbackMode_AllowSpontaneous,
            .callback = Result.complete,
            .userdata1 = &result,
        });
        while (!result.ready.load(.acquire)) native.instanceProcessEvents(self.ctx.instance);
        try self.ctx.check(&generation);
        if (result.status != c.WGPUPopErrorScopeStatus_Success) return error.AtlasProbeFailed;
        return switch (result.kind) {
            c.WGPUErrorType_Validation => false,
            c.WGPUErrorType_NoError => if (texture == null) error.TextureCreationFailed else true,
            else => error.AtlasProbeFailed,
        };
    }
};

fn chooseAtlasFormat(probe: anytype) !c.WGPUTextureFormat {
    for ([_]c.WGPUTextureFormat{ c.WGPUTextureFormat_BGRA8Unorm, c.WGPUTextureFormat_RGBA8Unorm }) |format| {
        if (try probe.supports(format)) return format;
    }
    return error.UnsupportedAtlasFormat;
}

const DeviceRequest = struct {
    device: c.WGPUDevice = null,
    ready: std.atomic.Value(bool) = .init(false),
    errors: *DeviceErrorState,
    fn complete(status: c.WGPURequestDeviceStatus, device: c.WGPUDevice, message: c.WGPUStringView, ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const request: *DeviceRequest = @ptrCast(@alignCast(ptr.?));
        if (status == c.WGPURequestDeviceStatus_Success) request.device = device else request.errors.record(api.bytes(message));
        request.ready.store(true, .release);
    }
};

pub const PreparedWebGraphics = struct {
    /// The host completes requestAdapter/requestDevice asynchronously. Their
    /// handles and all other imported resources must share this C ABI table.
    api: api.Api,
    instance: c.WGPUInstance,
    adapter: c.WGPUAdapter,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,
    surface: c.WGPUSurface = null,
    texture_instances: bool = false,
    rgba_atlas: bool = false,
    transient_attachments: bool = false,
};

pub const CreatedSurface = struct {
    context: *WgpuContext,
    surface: c.WGPUSurface,
    pub fn deinit(self: *CreatedSurface) void {
        self.context.api.surfaceRelease(self.surface);
        self.context.release();
        self.* = undefined;
    }
};

// Device lifetime pins the worker and library. A worker cannot release the
// last device reference from a spontaneous driver callback. Poll with bounded
// backoff while GPU work still references retired pages, even in an idle app.
const Reclaimer = struct {
    const threaded = builtin.link_libc and !builtin.single_threaded and (builtin.os.tag == .linux or builtin.os.tag == .freebsd or builtin.os.tag == .macos);
    const State = enum(u8) { idle, pending, polling, stopped };
    state: std.atomic.Value(State) = .init(.idle),
    lock: std.atomic.Mutex = .unlocked,
    thread: if (threaded) ?std.Thread else void = if (threaded) null else {},

    fn worker(ctx: *WgpuContext) void {
        const self = &ctx.reclaimer;
        var delay: u32 = 16;
        while (!ctx.deviceLost()) {
            const previous = self.state.cmpxchgStrong(.pending, .polling, .acq_rel, .acquire);
            if (previous == .stopped) return;
            if (previous == null) delay = 16;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = @intCast(delay * std.time.ns_per_ms) }, null);
            if (self.state.load(.acquire) == .stopped or ctx.deviceLost()) return;
            if (ctx.api.native.?.devicePoll(ctx.device, 0, null) != 0 and self.state.cmpxchgStrong(.polling, .idle, .acq_rel, .acquire) == null) return;
            delay = @min(delay * 2, 250);
        }
    }
    fn schedule(self: *Reclaimer, ctx: *WgpuContext) void {
        const n = ctx.api.native orelse return;
        if (ctx.deviceLost() or n.devicePoll(ctx.device, 0, null) != 0 or !threaded) return;
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        if (self.state.swap(.pending, .acq_rel) != .idle) return;
        if (self.thread) |thread| thread.join();
        self.thread = std.Thread.spawn(.{}, worker, .{ctx}) catch {
            self.state.store(.idle, .release);
            return;
        };
    }
    fn stop(self: *Reclaimer) void {
        if (!threaded) return;
        self.state.store(.stopped, .release);
        if (self.thread) |thread| thread.join();
    }
};

pub const WgpuContext = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    api: api.Api,
    library: ?api.Library = null,
    instance: c.WGPUInstance = null,
    adapter: c.WGPUAdapter = null,
    device: c.WGPUDevice = null,
    queue: c.WGPUQueue = null,
    limits: c.WGPULimits = .{},
    backend: c.WGPUBackendType = c.WGPUBackendType_Undefined,
    texture_instances: bool = false,
    dual_source: bool = false,
    // The pinned native API exposes the header bit but rejects it when
    // decoding usage flags. Browser hosts negotiate support at runtime.
    transient_attachments: bool = false,
    color_texture_format: c.WGPUTextureFormat = c.WGPUTextureFormat_BGRA8Unorm,
    timestamps: bool = false,
    statistics: bool = false,
    errors: DeviceErrorState = .{},
    reclaimer: Reclaimer = .{},

    pub fn retain(self: *WgpuContext) *WgpuContext {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *WgpuContext) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.reclaimer.stop();
        const g = &self.api;
        if (self.device != null and !self.deviceLost()) self.poll(true);
        if (self.queue != null) g.queueRelease(self.queue);
        if (self.device != null) g.deviceRelease(self.device);
        if (self.adapter != null) g.adapterRelease(self.adapter);
        if (self.instance != null) g.instanceRelease(self.instance);
        if (!api.is_wasm) if (self.library) |*lib| lib.close();
        self.allocator.destroy(self);
    }

    pub fn create(a: Allocator, opts: Options) !*WgpuContext {
        return (try initNative(a, opts, null)).context;
    }

    /// The display and window must outlive the returned surface. Pass the
    /// display here so native GL can choose the appropriate EGL platform.
    pub fn createWithSurface(a: Allocator, opts: Options, source: NativeSurface) !CreatedSurface {
        return initNative(a, opts, source);
    }

    fn initNative(a: Allocator, opts: Options, source: ?NativeSurface) !CreatedSurface {
        if (api.is_wasm) return error.NativeLibraryUnavailable;
        const self = try a.create(WgpuContext);
        {
            errdefer a.destroy(self);
            if (@import("../linux_platform/unix.zig").desktop and (!builtin.link_libc or ((builtin.abi == .musl or builtin.os.tag == .freebsd) and builtin.link_mode == .static))) return error.DynamicLibcRequired;
            if (std.mem.indexOfScalar(u8, opts.library_path, 0) != null) return error.InvalidLibraryPath;
            var lib = try api.Library.open(opts.library_path);
            errdefer lib.close();
            self.* = .{ .allocator = a, .api = try api.Api.load(&lib), .library = lib };
        }
        errdefer self.release();
        const n = self.api.native.?;
        var extras = c.WGPUInstanceExtras{ .chain = .{ .sType = c.WGPUSType_InstanceExtras }, .backends = opts.backends, .flags = c.WGPUInstanceFlag_Default, .displayHandle = if (source) |s| s.displayHandle() else .{} };
        self.instance = n.createInstance(&.{ .nextInChain = &extras.chain }) orelse return error.InstanceCreationFailed;
        const surface = if (source) |s| try self.createSurface(s) else null;
        errdefer if (surface != null) self.api.surfaceRelease(surface);
        var selection = opts;
        if (builtin.link_libc and opts.device_id == null) {
            if (std.c.getenv("GPUI_DEVICE_ID")) |id| selection.device_id = parsePciId(std.mem.span(id)) catch null;
        }
        try self.selectAdapter(selection, surface);
        return .{ .context = self, .surface = surface };
    }

    /// Takes ownership of instance, adapter, device and queue only on success.
    /// The host hands the surface to the renderer separately.
    pub fn fromWeb(a: Allocator, prepared: PreparedWebGraphics) !*WgpuContext {
        if (prepared.device == null or prepared.adapter == null or prepared.queue == null) return error.InvalidWebGraphics;
        const self = try a.create(WgpuContext);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .api = prepared.api, .instance = prepared.instance, .adapter = prepared.adapter, .device = prepared.device, .queue = prepared.queue, .backend = c.WGPUBackendType_WebGPU };
        if (self.api.deviceGetLimits(self.device, &self.limits) != c.WGPUStatus_Success) return error.DeviceLimitsUnavailable;
        self.texture_instances = prepared.texture_instances or self.limits.maxStorageBuffersPerShaderStage < 3;
        self.dual_source = self.api.deviceHasFeature(self.device, c.WGPUFeatureName_DualSourceBlending) != 0;
        self.transient_attachments = prepared.transient_attachments;
        if (prepared.rgba_atlas) self.color_texture_format = c.WGPUTextureFormat_RGBA8Unorm;
        return self;
    }

    pub fn createSurface(self: *WgpuContext, source: NativeSurface) !c.WGPUSurface {
        switch (source) {
            .xlib => |s| if (s.window == 0) return error.InvalidWindowHandle,
            .xcb => |s| if (s.window == 0) return error.InvalidWindowHandle,
            else => {},
        }
        return switch (source) {
            .xlib => |s| self.makeSurface(c.WGPUSurfaceSourceXlibWindow{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceXlibWindow }, .display = s.display, .window = s.window }),
            .xcb => |s| self.makeSurface(c.WGPUSurfaceSourceXCBWindow{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceXCBWindow }, .connection = s.connection, .window = s.window }),
            .wayland => |s| self.makeSurface(c.WGPUSurfaceSourceWaylandSurface{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceWaylandSurface }, .display = s.display, .surface = s.surface }),
            .metal_layer => |v| self.makeSurface(c.WGPUSurfaceSourceMetalLayer{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceMetalLayer }, .layer = v }),
            .hwnd => |s| self.makeSurface(c.WGPUSurfaceSourceWindowsHWND{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceWindowsHWND }, .hinstance = s.hinstance, .hwnd = s.hwnd }),
            .android => |v| self.makeSurface(c.WGPUSurfaceSourceAndroidNativeWindow{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceAndroidNativeWindow }, .window = v }),
        };
    }
    fn makeSurface(self: *WgpuContext, descriptor: anytype) !c.WGPUSurface {
        const n = self.api.native orelse return error.NativeSurfaceUnavailable;
        return n.instanceCreateSurface(self.instance, &.{ .nextInChain = @constCast(&descriptor.chain) }) orelse error.SurfaceCreationFailed;
    }

    pub fn checkCompatibleWithSurface(self: *WgpuContext, surface: c.WGPUSurface) !void {
        try self.checkAdapterSurface(self.adapter, surface);
    }

    fn checkAdapterSurface(self: *WgpuContext, adapter: c.WGPUAdapter, surface: c.WGPUSurface) !void {
        var caps: c.WGPUSurfaceCapabilities = .{};
        if (self.api.surfaceGetCapabilities(surface, adapter, &caps) != c.WGPUStatus_Success) return error.IncompatibleSurface;
        defer self.api.surfaceCapabilitiesFreeMembers(caps);
        if (caps.usages & c.WGPUTextureUsage_RenderAttachment == 0 or caps.formatCount == 0 or caps.alphaModeCount == 0 or caps.presentModeCount == 0) return error.IncompatibleSurface;
    }

    fn selectAdapter(self: *WgpuContext, opts: Options, surface: c.WGPUSurface) !void {
        const a = self.allocator;
        const enumerate = self.api.native.?.instanceEnumerateAdapters;
        const options = c.WGPUInstanceEnumerateAdapterOptions{ .backends = opts.backends };
        const count = enumerate(self.instance, &options, null);
        if (count == 0) {
            if (opts.diagnostics) |d| try d.appendSlice(a, "No adapters available for requested WebGPU backends.\n");
            return error.NoGpuAdapters;
        }
        const adapters = try a.alloc(c.WGPUAdapter, count);
        defer a.free(adapters);
        const written = enumerate(self.instance, &options, adapters.ptr);
        defer for (adapters[0..written]) |adapter| if (adapter != self.adapter) self.api.adapterRelease(adapter);
        const storage = try a.alloc(Candidate, written);
        defer a.free(storage);
        var len: usize = 0;
        defer for (storage[0..len]) |item| self.api.adapterInfoFreeMembers(item.info);
        for (adapters[0..written]) |adapter| {
            var info: c.WGPUAdapterInfo = .{};
            if (self.api.adapterGetInfo(adapter, &info) != c.WGPUStatus_Success) continue;
            var rank = Candidate.priority(info, opts, surface != null);
            // Older Mesa software Vulkan fails to present into transparent
            // Wayland surfaces. Opaque surfaces are unaffected.
            if (rank & 64 != 0) {
                var caps: c.WGPUSurfaceCapabilities = .{};
                if (self.api.surfaceGetCapabilities(surface, adapter, &caps) == c.WGPUStatus_Success) {
                    defer self.api.surfaceCapabilitiesFreeMembers(caps);
                    if (caps.alphaModeCount != 0 and std.mem.indexOfScalar(u32, caps.alphaModes[0..caps.alphaModeCount], c.WGPUCompositeAlphaMode_Opaque) != null) rank &= ~@as(u8, 64);
                }
            }
            storage[len] = .{ .adapter = adapter, .info = info, .rank = rank };
            len += 1;
        }
        std.mem.sort(Candidate, storage[0..len], {}, Candidate.lessThan);
        for (storage[0..len]) |candidate| {
            self.tryAdapter(candidate, opts, surface) catch |err| {
                if (opts.diagnostics) |d| try d.print(a, "{s} ({s}): {s}\n", .{ api.bytes(candidate.info.device), backendName(candidate.info.backendType), @errorName(err) });
                continue;
            };
            return;
        }
        return error.NoUsableAdapter;
    }

    fn tryAdapter(self: *WgpuContext, candidate: Candidate, opts: Options, surface: c.WGPUSurface) !void {
        const adapter = candidate.adapter;
        const info = candidate.info;
        if (opts.reject_software and info.adapterType == c.WGPUAdapterType_CPU) return error.SoftwareRendererRejected;
        if (surface != null) try self.checkAdapterSurface(adapter, surface);
        const g = &self.api;
        var limits: c.WGPULimits = .{};
        if (g.native.?.adapterGetLimits(adapter, &limits) != c.WGPUStatus_Success) return error.AdapterLimitsUnavailable;
        var features: [3]c.WGPUFeatureName = undefined;
        var n: usize = 0;
        for ([_]c.WGPUFeatureName{ c.WGPUFeatureName_DualSourceBlending, c.WGPUFeatureName_TimestampQuery, c.WGPUNativeFeature_PipelineStatisticsQuery }) |feature| {
            if (opts.disable_dual_source and feature == c.WGPUFeatureName_DualSourceBlending) continue;
            if (g.native.?.adapterHasFeature(adapter, feature) != 0) {
                features[n] = feature;
                n += 1;
            }
        }
        var request = DeviceRequest{ .errors = &self.errors };
        _ = g.native.?.adapterRequestDevice(adapter, &.{
            .label = api.string("gpui_device"),
            .requiredFeatures = &features,
            .requiredFeatureCount = n,
            .requiredLimits = &limits,
            .deviceLostCallbackInfo = .{ .mode = c.WGPUCallbackMode_AllowSpontaneous, .callback = &DeviceErrorState.onLost, .userdata1 = &self.errors },
            .uncapturedErrorCallbackInfo = .{ .callback = &DeviceErrorState.onError, .userdata1 = &self.errors },
        }, .{ .mode = c.WGPUCallbackMode_AllowSpontaneous, .callback = &DeviceRequest.complete, .userdata1 = &request });
        while (!request.ready.load(.acquire)) g.native.?.instanceProcessEvents(self.instance);
        const device = request.device orelse return error.DeviceRequestFailed;
        errdefer g.deviceRelease(device);
        if (g.deviceGetLimits(device, &self.limits) != c.WGPUStatus_Success) return error.DeviceLimitsUnavailable;
        const atlas_format = try chooseAtlasFormat(AtlasProbe{ .ctx = self, .device = device });
        self.queue = g.native.?.deviceGetQueue(device) orelse return error.QueueUnavailable;
        self.device = device;
        self.adapter = adapter;
        self.backend = info.backendType;
        self.dual_source = g.deviceHasFeature(device, c.WGPUFeatureName_DualSourceBlending) != 0;
        self.timestamps = g.deviceHasFeature(device, c.WGPUFeatureName_TimestampQuery) != 0;
        self.statistics = g.deviceHasFeature(device, c.WGPUNativeFeature_PipelineStatisticsQuery) != 0;
        const gl = info.backendType == c.WGPUBackendType_OpenGL or info.backendType == c.WGPUBackendType_OpenGLES;
        self.texture_instances = opts.force_texture_instances or gl or self.limits.maxStorageBuffersPerShaderStage < 3;
        self.color_texture_format = atlas_format;
    }

    pub fn gpuSpecs(self: *WgpuContext, a: Allocator) !?GpuSpecs {
        var info: c.WGPUAdapterInfo = .{};
        if (self.api.adapterGetInfo(self.adapter, &info) != c.WGPUStatus_Success) return null;
        defer self.api.adapterInfoFreeMembers(info);
        const name = try a.dupe(u8, api.bytes(info.device));
        errdefer a.free(name);
        return .{ .allocator = a, .is_software_emulated = info.adapterType == c.WGPUAdapterType_CPU, .device_name = name, .driver_name = backendName(info.backendType), .driver_info = try a.dupe(u8, api.bytes(info.description)) };
    }
    pub fn deviceLost(self: *const WgpuContext) bool {
        return self.errors.deviceLost();
    }
    pub fn supportsTransientAttachments(self: *const WgpuContext) bool {
        return self.transient_attachments;
    }
    pub fn supportsDualSourceBlending(self: *const WgpuContext) bool {
        return self.dual_source;
    }
    pub fn usesTextureInstanceData(self: *const WgpuContext) bool {
        return self.texture_instances;
    }
    pub fn colorTextureFormat(self: *const WgpuContext) c.WGPUTextureFormat {
        return self.color_texture_format;
    }
    pub fn scheduleReclaim(self: *WgpuContext) void {
        self.reclaimer.schedule(self);
    }
    pub fn poll(self: *WgpuContext, wait: bool) void {
        if (self.api.native) |n| _ = n.devicePoll(self.device, @intFromBool(wait), null);
    }

    pub fn check(self: *WgpuContext, generation: *u64) !void {
        if (self.deviceLost()) return error.DeviceLost;
        if (self.errors.observeError(generation)) |message| {
            std.log.warn("WebGPU: {s}", .{message.bytes()});
            return error.WebGpuError;
        }
    }
};

test "wgpu PCI filter, compositor hint and adapter order" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0xcafe), try parsePciId(" 0xCafe\t"));
    try t.expectEqual(@as(u32, 0x1234), try parsePciId("1234"));
    for ([_][]const u8{ "0x", "123", "12345", "_123", "-100", "0x1Z00", "0x00000" }) |bad| try t.expectError(error.InvalidPciId, parsePciId(bad));
    const dedicated = c.WGPUAdapterInfo{ .backendType = c.WGPUBackendType_Vulkan, .adapterType = c.WGPUAdapterType_DiscreteGPU, .deviceID = 3, .vendorID = 1 };
    const integrated = c.WGPUAdapterInfo{ .backendType = c.WGPUBackendType_Vulkan, .adapterType = c.WGPUAdapterType_IntegratedGPU, .deviceID = 2, .vendorID = 1 };
    const gl = c.WGPUAdapterInfo{ .backendType = c.WGPUBackendType_OpenGL, .adapterType = c.WGPUAdapterType_DiscreteGPU };
    var opts = Options{};
    try t.expect(Candidate.priority(dedicated, opts, false) < Candidate.priority(gl, opts, false));
    try t.expect(Candidate.priority(gl, opts, false) < Candidate.priority(integrated, opts, false));
    opts.compositor_gpu = .{ .device_id = 2, .vendor_id = 1 };
    try t.expect(Candidate.priority(dedicated, opts, false) > Candidate.priority(integrated, opts, false));
    opts.device_id = 3;
    try t.expect(Candidate.priority(dedicated, opts, false) < Candidate.priority(integrated, opts, false));
    opts.device_id = 0;
    try t.expect(Candidate.priority(gl, opts, false) > Candidate.priority(integrated, opts, false));
}
test "wgpu Mesa parsing and last resort software Vulkan" {
    const t = std.testing;
    try t.expectEqual([3]u32{ 23, 2, 1 }, mesaVersion("Mesa 23.2.1-1ubuntu3.1 (LLVM 15.0.7)").?);
    for ([_][]const u8{ "", "LLVM 23.2.1", "Mesa 23", "Mesa 23.2.", "Mesa 23.rc1" }) |bad| try t.expect(mesaVersion(bad) == null);
    var info = c.WGPUAdapterInfo{ .adapterType = c.WGPUAdapterType_CPU, .backendType = c.WGPUBackendType_Vulkan, .vendor = api.string("llvmpipe"), .description = api.string("Mesa 24.0.1") };
    const old = Candidate.priority(info, .{}, true);
    try t.expect(Candidate.priority(info, .{}, false) < old);
    info.description = api.string("Mesa 24.0.2");
    try t.expect(Candidate.priority(info, .{}, true) < old);
}
test "wgpu per-window errors coalesce and remain available to other observers" {
    const t = std.testing;
    var errors = DeviceErrorState{};
    var left: u64 = 0;
    var right: u64 = 0;
    try t.expect(errors.observeError(&left) == null);
    errors.record("original");
    const first = errors.observeError(&left).?;
    errors.record("intermediate");
    errors.markLost("latest");
    try t.expect(errors.deviceLost());
    try t.expectEqualStrings("original", first.bytes());
    try t.expectEqualStrings("latest", errors.observeError(&left).?.bytes());
    try t.expectEqualStrings("latest", errors.observeError(&right).?.bytes());
    try t.expect(errors.observeError(&left) == null);
    try t.expectEqual(left, errors.currentGeneration());
}

test "wgpu native color atlas tries BGRA before RGBA and distinguishes unsupported formats from device failures" {
    const Fake = struct {
        bgra: bool = false,
        rgba: bool = false,
        fail: bool = false,
        calls: usize = 0,
        fn supports(self: *@This(), format: c.WGPUTextureFormat) !bool {
            self.calls += 1;
            if (self.fail) return error.DeviceLost;
            return switch (format) {
                c.WGPUTextureFormat_BGRA8Unorm => self.bgra,
                c.WGPUTextureFormat_RGBA8Unorm => self.rgba,
                else => unreachable,
            };
        }
    };
    const t = std.testing;
    var probe = Fake{ .bgra = true, .rgba = true };
    try t.expectEqual(@as(c.WGPUTextureFormat, c.WGPUTextureFormat_BGRA8Unorm), try chooseAtlasFormat(&probe));
    try t.expectEqual(1, probe.calls);
    probe = .{ .rgba = true };
    try t.expectEqual(@as(c.WGPUTextureFormat, c.WGPUTextureFormat_RGBA8Unorm), try chooseAtlasFormat(&probe));
    try t.expectEqual(2, probe.calls);
    probe = .{};
    try t.expectError(error.UnsupportedAtlasFormat, chooseAtlasFormat(&probe));
    try t.expectEqual(2, probe.calls);
    probe = .{ .fail = true };
    try t.expectError(error.DeviceLost, chooseAtlasFormat(&probe));
    try t.expectEqual(1, probe.calls);
}
