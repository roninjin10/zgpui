//! Win32 ABI used by the Zig rewrite of crates/gpui_renderer_d3d11/src/
//! {directx_devices,directx_renderer,directx_atlas,headless}.rs (Apache-2.0,
//! zed-industries/gpui 8033604e). Slot numbers include the inherited methods
//! in d3d11.h, d3d11_1.h, d3d11sdklayers.h, dxgi1_6.h and dcomp.h.
//! No SDK headers, C translation unit or COM implementation are required.
const std = @import("std");
const builtin = @import("builtin");
pub const windows = builtin.os.tag == .windows;
pub const cc: std.builtin.CallingConvention = if (windows) .winapi else .c;
pub const debug = builtin.mode == .debug;
pub const Guid = std.os.windows.GUID;
pub const Hwnd = std.os.windows.HWND;
pub const Hr = i32;
const This = *anyopaque;
const Id = *const Guid;
const guid = Guid.parse;
pub const iid_factory = guid("{c1b6694f-ff09-44a9-b03c-77900a0a1d17}");
pub const iid_adapter = guid("{29038f61-3839-4626-91fd-086879011a05}");
pub const iid_dxgi_device = guid("{54ec77fa-1377-44e6-8c32-88fd5f44c84c}");
pub const iid_info_queue = guid("{d67441c7-672a-476f-9e82-cd55b44949ce}");
pub const iid_texture = guid("{6f15aaf2-d208-4e89-9ab4-489535d34f9c}");
pub const iid_context1 = guid("{bb2c6faa-b5fb-4082-8e6b-388b8cfa90e1}");
pub const iid_annotation = guid("{b2daad8b-03d4-4dbf-95eb-32ab4b63d0ab}");
pub const iid_debug = guid("{79cf2233-7536-4948-9d36-1e4692dc5760}");
pub const iid_composition = guid("{c37ea93a-e7aa-450d-b16f-9746cb0407f3}");

/// Preserve the native failure code for diagnostics on the calling thread.
pub threadlocal var last_hresult: Hr = 0;
pub fn check(hr: Hr) !void {
    if (hr >= 0) return;
    last_hresult = hr;
    return switch (@as(u32, @bitCast(hr))) {
        0x887a0005, 0x887a0006, 0x887a0007, 0x887a0020 => error.DeviceLost,
        0x887a0002 => error.DxgiNotFound,
        0x887a0004 => error.DxgiUnsupported,
        0x887a002d => error.DebugLayerMissing,
        0x8007000e => error.OutOfMemory,
        0x80070057 => error.InvalidArgument,
        0x80004002 => error.NoInterface,
        else => error.DirectXFailed,
    };
}

/// Consume one output parameter from a COM creation call.
pub fn created(hr: Hr, slot: anytype) !@typeInfo(@TypeOf(slot.*)).optional.child {
    try check(hr);
    return slot.* orelse error.MissingComObject;
}

pub fn drop(slot: anytype) void {
    if (slot.*) |value| value.release();
    slot.* = null;
}

const Unknown = extern struct {
    query_interface: *const fn (This, Id, *?This) callconv(cc) Hr,
    add_ref: *const fn (This) callconv(cc) u32,
    release: *const fn (This) callconv(cc) u32,
};

fn Interface(comptime VTable: type) type {
    return extern struct {
        v: *const VTable,
        const Self = @This();
        pub fn retain(self: *Self) *Self {
            _ = self.v.base.add_ref(self);
            return self;
        }
        pub fn release(self: *Self) void {
            _ = self.v.base.release(self);
        }
        pub fn query(self: *Self, comptime T: type, iid: Id) !*T {
            var object: ?This = null;
            try check(self.v.base.query_interface(self, iid, &object));
            return @ptrCast(@alignCast(object orelse return error.MissingComObject));
        }
    };
}

/// States, views, textures, queries and buffers share IUnknown ownership.
pub const Object = Interface(extern struct { base: Unknown });
const Obj = *Object;
const Out = *?Obj;
pub const Blob = Interface(extern struct {
    base: Unknown,
    get_buffer_pointer: *const fn (This) callconv(cc) [*]const u8,
    get_buffer_size: *const fn (This) callconv(cc) usize,
});

