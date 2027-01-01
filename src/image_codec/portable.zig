//! Decode Netpbm and TGA samples into straight BGRA pixels.
const std = @import("std");
const t = @import("types.zig");
const lib = @import("image_backend");

const PnmHeader = struct {
    header: lib.netpbm.Header,
    inferred: bool = false,
    binary_only: bool = false,
};

/// PAM fields are line-oriented. Stop immediately after ENDHDR's LF so
/// whitespace and '#' in the binary samples cannot become header tokens.
fn pamHeader(input: *t.Reader) !PnmHeader {
    if (!std.mem.eql(u8, try input.string('\n'), "P7")) return error.InvalidImageData;
    var fields: [4]?u32 = @splat(null);
    var tuple: ?[]const u8 = null;
    while (true) {
        const line = try input.string('\n');
        if (line.len == 0) return error.InvalidImageData;
        if (line[0] == '#') continue;
        const spaces = " \t\r\x0b\x0c";
        const end = std.mem.findAny(u8, line, spaces) orelse line.len;
        const key = line[0..end];
        const value = std.mem.trim(u8, line[end..], spaces);
        if (std.mem.eql(u8, key, "ENDHDR")) break;
        if (std.mem.eql(u8, key, "TUPLTYPE")) {
            if (tuple != null) return error.InvalidImageData;
            tuple = value;
            continue;
        }
        for ([_][]const u8{ "WIDTH", "HEIGHT", "DEPTH", "MAXVAL" }, 0..) |name, i| {
            if (!std.mem.eql(u8, key, name)) continue;
            if (fields[i] != null or std.mem.findScalar(u8, value, '_') != null) return error.InvalidImageData;
            fields[i] = std.fmt.parseInt(u32, value, 10) catch return error.InvalidImageData;
            break;
        } else return error.InvalidImageData;
    }
    const depth = fields[2] orelse return error.InvalidImageData;
    const max = fields[3] orelse return error.InvalidImageData;
    if (depth == 0 or depth > 4 or max == 0 or max > 65535) return error.InvalidImageData;
    var binary_only = false;
    if (tuple) |name| {
        const names = [_][]const u8{ "GRAYSCALE", "GRAYSCALE_ALPHA", "RGB", "RGB_ALPHA" };
        const mono = [_][]const u8{ "BLACKANDWHITE", "BLACKANDWHITE_ALPHA" };
        binary_only = max == 1 and depth <= 2 and std.mem.eql(u8, name, mono[depth - 1]);
        if (!binary_only and !std.mem.eql(u8, name, names[depth - 1])) return error.InvalidImageData;
    }
    return .{
        .header = .{
            .kind = .arbitrary,
            .width = fields[0] orelse return error.InvalidImageData,
            .height = fields[1] orelse return error.InvalidImageData,
            .depth = @intCast(depth),
            .max_value = @intCast(max),
        },
        .inferred = tuple == null,
        .binary_only = binary_only,
    };
}

fn pnmHeader(r: *t.Reader) !PnmHeader {
    if (r.buf.len < 2 or r.buf[0] != 'P') return error.InvalidImageData;
    const kind = lib.netpbm.Kind.fromMagic(r.buf[1]) orelse return error.InvalidImageData;
    if (kind == .arbitrary) return pamHeader(r);
    _ = try r.take(2);
    const width = try decimal(r, .header);
    const height = try decimal(r, .header);
    const max = if (kind.isBitmap()) 1 else try decimal(r, .header);
    if (width == 0 or height == 0 or max == 0 or max > 65535) return error.InvalidImageData;
    return .{ .header = .{
        .kind = kind,
        .width = width,
        .height = height,
        .max_value = @intCast(max),
        .depth = if (kind == .colour_plain or kind == .colour_raw) 3 else 1,
    }, .binary_only = kind.isBitmap() };
}

pub fn pnm(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    var stream: t.Reader = .{ .buf = bytes, .endian = .big };
    const parsed = try pnmHeader(&stream);
    const head = parsed.header;
    const samples = @as(u64, head.width) * head.height *| head.depth;
    // image-rs infers byte samples when PAM omits TUPLTYPE.
    const native: u8 = if (head.max_value > 255 and !parsed.inferred) 2 else 1;
    _ = try limits.checkImage(head.width, head.height, samples *| native);
    const data = stream.buf;
    const packed_row = (@as(usize, head.width) + 7) / 8;
    const plain = head.kind.isPlain();
    const min_len = if (head.kind == .bitmap_raw) @as(u64, packed_row) * head.height else if (plain) samples else samples *| native;
    if (data.len < min_len) return error.InvalidImageData;
    var image = try t.alloc(a, head.width, head.height, native * head.depth, limits);
    errdefer image.deinit();
    // Match image-rs rounding at the native depth before RGBA8 conversion.
    const target: u32 = if (native == 2) 65535 else 255;
    const factor = @as(f32, @floatFromInt(target)) / @as(f32, @floatFromInt(head.max_value));
    for (t.pixels(&image), 0..) |*p, i| {
        if (head.kind == .bitmap_raw) {
            const x = i % head.width;
            const value = data[i / head.width * packed_row + x / 8] >> @intCast(7 - x % 8);
            const lum: u8 = if (value & 1 == 0) 255 else 0;
            p.* = .{ lum, lum, lum, 255 };
            continue;
        }
        var sample: t.Pixel = @splat(255);
        for (0..head.depth) |k| {
            const value: u32 = if (plain) try decimal(&stream, if (head.kind == .bitmap_plain) .bit else .sample) else if (native == 2) try stream.int(u16) else try stream.byte();
            if (value > target or (parsed.binary_only and value > 1)) return error.InvalidImageData;
            const normalized: u32 = if (head.max_value == target) value else if (value >= head.max_value) target else @intFromFloat(@round(@as(f32, @floatFromInt(value)) * factor));
            const scaled: u8 = @intCast(if (native == 2) (normalized + 128) / 257 else normalized);
            sample[k] = if (head.kind == .bitmap_plain) 255 - scaled else scaled;
        }
        p.* = if (head.depth <= 2) .{ sample[0], sample[0], sample[0], sample[1] } else .{ sample[2], sample[1], sample[0], sample[3] };
    }
    return image;
}

