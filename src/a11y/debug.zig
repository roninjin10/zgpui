//! Inspect the last complete tree and its provenance. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/window/a11y/debug.rs at 8033604e6b36.
const std = @import("std");
const types = @import("types.zig");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Json = std.json.Stringify;
pub const NodeCreator = tree.NodeCreator;
pub const NodeDebugInfo = tree.NodeDebugInfo;

pub const FrameDebugInfo = struct {
    viewport_size: types.Size = .{},
    scale_factor: f32 = 0,
    tab_stop_count: usize = 0,
    /// Supply the window's local UTC offset at capture time. Default is UTC.
    utc_offset_minutes: i16 = 0,
};

const CapturedFrame = struct {
    rendered_at: [29]u8,
    frame_number: u64,
    window_title: ?[]const u8,
    node_count: usize,
    tab_stop_count: usize,
    viewport_size: struct { width: f32, height: f32 },
    scale_factor: f32,
};

/// Updating a capture retains an immutable tree independently of the adapter.
/// The frame title is arena-owned by that tree, even if changed mid-frame.
pub const A11yDebug = struct {
    last_tree_update: ?tree.TreeUpdate = null,
    last_gpui_focus: ?types.NodeId = null,
    last_active_descendant: ?types.NodeId = null,
    frame_number: u64 = 0,
    last_frame: ?CapturedFrame = null,

    pub fn deinit(self: *A11yDebug) void {
        if (self.last_tree_update) |*update| update.deinit();
        self.* = undefined;
    }

    pub fn capture(
        self: *A11yDebug,
        update: tree.TreeUpdate,
        gpui_focus: ?types.NodeId,
        active_descendant: ?types.NodeId,
        frame_title: ?[]const u8,
        frame: FrameDebugInfo,
        now: std.Io.Timestamp,
    ) void {
        const retained = update.clone();
        if (self.last_tree_update) |*old| old.deinit();
        self.last_tree_update = retained;
        self.last_gpui_focus = gpui_focus;
        self.last_active_descendant = active_descendant;
        self.frame_number += 1;
        self.last_frame = .{
            .rendered_at = formatTimestamp(now, frame.utc_offset_minutes),
            .frame_number = self.frame_number,
            .window_title = frame_title,
            .node_count = update.nodes.len,
            .tab_stop_count = frame.tab_stop_count,
            .viewport_size = .{ .width = frame.viewport_size.width.value, .height = frame.viewport_size.height.value },
            .scale_factor = frame.scale_factor,
        };
    }

    /// Caller owns the result. No captured frame is distinct from an empty tree.
    pub fn toJson(self: *const A11yDebug, allocator: Allocator) !?[]u8 {
        const update = self.last_tree_update orelse return null;
        var buffer = std.Io.Writer.Allocating.init(allocator);
        defer buffer.deinit();
        var out: Json = .{ .writer = &buffer.writer, .options = .{ .whitespace = .indent_2 } };
        self.writeJson(update, &out) catch return error.OutOfMemory;
        return try buffer.toOwnedSlice();
    }

    fn writeJson(self: *const A11yDebug, update: tree.TreeUpdate, out: *Json) Json.Error!void {
        try out.beginObject();
        try reference(out, update, "root", update.tree.root);
        try reference(out, update, "gpui_focus", self.last_gpui_focus);
        try reference(out, update, "active_descendant_focus", self.last_active_descendant);
        try out.objectField("frame");
        const frame = &self.last_frame.?;
        try out.beginObject();
        try field(out, "rendered_at", frame.rendered_at[0..]);
        try field(out, "frame_number", frame.frame_number);
        try field(out, "window_title", frame.window_title);
        try field(out, "node_count", frame.node_count);
        try field(out, "tab_stop_count", frame.tab_stop_count);
        try out.objectField("viewport_size");
        try out.beginObject();
        try field(out, "width", frame.viewport_size.width);
        try field(out, "height", frame.viewport_size.height);
        try out.endObject();
        try field(out, "scale_factor", frame.scale_factor);
        try out.endObject();
        try out.objectField("nodes");
        try out.beginObject();
        for (update.nodes, 0..) |*entry, index| {
            var key: [16]u8 = undefined;
            try out.objectField(ephemeralId(&key, index));
            try nodeToJson(out, update, entry);
        }
        try out.endObject();
        try out.endObject();
    }
};

fn reference(out: *Json, update: tree.TreeUpdate, name: []const u8, id: ?types.NodeId) !void {
    try out.objectField(name);
    var key: [16]u8 = undefined;
    if (id) |value| {
        if (update.indexOf(value)) |index| return out.write(ephemeralId(&key, index));
    }
    try out.write(null);
}

