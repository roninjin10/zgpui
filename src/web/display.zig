const p = @import("../platform.zig");
const h = @import("host.zig");
const g = @import("../geometry.zig");
const Snapshot = @import("viewport.zig").Snapshot;
pub const WebDisplay = struct {
    host: h.Host,
    identity: [16]u8,
    pub fn init(host: h.Host) WebDisplay {
        var result = WebDisplay{ .host = host, .identity = @splat(0) };
        host.send(.random, .{ .out = &result.identity });
        result.identity[6] = (result.identity[6] & 15) | 64;
        result.identity[8] = (result.identity[8] & 63) | 128;
        return result;
    }
    pub fn id(_: WebDisplay) p.types.DisplayId {
        return .init(1);
    }
    pub fn uuid(self: WebDisplay) ![16]u8 {
        return self.identity;
    }
    pub fn refreshInterval(_: WebDisplay) ?@import("std").Io.Duration {
        return null;
    }
    pub fn bounds(self: WebDisplay) p.Bounds {
        const s = Snapshot.get(self.host);
        return .init(.{}, .init(g.px(s.screen_w), g.px(s.screen_h)));
    }
    pub fn visibleBounds(self: WebDisplay) p.Bounds {
        const s = Snapshot.get(self.host);
        return .init(.{}, .init(g.px(s.inner_w), g.px(s.inner_h)));
    }
    pub fn defaultBounds(self: WebDisplay) p.Bounds {
        const area = self.visibleBounds();
        return .centeredAt(area.center(), area.size.mul(0.75));
    }
};
