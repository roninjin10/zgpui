//! Window chrome, fullscreen, preferences, tabs and state restoration.
//! Zig rewrite under Apache-2.0 of gpui_platform_macos/src/window.rs.
const std = @import("std");
const n = @import("native.zig");
const root = @import("../macos_window.zig");
const W = root.MacWindow;
const p = @import("../platform_types.zig");
const views = @import("native_views.zig");
const Id = n.Id;
const Sel = n.Sel;
const send = n.send;
const Allocator = std.mem.Allocator;
const Frames = [4]n.Rect;

const Lights = struct {
    objects: [4]Id,
    fn init(w: *W) ?Lights {
        var result: Lights = undefined;
        for (0..3) |i| result.objects[i] = send(?Id, w.window, "standardWindowButton:", .{i}) orelse return null;
        result.objects[3] = n.get(n.get(result.objects[0], "superview"), "superview") orelse return null;
        return result;
    }
    fn capture(self: Lights) Frames {
        var frames: Frames = undefined;
        for (self.objects, 0..) |obj, i| frames[i] = n.frame(obj);
        return frames;
    }
    fn update(self: Lights) void {
        for (self.objects) |obj| send(void, obj, "updateTrackingAreas", .{});
        const parent = n.get(self.objects[3], "superview") orelse return;
        if (n.responds(parent, "_updateMouseTracking")) send(void, parent, "_updateMouseTracking", .{});
    }
};
const Simple = struct { frame: n.Rect, bounds: root.Bounds, mask: usize };
var fullscreen_count: usize = 0;
var saved_options: usize = 0;
fn pushPresentation() void {
    fullscreen_count += 1;
    if (fullscreen_count == 1) {
        saved_options = send(usize, n.app(), "presentationOptions", .{});
        send(void, n.app(), "setPresentationOptions:", .{@as(usize, 5)});
    }
}
fn popPresentation() void {
    if (fullscreen_count == 0) return;
    fullscreen_count -= 1;
    if (fullscreen_count == 0) send(void, n.app(), "setPresentationOptions:", .{saved_options});
}
pub const Chrome = struct {
    position: ?root.Point = null,
    visible: bool = true,
    transparent: bool = false,
    saved: ?Frames = null,
    before_fullscreen: ?Frames = null,
    exiting: bool = false,
    simple: ?Simple = null,
    restore_bounds: root.Bounds = .{},
    moving: bool = false,
    blurred: ?Id = null,

    pub fn visibility(self: *Chrome, w: *W, visible: bool) void {
        self.visible = visible;
        const close = send(?Id, w.window, "standardWindowButton:", .{@as(usize, 0)}) orelse return;
        if (n.get(n.get(close, "superview"), "superview")) |container| send(void, container, "setHidden:", .{n.boolean(!visible)});
    }
    fn restore(self: *Chrome, w: *W) void {
        const saved = self.saved orelse return;
        self.saved = null;
        const lights = Lights.init(w) orelse return;
        for (lights.objects, saved) |obj, frame| send(void, obj, "setFrame:", .{frame});
        lights.update();
    }
    pub fn move(self: *Chrome, w: *W) void {
        if (self.moving or w.closed) return;
        self.moving = true;
        defer self.moving = false;
        if (!self.visible) self.visibility(w, false);
        const pos = self.position orelse return;
        if (w.isFullscreen() and !self.exiting) return self.restore(w);
        const lights = Lights.init(w) orelse return;
        const frames = lights.capture();
        if (self.saved == null) self.saved = frames;
        const spacing = frames[1].origin.x - frames[0].origin.x;
        var container = frames[3];
        container.size.height = frames[0].size.height + 2 * @as(f64, pos.y.value);
        container.origin.y = n.frame(w.window).size.height - container.size.height;
        send(void, lights.objects[3], "setFrame:", .{container});
        for (lights.objects[0..3], 0..) |obj, i| send(void, obj, "setFrameOrigin:", .{n.Point{ .x = pos.x.value + @as(f64, @floatFromInt(i)) * spacing, .y = pos.y.value }});
        lights.update();
    }
    fn transparency(self: *Chrome, w: *W, fullscreen: bool) void {
        if ((fullscreen or self.transparent) and n.atLeast(15, 3)) send(void, w.window, "setTitlebarAppearsTransparent:", .{n.boolean(!fullscreen)});
    }
    pub fn endSimple(self: *Chrome) void {
        if (self.simple == null) return;
        self.simple = null;
        popPresentation();
    }
    pub fn toggleSimple(self: *Chrome, w: *W) void {
        if (w.isFullscreen()) return;
        const obj = w.window;
        if (self.simple) |saved| {
            self.endSimple();
            send(void, obj, "setStyleMask:", .{saved.mask});
            send(void, obj, "setFrame:display:", .{ saved.frame, n.boolean(true) });
        } else {
            const screen = n.get(obj, "screen") orelse return;
            const frame = n.frame(screen);
            self.simple = .{ .frame = n.frame(obj), .bounds = w.bounds(), .mask = w.styleMask() };
            pushPresentation();
            send(void, obj, "setStyleMask:", .{@as(usize, 0)});
            send(void, obj, "setFrame:display:", .{ frame, n.boolean(true) });
        }
        send(void, obj, "makeKeyAndOrderFront:", .{n.nil});
        _ = send(n.Bool, obj, "makeFirstResponder:", .{w.view});
    }
    pub fn setBackground(self: *Chrome, w: *W, appearance: p.WindowBackgroundAppearance) !void {
        const content = n.get(w.window, "contentView") orelse return error.ViewDetached;
        if (appearance == .blurred and self.blurred == null) {
            const frame = send(n.Rect, content, "bounds", .{});
            const blur = send(?Id, n.alloc("GPUIBlurredView"), "initWithFrame:", .{frame}) orelse return error.BlurCreationFailed;
            defer n.release(blur);
            send(void, blur, "setAutoresizingMask:", .{@as(usize, 18)});
            send(void, content, "addSubview:positioned:relativeTo:", .{ blur, @as(isize, -1), n.nil });
            self.blurred = blur;
        } else if (appearance != .blurred) {
            if (self.blurred) |blur| {
                self.blurred = null;
                send(void, blur, "removeFromSuperview", .{});
            }
        }
        w.background = appearance;
        const solid = appearance == .@"opaque";
        w.renderer.transparency(w.renderer.context, !solid);
        send(void, w.window, "setOpaque:", .{n.boolean(solid)});
        views.setColor(w, .{}, if (solid) 1 else 0.0001);
        w.views.cached_background = null;
    }
};
fn fullscreenEvent(obj: Id, cmd: Sel, _: ?Id) callconv(.c) void {
    const w = W.acquire(obj) orelse return;
    defer w.release();
    const c = &w.chrome;
    if (cmd == n.sel("windowWillEnterFullScreen:")) {
        c.restore_bounds = w.bounds();
        c.exiting = false;
        c.before_fullscreen = c.saved;
        c.restore(w);
        c.transparency(w, true);
    } else if (cmd == n.sel("windowWillExitFullScreen:")) {
        c.exiting = true;
        c.transparency(w, false);
        c.move(w);
    } else if (cmd == n.sel("windowDidFailToExitFullScreen:")) {
        c.exiting = false;
        if (w.isFullscreen()) c.transparency(w, true);
        c.restore(w);
    } else {
        if (cmd == n.sel("windowDidFailToEnterFullScreen:")) c.transparency(w, false);
        c.exiting = false;
        c.saved = c.before_fullscreen;
        c.before_fullscreen = null;
        c.move(w);
    }
}
fn blurInit(obj: Id, cmd: Sel, frame: n.Rect) callconv(.c) ?Id {
    const view = n.super(?Id, obj, n.class("NSVisualEffectView"), cmd, .{frame}) orelse return null;
    send(void, view, "setMaterial:", .{@as(isize, 21)});
    send(void, view, "setBlendingMode:", .{@as(isize, 0)});
    send(void, view, "setState:", .{@as(isize, 1)});
    return view;
}
fn stripLayer(layer: Id) void {
    send(void, layer, "setBackgroundColor:", .{n.nil});
    if (std.mem.eql(u8, n.bytes(n.get(layer, "className")), "CAChameleonLayer")) {
        send(void, layer, "setHidden:", .{n.boolean(true)});
        return;
    }
    if (n.get(layer, "filters")) |filters| {
        for (0..n.count(filters)) |i| {
            if (std.mem.find(u8, n.bytes(n.get(n.item(filters, i), "description")), "Saturat") == null) continue;
            const copy = n.get(filters, "mutableCopy") orelse break;
            defer n.release(copy);
            send(void, copy, "removeObjectAtIndex:", .{i});
            send(void, layer, "setFilters:", .{copy});
            break;
        }
    }
    if (n.get(layer, "sublayers")) |layers| for (0..n.count(layers)) |i| stripLayer(n.item(layers, i));
}
fn blurUpdate(obj: Id, cmd: Sel) callconv(.c) void {
    n.super(void, obj, n.class("NSVisualEffectView"), cmd, .{});
    if (n.get(obj, "layer")) |layer| stripLayer(layer);
}
pub fn addBlurMethods(c: Id) !void {
    try n.add(c, "initWithFrame:", &blurInit, "@@:" ++ n.rect_encoding);
    try n.add(c, "updateLayer", &blurUpdate, "v@:");
}

