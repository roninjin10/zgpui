//! Adapter selection, diagnostics and recovery. Zig rewrite under Apache-2.0
//! of crates/gpui_renderer_d3d11/src/{directx_devices,directx_renderer,
//! gpui_renderer_d3d11}.rs, zed-industries/gpui 8033604e.
const std = @import("std");
const n = @import("native.zig");
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;

/// Automatic selection follows DXGI enumeration order. WARP allows
/// deterministic CPU-only Windows CI even when hardware is present.
pub const AdapterPreference = enum { automatic, warp };
pub const FeatureLevel = enum(u32) { d3d10_1 = 0xa100, d3d11_0 = 0xb000, d3d11_1 = 0xb100 };
const levels = [_]u32{ 0xb100, 0xb000, 0xa100 };

/// D3D10_REQ_TEXTURE2D_U_OR_V_DIMENSION and its D3D11 counterpart.
/// Also accepts higher feature levels from an externally supplied device.
pub fn textureLimit(feature_level: u32) i32 {
    return if (feature_level < @backingInt(FeatureLevel.d3d11_0)) 8192 else 16384;
}

fn debugAvailable() bool {
    if (!n.debug) return false;
    var queue: ?*n.Object = null;
    defer n.drop(&queue);
    return n.DXGIGetDebugInterface1(0, &n.iid_info_queue, &queue) >= 0 and queue != null;
}

fn factory(debug: bool) !*n.Factory {
    var out: ?*n.Factory = null;
    return n.created(n.CreateDXGIFactory2(@intFromBool(debug), &n.iid_factory, &out), &out);
}

pub const DirectXDevices = struct {
    adapter: *n.Adapter,
    dxgi_factory: *n.Factory,
    device: *n.Device,
    device_context: *n.Context,
    feature_level: FeatureLevel,

    pub fn init(preference: AdapterPreference) !DirectXDevices {
        if (!n.windows) return error.UnsupportedPlatform;
        var debug = debugAvailable();
        const dxgi = factory(debug) catch |err| blk: {
            if (!debug) return err;
            debug = false;
            break :blk try factory(false);
        };
        defer dxgi.release();
        if (preference == .automatic) {
            var index: u32 = 0;
            while (true) : (index += 1) {
                var out: ?*n.Adapter = null;
                const adapter = n.created(dxgi.v.enum_adapters1(dxgi, index, &out), &out) catch |err| switch (err) {
                    error.DxgiNotFound => break,
                    else => return err,
                };
                defer adapter.release();
                if (tryAdapter(dxgi, adapter, debug)) |devices| return devices else |err| {
                    std.log.debug("Skipping DXGI adapter {d} ({s})", .{ index, @errorName(err) });
                }
            }
        }
        var out: ?*n.Adapter = null;
        const warp = try n.created(dxgi.v.enum_warp_adapter(dxgi, &n.iid_adapter, &out), &out);
        defer warp.release();
        return tryAdapter(dxgi, warp, debug);
    }

    fn tryAdapter(dxgi: *n.Factory, adapter: *n.Adapter, debug: bool) !DirectXDevices {
        return create(dxgi, adapter, debug) catch |err| {
            if (!debug) return err;
            // DXGI's debug component can be installed without the D3D layer.
            return create(dxgi, adapter, false);
        };
    }

    fn create(dxgi: *n.Factory, adapter: *n.Adapter, debug: bool) !DirectXDevices {
        var device: ?*n.Device = null;
        var context: ?*n.Context = null;
        errdefer n.drop(&device);
        errdefer n.drop(&context);
        var level: u32 = 0;
        const flags: u32 = if (debug) 0x22 else 0x20; // BGRA support, optional debug
        try n.check(n.D3D11CreateDevice(adapter, 0, null, flags, &levels, levels.len, 7, &device, &level, &context));
        const d = device orelse return error.MissingComObject;
        var structured: i32 = 0;
        // D3D11_FEATURE_D3D10_X_HARDWARE_OPTIONS, including shader model 4.x.
        try n.check(d.v.check_feature_support(d, 4, &structured, @sizeOf(i32)));
        if (structured == 0) return error.StructuredBuffersUnsupported;
        const ctx = context orelse return error.MissingComObject;
        return .{
            .adapter = adapter.retain(),
            .dxgi_factory = dxgi.retain(),
            .device = d,
            .device_context = ctx,
            .feature_level = @fromBackingInt(level),
        };
    }

    pub fn clone(self: DirectXDevices) DirectXDevices {
        return .{
            .adapter = self.adapter.retain(),
            .dxgi_factory = self.dxgi_factory.retain(),
            .device = self.device.retain(),
            .device_context = self.device_context.retain(),
            .feature_level = self.feature_level,
        };
    }

    pub fn deinit(self: *DirectXDevices) void {
        self.device_context.release();
        self.device.release();
        self.adapter.release();
        self.dxgi_factory.release();
        self.* = undefined;
    }

    pub fn checkDevice(self: DirectXDevices) !void {
        try n.check(self.device.v.get_device_removed_reason(self.device));
    }

    pub fn reportLiveObjects(self: DirectXDevices) void {
        if (n.debug) {
            const debug = self.device.query(n.Debug, &n.iid_debug) catch return;
            defer debug.release();
            _ = debug.v.report_live_device_objects(debug, 2);
        }
    }

    pub fn gpuSpecs(self: DirectXDevices, allocator: Allocator) !GpuSpecs {
        var desc: n.AdapterDesc = undefined;
        try n.check(self.adapter.v.get_desc1(self.adapter, &desc));
        var version: i64 = 0;
        const status = self.adapter.v.check_interface_support(self.adapter, &n.iid_dxgi_device, &version);
        return GpuSpecs.init(allocator, desc, if (status >= 0) @bitCast(version) else null);
    }
};

