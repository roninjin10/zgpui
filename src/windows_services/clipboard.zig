//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/clipboard.rs.
//! Preparation, format discovery and selection are independent of the open
//! clipboard. Only successful SetClipboardData calls transfer allocations.
const std = @import("std");
const com = @import("com.zig");
const wic = @import("wic.zig");
const c = @import("../clipboard.zig");
const Format = c.ImageFormat;
const Preferences = c.ClipboardImagePreferences;
const Item = c.ClipboardItem;
const Entry = c.ClipboardEntry;
const Allocator = std.mem.Allocator;
const Handle = com.Handle;
const t = std.testing;

const unicode_text = 13;
const hdrop = 15;
const dib_id = 8;
const hash_name = "GPUI internal text hash";
const metadata_name = "GPUI internal metadata";
extern "user32" fn RegisterClipboardFormatW(com.Wide) callconv(com.abi) u32;
extern "user32" fn GetClipboardFormatNameW(u32, [*]u16, i32) callconv(com.abi) i32;
extern "user32" fn OpenClipboard(?com.HWND) callconv(com.abi) i32;
extern "user32" fn CloseClipboard() callconv(com.abi) i32;
extern "user32" fn EmptyClipboard() callconv(com.abi) i32;
extern "user32" fn GetClipboardOwner() callconv(com.abi) ?com.HWND;
extern "user32" fn SetClipboardData(u32, Handle) callconv(com.abi) ?Handle;
extern "user32" fn GetClipboardData(u32) callconv(com.abi) ?Handle;
extern "user32" fn CountClipboardFormats() callconv(com.abi) i32;
extern "user32" fn EnumClipboardFormats(u32) callconv(com.abi) u32;
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(com.abi) ?Handle;
extern "kernel32" fn GlobalFree(Handle) callconv(com.abi) ?Handle;
extern "kernel32" fn GlobalSize(Handle) callconv(com.abi) usize;
extern "kernel32" fn GlobalLock(Handle) callconv(com.abi) ?[*]u8;
extern "kernel32" fn GlobalUnlock(Handle) callconv(com.abi) i32;
extern "kernel32" fn GetFullPathNameW(com.Wide, u32, ?[*]u16, ?*[*:0]u16) callconv(com.abi) u32;
extern "shell32" fn DragQueryFileW(Handle, u32, ?[*]u16, u32) callconv(com.abi) u32;

/// A movable, unlocked HGLOBAL for CF_HDROP or a clipboard representation.
/// Call take only after the receiving OLE object or Windows accepts ownership.
pub const Global = struct {
    handle: ?Handle,

    pub fn init(bytes: []const u8) !Global {
        if (!com.windows) return error.UnsupportedPlatform;
        const h = GlobalAlloc(0x42, bytes.len) orelse return error.GlobalAllocFailed; // movable, zero padding
        errdefer _ = GlobalFree(h);
        const ptr = GlobalLock(h) orelse return error.GlobalLockFailed;
        defer _ = GlobalUnlock(h);
        @memcpy(ptr[0..bytes.len], bytes);
        return .{ .handle = h };
    }
    pub fn take(self: *Global) Handle {
        defer self.handle = null;
        return self.handle.?;
    }
    pub fn deinit(self: *Global) void {
        if (com.windows) if (self.handle) |h| {
            _ = GlobalFree(h);
        };
        self.handle = null;
    }
};

const Locked = struct {
    handle: ?Handle = null,
    bytes: []const u8,
    fn init(h: Handle) ?Locked {
        const size = GlobalSize(h);
        const ptr = GlobalLock(h) orelse return null;
        return .{ .handle = h, .bytes = ptr[0..size] };
    }
    fn deinit(self: Locked) void {
        if (com.windows) if (self.handle) |h| {
            _ = GlobalUnlock(h);
        };
    }
};

