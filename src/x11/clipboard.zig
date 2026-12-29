//! Zig rewrite under Apache-2.0 of gpui_platform_linux/src/linux/x11/clipboard.rs.
//! Selection service runs on a dedicated XCB connection so a blocked paste
//! or a modal application cannot starve another selection requestor.
const std = @import("std");
const n = @import("native.zig");
const clip = @import("../clipboard.zig");
const Item = clip.ClipboardItem;
const Format = clip.ImageFormat;
const Preferences = clip.ClipboardImagePreferences;
const Kind = clip.ClipboardKind;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const timeout = std.Io.Duration.fromMilliseconds(4000);
const incremental_timeout = std.Io.Duration.fromMilliseconds(10);
const handover_timeout = std.Io.Duration.fromMilliseconds(100);
const Event = extern union {
    kind: u8,
    clear: extern struct { header: u32, time: u32, owner: u32, selection: u32 },
    request: extern struct { header: u32, time: u32, owner: u32, requestor: u32, selection: u32, target: u32, property: u32 },
    notify: extern struct {
        kind: u8 = 31,
        pad: u8 = 0,
        seq: u16 = 0,
        time: u32,
        requestor: u32,
        selection: u32,
        target: u32,
        property: u32,
        padding: [2]u32 = @splat(0),
    },
    property: extern struct { header: u32, window: u32, atom: u32, time: u32, state: u8 },
};
fn until(duration: std.Io.Duration) i64 {
    return n.now() + @as(i64, @intCast(duration.toNanoseconds()));
}
fn wait(c: *n.Connection, ms: c_int) !void {
    var p = [_]n.Poll{.{ .fd = n.xcb_get_file_descriptor(c) }};
    const res = n.poll(&p, 1, ms);
    if (res < 0 and std.posix.errno(res) == .INTR) return;
    if (res < 0 or p[0].revents & 0x38 != 0 or n.xcb_connection_has_error(c) != 0) return error.Disconnected;
}
const Context = struct {
    c: *n.Connection,
    win: u32,
    fn init(name: [:0]const u8, root: u32) !Context {
        const c = n.xcb_connect(name.ptr, null) orelse return error.ConnectFailed;
        errdefer n.xcb_disconnect(c);
        if (n.xcb_connection_has_error(c) != 0) return error.ConnectFailed;
        const w = n.xcb_generate_id(c);
        try n.check(c, n.xcb_create_window_checked(c, 0, w, root, 0, 0, 1, 1, 0, 2, 0, 1 << 11, &[_]u32{1 << 22}));
        return .{ .c = c, .win = w };
    }
    fn deinit(self: Context) void {
        n.xcb_disconnect(self.c);
    }
};
const Data = struct {
    kind: u32,
    bytes: []u8,
    fn deinit(self: Data, a: Allocator) void {
        a.free(self.bytes);
    }
};
const Reader = struct {
    fn expired(_: Reader, deadline: i64) bool {
        return n.now() >= deadline;
    }
    ctx: Context,
    a: Allocator,
    atoms: *const n.Atoms,
    selection: u32,
    fn convert(self: Reader, target: u32, deadline: i64) !?Data {
        const c = self.ctx.c;
        const win = self.ctx.win;
        const prop = self.atoms.ARBOARD_CLIPBOARD;
        _ = n.xcb_delete_property(c, win, prop);
        _ = n.xcb_convert_selection(c, win, self.selection, target, prop, 0);
        if (n.xcb_flush(c) <= 0) return error.Disconnected;
        var incremental = false;
        var limit = deadline;
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(self.a);
        var kind: u32 = 0;
        while (true) {
            const remaining = limit - n.now();
            if (remaining <= 0) return null;
            const raw = n.xcb_poll_for_event(c) orelse {
                try wait(c, @intCast(@min(4000, @divTrunc(remaining + 999999, 1000000))));
                continue;
            };
            defer n.free(raw);
            const ev: *Event = @ptrCast(raw);
            switch (ev.kind & 127) {
                31 => {
                    const e = ev.notify;
                    if (incremental or e.requestor != win or e.target != target or e.selection != self.selection) continue;
                    if (e.property != prop) return null;
                },
                28 => {
                    const e = ev.property;
                    if (!incremental or e.window != win or e.atom != prop or e.state != 0) continue;
                },
                else => continue,
            }
            const value = n.property(c, win, prop, 0, true) orelse return error.PropertyFailed;
            defer n.free(value);
            if (value.after != 0) return error.PropertyTooLarge;
            if (!incremental and value.kind == self.atoms.INCR) {
                incremental = true;
                continue;
            }
            if (value.kind == 0) return null;
            if (kind != 0 and value.kind != kind) return error.ConversionFailure;
            if (value.format != (if (value.kind == 4) @as(u8, 32) else 8)) return error.ConversionFailure;
            kind = value.kind;
            try data.appendSlice(self.a, value.bytes());
            if (!incremental or value.items == 0) return .{ .kind = kind, .bytes = try data.toOwnedSlice(self.a) };
            limit = @min(deadline, until(incremental_timeout));
        }
    }
};