/// Owned names and version, including the numeric fallback for an unknown vendor.
pub const GpuSpecs = struct {
    allocator: Allocator,
    is_software_emulated: bool,
    device_name: []const u8,
    driver_name: []const u8,
    driver_info: []const u8,

    fn init(allocator: Allocator, desc: n.AdapterDesc, version: ?u64) !GpuSpecs {
        const name = try adapterName(allocator, &desc.description);
        errdefer allocator.free(name);
        const driver = try switch (desc.vendor_id) {
            0x10de => allocator.dupe(u8, "NVIDIA Corporation"),
            0x1002 => allocator.dupe(u8, "AMD Corporation"),
            0x8086 => allocator.dupe(u8, "Intel Corporation"),
            else => std.fmt.allocPrint(allocator, "Unknown Vendor (ID: 0x{X})", .{desc.vendor_id}),
        };
        errdefer allocator.free(driver);
        return .{
            .allocator = allocator,
            .is_software_emulated = desc.flags & 2 != 0,
            .device_name = name,
            .driver_name = driver,
            .driver_info = if (version) |v|
                try std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ v >> 48, v >> 32 & 0xffff, v >> 16 & 0xffff, v & 0xffff })
            else
                try allocator.dupe(u8, "Unknown Driver"),
        };
    }

    /// Move this result into the platform contract. That contract borrows
    /// driver_name, so supply window-owned storage that outlives the result.
    pub fn intoPlatform(self: *GpuSpecs, driver_storage: *[32]u8) @import("../platform.zig").GpuSpecs {
        const name = driver_storage[0..self.driver_name.len];
        @memcpy(name, self.driver_name);
        self.allocator.free(self.driver_name);
        const result = @import("../platform.zig").GpuSpecs{
            .allocator = self.allocator,
            .is_software_emulated = self.is_software_emulated,
            .device_name = self.device_name,
            .driver_name = name,
            .driver_info = self.driver_info,
        };
        self.* = undefined;
        return result;
    }

    pub fn deinit(self: *GpuSpecs) void {
        self.allocator.free(self.device_name);
        self.allocator.free(self.driver_name);
        self.allocator.free(self.driver_info);
        self.* = undefined;
    }
};

