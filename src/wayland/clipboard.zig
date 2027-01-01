//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/wayland/
//! clipboard.rs and client.rs selection, file drop and drag dispatch.
const std = @import("std");
const sys = @import("../linux_platform/unix.zig").system;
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
const pipes = @import("../linux_platform/dispatcher.zig");
const max_read_bytes = pipes.max_pipe_read_bytes;
const timeout = pipes.pipe_read_timeout;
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
        try out.appendSlice(a, "file:///");
        var components = std.mem.tokenizeScalar(u8, path.path, '/');
        var first = true;
        while (components.next()) |part| {
            if (eql(u8, part, ".")) continue;
            if (!first) try out.append(a, '/');
            first = false;
            for (part) |byte| {
                if (byte <= 32 or byte >= 127 or std.mem.findScalar(u8, "\"#%<>?\\^\x60{}", byte) != null) {
                    try out.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] });
                } else try out.append(a, byte);
            }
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
        if (line.len < "file:".len or line[0] == '#') continue;
        const owned = try a.dupe(u8, line);
        errdefer a.free(owned);
        const decoded = @import("../linux_platform/file_uri.zig").filePath(owned) orelse {
            a.free(owned);
            continue;
        };
        try paths.ensureUnusedCapacity(a, 1);
        @memmove(owned[0..decoded.len], decoded);
        paths.appendAssumeCapacity(try a.realloc(owned, decoded.len));
    }
    return .init(try paths.toOwnedSlice(a));
}
const readiness = @import("readiness.zig");
const Watch = readiness.Watch;

fn requestPipe(obj: w.Obj, primary: bool, mime: [:0]const u8) !i32 {
    const fds = try pipes.createPipe();
    defer n.close(fds[1]);
    w.send(obj, if (primary) 0 else 1, &.{ .{ .s = mime.ptr }, .{ .h = fds[1] } });
    return fds[0];
}

// Drag offers advance incrementally on the display loop.
const Reader = struct {
    fd: i32,
    watch: Watch = .{},
    bytes: std.ArrayList(u8) = .empty,
    deadline: std.Io.Timestamp,
    limit: usize = max_read_bytes,
    fn init(obj: w.Obj, primary: bool, mime: [:0]const u8) !Reader {
        const fd = try requestPipe(obj, primary, mime);
        errdefer n.close(fd);
        try n.nonblocking(fd);
        return .{ .fd = fd, .deadline = n.now().addDuration(timeout) };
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
            const len: usize = @intCast(count);
            if (len > self.limit - self.bytes.items.len) return error.TransferTooLarge;
            try self.bytes.appendSlice(a, buffer[0..len]);
        }
        return false;
    }
};
const PipeSignals = struct {
    blocked: sys.sigset_t,
    previous: sys.sigset_t,
    pending: sys.sigset_t,
    const bsd = @import("builtin").os.tag == .freebsd;

    extern "c" fn sigpending(set: *sys.sigset_t) c_int;
    extern "c" fn sigtimedwait(set: *const sys.sigset_t, info: ?*anyopaque, timeout_value: *const sys.timespec) c_int;

    fn block() ?PipeSignals {
        var self: PipeSignals = undefined;
        if (bsd) {
            if (sys.sigemptyset(&self.blocked) != 0 or sys.sigaddset(&self.blocked, .PIPE) != 0) return null;
            if (sys.pthread_sigmask(sys.SIG.BLOCK, &self.blocked, &self.previous) != 0) return null;
            if (sigpending(&self.pending) == 0) return self;
        } else {
            self.blocked = sys.sigemptyset();
            sys.sigaddset(&self.blocked, .PIPE);
            if (sys.sigprocmask(sys.SIG.BLOCK, &self.blocked, &self.previous) != 0) return null;
            if (sys.syscall2(.rt_sigpending, @intFromPtr(&self.pending), @sizeOf(sys.sigset_t)) == 0) return self;
        }
        self.restore();
        return null;
    }
    fn restore(self: *PipeSignals) void {
        if (bsd) {
            var unused: sys.sigset_t = undefined;
            _ = sys.pthread_sigmask(sys.SIG.SETMASK, &self.previous, &unused);
        } else _ = sys.sigprocmask(sys.SIG.SETMASK, &self.previous, null);
    }
    fn consume(self: *PipeSignals) void {
        const zero: sys.timespec = .{ .sec = 0, .nsec = 0 };
        if (bsd) {
            if (sys.sigismember(&self.pending, .PIPE) != 0) return;
            while (sys.errno(sigtimedwait(&self.blocked, null, &zero)) == .INTR) {}
        } else {
            if (sys.sigismember(&self.pending, .PIPE)) return;
            while (sys.errno(sys.syscall4(.rt_sigtimedwait, @intFromPtr(&self.blocked), 0, @intFromPtr(&zero), @sizeOf(sys.sigset_t))) == .INTR) {}
        }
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
        var signals = PipeSignals.block() orelse return true;
        defer signals.restore();
        while (self.offset < self.bytes.len) {
            const b = self.bytes[self.offset..];
            const count = sys.write(self.fd, b.ptr, b.len);
            switch (sys.errno(count)) {
                .INTR => continue,
                .AGAIN => return false,
                .SUCCESS => {},
                .PIPE => {
                    signals.consume();
                    return true;
                },
                else => return true,
            }
            if (count == 0) return true;
            self.offset += @intCast(count);
        }
        return true;
    }
};
const WriteJob = struct {
    pub const Output = void;
    transfer: Transfer,
    a: Allocator,

    pub fn run(self: *WriteJob) void {
        _ = self.transfer.pump();
    }
    pub fn deinit(self: *WriteJob) void {
        self.transfer.deinit(self.a);
    }
};

