//! Install this as std_options.logFn on the WASM executable.
const std = @import("std");
const Host = @import("host.zig").Host;
pub fn log(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[" ++ @tagName(level) ++ "] " ++ @tagName(scope) ++ ": " ++ fmt, args) catch "GPUI log message exceeds 2048 bytes";
    (Host{}).send(.log, .{ .flags = @backingInt(level), .text = msg });
}
pub const options: std.Options = .{ .logFn = log };
pub fn initLogging() void {
    // The host installs console and trap routing before calling the WASM entry.
    log(.debug, .gpui, "Browser console connected", .{});
}
pub const panic = std.debug.FullPanic(struct {
    fn crash(msg: []const u8, _: ?usize) noreturn {
        (Host{}).send(.log, .{ .text = msg });
        @trap();
    }
}.crash);
