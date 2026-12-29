//! Pointer, cursor, drag source and destination. Zig rewrite under
//! Apache-2.0 of zed-industries/gpui gpui_platform_macos/src/window.rs.
const std = @import("std");
const n = @import("native.zig");
const W = @import("../macos_window.zig").MacWindow;
const events = @import("../macos_events.zig");
const input = @import("../interactive.zig");
const text = @import("text.zig");
const Block = @import("blocks.zig").Block;
const Id = n.Id;
const Sel = n.Sel;
const send = n.send;
pub const CursorStyle = @import("../style.zig").CursorStyle;
extern const UTTypeFolder: Id;
extern const UTTypeData: Id;
extern const NSDraggingImageComponentIconKey: Id;

pub fn nativeCursor(style: CursorStyle) Id {
    const name: [:0]const u8 = switch (style) {
        .arrow => "arrowCursor",
        .i_beam => "IBeamCursor",
        .crosshair => "crosshairCursor",
        .closed_hand => "closedHandCursor",
        .open_hand => "openHandCursor",
        .pointing_hand => "pointingHandCursor",
        .resize_left => "resizeLeftCursor",
        .resize_right => "resizeRightCursor",
        .resize_column => "resizeLeftRightCursor",
        .resize_row => "resizeUpDownCursor",
        .resize_up => "resizeUpCursor",
        .resize_down => "resizeDownCursor",
        .resize_left_right => "_windowResizeEastWestCursor",
        .resize_up_down => "_windowResizeNorthSouthCursor",
        .resize_up_left_down_right => "_windowResizeNorthWestSouthEastCursor",
        .resize_up_right_down_left => "_windowResizeNorthEastSouthWestCursor",
        .i_beam_cursor_for_vertical_layout => "IBeamCursorForVerticalLayout",
        .operation_not_allowed => "operationNotAllowedCursor",
        .drag_link => "dragLinkCursor",
        .drag_copy => "dragCopyCursor",
        .contextual_menu => "contextualMenuCursor",
    };
    const c = n.class("NSCursor");
    if (n.responds(c, name)) if (n.get(c, name)) |cursor| return cursor;
    return n.get(c, "arrowCursor").?;
}
fn reset(obj: Id, cmd: Sel) callconv(.c) void {
    n.super(void, obj, n.class("NSView"), cmd, .{});
    const w = W.acquire(obj) orelse return;
    defer w.release();
    if (w.views.setsCursor()) return;
    send(void, obj, "addCursorRect:cursor:", .{ send(n.Rect, obj, "bounds", .{}), nativeCursor(w.cursor_style) });
}
fn cursorUpdate(obj: Id, cmd: Sel, event: Id) callconv(.c) void {
    if (W.live(obj)) |w| {
        if (!w.views.setsCursor() and n.get(n.class("NSCursor"), "currentCursor") == nativeCursor(w.cursor_style)) return;
    }
    n.super(void, obj, n.class("NSView"), cmd, .{event});
}
fn acceptsMouse(obj: Id, _: Sel, _: ?Id) callconv(.c) n.Bool {
    if (W.live(obj)) |w| w.first_mouse = true;
    return n.boolean(true);
}
fn titleRect(obj: Id, _: Sel) callconv(.c) n.Rect {
    const w = W.live(obj) orelse return .{};
    return if (w.app_owns_titlebar_drag) send(n.Rect, obj, "bounds", .{}) else .{};
}
fn handle(obj: Id, _: Sel, event: Id) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    const kind = send(usize, event, "type", .{});
    if (kind == 8 or kind == 9) {
        const hovered = kind == 8;
        if (w.hovered != hovered) {
            w.hovered = hovered;
            w.enqueue(.{ .hover = hovered });
        }
        if (hovered) return;
    }
    if (kind == 1 or kind == 2) w.drag.replaceDown(if (kind == 1) event else null);
    if (w.views.kept) return;
    var value = w.convert(event) orelse return;
    defer value.deinit(w.allocator);
    switch (value) {
        .mouse_down, .mouse_move, .mouse_up, .mouse_pressure, .mouse_exited, .scroll, .pinch => w.cursor_visible.store(true, .monotonic),
        else => {},
    }
    events.normalizeClick(&value, &w.first_mouse);
    switch (value) {
        .mouse_down => text.click(w, event),
        .mouse_move => |move| if (move.pressed_button != null and !w.drag.external) {
            w.drag.generation +%= 1;
            w.later(.{ .drag = .{ .generation = w.drag.generation, .move = move } }, .fromMilliseconds(16));
        },
        .mouse_up => w.drag.generation +%= 1,
        else => {},
    }
    _ = w.pass(value);
}