fn adapterName(allocator: Allocator, description: *const [128]u16) ![]u8 {
    var buffer: [128 * 3]u8 = undefined;
    var length: usize = 0;
    const units = std.mem.trim(u16, description, &.{0});
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        var point: u21 = units[i];
        if (std.unicode.utf16IsHighSurrogate(units[i]) and i + 1 < units.len and std.unicode.utf16IsLowSurrogate(units[i + 1])) {
            point = std.unicode.utf16DecodeSurrogatePair(units[i..][0..2]) catch unreachable;
            i += 1;
        } else if (point >= 0xd800 and point <= 0xdfff) point = 0xfffd;
        length += std.unicode.utf8Encode(point, buffer[length..]) catch unreachable;
    }
    return allocator.dupe(u8, buffer[0..length]);
}

pub fn sleep(delay: Duration) void {
    if (n.windows) n.Sleep(@intCast(delay.toMilliseconds()));
}

/// Five attempts. The frame monitor additionally waits 350 ms before the
/// first device creation, avoiding an empty window after driver restart.
pub fn retry(comptime T: type, args: anytype, comptime action: anytype, comptime wait: anytype) !T {
    for (0..5) |attempt| {
        if (attempt != 0) wait(Duration.fromMilliseconds(@intCast(100 + attempt * 10)));
        return @call(.auto, action, args) catch |err| {
            if (attempt == 4) return err;
            continue;
        };
    }
    unreachable;
}

test "d3d11 adapter strings replace invalid UTF-16 and preserve driver version words" {
    var desc = std.mem.zeroes(n.AdapterDesc);
    desc.description[0..4].* = .{ 'X', 0xd800, 0xd83d, 0xde00 };
    desc.vendor_id = 0xabcd;
    desc.flags = 2;
    var specs = try GpuSpecs.init(std.testing.allocator, desc, 0xf00000010002ffff);
    defer specs.deinit();
    try std.testing.expectEqualStrings("X�😀", specs.device_name);
    try std.testing.expectEqualStrings("61440.1.2.65535", specs.driver_info);
    try std.testing.expectEqualStrings("Unknown Vendor (ID: 0xABCD)", specs.driver_name);
    try std.testing.expect(specs.is_software_emulated);
    desc.vendor_id = 0xffffffff;
    var maximum = try GpuSpecs.init(std.testing.allocator, desc, null);
    var storage: [32]u8 = undefined;
    var platform = maximum.intoPlatform(&storage);
    defer platform.deinit();
    try std.testing.expectEqualStrings("Unknown Vendor (ID: 0xFFFFFFFF)", platform.driver_name);
    desc.vendor_id = 0x10de;
    var fallback = try GpuSpecs.init(std.testing.allocator, desc, null);
    defer fallback.deinit();
    try std.testing.expectEqualStrings("NVIDIA Corporation", fallback.driver_name);
    try std.testing.expectEqualStrings("Unknown Driver", fallback.driver_info);
}

test "d3d11 recovery retries preserve final failure and stop on first success" {
    const Attempts = struct {
        var calls: u32 = 0;
        var ms: i64 = 0;
        fn attempt(succeed: u32) !u32 {
            calls += 1;
            if (calls == succeed) return calls;
            return if (calls == 5) error.LastFailure else error.Temporary;
        }
        fn wait(duration: Duration) void {
            ms += duration.toMilliseconds();
        }
    };
    try std.testing.expectError(error.LastFailure, retry(u32, .{@as(u32, 6)}, Attempts.attempt, Attempts.wait));
    try std.testing.expectEqual(500, Attempts.ms);
    Attempts.calls = 0;
    Attempts.ms = 0;
    try std.testing.expectEqual(3, try retry(u32, .{@as(u32, 3)}, Attempts.attempt, Attempts.wait));
    try std.testing.expectEqual(230, Attempts.ms);
}