fn contains(atoms: []const u32, atom: u32) bool {
    return std.mem.indexOfScalar(u32, atoms, atom) != null;
}
const Candidate = struct {
    atom: u32,
    format: Format,
    fn less(prefs: *const Preferences, a: Candidate, b: Candidate) bool {
        return prefs.rank(a.format) < prefs.rank(b.format);
    }
};
const NameLookup = struct {
    c: *n.Connection,
    fn request(self: NameLookup, atom: u32) n.Cookie {
        return n.xcb_get_atom_name(self.c, atom);
    }
    fn resolve(self: NameLookup, a: Allocator, cookie: n.Cookie) !?Format {
        const reply = n.xcb_get_atom_name_reply(self.c, cookie, null) orelse return null;
        defer n.free(reply);
        const name = n.xcb_get_atom_name_name(reply)[0..@intCast(n.xcb_get_atom_name_name_length(reply))];
        return Format.fromMimeType(a, name);
    }
};
const Candidates = struct {
    list: std.ArrayList(Candidate) = .empty,
    fn deinit(self: *Candidates, a: Allocator) void {
        for (self.list.items) |*candidate| candidate.format.deinit();
        self.list.deinit(a);
    }
    fn add(self: *Candidates, a: Allocator, atom: u32, format: Format) !void {
        if (atom == 0 or self.find(atom) != null) return;
        try self.list.ensureUnusedCapacity(a, 1);
        self.list.appendAssumeCapacity(.{ .atom = atom, .format = format.clone() });
    }
    fn find(self: *const Candidates, atom: u32) ?Format {
        for (self.list.items) |candidate| if (candidate.atom == atom) return candidate.format;
        return null;
    }
    fn collect(self: *Candidates, r: Reader, targets: ?[]const u32, prefs: *const Preferences) !void {
        const c = r.ctx.c;
        const a = r.a;
        var known: Candidates = .{};
        defer known.deinit(a);
        for (prefs.formats()) |f| try known.add(a, try n.intern(c, f.mimeType(), true), f);
        const offered = targets orelse {
            std.mem.swap(Candidates, self, &known);
            return;
        };
        for ([_][]const u8{ "image/jpg", "image/tif", "image/x-icon", "image/vnd.microsoft.icon" }) |name| {
            var f = (try Format.fromMimeType(a, name)).?;
            defer f.deinit();
            try known.add(a, try n.intern(c, name, true), f);
        }
        try self.advertised(a, &known, offered, r.atoms, prefs, NameLookup{ .c = c });
    }

    /// Resolve unfamiliar MIME atoms in a single batch. The lookup budget
    /// applies only to unique unknowns, even with a very long TARGETS list.
    fn advertised(self: *Candidates, a: Allocator, known: *Candidates, offered: []const u32, atoms: *const n.Atoms, prefs: *const Preferences, lookup: anytype) !void {
        const controls = [_]u32{ 0, 1, 2, 4, atoms.CLIPBOARD, atoms.CLIPBOARD_MANAGER, atoms.SAVE_TARGETS, atoms.INCR, atoms.TARGETS, atoms.ARBOARD_CLIPBOARD };
        var seen: [256]u32 = undefined;
        var cookies: [256]n.Cookie = undefined;
        var count: usize = 0;
        for (offered) |atom| {
            if (count == seen.len) break;
            if (known.find(atom) != null or contains(&controls, atom) or contains(&atoms.text(), atom) or contains(seen[0..count], atom)) continue;
            seen[count] = atom;
            cookies[count] = lookup.request(atom);
            count += 1;
        }
        for (seen[0..count], cookies[0..count]) |atom, cookie| {
            var format = try lookup.resolve(a, cookie) orelse continue;
            defer format.deinit();
            try known.add(a, atom, format);
        }
        for (offered) |atom| {
            if (known.find(atom)) |f| try self.add(a, atom, f);
        }
        std.mem.sort(Candidate, self.list.items, prefs, Candidate.less);
    }
};

