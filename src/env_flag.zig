const std = @import("std");

pub fn enabled(value: ?[]const u8) bool {
    const text = value orelse return false;
    return text.len != 0 and !std.mem.eql(u8, text, "0") and !std.ascii.eqlIgnoreCase(text, "false");
}

test "GPUI environment flags" {
    try std.testing.expect(!enabled(null));
    for ([_][]const u8{ "", "0", "false", "FaLsE" }) |s| try std.testing.expect(!enabled(s));
    for ([_][]const u8{ "1", "true", "yes", "2" }) |s| try std.testing.expect(enabled(s));
}