// Only the pipe request and flush touch Wayland. Serialize that short
// operation with proxy destruction, never with waiting for the peer.
const Lifetime = struct {
    io: std.Io,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: std.Io.Mutex = .init,
    live: bool = true,

    fn release(self: *Lifetime, a: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) a.destroy(self);
    }
    fn close(self: *Lifetime, a: Allocator) void {
        self.mutex.lockUncancelable(self.io);
        self.live = false;
        self.mutex.unlock(self.io);
        self.release(a);
    }
};

const Offer = struct {
    lifetime: ?*Lifetime = null,
    obj: w.Obj,
    primary: bool,
    types: std.ArrayList([:0]u8) = .empty,
    fn deinit(self: *Offer, a: Allocator) void {
        if (self.lifetime) |life| life.close(a);
        self.freeTypes(a);
        w.release(self.obj, if (self.primary) 1 else 2);
    }
    fn freeTypes(self: *Offer, a: Allocator) void {
        for (self.types.items) |mime| a.free(mime);
        self.types.deinit(a);
    }
    fn add(self: *Offer, a: Allocator, mime: []const u8) !void {
        try self.types.ensureUnusedCapacity(a, 1);
        self.types.appendAssumeCapacity(try n.string(a, mime));
    }
    fn has(self: *const Offer, mime: []const u8) bool {
        for (self.types.items) |s| if (eql(u8, s, mime)) return true;
        return false;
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
const Receiver = struct {
    offer: *const Offer,
    display: w.Obj,
    expires: std.Io.Timestamp,

    fn open(self: Receiver, mime: [:0]const u8) !i32 {
        const life = self.offer.lifetime;
        if (life) |l| l.mutex.lockUncancelable(l.io);
        defer if (life) |l| l.mutex.unlock(l.io);
        if (life) |l| if (!l.live) return error.ExpiredOffer;
        if (n.now().nanoseconds >= self.expires.nanoseconds) return error.TransferTimeout;
        const fd = try requestPipe(self.offer.obj, self.offer.primary, mime);
        errdefer n.close(fd);
        if (w.wl_display_flush(self.display) < 0) return error.FlushFailed;
        return fd;
    }
    fn receive(self: Receiver, a: Allocator, mime: [:0]const u8) ![]u8 {
        return pipes.readFdWithDeadline(a, try self.open(mime), self.expires, max_read_bytes);
    }
};

const ReadJob = struct {
    pub const Output = clip.ClipboardReadResult;
    a: Allocator,
    display: w.Obj,
    offer: Offer,
    prefs: clip.ClipboardImagePreferences,

    pub fn run(self: *ReadJob) Output {
        const receiver = Receiver{ .offer = &self.offer, .display = self.display, .expires = n.now().addDuration(timeout) };
        return .{ .success = self.offer.read(self.a, &self.prefs, receiver) catch null };
    }
    pub fn deinit(self: *ReadJob) void {
        self.offer.freeTypes(self.a);
        self.offer.lifetime.?.release(self.a);
        self.prefs.deinit();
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
    workers: ?struct { io: std.Io, foreground: @import("../executor.zig").ForegroundExecutor } = null,
    outgoing: std.ArrayList(Transfer) = .empty,
    drag: ?Drag = null,
    external: ?External = null,
    poll_set: ?readiness.Set = null,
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
        if (self.poll_set) |set| set.deinit();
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
        const receiver = Receiver{ .offer = offer, .display = c.display, .expires = n.now().addDuration(timeout) };
        const item = try offer.read(c.a, prefs, receiver) orelse return null;
        selection.cache = item.clone();
        return item;
    }
    pub fn readAsync(self: *Clipboard, c: anytype, kind: clip.ClipboardKind, prefs: *const clip.ClipboardImagePreferences) !p.ClipboardTask {
        const selection = &self.selections[@backingInt(kind)];
        const offer = if (selection.current) |*value| value else return .ready(.{ .success = null });
        if (selection.cache != null or offer.has(self.pid))
            return .ready(.{ .success = try self.read(c, kind, prefs) });
        const workers = self.workers orelse return error.NoExecutor;
        if (offer.lifetime == null) {
            const life = try c.a.create(Lifetime);
            life.* = .{ .io = workers.io };
            offer.lifetime = life;
        }
        _ = offer.lifetime.?.refs.fetchAdd(1, .monotonic);
        var job = ReadJob{
            .a = c.a,
            .display = c.display,
            .offer = .{ .obj = offer.obj, .primary = offer.primary, .lifetime = offer.lifetime },
            .prefs = prefs.clone(),
        };
        errdefer job.deinit();
        for (offer.types.items) |mime| try job.offer.add(c.a, mime);
        const bg = workers.foreground.backgroundExecutor();
        defer bg.deinit();
        return bg.spawnBlocking(job);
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
        const bytes = if (index) |i| blk: {
            const item = self.selections[i].contents orelse return;
            if (i == 0) {
                if (image(&item)) |img| if (eql(u8, mime, img.image_format.mimeType())) break :blk try a.dupe(u8, img.bytes());
                if (!isText(mime, false)) return;
            }
            break :blk try item.text(a) orelse return;
        } else try a.dupe(u8, self.external.?.bytes);
        errdefer a.free(bytes);
        const transfer = Transfer{ .fd = fd, .bytes = bytes };
        if (self.workers) |workers| {
            // A regular file on virtiofs can pass epoll registration even
            // though O_NONBLOCK does not prevent a blocking write. Only
            // stream descriptors belong on the display loop. Register them
            // in pollFd so a failed watch still uses its bounded retry.
            const target = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
            const kind = if (target.stat(workers.io)) |stat| stat.kind else |_| std.Io.File.Kind.unknown;
            if (kind != .named_pipe and kind != .unix_domain_socket) {
                const bg = workers.foreground.backgroundExecutor();
                defer bg.deinit();
                var task = try bg.spawnBlocking(WriteJob{ .a = a, .transfer = transfer });
                queued = true;
                task.detach();
                return;
            }
        }
        try self.outgoing.append(a, transfer);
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
        if (self.poll_set == null) self.poll_set = readiness.Set.init() catch return null;
        const set = &self.poll_set.?;
        if (!set.display(display, events)) return null;
        for (self.outgoing.items) |*out| if (!out.watch.add(set.fd, out.fd, sys.POLL.OUT)) return null;
        if (self.drag) |*drag| if (drag.reader) |*reader| {
            if (!reader.watch.add(set.fd, reader.fd, sys.POLL.IN)) return null;
        };
        return set.fd;
    }
    pub fn displayReady(self: *Clipboard, ready: i16) i16 {
        return self.poll_set.?.displayReady(ready);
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

test "Wayland file drops preserve escaped backslashes and normalize path components" {
    const a = std.testing.allocator;
    const encoded = try fileUriList(a, .{ .items = &.{
        .{ .path = "/a/./b//c^\\d/", .is_directory = true },
        .{ .path = "/", .is_directory = true },
    } });
    defer a.free(encoded);
    try std.testing.expectEqualStrings("file:///a/b/c%5E%5Cd\r\nfile:///\r\n", encoded);
    var paths = try parseUris(a, encoded);
    defer paths.deinit(a);
    try std.testing.expectEqual(2, paths.paths().len);
    try std.testing.expectEqualStrings("/a/b/c^\\d", paths.paths()[0]);
    try std.testing.expectEqualStrings("/", paths.paths()[1]);
}

test "Wayland drag round trips every non-separator Unix filename byte" {
    const a = std.testing.allocator;
    var path: [255]u8 = undefined;
    path[0] = '/';
    var index: usize = 1;
    for (1..256) |byte| {
        if (byte == '/') continue;
        path[index] = @intCast(byte);
        index += 1;
    }
    const encoded = try fileUriList(a, .{ .items = &.{.{ .path = &path, .is_directory = false }} });
    defer a.free(encoded);
    var paths = try parseUris(a, encoded);
    defer paths.deinit(a);
    try std.testing.expectEqual(1, paths.paths().len);
    try std.testing.expectEqualStrings(&path, paths.paths()[0]);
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
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fds: [2]i32 = undefined;
    if (sys.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.PipeFailed;
    var reader: Reader = .{ .fd = fds[0], .deadline = n.now().addDuration(timeout) };
    defer reader.deinit(a);
    const expires = reader.deadline;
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
    try std.testing.expectEqual(expires, reader.deadline);
    reader.deadline = .zero;
    try std.testing.expectError(error.TransferTimeout, reader.pump(a));
    if (sys.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.PipeFailed;
    n.close(fds[0]);
    defer n.close(fds[1]);
    write = .{ .fd = fds[1], .bytes = bytes };
    try std.testing.expect(write.pump() and write.offset == 0);
}

test "Wayland Linux clipboard pipe wakes the display poll without reading the display" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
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

test "Wayland read limit includes earlier chunks and permits exact EOF" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const t = std.testing;
    for ([_]bool{ false, true }) |overflow| {
        var fds: [2]i32 = undefined;
        if (sys.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true }) != 0) return error.PipeFailed;
        var reader = Reader{ .fd = fds[0], .deadline = n.now().addDuration(timeout), .limit = 3 };
        defer reader.deinit(t.allocator);
        {
            defer n.close(fds[1]);
            try t.expectEqual(3, sys.write(fds[1], "abc", 3));
            try t.expect(!try reader.pump(t.allocator));
            if (overflow) try t.expectEqual(1, sys.write(fds[1], "d", 1));
        }
        if (overflow) try t.expectError(error.TransferTooLarge, reader.pump(t.allocator)) else try t.expect(try reader.pump(t.allocator));
        try t.expectEqualStrings("abc", reader.bytes.items);
    }
}

test "Wayland async reads survive selection replacement before the worker runs" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var runtime = try @import("../scheduler.zig").TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var clipboard = try Clipboard.init(a);
    defer clipboard.deinit(a);
    clipboard.workers = .{ .io = t.io, .foreground = fg };
    const client = struct { a: Allocator, display: w.Obj }{ .a = a, .display = undefined };
    for (&clipboard.selections, 0..) |*selection, i| {
        selection.current = .{ .obj = undefined, .primary = i == 1 };
        const offer = &selection.current.?;
        defer {
            if (offer.lifetime) |life| life.close(a);
            offer.freeTypes(a);
            selection.current = null;
        }
        try offer.add(a, text_types[0]);
        var task = try clipboard.readAsync(&client, @fromBackingInt(@intCast(i)), &.{});
        defer task.deinit();
        try t.expect(task.poll(.noop) == .pending);
        offer.lifetime.?.close(a);
        offer.lifetime = null;
        try ts.run();
        var result = task.poll(.noop).ready;
        defer result.deinit();
        try t.expect(result.success == null);
    }
}

test "Wayland sends regular files on the blocking pool and pipes on the display loop" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var runtime = try @import("../scheduler.zig").TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    var clipboard = try Clipboard.init(a);
    defer clipboard.deinit(a);
    clipboard.workers = .{ .io = t.io, .foreground = fg };
    clipboard.selections[0].contents = try Item.newString(a, "hello");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "paste", .{});
    try clipboard.send(a, file.handle, text_types[0], 0);
    try t.expect(!clipboard.busy());
    try t.expectEqual(0, (try tmp.dir.statFile(t.io, "paste", .{})).size);
    try ts.run();
    const contents = try tmp.dir.readFileAlloc(t.io, "paste", a, .limited(16));
    defer a.free(contents);
    try t.expectEqualStrings("hello", contents);

    const fds = try pipes.createPipe();
    defer n.close(fds[0]);
    try n.nonblocking(fds[0]);
    try clipboard.send(a, fds[1], text_types[0], 0);
    try t.expect(clipboard.busy());
    try ts.run();
    var bytes: [5]u8 = undefined;
    try t.expect(sys.errno(sys.read(fds[0], &bytes, bytes.len)) == .AGAIN);
    try t.expect(clipboard.outgoing.items[0].pump());
    try t.expectEqual(5, sys.read(fds[0], &bytes, bytes.len));
    try t.expectEqualStrings("hello", &bytes);
}

test "Wayland expired clipboard reads never request another format" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const a = std.testing.allocator;
    const offer = Offer{ .obj = undefined, .primary = false };
    const receiver = Receiver{ .offer = &offer, .display = undefined, .expires = .zero };
    try std.testing.expectError(error.TransferTimeout, receiver.receive(a, text_types[0]));
    try std.testing.expectError(error.TransferTimeout, receiver.receive(a, "image/png"));
}