fn textItem(a: Allocator, value: Data) !Item {
    if (value.kind != 31) return Item.newString(a, value.bytes);
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(a);
    for (value.bytes) |ch| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(ch, &buf) catch unreachable;
        try utf8.appendSlice(a, buf[0..len]);
    }
    return Item.newString(a, utf8.items);
}
fn representations(a: Allocator, images: *const Candidates, text: []const u32, targets: ?[]const u32, deadline: i64, reader: anytype) !?Item {
    var deferred: ?Data = null;
    defer if (deferred) |data| data.deinit(a);
    for (0..images.list.items.len + text.len) |i| {
        const image = i < images.list.items.len;
        const atom = if (image) images.list.items[i].atom else text[i - images.list.items.len];
        if (!image and targets != null and !contains(targets.?, atom)) continue;
        if (!image and deferred != null) break;
        if (reader.expired(deadline)) break;
        const data = try reader.convert(atom, deadline) orelse continue;
        var keep = false;
        defer if (!keep) data.deinit(a);
        if (data.bytes.len == 0 and (image or data.kind == 0)) continue;
        if (contains(text, data.kind)) {
            if (!image) return try textItem(a, data);
            // A provider may return text for a requested image. Decode it
            // only if all image offers fail, including malformed UTF-8.
            if (deferred == null) {
                deferred = data;
                keep = true;
            }
            continue;
        }
        if ((image and atom == data.kind) or targets == null) {
            if (images.find(data.kind)) |format| {
                if (data.bytes.len == 0) continue;
                var value = try clip.Image.fromBytes(a, format, data.bytes);
                defer value.deinit();
                return try Item.newImage(a, &value);
            }
        }
        if (targets != null) return error.ConversionFailure;
    }
    if (deferred) |data| return try textItem(a, data);
    return null;
}
const Selection = struct {
    item: ?Item = null,
    plain: ?[]u8 = null,
    image_atom: u32 = 0,
    image: []const u8 = "",
    owned: bool = false,
    generation: usize = 0,
    fn deinit(self: *Selection, a: Allocator) void {
        if (self.item) |*item| item.deinit();
        if (self.plain) |plain| a.free(plain);
        self.* = .{};
    }
    fn targets(self: *const Selection, atoms: *const n.Atoms, buf: *[6]u32) []const u32 {
        buf[0] = atoms.TARGETS;
        buf[1] = atoms.SAVE_TARGETS;
        var len: usize = 2;
        if (self.image_atom != 0) {
            buf[len] = self.image_atom;
            len += 1;
        }
        if (self.plain != null or self.image_atom == 0) {
            @memcpy(buf[len..][0..3], atoms.text()[0..3]);
            len += 3;
        }
        return buf[0..len];
    }
    fn data(self: *const Selection, atoms: *const n.Atoms, target: u32) ?[]const u8 {
        if (target != 0 and target == self.image_atom) return self.image;
        if (contains(atoms.text()[0..3], target) and (self.plain != null or self.image_atom == 0)) return self.plain orelse "";
        return null;
    }
};
const Transfer = struct {
    requestor: u32,
    property: u32,
    target: u32,
    selection: u32,
    generation: usize,
    offset: usize = 0,
    deadline: i64,
};
pub const WaitConfig = union(enum) { none, forever, until: std.Io.Timestamp };

