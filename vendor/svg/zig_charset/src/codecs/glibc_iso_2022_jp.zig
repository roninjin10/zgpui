// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! ISO-2022-JP as glibc 2.44 has it, which is RFC 1468's and not the
//! Encoding Standard's.
//!
//! The character sets are ASCII, JIS X 0201 Roman and JIS X 0208, the last
//! designated by either `ESC $ @` or `ESC $ B`, which read the same. There is
//! no halfwidth katakana, so `ESC ( I` is not a designation, and nothing
//! outside those sets can be written: halfwidth katakana is not folded to
//! fullwidth, and the tag characters are errors rather than being dropped.
//!
//! JIS X 0208 is glibc's, without code page 932's additions: see
//! `glibc_jis.zig`.
//!
//! Reading differs from the standard's decoder in what it forgives:
//!
//! - An escape sequence is ESC and the two bytes after it. If they are not
//!   one of the four designations, the ESC is the character U+001B and the
//!   two bytes are read again in the current mode. A text that ends within
//!   those three bytes is cut short, which is an error.
//! - A designation of the mode already in force is harmless.
//! - In JIS X 0208 mode a control byte or DEL where a character would start
//!   is that ASCII character, and the mode stays as it was.
//!
//! Writing stays in the current mode for as long as it can: JIS X 0201 Roman
//! goes on writing the printable ASCII characters it shares, and JIS X 0208
//! is left for anything outside it, a space or a line break included. A
//! text that is not in ASCII mode at its end is returned to it.

const std = @import("std");

const codec = @import("../codec.zig");
const glibc_jis = @import("glibc_jis.zig");

const ByteQueue = codec.ByteQueue;
const Decoded = codec.Decoded;
const Encoded = codec.Encoded;

const Mode = enum { ascii, roman, jis0208 };

pub const Decoder = struct {
    mode: Mode = .ascii,
    /// What is half-read: the first byte of a JIS X 0208 character, or of
    /// an escape sequence's ESC and what follows it.
    pending: enum { none, trail, escape, escape_second } = .none,
    leading: u8 = 0,

    pub fn handle(self: *Decoder, queue: *ByteQueue, byte: ?u8) Decoded {
        switch (self.pending) {
            .none => {},
            .trail => {
                self.pending = .none;
                const b = byte orelse return .failure;
                if (b >= 0x21 and b <= 0x7e) {
                    if (glibc_jis.decode0208(self.leading, b)) |c| return .{ .code_point = c };
                } else if (b < 0x80) {
                    queue.restore(&.{b});
                }
                return .failure;
            },
            .escape => {
                const b = byte orelse {
                    self.pending = .none;
                    return .failure;
                };
                self.leading = b;
                self.pending = .escape_second;
                return .cont;
            },
            .escape_second => {
                self.pending = .none;
                const b = byte orelse {
                    queue.restore(&.{self.leading});
                    return .failure;
                };
                const designated: ?Mode = switch (self.leading) {
                    '(' => switch (b) {
                        'B' => .ascii,
                        'J' => .roman,
                        else => null,
                    },
                    '$' => switch (b) {
                        '@', 'B' => .jis0208,
                        else => null,
                    },
                    else => null,
                };
                if (designated) |mode| {
                    self.mode = mode;
                    return .cont;
                }
                queue.restore(&.{ self.leading, b });
                return .{ .code_point = 0x1b };
            },
        }

        const b = byte orelse return .finished;
        if (b == 0x1b) {
            self.pending = .escape;
            return .cont;
        }
        if (b >= 0x80) return .failure;
        switch (self.mode) {
            .ascii => return .{ .code_point = b },
            .roman => return .{ .code_point = switch (b) {
                0x5c => 0x00a5,
                0x7e => 0x203e,
                else => b,
            } },
            .jis0208 => {
                if (b < 0x21 or b == 0x7f) return .{ .code_point = b };
                self.leading = b;
                self.pending = .trail;
                return .cont;
            },
        }
    }
};

pub const Encoder = struct {
    mode: Mode = .ascii,

    pub fn handle(self: *Encoder, code_point: ?u21) Encoded {
        const c = code_point orelse {
            if (self.mode == .ascii) return .finished;
            self.mode = .ascii;
            return .{ .bytes = .three(0x1b, '(', 'B') };
        };

        switch (self.mode) {
            .ascii => if (c < 0x80) return .{ .bytes = .one(@intCast(c)) },
            .roman => switch (c) {
                0x21...0x5b, 0x5d...0x7d => return .{ .bytes = .one(@intCast(c)) },
                0x00a5 => return .{ .bytes = .one(0x5c) },
                0x203e => return .{ .bytes = .one(0x7e) },
                else => {},
            },
            .jis0208 => if (glibc_jis.encode0208(c)) |cell| return .{ .bytes = .two(cell.row, cell.column) },
        }

        if (c < 0x80) return self.switchTo(.ascii);
        if (c == 0x00a5 or c == 0x203e) return self.switchTo(.roman);
        if (glibc_jis.encode0208(c) != null) return self.switchTo(.jis0208);
        // Leaving JIS X 0208 first means the error, however the caller
        // handles it, lands in a mode where a character reference or a
        // replacement character means what it says. glibc fails outright
        // here, so with `fatal` the difference never shows.
        if (self.mode == .jis0208) return self.switchTo(.ascii);
        return .{ .failure = c };
    }

    fn switchTo(self: *Encoder, mode: Mode) Encoded {
        self.mode = mode;
        return .{ .bytes_and_retry = switch (mode) {
            .ascii => .three(0x1b, '(', 'B'),
            .roman => .three(0x1b, '(', 'J'),
            .jis0208 => .three(0x1b, '$', 'B'),
        } };
    }
};

test "Roman keeps the printable characters it shares with ASCII" {
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, "\x1b(J", encoder.handle(0xa5).bytes_and_retry.slice());
    try std.testing.expectEqualSlices(u8, "\\", encoder.handle(0xa5).bytes.slice());
    try std.testing.expectEqualSlices(u8, "a", encoder.handle('a').bytes.slice());
    try std.testing.expectEqualSlices(u8, "\x1b(B", encoder.handle(' ').bytes_and_retry.slice());
    try std.testing.expectEqualSlices(u8, " ", encoder.handle(' ').bytes.slice());
    try std.testing.expectEqual(Encoded.finished, encoder.handle(null));
}
