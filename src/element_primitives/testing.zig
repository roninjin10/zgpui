//! In-process test window for the Zig rewrite of crates/gpui/src/elements
//! (zed-industries/gpui, Apache-2.0).
const std = @import("std");
const g = @import("../geometry.zig");
const text = @import("../text_system.zig");
const Window = @import("../window.zig").Window;
const App = @import("../app.zig").App;

/// Initialize in place. Both the app and the font backend are borrowed.
pub const Fixture = struct {
    app: App,
    fonts: text.NoopTextSystem,
    system: text.TextSystem,
    window: *Window,

    pub fn init(self: *Fixture, viewport: g.Size(g.Pixels), scale: f32) !void {
        const t = std.testing;
        self.app = try App.init(t.allocator, t.io);
        errdefer self.app.deinit();
        self.fonts = .init();
        self.system = try .init(t.allocator, t.io, .init(&self.fonts));
        errdefer self.system.deinit();
        self.window = try .create(&self.app, &self.system, .{ .viewport = viewport, .scale_factor = scale });
    }

    pub fn deinit(self: *Fixture) void {
        self.window.destroy();
        self.system.deinit();
        self.app.deinit();
        self.* = undefined;
    }
};
