//! Locale-independent scalar operations shared by the keymap and IME.
const std = @import("std");
const data = @import("unicode_data.zig");

pub fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub fn isAlphanumeric(cp: u21) bool {
    if (cp < 128) return std.ascii.isAlphanumeric(@intCast(cp));
    var low: usize = 0;
    var high: usize = data.alphanumeric.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const range = data.alphanumeric[mid];
        if (cp < range[0]) {
            high = mid;
        } else if (cp > range[1]) {
            low = mid + 1;
        } else return true;
    }
    return false;
}

fn uppercase(cp: u21, buffer: *[4]u8) []const u8 {
    if (cp < 128) {
        buffer[0] = std.ascii.toUpper(@intCast(cp));
        return buffer[0..1];
    }
    var low: usize = 0;
    var high: usize = data.expansions.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const expansion = data.expansions[mid];
        if (cp == expansion.cp) return expansion.upper;
        if (cp < expansion.cp) high = mid else low = mid + 1;
    }
    low = 0;
    high = data.changes.len;
    var upper = cp;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const row = data.changes[mid];
        if (cp < row.first) {
            high = mid;
        } else if (cp > row.last) {
            low = mid + 1;
        } else {
            if ((cp - row.first) % row.stride == 0) upper = @intCast(@as(i32, cp) + row.delta);
            break;
        }
    }
    return buffer[0 .. std.unicode.utf8Encode(upper, buffer) catch unreachable];
}

/// Uppercase a UTF-8 key label, including multi-character expansions such as ß → SS.
pub fn allocUpperString(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    const view = try std.unicode.Utf8View.init(source);
    var iter = view.iterator();
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var buffer: [4]u8 = undefined;
    while (iter.nextCodepoint()) |cp| try result.appendSlice(allocator, uppercase(cp, &buffer));
    return result.toOwnedSlice(allocator);
}

/// Consume a prefix of a previously validated UTF-8 slice.
pub fn consumeWhile(rest: *[]const u8, comptime predicate: fn (u21) bool) []const u8 {
    const source = rest.*;
    var iter = std.unicode.Utf8View.initUnchecked(source).iterator();
    var end: usize = 0;
    while (iter.nextCodepoint()) |cp| {
        if (!predicate(cp)) break;
        end = iter.i;
    }
    rest.* = source[end..];
    return source[0..end];
}

test "Unicode keyboard input and expanded uppercase characters" {
    const upper = try allocUpperString(std.testing.allocator, "Straße éя σὖ ﬂ 再見");
    defer std.testing.allocator.free(upper);
    try std.testing.expectEqualStrings("STRASSE ÉЯ ΣΥ\u{313}\u{342} FL 再見", upper);
    try std.testing.expect(isAlphanumeric('α') and isAlphanumeric('日') and !isAlphanumeric('🗝'));
    try std.testing.expect(isWhitespace(0x85) and isWhitespace(0x3000) and !isWhitespace(0x200b));
}

// Independent oracle: Rust 1.100.0, all char::from_u32 scalars in order.
// For each scalar append is_alphanumeric and is_whitespace (one byte each),
// then to_uppercase as UTF-8 with 0xff as the record separator.
test "all Unicode scalar properties and uppercase mappings agree with Rust" {
    var hash = std.hash.Fnv1a_64.init();
    var buffer: [4]u8 = undefined;
    for (0..0x110000) |index| {
        const cp: u21 = @intCast(index);
        if (cp >= 0xd800 and cp <= 0xdfff) continue;
        hash.update(&.{ @intFromBool(isAlphanumeric(cp)), @intFromBool(isWhitespace(cp)) });
        hash.update(uppercase(cp, &buffer));
        hash.update(&.{0xff});
    }
    try std.testing.expectEqual(@as(u64, 0x364ca7983d7133de), hash.final());
}