pub const Preference = enum { never, always, in_full_screen };
pub fn tabbingPreference() Preference {
    const mode = n.preference("AppleWindowTabbingMode");
    if (std.mem.eql(u8, mode, "manual")) return .never;
    if (std.mem.eql(u8, mode, "always")) return .always;
    return .in_full_screen;
}
pub fn addTab(parent: Id, window: Id) void {
    if (parent == window or !n.responds(parent, "addTabbedWindow:ordered:") or !n.yes(parent, "isVisible")) return;
    const fullscreen = send(usize, parent, "styleMask", .{}) & (1 << 14) != 0;
    switch (tabbingPreference()) {
        .never => return,
        .always => {},
        .in_full_screen => if (!fullscreen) return,
    }
    send(void, parent, "addTabbedWindow:ordered:", .{ window, @as(isize, 1) });
    if (!fullscreen) send(void, window, "orderFront:", .{n.nil});
}
pub const DoubleClick = enum { ignore, minimize, zoom, fill };
pub fn doubleClick(value: []const u8, resizable: bool, minimizable: bool) DoubleClick {
    if (std.mem.eql(u8, value, "None")) return .ignore;
    if (std.mem.eql(u8, value, "Minimize")) return if (minimizable) .minimize else .ignore;
    if (!resizable) return .ignore;
    return if (std.mem.eql(u8, value, "Fill")) .fill else .zoom;
}
fn accessory(obj: Id, cmd: Sel, controller: Id) callconv(.c) void {
    n.super(void, obj, n.windowBase(obj), cmd, .{controller});
    const view = n.get(controller, "view") orelse return;
    send(void, view, "setHidden:", .{n.boolean(true)});
    var frame = n.frame(view);
    frame.size.height = 0;
    send(void, view, "setFrame:", .{frame});
}
fn tabAction(obj: Id, cmd: Sel, _: ?Id) callconv(.c) void {
    const next = cmd == n.sel("selectNextTab:");
    const prev = cmd == n.sel("selectPreviousTab:");
    if (!next and !prev) n.super(void, obj, n.windowBase(obj), cmd, .{n.nil});
    const w = W.acquire(obj) orelse return;
    defer w.release();
    if (next) {
        _ = w.emit("select_next_tab", .{});
    } else if (prev) {
        _ = w.emit("select_previous_tab", .{});
    } else if (cmd == n.sel("moveTabToNewWindow:")) {
        _ = w.emit("move_tab_to_new_window", .{});
    } else if (cmd == n.sel("mergeAllWindows:")) {
        _ = w.emit("merge_all_windows", .{});
    } else {
        w.chrome.move(w);
        _ = w.emit("toggle_tab_bar", .{});
    }
}
pub fn addWindowMethods(c: Id) !void {
    for ([_][:0]const u8{
        "windowWillEnterFullScreen:",
        "windowDidFailToEnterFullScreen:",
        "windowWillExitFullScreen:",
        "windowDidFailToExitFullScreen:",
        "windowDidExitFullScreen:",
    }) |selector|
        try n.add(c, selector, &fullscreenEvent, "v@:@");
    for ([_][:0]const u8{ "moveTabToNewWindow:", "mergeAllWindows:", "selectNextTab:", "selectPreviousTab:", "toggleTabBar:" }) |selector|
        try n.add(c, selector, &tabAction, "v@:@");
    try n.add(c, "addTitlebarAccessoryViewController:", &accessory, "v@:@");
}