/// Build a Unicode DROPFILES block shared with OLE external drags.
/// A failed push leaves the existing list intact.
pub const DropFiles = struct {
    allocator: Allocator,
    wide: std.ArrayList(u16) = .empty,

    pub fn init(a: Allocator) DropFiles {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *DropFiles) void {
        self.wide.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn push(self: *DropFiles, path: []const u8) !void {
        if (std.mem.findScalar(u8, path, 0) != null) return error.PathContainsNul;
        if (!std.unicode.wtf8ValidateSlice(path)) return error.InvalidWtf8;
        const n = try std.unicode.calcWtf16LeLen(path);
        const words = try self.wide.addManyAsSlice(self.allocator, n + 1);
        errdefer self.wide.items.len -= n + 1;
        _ = try std.unicode.wtf8ToWtf16Le(words[0..n], path);
        words[n] = 0;
    }
    /// Caller owns the packed block, including the extra terminating word.
    pub fn encode(self: *const DropFiles, a: Allocator) ![]u8 {
        if (self.wide.items.len == 0) return error.EmptyFileList;
        const names = std.mem.sliceAsBytes(self.wide.items);
        const bytes = try a.alloc(u8, try std.math.add(usize, names.len, 22));
        @memset(bytes[0..20], 0);
        bytes[0] = 20;
        bytes[16] = 1;
        @memcpy(bytes[20..][0..names.len], names);
        @memset(bytes[bytes.len - 2 ..], 0);
        return bytes;
    }
    pub fn intoGlobal(self: *const DropFiles) !Global {
        const bytes = try self.encode(self.allocator);
        defer self.allocator.free(bytes);
        return Global.init(bytes);
    }
};

/// Enumerate a borrowed HDROP. visitor.call(name) borrows UTF-8 for one call.
/// DragQueryFileW handles ANSI lists as well as Unicode shell drags.
pub fn withFileNames(a: Allocator, drop: Handle, visitor: anytype) !void {
    if (!com.windows) return error.UnsupportedPlatform;
    const count = DragQueryFileW(drop, 0xffffffff, null, 0);
    for (0..count) |i| {
        const n = DragQueryFileW(drop, @intCast(i), null, 0);
        if (n == 0 or n == 0xffffffff) continue;
        const buffer = try a.alloc(u16, n + 1);
        defer a.free(buffer);
        if (DragQueryFileW(drop, @intCast(i), buffer.ptr, n + 1) != n) continue;
        const name = std.unicode.utf16LeToUtf8Alloc(a, buffer[0..n]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer a.free(name);
        try visitor.call(name);
    }
}

const Names = struct {
    a: Allocator,
    paths: std.ArrayList([]const u8) = .empty,
    pub fn call(self: *Names, name: []const u8) !void {
        const copy = try self.a.dupe(u8, name);
        errdefer self.a.free(copy);
        try self.paths.append(self.a, copy);
    }
    fn deinit(self: *Names) void {
        for (self.paths.items) |path| self.a.free(path);
        self.paths.deinit(self.a);
    }
};

/// Copy a borrowed HDROP into GPUI's immutable file-list owner.
pub fn readFiles(a: Allocator, drop: Handle) !c.ExternalPaths {
    var names: Names = .{ .a = a };
    defer names.deinit();
    try withFileNames(a, drop, &names);
    return c.ExternalPaths.init(a, names.paths.items);
}

/// Add the 14-byte BMP file header, using checked palette and mask sizes.
pub fn convertDibToBmp(a: Allocator, dib: []const u8) !?[]u8 {
    if (dib.len < 40 or dib.len > std.math.maxInt(u32) - 14) return null;
    const header = std.mem.readInt(u32, dib[0..4], .little);
    const bits = std.mem.readInt(u16, dib[14..16], .little);
    const compression = std.mem.readInt(u32, dib[16..20], .little);
    const table: u32 = if (bits <= 8) blk: {
        const used = std.mem.readInt(u32, dib[32..36], .little);
        const count = if (used == 0) @as(u32, 1) << @intCast(bits) else used;
        break :blk std.math.mul(u32, count, 4) catch return null;
    } else if (compression == 3 and header == 40) 12 else 0;
    const offset = std.math.add(u32, header, 14) catch return null;
    const pixel_offset = std.math.add(u32, offset, table) catch return null;
    const result = try a.alloc(u8, dib.len + 14);
    @memcpy(result[0..2], "BM");
    std.mem.writeInt(u32, result[2..6], @intCast(result.len), .little);
    @memset(result[6..10], 0);
    std.mem.writeInt(u32, result[10..14], pixel_offset, .little);
    @memcpy(result[14..], dib);
    return result;
}

fn imageName(format: *const Format) []const u8 {
    if (format.eql(Format.PNG)) return "PNG";
    if (format.eql(Format.GIF)) return "GIF";
    if (format.eql(Format.JPEG)) return "JFIF";
    return format.mimeType();
}

fn imageFormat(a: Allocator, name: []const u8) !?Format {
    if (std.ascii.eqlIgnoreCase(name, "PNG")) return Format.PNG;
    if (std.ascii.eqlIgnoreCase(name, "GIF")) return Format.GIF;
    if (std.ascii.eqlIgnoreCase(name, "JFIF")) return Format.JPEG;
    return Format.fromMimeType(a, name);
}

fn register(name: []const u8) !u32 {
    var buffer: [256]u16 = undefined;
    if (name.len >= buffer.len) return error.InvalidFormat;
    const n = try std.unicode.utf8ToUtf16Le(&buffer, name);
    buffer[n] = 0;
    const id = RegisterClipboardFormatW(buffer[0..n :0]);
    if (id == 0) return error.FormatRegistrationFailed;
    return id;
}

fn absolute(a: Allocator, path: []const u8) ![]u8 {
    if (!com.windows) return error.UnsupportedPlatform;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    defer a.free(wide);
    var size = GetFullPathNameW(wide.ptr, 0, null, null);
    while (size > 0) {
        const buffer = try a.alloc(u16, size);
        defer a.free(buffer);
        const n = GetFullPathNameW(wide.ptr, size, buffer.ptr, null);
        if (n == 0) break;
        if (n < size) return std.unicode.utf16LeToUtf8Alloc(a, buffer[0..n]);
        if (n == size) break;
        size = n;
    }
    return error.InvalidPath;
}

fn isSep(b: u8) bool {
    return b == '/' or b == '\\';
}

fn fullyQualified(path: []const u8) bool {
    return (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and isSep(path[2])) or
        (path.len >= 2 and isSep(path[0]) and isSep(path[1]));
}

const Payload = struct {
    id: u32 = 0,
    name: []const u8 = "",
    bytes: []const u8,
};

fn stringBytes(a: Allocator, str: []const u8) ![]const u8 {
    const words = try std.unicode.utf8ToUtf16LeAllocZ(a, str);
    return std.mem.sliceAsBytes(words.ptr[0 .. words.len + 1]);
}

fn pngFallback(a: Allocator, item: *const Item, comptime convert: anytype) !?[]u8 {
    for (item.entries()) |*entry| {
        if (entry.* == .image and entry.image.image_format.eql(Format.PNG)) return null;
    }
    for (item.entries()) |*entry| {
        if (entry.* != .image or entry.image.image_format.eql(Format.SVG)) continue;
        const png = convert(a, entry.image.bytes(), .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        return png;
    }
    return null;
}

/// Temporary allocations live in the caller's arena. Image bytes and MIME
/// names borrow the immutable item until all HGLOBALs have been prepared.
fn prepare(a: Allocator, item: *const Item, comptime resolve: anytype, comptime convert: anytype) ![]const Payload {
    var payloads: std.ArrayList(Payload) = .empty;
    var files = DropFiles.init(a);
    var index: ?usize = null;
    for (item.entries()) |*entry| switch (entry.*) {
        .string => |*s| {
            const plain = try std.mem.replaceOwned(u8, a, s.text(), "\r\n", "\n");
            std.mem.replaceScalar(u8, plain, 0, ' ');
            const crlf = try std.mem.replaceOwned(u8, a, plain, "\n", "\r\n");
            try payloads.append(a, .{ .id = unicode_text, .bytes = try stringBytes(a, crlf) });
            if (s.metadata) |*metadata| {
                const hash = try a.create([8]u8);
                std.mem.writeInt(u64, hash, c.ClipboardString.textHash(plain), .little);
                try payloads.append(a, .{ .name = hash_name, .bytes = hash });
                try payloads.append(a, .{ .name = metadata_name, .bytes = try stringBytes(a, metadata.asStr()) });
            }
        },
        .image => |*image| try payloads.append(a, .{ .name = imageName(&image.image_format), .bytes = image.bytes() }),
        .external_paths => |*paths| for (paths.paths()) |path| {
            if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidPath;
            if (std.mem.findScalar(u8, path, 0) != null) return error.PathContainsNul;
            if (index == null) index = payloads.items.len;
            try files.push(if (fullyQualified(path)) path else try resolve(a, path));
        },
    };
    if (index) |i| try payloads.insert(a, i, .{ .id = hdrop, .bytes = try files.encode(a) });
    if (try pngFallback(a, item, convert)) |png| try payloads.append(a, .{ .name = "PNG", .bytes = png });
    return payloads.items;
}

const Prepared = struct { id: u32, global: Global };
fn publish(formats: []Prepared, sink: anytype) !void {
    for (formats) |*format| {
        try sink.set(format.id, format.global.handle.?);
        _ = format.global.take();
    }
}
const Sink = struct {
    fn set(_: Sink, id: u32, h: Handle) !void {
        _ = SetClipboardData(id, h) orelse return error.SetClipboardFailed;
    }
};

fn close() void {
    if (CloseClipboard() == 0) std.log.warn("CloseClipboard failed", .{});
}

/// Borrow item. The owner must be a live platform HWND. Conversion and all
/// native allocations finish before opening and clearing the clipboard.
pub fn writeToClipboard(a: Allocator, owner: usize, item: *const Item) !void {
    if (!com.windows) return error.UnsupportedPlatform;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const payloads = try prepare(temp, item, absolute, wic.convertToPng);
    if (payloads.len == 0) return;
    if (owner == 0 or owner == std.math.maxInt(usize)) return error.MissingOwner;
    const hwnd: com.HWND = @ptrFromInt(owner);
    const formats = try temp.alloc(Prepared, payloads.len);
    var ready: usize = 0;
    defer for (formats[0..ready]) |*f| f.global.deinit();
    for (payloads, formats) |payload, *format| {
        const id = if (payload.id == 0) try register(payload.name) else payload.id;
        format.* = .{ .id = id, .global = try Global.init(payload.bytes) };
        ready += 1;
    }
    if (OpenClipboard(hwnd) == 0) return error.ClipboardUnavailable;
    defer close();
    if (EmptyClipboard() == 0) return error.EmptyClipboardFailed;
    if (GetClipboardOwner() != hwnd) return error.LostClipboardOwnership;
    try publish(formats, Sink{});
}

fn decodeString(a: Allocator, bytes: []const u8) ![]u8 {
    // Foreign blocks may have an odd length, unaligned address, no NUL,
    // or an unpaired surrogate. Windows text is explicitly little-endian.
    const words = try a.alloc(u16, bytes.len / 2);
    defer a.free(words);
    @memcpy(std.mem.sliceAsBytes(words), bytes[0 .. words.len * 2]);
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf16Le(std.mem.sliceTo(words, 0))});
}

fn readString(a: Allocator, source: anytype) !?Entry {
    const raw = source.data(unicode_text) orelse return null;
    defer raw.deinit();
    const decoded = try decodeString(a, raw.bytes);
    defer a.free(decoded);
    const text = try std.mem.replaceOwned(u8, a, decoded, "\r\n", "\n");
    defer a.free(text);
    var metadata: ?[]u8 = null;
    defer if (metadata) |value| a.free(value);
    if (source.named(hash_name)) |hash| {
        defer hash.deinit();
        if (hash.bytes.len >= 8 and std.mem.readInt(u64, hash.bytes[0..8], .little) == c.ClipboardString.textHash(text)) {
            if (source.named(metadata_name)) |m| {
                defer m.deinit();
                metadata = try decodeString(a, m.bytes);
            }
        }
    }
    return .{ .string = try .initWithOptions(a, text, .{ .metadata = metadata }) };
}

const Candidate = struct {
    id: u32,
    format: Format,
    rank: usize,

    fn less(_: void, x: Candidate, y: Candidate) bool {
        return x.rank < y.rank;
    }
    fn read(self: *const Candidate, a: Allocator, source: anytype) !?Entry {
        const locked = source.data(self.id) orelse return null;
        defer locked.deinit();
        if (locked.bytes.len == 0) return null;
        const bmp = if (self.id == dib_id) try convertDibToBmp(a, locked.bytes) orelse return null else null;
        defer if (bmp) |bytes| a.free(bytes);
        return .{ .image = try .fromBytes(a, self.format, bmp orelse locked.bytes) };
    }
};

const Native = struct {
    remaining: i32,
    last: u32 = 0,
    fn next(self: *Native) ?u32 {
        if (self.remaining <= 0) return null;
        self.remaining -= 1;
        self.last = EnumClipboardFormats(self.last);
        return if (self.last == 0) null else self.last;
    }
    fn data(_: *Native, id: u32) ?Locked {
        return Locked.init(GetClipboardData(id) orelse return null);
    }
    fn named(self: *Native, name: []const u8) ?Locked {
        return self.data(register(name) catch return null);
    }
    fn image(_: *Native, a: Allocator, id: u32) !?Format {
        var buffer: [256]u16 = undefined;
        const len = GetClipboardFormatNameW(id, &buffer, buffer.len);
        if (len <= 0) return null;
        const name = std.unicode.utf16LeToUtf8Alloc(a, buffer[0..@intCast(len)]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer a.free(name);
        return imageFormat(a, name);
    }
    fn files(_: *Native, a: Allocator) !?c.ExternalPaths {
        const drop = GetClipboardData(hdrop) orelse return null;
        return try readFiles(a, drop);
    }
};

fn read(a: Allocator, source: anytype, prefs: ?*const Preferences) !?Item {
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit();
        entries.deinit(a);
    }
    try entries.ensureTotalCapacity(a, 3);
    var images: std.ArrayList(Candidate) = .empty;
    defer {
        for (images.items) |*image| image.format.deinit();
        images.deinit(a);
    }
    var image_index: usize = 0;
    var have_text = false;
    var have_files = false;
    const defaults: Preferences = .{};
    while (source.next()) |id| {
        if (id == unicode_text and !have_text) {
            if (try readString(a, source)) |entry| {
                entries.appendAssumeCapacity(entry);
                have_text = true;
            }
        } else if (id == hdrop and !have_files) {
            if (try source.files(a)) |paths| {
                entries.appendAssumeCapacity(.{ .external_paths = paths });
                have_files = true;
            }
        } else if (id == dib_id or id >= 0xc000) {
            var format = if (id == dib_id) Format.BMP else try source.image(a, id) orelse continue;
            errdefer format.deinit();
            const rank = if (prefs) |p| p.rank(format) else @intFromBool(defaults.rank(format) == defaults.formats().len);
            if (images.items.len == 0) image_index = entries.items.len;
            try images.append(a, .{ .id = id, .format = format, .rank = rank });
        }
    }
    std.mem.sort(Candidate, images.items, {}, Candidate.less);
    for (images.items) |*candidate| {
        if (try candidate.read(a, source)) |entry| {
            entries.insertAssumeCapacity(image_index, entry);
            break;
        }
    }
    if (entries.items.len == 0) return null;
    return try Item.init(a, entries.items);
}

/// Caller owns the returned item. A missing preference keeps the sender's
/// order among built-in formats, unlike an explicit default preference.
pub fn readFromClipboard(a: Allocator, prefs: ?*const Preferences) !?Item {
    if (!com.windows) return error.UnsupportedPlatform;
    if (OpenClipboard(null) == 0) return error.ClipboardUnavailable;
    defer close();
    var source: Native = .{ .remaining = CountClipboardFormats() };
    const result = try read(a, &source, prefs);
    if (result == null) {
        source = .{ .remaining = CountClipboardFormats() };
        while (source.next()) |id| {
            var buf: [64]u16 = undefined;
            const n = GetClipboardFormatNameW(id, &buf, buf.len);
            std.log.warn("Unsupported clipboard format {d} {f}", .{ id, std.unicode.fmtUtf16Le(buf[0..@intCast(@max(0, n))]) });
        }
    }
    return result;
}

/// Platform clipboard hooks. Keep the hidden owner window alive through writes.
pub const Clipboard = struct {
    allocator: Allocator,
    owner: usize,
    preferences: ?Preferences = null,

    pub fn init(a: Allocator, owner: usize) Clipboard {
        return .{ .allocator = a, .owner = owner };
    }
    pub fn deinit(self: *Clipboard) void {
        if (self.preferences) |*p| p.deinit();
        self.* = undefined;
    }
    pub fn setClipboardImagePreferences(self: *Clipboard, value: Preferences) void {
        const next = value.clone();
        if (self.preferences) |*p| p.deinit();
        self.preferences = next;
    }
    pub fn readClipboard(self: *const Clipboard, kind: c.ClipboardKind) ?Item {
        if (kind != .standard) return null;
        // A delayed-rendering clipboard owner may re-enter GPUI during a read.
        var prefs = if (self.preferences) |*p| p.clone() else null;
        defer if (prefs) |*p| p.deinit();
        return readFromClipboard(self.allocator, if (prefs) |*p| p else null) catch |err| {
            std.log.warn("Clipboard read failed ({s})", .{@errorName(err)});
            return null;
        };
    }
    /// Consume item even on native failure.
    pub fn writeClipboard(self: *const Clipboard, kind: c.ClipboardKind, item: Item) void {
        var owned = item;
        defer owned.deinit();
        if (kind == .standard) writeToClipboard(self.allocator, self.owner, &owned) catch |err| {
            std.log.warn("Clipboard write failed ({s})", .{@errorName(err)});
        };
    }
};

// Synthetic format enumeration uses the production decoder and selection logic.
const Fixture = struct {
    payloads: []const Payload,
    cursor: usize = 0,
    fn next(self: *Fixture) ?u32 {
        if (self.cursor >= self.payloads.len) return null;
        defer self.cursor += 1;
        const id = self.payloads[self.cursor].id;
        return if (id != 0) id else @intCast(0xc000 + self.cursor);
    }
    fn data(self: *Fixture, id: u32) ?Locked {
        if (id >= 0xc000) return .{ .bytes = self.payloads[id - 0xc000].bytes };
        for (self.payloads) |v| if (v.id == id) return .{ .bytes = v.bytes };
        return null;
    }
    fn named(self: *Fixture, name: []const u8) ?Locked {
        for (self.payloads) |v| if (std.mem.eql(u8, name, v.name)) return .{ .bytes = v.bytes };
        return null;
    }
    fn image(self: *Fixture, a: Allocator, id: u32) !?Format {
        return imageFormat(a, self.payloads[id - 0xc000].name);
    }
    fn files(self: *Fixture, a: Allocator) !?c.ExternalPaths {
        const bytes = self.data(hdrop).?.bytes;
        try t.expectEqual(20, std.mem.readInt(u32, bytes[0..4], .little));
        try t.expectEqual(1, std.mem.readInt(u32, bytes[16..20], .little));
        var names: Names = .{ .a = a };
        defer names.deinit();
        var start: usize = 20;
        var i = start;
        while (i + 1 < bytes.len) : (i += 2) {
            if (bytes[i] != 0 or bytes[i + 1] != 0) continue;
            if (i == start) break;
            const name = try decodeString(a, bytes[start..i]);
            defer a.free(name);
            try names.call(name);
            start = i + 2;
        }
        try t.expectEqual(bytes.len, i + 2);
        return try c.ExternalPaths.init(a, names.paths.items);
    }
};

fn fixturePath(a: Allocator, path: []const u8) ![]u8 {
    return std.mem.concat(a, u8, &.{ "C:\\dir\\", path });
}
fn fixtureConvert(a: Allocator, bytes: []const u8, _: @import("../assets.zig").ImageDecodeLimits) ![]u8 {
    if (!std.mem.eql(u8, bytes, "valid")) return error.Unrecognized;
    return a.dupe(u8, "converted");
}

fn roundTrip(a: Allocator) !void {
    var text = try Item.newStringWithMetadata(a, "before\x00after\r\n雪\n🦀\rend", "{\"id\":5}");
    defer text.deinit();
    var files = try Item.newFiles(a, &.{"C:\\Temp\\雪.txt"});
    defer files.deinit();
    var more = try Item.newFiles(a, &.{ "🦀 folder", "\\\\server\\share\\q" });
    defer more.deinit();
    var png = try c.Image.init(a, Format.PNG, "encoded");
    defer png.deinit();
    var item = try Item.init(a, &.{ text.entries()[0], files.entries()[0], .{ .image = png }, more.entries()[0] });
    defer item.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const payloads = try prepare(arena.allocator(), &item, fixturePath, fixtureConvert);
    try t.expectEqual(5, payloads.len);
    try t.expectEqual(unicode_text, payloads[0].id);
    try t.expectEqualStrings(hash_name, payloads[1].name);
    try t.expectEqualStrings(metadata_name, payloads[2].name);
    try t.expectEqual(hdrop, payloads[3].id);
    try t.expectEqualStrings("PNG", payloads[4].name);
    const native = try decodeString(a, payloads[0].bytes);
    defer a.free(native);
    try t.expectEqualStrings("before after\r\n雪\r\n🦀\rend", native);
    var source = Fixture{ .payloads = payloads };
    var actual = (try read(a, &source, null)).?;
    defer actual.deinit();
    const entries = actual.entries();
    try t.expectEqual(3, entries.len);
    try t.expectEqualStrings("before after\n雪\n🦀\rend", entries[0].string.text());
    try t.expectEqualStrings("{\"id\":5}", entries[0].string.metadata.?.asStr());
    const names = entries[1].external_paths.paths();
    try t.expectEqual(3, names.len);
    try t.expectEqualStrings("C:\\Temp\\雪.txt", names[0]);
    try t.expectEqualStrings("C:\\dir\\🦀 folder", names[1]);
    try t.expectEqualStrings("\\\\server\\share\\q", names[2]);
    try t.expect(entries[2].image.eql(png));
}

test "clipboard prepares one file list at the first file position, validates hashes and rolls back failures" {
    try t.checkAllAllocationFailures(t.allocator, roundTrip, .{});
}

test "clipboard stale or truncated metadata and odd, unterminated or malformed UTF-16" {
    for ([_][]const u8{ "", "short", "12345678" }) |hash| {
        var f = Fixture{ .payloads = &.{
            .{ .id = unicode_text, .bytes = "x\x00\x00\xd8\x01" },
            .{ .name = hash_name, .bytes = hash },
            .{ .name = metadata_name, .bytes = "o\x00k\x00" },
        } };
        var item = (try read(t.allocator, &f, null)).?;
        defer item.deinit();
        try t.expectEqualStrings("x�", item.entries()[0].string.text());
        try t.expect(item.metadata() == null);
    }
    const empty = try decodeString(t.allocator, "X");
    defer t.allocator.free(empty);
    try t.expectEqual(0, empty.len);
}

test "clipboard rejects one bad path atomically and omits empty lists" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var empty = try Item.newFiles(a, &.{});
    defer empty.deinit();
    try t.expectEqual(0, (try prepare(a, &empty, fixturePath, fixtureConvert)).len);
    for ([_][]const u8{ "", "x\x00y", "\xed\xa0\x80" }) |bad| {
        var item = try Item.newFiles(a, &.{ "C:\\valid", bad });
        defer item.deinit();
        try t.expectError(if (bad.len == 3 and bad[0] == 'x') error.PathContainsNul else error.InvalidPath, prepare(a, &item, fixturePath, fixtureConvert));
    }
    var list = DropFiles.init(t.allocator);
    defer list.deinit();
    try t.expectError(error.EmptyFileList, list.encode(t.allocator));
    try list.push("x");
    try t.expectError(error.PathContainsNul, list.push("bad\x00path"));
    try t.expectError(error.InvalidWtf8, list.push("\xf0\x9f"));
    try t.expectEqualSlices(u16, &.{ 'x', 0 }, list.wide.items);
    try t.expect(!fullyQualified("\\root") and !fullyQualified("C:file") and fullyQualified("D:/ok"));
}