pub const AdapterDesc = extern struct {
    description: [128]u16,
    vendor_id: u32,
    device_id: u32,
    subsys_id: u32,
    revision: u32,
    dedicated_video_memory: usize,
    dedicated_system_memory: usize,
    shared_system_memory: usize,
    luid: [2]u32,
    flags: u32,
};
pub const OutputDesc = extern struct {
    device_name: [32]u16,
    coordinates: [4]i32,
    attached: i32,
    rotation: u32,
    monitor: ?This,
};
pub const Output = Interface(extern struct {
    base: Unknown,
    unused3: [4]usize,
    get_desc: *const fn (This, *OutputDesc) callconv(cc) Hr,
    unused8: [2]usize,
    wait_for_vblank: *const fn (This) callconv(cc) Hr,
});

pub const Adapter = Interface(extern struct {
    base: Unknown,
    unused3: [4]usize,
    enum_outputs: *const fn (This, u32, *?*Output) callconv(cc) Hr,
    unused8: usize,
    check_interface_support: *const fn (This, Id, *i64) callconv(cc) Hr,
    get_desc1: *const fn (This, *AdapterDesc) callconv(cc) Hr,
});

pub const Format = enum(u32) { rgba8 = 28, depth32 = 40, r8 = 61, bgra8 = 87 };
pub const Bind = enum(u32) { none = 0, constant = 4, shader_resource = 8, render_target = 32, depth_stencil = 64 };
pub const Usage = enum(u32) { default = 0, dynamic = 2, staging = 3 };
pub const Sample = extern struct { count: u32 = 1, quality: u32 = 0 };
pub const SwapDesc = extern struct {
    width: u32,
    height: u32,
    format: Format = .bgra8,
    stereo: i32 = 0,
    sample: Sample = .{},
    usage: u32 = 0x20, // DXGI_USAGE_RENDER_TARGET_OUTPUT
    buffer_count: u32 = 3,
    scaling: u32,
    swap_effect: u32 = 3, // FLIP_SEQUENTIAL
    alpha_mode: u32,
    flags: u32 = 0,
};
pub const Chain = Interface(extern struct {
    base: Unknown,
    unused3: [5]usize,
    present: *const fn (This, u32, u32) callconv(cc) Hr,
    get_buffer: *const fn (This, u32, Id, Out) callconv(cc) Hr,
    unused10: [3]usize,
    resize_buffers: *const fn (This, u32, u32, u32, Format, u32) callconv(cc) Hr,
});
pub const Factory = Interface(extern struct {
    base: Unknown,
    unused3: [5]usize,
    make_window_association: *const fn (This, Hwnd, u32) callconv(cc) Hr,
    unused9: [3]usize,
    enum_adapters1: *const fn (This, u32, *?*Adapter) callconv(cc) Hr,
    unused13: [2]usize,
    create_swap_chain_for_hwnd: *const fn (This, *Device, Hwnd, *const SwapDesc, ?This, ?This, *?*Chain) callconv(cc) Hr,
    unused16: [8]usize,
    create_swap_chain_for_composition: *const fn (This, *Device, *const SwapDesc, ?This, *?*Chain) callconv(cc) Hr,
    unused25: [2]usize,
    enum_warp_adapter: *const fn (This, Id, *?*Adapter) callconv(cc) Hr,
});
pub const CompositionDevice = Interface(extern struct {
    base: Unknown,
    commit: *const fn (This) callconv(cc) Hr,
    unused4: [2]usize,
    create_target_for_hwnd: *const fn (This, Hwnd, i32, *?*Target) callconv(cc) Hr,
    create_visual: *const fn (This, *?*Visual) callconv(cc) Hr,
});
pub const Target = Interface(extern struct {
    base: Unknown,
    set_root: *const fn (This, *Visual) callconv(cc) Hr,
});
pub const Visual = Interface(extern struct {
    base: Unknown,
    unused3: [12]usize,
    set_content: *const fn (This, *Chain) callconv(cc) Hr,
});
pub const TextureDesc = extern struct {
    width: u32,
    height: u32,
    mip_levels: u32 = 1,
    array_size: u32 = 1,
    format: Format,
    sample: Sample = .{},
    usage: Usage = .default,
    bind: Bind,
    cpu_access: u32 = 0,
    misc: u32 = 0,
};
pub const Box = extern struct { left: u32, top: u32, front: u32 = 0, right: u32, bottom: u32, back: u32 = 1 };
pub const BufferDesc = extern struct {
    byte_width: u32,
    usage: Usage = .dynamic,
    bind: Bind,
    cpu_access: u32 = 0x10000, // WRITE
    misc: u32 = 0,
    stride: u32 = 0,
};
pub const RasterizerDesc = extern struct {
    fill: u32 = 3, // solid
    cull: u32 = 1, // none
    front_ccw: i32 = 0,
    depth_bias: i32 = 0,
    depth_bias_clamp: f32 = 0,
    slope_scaled_bias: f32 = 0,
    depth_clip: i32 = 1,
    scissor: i32 = 0,
    multisample: i32 = 1,
    antialiased_line: i32 = 0,
};
pub const SamplerDesc = extern struct {
    filter: u32 = 0x15, // MIN_MAG_MIP_LINEAR
    address: [3]u32 = @splat(3), // clamp
    mip_lod_bias: f32 = 0,
    max_anisotropy: u32 = 1,
    comparison: u32 = 8, // always
    border_color: [4]f32 = @splat(0),
    min_lod: f32 = 0,
    max_lod: f32 = std.math.floatMax(f32),
};
pub const Blend = enum(u32) { zero = 1, one = 2, src_alpha = 5, inv_src_alpha = 6, src1_color = 16, inv_src1_color = 17 };
pub const TargetBlend = extern struct {
    enable: i32 = 1,
    src: Blend = .src_alpha,
    dest: Blend = .inv_src_alpha,
    op: u32 = 1,
    src_alpha: Blend = .one,
    dest_alpha: Blend = .inv_src_alpha,
    op_alpha: u32 = 1,
    write_mask: u8 = 15,
};
pub const BlendDesc = extern struct {
    alpha_to_coverage: i32 = 0,
    independent: i32 = 0,
    targets: [8]TargetBlend = @splat(.{}),
};
const StencilOp = extern struct { fail: u32 = 1, depth_fail: u32 = 1, pass: u32 = 1, compare: u32 = 8 };
pub const DepthDesc = extern struct {
    depth_enable: i32 = 1,
    write: u32,
    compare: u32 = 5, // GREATER
    stencil_enable: i32 = 0,
    read_mask: u8 = 255,
    write_mask: u8 = 255,
    front: StencilOp = .{},
    back: StencilOp = .{},
};
pub const Viewport = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32,
    height: f32,
    min_depth: f32 = 0,
    max_depth: f32 = 1,
};
pub const QueryDesc = extern struct {
    query: enum(u32) { timestamp = 2, disjoint = 3, statistics = 4 },
    flags: u32 = 0,
};
pub const Mapped = extern struct { data: [*]u8, row_pitch: u32, depth_pitch: u32 };
const CreateView = *const fn (This, Obj, ?*const anyopaque, Out) callconv(cc) Hr;
const CreateShader = *const fn (This, [*]const u8, usize, ?Obj, Out) callconv(cc) Hr;
const DeviceVTable = extern struct {
    base: Unknown,
    create_buffer: *const fn (This, *const BufferDesc, ?*const anyopaque, Out) callconv(cc) Hr,
    unused4: usize,
    create_texture_2d: *const fn (This, *const TextureDesc, ?*const anyopaque, Out) callconv(cc) Hr,
    unused6: usize,
    create_shader_resource_view: CreateView,
    unused8: usize,
    create_render_target_view: CreateView,
    create_depth_stencil_view: CreateView,
    unused11: usize,
    create_vertex_shader: CreateShader,
    unused13: [2]usize,
    create_pixel_shader: CreateShader,
    unused16: [4]usize,
    create_blend_state: *const fn (This, *const BlendDesc, Out) callconv(cc) Hr,
    create_depth_stencil_state: *const fn (This, *const DepthDesc, Out) callconv(cc) Hr,
    create_rasterizer_state: *const fn (This, *const RasterizerDesc, Out) callconv(cc) Hr,
    create_sampler_state: *const fn (This, *const SamplerDesc, Out) callconv(cc) Hr,
    create_query: *const fn (This, *const QueryDesc, Out) callconv(cc) Hr,
    unused25: [8]usize,
    check_feature_support: *const fn (This, u32, *anyopaque, u32) callconv(cc) Hr,
    unused34: [3]usize,
    get_feature_level: *const fn (This) callconv(cc) u32,
    unused38: usize,
    get_device_removed_reason: *const fn (This) callconv(cc) Hr,
};
pub const Device = Interface(DeviceVTable);
const SetResources = *const fn (This, u32, u32, [*]const ?Obj) callconv(cc) void;
const SetShader = *const fn (This, Obj, ?[*]const Obj, u32) callconv(cc) void;
const ContextVTable = extern struct {
    base: Unknown,
    unused3: [4]usize,
    vs_set_constant_buffers: SetResources,
    ps_set_shader_resources: SetResources,
    ps_set_shader: SetShader,
    ps_set_samplers: SetResources,
    vs_set_shader: SetShader,
    unused12: [2]usize,
    map: *const fn (This, Obj, u32, u32, u32, *Mapped) callconv(cc) Hr,
    unmap: *const fn (This, Obj, u32) callconv(cc) void,
    ps_set_constant_buffers: SetResources,
    unused17: [4]usize,
    draw_instanced: *const fn (This, u32, u32, u32, u32) callconv(cc) void,
    unused22: [2]usize,
    ia_set_primitive_topology: *const fn (This, u32) callconv(cc) void,
    vs_set_shader_resources: SetResources,
    unused26: usize,
    begin: *const fn (This, Obj) callconv(cc) void,
    end: *const fn (This, Obj) callconv(cc) void,
    get_data: *const fn (This, Obj, *anyopaque, u32, u32) callconv(cc) Hr,
    unused30: [3]usize,
    om_set_render_targets: *const fn (This, u32, ?[*]const ?Obj, ?Obj) callconv(cc) void,
    unused34: usize,
    om_set_blend_state: *const fn (This, Obj, ?*const [4]f32, u32) callconv(cc) void,
    om_set_depth_stencil_state: *const fn (This, Obj, u32) callconv(cc) void,
    unused37: [6]usize,
    rs_set_state: *const fn (This, Obj) callconv(cc) void,
    rs_set_viewports: *const fn (This, u32, *const Viewport) callconv(cc) void,
    unused45: [2]usize,
    copy_resource: *const fn (This, Obj, Obj) callconv(cc) void,
    update_subresource: *const fn (This, Obj, u32, *const Box, [*]const u8, u32, u32) callconv(cc) void,
    unused49: usize,
    clear_render_target_view: *const fn (This, Obj, *const [4]f32) callconv(cc) void,
    unused51: [2]usize,
    clear_depth_stencil_view: *const fn (This, Obj, u32, f32, u8) callconv(cc) void,
    unused54: [35]usize,
    om_get_render_targets: *const fn (This, u32, Out, ?Out) callconv(cc) void,
    unused90: [4]usize,
    rs_get_state: *const fn (This, Out) callconv(cc) void,
    unused95: [15]usize,
    clear_state: *const fn (This) callconv(cc) void,
    flush: *const fn (This) callconv(cc) void,
};
pub const Context = Interface(ContextVTable);
pub const Context1 = Interface(extern struct {
    base: Unknown,
    unused3: [115]usize,
    discard_view: *const fn (This, Obj) callconv(cc) void,
});
pub const Annotation = Interface(extern struct {
    base: Unknown,
    begin_event: *const fn (This, [*:0]const u16) callconv(cc) i32,
    end_event: *const fn (This) callconv(cc) i32,
    set_marker: usize,
    get_status: *const fn (This) callconv(cc) i32,
});
pub const Debug = Interface(extern struct {
    base: Unknown,
    unused3: [7]usize,
    report_live_device_objects: *const fn (This, u32) callconv(cc) Hr,
});

