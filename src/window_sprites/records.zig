//! Frame routing for sprite paints. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs (Frame) and window/frame_records.rs in
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const scene = @import("../scene.zig");
const atlas = @import("../atlas.zig");

/// Optional borrowed bridge to the window's frame journal. Image keys are
/// recorded at all depths. Root primitives and layers go directly to Scene.
/// insertPrimitive borrows its argument, so the journal must clone retained
/// resources just as Scene does. Every mutation is fallible.
pub const FrameRecords = struct {
    ptr: *anyopaque,
    at_root: *const fn (*anyopaque) bool,
    record: *const fn (*anyopaque, Operation) anyerror!void,
    image: *const fn (*anyopaque, atlas.ImageTileKey) anyerror!void,

    const Operation = scene.PaintOperation(void);

    pub fn init(records: anytype) FrameRecords {
        const Adapter = struct {
            fn cast(ptr: *anyopaque) @TypeOf(records) {
                return @ptrCast(@alignCast(ptr));
            }
            fn root(ptr: *anyopaque) bool {
                return cast(ptr).isAtRoot();
            }
            fn paint(ptr: *anyopaque, op: Operation) anyerror!void {
                const target = cast(ptr);
                switch (op) {
                    .start_layer => try target.pushLayer(),
                    .end_layer => try target.popLayer(),
                    .primitive => |primitive| try target.insertPrimitive(primitive),
                    .animated_sprite => |item| try target.insertAnimatedSprite(item.sprite, item.animation),
                    .child, .flat_layer => unreachable,
                }
            }
            fn push(ptr: *anyopaque, key: atlas.ImageTileKey) anyerror!void {
                try cast(ptr).pushPaintedImage(key);
            }
        };
        return .{ .ptr = records, .at_root = Adapter.root, .record = Adapter.paint, .image = Adapter.push };
    }

    pub fn isAtRoot(self: FrameRecords) bool {
        return self.at_root(self.ptr);
    }

    pub fn paint(self: FrameRecords, op: Operation) !void {
        try self.record(self.ptr, op);
    }

    pub fn pushPaintedImage(self: FrameRecords, key: atlas.ImageTileKey) !void {
        try self.image(self.ptr, key);
    }
};
