// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! ISO-2022-JP, § 12.2.
//!
//! The only stateful encoding here in the sense that matters: escape
//! sequences switch the meaning of every byte that follows, and both ends
//! have to remember which mode they are in. That is also what makes it the
//! only encoder in the standard whose outputs do not concatenate. Encoding
//! U+00A5 gives `1B 28 4A 5C 1B 28 42`; two of those run together and decoded
//! give U+00A5, U+FFFD, U+00A5, because the decoder treats a mode change to
//! the mode it is already in, with nothing emitted in between, as an error.
//! That rule exists so that a run of escape sequences cannot be used to hide
//! bytes from something scanning the stream.

const std = @import("std");

const codec = @import("../codec.zig");
const index = @import("../index.zig");
const katakana = @import("../tables/iso_2022_jp_katakana.zig");
const tables = @import("../tables/jis0208.zig");

const ByteQueue = codec.ByteQueue;
const Decoded = codec.Decoded;
const Encoded = codec.Encoded;

const jis0208_index: index.Index(u16) = .{
    .code_points = &tables.encode_code_points,
    .pointers = &tables.encode_pointers,
};

/// What the bytes arriving now mean. The last two are within an escape
/// sequence rather than a mode: `output_state` is never either of them, since
/// it remembers the mode to fall back to when an escape sequence turns out
/// not to be one.
const State = enum { ascii, roman, katakana, lead_byte, trail_byte, escape_start, escape };

pub const Decoder = struct {
    state: State = .ascii,
    output_state: State = .ascii,
    leading: u8 = 0,
    /// Whether a mode change has been seen with nothing emitted since. The
    /// second one in a row is an error.
    output: bool = false,

    pub fn handle(self: *Decoder, queue: *ByteQueue, byte: ?u8) Decoded {
        switch (self.state) {
            .ascii => {
                const b = byte orelse return .finished;
                if (b == 0x1b) {
                    self.state = .escape_start;
                    return .cont;
                }
                self.output = false;
                if (b <= 0x7f and b != 0x0e and b != 0x0f) return .{ .code_point = b };
                return .failure;
            },

            .roman => {
                const b = byte orelse return .finished;
                if (b == 0x1b) {
                    self.state = .escape_start;
                    return .cont;
                }
                self.output = false;
                // The two positions where this differs from ASCII, and the
                // reason a path name written on a Japanese system can come
                // back with a yen sign in place of a backslash.
                if (b == 0x5c) return .{ .code_point = 0x00a5 };
                if (b == 0x7e) return .{ .code_point = 0x203e };
                if (b <= 0x7f and b != 0x0e and b != 0x0f) return .{ .code_point = b };
                return .failure;
            },

            .katakana => {
                const b = byte orelse return .finished;
                if (b == 0x1b) {
                    self.state = .escape_start;
                    return .cont;
                }
                self.output = false;
                if (b >= 0x21 and b <= 0x5f) return .{ .code_point = 0xff61 - 0x21 + @as(u21, b) };
                return .failure;
            },

            .lead_byte => {
                const b = byte orelse return .finished;
                if (b == 0x1b) {
                    self.state = .escape_start;
                    return .cont;
                }
                self.output = false;
                if (b >= 0x21 and b <= 0x7e) {
                    self.leading = b;
                    self.state = .trail_byte;
                    return .cont;
                }
                return .failure;
            },

            .trail_byte => {
                const b = byte orelse {
                    self.state = .lead_byte;
                    return .failure;
                };
                if (b == 0x1b) {
                    self.state = .escape_start;
                    return .failure;
                }
                self.state = .lead_byte;
                if (b >= 0x21 and b <= 0x7e) {
                    const pointer = (@as(u32, self.leading - 0x21) * 94) + (b - 0x21);
                    if (index.codePoint(&tables.decode, pointer)) |c| return .{ .code_point = c };
                }
                return .failure;
            },

            .escape_start => {
                if (byte) |b| {
                    if (b == 0x24 or b == 0x28) {
                        self.leading = b;
                        self.state = .escape;
                        return .cont;
                    }
                    queue.restore(&.{b});
                }
                self.output = false;
                self.state = self.output_state;
                return .failure;
            },

            .escape => {
                const leading = self.leading;
                self.leading = 0;

                const new_state: ?State = if (byte) |b| switch (leading) {
                    0x28 => switch (b) {
                        0x42 => .ascii,
                        0x4a => .roman,
                        0x49 => .katakana,
                        else => null,
                    },
                    0x24 => switch (b) {
                        0x40, 0x42 => .lead_byte,
                        else => null,
                    },
                    else => null,
                } else null;

                if (new_state) |state| {
                    self.state = state;
                    self.output_state = state;
                    const had_output = self.output;
                    self.output = true;
                    return if (had_output) .failure else .cont;
                }

                if (byte) |b| {
                    queue.restore(&.{ leading, b });
                } else {
                    queue.restore(&.{leading});
                }
                self.output = false;
                self.state = self.output_state;
                return .failure;
            },
        }
    }
};

