//! Input bounds and image resolution. The rasterizer receives a read-only
//! map of allowed bytes. It has no way to open a path or issue a request.
const std = @import("std");
const svg = @import("svg_backend");
const Faces = @import("fonts.zig").Faces;
const TextSystem = @import("../text_system.zig").TextSystem;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const max_bytes = 128 * 1024 * 1024;
const max_files = 64;

pub const Files = struct {
    path: []const u8,
    fs: @import("../file_system.zig").FileSystem,
};

/// A decompressed buffer is caller-owned. Plain SVG needs no copy.
pub fn inflate(a: Allocator, input: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, input, "\x1f\x8b")) return null;
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    var reader: std.Io.Reader = .fixed(input);
    var decoder = std.compress.flate.Decompress.init(&reader, .gzip, window);
    return decoder.reader.allocRemaining(a, .limited(max_bytes)) catch |err| switch (err) {
        error.ReadFailed => return error.InvalidGzip,
        else => return err,
    };
}

const Entry = struct {
    path: []const u8,
    bytes: ?[]const u8 = null,
};

pub const Images = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Borrowed hrefs from the retained document identify owned entries.
    aliases: std.StringHashMapUnmanaged(usize) = .empty,
    contains_raster: bool = false,

    pub fn deinit(self: *Images, a: Allocator) void {
        for (self.entries.items) |entry| {
            a.free(entry.path);
            if (entry.bytes) |data| a.free(data);
        }
        self.entries.deinit(a);
        self.aliases.deinit(a);
    }

    pub fn resolver(self: *const Images) svg.raster.ImageResolver {
        return .{ .ctx = @constCast(self), .resolve = resolve };
    }

    fn resolve(ctx: ?*anyopaque, href: []const u8) ?[]const u8 {
        const self: *const Images = @ptrCast(@alignCast(ctx.?));
        const index = self.aliases.get(href) orelse return null;
        return self.entries.items[index].bytes;
    }

    pub fn load(self: *Images, a: Allocator, doc: *const svg.Document, files: ?Files, faces: *Faces, text: *TextSystem) !void {
        const tree = doc.tree;
        // Parsing appends nodes in document order, before the renderer
        // expands any <use> references. Nested SVGs get no file resolver.
        for (tree.nodes.items, 0..) |node, index| {
            if (node.kind != .element) continue;
            if (node.name.uri.len > 0 and !std.mem.eql(u8, node.name.uri, "http://www.w3.org/2000/svg")) continue;
            if (!std.mem.eql(u8, node.name.local, "image") and !std.mem.eql(u8, node.name.local, "feImage")) continue;
            const id: u32 = @intCast(index);
            const raw = tree.attributeValue(id, "", "href") orelse tree.attributeValue(id, "http://www.w3.org/1999/xlink", "href") orelse continue;
            const href = std.mem.trim(u8, raw, " \r\t\n");
            if (href.len == 0 or href[0] == '#') continue;
            if (svg.bitmap.isDataUrl(href)) {
                var data = svg.bitmap.fetch(a, href, null) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                defer data.deinit();
                try self.inspect(a, &data, faces, text);
                continue;
            }

            const source = files orelse continue;
            if (self.aliases.contains(href) or !isFile(href)) continue;
            const joined = if (path.isAbsolute(href))
                try a.dupe(u8, href)
            else
                try path.join(a, &.{ path.dirname(source.path) orelse "", href });
            var transferred = false;
            defer if (!transferred) a.free(joined);
            const slot = for (self.entries.items, 0..) |entry, i| {
                if (samePath(entry.path, joined)) break i;
            } else blk: {
                if (self.entries.items.len == max_files) continue;
                try self.entries.append(a, .{ .path = joined });
                transferred = true;
                break :blk self.entries.items.len - 1;
            };
            try self.aliases.put(a, href, slot);
        }
        const source = files orelse return;
        var remaining: u64 = max_bytes;
        for (self.entries.items) |*entry| {
            if (remaining == 0) break;
            const data = source.fs.read(a, entry.path, .{ .bytes = remaining }) catch |err| switch (err) {
                error.OutOfMemory, error.Cancelled => return err,
                else => continue,
            };
            if (data.len > remaining) {
                a.free(data);
                break;
            }
            remaining -= data.len;
            entry.bytes = data;
            try self.inspect(a, &.{ .bytes = data }, faces, text);
        }
    }

    fn inspect(self: *Images, a: Allocator, data: *const svg.bitmap.Fetched, faces: *Faces, text: *TextSystem) !void {
        if (!data.isSvg()) {
            if (isRaster(data.bytes)) self.contains_raster = true;
            return;
        }
        // A direct SVG picture may have text of its own. Resolve those
        // fonts now without granting the picture any file resolver.
        if (std.mem.indexOf(u8, data.bytes, "text") == null) return;
        var nested = svg.document.readWith(a, data.bytes, .{ .validate = false }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer nested.deinit();
        try faces.load(a, text, &nested);
    }
};

fn isRaster(bytes: []const u8) bool {
    inline for (.{ "\x89PNG\r\n\x1a\n", "\xff\xd8\xff", "GIF87a", "GIF89a", "BM", "II*\x00", "MM\x00*" }) |magic| {
        if (std.mem.startsWith(u8, bytes, magic)) return true;
    }
    return bytes.len >= 12 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
}

fn isFile(href: []const u8) bool {
    if (std.mem.indexOfScalar(u8, href, 0) != null) return false;
    // Network-path references never go to a local provider, including UNC.
    if (href.len >= 2 and path.isSep(href[0]) and path.isSep(href[1])) return false;
    if (path.isAbsolute(href) or !std.ascii.isAlphabetic(href[0])) return true;
    for (href[1..]) |ch| {
        if (ch == ':') return false;
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return true;
    }
    return true;
}

fn nextComponent(it: *path.NativeComponentIterator) ?[]const u8 {
    while (it.next()) |component| {
        if (!std.mem.eql(u8, component.name, ".")) return component.name;
    }
    return null;
}

/// Compare components, preserving '..' because symlinks may affect it.
fn samePath(left: []const u8, right: []const u8) bool {
    var x = path.componentIterator(left);
    var y = path.componentIterator(right);
    if (!std.mem.eql(u8, x.root() orelse "", y.root() orelse "")) return false;
    while (true) {
        const first = nextComponent(&x);
        const second = nextComponent(&y);
        if (first == null or second == null) return first == null and second == null;
        if (!std.mem.eql(u8, first.?, second.?)) return false;
    }
}