/// Both APIs consume a complete item on write. A synchronous read returns
/// an independent owner. The allocator and Io must outlive the service.
pub const Clipboard = struct {
    a: Allocator,
    io: std.Io,
    name: [:0]u8,
    root: u32,
    ctx: Context,
    atoms: n.Atoms,
    wake_fd: i32,
    mutex: std.Io.Mutex = .init,
    selections: [2]Selection = .{ .{}, .{} },
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    transfers: [16]?Transfer = @splat(null),
    next: ?*Clipboard = null,

    pub fn init(a: Allocator, io: std.Io, name: [:0]const u8, root: u32, atoms: n.Atoms) !*Clipboard {
        const self = try a.create(Clipboard);
        errdefer a.destroy(self);
        const ctx = try Context.init(name, root);
        errdefer ctx.deinit();
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return error.WakeDescriptorFailed;
        errdefer _ = linux.close(@intCast(fd));
        self.* = .{ .a = a, .io = io, .name = try a.dupeSentinel(u8, name, 0), .root = root, .ctx = ctx, .atoms = atoms, .wake_fd = @intCast(fd) };
        errdefer a.free(self.name);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }
    fn join(self: *Clipboard) void {
        self.thread.join();
        _ = linux.close(self.wake_fd);
        self.ctx.deinit();
        for (&self.selections) |*selection| selection.deinit(self.a);
        self.a.free(self.name);
        self.a.destroy(self);
    }
    pub fn deinit(self: *Clipboard) void {
        self.stopping.store(true, .release);
        self.wake();
        self.join();
    }
    /// Transfer to the platform's shutdown queue. Join it before freeing Io
    /// or the allocator, even if a replacement display has already attached.
    pub fn startHandover(self: *Clipboard) void {
        self.stopping.store(true, .release);
        self.wake();
        lockQueue();
        defer queue_mutex.unlock();
        self.next = handovers;
        handovers = self;
    }
    fn selectionAtom(self: *Clipboard, kind: Kind) u32 {
        return if (kind == .standard) self.atoms.CLIPBOARD else 1;
    }
    fn selectionFor(self: *Clipboard, atom: u32) ?*Selection {
        return if (atom == self.atoms.CLIPBOARD) &self.selections[0] else if (atom == 1) &self.selections[1] else null;
    }
    pub fn isOwner(self: *Clipboard, kind: Kind) bool {
        // A synchronous reply can pull pending requests into XCB's queue
        // without leaving the connection fd readable.
        defer self.wake();
        return (n.owner(self.ctx.c, self.selectionAtom(kind)) catch 0) == self.ctx.win;
    }
    pub fn set(self: *Clipboard, kind: Kind, item: Item, config: WaitConfig) !void {
        var incoming: Selection = .{ .item = item, .owned = true };
        defer incoming.deinit(self.a);
        if (self.stopped.load(.acquire)) return error.ServiceStopped;
        defer self.wake();
        incoming.plain = try item.text(self.a);
        if (kind == .standard) for (item.entries()) |*entry| {
            if (entry.* != .image) continue;
            incoming.image_atom = try n.intern(self.ctx.c, entry.image.formatRef().mimeType(), false);
            incoming.image = entry.image.bytes();
            break;
        };
        const atom = self.selectionAtom(kind);
        const selection = self.selectionFor(atom).?;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try n.check(self.ctx.c, n.xcb_set_selection_owner_checked(self.ctx.c, self.ctx.win, atom, 0));
        if (!self.isOwner(kind)) return error.ClipboardOccupied;
        incoming.generation = selection.generation +% 1;
        std.mem.swap(Selection, selection, &incoming);
        const gen = selection.generation;
        while (selection.owned and selection.generation == gen and !self.stopped.load(.acquire)) {
            switch (config) {
                .none => return,
                .until => |end_time| if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= end_time.nanoseconds) return,
                .forever => {},
            }
            self.mutex.unlock(self.io);
            _ = n.poll(&.{}, 0, 5);
            self.mutex.lockUncancelable(self.io);
        }
    }
    pub fn getAny(self: *Clipboard, kind: Kind, prefs: *const Preferences) !?Item {
        const atom = self.selectionAtom(kind);
        if (self.isOwner(kind)) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const selection = self.selectionFor(atom).?;
            const item = selection.item orelse return null;
            if (kind == .standard) return item.clone();
            return try Item.newString(self.a, selection.plain orelse "");
        }
        const reader = Reader{ .ctx = try Context.init(self.name, self.root), .a = self.a, .atoms = &self.atoms, .selection = atom };
        defer reader.ctx.deinit();
        const formats = reader.convert(self.atoms.TARGETS, until(timeout)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        defer if (formats) |v| v.deinit(self.a);
        var offered: std.ArrayList(u32) = .empty;
        defer offered.deinit(self.a);
        const targets: ?[]const u32 = if (formats != null and formats.?.kind == 4) blk: {
            var iter = std.mem.window(u8, formats.?.bytes, 4, 4);
            while (iter.next()) |word| if (word.len == 4) {
                try offered.append(self.a, std.mem.readInt(u32, word[0..4], @import("builtin").cpu.arch.endian()));
            };
            break :blk offered.items;
        } else null;
        var images: Candidates = .{};
        defer images.deinit(self.a);
        try images.collect(reader, targets, prefs);
        return representations(self.a, &images, &self.atoms.text(), targets, until(timeout), reader);
    }
    fn wake(self: *Clipboard) void {
        const value: u64 = 1;
        while (linux.errno(linux.write(self.wake_fd, std.mem.asBytes(&value), 8)) == .INTR) {}
    }
    fn waitForRequests(self: *Clipboard, deadline: ?i64) !void {
        const c = self.ctx.c;
        if (n.xcb_connection_has_error(c) != 0) return error.Disconnected;
        var fds = [_]n.Poll{ .{ .fd = n.xcb_get_file_descriptor(c) }, .{ .fd = self.wake_fd } };
        const ms: c_int = if (deadline) |end| @intCast(@divTrunc(@max(0, end - n.now()) + 999999, 1000000)) else -1;
        const result = n.poll(&fds, fds.len, ms);
        if (result < 0 and std.posix.errno(result) == .INTR) return;
        if (result < 0 or (fds[0].revents | fds[1].revents) & 0x38 != 0) return error.Disconnected;
        if (fds[1].revents & 1 != 0) {
            var value: u64 = 0;
            _ = linux.read(self.wake_fd, std.mem.asBytes(&value), 8);
        }
    }
    fn serve(self: *Clipboard) void {
        defer self.stopped.store(true, .release);
        const c = self.ctx.c;
        var deadline: ?i64 = null;
        while (true) {
            if (deadline) |end_time| {
                if (n.now() >= end_time) return;
            } else if (self.stopping.load(.acquire)) {
                if (!self.isOwner(.standard) or (n.owner(c, self.atoms.CLIPBOARD_MANAGER) catch 0) == 0) return;
                deadline = until(handover_timeout);
                _ = n.xcb_convert_selection(c, self.ctx.win, self.atoms.CLIPBOARD_MANAGER, self.atoms.SAVE_TARGETS, self.atoms.ARBOARD_CLIPBOARD, 0);
                _ = n.xcb_flush(c);
            }
            const raw = n.xcb_poll_for_event(c) orelse {
                self.waitForRequests(deadline) catch return;
                continue;
            };
            defer n.free(raw);
            const ev: *Event = @ptrCast(raw);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            switch (ev.kind & 127) {
                28 => if (ev.property.state == 1) self.advance(ev.property.window, ev.property.atom),
                29 => if (self.selectionFor(ev.clear.selection)) |s| {
                    if ((n.owner(c, ev.clear.selection) catch 0) != self.ctx.win) s.owned = false;
                },
                30 => {
                    const req = ev.request;
                    if (req.owner != self.ctx.win) continue;
                    const prop = if (req.property != 0) req.property else req.target;
                    const success = self.answer(ev, prop) catch false;
                    const reply = Event{
                        .notify = .{ .time = req.time, .requestor = req.requestor, .selection = req.selection, .target = req.target, .property = if (success) prop else 0 },
                    };
                    n.check(c, n.xcb_send_event_checked(c, 0, req.requestor, 0, &reply)) catch {};
                },
                31 => if (deadline != null and ev.notify.selection == self.atoms.CLIPBOARD_MANAGER and ev.notify.target == self.atoms.SAVE_TARGETS) return,
                else => {},
            }
        }
    }
    fn answer(self: *Clipboard, ev: *const Event, prop: u32) !bool {
        const req = ev.request;
        const s = self.selectionFor(req.selection) orelse return false;
        if (!s.owned) return false;
        const c = self.ctx.c;
        if (req.target == self.atoms.TARGETS) {
            var buf: [6]u32 = undefined;
            try n.change(c, req.requestor, prop, 4, u32, s.targets(&self.atoms, &buf));
        } else if (req.target == self.atoms.SAVE_TARGETS) {
            try n.change(c, req.requestor, prop, 4, u32, &.{});
        } else {
            const data = s.data(&self.atoms, req.target) orelse return false;
            if (data.len <= self.chunkSize()) try n.change(c, req.requestor, prop, req.target, u8, data) else {
                for (&self.transfers) |*slot| {
                    if (slot.* != null and slot.*.?.deadline > n.now()) continue;
                    try n.check(c, n.xcb_change_window_attributes_checked(c, req.requestor, 1 << 11, &[_]u32{1 << 22}));
                    try n.change(c, req.requestor, prop, self.atoms.INCR, u32, &.{@intCast(@min(data.len, 0xffffffff))});
                    slot.* = .{
                        .selection = req.selection,
                        .generation = s.generation,
                        .target = req.target,
                        .property = prop,
                        .requestor = req.requestor,
                        .deadline = until(timeout),
                    };
                    return true;
                }
                return false;
            }
        }
        return true;
    }
    fn chunkSize(self: *Clipboard) usize {
        return @min(256 * 1024, @as(usize, n.xcb_get_maximum_request_length(self.ctx.c)) * 4 -| 28);
    }
    fn advance(self: *Clipboard, win: u32, prop: u32) void {
        for (&self.transfers) |*slot| {
            const t = if (slot.*) |*transfer| transfer else continue;
            if (t.requestor != win or t.property != prop) continue;
            const selection = self.selectionFor(t.selection).?;
            const bytes = if (t.generation == selection.generation and n.now() < t.deadline) selection.data(&self.atoms, t.target) orelse "" else "";
            const start = @min(bytes.len, t.offset);
            const end = @min(bytes.len, start + self.chunkSize());
            n.change(self.ctx.c, win, prop, t.target, u8, bytes[start..end]) catch {
                slot.* = null;
                return;
            };
            t.offset = end;
            t.deadline = until(timeout);
            if (start == end) slot.* = null;
            return;
        }
    }
};