/// The encoder has three modes, not the decoder's seven: it never needs to
/// sit inside a half-read escape sequence.
const EncoderState = enum { ascii, roman, jis0208 };

pub const Encoder = struct {
    state: EncoderState = .ascii,

    pub fn handle(self: *Encoder, code_point: ?u21) Encoded {
        var c = code_point orelse {
            // Whatever else happens, the stream ends in ASCII mode, so that
            // what follows it is read as what it is.
            if (self.state == .ascii) return .finished;
            self.state = .ascii;
            return .{ .bytes = .three(0x1b, 0x28, 0x42) };
        };

        // U+FFFD rather than the code point itself, so that the "html" error
        // mode cannot be talked into emitting a shift-out, shift-in or escape
        // as a character reference.
        if ((self.state == .ascii or self.state == .roman) and
            (c == 0x000e or c == 0x000f or c == 0x001b)) return .{ .failure = 0xfffd };

        if (self.state == .ascii and c < 0x80) return .{ .bytes = .one(@intCast(c)) };

        if (self.state == .roman) {
            if (c < 0x80 and c != 0x5c and c != 0x7e) return .{ .bytes = .one(@intCast(c)) };
            if (c == 0x00a5) return .{ .bytes = .one(0x5c) };
            if (c == 0x203e) return .{ .bytes = .one(0x7e) };
        }

        if (c < 0x80) {
            self.state = .ascii;
            return .{ .bytes_and_retry = .three(0x1b, 0x28, 0x42) };
        }
        if ((c == 0x00a5 or c == 0x203e) and self.state != .roman) {
            self.state = .roman;
            return .{ .bytes_and_retry = .three(0x1b, 0x28, 0x4a) };
        }

        if (c == 0x2212) c = 0xff0d;
        // Halfwidth katakana has no place in JIS X 0208, so it is folded to
        // the fullwidth form first -- Normalization Form KC, except that the
        // two sound marks go to the spacing characters rather than the
        // combining ones.
        if (c >= 0xff61 and c <= 0xff9f) c = katakana.decode[c - 0xff61];

        const pointer = jis0208_index.pointer(c) orelse {
            // Leaving jis0208 mode first means the error, however the caller
            // handles it, lands in a mode where a character reference or a
            // replacement character means what it says.
            if (self.state == .jis0208) {
                self.state = .ascii;
                return .{ .bytes_and_retry = .three(0x1b, 0x28, 0x42) };
            }
            return .{ .failure = c };
        };

        if (self.state != .jis0208) {
            self.state = .jis0208;
            return .{ .bytes_and_retry = .three(0x1b, 0x24, 0x42) };
        }

        return .{ .bytes = .two(
            @intCast(pointer / 94 + 0x21),
            @intCast(pointer % 94 + 0x21),
        ) };
    }
};
