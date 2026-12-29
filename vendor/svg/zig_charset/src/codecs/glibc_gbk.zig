// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! GBK and GB2312 as glibc 2.44 has them.
//!
//! The standard's GBK is gb18030's two-byte table, which is GBK and then
//! some. glibc's is that table with the some taken out:
//!
//! - Nothing maps to the Private Use Area. The standard fills GBK's
//!   user-defined areas, and a few other cells, with U+E000 to U+F8FF; glibc
//!   leaves every one of them unassigned.
//! - The cells GB 18030 assigned that GBK had not are unassigned too: the
//!   euro sign at 0xA2E3, 0xA3A0, the vertical forms in row 0xA6, ḿ and ǹ at
//!   0xA8BC and 0xA8BF, 0xA989 to 0xA995, and the radicals and CJK from
//!   0xFE50 to 0xFEA0.
//! - The euro sign is the single byte 0x80, both ways.
//! - There are no four-byte sequences: GBK has none.
//!
//! Everything left maps as the standard's index does, both ways.
//!
//! glibc's GB2312 is its `EUC-CN`, and is this GBK cut down further:
//!
//! - Only the square of GB 2312 itself, both bytes 0xA1 to 0xFE, and no
//!   single bytes above 0x7F, the euro sign's included.
//! - None of the cells GBK added inside that square: the small roman
//!   numerals at 0xA2A1 to 0xA2AA, the rest of row 0xA6's vertical forms,
//!   0xA6D9 to 0xA6F5, and the pinyin at 0xA8BB to 0xA8C0.
//! - Two cells read as GB 2312 has them rather than as GBK does: 0xA1A4 is
//!   U+30FB KATAKANA MIDDLE DOT, not U+00B7, and 0xA1AA U+2015 HORIZONTAL
//!   BAR, not U+2014 EM DASH.

const std = @import("std");

const codec = @import("../codec.zig");
const index = @import("../index.zig");
const tables = @import("../tables/gb18030.zig");

const ByteQueue = codec.ByteQueue;
const Decoded = codec.Decoded;
const Encoded = codec.Encoded;

const gb18030_index: index.Index(u16) = .{
    .code_points = &tables.encode_code_points,
    .pointers = &tables.encode_pointers,
};

/// The cells GB 18030 added to GBK, as ranges of lead byte and trail byte.
const additions = [_]struct { lead: u8, first: u8, last: u8 }{
    .{ .lead = 0xa2, .first = 0xe3, .last = 0xe3 },
    .{ .lead = 0xa3, .first = 0xa0, .last = 0xa0 },
    .{ .lead = 0xa6, .first = 0xd9, .last = 0xdf },
    .{ .lead = 0xa6, .first = 0xec, .last = 0xed },
    .{ .lead = 0xa6, .first = 0xf3, .last = 0xf3 },
    .{ .lead = 0xa8, .first = 0xbc, .last = 0xbc },
    .{ .lead = 0xa8, .first = 0xbf, .last = 0xbf },
    .{ .lead = 0xa9, .first = 0x89, .last = 0x95 },
    .{ .lead = 0xfe, .first = 0x50, .last = 0xa0 },
};

/// The cells GBK added inside GB 2312's square, beyond GB 18030's.
const gbk_additions = [_]struct { lead: u8, first: u8, last: u8 }{
    .{ .lead = 0xa2, .first = 0xa1, .last = 0xaa },
    .{ .lead = 0xa6, .first = 0xd9, .last = 0xf5 },
    .{ .lead = 0xa8, .first = 0xbb, .last = 0xc0 },
};

/// The two cells GB 2312 reads differently from GBK.
const gb2312_cells = [_]struct { lead: u8, trail: u8, code_point: u21 }{
    .{ .lead = 0xa1, .trail = 0xa4, .code_point = 0x30fb },
    .{ .lead = 0xa1, .trail = 0xaa, .code_point = 0x2015 },
};

pub const Variant = enum { gbk, gb2312 };

fn isAddition(variant: Variant, lead: u8, trail: u8) bool {
    for (additions) |a| {
        if (lead == a.lead and trail >= a.first and trail <= a.last) return true;
    }
    if (variant == .gb2312) {
        if (lead < 0xa1 or trail < 0xa1) return true;
        for (gbk_additions) |a| {
            if (lead == a.lead and trail >= a.first and trail <= a.last) return true;
        }
    }
    return false;
}

fn isPrivateUse(c: u21) bool {
    return c >= 0xe000 and c <= 0xf8ff;
}