var queue_mutex: std.atomic.Mutex = .unlocked;
var handovers: ?*Clipboard = null;
fn lockQueue() void {
    while (!queue_mutex.tryLock()) std.atomic.spinLoopHint();
}
pub fn waitForClipboardHandovers() void {
    lockQueue();
    var head = handovers;
    handovers = null;
    queue_mutex.unlock();
    while (head) |service| {
        head = service.next;
        service.join();
    }
}

const SyntheticReader = struct {
    a: Allocator,
    calls: usize = 0,
    mode: enum { empty, decline, text, image, wrong } = .empty,
    fn expired(self: *SyntheticReader, deadline: i64) bool {
        return self.calls >= deadline;
    }
    fn convert(self: *SyntheticReader, atom: u32, _: i64) !?Data {
        self.calls += 1;
        if (atom == 31) return .{ .kind = 31, .bytes = try self.a.dupe(u8, "Caf\xe9") };
        if (atom == 10) switch (self.mode) {
            .decline => return null,
            .empty => return .{ .kind = 10, .bytes = try self.a.alloc(u8, 0) },
            .text => return .{ .kind = 31, .bytes = try self.a.dupe(u8, "fallback") },
            .image => return .{ .kind = 11, .bytes = try self.a.dupe(u8, "jpeg") },
            .wrong => return .{ .kind = 99, .bytes = try self.a.dupe(u8, "invalid") },
        };
        return .{ .kind = atom, .bytes = try self.a.dupe(u8, "second image") };
    }
};
fn tryFormats(a: Allocator) !void {
    var images: Candidates = .{};
    defer images.deinit(a);
    try images.add(a, 10, .PNG);
    try images.add(a, 11, .JPEG);
    try images.add(a, 10, .GIF);
    try std.testing.expectEqual(2, images.list.items.len);
    const prefs: Preferences = .{};
    std.mem.sort(Candidate, images.list.items, &prefs, Candidate.less);
    for ([_]@FieldType(SyntheticReader, "mode"){ .empty, .decline, .text }) |mode| {
        var reader: SyntheticReader = .{ .a = a, .mode = mode };
        var value = (try representations(a, &images, &.{31}, &.{ 10, 11, 31 }, 10, &reader)).?;
        defer value.deinit();
        try std.testing.expectEqual(2, reader.calls);
        try std.testing.expectEqualStrings("second image", value.entries()[0].image.bytes());
    }
    var reader: SyntheticReader = .{ .a = a, .mode = .text };
    var value = (try representations(a, &images, &.{31}, null, 1, &reader)).?;
    defer value.deinit();
    try std.testing.expectEqualStrings("fallback", value.entries()[0].string.text());
    reader.calls = 0;
    try std.testing.expectEqual(null, try representations(a, &images, &.{31}, null, 0, &reader));
    try std.testing.expectEqual(0, reader.calls);
}
test "declined, empty and text images retry, retaining fallback across failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, tryFormats, .{});
}
test "clipboard aliases, Latin-1, malformed representations and missing TARGETS" {
    const a = std.testing.allocator;
    var images: Candidates = .{};
    defer images.deinit(a);
    try images.add(a, 10, .PNG);
    var reader: SyntheticReader = .{ .a = a };
    var item = (try representations(a, &images, &.{31}, null, 10, &reader)).?;
    defer item.deinit();
    try std.testing.expectEqualStrings("Café", item.entries()[0].string.text());
    reader.mode = .wrong;
    try std.testing.expectError(error.ConversionFailure, representations(a, &images, &.{31}, &.{ 10, 31 }, 10, &reader));
    try images.add(a, 11, .JPEG);
    reader.mode = .image;
    var jpeg = (try representations(a, &images, &.{31}, null, 10, &reader)).?;
    defer jpeg.deinit();
    try std.testing.expect(jpeg.entries()[0].image.formatRef().eql(.JPEG));
    var atoms = std.mem.zeroes(n.Atoms);
    atoms.TARGETS = 1;
    atoms.SAVE_TARGETS = 2;
    atoms.UTF8_STRING = 3;
    atoms.@"text/plain;charset=utf-8" = 4;
    atoms.@"text/plain;charset=UTF-8" = 5;
    var plain = "hello".*;
    const selection = Selection{ .plain = &plain, .image_atom = 9 };
    var buf: [6]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 9, 3, 4, 5 }, selection.targets(&atoms, &buf));
    try std.testing.expectEqualStrings("hello", selection.data(&atoms, 5).?);
    try std.testing.expectEqual(null, selection.data(&atoms, 999));
}