/// Comments are removed only in the header. Consume exactly one
/// separator after the last field, leaving binary samples untouched.
fn decimal(r: *t.Reader, mode: enum { header, bit, sample }) !u32 {
    var value: u32 = 0;
    var found = false;
    while (r.buf.len != 0) {
        const byte = try r.byte();
        if (mode == .header and byte == '#') {
            const end = std.mem.findAny(u8, r.buf, "\r\n") orelse return error.InvalidImageData;
            _ = try r.take(end + 1);
            continue;
        }
        if (std.ascii.isWhitespace(byte)) {
            if (found) break;
            continue;
        }
        if (!std.ascii.isDigit(byte)) return error.InvalidImageData;
        value = std.math.mul(u32, value, 10) catch return error.InvalidImageData;
        value = std.math.add(u32, value, byte - '0') catch return error.InvalidImageData;
        found = true;
        if (mode == .bit) break;
    }
    if (!found) return error.InvalidImageData;
    return value;
}

const TgaSamples = struct {
    gray: bool,
    stride: usize,
    palette: ?[]const u8,
    first: usize,
    entry_size: usize,

    fn read(self: TgaSamples, r: *t.Reader) !t.Pixel {
        var data = try r.take(self.stride);
        if (self.palette) |table| {
            const index: usize = if (self.stride == 1) data[0] else std.mem.readInt(u16, data[0..2], .little);
            if (index < self.first) return error.InvalidImageData;
            const start = (index - self.first) * self.entry_size;
            if (start >= table.len) return error.InvalidImageData;
            data = table[start..][0..self.entry_size];
        }
        if (self.gray) return .{ data[0], data[0], data[0], if (data.len == 2) data[1] else 255 };
        if (data.len == 2) {
            // RGB555's high attribute bit is not an alpha channel.
            const word = std.mem.readInt(u16, data[0..2], .little);
            return .{ expand(word), expand(word >> 5), expand(word >> 10), 255 };
        }
        return .{ data[0], data[1], data[2], if (data.len == 4) data[3] else 255 };
    }

    fn expand(value: u16) u8 {
        return @intCast(((value & 31) * 255 + 15) / 31);
    }
};

/// Decode directly to straight BGRA, preserving the fourth byte even
/// when the descriptor declares no alpha bits or every alpha is zero.
pub fn tga(a: std.mem.Allocator, bytes: []const u8, limits: t.Limits) !t.Bitmap {
    if (bytes.len < 18 or bytes[1] > 1) return error.InvalidImageData;
    const mapped = switch (bytes[2]) {
        1, 9 => true,
        2, 3, 10, 11 => false,
        else => return error.InvalidImageData,
    };
    const gray = bytes[2] == 3 or bytes[2] == 11;
    const bits = bytes[16];
    const attrs = bytes[17] & 15;
    const color_bits = if (mapped) bytes[7] else bits;
    if (mapped and (bytes[1] != 1 or (bits != 8 and bits != 16) or bits > color_bits)) return error.InvalidImageData;
    const valid = if (gray) switch (bits) {
        8 => attrs == 0 or attrs == 8,
        16 => attrs == 8,
        else => false,
    } else switch (color_bits) {
        15, 24 => attrs == 0,
        16 => attrs == 0 or attrs == 1,
        32 => attrs == 0 or attrs == 8,
        else => false,
    };
    if (!valid) return error.InvalidImageData;
    const width = std.mem.readInt(u16, bytes[12..14], .little);
    const height = std.mem.readInt(u16, bytes[14..16], .little);
    const count = try limits.checkImage(width, height, 0);
    var r: t.Reader = .{ .buf = bytes[18..] };
    _ = try r.take(bytes[0]);
    const entry_size = (@as(usize, bytes[7]) + 7) / 8;
    const table = if (bytes[1] == 1) blk: {
        switch (bytes[7]) {
            15, 16, 24, 32 => {},
            else => return error.InvalidImageData,
        }
        break :blk try r.take(@as(usize, std.mem.readInt(u16, bytes[5..7], .little)) * entry_size);
    } else &.{};
    const samples: TgaSamples = .{
        .gray = gray,
        .stride = (@as(usize, bits) + 7) / 8,
        .palette = if (mapped) table else null,
        .first = std.mem.readInt(u16, bytes[3..5], .little),
        .entry_size = entry_size,
    };
    const rle = bytes[2] >= 9;
    if (!rle and r.buf.len < count / 4 * samples.stride) return error.InvalidImageData;
    var out = try t.alloc(a, width, height, 4, limits);
    errdefer out.deinit();
    const pixels = t.pixels(&out);
    var i: usize = 0;
    while (i < pixels.len) {
        const tag = if (rle) try r.byte() else 0;
        const n = if (rle) @min(pixels.len - i, @as(usize, tag & 127) + 1) else pixels.len;
        const repeated = if (tag > 127) try samples.read(&r) else null;
        for (i..i + n) |index| {
            const x = index % width;
            const y = index / width;
            const dest_x = if (bytes[17] & 16 == 0) x else width - 1 - x;
            const dest_y = if (bytes[17] & 32 != 0) y else height - 1 - y;
            pixels[dest_y * width + dest_x] = repeated orelse try samples.read(&r);
        }
        i += n;
    }
    return out;
}
