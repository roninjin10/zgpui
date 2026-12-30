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
    instanceRelease: c.Proc.wgpuInstanceRelease,
    adapterRelease: c.Proc.wgpuAdapterRelease,
    adapterGetInfo: c.Proc.wgpuAdapterGetInfo,
    adapterInfoFreeMembers: c.Proc.wgpuAdapterInfoFreeMembers,
    deviceGetLimits: c.Proc.wgpuDeviceGetLimits,
    deviceHasFeature: c.Proc.wgpuDeviceHasFeature,
    deviceRelease: c.Proc.wgpuDeviceRelease,
    queueRelease: c.Proc.wgpuQueueRelease,
    deviceCreateBuffer: c.Proc.wgpuDeviceCreateBuffer,
    bufferRelease: c.Proc.wgpuBufferRelease,
    deviceCreateTexture: c.Proc.wgpuDeviceCreateTexture,
    textureCreateView: c.Proc.wgpuTextureCreateView,
    textureGetWidth: c.Proc.wgpuTextureGetWidth,
    textureGetHeight: c.Proc.wgpuTextureGetHeight,
    textureViewRelease: c.Proc.wgpuTextureViewRelease,
    textureRelease: c.Proc.wgpuTextureRelease,
    deviceCreateSampler: c.Proc.wgpuDeviceCreateSampler,
    samplerRelease: c.Proc.wgpuSamplerRelease,
    deviceCreateShaderModule: c.Proc.wgpuDeviceCreateShaderModule,
    shaderModuleRelease: c.Proc.wgpuShaderModuleRelease,
    deviceCreateRenderPipeline: c.Proc.wgpuDeviceCreateRenderPipeline,
    renderPipelineRelease: c.Proc.wgpuRenderPipelineRelease,
    deviceCreatePipelineLayout: c.Proc.wgpuDeviceCreatePipelineLayout,
    pipelineLayoutRelease: c.Proc.wgpuPipelineLayoutRelease,
    deviceCreateBindGroupLayout: c.Proc.wgpuDeviceCreateBindGroupLayout,
    bindGroupLayoutRelease: c.Proc.wgpuBindGroupLayoutRelease,
    deviceCreateBindGroup: c.Proc.wgpuDeviceCreateBindGroup,
    bindGroupRelease: c.Proc.wgpuBindGroupRelease,
    deviceCreateCommandEncoder: c.Proc.wgpuDeviceCreateCommandEncoder,
    commandEncoderBeginRenderPass: c.Proc.wgpuCommandEncoderBeginRenderPass,
    commandEncoderFinish: c.Proc.wgpuCommandEncoderFinish,
    commandEncoderRelease: c.Proc.wgpuCommandEncoderRelease,
    renderPassEncoderSetPipeline: c.Proc.wgpuRenderPassEncoderSetPipeline,
    renderPassEncoderSetBindGroup: c.Proc.wgpuRenderPassEncoderSetBindGroup,
    renderPassEncoderDraw: c.Proc.wgpuRenderPassEncoderDraw,
    renderPassEncoderEnd: c.Proc.wgpuRenderPassEncoderEnd,
    renderPassEncoderRelease: c.Proc.wgpuRenderPassEncoderRelease,
    queueSubmit: c.Proc.wgpuQueueSubmit,
    queueWriteBuffer: c.Proc.wgpuQueueWriteBuffer,
    queueWriteTexture: c.Proc.wgpuQueueWriteTexture,
    commandBufferRelease: c.Proc.wgpuCommandBufferRelease,
    surfaceRelease: c.Proc.wgpuSurfaceRelease,
    surfaceGetCapabilities: c.Proc.wgpuSurfaceGetCapabilities,
    surfaceCapabilitiesFreeMembers: c.Proc.wgpuSurfaceCapabilitiesFreeMembers,
    surfaceConfigure: c.Proc.wgpuSurfaceConfigure,
    surfaceUnconfigure: c.Proc.wgpuSurfaceUnconfigure,
    surfaceGetCurrentTexture: c.Proc.wgpuSurfaceGetCurrentTexture,
    renderPassEncoderSetViewport: c.Proc.wgpuRenderPassEncoderSetViewport,
    native: ?Native = null,

    pub const Native = struct {
        adapterGetLimits: c.Proc.wgpuAdapterGetLimits,
        adapterHasFeature: c.Proc.wgpuAdapterHasFeature,
        bufferGetConstMappedRange: c.Proc.wgpuBufferGetConstMappedRange,
        bufferMapAsync: c.Proc.wgpuBufferMapAsync,
        bufferUnmap: c.Proc.wgpuBufferUnmap,
        commandEncoderCopyTextureToBuffer: c.Proc.wgpuCommandEncoderCopyTextureToBuffer,
        commandEncoderCopyBufferToBuffer: c.Proc.wgpuCommandEncoderCopyBufferToBuffer,
        commandEncoderResolveQuerySet: c.Proc.wgpuCommandEncoderResolveQuerySet,
        deviceCreateQuerySet: c.Proc.wgpuDeviceCreateQuerySet,
        querySetRelease: c.Proc.wgpuQuerySetRelease,
        createInstance: c.Proc.wgpuCreateInstance,
        instanceEnumerateAdapters: c.Proc.wgpuInstanceEnumerateAdapters,
        adapterRequestDevice: c.Proc.wgpuAdapterRequestDevice,
        deviceGetQueue: c.Proc.wgpuDeviceGetQueue,
        devicePoll: c.Proc.wgpuDevicePoll,
        devicePushErrorScope: c.Proc.wgpuDevicePushErrorScope,
        devicePopErrorScope: c.Proc.wgpuDevicePopErrorScope,
        instanceCreateSurface: c.Proc.wgpuInstanceCreateSurface,
        surfacePresent: c.Proc.wgpuSurfacePresent,
        instanceProcessEvents: c.Proc.wgpuInstanceProcessEvents,
        renderPassEncoderBeginPipelineStatisticsQuery: c.Proc.wgpuRenderPassEncoderBeginPipelineStatisticsQuery,
        renderPassEncoderEndPipelineStatisticsQuery: c.Proc.wgpuRenderPassEncoderEndPipelineStatisticsQuery,
        queueGetTimestampPeriod: c.Proc.wgpuQueueGetTimestampPeriod,
    };

    fn symbol(comptime name: []const u8) [:0]const u8 {
        return "wgpu" ++ &[_]u8{std.ascii.toUpper(name[0])} ++ name[1..];
    }

    pub fn load(lib: *Library) !Api {
        @setEvalBranchQuota(10000);
        if (is_wasm) return error.NativeLibraryUnavailable;
        const version = lib.lookup(c.Proc.wgpuGetVersion, "wgpuGetVersion") orelse return error.MissingWebGpuSymbol;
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
