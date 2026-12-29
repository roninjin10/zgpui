//! Structural scene oracle. Zig rewrite under Apache-2.0 of the tests in
//! crates/gpui/src/randomized_element_tree.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const scene = @import("../scene.zig");
const W = @import("../window.zig").Window;
const g = @import("../geometry.zig");
const Frame = @import("../frame_records.zig").FrameOracleSnapshot;
const Rect = g.Bounds(g.ScaledPixels);
const Mask = scene.ContentMask(g.ScaledPixels);
const Matrix = @import("../transformation.zig").TransformationMatrix;
const Hsla = @import("../color.zig").Hsla;
const Sprite = union(enum) {
    monochrome: struct { order: u32, bounds: Rect, mask: Mask, color: Hsla, matrix: Matrix, animation: scene.SpriteAnimationId },
    subpixel: struct { order: u32, bounds: Rect, mask: Mask, color: Hsla, matrix: Matrix },
    polychrome: struct { order: u32, bounds: Rect, mask: Mask, gray: scene.PaddedBool32, opacity: f32, radii: g.Corners(g.ScaledPixels) },
};
const Box = struct { bounds: g.Bounds(g.Pixels), mask: scene.ContentMask(g.Pixels), behavior: W.HitboxBehavior };

/// Capture output independent of frame slots, hitbox IDs and atlas placement.
/// Path uploads are immutable and retained by reference until deinit.
pub const SceneSnapshot = struct {
    frame: Frame,
    counts: scene.PrimitiveCounts,
    quads: []const scene.Quad,
    shadows: []const scene.Shadow,
    underlines: []const scene.Underline,
    paths: []scene.PaintedPath,
    sprites: []const Sprite,
    element_ids: []const u64,
    hitboxes: []const Box,

    pub fn capture(w: *W) !SceneSnapshot {
        const src = w.scene();
        const counts = src.primitiveCounts();
        if (counts.native_views != 0 or counts.surfaces != 0) return error.UnexpectedScenePrimitive;
        var frame = try w.rendered_frame.oracleSnapshot();
        errdefer frame.deinit();
        const a = frame.tree.arena.allocator();
        var keys = w.element_states.entries.keyIterator();
        var ids: std.ArrayList(u64) = .empty;
        while (keys.next()) |key| {
            const path = key.path.ids;
            if (path.len == 0) continue;
            const last = path[path.len - 1];
            if (last == .named_integer and std.mem.eql(u8, last.named_integer.name, "randomized-element"))
                try ids.append(a, last.named_integer.integer & 0xffff_ffff);
        }
        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));
        var unique: usize = 0;
        for (ids.items) |id| {
            if (unique != 0 and ids.items[unique - 1] == id) continue;
            ids.items[unique] = id;
            unique += 1;
        }
        // Window binds a PointerRecord to Frame. Div registers directly on
        // that record, including the ranges replayed from cached children.
        const raw = &w.pointer.frame;
        const boxes = try a.alloc(Box, raw.hitboxes.items.len);
        var indices: std.AutoHashMapUnmanaged(scene.HitboxId, usize) = .empty;
        for (boxes, raw.hitboxes.items, 0..) |*box, item, i| {
            box.* = .{ .bounds = item.bounds, .mask = item.content_mask, .behavior = item.behavior };
            try indices.put(a, item.id, i);
        }
        const cursors = try a.alloc(std.meta.Child(@TypeOf(frame.cursor_styles)), raw.cursors.items.len);
        for (cursors, raw.cursors.items) |*dst, request| dst.* = .{
            .style = request.style,
            .hitbox = if (request.hitbox_id) |id| indices.get(id) orelse return error.MissingHitbox else null,
        };
        frame.cursor_styles = cursors;
        frame.mouse_listeners = raw.mark().listeners;
        const tips = try a.alloc(bool, raw.mark().tooltips);
        @memset(tips, true);
        frame.tooltips = tips;
        var sprites: std.ArrayList(Sprite) = .empty;
        try sprites.ensureTotalCapacity(a, counts.monochrome_sprites + counts.subpixel_sprites + counts.polychrome_sprites);
        for (src.monochrome_sprites.items) |v| sprites.appendAssumeCapacity(.{ .monochrome = .{ .order = v.order, .bounds = v.bounds, .mask = v.content_mask, .color = v.color, .matrix = v.transformation, .animation = v.animation } });
        for (src.subpixel_sprites.items) |v| sprites.appendAssumeCapacity(.{ .subpixel = .{ .order = v.order, .bounds = v.bounds, .mask = v.content_mask, .color = v.color, .matrix = v.transformation } });
        for (src.polychrome_sprites.items) |v| sprites.appendAssumeCapacity(.{ .polychrome = .{ .order = v.order, .bounds = v.bounds, .mask = v.content_mask, .gray = v.grayscale, .opacity = v.opacity, .radii = v.corner_radii } });
        const quads = try a.dupe(scene.Quad, src.quads.items);
        const shadows = try a.dupe(scene.Shadow, src.shadows.items);
        const underlines = try a.dupe(scene.Underline, src.underlines.items);
        const paths = try a.alloc(scene.PaintedPath, counts.paths);
        for (paths, src.paths.items) |*p, v| p.* = v.clone();
        return .{ .frame = frame, .counts = counts, .quads = quads, .shadows = shadows, .underlines = underlines, .paths = paths, .sprites = sprites.items, .hitboxes = boxes, .element_ids = ids.items[0..unique] };
    }
    pub fn deinit(self: *SceneSnapshot) void {
        for (self.paths) |*p| p.deinit();
        self.frame.deinit();
        self.* = undefined;
    }
    fn samePath(a: scene.PaintedPath, b: scene.PaintedPath) bool {
        if (a.order != b.order or !std.meta.eql(a.bounds, b.bounds) or !std.meta.eql(a.paint, b.paint)) return false;
        const x = &a.shared.tiles;
        const y = &b.shared.tiles;
        return firstDiff(x.tiles(), y.tiles()) == null and firstDiff(x.curves(), y.curves()) == null;
    }
    fn firstDiff(a: anytype, b: anytype) ?usize {
        const len = @min(a.len, b.len);
        for (a[0..len], b[0..len], 0..) |x, y, i| {
            const same = if (@TypeOf(x) == scene.PaintedPath) samePath(x, y) else if (@TypeOf(x) == @import("../key_dispatch/snapshot.zig").DispatchSnapshot) x.eql(y) else std.meta.eql(x, y);
            if (!same) return i;
        }
        return if (a.len == b.len) null else len;
    }
    pub fn eql(self: *const SceneSnapshot, other: *const SceneSnapshot) bool {
        if (!std.meta.eql(self.counts, other.counts) or !self.frame.eql(&other.frame)) return false;
        inline for (.{ "quads", "shadows", "underlines", "paths", "sprites", "hitboxes", "element_ids" }) |field| {
            if (firstDiff(@field(self, field), @field(other, field)) != null) return false;
        }
        return true;
    }
    /// Print a first differing index per lane, including length differences.
    pub fn diagnose(self: *const SceneSnapshot, other: *const SceneSnapshot) void {
        std.debug.print("primitive counts {any} vs {any}\nfocus {?} vs {?}, listeners {d} vs {d}\n", .{ self.counts, other.counts, self.frame.focus_index, other.frame.focus_index, self.frame.mouse_listeners, other.frame.mouse_listeners });
        inline for (.{ "quads", "shadows", "underlines", "paths", "sprites", "hitboxes", "element_ids" }) |field| report(field, @field(self, field), @field(other, field));
        report("dispatch", self.frame.tree.items, other.frame.tree.items);
        inline for (.{ "tabs", "cursor_styles", "tooltips", "input_handlers", "images" }) |field| report(field, @field(self.frame, field), @field(other.frame, field));
    }
    fn report(name: []const u8, left: anytype, right: anytype) void {
        if (firstDiff(left, right)) |i| std.debug.print("{s} first difference at {d} (lengths {d}, {d})\n", .{ name, i, left.len, right.len });
    }
};
