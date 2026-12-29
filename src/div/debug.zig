//! Source-location labels for debug builds. A host with its own inspector
//! can override this implementation with paintDivDebugInfo.
const std = @import("std");
const common = @import("../element/common.zig");
const e = @import("../element.zig");
const g = @import("../geometry.zig");
const styles = @import("../style.zig");
const c = @import("../color.zig");
const p = @import("../window_pointer.zig");
const input = @import("../interactive.zig");
const App = @import("../app.zig").App;
const Bounds = g.Bounds(g.Pixels);
const px = g.px;

pub fn paint(comptime W: type, item: anytype, id: ?*const e.GlobalElementId, hit: p.Hitbox, style: *const styles.Style, w: *W, cx: *App) !void {
    if (@import("builtin").mode != .debug) return;
    if (comptime std.meta.hasFn(W, "paintDivDebugInfo"))
        return common.unwrap(w.paintDivDebugInfo(id, hit, style, cx));
    if (comptime !std.meta.hasFn(W, "glyphPaintState") or !std.meta.hasFn(W, "paintQuad") or !std.meta.hasFn(W, "textSystem")) return;
    const path = id orelse return;
    if (!(style.debug or w.interactions.debug_depth != 0) or !hit.isHovered(&w.pointer)) return;

    const label = try std.fmt.allocPrint(cx.allocator, "{f}", .{path.*});
    defer cx.allocator.free(label);
    const size = px(10);
    const patch = styles.TextStyleRefinement{ .line_height = .from(size), .color = c.red(), .background_color = c.white() };
    try common.unwrap(w.pushTextStyle(&patch));
    defer w.popTextStyle();
    const run = w.textStyle().toRun(label.len);
    var line = w.textSystem().shapeLine(label, size, &.{run}, null) catch return;
    defer line.deinit();
    line.paintBackground(hit.bounds.origin, size, .left, null, w) catch return;
    line.paint(hit.bounds.origin, size, .left, null, w) catch return;
    const location = item.source_location orelse return;
    const bounds = Bounds.init(hit.bounds.origin, .init(line.width(), size));
    const kb = w.pointer.keyboard orelse return;
    if (!bounds.contains(w.pointer.mousePosition()) or !w.pointer.modifiers.secondary(kb.hooks.os)) return;

    const Press = struct {
        rect: Bounds,
        source: std.lang.SourceLocation,
        pub fn call(self: *@This(), event: *const input.MouseDownEvent, window: *W, _: *App) void {
            if (!self.rect.contains(event.position)) return;
            window.pointer.stopPropagation();
            std.debug.print("This element was created at {s}:{d}:{d}\n", .{ self.source.file, self.source.line, self.source.column });
        }
    };
    const Modifiers = struct {
        rect: Bounds,
        pub fn call(self: *@This(), event: *const input.ModifiersChangedEvent, window: *W, _: *App) void {
            const keyboard = window.pointer.keyboard orelse return;
            if (!event.modifiers.secondary(keyboard.hooks.os) and self.rect.contains(window.pointer.mousePosition()))
                window.pointer.refresh();
        }
    };
    const Move = struct {
        box: p.Hitbox,
        view: @import("../entity.zig").EntityId,
        pub fn call(self: *@This(), _: *const input.MouseMoveEvent, window: *W, app: *App) void {
            if (!self.box.isHovered(&window.pointer)) app.notify(self.view);
        }
    };
    const events = try item.listeners();
    try events.addMouse(.mouse_down, .capture, null, .inside, Press{ .rect = bounds, .source = location });
    try events.addMouse(.mouse_move, .capture, null, .anywhere, Move{ .box = hit, .view = w.currentView() });
    try events.addKey(.modifiers_changed, .bubble, Modifiers{ .rect = bounds });
    const underline = Bounds.init(bounds.origin.add(.init(.ZERO, px(8))), .init(bounds.size.width, px(1)));
    try common.unwrap(w.paintQuad(@import("../window/paint.zig").outline(underline, c.red(), .solid)));
}
