//! Dynamic native dispatch and WebGPU C ABI imports. Loading the module itself
//! needs neither a GPU nor a runtime.
const std = @import("std");
const builtin = @import("builtin");
pub const c = @import("abi.zig");

pub const is_wasm = builtin.cpu.arch.isWasm();
pub const Library = if (is_wasm) void else if (builtin.os.tag == .windows) WinLibrary else std.DynLib;

// std.DynLib in Zig 0.17.1 does not yet implement Windows.
const WinLibrary = struct {
    const win = std.os.windows;
    const search_default_dirs = 0x1000;
    module: win.HMODULE,

    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) i32;

    pub fn open(path: []const u8) !WinLibrary {
        var wide: [win.PATH_MAX_WIDE + 1]u16 = undefined;
        const len = try win.wtf8ToWtf16Le(wide[0..win.PATH_MAX_WIDE], path);
        wide[len] = 0;
        const module = LoadLibraryExW(wide[0..len :0].ptr, null, search_default_dirs) orelse return error.FileNotFound;
        return .{ .module = module };
    }
    pub fn close(self: *WinLibrary) void {
        _ = FreeLibrary(self.module);
        self.* = undefined;
    }
    fn lookup(self: *WinLibrary, comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.module, name.ptr) orelse return null));
    }
};
pub const default_library = switch (builtin.os.tag) {
    .macos => "libwgpu_native.dylib",
    .windows => "wgpu_native.dll",
    else => "libwgpu_native.so",
};

pub fn string(s: []const u8) c.WGPUStringView {
    return .{ .data = s.ptr, .length = s.len };
}
pub fn bytes(s: c.WGPUStringView) []const u8 {
    if (s.data == null) return &.{};
    if (s.length == std.math.maxInt(usize)) return std.mem.span(s.data);
    return s.data[0..s.length];
}