test "clipboard stable image ranking, custom MIME, failed conversions and explicit PNG" {
    const a = t.allocator;
    var custom = (try Format.init(a, "image/x-custom-image-test")).?;
    defer custom.deinit();
    var prefs = try Preferences.init(a, &.{custom});
    defer prefs.deinit();
    const formats = [_]Payload{
        .{ .name = custom.mimeType(), .bytes = "custom" },
        .{ .id = unicode_text, .bytes = "a\x00" },
        .{ .id = dib_id, .bytes = "bad" },
        .{ .name = "GIF", .bytes = "" },
        .{ .name = "JFIF", .bytes = "jpeg" },
        .{ .name = "PNG", .bytes = "png" },
    };
    const defaults = Preferences.default();
    for ([_]?*const Preferences{ null, &prefs, &defaults }, [_][]const u8{ "jpeg", "custom", "png" }) |preference, wanted| {
        var f = Fixture{ .payloads = &formats };
        var item = (try read(a, &f, preference)).?;
        defer item.deinit();
        try t.expectEqualStrings(wanted, item.entries()[0].image.bytes());
        try t.expectEqualStrings("a", item.entries()[1].string.text());
    }
    var svg = try c.Image.init(a, Format.SVG, "valid");
    defer svg.deinit();
    var invalid = try c.Image.init(a, Format.JPEG, "invalid");
    defer invalid.deinit();
    var valid = try c.Image.init(a, custom, "valid");
    defer valid.deinit();
    const entries = [_]Entry{ .{ .image = svg }, .{ .image = invalid }, .{ .image = valid }, .{ .image = c.Image.empty() } };
    for (2..5) |n| {
        var item = try Item.init(a, entries[0..n]);
        defer item.deinit();
        const bytes = try pngFallback(a, &item, fixtureConvert);
        defer if (bytes) |b| a.free(b);
        if (n == 3) try t.expectEqualStrings("converted", bytes.?) else try t.expect(bytes == null);
    }
}

