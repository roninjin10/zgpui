//! Native Direct3D 11 renderer. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_renderer_d3d11 at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//! src/d3d11/shaders.hlsl is that revision's unmodified src/shaders.hlsl
//! (Apache-2.0), embedded for native D3DCompile and compatible with its CSOs.
//!
//! Windows 10 with IDXGIFactory6, feature level 10.1 or later and shader model
//! 4.x structured buffers. Link -ld3d11 -ldxgi -ldcomp -lkernel32. By default
//! d3dcompiler_47.dll is loaded from System32 once per session. Alternatively
//! supply a ShaderLibrary loaded from GPUI_SHADERS_DIR or embedded DXBC.
//! The optional offline compiler is src/d3d11/build_shaders.zig. Window
//! tests additionally link -luser32 -lole32.
//!
//! Create one D3D11Session for a set of windows. Keep each HWND alive until its
//! renderer is deinitialized. Use the shared immediate context, renderer and
//! atlas on one UI thread. Finish the Scene before submitting it. The monitor
//! may run on a separate frame thread with a thread-safe allocator. Clone its
//! recovered snapshot before passing it back to the UI thread. There, call
//! recoverRenderer, repaint stale atlas entries and call markDrawable.
//!
//! D3D11HeadlessRenderer supports PlatformHeadlessRenderer.init(&driver).
//! Renderer.spriteAtlas() borrows the concrete atlas, headless.spriteAtlas()
//! borrows the platform adapter. Deinit all owners, images and GPU specs.
//! Deinit GpuStats with the original allocator.
const std = @import("std");
const native = @import("d3d11/native.zig");
const shaders = @import("d3d11/shaders.zig");
const storage = @import("d3d11/atlas.zig");
const devices = @import("d3d11/devices.zig");
const pipelines = @import("d3d11/pipelines.zig");
const renderer = @import("d3d11/renderer.zig");
const Allocator = std.mem.Allocator;
pub const PlatformHeadlessRenderer = @import("platform.zig").PlatformHeadlessRenderer;
pub const Scene = @import("scene.zig").Scene;
pub const PlatformAtlas = @import("atlas.zig").PlatformAtlas;
pub const BgraImage = @import("assets.zig").BgraImage;
pub const GpuStats = @import("platform_types/services.zig").GpuStats;
pub const WindowBackgroundAppearance = @import("platform_types/window.zig").WindowBackgroundAppearance;
pub const DeviceSize = @import("atlas.zig").DeviceSize;
pub const Hwnd = native.Hwnd;
pub const DirectXAtlas = storage.DirectXAtlas;
pub const DirectXAtlasTextures = storage.DirectXAtlasTextures;
pub const DirectXDevices = devices.DirectXDevices;
pub const AdapterPreference = devices.AdapterPreference;
pub const FeatureLevel = devices.FeatureLevel;
pub const GpuSpecs = devices.GpuSpecs;
pub const ShaderLibrary = shaders.Library;
pub const ShaderModule = shaders.Module;
pub const ShaderStage = shaders.Stage;
pub const ShaderBytecode = shaders.Bytecode;
pub const shaderIndex = shaders.index;
pub const shaderObjectName = shaders.objectName;
pub const shader_source = shaders.source;
pub const max_texture_size = @import("atlas.zig").deviceSize(storage.max_dimension, storage.max_dimension);
pub const FontRenderingParams = pipelines.FontRenderingParams;
pub const D3D11Renderer = renderer.D3D11Renderer;
pub const Renderer = D3D11Renderer;
pub const D3D11HeadlessRenderer = @import("d3d11/headless.zig").D3D11HeadlessRenderer;
pub const Context = D3D11Session;

/// The latest failed HRESULT observed on this thread, including optional probes.
pub fn lastHresult() i32 {
    return native.last_hresult;
}

pub const Options = struct {
    disable_direct_composition: bool = false,
    adapter: AdapterPreference = .automatic,
    /// Borrowed during initialization. The session retains its own reference.
    library: ?ShaderLibrary = null,
};

