// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! glibc 2.44's `SJIS`: Shift_JIS as JIS X 0208 defines it, which is not
//! code page 932 (glibc's `CP932`) and not the standard's Shift_JIS.
//!
//! - The single bytes are JIS X 0201: Roman below 0x80, so 0x5C and 0x7E
//!   read as U+00A5 YEN SIGN and U+203E OVERLINE, and halfwidth katakana at
//!   0xA1 to 0xDF.
//! - The two-byte characters are glibc's JIS X 0208 (see `glibc_jis.zig`),
//!   with lead bytes 0x81 to 0x9F and 0xE0 to 0xEF and nothing of code page
//!   932's: no NEC or IBM rows, and no user-defined area from 0xF0.
//! - Writing, the backslash and the tilde still go out as 0x5C and 0x7E,
//!   though they read back as the yen sign and the overline; and the
//!   fullwidth U+FFE0, U+FFE1 and U+FFE2 are written as the cells for ¢, £
//!   and ¬, which read back as those.

const std = @import("std");

const codec = @import("../codec.zig");
const glibc_jis = @import("glibc_jis.zig");

const ByteQueue = codec.ByteQueue;
const Decoded = codec.Decoded;
const Encoded = codec.Encoded;

fn isLead(byte: u8) bool {
    return (byte >= 0x81 and byte <= 0x9f) or (byte >= 0xe0 and byte <= 0xef);
}

fn isTrail(byte: u8) bool {
    return byte >= 0x40 and byte <= 0xfc and byte != 0x7f;
}

pub const Decoder = struct {
    lead: u8 = 0,

    pub fn handle(self: *Decoder, queue: *ByteQueue, byte: ?u8) Decoded {
        const b = byte orelse {
            if (self.lead == 0) return .finished;
            self.lead = 0;
            return .failure;
        };

        if (self.lead != 0) {
            const lead = self.lead;
            self.lead = 0;
            if (!isTrail(b)) {
                if (b < 0x80) queue.restore(&.{b});
                return .failure;
            }
            // Each lead byte covers two rows of JIS X 0208: trail bytes up
            // to 0x9E are the odd row, from 0x9F the even one.
            var row: u8 = (lead - @as(u8, if (lead <= 0x9f) 0x81 else 0xc1)) * 2 + 0x21;
            const column: u8 = if (b >= 0x9f) blk: {
                row += 1;
                break :blk b - 0x7e;
            } else b - @as(u8, if (b < 0x7f) 0x1f else 0x20);
            const c = glibc_jis.decode0208(row, column) orelse return .failure;
            return .{ .code_point = c };
        }

        if (b < 0x80) return .{ .code_point = switch (b) {
            0x5c => 0x00a5,
            0x7e => 0x203e,
            else => b,
        } };
        if (b >= 0xa1 and b <= 0xdf) return .{ .code_point = 0xff61 - 0xa1 + @as(u21, b) };
        if (isLead(b)) {
            self.lead = b;
            return .cont;
        }
        return .failure;
    }
};

pub const Encoder = struct {
    pub fn handle(_: *Encoder, code_point: ?u21) Encoded {
        var c = code_point orelse return .finished;
        if (c < 0x80) return .{ .bytes = .one(@intCast(c)) };
        if (c == 0x00a5) return .{ .bytes = .one(0x5c) };
        if (c == 0x203e) return .{ .bytes = .one(0x7e) };
        if (c >= 0xff61 and c <= 0xff9f) return .{ .bytes = .one(@intCast(c - 0xff61 + 0xa1)) };
        c = switch (c) {
            0xffe0 => 0x00a2,
            0xffe1 => 0x00a3,
            0xffe2 => 0x00ac,
            else => c,
        };
        const cell = glibc_jis.encode0208(c) orelse return .{ .failure = code_point.? };
        const row = cell.row - 0x21;
        const lead: u8 = row / 2 + @as(u8, if (row < 62) 0x81 else 0xc1);
        const trail: u8 = if (row % 2 == 1)
            cell.column + 0x7e
        else
            cell.column + @as(u8, if (cell.column < 0x60) 0x1f else 0x20);
        return .{ .bytes = .two(lead, trail) };
    }
};

test "the single bytes are JIS X 0201" {
    var queue: ByteQueue = .{ .input = "\\~" };
    var decoder: Decoder = .{};
    try std.testing.expectEqual(Decoded{ .code_point = 0xa5 }, decoder.handle(&queue, queue.next()));
    try std.testing.expectEqual(Decoded{ .code_point = 0x203e }, decoder.handle(&queue, queue.next()));
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, "\\", encoder.handle('\\').bytes.slice());
    try std.testing.expectEqualSlices(u8, "\\", encoder.handle(0xa5).bytes.slice());
}

test "two bytes, both ways" {
    var encoder: Encoder = .{};
    // 亜 is JIS 0x3021, Shift_JIS 0x889F; the ideographic space is 0x8140.
    try std.testing.expectEqualSlices(u8, "\x88\x9f", encoder.handle(0x4e9c).bytes.slice());
    try std.testing.expectEqualSlices(u8, "\x81\x40", encoder.handle(0x3000).bytes.slice());
    try std.testing.expectEqualSlices(u8, "\x81\x91", encoder.handle(0xffe0).bytes.slice());
    try std.testing.expectEqual(Encoded{ .failure = 0x2460 }, encoder.handle(0x2460));
    var queue: ByteQueue = .{ .input = "\x88\x9f" };
    var decoder: Decoder = .{};
    try std.testing.expectEqual(Decoded.cont, decoder.handle(&queue, queue.next()));
    try std.testing.expectEqual(Decoded{ .code_point = 0x4e9c }, decoder.handle(&queue, queue.next()));
}