pub fn pressed(button: ?input.MouseButton, mask: usize) bool {
    const index: u6 = switch (button orelse return false) {
        .left => 0,
        .right => 1,
        .middle => 2,
        .navigate => |direction| if (direction == .back) @as(u6, 3) else 4,
    };
    return mask & (@as(usize, 1) << index) != 0;
}
pub const Synthetic = struct {
    generation: usize,
    move: input.MouseMoveEvent,
    pub fn run(self: Synthetic, w: *W) void {
        if (self.generation != w.drag.generation or w.drag.external) return;
        if (!pressed(self.move.pressed_button, send(usize, n.class("NSEvent"), "pressedMouseButtons", .{}))) {
            w.drag.generation +%= 1;
            return;
        }
        _ = w.pass(.{ .mouse_move = self.move });
        if (!w.closed and self.generation == w.drag.generation) w.later(.{ .drag = self }, .fromMilliseconds(16));
    }
};
pub const Drag = struct {
    down: ?Id = null,
    external: bool = false,
    generation: usize = 0,
    pub fn replaceDown(self: *Drag, event: ?Id) void {
        const old = self.down;
        self.down = if (event) |e| n.retain(e) else null;
        if (old) |e| n.release(e);
    }
    pub fn deliver(self: *Drag, w: *W, event: input.FileDropEvent) bool {
        if (!w.ready("input")) return false;
        _ = w.dispatch(.{ .file_drop = event });
        switch (event) {
            .entered => self.external = true,
            .exited, .ended => self.external = false,
            else => {},
        }
        return true;
    }
    pub fn start(self: *Drag, w: *W, payload: input.ExternalDragPayload) !bool {
        if (w.closed or payload.files.entries().len == 0) return false;
        const down = n.retain(self.down orelse return false);
        defer n.release(down);
        const pool = n.pool.init();
        defer pool.deinit();
        const list = n.get(n.class("NSMutableArray"), "array").?;
        const point = send(n.Point, down, "locationInWindow", .{});
        const frame = n.Rect{ .origin = .{ .x = point.x - 16, .y = point.y - 16 }, .size = .{ .width = 32, .height = 32 } };
        for (payload.files.entries()) |entry| {
            if (std.mem.findScalar(u8, entry.path, 0) != null) continue;
            const bytes = try w.allocator.dupeSentinel(u8, entry.path, 0);
            defer w.allocator.free(bytes);
            const url = send(?Id, n.class("NSURL"), "fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:", .{
                bytes.ptr,
                n.boolean(entry.is_directory),
                n.nil,
            }) orelse continue;
            const item = send(?Id, n.alloc("NSDraggingItem"), "initWithPasteboardWriter:", .{url}) orelse continue;
            defer n.release(item);
            const ext = std.Io.Dir.path.extension(entry.path);
            // Defer LaunchServices type lookup as well as icon lookup. The
            // provider may outlive both the payload and its source window.
            const key = if (entry.is_directory) UTTypeFolder else if (ext.len > 1 and std.unicode.utf8ValidateSlice(ext))
                try n.ns(ext[1..])
            else
                UTTypeData;
            const provider = IconBlock{ .context = @ptrCast(key) };
            send(void, item, "setDraggingFrame:", .{frame});
            send(void, item, "setImageComponentsProvider:", .{&provider});
            send(void, list, "addObject:", .{item});
        }
        if (n.count(list) == 0) return false;
        const session = send(?Id, w.view, "beginDraggingSessionWithItems:event:source:", .{ list, down, w.window });
        if (session != null) self.generation +%= 1;
        return session != null;
    }
};
const IconType = opaque {
    pub fn retain(self: *IconType) void {
        _ = n.retain(self);
    }
    pub fn release(self: *IconType) void {
        n.release(self);
    }
};
const IconBlock = Block(IconType, "@8@?0", &iconComponents);
fn iconComponents(raw: *const anyopaque) callconv(.c) Id {
    const workspace = n.get(n.class("NSWorkspace"), "sharedWorkspace").?;
    const key: Id = IconBlock.get(raw);
    const content = if (n.is(key, "NSString"))
        send(?Id, n.class("UTType"), "typeWithFilenameExtension:", .{key}) orelse UTTypeData
    else
        key;
    const icon = send(Id, workspace, "iconForContentType:", .{content});
    const component = send(Id, n.class("NSDraggingImageComponent"), "draggingImageComponentWithKey:", .{NSDraggingImageComponentIconKey});
    send(void, component, "setContents:", .{icon});
    send(void, component, "setFrame:", .{n.Rect{ .size = .{ .width = 32, .height = 32 } }});
    return n.arrayOf(component);
}
fn position(w: *W, info: Id) @import("../macos_window.zig").Point {
    return n.mousePoint(send(n.Point, info, "draggingLocation", .{}), w.contentSize().height);
}
fn enter(w: *W, info: Id) !bool {
    const board = n.get(info, "draggingPasteboard") orelse return false;
    const list = send(?Id, board, "propertyListForType:", .{n.NSFilenamesPboardType}) orelse return false;
    if (!n.is(list, "NSArray")) return false;
    const names = try w.allocator.alloc([]const u8, n.count(list));
    defer w.allocator.free(names);
    for (names, 0..) |*name, i| {
        const file = n.item(list, i);
        if (!n.is(file, "NSString")) return false;
        name.* = n.bytes(file);
    }
    return w.drag.deliver(w, .{ .entered = .{ .position = position(w, info), .paths = .init(names) } });
}
fn update(obj: Id, cmd: Sel, info: Id) callconv(.c) usize {
    const w = W.acquire(obj) orelse return 0;
    defer w.release();
    const source = n.get(info, "draggingSource") == obj;
    const accepted = if (cmd == n.sel("draggingEntered:")) enter(w, info) catch |err| {
        w.report(err);
        return 0;
    } else w.drag.deliver(w, .{ .pending = .{ .position = position(w, info) } });
    if (!accepted) return 0;
    return if (source) 16 else 1;
}
fn submit(obj: Id, _: Sel, info: Id) callconv(.c) n.Bool {
    const w = W.acquire(obj) orelse return n.boolean(false);
    defer w.release();
    return n.boolean(w.drag.deliver(w, .{ .submit = .{ .position = position(w, info) } }));
}
fn exit(obj: Id, _: Sel, _: ?Id) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    _ = w.drag.deliver(w, .exited);
}
fn sourceMask(_: Id, _: Sel, _: Id, context: isize) callconv(.c) usize {
    return if (context == 0) 1 else 17;
}
fn ended(obj: Id, _: Sel, _: Id, _: n.Point, _: usize) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    w.drag.generation +%= 1;
    w.drag.replaceDown(null);
    _ = w.drag.deliver(w, .ended);
}
pub fn addWindowMethods(c: Id) !void {
    try n.protocol(c, "NSDraggingSource");
    try n.add(c, "draggingEntered:", &update, "Q@:@");
    try n.add(c, "draggingUpdated:", &update, "Q@:@");
    try n.add(c, "draggingExited:", &exit, "v@:@");
    try n.add(c, "performDragOperation:", &submit, n.b ++ "@:@");
    try n.add(c, "concludeDragOperation:", &exit, "v@:@");
    try n.add(c, "draggingSession:sourceOperationMaskForDraggingContext:", &sourceMask, "Q@:@q");
    try n.add(c, "draggingSession:endedAtPoint:operation:", &ended, "v@:@" ++ n.point_encoding ++ "Q");
}
pub fn addViewMethods(c: Id) !void {
    for ([_][:0]const u8{
        "mouseDown:",
        "mouseUp:",
        "rightMouseDown:",
        "rightMouseUp:",
        "otherMouseDown:",
        "otherMouseUp:",
        "mouseMoved:",
        "pressureChangeWithEvent:",
        "mouseEntered:",
        "mouseExited:",
        "magnifyWithEvent:",
        "mouseDragged:",
        "rightMouseDragged:",
        "otherMouseDragged:",
        "scrollWheel:",
        "swipeWithEvent:",
        "flagsChanged:",
    }) |selector|
        try n.add(c, selector, &handle, "v@:@");
    try n.add(c, "resetCursorRects", &reset, "v@:");
    try n.add(c, "cursorUpdate:", &cursorUpdate, "v@:@");
    try n.add(c, "acceptsFirstMouse:", &acceptsMouse, n.b ++ "@:@");
    try n.add(c, "_opaqueRectForWindowMoveWhenInTitlebar", &titleRect, n.rect_encoding ++ "@:");
}