fn field(out: *Json, name: []const u8, value: anytype) !void {
    try out.objectField(name);
    switch (@typeInfo(@TypeOf(value))) {
        .float => if (!std.math.isFinite(value)) return out.write(null),
        .@"enum" => return variant(out, value),
        else => {},
    }
    try out.write(value);
}

fn variant(out: *Json, value: anytype) !void {
    var buffer: [64]u8 = undefined;
    var length: usize = 0;
    var upper = true;
    for (@tagName(value)) |c| {
        if (c == '_') {
            upper = true;
        } else {
            buffer[length] = if (upper) std.ascii.toUpper(c) else c;
            length += 1;
            upper = false;
        }
    }
    try out.write(buffer[0..length]);
}

fn nodeToJson(out: *Json, update: tree.TreeUpdate, entry: *const tree.NodeEntry) !void {
    const node = &entry.node;
    try out.beginObject();
    var decimal: [20]u8 = undefined;
    try field(out, "accesskit_id", std.fmt.bufPrint(&decimal, "{d}", .{entry.id}) catch unreachable);
    if (node.children.len > 0) {
        try out.objectField("children");
        try out.beginArray();
        for (node.children) |id| {
            var key: [16]u8 = undefined;
            if (update.indexOf(id)) |index| {
                try out.write(ephemeralId(&key, index));
            } else try out.write(std.fmt.bufPrint(&decimal, "{d}", .{id}) catch unreachable);
        }
        try out.endArray();
    }
    if (tree.debug_enabled) {
        if (entry.info) |info| {
            inline for (.{ "element_id", "view", "source_location" }) |name| {
                if (@field(info.creator, name)) |v| try field(out, name, v);
            }
            if (info.synthetic) try field(out, "synthetic", true);
        }
    }
    try out.objectField("aria");
    try out.beginObject();
    try field(out, "role", node.role);
    if (node.actions.count() != 0) {
        try out.objectField("on_action");
        try out.beginArray();
        var actions = node.actions.iterator();
        while (actions.next()) |action| try variant(out, action);
        try out.endArray();
    }
    inline for (.{
        "label",         "description",       "value",             "keyboard_shortcut",  "access_key",   "placeholder",
        "tooltip",       "role_description",  "selected",          "expanded",           "toggled",      "orientation",
        "numeric_value", "min_numeric_value", "max_numeric_value", "numeric_value_step", "level",        "position_in_set",
        "size_of_set",   "row_index",         "column_index",      "row_count",          "column_count",
    }) |name| {
        if (@field(node, name)) |v| try field(out, name, v);
    }
    try out.endObject();
    try out.endObject();
}

/// Bijective base 26, using a zero-based index. All usize values fit.
pub fn ephemeralId(buffer: *[16]u8, index: usize) []const u8 {
    var i = index;
    var start: usize = buffer.len;
    while (true) {
        start -= 1;
        buffer[start] = 'a' + @as(u8, @intCast(i % 26));
        if (i < 26) return buffer[start..];
        i = i / 26 - 1;
    }
}

fn formatTimestamp(now: std.Io.Timestamp, offset_minutes: i16) [29]u8 {
    const minutes = std.math.clamp(offset_minutes, -1439, 1439);
    const local = now.addDuration(.fromSeconds(@as(i64, minutes) * 60));
    const millis: u64 = @intCast(std.math.clamp(local.toMilliseconds(), 0, 253402300799999));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = millis / 1000 };
    const date = epoch.getEpochDay().calculateYearDay();
    const day = date.calculateMonthDay();
    const time = epoch.getDaySeconds();
    var result: [29]u8 = undefined;
    _ = std.fmt.bufPrint(&result, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}{c}{d:0>2}:{d:0>2}", .{
        date.year,                 @backingInt(day.month),      day.day_index + 1, time.getHoursIntoDay(),
        time.getMinutesIntoHour(), time.getSecondsIntoMinute(), millis % 1000,     @as(u8, if (minutes < 0) '-' else '+'),
        @abs(minutes) / 60,        @abs(minutes) % 60,
    }) catch unreachable;
    return result;
}

test "a11y ephemeral IDs and RFC3339 capture time" {
    var buf: [16]u8 = undefined;
    for ([_]usize{ 0, 25, 26, 27, 701, 702 }, [_][]const u8{ "a", "z", "aa", "ab", "zz", "aaa" }) |i, expected| {
        try std.testing.expectEqualStrings(expected, ephemeralId(&buf, i));
    }
    const date = formatTimestamp(.{ .nanoseconds = 1709251199123000000 }, -480);
    try std.testing.expectEqualStrings("2024-02-29T15:59:59.123-08:00", &date);
}
