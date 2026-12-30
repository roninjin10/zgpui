const std = @import("std");

/// Use the complete catalog label before any measurement suffix is added.
pub fn matches(label: []const u8, filter: []const u8, exact: bool) bool {
    return if (exact) std.mem.eql(u8, label, filter) else std.mem.indexOf(u8, label, filter) != null;
}
