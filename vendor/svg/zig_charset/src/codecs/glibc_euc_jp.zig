// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! EUC-JP as glibc 2.44 has it.
//!
//! The same shape as the standard's: ASCII, halfwidth katakana after 0x8E,
//! JIS X 0208 in two bytes of 0xA1 to 0xFE, and JIS X 0212 in three after
//! 0x8F. What differs is what fills it:
//!
//! - JIS X 0208 is glibc's, without code page 932's additions, and JIS X
//!   0212 is written as well as read: see `glibc_jis.zig`.
//! - The bytes 0x80 to 0x9F other than 0x8E and 0x8F are the C1 controls,
//!   both ways.
//! - U+00A5 YEN SIGN and U+203E OVERLINE are written as 0x5C and 0x7E, which
//!   read back as the backslash and the tilde.

const std = @import("std");

const codec = @import("../codec.zig");
const glibc_jis = @import("glibc_jis.zig");

const ByteQueue = codec.ByteQueue;
const Decoded = codec.Decoded;
const Encoded = codec.Encoded;

fn inSquare(byte: u8) bool {
    return byte >= 0xa1 and byte <= 0xfe;
}

pub const Decoder = struct {
    /// The bytes of a character read so far: 0x8E, 0x8F, or the first of a
    /// JIS X 0208 or JIS X 0212 cell.
    first: u8 = 0,
    /// The row of a JIS X 0212 cell, once 0x8F and it have been read.
    row: u8 = 0,

    pub fn handle(self: *Decoder, queue: *ByteQueue, byte: ?u8) Decoded {
        const b = byte orelse {
            if (self.first == 0) return .finished;
            self.first = 0;
            self.row = 0;
            return .failure;
        };

        if (self.first == 0) {
            if (b < 0x80) return .{ .code_point = b };
            if (b == 0x8e or b == 0x8f or inSquare(b)) {
                self.first = b;
                return .cont;
            }
            if (b <= 0x9f) return .{ .code_point = b };
            return .failure;
        }

        const first = self.first;
        if (first == 0x8f and self.row == 0) {
            if (inSquare(b)) {
                self.row = b;
                return .cont;
            }
            return self.fail(queue, b);
        }

        const row = self.row;
        self.first = 0;
        self.row = 0;
        if (first == 0x8e) {
            if (b >= 0xa1 and b <= 0xdf) return .{ .code_point = 0xff61 - 0xa1 + @as(u21, b) };
            return self.fail(queue, b);
        }
        if (!inSquare(b)) return self.fail(queue, b);
        const c = if (first == 0x8f)
            glibc_jis.decode0212(row - 0x80, b - 0x80)
        else
            glibc_jis.decode0208(first - 0x80, b - 0x80);
        return if (c) |code_point| .{ .code_point = code_point } else .failure;
    }

    /// A byte that cannot continue the character: an ASCII one is read again
    /// on its own, so that a broken character does not swallow it.
    fn fail(self: *Decoder, queue: *ByteQueue, b: u8) Decoded {
        self.first = 0;
        self.row = 0;
        if (b < 0x80) queue.restore(&.{b});
        return .failure;
    }
};

pub const Encoder = struct {
    pub fn handle(_: *Encoder, code_point: ?u21) Encoded {
        const c = code_point orelse return .finished;
        if (c < 0x80) return .{ .bytes = .one(@intCast(c)) };
        if (c == 0x00a5) return .{ .bytes = .one(0x5c) };
        if (c == 0x203e) return .{ .bytes = .one(0x7e) };
        if (c <= 0x9f and c != 0x8e and c != 0x8f) return .{ .bytes = .one(@intCast(c)) };
        if (c >= 0xff61 and c <= 0xff9f) return .{ .bytes = .two(0x8e, @intCast(c - 0xff61 + 0xa1)) };
        if (glibc_jis.encode0208(c)) |cell| return .{ .bytes = .two(cell.row + 0x80, cell.column + 0x80) };
        if (glibc_jis.encode0212(c)) |cell| return .{ .bytes = .three(0x8f, cell.row + 0x80, cell.column + 0x80) };
        return .{ .failure = c };
    }
};

test "JIS X 0212 is written as well as read" {
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, "\x8f\xb0\xa1", encoder.handle(0x4e02).bytes.slice());
    var queue: ByteQueue = .{ .input = "\x8f\xb0\xa1" };
    var decoder: Decoder = .{};
    try std.testing.expectEqual(Decoded.cont, decoder.handle(&queue, queue.next()));
    try std.testing.expectEqual(Decoded.cont, decoder.handle(&queue, queue.next()));
    try std.testing.expectEqual(Decoded{ .code_point = 0x4e02 }, decoder.handle(&queue, queue.next()));
}

test "the yen sign and the overline are written as ASCII" {
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, "\\", encoder.handle(0xa5).bytes.slice());
    try std.testing.expectEqualSlices(u8, "~", encoder.handle(0x203e).bytes.slice());
    try std.testing.expectEqualSlices(u8, "\x85", encoder.handle(0x85).bytes.slice());
    try std.testing.expectEqual(Encoded{ .failure = 0x8e }, encoder.handle(0x8e));
}
