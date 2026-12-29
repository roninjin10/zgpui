//! Zig rewrite under Apache-2.0 of shared cursor, input and GPU helpers in
//! crates/gpui_platform_linux/src/linux/platform.rs.
const std = @import("std");
const p = @import("../platform.zig");
const clip = @import("../clipboard.zig");
const CursorStyle = @import("../style.zig").CursorStyle;
pub const scroll_lines: f32 = 3;
pub const double_click_interval: std.Io.Duration = .fromMilliseconds(400);
pub const double_click_distance = @import("../geometry.zig").px(5);
pub const default_cursor_icon_name = "left_ptr";

pub fn isWithinClickDistance(a: p.Point, b: p.Point) bool {
    return @abs(a.x.value - b.x.value) <= double_click_distance.value and @abs(a.y.value - b.y.value) <= double_click_distance.value;
}
pub fn clipboardImage(item: *const clip.ClipboardItem) ?*const clip.Image {
    for (item.entries()) |*entry| if (entry.* == .image) return &entry.image;
    return null;
}
pub fn cursorStyleToIconNames(style: CursorStyle) []const [:0]const u8 {
    return switch (style) {
        .arrow => &.{default_cursor_icon_name},
        .i_beam => &.{ "text", "xterm" },
        .crosshair => &.{ "crosshair", "cross" },
        .closed_hand => &.{ "closedhand", "grabbing", "hand2" },
        .open_hand => &.{ "openhand", "grab", "hand1" },
        .pointing_hand => &.{ "pointer", "hand", "hand2" },
        .resize_left => &.{ "w-resize", "left_side" },
        .resize_right => &.{ "e-resize", "right_side" },
        .resize_left_right => &.{ "ew-resize", "sb_h_double_arrow" },
        .resize_up => &.{ "n-resize", "top_side" },
        .resize_down => &.{ "s-resize", "bottom_side" },
        .resize_up_down => &.{ "sb_v_double_arrow", "ns-resize" },
        .resize_up_left_down_right => &.{ "size_fdiag", "bd_double_arrow", "nwse-resize" },
        .resize_up_right_down_left => &.{ "size_bdiag", "nesw-resize", "fd_double_arrow" },
        .resize_column => &.{ "col-resize", "sb_h_double_arrow" },
        .resize_row => &.{ "row-resize", "sb_v_double_arrow" },
        .i_beam_cursor_for_vertical_layout => &.{"vertical-text"},
        .operation_not_allowed => &.{ "not-allowed", "crossed_circle" },
        .drag_link => &.{"alias"},
        .drag_copy => &.{"copy"},
        .contextual_menu => &.{"context-menu"},
    };
}

pub fn logCursorIconWarning(message: []const u8, xcursor_path: ?[]const u8) void {
    if (xcursor_path) |path| {
        std.log.warn("{s}. XCURSOR_PATH overrides the default icon search. Check '{s}'", .{ message, path });
    } else std.log.warn("{s}", .{message});
}

pub fn validExecutable(name: []const u8) bool {
    return name.len != 0 and std.mem.findAny(u8, name, "/\x00") == null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

pub const CompositorGpuHint = struct { vendor_id: u32, device_id: u32 };
pub fn deviceNumbers(dev: u64) struct { major: u32, minor: u32 } {
    return .{
        .major = @truncate(((dev >> 8) & 0xfff) | ((dev >> 32) & 0xfffff000)),
        .minor = @truncate((dev & 0xff) | ((dev >> 12) & 0xffffff00)),
    };
}
fn parseId(bytes: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    const raw = if (std.mem.startsWith(u8, trimmed, "0x")) trimmed[2..] else trimmed;
    for (raw) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u32, raw, 16) catch null;
}
fn readId(io: std.Io, dev: u64, key: []const u8) ?u32 {
    const pair = deviceNumbers(dev);
    var path: [128]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/dev/char/{d}:{d}/device/{s}", .{ pair.major, pair.minor, key }) catch return null;
    var buffer: [64]u8 = undefined;
    return parseId(std.Io.Dir.cwd().readFile(io, file, &buffer) catch return null);
}
pub fn compositorGpuHintFromDevT(io: std.Io, dev: u64) ?CompositorGpuHint {
    if (@import("builtin").os.tag == .freebsd) return @import("drm.zig").hint(.{ .id = dev });
    return .{ .vendor_id = readId(io, dev, "vendor") orelse return null, .device_id = readId(io, dev, "device") orelse return null };
}

test "linux dev_t randomized full-width roundtrip and sysfs ids" {
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    for (0..2000) |_| {
        const value = rng.random().int(u64);
        const pair = deviceNumbers(value);
        const major: u64 = pair.major;
        const minor: u64 = pair.minor;
        try std.testing.expectEqual(value, ((major & 0xfff) << 8) | ((major & 0xfffff000) << 32) | (minor & 0xff) | ((minor & 0xffffff00) << 12));
    }
    try std.testing.expectEqual(0x10de, parseId(" 0x10de\n").?);
    try std.testing.expect(parseId("0x_1") == null);
}
test "linux cursor aliases, rectangular click limits, auxiliary paths" {
    for (std.enums.values(CursorStyle)) |style| try std.testing.expect(cursorStyleToIconNames(style).len != 0);
    try std.testing.expect(isWithinClickDistance(.{}, .{ .x = .init(5), .y = .init(-5) }));
    try std.testing.expect(!isWithinClickDistance(.{}, .{ .x = .init(5), .y = .init(5.1) }));
    for ([_][]const u8{ "", ".", "..", "/tmp/x", "x/", "a\x00b" }) |name| try std.testing.expect(!validExecutable(name));
    try std.testing.expect(validExecutable("helper"));
}
