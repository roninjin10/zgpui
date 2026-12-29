//! Test log filtering for crates/gpui/src/test.rs. Zig rewrite under
//! Apache-2.0 of zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const env = @import("runner.zig").env;

/// Root test executables can use this for std_options. Zig chooses its logger
/// at compile time, so importing GPUI never replaces an existing logger.
pub const options: std.Options = .{ .log_level = .debug, .logFn = log };

fn threshold(name: []const u8) ?i8 {
    for ([_][]const u8{ "off", "error", "warn", "info", "debug", "trace" }, 0..) |label, i| {
        if (std.ascii.eqlIgnoreCase(label, name)) return @as(i8, @intCast(i)) - 1;
    }
    return null;
}

/// Match RUST_LOG levels and target prefixes, with the most specific target
/// winning. An empty filter defaults to errors. Zig has no separate trace level.
pub fn enabled(filter: []const u8, scope: []const u8, level: std.log.Level) bool {
    const directives = filter[0 .. std.mem.findScalar(u8, filter, '/') orelse filter.len];
    var items = std.mem.splitScalar(u8, directives, ',');
    var best: usize = 0;
    var limit: i8 = 0;
    var configured = false;
    var matched = false;
    while (items.next()) |item| {
        const entry = std.mem.trim(u8, item, " \t");
        if (entry.len == 0) continue;
        const separator = std.mem.findScalar(u8, entry, '=');
        const global = threshold(entry);
        const target = if (separator) |i| std.mem.trim(u8, entry[0..i], " \t") else if (global != null) "" else entry;
        const value = if (separator) |i| std.mem.trim(u8, entry[i + 1 ..], " \t") else "";
        const n = if (value.len > 0) threshold(value) orelse continue else global orelse 3;
        configured = true;
        if (target.len >= best and std.mem.startsWith(u8, scope, target)) {
            matched = true;
            best = target.len;
            limit = n;
        }
    }
    return (!configured or matched) and @as(i8, @intCast(@backingInt(level))) <= limit;
}

/// Forward enabled records to Zig's stderr logger, using gpui for the default scope.
pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    const target = if (scope == .default) "gpui" else @tagName(scope);
    if (enabled(env("RUST_LOG") orelse "", target, level)) std.log.defaultLog(level, scope, fmt, args);
}

test "property port RUST_LOG levels and targets" {
    const expect = std.testing.expect;
    try expect(enabled("", "gpui", .err));
    try expect(!enabled("", "gpui", .warn));
    try expect(!enabled("off", "gpui", .err));
    try expect(enabled("warn,gpui=debug", "gpui::scheduler", .debug));
    try expect(!enabled("gpui::scheduler=off,gpui=debug", "gpui::scheduler", .err));
    try expect(enabled("gpui::scheduler=info,gpui=off", "gpui::scheduler", .info));
    try expect(!enabled("gpui=trace", "other", .err));
    try expect(enabled("off, gpui", "gpui", .debug));
    try expect(enabled("DEBUG,info", "gpui", .info));
    try expect(!enabled("debug,info", "gpui", .debug));
    log(.debug, .gpui, "GPUI test logger", .{});
}
