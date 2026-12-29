//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/display.rs
//! and the XRandR scale and refresh selection in x11/client.rs.
const std = @import("std");
const n = @import("native.zig");
const p = @import("../platform.zig");
const geo = @import("../geometry.zig");
const D = n.Display;
const Id = n.Xid;
const Monitor = extern struct {
    name: Id,
    primary: c_int,
    automatic: c_int,
    noutput: c_int,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    mm_width: c_int,
    mm_height: c_int,
    outputs: [*]Id,
};
const Resources = extern struct { time: Id, config_time: Id, ncrtc: c_int, crtcs: [*]Id, noutput: c_int, outputs: [*]Id, nmode: c_int, modes: [*]Mode };
const Mode = extern struct {
    id: Id,
    width: c_uint,
    height: c_uint,
    clock: c_ulong,
    hstart: c_uint,
    hend: c_uint,
    htotal: c_uint,
    hskew: c_uint,
    vstart: c_uint,
    vend: c_uint,
    vtotal: c_uint,
    name: [*]u8,
    name_len: c_uint,
    flags: c_ulong,
};
const Crtc = extern struct { time: Id, x: c_int, y: c_int, width: c_uint, height: c_uint, mode: Id, rotation: u16, noutput: c_int, outputs: [*]Id };
const Output = extern struct { time: Id, crtc: Id, name: [*]u8, name_len: c_int, mm_width: c_ulong, mm_height: c_ulong, connection: u16 };
extern fn XRRQueryVersion(*D, *c_int, *c_int) c_int;
extern fn XRRGetMonitors(*D, Id, c_int, *c_int) ?[*]Monitor;
extern fn XRRFreeMonitors([*]Monitor) void;
extern fn XRRGetScreenResourcesCurrent(*D, Id) ?*Resources;
extern fn XRRGetScreenResources(*D, Id) ?*Resources;
extern fn XRRFreeScreenResources(*Resources) void;
extern fn XRRGetCrtcInfo(*D, *Resources, Id) ?*Crtc;
extern fn XRRFreeCrtcInfo(*Crtc) void;
extern fn XRRGetOutputPrimary(*D, Id) Id;
extern fn XRRGetOutputInfo(*D, *Resources, Id) ?*Output;
extern fn XRRFreeOutputInfo(*Output) void;

pub const X11Display = struct {
    screen: c_int,
    root: u32,
    frame: p.Bounds,
    interval: std.Io.Duration,
    supports_move: bool = false,
    client_decorations: bool = false,
    pub fn id(self: *const X11Display) p.types.DisplayId {
        return .init(@intCast(self.screen));
    }
    pub fn uuid(_: *const X11Display) ![16]u8 {
        return @splat(0);
    }
    pub fn bounds(self: *const X11Display) p.Bounds {
        return self.frame;
    }
    /// A screen may contain monitors running at different rates.
    pub fn refreshInterval(_: *const X11Display) ?std.Io.Duration {
        return null;
    }
    pub fn init(d: *D, c: *n.Connection, atoms: *const n.Atoms, index: c_int, scale: f32) X11Display {
        const root: u32 = @intCast(n.XRootWindow(d, index));
        var screen: X11Display = .{
            .root = root,
            .screen = index,
            .interval = readRandr(d, root).interval,
            .frame = .{ .size = .init(geo.px(@as(f32, @floatFromInt(n.XDisplayWidth(d, index))) / scale), geo.px(@as(f32, @floatFromInt(n.XDisplayHeight(d, index))) / scale)) },
        };
        const supported = n.property(c, root, atoms._NET_SUPPORTED, 4, false) orelse return screen;
        defer n.free(supported);
        screen.supports_move = std.mem.indexOfScalar(u32, supported.words(), atoms._NET_MOVERESIZE_WINDOW) != null;
        if (std.mem.indexOfScalar(u32, supported.words(), atoms._GTK_FRAME_EXTENTS) != null) {
            var buf: [48]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "_NET_WM_CM_S{d}", .{index}) catch unreachable;
            const atom = n.intern(c, name, true) catch 0;
            if (atom != 0) screen.client_decorations = (n.owner(c, atom) catch 0) != 0;
            for ([_]u32{ atoms._NET_WM_CM_OWNER, atoms._NET_SUPPORTING_WM_CHECK }) |a| {
                const prop = n.property(c, root, a, 33, false) orelse continue;
                defer n.free(prop);
                screen.client_decorations = screen.client_decorations or prop.words().len != 0;
            }
        }
        return screen;
    }
};

pub fn modeRefreshRate(clock: u64, h: u32, v: u32) std.Io.Duration {
    if (h == 0 or v == 0 or clock == 0) return .fromMilliseconds(16);
    const mhz = @as(u128, clock) * 1000 / (@as(u64, h) * v);
    if (mhz == 0) return .fromMilliseconds(16);
    return .fromMicroseconds(@intCast(@max(1, 1_000_000_000 / mhz)));
}

pub fn dpiFactor(width: u32, height: u32, mm_width: u64, mm_height: u64) f32 {
    if (mm_width == 0 or mm_height == 0) return 1;
    const ppmm = @sqrt(@as(f64, @floatFromInt(@as(u64, width) * height)) / (@as(f64, @floatFromInt(mm_width)) * @as(f64, @floatFromInt(mm_height))));
    const s = @max(1, @round(ppmm * (12.0 * 25.4 / 96.0)) / 12);
    return if (s <= 20) @floatCast(s) else 1;
}

