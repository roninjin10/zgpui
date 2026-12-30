//! Classic TIFF and BigTIFF readers. Limit every referenced directory
//! value, tile and strip to its slice of the supplied image data.
const std = @import("std");
const assets = @import("../assets.zig");
const t = @import("types.zig");
const packing = @import("tiff_packing.zig");
const fax = @import("tiff/fax.zig");
const Allocator = std.mem.Allocator;
const Reader = t.Reader;
const Writer = std.Io.Writer;
const Endian = std.builtin.Endian;

const Field = struct {
    bytes: []const u8 = &.{},
    width: usize = 1,
    endian: Endian = .little,

    fn get(self: Field, i: usize) !u32 {
        if (i >= self.bytes.len / self.width) return error.InvalidImageData;
        var r: Reader = .{ .buf = self.bytes[i * self.width ..], .endian = self.endian };
        return switch (self.width) {
            1 => try r.byte(),
            2 => try r.int(u16),
            4 => try r.int(u32),
            8 => std.math.cast(u32, try r.int(u64)) orelse return error.ImageTooLarge,
            else => unreachable,
        };
    }

    fn at(self: Field, i: usize, fallback: u32) !u32 {
        if (self.bytes.len == 0) return fallback;
        return self.get(if (self.bytes.len == self.width) 0 else i);
    }
};

const Dir = struct {
    fields: [347 + 1]Field = @splat(.{}),
    endian: Endian,

    fn read(bytes: []const u8) !Dir {
        var r: Reader = .{ .buf = bytes };
        const marker = try r.int(u16);
        r.endian = switch (marker) {
            0x4949 => .little,
            0x4d4d => .big,
            else => return error.InvalidImageData,
        };
        const big = switch (try r.int(u16)) {
            42 => false,
            43 => true,
            else => return error.InvalidImageData,
        };
        if (big and (try r.int(u16) != 8 or try r.int(u16) != 0)) return error.InvalidImageData;
        const start: u64 = if (big) try r.int(u64) else try r.int(u32);
        if (start >= bytes.len) return error.InvalidImageData;
        r.buf = bytes[@intCast(start)..];
        const count: u64 = if (big) try r.int(u64) else try r.int(u16);
        if (count > 65535) return error.InvalidImageData;
        var dir = Dir{ .endian = r.endian };
        for (0..@intCast(count)) |_| {
            const tag = try r.int(u16);
            const kind = try r.int(u16);
            const entries: u64 = if (big) try r.int(u64) else try r.int(u32);
            const value = try r.take(if (big) 8 else 4);
            if (tag >= dir.fields.len or entries == 0) continue;
            const width: usize = switch (kind) {
                1, 7 => 1,
                3 => 2,
                4 => 4,
                16 => 8,
                else => continue,
            };
            if (entries > bytes.len / width) return error.InvalidImageData;
            const len = @as(usize, @intCast(entries)) * width;
            var pointer: Reader = .{ .buf = value, .endian = r.endian };
            const data = if (len <= value.len) value[0..len] else blk: {
                const offset: u64 = if (big) try pointer.int(u64) else try pointer.int(u32);
                if (offset > bytes.len - len) return error.InvalidImageData;
                break :blk bytes[@intCast(offset)..][0..len];
            };
            dir.fields[tag] = .{ .bytes = data, .width = width, .endian = r.endian };
        }
        return dir;
    }

    fn val(self: *const Dir, tag: usize, default: u32) !u32 {
        return self.fields[tag].at(0, default);
    }
};