test "clipboard only successful publications relinquish HGLOBALs" {
    const Fail = struct {
        calls: u32 = 0,
        fn set(self: *@This(), id: u32, _: Handle) !void {
            self.calls += 1;
            if (id == 2) return error.Refused;
        }
    };
    var sink: Fail = .{};
    var formats: [3]Prepared = undefined;
    for (&formats, 1..) |*f, i| f.* = .{ .id = @intCast(i), .global = .{ .handle = @ptrFromInt(i) } };
    try t.expectError(error.Refused, publish(&formats, &sink));
    try t.expectEqual(2, sink.calls);
    for (formats, 0..) |f, i| try t.expectEqual(i == 0, f.global.handle == null);
}

test "DIB bitfield masks are embedded in V4 and V5 headers" {
    for ([_]u8{ 40, 108, 124 }, [_]usize{ 52, 108, 124 }) |header, offset| {
        var dib: [128]u8 = @splat(0);
        dib[0] = header;
        dib[14] = 32;
        dib[16] = 3;
        dib[offset] = 30;
        const bmp = (try convertDibToBmp(t.allocator, dib[0 .. offset + 4])).?;
        defer t.allocator.free(bmp);
        const start = std.mem.readInt(u32, bmp[10..14], .little);
        try t.expectEqual(offset + 14, start);
        try t.expectEqual(30, bmp[start]);
    }
}

