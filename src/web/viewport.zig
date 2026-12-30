//! One visual viewport and CSS safe-area sample per frame. No DOM reads
//! from geometry getters, even on pinch zoom or during keyboard animation.
const std = @import("std");
const p = @import("../platform.zig");
const g = @import("../geometry.zig");
const h = @import("host.zig");
const px = g.px;
pub const Snapshot = extern struct {
    left: f32 = 0,
    top: f32 = 0,
    width: f32 = 800,
    height: f32 = 600,
    dpr: f32 = 1,
    visual_left: f32 = 0,
    visual_top: f32 = 0,
    visual_w: f32 = 800,
    visual_h: f32 = 600,
    layout_w: f32 = 800,
    layout_h: f32 = 600,
    safe_top: f32 = 0,
    safe_right: f32 = 0,
    safe_bottom: f32 = 0,
    safe_left: f32 = 0,
    physical_w: f32 = 800,
    physical_h: f32 = 600,
    screen_w: f32 = 1920,
    screen_h: f32 = 1080,
    inner_w: f32 = 800,
    inner_h: f32 = 600,
    flags: u32 = 1,
    pub fn get(host: h.Host) Snapshot {
        var sample = Snapshot{};
        host.send(.snapshot, .{ .out = std.mem.asBytes(&sample) });
        return sample;
    }
    pub fn physical(s: Snapshot) p.DeviceSize {
        return .init(.from(@max(1, s.physical_w)), .from(@max(1, s.physical_h)));
    }
    pub fn presentable(s: Snapshot) bool {
        return s.physical_w > 0 and s.physical_h > 0;
    }
    /// ResizeObserver's device-pixel content box is authoritative. If it is
    /// unavailable, retain CSS precision until a device limit is reached.
    pub fn constrain(s: *Snapshot, limit: f32) void {
        if (!(s.dpr > 0) or !std.math.isFinite(s.dpr)) s.dpr = 1;
        if (!s.presentable()) {
            s.width = 0;
            s.height = 0;
            s.physical_w = 0;
            s.physical_h = 0;
            return;
        }
        const clamped = s.physical_w > limit or s.physical_h > limit;
        if (clamped or s.flags & 32 != 0) {
            s.physical_w = @min(s.physical_w, limit);
            s.physical_h = @min(s.physical_h, limit);
            s.width = s.physical_w / s.dpr;
            s.height = s.physical_h / s.dpr;
        }
    }
    pub fn size(s: Snapshot) p.Size {
        return .init(px(s.width), px(s.height));
    }
};
pub const WebViewport = struct {
    sample: Snapshot = .{},
    max_dimension: f32 = 16384,
    visible: p.Bounds = .{},
    insets: p.types.WindowInsets = .{},
    held: ?struct { width: f32, height: f32, deadline: ?f64 = null } = null,
    pub fn hold(self: *WebViewport, host: h.Host) void {
        if (self.held) |*held| {
            if (held.deadline == null or host.call(.now, .{}) < held.deadline.?) {
                held.deadline = null;
                return;
            }
            self.restore(host);
        }
        const sample = Snapshot.get(host);
        host.send(.hold_height, .{ .h = sample.height });
        self.held = .{ .width = sample.layout_w, .height = sample.layout_h };
    }
    pub fn release(self: *WebViewport, host: h.Host) void {
        if (self.held) |*held| {
            held.deadline = host.call(.now, .{}) + 1000;
            host.send(.restore_height, .{ .flags = 1 });
        }
    }
    pub fn restore(self: *WebViewport, host: h.Host) void {
        self.held = null;
        host.send(.restore_height, .{});
    }
    pub fn update(self: *WebViewport, host: h.Host) bool {
        var s = Snapshot.get(host);
        if (self.held) |held| {
            if (s.layout_w != held.width or s.layout_h > held.height) {
                self.restore(host);
                if (held.deadline == null) self.hold(host);
                s = Snapshot.get(host);
            } else if (held.deadline != null and (s.layout_h >= held.height or host.call(.now, .{}) >= held.deadline.?)) {
                self.restore(host);
                s = Snapshot.get(host);
            } else s.layout_h = held.height;
        }
        return self.apply(s);
    }
    pub fn apply(self: *WebViewport, s: Snapshot) bool {
        const x = std.math.clamp(s.visual_left - s.left, 0, s.width);
        const y = std.math.clamp(s.visual_top - s.top, 0, s.height);
        const right = std.math.clamp(s.visual_left + s.visual_w - s.left, x, s.width);
        const bottom = std.math.clamp(s.visual_top + s.visual_h - s.top, y, s.height);
        const visible = p.Bounds.init(.init(px(x), px(y)), .init(px(right - x), px(bottom - y)));
        const insets = p.types.WindowInsets{ .safe_area = .{
            .top = px(@max(0, s.safe_top - s.top)),
            .left = px(@max(0, s.safe_left - s.left)),
            .bottom = px(@max(0, s.top + s.height - s.layout_h + s.safe_bottom)),
            .right = px(@max(0, s.left + s.width - s.layout_w + s.safe_right)),
        } };
        const changed = !std.meta.eql(visible, self.visible) or !insets.eql(self.insets);
        self.sample = s;
        self.sample.constrain(self.max_dimension);
        self.visible = visible;
        self.insets = insets;
        return changed;
    }
};
test "web: visual viewport clips in CSS coordinates independently of DPR" {
    var vp = WebViewport{};
    const s = Snapshot{ .left = 10, .top = 4, .width = 240, .height = 300, .visual_left = 20, .visual_top = 0, .visual_w = 500, .visual_h = 100, .layout_w = 250, .layout_h = 304, .dpr = 2, .safe_left = 8, .safe_right = 2, .safe_top = 18, .safe_bottom = 3 };
    try std.testing.expect(vp.apply(s));
    try std.testing.expectEqual(p.Bounds.init(.init(px(10), px(0)), .init(px(230), px(96))), vp.visible);
    try std.testing.expectEqual(14, vp.insets.safe_area.top.value);
    try std.testing.expect(!vp.apply(s));
}

test "web: observer physical pixels, CSS fallback, capped textures and hidden canvases" {
    const t = std.testing;
    var css = Snapshot{ .width = 301.25, .height = 200, .dpr = 2, .physical_w = 603, .physical_h = 400 };
    css.constrain(8192);
    try t.expectEqual(301.25, css.width);
    css.flags |= 32;
    css.constrain(8192);
    try t.expectEqual(301.5, css.width);
    css.flags &= ~@as(u32, 32);
    css.physical_h = 8000;
    css.constrain(4096);
    try t.expectEqual(2048, css.height);
    try t.expectEqual(4096, css.physical().height.value);
    css.physical_w = 0;
    css.constrain(4096);
    try t.expectEqual(p.Size{}, css.size());
    try t.expect(!css.presentable());
}