const Info = struct { scale: ?f32 = null, interval: std.Io.Duration = .fromMicroseconds(16666) };
fn readRandr(d: *D, root: Id) Info {
    var result: Info = .{};
    var major: c_int = 0;
    var minor: c_int = 0;
    if (XRRQueryVersion(d, &major, &minor) == 0 or (major == 1 and minor < 2)) return result;
    const modern = major > 1 or minor >= 5;
    if (modern) {
        var count: c_int = 0;
        if (XRRGetMonitors(d, root, 1, &count)) |monitors| {
            defer XRRFreeMonitors(monitors);
            for (monitors[0..@intCast(count)]) |m| {
                if (m.mm_width <= 0 or m.mm_height <= 0 or m.width <= 0 or m.height <= 0) continue;
                if (result.scale == null or m.primary != 0) result.scale = dpiFactor(@intCast(m.width), @intCast(m.height), @intCast(m.mm_width), @intCast(m.mm_height));
                if (m.primary != 0) break;
            }
        }
    }
    const current = major > 1 or minor >= 3;
    const resources = (if (current) XRRGetScreenResourcesCurrent(d, root) else XRRGetScreenResources(d, root)) orelse return result;
    defer XRRFreeScreenResources(resources);
    const primary = if (!modern and current) XRRGetOutputPrimary(d, root) else 0;
    var found = false;
    for (resources.crtcs[0..@intCast(resources.ncrtc)]) |id| {
        const crtc = XRRGetCrtcInfo(d, resources, id) orelse continue;
        defer XRRFreeCrtcInfo(crtc);
        if (crtc.mode == 0 or crtc.width == 0 or crtc.height == 0) continue;
        if (!found) for (resources.modes[0..@intCast(resources.nmode)]) |mode| {
            if (mode.id != crtc.mode) continue;
            result.interval = modeRefreshRate(mode.clock, mode.htotal, mode.vtotal);
            found = true;
            break;
        };
        if (modern) break;
        for (crtc.outputs[0..@intCast(crtc.noutput)]) |output| {
            if (result.scale != null and output != primary) continue;
            const info = XRRGetOutputInfo(d, resources, output) orelse continue;
            defer XRRFreeOutputInfo(info);
            if (info.connection != 0 or info.mm_width == 0 or info.mm_height == 0) continue;
            result.scale = dpiFactor(crtc.width, crtc.height, info.mm_width, info.mm_height);
            if (output == primary) return result;
        }
    }
    return result;
}

pub fn resource(d: *D, name: []const u8) ?[]const u8 {
    const database = std.mem.span(n.XResourceManagerString(d) orelse return null);
    var lines = std.mem.tokenizeScalar(u8, database, '\n');
    while (lines.next()) |line| {
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..sep], " \t"), name)) return std.mem.trim(u8, line[sep + 1 ..], " \r\t");
    }
    return null;
}
pub fn chooseScale(override: []const u8, dpi: ?[]const u8, randr: ?f32) !f32 {
    if (std.ascii.eqlIgnoreCase(override, "randr")) return randr orelse 1;
    if (override.len != 0) {
        const value = std.fmt.parseFloat(f32, override) catch return error.InvalidScale;
        if (value <= 0 or !std.math.isNormal(value)) return error.InvalidScale;
        return value;
    }
    if (dpi) |s| {
        const scale = (std.fmt.parseFloat(f32, s) catch 0) / 96;
        if (scale > 0 and std.math.isNormal(scale)) return scale;
    }
    return randr orelse 1;
}
pub fn scaleFactor(d: *D, index: c_int) !f32 {
    const override = if (n.getenv("GPUI_X11_SCALE_FACTOR")) |v| std.mem.span(v) else "";
    return chooseScale(override, resource(d, "Xft.dpi"), readRandr(d, n.XRootWindow(d, index)).scale);
}
test "X11 scale precedence, quantization and refresh degeneracies" {
    try std.testing.expectEqual(1.5, try chooseScale("", "144", 2));
    try std.testing.expectEqual(2, try chooseScale("RANDR", "144", 2));
    try std.testing.expectEqual(1.25, try chooseScale("1.25", "144", 2));
    for ([_][]const u8{ "0", "-1", "1e-42", "xx", "inf", "NaN" }) |s| try std.testing.expectError(error.InvalidScale, chooseScale(s, null, null));
    try std.testing.expectEqual(2, dpiFactor(3840, 2160, 508, 286));
    try std.testing.expectEqual(1, dpiFactor(3840, 2160, 1, 1));
    try std.testing.expectEqual(16666, modeRefreshRate(148500000, 2200, 1125).toMicroseconds());
    try std.testing.expectEqual(16000, modeRefreshRate(1, 65535, 65535).toMicroseconds());
    var monitor: X11Display = .{ .screen = 3, .frame = .{}, .root = 42, .interval = .zero };
    const display = p.PlatformDisplay.init(&monitor);
    try std.testing.expectEqual(3, display.id().toU64());
    try std.testing.expectEqual(null, display.refreshInterval());
    try std.testing.expectEqual(@as([16]u8, @splat(0)), try display.uuid());
}
