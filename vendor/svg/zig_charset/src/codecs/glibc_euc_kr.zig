// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! EUC-KR as glibc 2.44 has it.
//!
//! This is KS X 1001 in EUC form, as RFC 1557 describes, which makes it
//! Wansung's square -- both bytes 0xA1 to 0xFE -- with three differences:
//!
//!  * There are no eight-byte syllables. The filler followed by three jamo
//!    is four characters, as it would be read pair by pair, and a syllable
//!    KS X 1001 has no code for cannot be written at all.
//!  * The bytes 0x80 to 0x9F are the C1 controls, both ways.
//!  * KS X 1001 includes its 2002 revision's postal code mark at 0xA2E8, and
//!    U+20A9 WON SIGN is written as 0xA3DC, the fullwidth won sign, which
//!    still reads back as U+FFE6.
//!
//! None of it is in the Encoding Standard, whose EUC-KR is code page 949;
//! glibc calls that `UHC`.

const std = @import("std");

const codec = @import("../codec.zig");
const wansung = @import("wansung.zig");

const ByteQueue = codec.ByteQueue;
const Decoded = codec.Decoded;
const Encoded = codec.Encoded;

fn inSquare(byte: u8) bool {
    return byte >= 0xa1 and byte <= 0xfe;
}

pub const Decoder = struct {
    leading: u8 = 0,

    pub fn handle(self: *Decoder, queue: *ByteQueue, byte: ?u8) Decoded {
        const b = byte orelse {
            if (self.leading == 0) return .finished;
            self.leading = 0;
            return .failure;
        };

        if (self.leading != 0) {
            const leading = self.leading;
            self.leading = 0;
            if (inSquare(b)) {
                if (wansung.decodePositionIn(.glibc, .{ .row = leading, .column = b })) |c| return .{ .code_point = c };
            }
            if (b < 0x80) queue.restore(&.{b});
            return .failure;
        }

        if (b < 0xa0) return .{ .code_point = b };
        if (inSquare(b)) {
            self.leading = b;
            return .cont;
        }
        return .failure;
    }
};

pub const Encoder = struct {
    pub fn handle(_: *Encoder, code_point: ?u21) Encoded {
        const c = code_point orelse return .finished;
        if (c < 0xa0) return .{ .bytes = .one(@intCast(c)) };
        if (c == 0x20a9) return .{ .bytes = .two(0xa3, 0xdc) };
        const position = wansung.encodePositionIn(.glibc, c) orelse return .{ .failure = c };
        return .{ .bytes = .two(position.row, position.column) };
    }
};

test "a syllable KS X 1001 has a code for is two bytes, and one it has not is nothing" {
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, &.{ 0xb0, 0xa1 }, encoder.handle('가').bytes.slice());
    try std.testing.expectEqual(Encoded{ .failure = '똠' }, encoder.handle('똠'));
}

test "the won sign goes one way" {
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, &.{ 0xa3, 0xdc }, encoder.handle(0x20a9).bytes.slice());
    var decoder: Decoder = .{};
    var queue: ByteQueue = .{};
    try std.testing.expectEqual(Decoded.cont, decoder.handle(&queue, 0xa3));
    try std.testing.expectEqual(Decoded{ .code_point = 0xffe6 }, decoder.handle(&queue, 0xdc));
}