pub extern "dxgi" fn CreateDXGIFactory2(u32, Id, *?*Factory) callconv(cc) Hr;
pub extern "dxgi" fn DXGIGetDebugInterface1(u32, Id, Out) callconv(cc) Hr;
pub extern "d3d11" fn D3D11CreateDevice(*Adapter, u32, ?This, u32, [*]const u32, u32, u32, *?*Device, *u32, *?*Context) callconv(cc) Hr;
pub extern "dcomp" fn DCompositionCreateDevice(Obj, Id, *?*CompositionDevice) callconv(cc) Hr;
pub extern "kernel32" fn Sleep(u32) callconv(cc) void;
pub extern "kernel32" fn GetTickCount64() callconv(cc) u64;

pub fn texture(device: *Device, desc: TextureDesc) !Obj {
    var result: ?Obj = null;
    return created(device.v.create_texture_2d(device, &desc, null, &result), &result);
}

pub fn view(device: *Device, resource: Obj, comptime kind: Bind) !Obj {
    const create = switch (kind) {
        .shader_resource => device.v.create_shader_resource_view,
        .render_target => device.v.create_render_target_view,
        .depth_stencil => device.v.create_depth_stencil_view,
        else => @compileError("invalid view binding"),
    };
    var result: ?Obj = null;
    return created(create(device, resource, null, &result), &result);
}

