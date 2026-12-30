//! CCITT T.6 Group 4 bilevel strips and tiles. Coding colors are sample
//! bits (white run = 0). TIFF's PhotometricInterpretation is applied later.
//! Each chunk starts with a virtual all-white reference row. Keep only the
//! already decoded, packed output for the next row's changing elements.
const codes = @import("fax_codes.zig");

const Reader = struct {
    data: []const u8,
    reverse: bool,
    pending: u8 = 0,
    remaining: u4 = 0,

    fn bit(self: *Reader) !u1 {
        if (self.remaining == 0) {
            if (self.data.len == 0) return error.InvalidImageData;
            const byte = self.data[0];
            self.data = self.data[1..];
            self.pending = if (self.reverse) @bitReverse(byte) else byte;
            self.remaining = 8;
        }
        const result: u1 = @truncate(self.pending >> 7);
        self.pending <<= 1;
        self.remaining -= 1;
        return result;
    }

    // T.6 2-D codes, including offsets -3 through +3. An end-of-facsimile
    // block before the declared number of rows is a truncated image.
    fn mode(self: *Reader) !union(enum) { horizontal, pass_mode, vertical: i8 } {
        var zeros: u3 = 0;
        while (try self.bit() == 0) {
            if (zeros == 6) return error.InvalidImageData;
            zeros += 1;
        }
        switch (zeros) {
            0 => return .{ .vertical = 0 },
            2 => return .horizontal,
            3 => return .pass_mode,
            6 => return error.UnsupportedImageFormat, // optional extension mode
            1, 4, 5 => {
                const offset: i8 = if (zeros == 1) 1 else zeros - 2;
                return .{ .vertical = if (try self.bit() == 1) offset else -offset };
            },
            else => unreachable,
        }
    }

    fn run(self: *Reader, black: bool, maximum: usize) !usize {
        const tree = if (black) &codes.black else &codes.white;
        var length: usize = 0;
        while (true) {
            var node: u8 = 0;
            while (true) {
                node = tree[node].next[try self.bit()];
                if (node == 0) return error.InvalidImageData;
                const n = tree[node].length orelse continue;
                if (n > maximum - length) return error.InvalidImageData;
                length += n;
                // A run always has a terminating code, including multiples
                // of 64. Only makeup codes may be repeated.
                if (n < 64) return length;
                break;
            }
        }
    }
};

fn mask(x: usize) u8 {
    return @as(u8, 0x80) >> @as(u3, @truncate(x));
}

fn skip(row: []const u8, start: usize, black: bool, width: usize) usize {
    if (row.len == 0) return width;
    var x = start;
    const solid: u8 = if (black) 255 else 0;
    while (x < width) {
        if (x % 8 == 0 and width - x >= 8 and row[x / 8] == solid) {
            x += 8;
        } else if ((row[x / 8] & mask(x) != 0) == black) {
            x += 1;
        } else break;
    }
    return x;
}

fn ink(row: []u8, start: usize, end: usize) void {
    var x = start;
    while (x < end and x % 8 != 0) : (x += 1) row[x / 8] |= mask(x);
    if (x < end) {
        @memset(row[x / 8 .. end / 8], 0xff);
        x = end / 8 * 8;
        while (x < end) : (x += 1) row[x / 8] |= mask(x);
    }
}

fn line(input: *Reader, prev: []const u8, row: []u8, width: usize) !void {
    @memset(row, 0);
    var x: usize = 0;
    var first = true;
    var black = false;
    while (x < width) {
        const mode = try input.mode();
        if (mode == .horizontal) {
            const split = x + try input.run(black, width - x);
            const end = split + try input.run(!black, width - split);
            if (end == x) return error.InvalidImageData;
            if (black) ink(row, x, split) else ink(row, split, end);
            x = end;
        } else {
            // At the beginning of a line a0 is left of the first pixel, so
            // b1 can be zero. Thereafter only changes right of a0 qualify.
            const from = if (first) 0 else skip(prev, x, !black, width);
            const b1 = skip(prev, from, black, width);
            const end = if (mode == .pass_mode) skip(prev, b1, !black, width) else blk: {
                const d = mode.vertical;
                const distance = @abs(d);
                if (d < 0) {
                    if (distance > b1) return error.InvalidImageData;
                    break :blk b1 - distance;
                }
                if (distance > width - b1) return error.InvalidImageData;
                break :blk b1 + distance;
            };
            // A pass must skip two actual transitions before the next
            // coding change. The right margin is not a transition.
            if (mode == .pass_mode and end == width) return error.InvalidImageData;
            if (end < x or (end == x and !first)) return error.InvalidImageData;
            if (black) ink(row, x, end);
            if (mode == .vertical) black = !black;
            x = end;
        }
        first = false;
    }
}

/// TIFF gives the number of rows. Do not require an EOFB or read into the
/// next strip when this chunk ends on a byte boundary without a trailer.
pub fn unpack(data: []const u8, dest: []u8, width: usize, reverse: bool) !void {
    if (width == 0) return error.InvalidImageData;
    const stride = (width - 1) / 8 + 1;
    if (dest.len == 0 or dest.len % stride != 0) return error.InvalidImageData;
    var input = Reader{ .data = data, .reverse = reverse };
    var prev: []const u8 = &.{};
    var offset: usize = 0;
    while (offset < dest.len) : (offset += stride) {
        const row = dest[offset..][0..stride];
        try line(&input, prev, row, width);
        prev = row;
    }
}
