//! Runtime shader library and pipeline setup. Apache-2.0 Zig rewrite of
//! crates/gpui_renderer_metal/src/metal_renderer.rs at GPUI 8033604e.
const std = @import("std");
const m = @import("native.zig");
const Id = m.Id;
const send = m.send;

/// Self-contained MSL, including scene records and binding slots.
pub const shader_source = @embedFile("shaders.metal");
pub const Pipeline = enum {
    path_tile,
    shadow,
    quad,
    opaque_quad,
    underline,
    monochrome_sprite,
    polychrome_sprite,
    surface,
    native_view,

    fn blends(self: Pipeline) bool {
        return self != .opaque_quad and self != .native_view;
    }
};

const entries = std.enums.values(Pipeline);

pub const Pipelines = struct {
    states: [entries.len]Id,
    depth_write: Id,
    depth_test: Id,

    /// Shader compiler diagnostics are logged before the NSError is drained.
    pub fn init(device: Id) !Pipelines {
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        var err: ?Id = null;
        const library = send(?Id, device, "newLibraryWithSource:options:error:", .{ try m.string(shader_source), null, &err }) orelse {
            m.logError("Metal shader compilation", err);
            return error.ShaderCompilationFailed;
        };
        defer m.release(library);
        var states: [entries.len]Id = undefined;
        var count: usize = 0;
        errdefer for (states[0..count]) |state| m.release(state);
        inline for (entries) |kind| {
            states[count] = try buildPipeline(device, library, @tagName(kind), kind.blends());
            count += 1;
        }
        const write = try depthState(device, true);
        errdefer m.release(write);
        return .{ .states = states, .depth_write = write, .depth_test = try depthState(device, false) };
    }

    pub fn deinit(self: *Pipelines) void {
        for (self.states) |state| m.release(state);
        m.release(self.depth_test);
        m.release(self.depth_write);
        self.* = undefined;
    }

    pub fn bind(self: *const Pipelines, encoder: Id, kind: Pipeline) void {
        send(void, encoder, "setRenderPipelineState:", .{self.states[@backingInt(kind)]});
    }
};

pub fn colorAttachment(descriptor: Id) Id {
    const attachments = send(Id, descriptor, "colorAttachments", .{});
    return send(Id, attachments, "objectAtIndexedSubscript:", .{0});
}

fn buildPipeline(device: Id, library: Id, comptime name: [:0]const u8, blending: bool) !Id {
    const vertex = send(?Id, library, "newFunctionWithName:", .{try m.string(name ++ "_vertex")}) orelse return error.MissingVertexFunction;
    defer m.release(vertex);
    const fragment = send(?Id, library, "newFunctionWithName:", .{try m.string(name ++ "_fragment")}) orelse return error.MissingFragmentFunction;
    defer m.release(fragment);
    const descriptor = try m.new("MTLRenderPipelineDescriptor");
    defer m.release(descriptor);
    send(void, descriptor, "setLabel:", .{try m.string(name)});
    send(void, descriptor, "setVertexFunction:", .{vertex});
    send(void, descriptor, "setFragmentFunction:", .{fragment});
    const attachment = colorAttachment(descriptor);
    send(void, attachment, "setPixelFormat:", .{@backingInt(m.Format.bgra8)});
    send(void, attachment, "setBlendingEnabled:", .{blending});
    // Polychrome texels are premultiplied before filtering.
    // Alpha uses source factor one. Native views overwrite even the alpha.
    send(void, attachment, "setRgbBlendOperation:", .{0});
    send(void, attachment, "setAlphaBlendOperation:", .{0});
    send(void, attachment, "setSourceRGBBlendFactor:", .{if (comptime std.mem.eql(u8, name, "polychrome_sprite")) 1 else 4});
    send(void, attachment, "setSourceAlphaBlendFactor:", .{1});
    send(void, attachment, "setDestinationRGBBlendFactor:", .{5});
    send(void, attachment, "setDestinationAlphaBlendFactor:", .{5});
    send(void, descriptor, "setDepthAttachmentPixelFormat:", .{@backingInt(m.Format.depth32)});
    var err: ?Id = null;
    return send(?Id, device, "newRenderPipelineStateWithDescriptor:error:", .{ descriptor, &err }) orelse {
        m.logError(name, err);
        return error.PipelineCreationFailed;
    };
}

fn depthState(device: Id, write: bool) !Id {
    const desc = try m.new("MTLDepthStencilDescriptor");
    defer m.release(desc);
    send(void, desc, "setDepthCompareFunction:", .{4}); // Greater
    send(void, desc, "setDepthWriteEnabled:", .{write});
    return send(?Id, device, "newDepthStencilStateWithDescriptor:", .{desc}) orelse error.DepthStateCreationFailed;
}

test "Metal shader entry points and overwrite passes" {
    inline for (entries) |kind| {
        try std.testing.expect(std.mem.indexOf(u8, shader_source, " " ++ @tagName(kind) ++ "_vertex(") != null);
        try std.testing.expect(std.mem.indexOf(u8, shader_source, " " ++ @tagName(kind) ++ "_fragment(") != null);
    }
    try std.testing.expect(!Pipeline.native_view.blends() and !Pipeline.opaque_quad.blends() and Pipeline.quad.blends());
}

test "Metal compiles every pipeline on the selected device" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    var pipelines = try Pipelines.init(device);
    defer pipelines.deinit();
}

test "Metal framework descriptors and Foundation strings work without a GPU" {
    const t = std.testing;
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const text = try m.string(shader_source);
    try t.expectEqualStrings(shader_source, m.utf8(text));
    try t.expect((try m.osVersion()).len > 0);
    const descriptor = try m.new("MTLRenderPipelineDescriptor");
    defer m.release(descriptor);
    const attachment = colorAttachment(descriptor);
    m.send(void, attachment, "setPixelFormat:", .{@backingInt(m.Format.bgra8)});
    m.send(void, attachment, "setBlendingEnabled:", .{true});
    m.send(void, attachment, "setRgbBlendOperation:", .{0});
    m.send(void, attachment, "setSourceRGBBlendFactor:", .{4});
    try t.expect(m.send(bool, attachment, "isBlendingEnabled", .{}));
    try t.expectEqual(4, m.send(usize, attachment, "sourceRGBBlendFactor", .{}));
    try t.expectEqual(80, m.send(usize, attachment, "pixelFormat", .{}));
    const desc = try m.new("MTLTextureDescriptor");
    defer m.release(desc);
    m.send(void, desc, "setWidth:", .{1024});
    m.send(void, desc, "setHeight:", .{256});
    try t.expectEqual(@import("../atlas.zig").deviceSize(1024, 256), m.textureSize(desc));
}