pub fn bindResources(context: *Context, slot: u32, views: []const ?Obj) void {
    context.v.vs_set_shader_resources(context, slot, @intCast(views.len), views.ptr);
    context.v.ps_set_shader_resources(context, slot, @intCast(views.len), views.ptr);
}

fn checkSlot(comptime T: type, comptime field: []const u8, comptime index: usize) void {
    const V = @typeInfo(@FieldType(T, "v")).pointer.child;
    if (@offsetOf(V, field) != index * @sizeOf(usize)) @compileError("COM ABI mismatch: " ++ field);
}
comptime {
    checkSlot(Device, "check_feature_support", 33);
    checkSlot(Device, "get_feature_level", 37);
    checkSlot(Device, "get_device_removed_reason", 39);
    checkSlot(Context, "draw_instanced", 21);
    checkSlot(Context, "om_set_render_targets", 33);
    checkSlot(Context, "update_subresource", 48);
    checkSlot(Context, "clear_depth_stencil_view", 53);
    checkSlot(Context, "rs_get_state", 94);
    checkSlot(Context, "flush", 111);
    checkSlot(Context1, "discard_view", 118);
    checkSlot(Factory, "create_swap_chain_for_hwnd", 15);
    checkSlot(Factory, "create_swap_chain_for_composition", 24);
    checkSlot(Factory, "enum_warp_adapter", 27);
    checkSlot(Visual, "set_content", 15);
    checkSlot(Chain, "resize_buffers", 13);
    for (.{ TextureDesc, SwapDesc, BufferDesc, Viewport, RasterizerDesc, SamplerDesc, TargetBlend, BlendDesc, DepthDesc, QueryDesc }, .{ 44, 48, 24, 24, 40, 52, 32, 264, 52, 8 }) |T, size| {
        if (@sizeOf(T) != size) @compileError("Win32 size mismatch: " ++ @typeName(T));
    }
}

test "d3d11 HRESULT distinguishes incomplete queries, device loss, failure and empty outputs" {
    try check(1);
    try std.testing.expectError(error.DeviceLost, check(@bitCast(@as(u32, 0x887a0007))));
    try std.testing.expectError(error.OutOfMemory, check(@bitCast(@as(u32, 0x8007000e))));
    const missing: ?Obj = null;
    try std.testing.expectError(error.MissingComObject, created(0, &missing));
    try std.testing.expectError(error.NoInterface, created(@bitCast(@as(u32, 0x80004002)), &missing));
}