pub fn decode(a: Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    const dir = try Dir.read(bytes);
    const w = try dir.val(256, 0);
    const h = try dir.val(257, 0);
    const depth = try dir.val(258, 1);
    const compression = try dir.val(259, 1);
    const color = try dir.val(262, 1);
    const samples = try dir.val(277, 1);
    const fill_order = try dir.val(266, 1);
    const planar = try dir.val(284, 1);
    const predictor = try dir.val(317, 1);
    const repr = try dir.val(339, 1);
    const orientation = try dir.val(274, 1);
    if (orientation == 0 or orientation > 8 or planar < 1 or planar > 2 or samples < 1 or samples > std.math.maxInt(u16)) return error.InvalidImageData;
    if (fill_order != 1 and fill_order != 2) return error.InvalidImageData;
    for (0..samples) |k| {
        if (try dir.fields[258].at(k, 1) != depth or try dir.fields[339].at(k, 1) != repr) return error.UnsupportedImageFormat;
    }
    if (repr != 1 and !(repr == 3 and depth == 32)) return error.UnsupportedImageFormat;
    if (depth != 1 and depth != 2 and depth != 4 and depth != 8 and depth != 16 and depth != 32) return error.UnsupportedImageFormat;
    if (predictor != 1 and predictor != 2 and predictor != 3) return error.UnsupportedImageFormat;
    if (predictor == 3 and repr != 3) return error.UnsupportedImageFormat;
    if (compression == 4 and (depth != 1 or samples != 1 or color > 1 or predictor != 1)) return error.UnsupportedImageFormat;
    const extra_tag = dir.fields[338];
    const extra_count = extra_tag.bytes.len / extra_tag.width;
    if (extra_count > samples) return error.InvalidImageData;
    const photo_samples = samples - @as(u32, @intCast(extra_count));
    const alpha = switch (try dir.val(338, 0)) {
        1, 2 => true,
        else => false,
    };
    const jpeg = compression == 7;
    // An unspecified ExtraSamples channel is not alpha. TIFF permits
    // additional non-color bands after RGB(A) or CMYK. Keep their stride
    // for predictors, but do not copy them into the BGRA output.
    const keep: u32 = switch (color) {
        0, 1 => if (samples <= 2) samples else return error.UnsupportedImageFormat,
        2 => switch (photo_samples) {
            3 => if (alpha) 4 else 3,
            4 => 4,
            else => return error.UnsupportedImageFormat,
        },
        3 => if (samples == 1 and depth <= 16) 1 else return error.UnsupportedImageFormat,
        5 => if (photo_samples == 4 and !alpha) 4 else return error.UnsupportedImageFormat,
        6 => if (jpeg and samples == 3) 3 else return error.UnsupportedImageFormat,
        else => return error.UnsupportedImageFormat,
    };
    if (jpeg and (depth != 8 or predictor != 1 or color == 3 or (color == 6 and planar == 2))) return error.UnsupportedImageFormat;
    const native = (samples * depth + 7) / 8;
    _ = try limits.checkImage(w, h, (@as(u64, w) * h) *| native);
    const tiled = dir.fields[324].bytes.len != 0;
    const tw = if (tiled) try dir.val(322, 0) else w;
    const th = if (tiled) try dir.val(323, 0) else @min(h, try dir.val(278, h));
    if (tw == 0 or th == 0) return error.InvalidImageData;
    if (jpeg and (tw > 65535 or th > 65535)) return error.InvalidImageData;
    const offsets = dir.fields[if (tiled) @as(usize, 324) else 273];
    const sizes = dir.fields[if (tiled) @as(usize, 325) else 279];
    const cols = (w - 1) / tw + 1;
    const rows = (h - 1) / th + 1;
    const planes = if (planar == 2) samples else 1;
    const channels = samples / planes;
    if (jpeg and (channels > 4 or channels == 2)) return error.UnsupportedImageFormat;
    const chunks = @as(u64, cols) * rows *| planes;
    if (chunks > offsets.bytes.len / offsets.width or chunks > sizes.bytes.len / sizes.width) return error.InvalidImageData;
    const stride = (@as(u64, tw) * channels * depth + 7) / 8;
    if (stride *| th > @min(limits.max_image_bytes, std.math.maxInt(usize))) return error.ImageTooLarge;
    // Edge tiles may extend past the display. Cap the aggregate work too.
    if ((stride *| th) *| chunks > limits.max_image_bytes *| 4) return error.ImageTooLarge;
    if (compression == 4 and @as(u64, tw) * th *| chunks > limits.max_image_bytes *| 4) return error.ImageTooLarge;
    const swap = orientation >= 5;
    var out = try t.alloc(a, if (swap) h else w, if (swap) w else h, 4, limits);
    errdefer out.deinit();
    const dst = t.pixels(&out);
    @memset(dst, .{ 0, 0, 0, 255 });
    const direct_cmyk = color == 5 and planar == 1 and (depth == 8 or depth == 16);
    const buffer = try a.alloc(u8, if (color == 6) 0 else @intCast(stride * th));
    defer a.free(buffer);
    for (0..@intCast(chunks)) |index| {
        const start = try offsets.get(index);
        const len = try sizes.get(index);
        if (start > bytes.len or len > bytes.len - start) return error.InvalidImageData;
        const source = bytes[start..][0..len];
        const x = index % cols * tw;
        const y = index / cols % rows * th;
        const plane = index / cols / rows;
        const width = @min(tw, w - x);
        const height = @min(th, h - y);
        const chunk_height: u32 = if (tiled) th else @intCast(height);
        const needed: usize = @intCast(stride * chunk_height);
        if (jpeg) {
            const tables = dir.fields[347].bytes;
            const data = try jpegData(a, tables, source, limits);
            defer if (tables.len != 0) a.free(data);
            if (color == 6) {
                // For YCbCr keep the normal JPEG conversion and upsampling.
                var rgb = try @import("backend.zig").decode(a, data, .jpeg, .{ .max_image_bytes = @as(u64, tw) * chunk_height *| 4 });
                defer rgb.deinit();
                const size = rgb.size(0);
                if (size.width.value != tw or size.height.value != chunk_height) return error.InvalidImageData;
                const pixels = std.mem.bytesAsSlice(t.Pixel, rgb.asBytes(0).?);
                for (0..height) |sy| for (0..width) |sx| {
                    dst[t.orientedIndex(x + sx, y + sy, w, h, @intCast(orientation))] = pixels[sy * tw + sx];
                };
                continue;
            }
            // The IFD determines the channel layout.
            // In particular, CMYK stores ink coverage directly.
            var input: std.Io.Reader = .fixed(data);
            try @import("image_backend").jpeg.decodeComponents(a, &input, .{
                .max_width = tw,
                .max_height = chunk_height,
                // Accommodate padding up to the largest supported JPEG MCU.
                .max_pixels = (@as(u64, tw) + 31) *| (@as(u64, chunk_height) + 31),
                .max_input_bytes = data.len,
            }, tw, chunk_height, channels, buffer[0..needed]);
        } else if (compression == 4) {
            try fax.unpack(source, buffer[0..needed], tw, fill_order == 2);
        } else {
            try packing.unpack(a, compression, source, buffer[0..needed]);
            if (compression == 1 and fill_order == 2 and depth < 8) {
                for (buffer[0..needed]) |*byte| byte.* = @bitReverse(byte.*);
            }
        }
        const rowlen: usize = @intCast(stride);
        for (0..height) |sy| {
            const row = buffer[sy * rowlen ..][0..rowlen];
            // Predictor 3 differences byte planes in one continuous row,
            // including the bytes for padded pixels at a tile's right edge.
            if (predictor == 2 or predictor == 3) try packing.predict(row, channels, if (predictor == 3) 8 else depth, dir.endian);
            for (0..width) |sx| {
                const p = &dst[t.orientedIndex(x + sx, y + sy, w, h, @intCast(orientation))];
                if (direct_cmyk) {
                    p.* = cmyk(row, sx * channels, depth, dir.endian);
                    continue;
                }
                for (0..@min(channels, keep -| plane)) |k| {
                    const i = sx * channels + k;
                    const sample = if (predictor == 3) floatSample(row, i) else readSample(row, i, depth, dir.endian);
                    const value = toByte(sample, depth, repr);
                    switch (color) {
                        0, 1 => if (plane + k == 0) {
                            @memset(p[0..3], if (color == 0) 255 - value else value);
                        } else {
                            p[3] = value;
                        },
                        2 => p[([_]usize{ 2, 1, 0, 3 })[plane + k]] = value,
                        3 => {
                            const n = @as(usize, 1) << @intCast(depth);
                            for (0..3) |c| {
                                const v = try dir.fields[320].get(c * n + sample);
                                if (v > 65535) return error.InvalidImageData;
                                p[2 - c] = @intCast((v + 128) / 257);
                            }
                        },
                        5 => p[plane + k] = value,
                        else => unreachable,
                    }
                }
            }
        }
    }
    if (color == 5 and !direct_cmyk) {
        for (dst) |*p| {
            const black = 255 - @as(u16, p[3]);
            for (p[0..3]) |*v| v.* = @intCast(((255 - @as(u16, v.*)) * black + 127) / 255);
            std.mem.swap(u8, &p[0], &p[2]);
            p[3] = 255;
        }
    } else if (color <= 1 and samples == 2 and try dir.val(338, 0) == 1) {
        // Keep our grayscale-alpha extension. For RGB, image 0.25.10
        // returns associated and unassociated channel values as stored.
        for (dst) |*p| {
            if (p[3] != 0) for (p[0..3]) |*v| {
                v.* = @intCast(@min((@as(u16, v.*) * 255 + p[3] / 2) / p[3], 255));
            };
        }
    }
    return out;
}

