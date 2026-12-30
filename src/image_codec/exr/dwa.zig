//! DWAA and DWAB differ only in scanline grouping. Classify the named
//! channels before reserving buffers so section sizes are bounded by the
//! actual image, including partial 8x8 blocks at the edges.
const std = @import("std");
const t = @import("../types.zig");
const Block = @import("block.zig").Block;
const Channel = @import("block.zig").Channel;
const predict = @import("predict.zig");
const Allocator = std.mem.Allocator;

const Header = struct {
    version: usize,
    unknown_bytes: usize,
    unknown_length: usize,
    ac_length: usize,
    dc_length: usize,
    rle_length: usize,
    tokens: usize,
    rle_bytes: usize,
    ac_count: usize,
    dc_count: usize,
    encoding: usize,

    fn read(r: *t.Reader) !Header {
        var header: Header = undefined;
        inline for (@typeInfo(Header).@"struct".field_names) |field| {
            const value = try r.int(i64);
            if (value < 0 or value > std.math.maxInt(usize)) return error.InvalidImageData;
            @field(header, field) = @intCast(value);
        }
        if (header.encoding > 1) return error.InvalidImageData;
        return header;
    }
};
const Scheme = enum(u2) { unknown, dct, rle, grouped };
const Rule = struct {
    scheme: Scheme = .unknown,
    slot: ?u2 = null,
    order: usize = 0,

    fn legacy(suffix: []const u8, kind: u32) Rule {
        if (std.ascii.eqlIgnoreCase(suffix, "a")) return .{ .scheme = .rle };
        if (kind != 0) {
            inline for (.{ "r", "red", "g", "grn", "green", "b", "blu", "blue", "y", "by", "ry" }, [_]?u2{ 0, 0, 1, 1, 1, 2, 2, 2, null, null, null }) |key, slot| {
                if (std.ascii.eqlIgnoreCase(suffix, key)) return .{ .scheme = .dct, .slot = slot };
            }
        }
        return .{};
    }
};

// Each suffix may classify HALF, FLOAT and UINT differently. Index both
// spelling modes so a long channel list does not rescan every rule.
const Rules = struct {
    index: std.StringHashMapUnmanaged([6]?Rule) = .empty,
    names: []u8,

    fn parse(a: Allocator, r: *t.Reader) !Rules {
        const n = try r.int(u16);
        if (n < 2) return error.InvalidImageData;
        var rules = Rules{ .names = try a.dupe(u8, try r.take(n - 2)) };
        errdefer rules.deinit(a);
        var input = t.Reader{ .buf = rules.names };
        while (input.buf.len != 0) {
            const start = rules.names.len - input.buf.len;
            const suffix = try input.string(0);
            const flags = try input.byte();
            const kind = try input.byte();
            const group = flags >> 4;
            const scheme = (flags >> 2) & 3;
            if (suffix.len > 128 or group > 3 or scheme == 3 or kind > 2) return error.InvalidImageData;
            const fold = flags & 1 != 0;
            if (fold) for (rules.names[start..][0..suffix.len]) |*byte| {
                byte.* = std.ascii.toLower(byte.*);
            };
            const entry = try rules.index.getOrPut(a, suffix);
            if (!entry.found_existing) entry.value_ptr.* = @splat(null);
            entry.value_ptr[kind + @as(usize, if (fold) 3 else 0)] = .{
                .scheme = @fromBackingInt(@intCast(scheme)),
                .slot = if (group == 0) null else @intCast(group - 1),
                .order = start + 1,
            };
        }
        return rules;
    }
    fn deinit(self: *Rules, a: Allocator) void {
        self.index.deinit(a);
        a.free(self.names);
    }
    fn find(self: Rules, name: []const u8, kind: u32) Rule {
        if (name.len > 128) return .{};
        var result = Rule{};
        if (self.index.getPtr(name)) |entries| result = entries[kind] orelse result;
        var buf: [128]u8 = undefined;
        for (name, 0..) |byte, i| buf[i] = std.ascii.toLower(byte);
        if (self.index.getPtr(buf[0..name.len])) |entries| {
            if (entries[3 + kind]) |other| if (other.order > result.order) return other;
        }
        return result;
    }
};

fn lossless(a: Allocator, block: Block, schemes: []const Scheme, mode: Scheme, payload: []const u8, size: usize, tokens: usize) !void {
    if (size == 0) {
        if (payload.len != 0 or tokens != 0) return error.InvalidImageData;
        return;
    }
    const planar = try a.alloc(u8, size);
    defer a.free(planar);
    if (mode == .rle) {
        if (tokens == 0 or tokens > size *| 2) return error.InvalidImageData;
        const encoded = try a.alloc(u8, tokens);
        defer a.free(encoded);
        try t.inflate(a, payload, encoded);
        try predict.unpack(encoded, planar);
    } else try t.inflate(a, payload, planar);
    var start: usize = 0;
    const pixels = block.w * block.h;
    for (block.channels, schemes) |channel, scheme| {
        if (scheme != mode) continue;
        const bytes = channel.size();
        for (0..block.h) |y| {
            const row = block.row(channel, y);
            if (mode == .rle) {
                for (0..block.w) |x| for (0..bytes) |lane| {
                    row[x * bytes + lane] = planar[start + lane * pixels + block.w * y + x];
                };
            } else @memcpy(row, planar[start + row.len * y ..][0..row.len]);
        }
        start += pixels * bytes;
    }
}