test "TARGETS budget does not hide preferred canonical images, repeated atoms or text" {
    const Lookup = struct {
        calls: usize = 0,
        fn request(self: *@This(), atom: u32) n.Cookie {
            self.calls += 1;
            return .{ .sequence = atom };
        }
        fn resolve(_: *@This(), a: Allocator, cookie: n.Cookie) !?Format {
            return Format.fromMimeType(a, if (cookie.sequence == 1000) "image/custom" else "application/octet-stream");
        }
    };
    const a = std.testing.allocator;
    var known: Candidates = .{};
    defer known.deinit(a);
    var list: Candidates = .{};
    defer list.deinit(a);
    try known.add(a, 77, .PNG);
    try known.add(a, 78, .JPEG);
    var prefs = try Preferences.init(a, &.{.JPEG});
    defer prefs.deinit();
    var offers: [305]u32 = undefined;
    for (offers[0..300], 0..) |*atom, i| atom.* = @intCast(i + 1000);
    offers[300..].* = .{ 77, 1000, 78, 31, 77 };
    var lookup: Lookup = .{};
    try list.advertised(a, &known, &offers, &std.mem.zeroes(n.Atoms), &prefs, &lookup);
    try std.testing.expectEqual(256, lookup.calls);
    try std.testing.expectEqual(3, list.list.items.len);
    try std.testing.expectEqual(78, list.list.items[0].atom);
    try std.testing.expectEqual(77, list.list.items[1].atom);
    try std.testing.expectEqual(1000, list.list.items[2].atom);
}