/// Borrow a complete strip or splice the shared JPEGTables before the
/// strip scan. The caller frees the result only when the tables are present.
fn jpegData(a: Allocator, tables: []const u8, strip: []const u8, limits: t.Limits) ![]const u8 {
    if (tables.len == 0) return strip;
    if (tables.len < 4 or strip.len < 4 or !std.mem.endsWith(u8, tables, "\xff\xd9") or !std.mem.startsWith(u8, strip, "\xff\xd8")) return error.InvalidImageData;
    const prefix = tables[0 .. tables.len - 2];
    const scan = strip[2..];
    const len = std.math.add(usize, prefix.len, scan.len) catch return error.ImageTooLarge;
    if (len > limits.max_image_bytes) return error.ImageTooLarge;
    const merged = try a.alloc(u8, len);
    @memcpy(merged[0..prefix.len], prefix);
    @memcpy(merged[prefix.len..], scan);
    return merged;
}

// TIFF Technical Note 3 orders these four byte planes by significance,
// independently of the IFD's byte order. Read directly from the decoded
// planes to avoid a second row-sized allocation.
fn floatSample(row: []const u8, i: usize) u32 {
    const n = row.len / 4;
    return std.mem.readInt(u32, &.{ row[i], row[n + i], row[2 * n + i], row[3 * n + i] }, .big);
}