pub fn decode(a: Allocator, block: Block, payload: []const u8) !void {
    // exr treats an explicitly empty DWA chunk as an all-zero block.
    if (payload.len == 0) {
        @memset(block.raw, 0);
        return;
    }
    var r = t.Reader{ .buf = payload };
    const header = try Header.read(&r);
    var rules: ?Rules = if (header.version < 2) null else try Rules.parse(a, &r);
    defer if (rules) |*table| table.deinit(a);
    const unknown = try r.take(header.unknown_length);
    const ac_data = try r.take(header.ac_length);
    const dc_data = try r.take(header.dc_length);
    const rle = try r.take(header.rle_length);
    if (r.buf.len != 0) return error.InvalidImageData;

    const schemes = try a.alloc(Scheme, block.channels.len);
    defer a.free(schemes);
    // Prefixes retain first-seen order, which is also the order in which
    // grouped components were written to the coefficient streams.
    var groups: std.StringArrayHashMapUnmanaged([3]?usize) = .empty;
    defer groups.deinit(a);
    var unknown_bytes: usize = 0;
    var rle_bytes: usize = 0;
    var dct_channels: usize = 0;
    const pixels = block.w * block.h;
    for (block.channels, 0..) |channel, index| {
        const split = if (std.mem.findScalarLast(u8, channel.name, '.')) |i| i + 1 else 0;
        const prefix = channel.name[0..split];
        const suffix = channel.name[split..];
        const entry = try groups.getOrPut(a, prefix);
        if (!entry.found_existing) entry.value_ptr.* = @splat(null);
        const rule = if (rules) |table| table.find(suffix, channel.kind) else Rule.legacy(suffix, channel.kind);
        if (rule.slot) |slot| entry.value_ptr[slot] = index;
        schemes[index] = rule.scheme;
        switch (rule.scheme) {
            .unknown => unknown_bytes += pixels * channel.size(),
            .rle => rle_bytes += pixels * channel.size(),
            .dct => {
                if (channel.kind == 0) return error.UnsupportedImageFormat;
                dct_channels += 1;
            },
            .grouped => unreachable,
        }
    }
    const blocks = ((block.w + 7) / 8) * ((block.h + 7) / 8) * dct_channels;
    if (unknown_bytes != header.unknown_bytes or rle_bytes != header.rle_bytes or blocks != header.dc_count or
        header.ac_count < blocks or header.ac_count > blocks *| 63 or header.ac_count > std.math.maxInt(usize) / 2)
        return error.InvalidImageData;
    try lossless(a, block, schemes, .unknown, unknown, unknown_bytes, 0);
    try lossless(a, block, schemes, .rle, rle, rle_bytes, header.tokens);
    if (blocks == 0) {
        if (ac_data.len != 0 or dc_data.len != 0) return error.InvalidImageData;
        return;
    }

    const ac = try a.alloc(u16, header.ac_count);
    defer a.free(ac);
    if (header.encoding == 0) {
        try @import("huffman.zig").decode(a, ac_data, ac);
    } else {
        try t.inflate(a, ac_data, std.mem.sliceAsBytes(ac));
        if (@import("builtin").cpu.arch.endian() == .big) for (ac) |*word| {
            word.* = @byteSwap(word.*);
        };
    }
    const dc = try a.alloc(u8, blocks * 2);
    defer a.free(dc);
    try predict.reconstruct(a, false, dc_data, dc);
    var stream = @import("idct.zig").Stream{ .ac = ac, .dc = dc };
    for (groups.values()) |slots| {
        const indices = [_]usize{ slots[0] orelse continue, slots[1] orelse continue, slots[2] orelse continue };
        if (schemes[indices[0]] != .dct or schemes[indices[1]] != .dct or schemes[indices[2]] != .dct) continue;
        var channels: [3]Channel = undefined;
        for (indices, 0..) |index, i| {
            channels[i] = block.channels[index];
            schemes[index] = .grouped;
        }
        try stream.group(block, &channels);
    }
    for (block.channels, schemes) |channel, scheme| {
        if (scheme == .dct) try stream.group(block, &.{channel});
    }
    if (stream.ac.len != 0 or stream.dc.len != 0) return error.InvalidImageData;
}
