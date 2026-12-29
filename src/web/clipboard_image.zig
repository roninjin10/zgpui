//! Browser ClipboardItem representations. Preserve the exact type key for
//! getType, including the optional Web Custom Formats "web " prefix.
const std = @import("std");
const c = @import("../clipboard.zig");
const p = @import("../platform.zig");
const s = @import("../scheduler.zig");
const h = @import("host.zig");
const q = @import("pending.zig");
const A = std.mem.Allocator;
const Str = []const u8;
pub fn parse(a: A, key: Str) !?c.ImageFormat {
    return c.ImageFormat.fromMimeType(a, if (std.mem.startsWith(u8, key, "web ")) key[4..] else key);
}
pub const Entries = struct {
    list: std.ArrayList(c.ClipboardEntry) = .empty,
    pub fn deinit(self: *Entries, a: A) void {
        for (self.list.items) |*entry| entry.deinit();
        self.list.deinit(a);
        self.* = .{};
    }
    pub fn add(self: *Entries, a: A, key: Str, bytes: Str) !void {
        if (bytes.len == 0) return;
        try self.list.ensureUnusedCapacity(a, 1);
        if (std.mem.eql(u8, key, "text/plain")) {
            self.list.appendAssumeCapacity(.{ .string = try .init(a, bytes) });
        } else {
            var format = try parse(a, key) orelse return;
            defer format.deinit();
            self.list.appendAssumeCapacity(.{ .image = try .fromBytes(a, format, bytes) });
        }
    }
    pub fn item(self: *Entries, a: A) !?c.ClipboardItem {
        if (self.list.items.len == 0) return null;
        return try c.ClipboardItem.init(a, self.list.items);
    }
};
const Read = struct {
    a: A,
    pending: q.Pending,
    entries: Entries = .{},
    result: ?c.ClipboardReadResult = null,
    fn dispatch(raw: *anyopaque, op: h.Event, packet: h.Packet) !bool {
        const self: *Read = @ptrCast(@alignCast(raw));
        if (self.result != null) return false;
        switch (op) {
            .clip_text => try self.entries.add(self.a, "text/plain", packet.text),
            .clip_image => try self.entries.add(self.a, packet.text, packet.data),
            .clip_complete => self.result = switch (packet.flags) {
                0 => .{ .success = try self.entries.item(self.a) },
                1 => .{ .failure = .unavailable },
                2 => .{ .failure = try .initDenied(self.a, packet.text) },
                else => .{ .failure = .unsupported_content },
            },
            else => return error.UnknownClipboardResponse,
        }
        return true;
    }
    fn deinit(self: *Read) void {
        if (self.result) |*result| result.deinit() else if (self.pending.owner) |hub| hub.host.send(.clipboard_cancel, .{ .id = self.pending.id });
        self.pending.deinit();
        self.entries.deinit(self.a);
        self.a.destroy(self);
    }
};
const Future = struct {
    pub const Output = c.ClipboardReadResult;
    state: *Read,
    pub fn poll(self: *Future, w: s.Waker) s.Poll(Output) {
        if (self.state.result) |result| {
            self.state.result = .{ .success = null };
            return .{ .ready = result };
        }
        if (self.state.pending.failed) |err| return .{ .failed = err };
        self.state.pending.wait(w);
        return .pending;
    }
    pub fn deinit(self: *Future) void {
        self.state.deinit();
    }
};
pub fn begin(hub: *q.Hub, executor: @import("../executor.zig").ForegroundExecutor, prefs: *const c.ClipboardImagePreferences) !p.ClipboardTask {
    const state = try hub.a.create(Read);
    state.* = .{ .a = hub.a, .pending = .{ .context = state, .deliver = Read.dispatch } };
    errdefer state.deinit();
    const id = try hub.add(&state.pending);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(hub.a);
    for (prefs.formats()) |format| {
        try list.appendSlice(hub.a, format.mimeType());
        try list.append(hub.a, '\n');
    }
    // read() must begin synchronously during user activation.
    if (hub.host.call(.clipboard_read, .{ .id = id, .text = list.items }) == 0) return error.ClipboardUnavailable;
    return executor.spawn(Future{ .state = state });
}
test "web: custom clipboard image MIME and mixed paste order" {
    const a = std.testing.allocator;
    var list = Entries{};
    defer list.deinit(a);
    try list.add(a, "text/plain", "one");
    try list.add(a, "web image/custom", "");
    try list.add(a, "web image/custom", "bytes");
    var item = (try list.item(a)).?;
    defer item.deinit();
    try std.testing.expectEqual(2, item.entries().len);
    try std.testing.expectEqualStrings("image/custom", item.entries()[1].image.image_format.mimeType());
}