fn willEncode(_: Id, _: Sel, _: Id, obj: ?Id) callconv(.c) ?Id {
    if (n.is(obj, "NSWindow") or n.is(obj, "NSView")) return null;
    return obj;
}
fn restorationOptions(_: Id, _: Sel) callconv(.c) ?Id {
    if (!n.atLeast(15, 0)) return null;
    return n.get(n.get(n.objc_getClass("NSWindowRestorationOptions"), "new"), "autorelease");
}
pub fn addArchiverMethods(c: Id) !void {
    try n.add(c, "archiver:willEncodeObject:", &willEncode, "@@:@@");
}
pub fn addUnarchiverMethods(c: Id) !void {
    try n.add(c, "_windowRestorationOptions", &restorationOptions, "@@:");
}
pub fn save(w: *W, a: Allocator) !?[]u8 {
    if (w.isFullscreen() or w.isSimpleFullscreen()) return null;
    w.retain();
    defer w.release();
    const coder = send(?Id, n.alloc("NSKeyedArchiver"), "initRequiringSecureCoding:", .{n.boolean(true)}) orelse return error.ArchiverUnavailable;
    defer n.release(coder);
    const delegate = n.get(n.class("GPUIWindowStateArchiverDelegate"), "new") orelse return error.ArchiverUnavailable;
    defer n.release(delegate);
    send(void, coder, "setDelegate:", .{delegate});
    send(void, w.window, "encodeRestorableStateWithCoder:", .{coder});
    send(void, coder, "finishEncoding", .{});
    send(void, coder, "setDelegate:", .{n.nil});
    if (n.get(coder, "error") != null) return error.EncodingFailed;
    const data = n.get(coder, "encodedData") orelse return null;
    const ptr = send(?[*]const u8, data, "bytes", .{}) orelse return null;
    return try a.dupe(u8, ptr[0..send(usize, data, "length", .{})]);
}
var registered_default = false;
pub fn restoreState(w: *W, state: []const u8) !void {
    if (state.len == 0) return;
    w.retain();
    defer w.release();
    const data = send(?Id, n.class("NSData"), "dataWithBytes:length:", .{ state.ptr, state.len }) orelse return error.InvalidArchive;
    if (!registered_default and !n.atLeast(15, 0)) {
        const yes = send(Id, n.class("NSNumber"), "numberWithBool:", .{n.boolean(true)});
        const dict = send(Id, n.class("NSDictionary"), "dictionaryWithObject:forKey:", .{ yes, n.string("NSWindowRestoresWorkspaceAtLaunch") });
        send(void, n.get(n.class("NSUserDefaults"), "standardUserDefaults").?, "registerDefaults:", .{dict});
        registered_default = true;
    }
    var failure: ?Id = null;
    const coder = send(?Id, n.alloc("GPUIWindowStateKeyedUnarchiver"), "initForReadingFromData:error:", .{ data, &failure }) orelse return error.InvalidArchive;
    defer n.release(coder);
    send(void, w.window, "restoreStateWithCoder:", .{coder});
    if (n.get(coder, "error") != null) return error.RestorationFailed;
}