test "clipboard DIB palette, BI_BITFIELDS, truncation and overflow" {
    var dib: [40]u8 = @splat(0);
    dib[0] = 40;
    try t.expect(try convertDibToBmp(t.allocator, dib[0..39]) == null);
    for ([_]u8{ 8, 4, 16, 24 }, [_]u8{ 0, 3, 0, 0 }, [_]u32{ 1078, 66, 66, 54 }) |bits, used, expected| {
        dib[14] = bits;
        dib[32] = used;
        dib[16] = if (bits == 16) 3 else 0;
        const bmp = (try convertDibToBmp(t.allocator, &dib)).?;
        defer t.allocator.free(bmp);
        try t.expectEqualStrings("BM", bmp[0..2]);
        try t.expectEqual(54, std.mem.readInt(u32, bmp[2..6], .little));
        try t.expectEqual(expected, std.mem.readInt(u32, bmp[10..14], .little));
        try t.expectEqualSlices(u8, &dib, bmp[14..]);
    }
    dib[14] = 8;
    @memset(dib[32..36], 255);
    try t.expect(try convertDibToBmp(t.allocator, &dib) == null);
    std.mem.writeInt(u32, dib[32..36], 1, .little);
    @memset(dib[0..4], 255);
    try t.expect(try convertDibToBmp(t.allocator, &dib) == null);
}

