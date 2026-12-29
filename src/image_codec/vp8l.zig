//! Lossless WebP encoding using direct canonical literal codes.
//! The bitstream has one entropy group, with no predictor or palette.
//! Constant channels cost no bits per pixel. Other channels cost eight.
//! This bounds the output and working space without a dictionary allocator.
const std = @import("std");
const t = @import("types.zig");
const Writer = std.Io.Writer;
const order = [_]u8{ 1, 2, 0, 3 }; // G, R, B, A

const Bits = struct {
    stream: *Writer,
    value: u32 = 0,
    pending: u5 = 0,

    fn put(self: *Bits, v: u32, n: u5) !void {
        self.value |= v << self.pending;
        self.pending += n;
        while (self.pending >= 8) {
            try self.stream.writeByte(@truncate(self.value));
            self.value >>= 8;
            self.pending -= 8;
        }
    }
};

pub fn encode(w: *Writer, source: t.Source) !void {
    if (source.width > 16384 or source.height > 16384) return error.ImageTooLarge;
    var changes: [4]bool = @splat(false);
    const first = source.pixels[0];
    for (source.pixels) |p| {
        for (0..4) |k| changes[k] = changes[k] or p[k] != first[k];
    }
    var buf: [64]u8 = undefined;
    var header: Writer = .fixed(&buf);
    var bits: Bits = .{ .stream = &header };
    try bits.put(0x2f, 8);
    try bits.put(source.width - 1, 14);
    try bits.put(source.height - 1, 14);
    try bits.put(@intFromBool(changes[3] or first[3] != 255), 4);
    try bits.put(0, 3);
    var channels: usize = 0;
    for (order) |k| {
        if (!changes[k]) {
            try bits.put(5, 3); // simple, one symbol, eight-bit index
            try bits.put(first[k], 8);
        } else {
            channels += 1;
            // A single-symbol code-length tree. Only symbol 8 (the 12th
            // in the specified order) is present, with code length one.
            try bits.put(16, 5);
            for (0..11) |_| try bits.put(0, 3);
            try bits.put(1, 3);
            if (k == 1) {
                // The green alphabet has 24 extra length symbols. Leave
                // them unused by specifying 256 literal symbols explicitly.
                try bits.put(7, 4);
                try bits.put(254, 8);
            } else try bits.put(0, 1);
        }
    }
    try bits.put(1, 4); // distance alphabet with just symbol zero
    const count: u32 = @intCast(header.end + @as(usize, @intFromBool(bits.pending != 0)) + channels * source.pixels.len);
    try w.writeAll("RIFF");
    try w.writeInt(u32, 12 + count + (count & 1), .little);
    try w.writeAll("WEBPVP8L");
    try w.writeInt(u32, count, .little);
    try w.writeAll(header.buffered());
    bits.stream = w;
    if (channels != 0) for (source.pixels) |p| {
        for (order) |k| if (changes[k]) {
            try bits.put(@bitReverse(p[k]), 8);
        };
    };
    if (bits.pending != 0) try w.writeByte(@truncate(bits.value));
    if (count & 1 != 0) try w.writeByte(0);
}
