//! Apache-2.0 Zig rewrite of crates/gpui_platform_ios/src/ios/display.rs.
//! Screen handles retain UIScreen, including external screens before a scene
//! connects. The platform lends its list until the next topology change.
const std = @import("std");
const p = @import("../platform.zig");
const n = @import("native.zig");
const send = n.send;
const Id = n.Id;
const Allocator = std.mem.Allocator;

pub fn main() ?Id {
    return n.get(n.class("UIScreen"), "mainScreen");
}

pub fn scale(screen: Id) f32 {
    return @floatCast(send(f64, screen, "scale", .{}));
}

pub fn maximumRate(screen: Id) f32 {
    return @floatFromInt(send(isize, screen, "maximumFramesPerSecond", .{}));
}

pub fn screenId(screen: Id) p.types.DisplayId {
    return .init(@intFromPtr(screen));
}

fn component(value: f64) u32 {
    return @intFromFloat(@min(@max(value, 0), std.math.maxInt(u32)));
}

/// RFC 4122 v5, OID namespace. GPUI deliberately derives this from native
/// scale and point dimensions rather than the transient UIScreen address.
fn screenUuid(size: n.Size, native_scale: f32) [16]u8 {
    const namespace = [_]u8{ 0x6b, 0xa7, 0xb8, 0x12, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8 };
    var buf: [48]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "ios-screen-{d}-{d}-{d}", .{ component(size.width), component(size.height), component(native_scale * 100) }) catch unreachable;
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(&namespace);
    sha.update(name);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    digest[6] = digest[6] & 0x0f | 0x50;
    digest[8] = digest[8] & 0x3f | 0x80;
    return digest[0..16].*;
}

/// A retained UIScreen exposing point bounds, native identity and refresh rate.
pub const IosDisplay = struct {
    screen: Id,

    pub fn init(a: Allocator, screen: Id) !p.PlatformDisplay {
        const value = IosDisplay{ .screen = n.retain(screen) };
        errdefer n.release(value.screen);
        return p.PlatformDisplay.initOwned(a, value);
    }
    pub fn deinit(self: *IosDisplay) void {
        n.release(self.screen);
    }
    pub fn id(self: IosDisplay) p.types.DisplayId {
        return screenId(self.screen);
    }
    pub fn uuid(self: IosDisplay) ![16]u8 {
        return screenUuid(send(n.Rect, self.screen, "bounds", .{}).size, @floatCast(send(f64, self.screen, "nativeScale", .{})));
    }
    pub fn bounds(self: IosDisplay) p.Bounds {
        return .{ .size = send(n.Rect, self.screen, "bounds", .{}).logical().size };
    }
    pub fn refreshInterval(self: IosDisplay) ?std.Io.Duration {
        return p.types.refreshIntervalFromHz(maximumRate(self.screen));
    }
};

/// Refresh atomically. A failed enumeration leaves the previous list usable.
pub const Screens = struct {
    items: []p.PlatformDisplay = &.{},
    primary: ?p.PlatformDisplay = null,

    pub fn deinit(self: *Screens, a: Allocator) void {
        for (self.items) |*screen| screen.deinit();
        a.free(self.items);
        if (self.primary) |*screen| screen.deinit();
        self.* = .{};
    }
    pub fn primaryDisplay(self: *Screens, a: Allocator) !?p.PlatformDisplay {
        const screen = main() orelse return null;
        if (self.primary) |cached| if (cached.id() == screenId(screen)) return cached;
        const fresh = try IosDisplay.init(a, screen);
        if (self.primary) |*old| old.deinit();
        self.primary = fresh;
        return fresh;
    }
    pub fn refresh(self: *Screens, a: Allocator) !void {
        const screens = n.get(n.class("UIScreen"), "screens") orelse return error.NoDisplays;
        const count = send(usize, screens, "count", .{});
        if (self.items.len == count) {
            for (self.items, 0..) |old, i| {
                const screen = send(?Id, screens, "objectAtIndex:", .{i}) orelse return error.NoDisplay;
                if (old.id() != screenId(screen)) break;
            } else return;
        }
        const items = try a.alloc(p.PlatformDisplay, count);
        errdefer a.free(items);
        var initialized: usize = 0;
        errdefer for (items[0..initialized]) |*screen| screen.deinit();
        for (items, 0..) |*out, i| {
            const screen = send(?Id, screens, "objectAtIndex:", .{i}) orelse return error.NoDisplay;
            out.* = try IosDisplay.init(a, screen);
            initialized += 1;
        }
        for (self.items) |*old| old.deinit();
        a.free(self.items);
        self.items = items;
    }
};

test "ios.display v5 OID fixture uses truncated point dimensions and hundredths" {
    const id = screenUuid(.{ .width = 390.5, .height = 844.25 }, 3);
    try std.testing.expectEqualStrings("5dcda41bf6b251db8a29f5546702859b", &std.fmt.bytesToHex(id, .lower));
    try std.testing.expect(!std.mem.eql(u8, &id, &screenUuid(.{ .width = 390, .height = 844 }, 2)));
}