fn pointerOf(lead: u8, trail: u8) usize {
    return @as(usize, lead - 0x81) * 190 + (trail - @as(u8, if (trail < 0x7f) 0x40 else 0x41));
}

fn decodeCell(variant: Variant, lead: u8, trail: u8) ?u21 {
    if (variant == .gb2312) for (gb2312_cells) |cell| {
        if (cell.lead == lead and cell.trail == trail) return cell.code_point;
    };
    if (isAddition(variant, lead, trail)) return null;
    const c = index.codePoint(&tables.decode, pointerOf(lead, trail)) orelse return null;
    return if (isPrivateUse(c)) null else c;
}

pub const Decoder = struct {
    variant: Variant = .gbk,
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
            if ((b >= 0x40 and b <= 0x7e) or (b >= 0x80 and b <= 0xfe)) {
                if (decodeCell(self.variant, lead, b)) |c| return .{ .code_point = c };
                return .failure;
            }
            if (b < 0x80) queue.restore(&.{b});
            return .failure;
        }

        if (b < 0x80) return .{ .code_point = b };
        if (self.variant == .gb2312 and b < 0xa1) return .failure;
        if (b == 0x80) return .{ .code_point = 0x20ac };
        if (b == 0xff) return .failure;
        self.lead = b;
        return .cont;
    }
};

pub const Encoder = struct {
    variant: Variant = .gbk,

    pub fn handle(self: *Encoder, code_point: ?u21) Encoded {
        const c = code_point orelse return .finished;
        if (c < 0x80) return .{ .bytes = .one(@intCast(c)) };
        if (self.variant == .gb2312) for (gb2312_cells) |cell| {
            if (cell.code_point == c) return .{ .bytes = .two(cell.lead, cell.trail) };
        };
        if (c == 0x20ac and self.variant == .gbk) return .{ .bytes = .one(0x80) };
        if (isPrivateUse(c)) return .{ .failure = c };
        const pointer = gb18030_index.pointer(c) orelse return .{ .failure = c };
        const lead: u8 = @intCast(pointer / 190 + 0x81);
        const offset: u8 = @intCast(pointer % 190);
        const trail: u8 = offset + @as(u8, if (offset < 0x3f) 0x40 else 0x41);
        if (isAddition(self.variant, lead, trail)) return .{ .failure = c };
        if (self.variant == .gb2312) for (gb2312_cells) |cell| {
            if (cell.lead == lead and cell.trail == trail) return .{ .failure = c };
        };
        return .{ .bytes = .two(lead, trail) };
    }
};

test "the euro sign is one byte, and GB 18030's cell for it is not there" {
    var encoder: Encoder = .{};
    try std.testing.expectEqualSlices(u8, "\x80", encoder.handle(0x20ac).bytes.slice());
    try std.testing.expectEqual(@as(?u21, null), decodeCell(.gbk, 0xa2, 0xe3));
}

test "no private use, and none of GB 18030's additions" {
    var encoder: Encoder = .{};
    try std.testing.expectEqual(@as(?u21, null), decodeCell(.gbk, 0xaa, 0xa1));
    try std.testing.expectEqual(Encoded{ .failure = 0xe000 }, encoder.handle(0xe000));
    try std.testing.expectEqual(Encoded{ .failure = 0xfe10 }, encoder.handle(0xfe10));
    // 啊 is 0xB0A1, the first hanzi of GB 2312.
    try std.testing.expectEqualSlices(u8, "\xb0\xa1", encoder.handle(0x554a).bytes.slice());
    try std.testing.expectEqual(@as(?u21, 0x554a), decodeCell(.gbk, 0xb0, 0xa1));
}

test "GB2312 is GB 2312's square, with two cells of its own" {
    var encoder: Encoder = .{ .variant = .gb2312 };
    try std.testing.expectEqual(@as(?u21, 0x30fb), decodeCell(.gb2312, 0xa1, 0xa4));
    try std.testing.expectEqualSlices(u8, "\xa1\xa4", encoder.handle(0x30fb).bytes.slice());
    try std.testing.expectEqual(Encoded{ .failure = 0x00b7 }, encoder.handle(0x00b7));
    try std.testing.expectEqual(Encoded{ .failure = 0x20ac }, encoder.handle(0x20ac));
    // 丂 is GBK's 0x8140, outside GB 2312's square.
    try std.testing.expectEqual(Encoded{ .failure = 0x4e02 }, encoder.handle(0x4e02));
    try std.testing.expectEqual(@as(?u21, null), decodeCell(.gb2312, 0xa2, 0xa1));
}