test "Windows private HGLOBAL drag fixture and WIC fallback for a custom bitmap" {
    if (!com.windows) return error.SkipZigTest;
    const a = t.allocator;
    var list = DropFiles.init(a);
    defer list.deinit();
    try list.push("C:\\Temp\\雪.txt");
    try list.push("C:\\Temp\\🦀 folder");
    var global = try list.intoGlobal();
    defer global.deinit();
    var paths = try readFiles(a, global.handle.?);
    defer paths.deinit();
    try t.expectEqualStrings("C:\\Temp\\雪.txt", paths.paths()[0]);
    try t.expectEqualStrings("C:\\Temp\\🦀 folder", paths.paths()[1]);
    const apartment = try com.Apartment.init(.sta);
    defer apartment.deinit();
    var dib: [44]u8 = @splat(0);
    dib[0] = 40;
    dib[4] = 1;
    dib[8] = 1;
    dib[12] = 1;
    dib[14] = 24;
    @memcpy(dib[40..43], &[_]u8{ 30, 20, 10 });
    const bmp = (try convertDibToBmp(a, &dib)).?;
    defer a.free(bmp);
    var custom = (try Format.init(a, "image/x-custom-bitmap")).?;
    defer custom.deinit();
    var image = try c.Image.init(a, custom, bmp);
    defer image.deinit();
    var bad = try c.Image.init(a, Format.JPEG, "not an image");
    defer bad.deinit();
    var item = try Item.init(a, &.{ .{ .image = bad }, .{ .image = image } });
    defer item.deinit();
    const png = (try pngFallback(a, &item, wic.convertToPng)).?;
    defer a.free(png);
    try wic.expectPng(png, 1, 1, &.{ 30, 20, 10, 255 });
}

