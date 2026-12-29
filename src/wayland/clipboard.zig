//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland/
//! clipboard.rs and client.rs selection, file drop and drag dispatch.
const std = @import("std");
const sys = std.os.linux;
const Allocator = std.mem.Allocator;
const clip = @import("../clipboard.zig");
const ev = @import("../interactive.zig");
const p = @import("../platform.zig");
const w = @import("protocol.zig");
const n = @import("native.zig");
const point = @import("input.zig").point;
const Item = clip.ClipboardItem;
const text_types = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };
const files = "text/uri-list";
const timeout: std.Io.Duration = .fromSeconds(4);
const eql = std.mem.eql;
fn image(item: *const Item) ?*const clip.Image {
    for (item.entries()) |*entry| if (entry.* == .image) return &entry.image;
    return null;
}
fn isText(mime: []const u8, read: bool) bool {
    for (text_types[0..if (read) @as(usize, 2) else 3]) |text| if (eql(u8, mime, text)) return true;
    return false;
}
pub fn fileUriList(a: Allocator, paths: ev.FileDragPaths) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const hex = "0123456789ABCDEF";
    for (paths.entries()) |path| {
        if (!std.mem.startsWith(u8, path.path, "/")) continue;
        try out.appendSlice(a, "file://");
        for (path.path) |byte| {
            if (byte <= 32 or byte >= 127 or std.mem.findScalar(u8, "\"#%<>?\x60{}", byte) != null) {
                try out.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
            } else try out.append(a, byte);
        }
        try out.appendSlice(a, "\r\n");
    }
    return out.toOwnedSlice(a);
}
pub fn parseUris(a: Allocator, bytes: []const u8) !ev.ExternalPaths {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |path| a.free(path);
        paths.deinit(a);
    }
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const uri = std.mem.trim(u8, line, " \t\r");
        if (!std.ascii.startsWithIgnoreCase(uri, "file:")) continue;
        var path = uri[5..];
        if (std.mem.startsWith(u8, path, "//")) {
            path = path[2..];
            const slash = std.mem.findScalar(u8, path, '/') orelse continue;
            if (slash != 0 and !std.ascii.eqlIgnoreCase(path[0..slash], "localhost")) continue;
            path = path[slash..];
        }
        if (!std.mem.startsWith(u8, path, "/")) continue;
        path = path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len];
        var decoded: std.ArrayList(u8) = .empty;
        defer decoded.deinit(a);
        var i: usize = 0;
        while (i < path.len) : (i += 1) {
            if (path[i] == '%' and i + 2 < path.len) {
                const value = std.fmt.parseInt(u8, path[i + 1 ..][0..2], 16) catch {
                    try decoded.append(a, '%');
                    continue;
                };
                try decoded.append(a, value);
                i += 2;
            } else try decoded.append(a, path[i]);
        }
        if (std.mem.findScalar(u8, decoded.items, 0) != null) continue;
        try paths.ensureUnusedCapacity(a, 1);
        paths.appendAssumeCapacity(try decoded.toOwnedSlice(a));
    }
    return .init(try paths.toOwnedSlice(a));
}
/// LinuxPlatform polls a single backend descriptor. During a drag or copy,
/// fold the nonblocking pipes into that descriptor alongside the display.
/// Registrations are removed explicitly since the sender can retain a dup.
const Watch = struct {
    set: ?i32 = null,

    fn add(self: *Watch, set: i32, fd: i32, events: u32) bool {
        if (self.set != null) return true;
        var entry: sys.epoll_event = .{ .events = events, .data = .{ .u64 = 0 } };
        if (sys.epoll_ctl(set, sys.EPOLL.CTL_ADD, fd, &entry) != 0) return false;
        self.set = set;
        return true;
    }
    fn remove(self: Watch, fd: i32) void {
        if (self.set) |set| _ = sys.epoll_ctl(set, sys.EPOLL.CTL_DEL, fd, null);
    }
};
const Reader = struct {
    fd: i32,
    watch: Watch = .{},
    bytes: std.ArrayList(u8) = .empty,
    deadline: std.Io.Timestamp,
    fn init(obj: w.Obj, primary: bool, mime: [:0]const u8) !Reader {
        var fds: [2]i32 = undefined;
        if (sys.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        defer n.close(fds[1]);
        errdefer n.close(fds[0]);
        try n.nonblocking(fds[0]);
        w.send(obj, if (primary) 0 else 1, &.{ .{ .s = mime.ptr }, .{ .h = fds[1] } });
        return .{ .fd = fds[0], .deadline = n.now().addDuration(timeout) };
    }
    fn deinit(self: *Reader, a: Allocator) void {
        self.watch.remove(self.fd);
        n.close(self.fd);
        self.bytes.deinit(a);
    }
    fn pump(self: *Reader, a: Allocator) !bool {
        var buffer: [16384]u8 = undefined;
        for (0..32) |_| {
            if (n.now().nanoseconds >= self.deadline.nanoseconds) return error.TransferTimeout;
            const count = sys.read(self.fd, &buffer, buffer.len);
            switch (sys.errno(count)) {
                .INTR => continue,
                .AGAIN => return false,
                .SUCCESS => {},
                else => return error.ReadFailed,
            }
            if (count == 0) return true;
            try self.bytes.appendSlice(a, buffer[0..count]);
            // The upstream timeout is an inactivity timeout, even for a
            // selection delivered in many small writes.
            self.deadline = n.now().addDuration(timeout);
        }
        return false;
    }
};
const Transfer = struct {
    fd: i32,
    watch: Watch = .{},
    bytes: []u8,
    offset: usize = 0,
    fn deinit(self: Transfer, a: Allocator) void {
        self.watch.remove(self.fd);
        n.close(self.fd);
        a.free(self.bytes);
    }
    fn pump(self: *Transfer) bool {
        // An application may leave SIGPIPE at its default disposition. A
        // cancelled paste must not kill the UI. Mask it only on this thread,
        // preserving a signal that was already pending before our write.
        var blocked = sys.sigemptyset();
        sys.sigaddset(&blocked, .PIPE);
        var previous: sys.sigset_t = undefined;
        if (sys.sigprocmask(sys.SIG.BLOCK, &blocked, &previous) != 0) return true;
        defer _ = sys.sigprocmask(sys.SIG.SETMASK, &previous, null);
        var pending: sys.sigset_t = undefined;
        if (sys.syscall2(.rt_sigpending, @intFromPtr(&pending), @sizeOf(sys.sigset_t)) != 0) return true;
        while (self.offset < self.bytes.len) {
            const b = self.bytes[self.offset..];
            const count = sys.write(self.fd, b.ptr, b.len);
            switch (sys.errno(count)) {
                .INTR => continue,
                .AGAIN => return false,
                .SUCCESS => {},
                .PIPE => {
                    if (!sys.sigismember(&pending, .PIPE)) {
                        const zero: sys.timespec = .{ .sec = 0, .nsec = 0 };
                        while (sys.errno(sys.syscall4(.rt_sigtimedwait, @intFromPtr(&blocked), 0, @intFromPtr(&zero), @sizeOf(sys.sigset_t))) == .INTR) {}
                    }
                    return true;
                },
                else => return true,
            }
            if (count == 0) return true;
            self.offset += count;
        }
        return true;
    }
};
const Offer = struct {
    obj: w.Obj,
    primary: bool,
    types: std.ArrayList([:0]u8) = .empty,
    fn deinit(self: *Offer, a: Allocator) void {
        for (self.types.items) |mime| a.free(mime);
        self.types.deinit(a);
        w.release(self.obj, if (self.primary) 1 else 2);
    }
    fn add(self: *Offer, a: Allocator, mime: []const u8) !void {
        try self.types.ensureUnusedCapacity(a, 1);
        self.types.appendAssumeCapacity(try n.string(a, mime));
    }
    fn has(self: *const Offer, mime: []const u8) bool {
        for (self.types.items) |s| if (eql(u8, s, mime)) return true;
        return false;
    }
    fn receive(self: *const Offer, a: Allocator, display: w.Obj, mime: [:0]const u8) ![]u8 {
        var reader = try Reader.init(self.obj, self.primary, mime);
        defer reader.deinit(a);
        if (w.wl_display_flush(display) < 0) return error.FlushFailed;
        while (!try reader.pump(a)) {
            const remaining = n.now().durationTo(reader.deadline).toMilliseconds();
            if (remaining <= 0) return error.TransferTimeout;
            var fds = [_]sys.pollfd{.{ .fd = reader.fd, .events = sys.POLL.IN }};
            const rc = sys.poll(&fds, 1, @intCast(remaining));
            if (rc == 0) return error.TransferTimeout;
            switch (sys.errno(rc)) {
                .INTR, .SUCCESS => {},
                else => return error.PollFailed,
            }
        }
        return reader.bytes.toOwnedSlice(a);
    }
    fn read(self: *const Offer, a: Allocator, prefs: *const clip.ClipboardImagePreferences, source: anytype) !?Item {
        for (self.types.items) |mime| if (isText(mime, true)) {
            const bytes = source.receive(a, mime) catch break;
            defer a.free(bytes);
            if (!std.unicode.utf8ValidateSlice(bytes)) break;
            const normalized = try std.mem.replaceOwned(u8, a, bytes, "\r\n", "\n");
            defer a.free(normalized);
            return try Item.newString(a, normalized);
        };
        const Candidate = struct { rank: usize, mime: [:0]const u8 };
        var best: [9]Candidate = undefined;
        var count: usize = 0;
        for (self.types.items) |mime| {
            var format = try clip.ImageFormat.fromMimeType(a, mime) orelse continue;
            defer format.deinit();
            const rank = prefs.rank(format);
            var i = count;
            while (i > 0 and best[i - 1].rank > rank) : (i -= 1) if (i < best.len) {
                best[i] = best[i - 1];
            };
            if (i < best.len) {
                best[i] = .{ .rank = rank, .mime = mime };
                count = @min(count + 1, best.len);
            }
        }
        for (best[0..count]) |candidate| {
            const bytes = source.receive(a, candidate.mime) catch continue;
            defer a.free(bytes);
            if (bytes.len == 0) continue;
            var format = (try clip.ImageFormat.fromMimeType(a, candidate.mime)).?;
            defer format.deinit();
            var data = try clip.Image.fromBytes(a, format, bytes);
            defer data.deinit();
            return try Item.newImage(a, &data);
        }
        return null;
    }
};
const Selection = struct {
    device: ?w.Obj = null,
    // A clipboard and file drag can be announced before either is selected.
    pending: [2]?Offer = .{ null, null },
    current: ?Offer = null,
    contents: ?Item = null,
    cache: ?Item = null,
    source: ?w.Obj = null,
    fn announce(self: *Selection, a: Allocator, obj: w.Obj, primary: bool) void {
        if (primary) {
            if (self.pending[0]) |*old| old.deinit(a);
        } else if (self.pending[0] != null) {
            if (self.pending[1]) |*old| old.deinit(a);
            self.pending[1] = self.pending[0];
        }
        self.pending[0] = .{ .obj = obj, .primary = primary };
    }
    fn takePending(self: *Selection, obj: ?w.Obj) ?Offer {
        for (&self.pending) |*slot| if (slot.*) |value| {
            if (value.obj == obj) {
                slot.* = null;
                return value;
            }
        };
        return null;
    }
    fn invalidate(self: *Selection) void {
        if (self.cache) |*item| item.deinit();
        self.cache = null;
    }
    fn deinit(self: *Selection, a: Allocator, primary: bool) void {
        self.invalidate();
        if (self.contents) |*item| item.deinit();
        if (self.current) |*offer| offer.deinit(a);
        for (&self.pending) |*slot| if (slot.*) |*offer| offer.deinit(a);
        w.release(self.source, 1);
        w.release(self.device, if (primary) 1 else 2);
        self.* = .{};
    }
};
const Drag = struct {
    offer: Offer,
    window: w.Obj,
    position: p.Point,
    reader: ?Reader,
    fn deinit(self: *Drag, a: Allocator) void {
        if (self.reader) |*reader| reader.deinit(a);
        self.offer.deinit(a);
    }
};
const External = struct {
    source: w.Obj,
    window: w.Obj,
    bytes: []u8,
    fn deinit(self: External, a: Allocator) void {
        w.release(self.source, 1);
        a.free(self.bytes);
    }
};
pub const Clipboard = struct {
    selections: [2]Selection = .{ .{}, .{} },
    pid: [:0]u8,
    outgoing: std.ArrayList(Transfer) = .empty,
    drag: ?Drag = null,
    external: ?External = null,
    poll_set: ?i32 = null,
    display_events: i16 = 0,
    pub fn init(a: Allocator) !Clipboard {
        return .{ .pid = try std.fmt.allocPrintSentinel(a, "pid/{d}", .{sys.getpid()}, 0) };
    }
    pub fn dropDevices(self: *Clipboard, a: Allocator) void {
        for (&self.selections, 0..) |*selection, i| selection.deinit(a, i == 1);
        if (self.drag) |*drag| drag.deinit(a);
        if (self.external) |external| external.deinit(a);
        self.drag = null;
        self.external = null;
    }
    pub fn deinit(self: *Clipboard, a: Allocator) void {
        self.dropDevices(a);
        for (self.outgoing.items) |transfer| transfer.deinit(a);
        self.outgoing.deinit(a);
        if (self.poll_set) |set| n.close(set);
        a.free(self.pid);
    }
    pub fn invalidate(self: *Clipboard) void {
        for (&self.selections) |*selection| selection.invalidate();
    }
    pub fn read(self: *Clipboard, c: anytype, kind: clip.ClipboardKind, prefs: *const clip.ClipboardImagePreferences) !?Item {
        const selection = &self.selections[@backingInt(kind)];
        const offer = if (selection.current) |*value| value else return null;
        if (selection.cache) |item| return item.clone();
        if (offer.has(self.pid)) return if (selection.contents) |item| item.clone() else null;
        const Receiver = struct {
            offer: *const Offer,
            display: w.Obj,
            fn receive(r: @This(), a: Allocator, mime: [:0]const u8) ![]u8 {
                return r.offer.receive(a, r.display, mime);
            }
        };
        const item = try offer.read(c.a, prefs, Receiver{ .offer = offer, .display = c.display }) orelse return null;
        selection.cache = item.clone();
        return item;
    }
    pub fn write(self: *Clipboard, c: anytype, kind: clip.ClipboardKind, item: Item) !void {
        var owned = item;
        var moved = false;
        defer if (!moved) owned.deinit();
        if (c.key_focus == null and c.mouse_focus == null) return;
        const primary = @backingInt(kind) == 1;
        const selection = &self.selections[@backingInt(kind)];
        const device = selection.device orelse return;
        const manager = (if (primary) c.g.primary else c.g.data) orelse return;
        if (selection.contents) |*old| old.deinit();
        selection.contents = item;
        moved = true;
        const serial = c.serials.selection orelse return;
        const source = try c.create(manager, 0, if (primary) &w.primary_source else &w.wl_data_source_interface, &.{});
        errdefer w.release(source, 1);
        if (!primary) if (image(&item)) |img| {
            const mime = try n.string(c.a, img.image_format.mimeType());
            defer c.a.free(mime);
            w.send(source, 0, &.{.{ .s = mime.ptr }});
        };
        const text = try item.text(c.a);
        defer if (text) |s| c.a.free(s);
        if (primary or text != null) for (text_types) |mime| w.send(source, 0, &.{.{ .s = mime.ptr }});
        w.send(source, 0, &.{.{ .s = self.pid.ptr }});
        w.send(device, if (primary) 0 else 1, &.{ .{ .o = source }, .{ .u = serial } });
        w.release(selection.source, 1);
        selection.source = source;
    }
    pub fn startDrag(self: *Clipboard, c: anytype, surface: w.Obj, payload: *const ev.ExternalDragPayload) !bool {
        const manager = c.g.data orelse return false;
        const device = self.selections[0].device orelse return false;
        if (self.external != null) return false;
        const bytes = try fileUriList(c.a, payload.files);
        errdefer c.a.free(bytes);
        if (bytes.len == 0) {
            c.a.free(bytes);
            return false;
        }
        const src = try c.create(manager, 0, &w.wl_data_source_interface, &.{});
        w.send(src, 0, &.{.{ .s = files }});
        w.send(src, 2, &.{.{ .u = 3 }});
        w.send(device, 0, &.{ .{ .o = src }, .{ .o = surface }, .{ .o = null }, .{ .u = c.serials.get(.mouse_press) } });
        self.external = .{ .source = src, .window = surface, .bytes = bytes };
        return true;
    }
    fn send(self: *Clipboard, a: Allocator, fd: i32, mime: []const u8, index: ?usize) !void {
        var queued = false;
        defer if (!queued) n.close(fd);
        try n.nonblocking(fd);
        try self.outgoing.ensureUnusedCapacity(a, 1);
        const bytes = if (index) |i| blk: {
            const item = self.selections[i].contents orelse return;
            if (i == 0) {
                if (image(&item)) |img| if (eql(u8, mime, img.image_format.mimeType())) break :blk try a.dupe(u8, img.bytes());
                if (!isText(mime, false)) return;
            }
            break :blk try item.text(a) orelse return;
        } else try a.dupe(u8, self.external.?.bytes);
        self.outgoing.appendAssumeCapacity(.{ .fd = fd, .bytes = bytes });
        queued = true;
    }
    pub fn event(self: *Clipboard, c: anytype, obj: w.Obj, op: u32, args: [*]w.Arg) !void {
        for (&self.selections, 0..) |*s, i| {
            const primary = i == 1;
            if (obj == s.source) {
                if (op == @as(u32, if (primary) 0 else 1)) try self.send(c.a, args[1].h, args[0].str(), i) else if (op == @as(u32, if (primary) 1 else 2)) {
                    w.release(obj, 1);
                    s.source = null;
                }
                return;
            }
            for (&s.pending) |*slot| if (slot.*) |*offer| if (offer.obj == obj) {
                if (op == 0) try offer.add(c.a, args[0].str());
                return;
            };
            if (obj != s.device) continue;
            if (op == 0) {
                const proxy = args[0].o orelse return error.MissingOffer;
                s.announce(c.a, proxy, primary);
                try c.listen(proxy);
            } else if (op == @as(u32, if (primary) 1 else 5)) {
                s.invalidate();
                if (s.current) |old| if (old.obj == args[0].o) return;
                if (s.current) |*old| old.deinit(c.a);
                s.current = s.takePending(args[0].o);
            } else if (!primary) switch (op) {
                1 => {
                    c.serials.update(.data_device, args[0].u, null);
                    self.cancelDrag(c.a);
                    const win = c.fromSurface(args[1].o) orelse return;
                    var offer = s.takePending(args[4].o) orelse return;
                    errdefer offer.deinit(c.a);
                    if (!offer.has(files)) return offer.deinit(c.a);
                    w.send(offer.obj, 0, &.{ .{ .u = args[0].u }, .{ .s = files } });
                    w.send(offer.obj, 4, &.{ .{ .u = 1 }, .{ .u = 1 } });
                    const reader = try Reader.init(offer.obj, false, files);
                    self.drag = .{ .window = win.surface, .position = point(args[2], args[3]), .reader = reader, .offer = offer };
                },
                2, 4 => {
                    var drag = self.drag orelse return;
                    self.drag = null;
                    defer drag.deinit(c.a);
                    if (drag.reader != null) return;
                    if (op == 4) w.send(drag.offer.obj, 3, &.{});
                    if (c.fromSurface(drag.window)) |win| win.input(.{ .file_drop = if (op == 4) .{ .submit = .{ .position = drag.position } } else .exited });
                },
                3 => if (self.drag) |*drag| {
                    drag.position = point(args[1], args[2]);
                    if (drag.reader == null) if (c.fromSurface(drag.window)) |win| win.input(.{ .file_drop = .{ .pending = .{ .position = drag.position } } });
                },
                else => {},
            };
            return;
        }
        if (self.external) |drag| if (drag.source == obj) {
            if (op == 1) try self.send(c.a, args[1].h, args[0].str(), null) else if (op == 2 or op == 4) {
                self.external = null;
                drag.deinit(c.a);
                if (c.fromSurface(drag.window)) |win| win.input(.{ .file_drop = .ended });
            }
        };
    }
    /// Cancelling drops the read end immediately, so a stale completion cannot
    /// target a newer drag, even if libwayland reuses the same object address.
    fn cancelDrag(self: *Clipboard, a: Allocator) void {
        if (self.drag) |*drag| drag.deinit(a);
        self.drag = null;
    }
    pub fn forget(self: *Clipboard, a: Allocator, surface: w.Obj) void {
        if (self.drag) |drag| if (drag.window == surface) self.cancelDrag(a);
        if (self.external) |drag| if (drag.window == surface) {
            drag.deinit(a);
            self.external = null;
        };
    }
    pub fn busy(self: *Clipboard) bool {
        return self.outgoing.items.len > 0 or (self.drag != null and self.drag.?.reader != null);
    }
    pub fn deadline(self: *Clipboard) ?std.Io.Timestamp {
        const drag = self.drag orelse return null;
        return if (drag.reader) |reader| reader.deadline else null;
    }
    /// Non-pollable targets (for example a direct paste into a regular file)
    /// fall back to a bounded retry in the caller.
    pub fn pollFd(self: *Clipboard, display: i32, events: i16) ?i32 {
        if (!self.busy()) return null;
        if (self.poll_set == null) {
            const fd = sys.epoll_create1(sys.EPOLL.CLOEXEC);
            if (sys.errno(fd) != .SUCCESS) return null;
            self.poll_set = @intCast(fd);
        }
        const set = self.poll_set.?;
        if (self.display_events != events) {
            var entry: sys.epoll_event = .{ .events = @intCast(events), .data = .{ .u64 = 1 } };
            const op: u32 = if (self.display_events == 0) sys.EPOLL.CTL_ADD else sys.EPOLL.CTL_MOD;
            if (sys.epoll_ctl(set, op, display, &entry) != 0) return null;
            self.display_events = events;
        }
        for (self.outgoing.items) |*out| if (!out.watch.add(set, out.fd, sys.EPOLL.OUT)) return null;
        if (self.drag) |*drag| if (drag.reader) |*reader| {
            if (!reader.watch.add(set, reader.fd, sys.EPOLL.IN)) return null;
        };
        return set;
    }
    pub fn displayReady(self: *Clipboard, ready: i16) i16 {
        if (ready & sys.POLL.IN == 0) return ready;
        var events: [32]sys.epoll_event = undefined;
        while (true) {
            const count = sys.epoll_wait(self.poll_set.?, &events, events.len, 0);
            switch (sys.errno(count)) {
                .INTR => continue,
                .SUCCESS => {},
                else => return sys.POLL.ERR,
            }
            for (events[0..count]) |entry| if (entry.data.u64 == 1) {
                return @intCast(entry.events & (sys.EPOLL.IN | sys.EPOLL.OUT | sys.EPOLL.ERR | sys.EPOLL.HUP));
            };
            return 0;
        }
    }
    pub fn pump(self: *Clipboard, c: anytype) void {
        var i: usize = 0;
        while (i < self.outgoing.items.len) {
            if (self.outgoing.items[i].pump()) self.outgoing.swapRemove(i).deinit(c.a) else i += 1;
        }
        const drag = if (self.drag) |*d| d else return;
        const reader = if (drag.reader) |*r| r else return;
        if (!(reader.pump(c.a) catch return self.cancelDrag(c.a))) return;
        var paths = parseUris(c.a, reader.bytes.items) catch return self.cancelDrag(c.a);
        defer paths.deinit(c.a);
        if (paths.paths().len == 0) return self.cancelDrag(c.a);
        reader.deinit(c.a);
        drag.reader = null;
        if (c.fromSurface(drag.window)) |win| win.input(.{ .file_drop = .{ .entered = .{ .paths = paths, .position = drag.position } } });
    }
};
test "Wayland clipboard ignores bare plain text, normalizes CRLF and tries next image" {
    const a = std.testing.allocator;
    var offer: Offer = .{ .obj = undefined, .primary = false };
    defer {
        for (offer.types.items) |mime| a.free(mime);
        offer.types.deinit(a);
    }
    const Source = struct {
        fn receive(_: @This(), alloc: Allocator, mime: [:0]const u8) ![]u8 {
            return alloc.dupe(u8, if (eql(u8, mime, "image/png")) "png" else if (eql(u8, mime, "UTF8_STRING")) "a\r\nb" else "");
        }
    };
    try offer.add(a, "text/plain");
    try offer.add(a, "image/jpeg");
    try offer.add(a, "image/png");
    var prefs = try clip.ClipboardImagePreferences.init(a, &.{.JPEG});
    defer prefs.deinit();
    var img = (try offer.read(a, &prefs, Source{})).?;
    defer img.deinit();
    try std.testing.expectEqualStrings("png", image(&img).?.bytes());
    try offer.add(a, "UTF8_STRING");
    var txt = (try offer.read(a, &prefs, Source{})).?;
    defer txt.deinit();
    const text = (try txt.text(a)).?;
    defer a.free(text);
    try std.testing.expectEqualStrings("a\nb", text);
}
test "Wayland drag URI list round trips spaces, percent and non-ASCII and ignores remote files" {
    const a = std.testing.allocator;
    const encoded = try fileUriList(a, .{ .items = &.{ .{ .path = "/a b%#", .is_directory = false }, .{ .path = "/猫", .is_directory = false }, .{ .path = "relative", .is_directory = false } } });
    defer a.free(encoded);
    try std.testing.expectEqualStrings("file:///a%20b%25%23\r\nfile:///%E7%8C%AB\r\n", encoded);
    var paths = try parseUris(a, encoded);
    defer paths.deinit(a);
    try std.testing.expectEqualStrings("/猫", paths.paths()[1]);
    var filtered = try parseUris(a, "# comment\nfile://remote/path\nfile://localhost/x\nhttps://example.test\n");
    defer filtered.deinit(a);
    try std.testing.expectEqual(1, filtered.paths().len);
    try std.testing.expectEqualStrings("/x", filtered.paths()[0]);
}

test "Wayland clipboard bounds image transfers to nine in stable preference order" {
    const Source = struct {
        calls: usize = 0,
        fn receive(self: *@This(), a: Allocator, mime: [:0]const u8) ![]u8 {
            self.calls += 1;
            if (self.calls == 1) try std.testing.expectEqualStrings("image/webp", mime);
            return a.alloc(u8, 0);
        }
    };
    const a = std.testing.allocator;
    var offer: Offer = .{ .obj = undefined, .primary = false };
    defer {
        for (offer.types.items) |mime| a.free(mime);
        offer.types.deinit(a);
    }
    for (0..12) |_| try offer.add(a, "image/png");
    try offer.add(a, "image/webp");
    var prefs = try clip.ClipboardImagePreferences.init(a, &.{.WEBP});
    defer prefs.deinit();
    var source: Source = .{};
    try std.testing.expect(try offer.read(a, &prefs, &source) == null);
    try std.testing.expectEqual(9, source.calls);
}
test "Wayland URI transfers unwind every partial allocation" {
    const Probe = struct {
        fn run(a: Allocator) !void {
            const bytes = try fileUriList(a, .{ .items = &.{ .{ .path = "/abc def", .is_directory = true }, .{ .path = "/a/b?x%", .is_directory = false } } });
            defer a.free(bytes);
            var paths = try parseUris(a, bytes);
            defer paths.deinit(a);
            try std.testing.expectEqualStrings("/a/b?x%", paths.paths()[1]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}
test "Wayland Linux transfer handles partial writes, EOF, cancelled readers and timeouts" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fds: [2]i32 = undefined;
    if (sys.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.PipeFailed;
    var reader: Reader = .{ .fd = fds[0], .deadline = n.now().addDuration(timeout) };
    defer reader.deinit(a);
    const bytes = try a.alloc(u8, 1024 * 1024);
    defer a.free(bytes);
    @memset(bytes, 0x67);
    var write = Transfer{ .fd = fds[1], .bytes = bytes };
    var open = true;
    defer if (open) n.close(write.fd);
    while (!write.pump()) {
        try std.testing.expect(!(try reader.pump(a)));
    }
    n.close(write.fd);
    open = false;
    while (!try reader.pump(a)) {}
    try std.testing.expectEqualSlices(u8, bytes, reader.bytes.items);
    reader.deadline = .zero;
    try std.testing.expectError(error.TransferTimeout, reader.pump(a));
    if (sys.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.PipeFailed;
    n.close(fds[0]);
    defer n.close(fds[1]);
    write = .{ .fd = fds[1], .bytes = bytes };
    try std.testing.expect(write.pump() and write.offset == 0);
}

test "Wayland Linux clipboard pipe wakes the display poll without reading the display" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var display: [2]i32 = undefined;
    if (sys.socketpair(sys.AF.UNIX, sys.SOCK.STREAM | sys.SOCK.CLOEXEC, 0, &display) != 0) return error.SocketPairFailed;
    defer n.close(display[0]);
    defer n.close(display[1]);
    var clipboard = try Clipboard.init(a);
    defer clipboard.deinit(a);
    try clipboard.outgoing.ensureUnusedCapacity(a, 1);
    var fds: [2]i32 = undefined;
    if (sys.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.PipeFailed;
    defer n.close(fds[0]);
    clipboard.outgoing.appendAssumeCapacity(.{ .fd = fds[1], .bytes = &.{} });
    const set = clipboard.pollFd(display[0], sys.POLL.IN) orelse return error.MissingPollSet;
    var poll = [_]sys.pollfd{.{ .fd = set, .events = sys.POLL.IN }};
    try std.testing.expectEqual(1, sys.poll(&poll, 1, 100));
    try std.testing.expectEqual(0, clipboard.displayReady(poll[0].revents));
    try std.testing.expectEqual(1, sys.write(display[1], "x", 1));
    try std.testing.expectEqual(1, sys.poll(&poll, 1, 100));
    try std.testing.expectEqual(sys.POLL.IN, clipboard.displayReady(poll[0].revents));
    clipboard.outgoing.pop().?.deinit(a);
    try std.testing.expect(clipboard.pollFd(display[0], sys.POLL.IN) == null);
}