/// Reference-counted session identity and immutable shader objects survive a
/// driver reset. Device references belong to each individual snapshot.
pub const D3D11Session = struct {
    const Shared = struct {
        allocator: Allocator,
        refs: std.atomic.Value(usize) = .init(1),
        invalidate: std.atomic.Value(bool) = .init(false),
        library: ShaderLibrary,
        composition: bool,
        adapter: AdapterPreference,
    };
    shared: *Shared,
    devices: DirectXDevices,

    pub fn init(allocator: Allocator, disable_direct_composition: bool) !D3D11Session {
        return initWithOptions(allocator, .{ .disable_direct_composition = disable_direct_composition });
    }

    pub fn initWithOptions(allocator: Allocator, options: Options) !D3D11Session {
        var snapshot = try DirectXDevices.init(options.adapter);
        errdefer snapshot.deinit();
        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{
            .allocator = allocator,
            .library = if (options.library) |library| library.clone() else try ShaderLibrary.init(allocator),
            .composition = !options.disable_direct_composition,
            .adapter = options.adapter,
        };
        return .{ .shared = shared, .devices = snapshot };
    }

    pub fn clone(self: D3D11Session) D3D11Session {
        _ = self.shared.refs.fetchAdd(1, .monotonic);
        return .{ .shared = self.shared, .devices = self.devices.clone() };
    }

    pub fn deinit(self: *D3D11Session) void {
        self.devices.deinit();
        if (self.shared.refs.fetchSub(1, .acq_rel) == 1) {
            self.shared.library.deinit();
            self.shared.allocator.destroy(self.shared);
        }
        self.* = undefined;
    }

    pub fn sameSession(self: D3D11Session, other: D3D11Session) bool {
        return self.shared == other.shared;
    }

    pub fn usesDirectComposition(self: D3D11Session) bool {
        return self.shared.composition;
    }

    pub fn createRenderer(self: D3D11Session, hwnd: Hwnd, font: FontRenderingParams) !D3D11Renderer {
        return D3D11Renderer.init(self, hwnd, font);
    }

    pub fn createOffscreen(self: D3D11Session, font: FontRenderingParams) !D3D11Renderer {
        return D3D11Renderer.initOffscreen(self, font);
    }

    pub fn recoverRenderer(self: D3D11Session, window: *D3D11Renderer) !void {
        if (!self.sameSession(window.session)) return error.DifferentSession;
        try window.handleDeviceLost(self);
    }

    pub fn invalidateDevices(self: D3D11Session) void {
        self.shared.invalidate.store(true, .release);
    }

    /// Retains a session snapshot. callback(context, *const D3D11Session)
    /// receives a borrowed replacement. context must outlive the monitor.
    pub fn deviceMonitor(self: D3D11Session, context: anytype, comptime callback: anytype) DeviceMonitor {
        const Adapter = struct {
            fn invoke(raw: *anyopaque, snapshot: *const D3D11Session) void {
                const typed: @TypeOf(context) = @ptrCast(@alignCast(raw));
                callback(typed, snapshot);
            }
        };
        return .{ .snapshot = self.clone(), .context = @ptrCast(@constCast(context)), .recovered = Adapter.invoke };
    }
};

pub const DeviceMonitor = struct {
    snapshot: D3D11Session,
    context: *anyopaque,
    recovered: *const fn (*anyopaque, *const D3D11Session) void,

    pub fn deinit(self: *DeviceMonitor) void {
        self.snapshot.deinit();
        self.* = undefined;
    }

    /// Called by the frame thread. Failed attempts leave recovery requested.
    pub fn check(self: *DeviceMonitor) !void {
        const shared = self.snapshot.shared;
        const invalidated = shared.invalidate.swap(false, .acquire);
        const d = self.snapshot.devices.device;
        const hr = d.v.get_device_removed_reason(d);
        if (hr >= 0 and !invalidated) return;
        errdefer self.snapshot.invalidateDevices();
        devices.sleep(.fromMilliseconds(350));
        const replacement = try devices.retry(DirectXDevices, .{shared.adapter}, DirectXDevices.init, devices.sleep);
        self.snapshot.devices.deinit();
        self.snapshot.devices = replacement;
        self.recovered(self.context, &self.snapshot);
    }
};

test "d3d11 non-Windows initialization reports the unavailable backend" {
    if (native.windows) return;
    try std.testing.expectError(error.UnsupportedPlatform, D3D11Session.init(std.testing.allocator, false));
    try std.testing.expectError(error.UnsupportedPlatform, D3D11HeadlessRenderer.init(std.testing.allocator));
    try std.testing.expectError(error.UnsupportedPlatform, ShaderLibrary.init(std.testing.allocator));
}

test {
    std.testing.refAllDecls(@This());
    _ = native;
    _ = storage;
    _ = shaders;
    _ = devices;
    _ = pipelines;
    _ = renderer;
    _ = @import("d3d11/targets.zig");
    _ = @import("d3d11/headless.zig");
    _ = @import("d3d11/tests.zig");
    _ = @import("d3d11/build_shaders.zig");
}
