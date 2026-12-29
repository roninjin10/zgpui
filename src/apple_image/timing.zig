//! Animation metadata for the Apache-2.0 Zig rewrite of the decoder in
//! crates/gpui/src/assets/image_adapter.rs. ImageIO returns single-precision
//! seconds for some containers and can synthesize a loop count for still WebP.
//! Read the original rational/millisecond values without decoding any pixels.

const std = @import("std");
const Limits = @import("../assets.zig").ImageDecodeLimits;
const Duration = std.Io.Duration;

pub const Timeline = struct {
    delays: std.ArrayList(Duration) = .empty,
    loop_count: ?u32 = null,
    /// Offset of the optional WebP animation background in the original file.
    background: ?usize = null,

    pub fn deinit(self: *Timeline, allocator: std.mem.Allocator) void {
        self.delays.deinit(allocator);
        self.* = .{};
    }

    pub fn read(allocator: std.mem.Allocator, bytes: []const u8, webp: bool, limits: Limits) !Timeline {
        var result: Timeline = .{};
        errdefer result.deinit(allocator);
        const end = if (webp) blk: {
            if (bytes.len < 12) return error.InvalidImageData;
            const size = std.mem.readInt(u32, bytes[4..8], .little);
            if (size < 4 or size > bytes.len - 8) return error.InvalidImageData;
            break :blk @as(usize, size) + 8;
        } else bytes.len;
        var offset: usize = if (webp) 12 else 8;
        while (offset < end) {
            if (end - offset < 8) return error.InvalidImageData;
            const chunk = bytes[offset..end];
            const tag = if (webp) chunk[0..4] else chunk[4..8];
            const len: usize = if (webp) std.mem.readInt(u32, chunk[4..8], .little) else std.mem.readInt(u32, chunk[0..4], .big);
            const padding: usize = if (webp) len % 2 else 4; // RIFF padding or PNG CRC
            if (len > chunk.len - 8 or padding > chunk.len - 8 - len) return error.InvalidImageData;
            const value = chunk[8..][0..len];
            offset += 8 + len + padding;
            if (webp) {
                if (std.mem.eql(u8, tag, "ANIM")) {
                    if (len < 6 or result.background != null) return error.InvalidImageData;
                    result.background = offset - padding - len;
                    result.loop_count = std.mem.readInt(u16, value[4..6], .little);
                } else if (std.mem.eql(u8, tag, "ANMF")) {
                    if (len < 16) return error.InvalidImageData;
                    const width: u32 = std.mem.readInt(u24, value[6..9], .little);
                    const height: u32 = std.mem.readInt(u24, value[9..12], .little);
                    _ = try limits.checkFrame(width + 1, height + 1, 0);
                    try result.delays.append(allocator, .fromMilliseconds(std.mem.readInt(u24, value[12..15], .little)));
                }
            } else if (std.mem.eql(u8, tag, "acTL")) {
                if (len != 8) return error.InvalidImageData;
                result.loop_count = std.mem.readInt(u32, value[4..8], .big);
            } else if (std.mem.eql(u8, tag, "fcTL")) {
                if (len != 26) return error.InvalidImageData;
                _ = try limits.checkFrame(std.mem.readInt(u32, value[4..8], .big), std.mem.readInt(u32, value[8..12], .big), 0);
                const numerator: u64 = std.mem.readInt(u16, value[20..22], .big);
                const den = std.mem.readInt(u16, value[22..24], .big);
                const denominator: u64 = if (den == 0) 100 else den;
                try result.delays.append(allocator, .fromNanoseconds((numerator * std.time.ns_per_s + denominator / 2) / denominator));
            } else if (std.mem.eql(u8, tag, "IEND")) break;
        }
        return result;
    }
};