test "randomized UTF-16 clipboard round trips normalize text once and retain matching metadata" {
    var prng = std.Random.DefaultPrng.init(0xcf1300);
    const random = prng.random();
    const choices = [_][]const u8{ "", " ", "\x00", "\r", "\n", "\r\n", "x", "é", "雪", "🦀", "🧑‍💻" };
    for (0..300) |_| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var input: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 64)) |_| try input.appendSlice(a, choices[random.uintLessThan(usize, choices.len)]);
        var expected: std.ArrayList(u8) = .empty;
        for (input.items, 0..) |b, i| {
            if (b == '\r' and i + 1 < input.items.len and input.items[i + 1] == '\n') continue;
            try expected.append(a, if (b == 0) ' ' else b);
        }
        var original = try Item.newStringWithMetadata(a, input.items, "meta\r\n🌲");
        defer original.deinit();
        var fixture = Fixture{ .payloads = try prepare(a, &original, fixturePath, fixtureConvert) };
        var result = (try read(a, &fixture, null)).?;
        defer result.deinit();
        try t.expectEqualStrings(expected.items, result.entries()[0].string.text());
        try t.expectEqualStrings("meta\r\n🌲", result.metadata().?);
    }
}

test "clipboard MIME mappings round trip and unsupported-only enumeration is empty" {
    var builtin = Format.iter();
    while (builtin.next()) |fmt| {
        var result = (try imageFormat(t.allocator, imageName(&fmt))).?;
        defer result.deinit();
        try t.expect(result.eql(fmt));
    }
    try t.expectEqualStrings("JFIF", imageName(&Format.JPEG));
    var f = Fixture{ .payloads = &.{
        .{ .name = metadata_name, .bytes = "raw" },
        .{ .name = "text/html", .bytes = "<br>" },
        .{ .id = 1, .bytes = "ansi" },
    } };
    try t.expect(try read(t.allocator, &f, null) == null);
}