pub const Api = struct {
    instanceRelease: *const @TypeOf(c.wgpuInstanceRelease),
    adapterRelease: *const @TypeOf(c.wgpuAdapterRelease),
    adapterGetInfo: *const @TypeOf(c.wgpuAdapterGetInfo),
    adapterInfoFreeMembers: *const @TypeOf(c.wgpuAdapterInfoFreeMembers),
    deviceGetLimits: *const @TypeOf(c.wgpuDeviceGetLimits),
    deviceHasFeature: *const @TypeOf(c.wgpuDeviceHasFeature),
    deviceRelease: *const @TypeOf(c.wgpuDeviceRelease),
    queueRelease: *const @TypeOf(c.wgpuQueueRelease),
    deviceCreateBuffer: *const @TypeOf(c.wgpuDeviceCreateBuffer),
    bufferRelease: *const @TypeOf(c.wgpuBufferRelease),
    deviceCreateTexture: *const @TypeOf(c.wgpuDeviceCreateTexture),
    textureCreateView: *const @TypeOf(c.wgpuTextureCreateView),
    textureViewRelease: *const @TypeOf(c.wgpuTextureViewRelease),
    textureRelease: *const @TypeOf(c.wgpuTextureRelease),
    deviceCreateSampler: *const @TypeOf(c.wgpuDeviceCreateSampler),
    samplerRelease: *const @TypeOf(c.wgpuSamplerRelease),
    deviceCreateShaderModule: *const @TypeOf(c.wgpuDeviceCreateShaderModule),
    shaderModuleRelease: *const @TypeOf(c.wgpuShaderModuleRelease),
    deviceCreateRenderPipeline: *const @TypeOf(c.wgpuDeviceCreateRenderPipeline),
    renderPipelineRelease: *const @TypeOf(c.wgpuRenderPipelineRelease),
    deviceCreatePipelineLayout: *const @TypeOf(c.wgpuDeviceCreatePipelineLayout),
    pipelineLayoutRelease: *const @TypeOf(c.wgpuPipelineLayoutRelease),
    deviceCreateBindGroupLayout: *const @TypeOf(c.wgpuDeviceCreateBindGroupLayout),
    bindGroupLayoutRelease: *const @TypeOf(c.wgpuBindGroupLayoutRelease),
    deviceCreateBindGroup: *const @TypeOf(c.wgpuDeviceCreateBindGroup),
    bindGroupRelease: *const @TypeOf(c.wgpuBindGroupRelease),
    deviceCreateCommandEncoder: *const @TypeOf(c.wgpuDeviceCreateCommandEncoder),
    commandEncoderBeginRenderPass: *const @TypeOf(c.wgpuCommandEncoderBeginRenderPass),
    commandEncoderFinish: *const @TypeOf(c.wgpuCommandEncoderFinish),
    commandEncoderRelease: *const @TypeOf(c.wgpuCommandEncoderRelease),
    renderPassEncoderSetPipeline: *const @TypeOf(c.wgpuRenderPassEncoderSetPipeline),
    renderPassEncoderSetBindGroup: *const @TypeOf(c.wgpuRenderPassEncoderSetBindGroup),
    renderPassEncoderDraw: *const @TypeOf(c.wgpuRenderPassEncoderDraw),
    renderPassEncoderEnd: *const @TypeOf(c.wgpuRenderPassEncoderEnd),
    renderPassEncoderRelease: *const @TypeOf(c.wgpuRenderPassEncoderRelease),
    queueSubmit: *const @TypeOf(c.wgpuQueueSubmit),
    queueWriteBuffer: *const @TypeOf(c.wgpuQueueWriteBuffer),
    queueWriteTexture: *const @TypeOf(c.wgpuQueueWriteTexture),
    commandBufferRelease: *const @TypeOf(c.wgpuCommandBufferRelease),
    surfaceRelease: *const @TypeOf(c.wgpuSurfaceRelease),
    surfaceGetCapabilities: *const @TypeOf(c.wgpuSurfaceGetCapabilities),
    surfaceCapabilitiesFreeMembers: *const @TypeOf(c.wgpuSurfaceCapabilitiesFreeMembers),
    surfaceConfigure: *const @TypeOf(c.wgpuSurfaceConfigure),
    surfaceUnconfigure: *const @TypeOf(c.wgpuSurfaceUnconfigure),
    surfaceGetCurrentTexture: *const @TypeOf(c.wgpuSurfaceGetCurrentTexture),
    renderPassEncoderSetViewport: *const @TypeOf(c.wgpuRenderPassEncoderSetViewport),
    native: ?Native = null,

    pub const Native = struct {
        adapterGetLimits: *const @TypeOf(c.wgpuAdapterGetLimits),
        adapterHasFeature: *const @TypeOf(c.wgpuAdapterHasFeature),
        bufferGetConstMappedRange: *const @TypeOf(c.wgpuBufferGetConstMappedRange),
        bufferMapAsync: *const @TypeOf(c.wgpuBufferMapAsync),
        bufferUnmap: *const @TypeOf(c.wgpuBufferUnmap),
        commandEncoderCopyTextureToBuffer: *const @TypeOf(c.wgpuCommandEncoderCopyTextureToBuffer),
        commandEncoderCopyBufferToBuffer: *const @TypeOf(c.wgpuCommandEncoderCopyBufferToBuffer),
        commandEncoderResolveQuerySet: *const @TypeOf(c.wgpuCommandEncoderResolveQuerySet),
        deviceCreateQuerySet: *const @TypeOf(c.wgpuDeviceCreateQuerySet),
        querySetRelease: *const @TypeOf(c.wgpuQuerySetRelease),
        createInstance: *const @TypeOf(c.wgpuCreateInstance),
        instanceEnumerateAdapters: *const @TypeOf(c.wgpuInstanceEnumerateAdapters),
        adapterRequestDevice: *const @TypeOf(c.wgpuAdapterRequestDevice),
        deviceGetQueue: *const @TypeOf(c.wgpuDeviceGetQueue),
        devicePoll: *const @TypeOf(c.wgpuDevicePoll),
        instanceCreateSurface: *const @TypeOf(c.wgpuInstanceCreateSurface),
        surfacePresent: *const @TypeOf(c.wgpuSurfacePresent),
        instanceProcessEvents: *const @TypeOf(c.wgpuInstanceProcessEvents),
        renderPassEncoderBeginPipelineStatisticsQuery: *const @TypeOf(c.wgpuRenderPassEncoderBeginPipelineStatisticsQuery),
        renderPassEncoderEndPipelineStatisticsQuery: *const @TypeOf(c.wgpuRenderPassEncoderEndPipelineStatisticsQuery),
        queueGetTimestampPeriod: *const @TypeOf(c.wgpuQueueGetTimestampPeriod),
    };

    fn symbol(comptime name: []const u8) [:0]const u8 {
        return "wgpu" ++ &[_]u8{std.ascii.toUpper(name[0])} ++ name[1..];
    }

    pub fn load(lib: *Library) !Api {
        @setEvalBranchQuota(10000);
        if (is_wasm) return error.NativeLibraryUnavailable;
        const version = lib.lookup(*const @TypeOf(c.wgpuGetVersion), "wgpuGetVersion") orelse return error.MissingWebGpuSymbol;
        if (version() != 0x1d000101) return error.WrongWebGpuVersion;
        var result: Api = undefined;
        var native: Native = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            if (comptime !std.mem.eql(u8, name, "native")) {
                @field(result, name) = lib.lookup(@FieldType(Api, name), comptime symbol(name)) orelse return error.MissingWebGpuSymbol;
            }
        }
        inline for (comptime std.meta.fieldNames(Native)) |name| {
            @field(native, name) = lib.lookup(@FieldType(Native, name), comptime symbol(name)) orelse return error.MissingWebGpuSymbol;
        }
        result.native = native;
        return result;
    }

    /// Web host implementing the pinned standard header (e.g. a C ABI shim).
    /// No wgpu-native symbols are imported by this path.
    pub fn linked() Api {
        @setEvalBranchQuota(10000);
        var result: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            if (comptime !std.mem.eql(u8, name, "native")) @field(result, name) = &@field(c, symbol(name));
        }
        result.native = null;
        return result;
    }
};
