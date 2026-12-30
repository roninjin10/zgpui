//! Native text and offscreen renderer selection. Zig rewrite under Apache-2.0
//! of crates/gpui_platform/src/gpui_platform.rs and the context setup used by
//! crates/gpui_platform/benches/randomized_element_tree.rs at 8033604e6b36.
const std = @import("std");
const os = @import("builtin").os.tag;
const bc = @import("../../bench_context.zig");
const platform = @import("../../platform.zig");
const Factory = @import("../../test_platform.zig").RendererFactory;
const Allocator = std.mem.Allocator;

const native = @import("../../gpui_platform.zig");
pub const Fonts = native.NativeText;
pub const text_available = Fonts != void;

pub fn fonts(a: Allocator, io: std.Io) !Fonts {
    if (text_available) return native.currentTextSystem(a, io);
}

fn renderer(raw: *anyopaque) !?platform.PlatformHeadlessRenderer {
    const a = @as(*Allocator, @ptrCast(@alignCast(raw))).*;
    return native.currentHeadlessRenderer(a);
}

/// The allocator address is borrowed from the running benchmark. No desktop
/// platform or application event loop is created.
pub fn open(a: *Allocator, io: std.Io, text: *Fonts, gpu: bool) !bc.BenchPlatform {
    var factory: ?Factory = if (!gpu) null else switch (os) {
        .macos => try bc.metalRendererFactory(a.*),
        .windows, .linux, .freebsd => .{ .context = a, .create = renderer },
        else => null,
    };
    errdefer if (factory) |*f| f.deinit();
    return bc.benchPlatform(a.*, io, factory, if (text_available) text.platform() else null);
}
