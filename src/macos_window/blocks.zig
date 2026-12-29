//! Cocoa block lifetimes for the Zig rewrite under Apache-2.0 of
//! gpui_platform_macos/src/window.rs (sheets, Quick Look and file drags).
const n = @import("native.zig");
extern var _NSConcreteStackBlock: [32]?n.Id;

/// AppKit copies a stack block if it escapes. The caller owns the original
/// reference. The first heap copy acquires another, released by dispose.
pub fn Block(comptime T: type, comptime signature: [:0]const u8, comptime invoke_fn: anytype) type {
    return extern struct {
        const Self = @This();
        const Descriptor = extern struct {
            reserved: usize = 0,
            size: usize = @sizeOf(Self),
            copy: *const fn (*Self, *const Self) callconv(.c) void = &copyContext,
            dispose: *const fn (*const Self) callconv(.c) void = &disposeContext,
            signature: [*:0]const u8 = signature,
        };
        const descriptor: Descriptor = .{};
        isa: *const anyopaque = &_NSConcreteStackBlock,
        flags: u32 = (1 << 25) | (1 << 30),
        reserved: u32 = 0,
        invoke: *const anyopaque = @ptrCast(invoke_fn),
        desc: *const Descriptor = &descriptor,
        context: *T,
        fn copyContext(_: *Self, src: *const Self) callconv(.c) void {
            src.context.retain();
        }
        fn disposeContext(block: *const Self) callconv(.c) void {
            block.context.release();
        }
        pub fn get(raw: *const anyopaque) *T {
            const self: *const Self = @ptrCast(@alignCast(raw));
            return self.context;
        }
    };
}
