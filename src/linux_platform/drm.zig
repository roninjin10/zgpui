//! Optional compositor GPU preference on FreeBSD. libdrm knows how to
//! resolve its native dev_t and DRI3 descriptors without Linux sysfs.
//! The stable libdrm 2 ABI is declared in xf86drm.h. Neither the borrowed
//! descriptor nor the PCI data outlives the call.
const std = @import("std");
const Hint = @import("helpers.zig").CompositorGpuHint;

const PciInfo = extern struct {
    vendor_id: u16,
    device_id: u16,
    subvendor_id: u16,
    subdevice_id: u16,
    revision_id: u8,
};

const Device = extern struct {
    nodes: ?*anyopaque,
    available_nodes: c_int,
    bus_type: c_int,
    bus_info: ?*anyopaque,
    device_info: ?*anyopaque,

    fn pciHint(self: *const Device) ?Hint {
        const drm_bus_pci = 0;
        if (self.bus_type != drm_bus_pci) return null;
        const info: *const PciInfo = @ptrCast(@alignCast(self.device_info orelse return null));
        return .{ .vendor_id = info.vendor_id, .device_id = info.device_id };
    }
};
const Api = struct {
    GetDevice2: *const fn (c_int, u32, *?*Device) callconv(.c) c_int,
    GetDeviceFromDevId: *const fn (u64, u32, *?*Device) callconv(.c) c_int,
    FreeDevice: *const fn (*?*Device) callconv(.c) void,
};

pub const Source = union(enum) { fd: i32, id: u64 };
pub fn hint(source: Source) ?Hint {
    var library = @import("native.zig").Library(Api, "libdrm.so.2", "drm").init() catch return null;
    defer library.deinit();
    var device: ?*Device = null;
    const result = switch (source) {
        .fd => |fd| library.api.GetDevice2(fd, 0, &device),
        .id => |id| library.api.GetDeviceFromDevId(id, 0, &device),
    };
    if (result != 0 or device == null) return null;
    defer library.api.FreeDevice(&device);
    return device.?.pciHint();
}

test "DRM hints read only the PCI variant of the native device union" {
    const t = std.testing;
    var info: PciInfo = .{ .vendor_id = 0x1002, .device_id = 0x73bf, .subvendor_id = 0x1234, .subdevice_id = 0x5678, .revision_id = 1 };
    var device: Device = .{ .nodes = null, .available_nodes = 0, .bus_type = 0, .bus_info = null, .device_info = null };
    try t.expect(device.pciHint() == null);
    device.device_info = &info;
    try t.expectEqual(Hint{ .vendor_id = 0x1002, .device_id = 0x73bf }, device.pciHint().?);
    for (1..5) |bus| {
        device.bus_type = @intCast(bus);
        try t.expect(device.pciHint() == null);
    }
}
