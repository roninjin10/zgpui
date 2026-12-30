//! OpenEXR's Huffman stream is shared by PIZ and DWA. Codes are
//! canonical in descending order of length, MSB first. The highest
//! symbol is reserved for repeats of the last decoded word.
const std = @import("std");
const Reader = @import("../types.zig").Reader;

const Bits = struct {
    data: []const u8,
    pos: usize = 0,
    end: usize,

    fn read(self: *Bits, n: u4) !u8 {
        if (n > self.end - self.pos) return error.InvalidImageData;
        const offset = self.pos / 8;
        const shift: u4 = @intCast(self.pos % 8 + n);
        self.pos += n;
        var pair = @as(u16, self.data[offset]) << 8;
        if (shift > 8) pair |= self.data[offset + 1];
        return @intCast((pair >> @intCast(@as(u8, 16) - shift)) & ((@as(u16, 1) << n) - 1));
    }
};
const Range = struct {
    first: u64 = 0,
    count: usize = 0,
    start: usize = 0,
};

pub fn decode(a: std.mem.Allocator, payload: []const u8, output: []u16) !void {
    if (output.len == 0) {
        if (payload.len != 0) return error.InvalidImageData;
        return;
    }
    var r: Reader = .{ .buf = payload };
    const min: usize = try r.int(u32);
    const max: usize = try r.int(u32);
    const size: usize = try r.int(u32);
    const bit_count: usize = try r.int(u32);
    _ = try r.int(u32);
    if (min >= max or max > 65536 or size > 65537) return error.InvalidImageData;
    var table = Bits{ .data = try r.take(size), .end = size * 8 };
    if (bit_count / 8 + @as(usize, @intFromBool(bit_count % 8 != 0)) != r.buf.len) return error.InvalidImageData;
    var bits = Bits{ .data = r.buf, .end = bit_count };
    const lengths = try a.alloc(u8, max - min + 1);
    defer a.free(lengths);
    var codes: [59]Range = @splat(.{});
    var nvalues: usize = 0;
    var i: usize = 0;
    while (i < lengths.len) {
        const length = try table.read(6);
        if (length >= 59) {
            const count = if (length == 63) @as(usize, try table.read(8)) + 6 else length - 57;
            if (count > lengths.len - i) return error.InvalidImageData;
            @memset(lengths[i..][0..count], 0);
            i += count;
        } else {
            lengths[i] = length;
            if (length != 0) {
                codes[length].count += 1;
                nvalues += 1;
            }
            i += 1;
        }
    }
    if (table.end - table.pos >= 8 or lengths[lengths.len - 1] == 0) return error.InvalidImageData;
    // Assign symbol ranges bottom-up. Every pair of codes at level n
    // occupies the next prefix at n-1. Reject overlapping prefixes.
    var first: u64 = 0;
    var slots: usize = 0;
    i = codes.len;
    while (i > 1) {
        i -= 1;
        const level = &codes[i];
        level.first = first;
        level.start = slots;
        slots += level.count;
        const end = first + level.count;
        if (end & 1 != 0 or end > @as(u64, 1) << @intCast(i)) return error.InvalidImageData;
        first = end / 2;
    }
    if (first != 1) return error.InvalidImageData;
    const symbols = try a.alloc(u32, nvalues);
    defer a.free(symbols);
    var written: [59]usize = @splat(0);
    for (lengths, 0..) |length, index| {
        if (length == 0) continue;
        symbols[codes[length].start + written[length]] = @intCast(index + min);
        written[length] += 1;
    }
    var out: usize = 0;
    while (bits.pos < bits.end) {
        var code: u64 = 0;
        const symbol = for (codes[1..]) |range| {
            code = (code << 1) | try bits.read(1);
            const offset = code -% range.first;
            if (offset < range.count) break symbols[range.start + @as(usize, @intCast(offset))];
        } else return error.InvalidImageData;
        if (symbol == max) {
            const repeat = try bits.read(8);
            if (out == 0 or repeat > output.len - out) return error.InvalidImageData;
            @memset(output[out..][0..repeat], output[out - 1]);
            out += repeat;
        } else {
            if (out == output.len) return error.InvalidImageData;
            output[out] = @intCast(symbol);
            out += 1;
        }
    }
    if (out != output.len) return error.InvalidImageData;
}