// Match image 0.25.10: multiply at source precision, truncate each channel,
// then perform the 16-bit to 8-bit conversion.
fn cmyk(row: []const u8, i: usize, depth: u32, endian: Endian) t.Pixel {
    const max: f32 = if (depth == 8) 255 else 65535;
    const k: f32 = @floatFromInt(readSample(row, i + 3, depth, endian));
    const light = 1 - k / max;
    var p = t.Pixel{ 0, 0, 0, 255 };
    for (0..3) |channel| {
        const ink: f32 = @floatFromInt(readSample(row, i + channel, depth, endian));
        p[2 - channel] = toByte(@intFromFloat((max - ink) * light), depth, 1);
    }
    return p;
}

fn readSample(row: []const u8, index: usize, depth: u32, endian: Endian) u32 {
    return switch (depth) {
        1, 2, 4 => blk: {
            const per = 8 / depth;
            const shift = (per - 1 - index % per) * depth;
            break :blk (row[index / per] >> @intCast(shift)) & ((@as(u8, 1) << @intCast(depth)) - 1);
        },
        8 => row[index],
        16 => std.mem.readInt(u16, row[index * 2 ..][0..2], endian),
        32 => std.mem.readInt(u32, row[index * 4 ..][0..4], endian),
        else => unreachable,
    };
}

fn toByte(value: u32, depth: u32, repr: u32) u8 {
    if (repr == 3) return t.floatByte(@bitCast(value));
    if (depth == 8) return @intCast(value);
    const max = (@as(u64, 1) << @intCast(depth)) - 1;
    return @intCast((@as(u64, value) * 255 + max / 2) / max);
}

pub fn encode(w: *Writer, src: t.Source) !void {
    try w.writeAll("II*\x00\x08\x00\x00\x00");
    _ = try page(w, src, 8, true);
}

pub fn encodePages(w: *Writer, image: *const assets.RenderImage) !void {
    try w.writeAll("II*\x00\x08\x00\x00\x00");
    var offset: u32 = 8;
    for (0..image.frameCount()) |i| offset = try page(w, try t.Source.fromImage(image, i), offset, i + 1 == image.frameCount());
}

fn entry(w: *Writer, tag: u16, kind: u16, count: u32, value: u32) !void {
    try w.writeInt(u16, tag, .little);
    try w.writeInt(u16, kind, .little);
    try w.writeInt(u32, count, .little);
    try w.writeInt(u32, value, .little);
}

fn page(w: *Writer, src: t.Source, offset: u32, last: bool) !u32 {
    const entries = 11;
    const start = @as(u64, offset) + 2 + entries * 12 + 4 + 8;
    const bytes = @as(u64, src.pixels.len) * 4;
    const next = std.math.cast(u32, start + bytes) orelse return error.ImageTooLarge;
    try w.writeInt(u16, entries, .little);
    try entry(w, 256, 4, 1, src.width);
    try entry(w, 257, 4, 1, src.height);
    try entry(w, 258, 3, 4, @intCast(start - 8));
    try entry(w, 259, 3, 1, 1);
    try entry(w, 262, 3, 1, 2);
    try entry(w, 273, 4, 1, @intCast(start));
    try entry(w, 277, 3, 1, 4);
    try entry(w, 278, 4, 1, src.height);
    try entry(w, 279, 4, 1, @intCast(bytes));
    try entry(w, 284, 3, 1, 1);
    try entry(w, 338, 3, 1, 2); // unassociated alpha
    try w.writeInt(u32, if (last) 0 else next, .little);
    try w.writeAll(&.{ 8, 0, 8, 0, 8, 0, 8, 0 });
    for (src.pixels) |p| try w.writeAll(&.{ p[2], p[1], p[0], p[3] });
    return next;
}

test {
    _ = @import("tiff/tests.zig");
}
