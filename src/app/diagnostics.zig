//! Diagnostic snapshots from GPUI app.rs and window.rs, Apache-2.0.
//! Keep borrowed strings and backend details within the current app read.
const std = @import("std");
const App = @import("../app.zig").App;
const Runtime = @import("../application.zig").Runtime;
const Host = @import("../application/host.zig").Host;
const p = @import("../platform.zig");
const Json = std.json.Stringify;

/// Returns owned JSON bytes. The schema is for debugging and may vary by
/// platform. A leased window is identified without inspecting its contents.
pub fn debugState(cx: *const App, allocator: std.mem.Allocator) ![]u8 {
    const rt = cx.runtime orelse return error.NoApplication;
    return Json.valueAlloc(allocator, Snapshot{ .rt = rt }, .{});
}

fn field(out: *Json, name: []const u8, value: anytype) Json.Error!void {
    try out.objectField(name);
    try out.write(value);
}

fn formatUuid(bytes: [16]u8) [36]u8 {
    const digits = "0123456789abcdef";
    var text: [36]u8 = undefined;
    var j: usize = 0;
    for (bytes, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            text[j] = '-';
            j += 1;
        }
        text[j] = digits[b >> 4];
        text[j + 1] = digits[b & 15];
        j += 2;
    }
    return text;
}

fn writeDisplay(out: *Json, display: p.PlatformDisplay) Json.Error!void {
    try out.beginObject();
    try field(out, "id", display.id().toU64());
    try out.objectField("uuid");
    if (display.uuid()) |bytes| {
        const text = formatUuid(bytes);
        try out.write(&text);
    } else |_| try out.write(null);
    try field(out, "bounds", display.bounds());
    try field(out, "visible_bounds", display.visibleBounds());
    const seconds: ?f64 = if (display.refreshInterval()) |d| @as(f64, @floatFromInt(d.nanoseconds)) / 1e9 else null;
    try field(out, "refresh_interval_seconds", seconds);
    try out.endObject();
}

fn writeWindow(out: *Json, host: *const Host) Json.Error!void {
    const id = @backingInt(host.id);
    if (host.busy or host.closing) return out.write(.{ .id = id, .updating = true });
    const native = host.native;
    const w = host.window;
    try out.beginObject();
    try field(out, "id", id);
    try field(out, "title", native.getTitle());
    try field(out, "bounds", native.bounds());
    const frame = native.windowBounds();
    try field(out, "window_bounds", .{ .kind = @tagName(frame), .bounds = frame.getBounds() });
    try field(out, "content_size", native.contentSize());
    try field(out, "viewport_size", w.viewportSize());
    try field(out, "scale_factor", .{ .cached = w.scaleFactor(), .platform = native.scaleFactor() });
    const cached_id: ?u64 = if (host.last_display) |d| d.toU64() else null;
    const native_id: ?u64 = if (native.display()) |d| d.id().toU64() else null;
    try field(out, "display_id", .{ .cached = cached_id, .platform = native_id });
    try field(out, "active", .{ .cached = w.pointer.active, .platform = native.isActive() });
    try field(out, "hovered", .{ .cached = w.pointer.hovered, .platform = native.isHovered() });
    try field(out, "visibility", .{ .cached = @tagName(host.last_visibility), .platform = @tagName(native.visibility()) });
    try field(out, "appearance", .{ .cached = @tagName(host.last_appearance), .platform = @tagName(native.appearance()) });
    try field(out, "is_fullscreen", native.isFullscreen());
    try field(out, "is_maximized", native.isMaximized());
    try field(out, "mouse_position", .{ .cached = w.pointer.mousePosition(), .platform = native.mousePosition() });
    try field(out, "modifiers", .{ .cached = w.pointer.modifiers, .platform = native.modifiers() });
    try field(out, "cursor_style", w.pointer.cursorStyle());
    try field(out, "frame", .{
        .dirty = w.dirty,
        .needs_present = host.pacer.needs_present,
        .refreshing = w.refreshing,
        .next_frame_callbacks = w.next_frame.items.len,
    });
    try out.objectField("gpu");
    var specs = native.gpuSpecs() catch null;
    if (specs) |*gpu| {
        defer gpu.deinit();
        try out.write(.{
            .is_software_emulated = gpu.is_software_emulated,
            .device_name = gpu.device_name,
            .driver_name = gpu.driver_name,
            .driver_info = gpu.driver_info,
        });
    } else try out.write(null);
    try field(out, "platform", native.debugState());
    try out.endObject();
}

const Snapshot = struct {
    rt: *const Runtime,

    pub fn jsonStringify(self: Snapshot, out: *Json) Json.Error!void {
        const platform = self.rt.platform;
        try out.beginObject();
        try field(out, "compositor", platform.compositorName());
        try field(out, "thermal_state", @tagName(platform.thermalState()));
        try field(out, "power_mode", .{ .cached = @tagName(self.rt.power_mode), .platform = @tagName(platform.powerMode()) });
        try field(out, "window_appearance", @tagName(platform.windowAppearance()));
        try field(out, "cursor_visible", platform.isCursorVisible());
        const active_id: ?u64 = if (platform.activeWindow()) |id| @backingInt(id) else null;
        try field(out, "active_window_id", active_id);
        try out.objectField("window_stack");
        if (platform.windowStack()) |stack| {
            try out.beginArray();
            for (stack) |id| try out.write(@backingInt(id));
            try out.endArray();
        } else try out.write(null);
        const primary_id: ?u64 = if (platform.primaryDisplay()) |d| d.id().toU64() else null;
        try field(out, "primary_display_id", primary_id);
        try out.objectField("displays");
        try out.beginArray();
        for (platform.displays()) |display| try writeDisplay(out, display);
        try out.endArray();
        try out.objectField("windows");
        try out.beginArray();
        for (self.rt.windows.values()) |host| try writeWindow(out, host);
        var opening = self.rt.opening;
        while (opening) |registration| : (opening = registration.previous) {
            try out.write(.{ .id = @backingInt(registration.id), .updating = true });
        }
        try out.endArray();
        try field(out, "platform", platform.debugState());
        try out.endObject();
    }
};
