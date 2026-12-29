//! Portable GPUI WebGPU renderer. See wgpu/README.md for the pinned ABI,
//! browser setup and opt-in GPU conformance tests.
const context = @import("wgpu/context.zig");
pub const abi = @import("wgpu/abi.zig");
pub const Api = @import("wgpu/api.zig").Api;
pub const WgpuContext = context.WgpuContext;
pub const Options = context.Options;
pub const NativeSurface = context.NativeSurface;
pub const PreparedWebGraphics = context.PreparedWebGraphics;
pub const CreatedSurface = context.CreatedSurface;
pub const DeviceErrorState = context.DeviceErrorState;
pub const CompositorGpuHint = context.CompositorGpuHint;
pub const parsePciId = context.parsePciId;
pub const WgpuAtlas = @import("wgpu/atlas.zig").WgpuAtlas;
pub const WgpuTextureInfo = @import("wgpu/atlas.zig").WgpuTextureInfo;
pub const shaderSource = @import("wgpu/pipelines.zig").shaderSource;
pub const WgpuHeadlessRenderer = @import("wgpu/headless.zig");
pub const scene = @import("scene.zig");
pub const WgpuRenderer = @import("wgpu/renderer.zig");
pub const WgpuSurfaceConfig = WgpuRenderer.WgpuSurfaceConfig;
pub const SurfaceFormats = WgpuRenderer.SurfaceFormats;
pub const web = @import("wgpu/web.zig");
pub const WebRenderer = web.WebRenderer;

test {
    _ = @import("wgpu/tests.zig");
}
