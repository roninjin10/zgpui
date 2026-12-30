//! Frame routing for sprite paints. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs (Frame) and window/frame_records.rs in
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const scene = @import("../scene.zig");
const atlas = @import("../atlas.zig");

/// A glyph has no transform or owned resources. Keep the payload small
/// across the erased journal call and expand it in the destination slot.
pub const Glyph = struct {
    bounds: @FieldType(scene.MonochromeSprite, "bounds"),
    content_mask: @FieldType(scene.MonochromeSprite, "content_mask"),
    color: @FieldType(scene.MonochromeSprite, "color"),
    tile: atlas.AtlasTile,
    subpixel: bool,

    pub inline fn primitive(self: *const Glyph) scene.Primitive {
        if (self.subpixel) return .{ .subpixel_sprite = .{
            .bounds = self.bounds,
            .content_mask = self.content_mask,
            .color = self.color,
            .tile = self.tile,
        } };
        return .{ .monochrome_sprite = .{
            .bounds = self.bounds,
            .content_mask = self.content_mask,
            .color = self.color,
            .tile = self.tile,
        } };
    }
};

/// Optional borrowed bridge to the window's frame journal. Image keys are
/// recorded at all depths. Root primitives and layers go directly to Scene.
/// insertPrimitive borrows its argument, so the journal must clone retained
/// resources just as Scene does. Every mutation is fallible.
pub const FrameRecords = struct {
    ptr: *anyopaque,
    at_root: *const fn (*anyopaque) bool,
    record: *const fn (*anyopaque, Operation) anyerror!void,
    record_glyph: ?*const fn (*anyopaque, *const Glyph) anyerror!void = null,
    image: *const fn (*anyopaque, atlas.ImageTileKey) anyerror!void,

    /// The built-in adapter can record a span directly. Keep a pointer to
    /// the records object, never to a movable record or layer.
    native_records: ?*Native = null,

    const Operation = scene.PaintOperation(void);
    const Native = @import("../frame_records.zig").FrameRecords(@import("../window.zig").Window.Payloads);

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
            fn glyph(ptr: *anyopaque, value: *const Glyph) anyerror!void {
                try cast(ptr).insertGlyph(value);
            }
        };
        return .{
            .ptr = records,
            .at_root = Adapter.root,
            .record = Adapter.paint,
            .image = Adapter.push,
            .record_glyph = if (@hasDecl(@TypeOf(records.*), "insertGlyph")) Adapter.glyph else null,
            .native_records = if (@TypeOf(records) == *Native) records else null,
        };
    }

    pub fn isAtRoot(self: FrameRecords) bool {
        return self.at_root(self.ptr);
    }

    pub fn paint(self: FrameRecords, op: Operation) !void {
        try self.record(self.ptr, op);
    }

    pub fn paintGlyph(self: FrameRecords, value: *const Glyph) !void {
        if (self.record_glyph) |record| return record(self.ptr, value);
        try self.paint(.{ .primitive = value.primitive() });
    }

    pub fn pushPaintedImage(self: FrameRecords, key: atlas.ImageTileKey) !void {
        try self.image(self.ptr, key);
    }
};
