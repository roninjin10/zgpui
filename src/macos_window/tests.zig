//! Offscreen tests for the Zig rewrite under Apache-2.0 of
//! gpui_platform_macos/src/window.rs and window/native_views.rs.
const std = @import("std");
const n = @import("native.zig");
const root = @import("../macos_window.zig");
const t = std.testing;
test "macwindow class registration and protocol methods" {
    const pool = n.pool.init();
    defer pool.deinit();
    try root.registerClasses(null);
    try root.registerClasses(null);
    const view = n.get(n.class("GPUIView"), "new").?;
    defer n.release(view);
    try t.expect(n.responds(view, "insertText:replacementRange:"));
    try t.expect(!n.yes(view, "hasMarkedText"));
    try t.expectEqual(n.Range{}, n.send(n.Range, view, "selectedRange", .{}));
}

const g = @import("../geometry.zig");
const p = @import("../platform_types.zig");
const api = @import("../native_view.zig");
const interactive = @import("../interactive.zig");
const input = @import("../input.zig");
const keys = @import("../keystroke.zig");
const atlas = @import("../atlas.zig");
const Scene = @import("../scene.zig").Scene;
const tasks = @import("tasks.zig");
const a = t.allocator;
const Id = n.Id;
const send = n.send;
const W = root.MacWindow;
const Range = input.UTF16Range;
const Allocator = std.mem.Allocator;

const Probe = struct {
    visible: root.CursorVisible = .init(false),
    size: atlas.DeviceSize = .{},
    transaction: bool = false,
    frame_count: usize = 0,
    forced_frames: usize = 0,
    draws: usize = 0,
    draw_error: ?anyerror = null,
    lost: bool = false,
    recoveries: usize = 0,
    fail_recovery: bool = false,
    drops: usize = 0,
    resizes: usize = 0,
    first: ?Id = null,
    buttons: [3]?Id = @splat(null),
    fullscreen: bool = false,
    transparent: bool = false,
    solid: bool = false,
    received: usize = 0,
    ime_count: usize = 0,
    discard_count: usize = 0,
    command: bool = false,
    prefer_input: bool = false,
    enter_count: usize = 0,
    last: interactive.PlatformInput = .{ .mouse_down = .{} },
    closes: usize = 0,
    errors: usize = 0,
    w: *W = undefined,
    backing: *TestAtlas = undefined,
    fn cast(ctx: ?Id) *Probe {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn from(obj: Id) *Probe {
        return cast(n.slot(W, obj).*.?.callbacks.context);
    }
    fn resize(ctx: ?Id, _: root.Size, scale: f32) void {
        std.debug.assert(scale == 2);
        cast(ctx).resizes += 1;
    }
    fn frame(ctx: ?Id, options: p.RequestFrameOptions) void {
        const self = cast(ctx);
        std.debug.assert(self.transaction);
        std.debug.assert(options.signal_source == .native_callback);
        self.frame_count += 1;
        if (options.force_render) self.forced_frames += 1;
        send(void, self.w.view, "displayLayer:", .{self.w.renderer.layer});
    }
    fn receive(ctx: ?Id, event: interactive.PlatformInput) root.DispatchEventResult {
        const self = cast(ctx);
        self.received += 1;
        self.last = event;
        if (event == .file_drop and event.file_drop == .entered) self.enter_count = event.file_drop.entered.paths.items.len;
        if (event == .key_down or event == .key_up or (event == .file_drop and event.file_drop == .entered)) self.last = .{ .mouse_down = .{} };
        std.debug.assert(self.w.dispatch(event).propagate);
        return .{ .propagate = self.prefer_input };
    }
    fn closed(ctx: ?Id) void {
        cast(ctx).closes += 1;
    }
    fn report(ctx: ?Id, _: anyerror) void {
        cast(ctx).errors += 1;
    }
};

const TestAtlas = struct {
    shared: atlas.HeadlessAtlas,
    refs: usize = 1,
    fn init() !*TestAtlas {
        const result = try a.create(TestAtlas);
        errdefer a.destroy(result);
        result.* = .{ .shared = try .init(a) };
        return result;
    }
    pub fn retain(self: *TestAtlas) *TestAtlas {
        self.refs += 1;
        return self;
    }
    pub fn deinit(self: *TestAtlas) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        self.shared.deinit();
        a.destroy(self);
    }
    pub fn platform(self: *TestAtlas) atlas.PlatformAtlas {
        return self.shared.platform();
    }
};

/// Same method signatures and ownership as the renderer worker. All native
/// objects used by this test are unattached views or plain NSObjects.
const TestMetal = struct {
    pub const Context = *Probe;
    pub const MetalRenderer = struct {
        probe: *Probe,
        object: Id,
        pub fn init(probe: *Probe, _: bool, _: bool) !@This() {
            probe.backing = try TestAtlas.init();
            return .{ .probe = probe, .object = n.get(n.class("CALayer"), "new").? };
        }
        pub fn deinit(self: *@This()) void {
            self.probe.drops += 1;
            self.probe.backing.deinit();
            n.release(self.object);
        }
        pub fn layer(self: *@This()) ?Id {
            return self.object;
        }
        pub fn drawWithDrawable(self: *@This(), _: *const Scene, drawable: ?Id) !void {
            try t.expect(drawable == null);
            self.probe.draws += 1;
            if (self.probe.draw_error) |err| {
                if (err == error.DeviceLost) self.probe.lost = true;
                return err;
            }
        }
        pub fn deviceLost(self: *@This()) bool {
            return self.probe.lost;
        }
        pub fn recoverDevice(self: *@This()) !void {
            self.probe.recoveries += 1;
            if (self.probe.fail_recovery) return error.NoMetalDevice;
            self.probe.lost = false;
        }
        pub fn setPresentsWithTransaction(self: *@This(), value: bool) void {
            self.probe.transaction = value;
        }
        pub fn updateDrawableSize(self: *@This(), size: atlas.DeviceSize) void {
            self.probe.size = size;
        }
        pub fn updateTransparency(self: *@This(), value: bool) void {
            send(void, self.object, "setOpaque:", .{n.boolean(!value)});
        }
        pub fn spriteAtlas(self: *@This()) *TestAtlas {
            return self.probe.backing;
        }
        pub fn gpuSpecs(_: *@This(), alloc: Allocator) !root.GpuSpecs {
            return .{
                .allocator = alloc,
                .device_name = try alloc.dupe(u8, "test"),
                .driver_name = "test",
                .driver_info = "",
                .is_software_emulated = true,
            };
        }
        const Capture = struct {
            allocator: Allocator,
            bytes: []u8,
            pub fn size(_: @This()) atlas.DeviceSize {
                return atlas.deviceSize(1, 1);
            }
            pub fn intoBytes(self: *@This()) []u8 {
                return self.bytes;
            }
        };
        pub fn renderToImage(_: *@This(), _: *const Scene) !Capture {
            return .{ .allocator = a, .bytes = try a.dupe(u8, &.{ 1, 2, 3, 4 }) };
        }
    };
};
const Host = struct {
    fn itself(obj: Id, _: n.Sel) callconv(.c) Id {
        return obj;
    }
    fn mouseLocation(_: Id, _: n.Sel) callconv(.c) n.Point {
        return .{};
    }
    fn none(_: Id, _: n.Sel) callconv(.c) ?Id {
        return null;
    }
    fn ignore(_: Id, _: n.Sel, _: ?Id) callconv(.c) void {}
    fn inactive(_: Id, _: n.Sel) callconv(.c) n.Bool {
        return n.boolean(false);
    }
    fn zero(_: Id, _: n.Sel) callconv(.c) usize {
        return 0;
    }
    fn scale(_: Id, _: n.Sel) callconv(.c) f64 {
        return 2;
    }
    fn style(obj: Id, _: n.Sel) callconv(.c) usize {
        if (n.slot(W, obj).* != null and Probe.from(obj).fullscreen) return (1 << 15) | (1 << 14);
        return 1 << 15;
    }
    fn standard(obj: Id, _: n.Sel, which: usize) callconv(.c) ?Id {
        return if (which < 3) Probe.from(obj).buttons[which] else null;
    }
    fn appearance(obj: Id, cmd: n.Sel, flag: n.Bool) callconv(.c) void {
        const probe = Probe.from(obj);
        if (cmd == n.sel("setOpaque:")) probe.solid = flag == n.boolean(true) else probe.transparent = flag == n.boolean(true);
    }
    fn first(obj: Id, _: n.Sel) callconv(.c) ?Id {
        return Probe.from(obj).first;
    }
    fn makeFirst(obj: Id, _: n.Sel, target: ?Id) callconv(.c) n.Bool {
        Probe.from(obj).first = target;
        return n.boolean(true);
    }
    fn handleEvent(obj: Id, _: n.Sel, event: Id) callconv(.c) n.Bool {
        const probe = Probe.from(obj);
        probe.ime_count += 1;
        if (probe.command and send(usize, event, "type", .{}) == 10) {
            send(void, obj, "doCommandBySelector:", .{n.sel("moveLeft:")});
            return n.boolean(true);
        }
        return n.boolean(false);
    }
    fn discard(obj: Id, _: n.Sel) callconv(.c) void {
        Probe.from(obj).discard_count += 1;
    }
    fn create() !void {
        if (n.objc_getClass("ZGPUIOffscreenHost") != null) return;
        const c = try n.allocate("NSView", "ZGPUIOffscreenHost");
        errdefer n.objc_disposeClassPair(c);
        try n.addSlot(c);
        try n.add(c, "contentView", &itself, "@@:");
        try n.add(c, "mouseLocationOutsideOfEventStream", &mouseLocation, n.point_encoding ++ "@:");
        try n.add(c, "screen", &none, "@@:");
        try n.add(c, "setDelegate:", &ignore, "v@:@");
        try n.add(c, "setBackgroundColor:", &ignore, "v@:@");
        try n.add(c, "firstResponder", &first, "@@:");
        try n.add(c, "makeFirstResponder:", &makeFirst, n.b ++ "@:@");
        for ([_][:0]const u8{ "isKeyWindow", "isVisible", "isOnActiveSpace", "isMiniaturized", "isMainWindow" }) |name|
            try n.add(c, name, &inactive, n.b ++ "@:");
        try n.add(c, "windowNumber", &zero, "q@:");
        try n.add(c, "backingScaleFactor", &scale, "d@:");
        try n.add(c, "occlusionState", &zero, "Q@:");
        try n.add(c, "styleMask", &style, "Q@:");
        try n.add(c, "standardWindowButton:", &standard, "@@:Q");
        try n.add(c, "setTitlebarAppearsTransparent:", &appearance, "v@:" ++ n.b);
        try n.add(c, "setOpaque:", &appearance, "v@:" ++ n.b);
        const view = try n.allocate("GPUIView", "ZGPUIOffscreenTextView");
        errdefer n.objc_disposeClassPair(view);
        try n.add(view, "inputContext", &itself, "@@:");
        try n.add(view, "handleEvent:", &handleEvent, n.b ++ "@:@");
        try n.add(view, "discardMarkedText", &discard, "v@:");
        n.objc_registerClassPair(c);
        n.objc_registerClassPair(view);
    }
    fn init(probe: *Probe) !*W {
        try root.registerClasses(null);
        try create();
        const w = try a.create(W);
        errdefer a.destroy(w);
        const rect = n.Rect{ .origin = .{ .x = 80, .y = -50 }, .size = .{ .width = 400, .height = 200 } };
        const obj = send(Id, n.alloc("ZGPUIOffscreenHost"), "initWithFrame:", .{rect});
        errdefer n.release(obj);
        const view = send(Id, n.alloc("ZGPUIOffscreenTextView"), "initWithFrame:", .{n.Rect{ .size = rect.size }});
        errdefer n.release(view);
        send(void, obj, "addSubview:", .{view});
        w.* = .{
            .allocator = a,
            .io = t.io,
            .handle = @fromBackingInt(3),
            .window = obj,
            .view = view,
            .renderer = try .init(TestMetal, a, probe, false),
            .cursor_visible = &probe.visible,
        };
        n.slot(W, obj).* = w;
        n.slot(W, view).* = w;
        probe.w = w;
        probe.first = view;
        w.setCallbacks(.{
            .context = probe,
            .input = Probe.receive,
            .close = Probe.closed,
            .resize = Probe.resize,
            .request_frame = Probe.frame,
            .on_error = Probe.report,
        });
        return w;
    }
    fn teardown(w: *W) void {
        w.markClosed();
        w.deinit();
    }
};

test "macwindow renderer callbacks resize, prevent recursion and cancel closed work" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    const view = n.retain(w.view);
    defer n.release(view);
    var scene = Scene.init(a);
    defer scene.deinit();
    send(void, w.view, "setFrameSize:", .{n.Size{ .width = 90, .height = 71 }});
    send(void, w.view, "setFrameSize:", .{n.Size{ .width = 90, .height = 71 }});
    try t.expectEqual(1, probe.resizes);
    try t.expectEqual(atlas.deviceSize(180, 142), probe.size);
    try t.expectEqual(w.renderer.layer, n.get(w.view, "makeBackingLayer").?);
    send(void, w.view, "displayLayer:", .{w.renderer.layer});
    try t.expectEqual(1, probe.frame_count);
    try t.expect(!probe.transaction);
    try t.expectEqual(p.DrawOutcome.presented, try w.draw(&scene));
    try t.expectEqual(1, probe.draws);
    var image = try w.renderToImage(&scene);
    defer image.deinit();
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, image.asBytes());
    var specs = try w.gpuSpecs(a);
    defer specs.deinit();
    try t.expectEqualStrings("test", specs.device_name);
    try t.expect(w.spriteAtlas().maxTextureDimension().value > 0);
    var retained_atlas = w.retainSpriteAtlas().?;
    defer retained_atlas.deinit();
    w.markClosed();
    w.markClosed();
    try t.expectError(error.WindowClosed, w.draw(&scene));
    send(void, view, "displayLayer:", .{w.renderer.layer});
    try t.expectEqual(1, probe.frame_count);
    w.deinit();
    try t.expectEqual(1, probe.drops);
    try t.expectEqual(1, probe.closes);
    try t.expect(W.live(view) == null);
    try t.expect(retained_atlas.platform.maxTextureDimension().value > 0);
    try t.expectEqual(0, probe.errors);
}
const Editor = struct {
    marked: ?Range = null,
    replacement: ?Range = null,
    selection: ?Range = null,
    copied: [32]u8 = undefined,
    edits: usize = 0,
    length: usize = 0,
    released: *usize,
    view: Id,
    pub fn deinit(self: *Editor) void {
        self.released.* += 1;
    }
    pub fn markedTextRange(self: *Editor) ?Range {
        return self.marked;
    }
    pub fn selectedTextRange(_: *Editor, ignore: bool) ?input.UTF16Selection {
        std.debug.assert(!ignore);
        return .{ .range = .init(3, 7), .reversed = true };
    }
    pub fn boundsForRange(_: *Editor, r: Range) ?input.Bounds {
        if (r.start > 10) return null;
        return .init(.init(.init(8), .init(9)), .init(.init(10), .init(11)));
    }
    pub fn characterIndexForPoint(_: *Editor, point: input.Point) ?usize {
        return if (point.x.value == 8 and point.y.value == 9) 7 else null;
    }
    pub fn textForRange(_: *Editor, alloc: Allocator, _: Range, adjusted: *?Range) !?[]u8 {
        adjusted.* = .init(4, 6);
        return try alloc.dupe(u8, "🐈");
    }
    pub fn replaceTextInRange(self: *Editor, r: ?Range, v: []const u8) !void {
        self.marked = null;
        self.replacement = r;
        self.edits += 1;
        @memcpy(self.copied[0..v.len], v);
        self.length = v.len;
    }
    pub fn replaceAndMarkTextInRange(self: *Editor, r: ?Range, v: []const u8, s: ?Range) !void {
        try self.replaceTextInRange(r, v);
        self.selection = s;
        self.marked = .init(3, 5);
        std.debug.assert(!n.yes(self.view, "hasMarkedText"));
    }
    pub fn unmarkText(self: *Editor) void {
        self.marked = null;
    }
    pub fn applePressAndHoldEnabled(_: *Editor) bool {
        return false;
    }
    pub fn queryPrefersImeForKeystroke(_: *Editor, _: *const keys.Keystroke) bool {
        return false;
    }
    pub fn queryPrefersImeForPrintableKeys(_: *Editor) bool {
        return false;
    }
};
test "macwindow NSTextInputClient UTF-16, adjusted substrings, nested calls and ownership" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const view = w.view;
    var releases: usize = 0;
    const editor = Editor{ .released = &releases, .view = view };
    try t.expectError(error.OutOfMemory, root.InputHandler.init(t.failing_allocator, editor));
    w.setInputHandler(try .init(a, editor));
    try t.expectEqual(n.Range{ .location = 3, .length = 4 }, send(n.Range, view, "selectedRange", .{}));
    const attributed = send(Id, n.alloc("NSAttributedString"), "initWithString:", .{try n.ns("🐈")});
    defer n.release(attributed);
    send(void, view, "setMarkedText:selectedRange:replacementRange:", .{ attributed, n.Range{ .location = 2 }, n.Range{} });
    try t.expect(n.yes(view, "hasMarkedText"));
    try t.expectEqual(n.Range{ .location = 3, .length = 2 }, send(n.Range, view, "markedRange", .{}));
    const range = n.Range{ .location = 5, .length = 1 };
    var actual: n.Range = .{};
    const sub = send(Id, view, "attributedSubstringForProposedRange:actualRange:", .{ range, &actual });
    try t.expectEqualStrings("🐈", n.bytes(n.get(sub, "string")));
    try t.expectEqual(n.Range{ .location = 4, .length = 2 }, actual);
    try t.expect(send(?Id, view, "attributedSubstringForProposedRange:actualRange:", .{ range, n.nil }) != null);
    try t.expect(send(?Id, view, "attributedSubstringForProposedRange:actualRange:", .{ n.Range{ .location = 2 }, n.nil }) == null);
    try t.expectEqual(n.Rect{ .origin = .{ .x = 88, .y = 130 }, .size = .{ .width = 10, .height = 11 } }, send(n.Rect, view, "firstRectForCharacterRange:actualRange:", .{ range, n.nil }));
    try t.expectEqual(7, send(usize, view, "characterIndexForPoint:", .{n.Point{ .x = 88, .y = 141 }}));
    try t.expectEqual(n.not_found, send(usize, view, "characterIndexForPoint:", .{n.Point{}}));
    send(void, view, "unmarkText", .{});
    try t.expect(!n.yes(view, "hasMarkedText"));
    send(void, view, "insertText:replacementRange:", .{ try n.ns("a\x00b"), range });
    var handler = w.takeInputHandler().?;
    try t.expect(handler.take(u8) == null);
    var result = handler.take(Editor).?;
    try t.expectEqualStrings("a\x00b", result.copied[0..result.length]);
    try t.expectEqual(Range.init(5, 6), result.replacement.?);
    try t.expectEqual(Range.caret(2), result.selection.?);
    result.deinit();
    try t.expectEqual(1, releases);
    try t.expect((n.Range{ .location = std.math.maxInt(usize) - 1, .length = 2 }).utf16() == null);
}

fn scaled(x: f32, y: f32, width: f32, height: f32) g.Bounds(g.ScaledPixels) {
    return .init(.init(.init(x), .init(y)), .init(.init(width), .init(height)));
}
fn paint(id: u64) api.PaintNativeView {
    return .{
        .id = .forTest(id),
        .hitbox_id = .FIRST,
        .bounds = scaled(10, 20, 120, 100),
        .content_mask = .{ .bounds = scaled(30, 30, 80, 60) },
    };
}
fn below(parent: Id, lower: Id, upper: Id) bool {
    const list = n.get(parent, "subviews").?;
    return send(usize, list, "indexOfObjectIdenticalTo:", .{lower}) < send(usize, list, "indexOfObjectIdenticalTo:", .{upper});
}
const Hit = struct {
    id: ?api.NativeViewId = .FIRST,
    point: root.Point = .{},
    fn query(ctx: Id, point: root.Point) ?api.NativeViewId {
        const self: *Hit = @ptrCast(@alignCast(ctx));
        self.point = point;
        return self.id;
    }
    fn focus(_: Id, _: api.NativeViewId) void {}
    fn key(_: Id, _: interactive.KeyDownEvent) bool {
        return false;
    }
    fn callbacks(self: *Hit) api.Callbacks {
        return .{ .context = self, .hit_test_native_view = query, .on_native_view_focused = focus, .key_down_before_native_view = key };
    }
};
test "macwindow offscreen NSView clips, restacks, focuses, hides and detaches after close" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    var closed = false;
    defer if (!closed) Host.teardown(w);
    const front = n.get(n.class("NSView"), "new").?;
    defer n.release(front);
    const back = n.get(n.class("NSView"), "new").?;
    defer n.release(back);
    const overlay = n.get(n.class("NSView"), "new").?;
    defer n.release(overlay);
    send(void, w.window, "addSubview:", .{overlay});
    const backend = w.standaloneNativeViewBackend();
    var hit: Hit = .{};
    backend.set_callbacks.?(w, hit.callbacks());
    var token = try backend.attach_native_view.?(w, .FIRST, front);
    defer token.deinit();
    var other = try w.attachNativeView(.forTest(1), back);
    defer other.deinit();
    try t.expectError(error.InvalidNativeView, w.attachNativeView(.forTest(2), front));
    const top = n.get(front, "superview").?;
    const bottom = n.get(back, "superview").?;
    try t.expect(n.yes(top, "isHidden"));
    try t.expect(send(n.Bool, top, "performKeyEquivalent:", .{front}) == n.boolean(false));
    w.setFocusedNativeView(.FIRST);
    try t.expect(probe.first == w.view);
    const list = [_]api.PaintNativeView{ paint(1), paint(0), paint(1) };
    try backend.present.?(w, &list);
    try t.expect(probe.first == front);
    try t.expect(!n.yes(top, "isHidden"));
    try t.expectEqual(n.Rect{ .origin = .{ .x = 15, .y = 155 }, .size = .{ .width = 40, .height = 30 } }, n.frame(top));
    try t.expectEqual(n.Rect{ .origin = .{ .x = -10, .y = -15 }, .size = .{ .width = 60, .height = 50 } }, n.frame(front));
    try t.expect(below(w.window, bottom, top) and below(w.window, top, w.view) and below(w.window, w.view, overlay));
    try t.expect(send(?Id, w.view, "hitTest:", .{n.Point{ .x = 33, .y = 170 }}) == null);
    try t.expectEqual(root.Point.init(.init(113), .init(80)), hit.point);
    w.views.kept = true;
    try t.expect(send(?Id, w.view, "hitTest:", .{n.Point{ .x = 33, .y = 170 }}) == w.view);
    w.views.kept = false;
    try backend.present.?(w, list[1..]);
    try t.expect(below(w.window, top, bottom));
    try backend.present.?(w, &.{});
    try t.expect(n.yes(top, "isHidden") and probe.first == w.view);
    try backend.present.?(w, &list);
    try t.expect(probe.first == front);
    backend.set_callbacks.?(w, null);
    Host.teardown(w);
    closed = true;
    try t.expect(n.get(front, "superview") == null and n.get(back, "superview") == null);
}

test "macwindow failed submissions retain native placement and recovery forces one redraw" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const view = n.get(n.class("NSView"), "new").?;
    defer n.release(view);
    var token = try w.attachNativeView(.FIRST, view);
    defer token.deinit();
    const backend = w.standaloneNativeViewBackend();
    try backend.present.?(w, &.{paint(0)});
    const parent = n.get(view, "superview").?;
    var scene = Scene.init(a);
    defer scene.deinit();
    try scene.finish();

    probe.draw_error = error.DrawableUnavailable;
    try t.expectEqual(p.DrawOutcome.deferred, try w.draw(&scene));
    try t.expectEqual(1, probe.errors);
    try t.expectEqual(0, probe.recoveries);
    try t.expect(!n.yes(parent, "isHidden"));
    try t.expectEqual(1, w.views.stacking.items.len);

    // Synchronous failure, followed by an unsuccessful recovery. A later
    // attempt sees the loss before drawing and refreshes the whole scene.
    probe.draw_error = error.DeviceLost;
    probe.fail_recovery = true;
    try t.expectEqual(p.DrawOutcome.deferred, try w.draw(&scene));
    try t.expectEqual(2, probe.errors);
    try t.expectEqual(1, probe.recoveries);
    try t.expect(!w.loop.force_render);
    probe.draw_error = null;
    probe.fail_recovery = false;
    try t.expectEqual(p.DrawOutcome.deferred, try w.draw(&scene));
    try t.expectEqual(2, probe.draws);
    try t.expectEqual(2, probe.recoveries);
    try t.expect(w.loop.force_render and !probe.lost);
    try t.expect(!n.yes(parent, "isHidden"));
    send(void, w.view, "displayLayer:", .{w.renderer.layer});
    send(void, w.view, "displayLayer:", .{w.renderer.layer});
    try t.expectEqual(1, probe.forced_frames);
    try t.expectEqual(2, probe.frame_count);
    try t.expectEqual(p.DrawOutcome.presented, try w.draw(&scene));
    try t.expectEqual(3, probe.draws);
    try t.expect(n.yes(parent, "isHidden"));
    try t.expectEqual(0, w.views.stacking.items.len);
}

test "macwindow layout allocation failure leaves the old presentation intact" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const view = n.get(n.class("NSView"), "new").?;
    defer n.release(view);
    var token = try w.attachNativeView(.FIRST, view);
    defer token.deinit();
    const backend = w.standaloneNativeViewBackend();
    try backend.present.?(w, &.{paint(0)});
    const parent = n.get(view, "superview").?;
    const frame = n.frame(parent);
    {
        w.allocator = t.failing_allocator;
        defer w.allocator = a;
        try backend.present.?(w, &.{paint(0)});
        try backend.present.?(w, &.{ paint(0), paint(0) });
        try t.expectError(error.OutOfMemory, backend.present.?(w, &.{}));
        try t.expectError(error.OutOfMemory, backend.present.?(w, &.{ paint(0), paint(2) }));
        try t.expectError(error.OutOfMemory, tasks.schedule(w, .activate, .zero));
    }
    try t.expectEqual(frame, n.frame(parent));
    try t.expect(!n.yes(parent, "isHidden"));
    try t.expectEqual(1, w.views.stacking.items.len);
}
test "macwindow randomized display round trips and clipped lower-left placements" {
    const Placement = @import("native_views.zig").Placement;
    var rng = std.Random.DefaultPrng.init(0xa95376);
    const random = rng.random();
    for (0..4096) |i| {
        var v: [8]f32 = undefined;
        for (&v) |*f| f.* = @as(f32, @floatFromInt(random.intRangeAtMost(i16, -4000, 4000))) / 4;
        const frame = n.Rect{ .origin = .{ .x = v[0], .y = v[1] }, .size = .{ .width = 1700, .height = 1000 } };
        const bounds = root.Bounds.init(.init(.init(v[2]), .init(v[3])), .init(.init(@abs(v[4])), .init(@abs(v[5]))));
        try t.expectEqual(bounds, n.toBounds(n.toRect(bounds, frame), frame));
        const rect = scaled(v[2], v[3], @abs(v[4]), @abs(v[5]));
        const clip = scaled(0, 0, @abs(v[6]), @abs(v[7]));
        const scale: f64 = if (i % 2 == 0) 1 else 2;
        const placement = Placement.init(rect, clip, scale, frame);
        const x = @max(v[2], 0);
        const y = @max(v[3], 0);
        const right = @min(v[2] + @abs(v[4]), @abs(v[6]));
        const bottom = @min(v[3] + @abs(v[5]), @abs(v[7]));
        if (x >= right or y >= bottom) {
            try t.expect(placement == null);
        } else {
            const actual = placement.?;
            try t.expectEqual(frame.origin.x + x / scale, actual.container.origin.x);
            try t.expectEqual(frame.origin.y + frame.size.height - bottom / scale, actual.container.origin.y);
            try t.expectEqual(frame.origin.x + v[2] / scale, actual.container.origin.x + actual.view.origin.x);
            try t.expectEqual(frame.origin.y + frame.size.height - (v[3] + @abs(v[5])) / scale, actual.container.origin.y + actual.view.origin.y);
        }
    }
}
test "macwindow active text input command is consumed once and modifier transitions deduplicate" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    var command = @import("text.zig").Command{ .stroke = .{ .key = "left" } };
    w.text.command = &command;
    defer w.text.command = null;
    for (0..2) |_| send(void, w.view, "doCommandBySelector:", .{n.sel("moveLeft:")});
    try t.expectEqual(1, probe.received);
    try t.expect(command.handled.?);
    try t.expect(command.stroke == null);
    const mods = interactive.PlatformInput{ .modifiers_changed = .{ .modifiers = .{ .shift = true } } };
    try t.expect(w.pass(mods));
    try t.expect(!w.pass(mods));
    try t.expect(w.pass(.{ .modifiers_changed = .{ .modifiers = .{ .shift = true }, .capslock = .{ .on = true } } }));
    try t.expectEqual(3, probe.received);
    try t.expect(w.drag.deliver(w, .{ .entered = .{ .position = .{}, .paths = .init(&.{ "fake", "mock" }) } }));
    try t.expect(w.drag.external);
    try t.expect(w.drag.deliver(w, .{ .submit = .{ .position = .{} } }));
    try t.expect(w.drag.external);
    try t.expect(w.drag.deliver(w, .ended));
    try t.expect(!w.drag.external);
    try t.expectEqual(6, probe.received);
    try t.expect(!w.startExternalDrag(.{ .files = .{} }));
}
test "macwindow drag masks, synthesized buttons, preference and style combinations" {
    const pointer = @import("pointer.zig");
    const chrome = @import("chrome.zig");
    const cocoa = @import("window.zig");
    for (0..32) |mask| {
        for (interactive.MouseButton.all(), 0..) |button, i| {
            try t.expectEqual(mask & (@as(usize, 1) << @intCast(i)) != 0, pointer.pressed(button, mask));
        }
        try t.expect(!pointer.pressed(null, mask));
    }
    try t.expectEqual(chrome.DoubleClick.ignore, chrome.doubleClick("None", true, true));
    try t.expectEqual(chrome.DoubleClick.minimize, chrome.doubleClick("Minimize", false, true));
    try t.expectEqual(chrome.DoubleClick.ignore, chrome.doubleClick("Minimize", true, false));
    try t.expectEqual(chrome.DoubleClick.fill, chrome.doubleClick("Fill", true, false));
    try t.expectEqual(chrome.DoubleClick.zoom, chrome.doubleClick("", true, false));
    var params = window_params;
    try t.expectEqual(15, cocoa.mask(&params));
    params.titlebar = null;
    params.kind = .pop_up;
    try t.expectEqual(0x8081, cocoa.mask(&params));
    params.is_minimizable = false;
    params.kind = .dialog;
    params.titlebar = .{ .appears_transparent = true };
    try t.expectEqual(0x800b, cocoa.mask(&params));
}

const window_params = p.WindowParams{
    .window_bounds = .default,
    .titlebar = .{},
    .kind = .normal,
    .is_movable = true,
    .app_owns_titlebar_drag = false,
    .is_resizable = true,
    .is_minimizable = true,
    .focus = false,
    .show = false,
    .icon = null,
    .display_id = null,
    .app_id = null,
    .window_min_size = null,
    .tabbing_identifier = null,
    .use_display_p3 = false,
};

const fixture = @import("../macos_events/native_test.zig");
test "macwindow synthetic NSEvent first click, control click, kept press and composition end" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    var released: usize = 0;
    w.setInputHandler(try .init(a, Editor{ .view = w.view, .released = &released, .marked = .init(1, 3) }));
    const control = try fixture.mouse(1, 1 << 18, .{ .x = 6, .y = 15 }, 2);
    const plain = try fixture.mouse(1, 0, .{ .x = 6, .y = 15 }, 2);
    const up = try fixture.mouse(2, 0, .{ .x = 6, .y = 15 }, 2);
    try t.expect(send(n.Bool, w.view, "acceptsFirstMouse:", .{plain}) == n.boolean(true));
    send(void, w.view, "mouseDown:", .{control});
    try t.expect(probe.last.mouse_down.button == .right and probe.last.mouse_down.click_count == 1);
    try t.expect(w.first_mouse and !probe.last.mouse_down.modifiers.control);
    try t.expectEqual(1, probe.discard_count);
    try t.expect(!n.yes(w.view, "hasMarkedText"));
    send(void, w.view, "mouseDown:", .{plain});
    try t.expect(!w.first_mouse and probe.last.mouse_down.first_mouse);
    try t.expectEqual(185, probe.last.mouse_down.position.y.value);
    try t.expect(w.drag.down == plain and probe.visible.load(.monotonic));
    send(void, w.view, "mouseUp:", .{up});
    try t.expect(w.drag.down == null and w.drag.generation == 1);
    w.views.kept = true;
    send(void, w.view, "mouseDown:", .{plain});
    try t.expect(w.drag.down == plain);
    try t.expectEqual(3, probe.received);
    try t.expectEqual(2, probe.ime_count);
    var handler = w.takeInputHandler().?;
    handler.deinit();
    try t.expectEqual(1, released);
}

test "macwindow synthetic key equivalents, command overrides and repeat insertion" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const enter = try fixture.key(10, 1 << 20, "\r", false, 36);
    const up = try fixture.key(11, 1 << 20, "\r", false, 36);
    probe.prefer_input = true;
    try t.expect(send(n.Bool, w.view, "performKeyEquivalent:", .{enter}) == n.boolean(false));
    send(void, w.view, "keyDown:", .{enter});
    try t.expectEqual(1, probe.received);
    try t.expectEqual(0, probe.ime_count);
    send(void, w.view, "keyUp:", .{up});
    try t.expectEqual(2, probe.received);
    w.views.routing_equivalent = true;
    try t.expect(send(n.Bool, w.view, "performKeyEquivalent:", .{enter}) == n.boolean(false));
    w.views.routing_equivalent = false;
    probe.command = true;
    const arrow = try fixture.key(10, 0, "\u{f702}", false, 123);
    try t.expect(send(n.Bool, w.view, "performKeyEquivalent:", .{arrow}) == n.boolean(false));
    try t.expectEqual(1, probe.ime_count);
    try t.expectEqual(3, probe.received);
    send(void, w.view, "keyDown:", .{arrow});
    try t.expectEqual(3, probe.received);
    var released: usize = 0;
    w.setInputHandler(try .init(a, Editor{ .released = &released, .view = w.view }));
    const held = try fixture.key(10, 0, "\r", true, 36);
    send(void, w.view, "keyDown:", .{held});
    var handler = w.takeInputHandler().?;
    var editor = handler.take(Editor).?;
    defer editor.deinit();
    try t.expectEqualStrings("\n", editor.copied[0..editor.length]);
    try t.expectEqual(1, probe.ime_count);
    try t.expectEqual(4, probe.received);
}

test "macwindow Control+Option dispatches bindings before inserting layout text exactly once" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    var released: usize = 0;
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const flags = (1 << 18) | (1 << 19);
    for ([_]struct { text: []const u8, bound: bool = false, insert: bool = false, held: bool = false }{
        .{ .text = ",", .insert = true },
        .{ .text = "a\u{301}", .insert = true, .held = true },
        .{ .text = ",", .bound = true },
        .{ .text = "a\x00b" },
    }) |case| {
        w.setInputHandler(try .init(a, Editor{ .released = &released, .view = w.view }));
        probe.prefer_input = !case.bound;
        const before = probe.received;
        const event = try fixture.keyWithText(10, flags, try n.ns(case.text), case.held, 0);
        const consumed = send(n.Bool, w.view, "performKeyEquivalent:", .{event});
        try t.expectEqual(n.boolean(case.bound or case.insert), consumed);
        send(void, w.view, "keyDown:", .{event});
        try t.expectEqual(before + 1, probe.received);
        try t.expectEqual(0, probe.ime_count);
        var handler = w.takeInputHandler().?;
        var editor = handler.take(Editor).?;
        defer editor.deinit();
        try t.expectEqual(@as(usize, @intFromBool(case.insert)), editor.edits);
        if (case.insert) {
            try t.expect(editor.replacement == null);
            try t.expectEqualStrings(case.text, editor.copied[0..editor.length]);
        }
    }
    try t.expectEqual(4, released);
}

extern fn class_getInstanceMethod(c: Id, selector: n.Sel) ?Id;
extern fn method_getImplementation(method: Id) *const anyopaque;
fn windowMethod(comptime F: type, name: [:0]const u8) *const F {
    return @ptrCast(@alignCast(method_getImplementation(class_getInstanceMethod(n.class("GPUIWindow"), n.sel(name)).?)));
}
/// An isolated NSDraggingInfo and property list. Never uses NSPasteboard.
const DragInfo = struct {
    source: ?Id = null,
    list: ?Id = null,
    fn state(obj: Id) *DragInfo {
        return n.slot(DragInfo, obj).*.?;
    }
    fn getSource(obj: Id, _: n.Sel) callconv(.c) ?Id {
        return state(obj).source;
    }
    fn files(obj: Id, _: n.Sel, kind: Id) callconv(.c) ?Id {
        std.debug.assert(kind == n.NSFilenamesPboardType);
        return state(obj).list;
    }
    fn point(_: Id, _: n.Sel) callconv(.c) n.Point {
        return .{ .x = 4, .y = 6 };
    }
    fn init(self: *DragInfo) !Id {
        const class = try n.allocate("NSObject", "ZGPUISyntheticDragInfo");
        errdefer n.objc_disposeClassPair(class);
        try n.addSlot(class);
        try n.add(class, "draggingSource", &getSource, "@@:");
        try n.add(class, "draggingPasteboard", &Host.itself, "@@:");
        try n.add(class, "propertyListForType:", &files, "@@:@");
        try n.add(class, "draggingLocation", &point, n.point_encoding ++ "@:");
        n.objc_registerClassPair(class);
        const obj = n.get(class, "new").?;
        n.slot(DragInfo, obj).* = self;
        return obj;
    }
};
test "macwindow native drag source and destination callbacks use synthetic metadata" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    var info: DragInfo = .{};
    const obj = try info.init();
    defer n.release(obj);
    const Movement = fn (Id, n.Sel, Id) callconv(.c) usize;
    const enter = windowMethod(Movement, "draggingEntered:");
    const update = windowMethod(Movement, "draggingUpdated:");
    const submit = windowMethod(fn (Id, n.Sel, Id) callconv(.c) n.Bool, "performDragOperation:");
    const exited = windowMethod(fn (Id, n.Sel, Id) callconv(.c) void, "concludeDragOperation:");
    const mask = windowMethod(fn (Id, n.Sel, Id, isize) callconv(.c) usize, "draggingSession:sourceOperationMaskForDraggingContext:");
    const ended = windowMethod(fn (Id, n.Sel, Id, n.Point, usize) callconv(.c) void, "draggingSession:endedAtPoint:operation:");
    const selector = n.sel("draggingEntered:");
    try t.expectEqual(0, enter(w.window, selector, obj));
    info.list = n.arrayOf(obj);
    try t.expectEqual(0, enter(w.window, selector, obj));
    info.list = n.string("/synthetic/not-a-list");
    try t.expectEqual(0, enter(w.window, selector, obj));
    const mixed = n.get(n.class("NSMutableArray"), "array").?;
    info.list = mixed;
    try t.expectEqual(0, enter(w.window, selector, obj));
    try t.expectEqual(0, probe.enter_count);
    n.send(void, mixed, "addObject:", .{n.string("/synthetic/alpha")});
    n.send(void, mixed, "addObject:", .{obj});
    n.send(void, mixed, "addObject:", .{n.string("/synthetic/beta")});
    try t.expectEqual(1, enter(w.window, selector, obj));
    try t.expectEqual(2, probe.enter_count);
    info.source = w.window;
    try t.expectEqual(16, update(w.window, n.sel("draggingUpdated:"), obj));
    try t.expectEqual(194, probe.last.file_drop.pending.position.y.value);
    try t.expect(submit(w.window, selector, obj) == n.boolean(true));
    try t.expect(probe.last.file_drop == .submit and w.drag.external);
    exited(w.window, selector, obj);
    try t.expect(!w.drag.external and probe.last.file_drop == .exited);
    try t.expectEqual(1, mask(w.window, selector, obj, 0));
    try t.expectEqual(17, mask(w.window, selector, obj, 1));
    try t.expectEqual(17, mask(w.window, selector, obj, 55));
    w.drag.replaceDown(obj);
    ended(w.window, selector, obj, .{}, 0);
    try t.expect(w.drag.down == null and probe.last.file_drop == .ended and w.drag.generation == 1);
    w.callbacks.input = null;
    try t.expectEqual(0, enter(w.window, selector, obj));
    try t.expect(!w.drag.external);
}

test "macwindow detached display link demand, pending drawable, transaction and late waker" {
    const pool = n.pool.init();
    defer pool.deinit();
    if (!n.atLeast(14, 0)) return error.SkipZigTest;
    const scheduler = @import("../scheduler.zig");
    var runtime = try scheduler.TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const executor = runtime.scheduler().background();
    defer executor.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    var closed = false;
    defer if (!closed) Host.teardown(w);
    w.loop = try .init(w, executor, true);
    var waker = w.frameWaker().?;
    defer waker.deinit();
    const link = &w.loop.ca.?;
    try t.expect(link.debugState().paused);
    waker.wake();
    try t.expect(link.hasPendingWake() and !link.canDrawEarly());
    link.@"resume"();
    const Count = struct {
        fn record(ctx: ?Id, opts: p.RequestFrameOptions) void {
            const state = Probe.cast(ctx);
            std.debug.assert(opts.signal_at != null);
            const expected: p.FrameRequestSource = if (state.frame_count == 0) .local_schedule else .native_callback;
            std.debug.assert(opts.signal_source == expected);
            state.frame_count += 1;
        }
    };
    w.callbacks.request_frame = Count.record;
    w.loop.afterInput(w);
    w.loop.afterInput(w);
    try t.expectEqual(1, probe.frame_count);
    w.scheduleFrame();
    send(void, link.link.target, "displayLinkFired:", .{link.link.link});
    try t.expectEqual(2, probe.frame_count);
    try t.expect(link.debugState().paused and !link.hasPendingWake());
    var scene = Scene.init(a);
    defer scene.deinit();
    const layer = n.get(n.class("CAMetalLayer"), "new").?;
    defer n.release(layer);
    send(void, layer, "setDrawableSize:", .{n.Size{ .width = 64, .height = 64 }});
    const old = w.renderer.layer;
    w.renderer.layer = layer;
    try t.expectEqual(p.DrawOutcome.deferred, try w.draw(&scene));
    try t.expectEqual(0, probe.draws);
    w.loop.transaction = true;
    try t.expectEqual(p.DrawOutcome.presented, try w.draw(&scene));
    w.loop.transaction = false;
    w.renderer.layer = old;
    try t.expectEqual(1, probe.draws);
    try runtime.scheduler().run();
    Host.teardown(w);
    closed = true;
    waker.wake();
    try t.expectEqual(1, probe.drops);
}

test "macwindow reentrant deinit in a native frame leaves renderer live through transaction cleanup" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    const Shutdown = struct {
        fn frame(ctx: ?Id, _: p.RequestFrameOptions) void {
            const state = Probe.cast(ctx);
            state.w.markClosed();
            state.w.deinit();
            std.debug.assert(state.transaction and state.drops == 0);
        }
    };
    w.callbacks.request_frame = Shutdown.frame;
    const view = n.retain(w.view);
    defer n.release(view);
    send(void, view, "displayLayer:", .{w.renderer.layer});
    try t.expect(!probe.transaction);
    try t.expect(W.live(view) == null);
    try t.expectEqual(1, probe.closes);
    try t.expectEqual(1, probe.drops);
}
test "macwindow native accessibility activates a synthetic tree and detaches retained elements" {
    const pool = n.pool.init();
    defer pool.deinit();
    const ax = @import("../a11y.zig");
    var portable = try ax.A11y.init(a, t.io, .{ .window_title = "Synthetic" });
    defer portable.deinit();
    var callbacks = portable.callbacks(null).?;
    defer callbacks.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    var closed = false;
    defer if (!closed) Host.teardown(w);
    w.a11yInit(callbacks);
    try t.expect(w.accessibility.tree == null);
    const children = n.get(w.view, "accessibilityChildren").?;
    try t.expectEqual(1, n.count(children));
    const first = n.retain(n.item(children, 0));
    defer n.release(first);
    try t.expectEqualStrings("Synthetic", n.bytes(n.get(first, "accessibilityLabel")));
    try t.expect(n.get(first, "accessibilityParent") == w.view);
    try t.expect(n.yes(first, "isAccessibilityElement"));
    try t.expect(!n.yes(first, "accessibilityPerformPress"));
    try t.expect(n.item(n.get(w.view, "accessibilityChildren").?, 0) == first);
    portable.syncActiveFlag();
    try t.expect(portable.isActive());
    Host.teardown(w);
    closed = true;
    try t.expect(!n.yes(first, "isAccessibilityElement"));
    try t.expect(n.get(first, "accessibilityParent") == null);
}

test "macwindow sibling attachment may be released by NSView during final teardown" {
    const pool = n.pool.init();
    defer pool.deinit();
    const Observer = struct {
        sibling: ?api.Attachment,
        fn willMove(view: Id, cmd: n.Sel, parent: ?Id) callconv(.c) void {
            if (parent == null) {
                if (n.slot(@This(), view).*) |self| {
                    if (self.sibling) |*token| token.deinit();
                    self.sibling = null;
                }
            }
            n.super(void, view, n.class("NSView"), cmd, .{parent});
        }
    };
    const class = try n.allocate("NSView", "ZGPUIOffscreenDetachObserver");
    try n.addSlot(class);
    try n.add(class, "viewWillMoveToSuperview:", &Observer.willMove, "v@:@");
    n.objc_registerClassPair(class);
    const first = n.get(n.class("NSView"), "new").?;
    defer n.release(first);
    const second = n.get(class, "new").?;
    defer n.release(second);
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    var state = Observer{ .sibling = try w.attachNativeView(.FIRST, first) };
    defer if (state.sibling) |*token| token.deinit();
    n.slot(Observer, second).* = &state;
    defer n.slot(Observer, second).* = null;
    var token = try w.attachNativeView(.forTest(1), second);
    defer token.deinit();
    Host.teardown(w);
    try t.expect(state.sibling == null);
    try t.expect(n.get(first, "superview") == null and n.get(second, "superview") == null);
    try t.expectEqual(1, probe.drops);
}

test "macwindow synthetic NSScreen metadata, lossy paths and archive filtering" {
    const pool = n.pool.init();
    defer pool.deinit();
    try root.registerClasses(null);
    const Screen = struct {
        dict: ?Id = null,
        fn description(obj: Id, _: n.Sel) callconv(.c) ?Id {
            return n.slot(@This(), obj).*.?.dict;
        }
    };
    const c = try n.allocate("NSObject", "ZGPUISyntheticScreen");
    try n.addSlot(c);
    try n.add(c, "deviceDescription", &Screen.description, "@@:");
    n.objc_registerClassPair(c);
    const obj = n.get(c, "new").?;
    defer n.release(obj);
    var screen = Screen{};
    n.slot(Screen, obj).* = &screen;
    try t.expect(root.displayIdForScreen(null) == null);
    try t.expect(root.displayIdForScreen(obj) == null);
    screen.dict = n.get(n.class("NSMutableDictionary"), "dictionary").?;
    try t.expect(root.displayIdForScreen(obj) == null);
    const number = send(Id, n.class("NSNumber"), "numberWithUnsignedInt:", .{@as(u32, 0xf0000001)});
    send(void, screen.dict.?, "setObject:forKey:", .{ number, n.string("NSScreenNumber") });
    try t.expectEqual(@as(?u32, 0xf0000001), root.displayIdForScreen(obj));
    const utf8 = try n.displayPath(t.failing_allocator, "path/🌐\x00x");
    try t.expectEqualStrings("path/🌐\x00x", n.bytes(utf8));
    try t.expectEqualStrings("�x�", n.bytes(try n.displayPath(a, "\xffx\xe2\x82")));
    try t.expectError(error.OutOfMemory, n.displayPath(t.failing_allocator, "\xff"));
    const delegate = n.get(n.class("GPUIWindowStateArchiverDelegate"), "new").?;
    defer n.release(delegate);
    const view = n.get(n.class("NSView"), "new").?;
    defer n.release(view);
    try t.expect(send(?Id, delegate, "archiver:willEncodeObject:", .{ obj, view }) == null);
    try t.expect(send(?Id, delegate, "archiver:willEncodeObject:", .{ obj, utf8 }) == utf8);
}

test "macwindow delegate veto, tab callback replacement, visibility and late delivery" {
    const pool = n.pool.init();
    defer pool.deinit();
    const Delegate = struct {
        fn veto(_: ?Id) bool {
            return false;
        }
        fn next(ctx: ?Id) void {
            const probe = Probe.cast(ctx);
            probe.received += 1;
            probe.w.callbacks.select_next_tab = previous;
            std.debug.assert(probe.w.emit("select_next_tab", .{}) == null);
        }
        fn previous(ctx: ?Id) void {
            Probe.cast(ctx).received += 10;
        }
        fn visibility(ctx: ?Id, value: p.WindowVisibility) void {
            std.debug.assert(value == .hidden);
            Probe.cast(ctx).received += 100;
        }
    };
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    w.setCallbacks(.{
        .context = &probe,
        .should_close = Delegate.veto,
        .select_next_tab = Delegate.next,
        .select_previous_tab = Delegate.previous,
        .visibility_change = Delegate.visibility,
    });
    const should = windowMethod(fn (Id, n.Sel, ?Id) callconv(.c) n.Bool, "windowShouldClose:");
    try t.expect(should(w.window, n.sel("windowShouldClose:"), null) == n.boolean(false));
    const Action = fn (Id, n.Sel, ?Id) callconv(.c) void;
    const next = windowMethod(Action, "selectNextTab:");
    next(w.window, n.sel("selectNextTab:"), null);
    next(w.window, n.sel("selectNextTab:"), null);
    windowMethod(Action, "selectPreviousTab:")(w.window, n.sel("selectPreviousTab:"), null);
    try t.expectEqual(21, probe.received);
    const notify: tasks.Operation = .visibility;
    notify.run(w);
    w.last_visibility = .visible;
    notify.run(w);
    notify.run(w);
    try t.expectEqual(121, probe.received);
    w.markClosed();
    next(w.window, n.sel("selectNextTab:"), null);
    try t.expect(should(w.window, n.sel("windowShouldClose:"), null) == n.boolean(true));
    try t.expectEqual(121, probe.received);
}

test "macwindow AX text bridges UTF-16, reversed selection, editor units and stable native identity" {
    const pool = n.pool.init();
    defer pool.deinit();
    const ax = @import("../a11y.zig");
    var portable = try ax.A11y.init(a, t.io, .{});
    defer portable.deinit();
    var callbacks = portable.callbacks(null).?;
    defer callbacks.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    w.a11yInit(callbacks);
    const first = n.item(n.get(w.view, "accessibilityChildren").?, 0);
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame(null, .{});
    var field = ax.Node.init(.multiline_text_input);
    field.text_selection = .{
        .anchor = .{ .node = 93, .character_index = 1 },
        .focus = .{ .node = 92, .character_index = 1 },
    };
    field.addAction(.set_text_selection);
    field.addAction(.replace_selected_text);
    try t.expect(try builder.push(91, field));
    try t.expect(try builder.pushLeaf(92, try ax.Node.textRun("A🌐\r\n", .{ .character_lengths = &.{ 1, 4, 2 } })));
    try t.expect(try builder.pushLeaf(93, try ax.Node.textRun("e\u{301}!", .{ .character_lengths = &.{ 3, 1 } })));
    try builder.pop();
    var update = try builder.finalize();
    defer update.deinit();
    {
        w.allocator = t.failing_allocator;
        defer w.allocator = a;
        try t.expectError(error.OutOfMemory, w.a11yTreeUpdate(update));
        try t.expectEqual(0, n.count(n.get(first, "accessibilityChildren").?));
    }
    try w.a11yTreeUpdate(update);
    try t.expectEqual(first, n.item(n.get(w.view, "accessibilityChildren").?, 0));
    const obj = n.retain(n.item(n.get(first, "accessibilityChildren").?, 0));
    defer n.release(obj);
    try t.expectEqualStrings("AXTextArea", n.bytes(n.get(obj, "accessibilityRole")));
    try t.expectEqualStrings("A🌐\r\ne\u{301}!", n.bytes(n.get(obj, "accessibilityValue")));
    try t.expectEqualStrings("🌐\r\ne\u{301}", n.bytes(n.get(obj, "accessibilitySelectedText")));
    try t.expectEqual(n.Range{ .location = 1, .length = 6 }, send(n.Range, obj, "accessibilitySelectedTextRange", .{}));
    try t.expectEqual(8, send(isize, obj, "accessibilityNumberOfCharacters", .{}));
    try t.expectEqual(1, send(isize, obj, "accessibilityLineForIndex:", .{@as(isize, 5)}));
    try t.expectEqual(n.Range{ .location = 5, .length = 3 }, send(n.Range, obj, "accessibilityRangeForLine:", .{@as(isize, 1)}));
    try t.expect(send(?Id, obj, "accessibilityStringForRange:", .{n.Range{ .location = 8, .length = 1 }}) == null);
    try t.expectEqualStrings("🌐", n.bytes(send(?Id, obj, "accessibilityStringForRange:", .{n.Range{ .location = 1, .length = 2 }})));
    const start = callbacks.state.events.items.len;
    send(void, obj, "setAccessibilitySelectedTextRange:", .{n.Range{ .location = 2, .length = 4 }});
    send(void, obj, "setAccessibilitySelectedText:", .{n.string("new")});
    send(void, obj, "setAccessibilitySelectedTextRange:", .{n.Range{ .location = 0, .length = 20 }});
    const queued = callbacks.state.events.items[start..];
    try t.expectEqual(2, queued.len);
    try t.expectEqual(91, queued[0].action.target_node);
    const sel = queued[0].action.data.?.set_text_selection;
    try t.expectEqual(ax.TextPosition{ .node = 92, .character_index = 1 }, sel.anchor);
    try t.expectEqual(ax.TextPosition{ .node = 93, .character_index = 1 }, sel.focus);
    try t.expectEqualStrings("new", queued[1].action.data.?.value);
    try builder.beginFrame(null, .{});
    var empty = try builder.finalize();
    defer empty.deinit();
    try w.a11yTreeUpdate(empty);
    try t.expect(n.get(obj, "accessibilityValue") == null);
    try t.expect(!n.yes(obj, "isAccessibilityElement"));
}

test "macwindow failed open consumes the renderer before creating NSApplication or a window" {
    const pool = n.pool.init();
    defer pool.deinit();
    const scheduler = @import("../scheduler.zig");
    var runtime = try scheduler.TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const executor = runtime.scheduler().background();
    defer executor.deinit();
    var probe: Probe = .{};
    const options = root.Options{
        .io = t.io,
        .background_executor = executor,
        .cursor_visible = &probe.visible,
    };
    var params = window_params;
    params.kind = .{ .layer_shell = .{} };
    try t.expectError(error.UnsupportedWindowKind, W.openMetal(TestMetal, a, @fromBackingInt(0), &params, options, &probe));
    try t.expectEqual(1, probe.drops);
    const renderer = try root.Renderer.init(TestMetal, a, &probe, false);
    try t.expectError(error.OutOfMemory, W.open(t.failing_allocator, @fromBackingInt(0), &window_params, options, renderer));
    try t.expectEqual(2, probe.drops);
}

test "macwindow focused native key routing lets GPUI claim a release and the child perform equivalents" {
    const pool = n.pool.init();
    defer pool.deinit();
    const Child = struct {
        claim: bool = true,
        offers: usize = 0,
        equivalents: usize = 0,
        fn offer(ctx: Id, _: interactive.KeyDownEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.offers += 1;
            return self.claim;
        }
        fn perform(obj: Id, _: n.Sel, _: Id) callconv(.c) n.Bool {
            n.slot(@This(), obj).*.?.equivalents += 1;
            return n.boolean(true);
        }
        fn miss(_: Id, _: root.Point) ?api.NativeViewId {
            return null;
        }
    };
    const c = try n.allocate("NSView", "ZGPUIOffscreenKeyTarget");
    try n.addSlot(c);
    try n.add(c, "performKeyEquivalent:", &Child.perform, n.b ++ "@:@");
    n.objc_registerClassPair(c);
    const view = n.get(c, "new").?;
    defer n.release(view);
    var child: Child = .{};
    n.slot(Child, view).* = &child;
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const backend = w.standaloneNativeViewBackend();
    backend.set_callbacks.?(w, .{
        .context = &child,
        .hit_test_native_view = Child.miss,
        .key_down_before_native_view = Child.offer,
        .on_native_view_focused = Hit.focus,
    });
    var token = try w.attachNativeView(.FIRST, view);
    defer token.deinit();
    try backend.present.?(w, &.{paint(0)});
    w.setFocusedNativeView(.FIRST);
    try t.expect(probe.first == view);
    const down = try fixture.key(10, 1 << 20, "\r", false, 36);
    const up = try fixture.key(11, 1 << 20, "\r", false, 36);
    const event = windowMethod(fn (Id, n.Sel, Id) callconv(.c) void, "sendEvent:");
    const equivalent = windowMethod(fn (Id, n.Sel, Id) callconv(.c) n.Bool, "performKeyEquivalent:");
    event(w.window, n.sel("sendEvent:"), down);
    try t.expect(w.views.taken.isSet(36));
    try t.expectEqual(1, child.offers);
    // An intervening focus change must not lose the key-up.
    w.setFocusedNativeView(null);
    event(w.window, n.sel("sendEvent:"), up);
    try t.expect(!w.views.taken.isSet(36));
    try t.expectEqual(1, probe.received);
    w.setFocusedNativeView(.FIRST);
    try t.expect(equivalent(w.window, n.sel("performKeyEquivalent:"), down) == n.boolean(true));
    try t.expectEqual(0, child.equivalents);
    event(w.window, n.sel("sendEvent:"), up);
    try t.expectEqual(2, probe.received);
    child.claim = false;
    try t.expect(equivalent(w.window, n.sel("performKeyEquivalent:"), down) == n.boolean(true));
    try t.expectEqual(1, child.equivalents);
    try t.expectEqual(3, child.offers);
    w.views.delivering_key = true;
    try t.expect(equivalent(w.window, n.sel("performKeyEquivalent:"), down) == n.boolean(true));
    try t.expectEqual(2, child.equivalents);
    try t.expectEqual(3, child.offers);
    try t.expect(!w.views.routing_equivalent);
}

test "macwindow debugger preserves the native frame source and visibility JSON schema" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    w.last_visibility = .hidden;
    var debug = w.debugState();
    const cv = try std.json.Stringify.valueAlloc(a, debug, .{});
    defer a.free(cv);
    try t.expect(std.mem.find(u8, cv, "\"frame_source\":{\"kind\":\"CVDisplayLink\",\"attached\":false}") != null);
    try t.expect(std.mem.find(u8, cv, "\"last_reported_visibility\":\"Hidden\"") != null);
    try t.expect(std.mem.find(u8, cv, "\"cached_style\":\"Arrow\"") != null);
    debug.frame_source = .{ .ca = .{ .attached = true, .active = true, .paused = false, .woken = false } };
    const ca = try std.json.Stringify.valueAlloc(a, debug, .{});
    defer a.free(ca);
    try t.expect(std.mem.find(u8, ca, "\"frame_source\":{\"kind\":\"CADisplayLink\",\"attached\":true") != null);
}

test "macwindow synthetic titlebar restores button frames on fullscreen failure and exit" {
    const pool = n.pool.init();
    defer pool.deinit();
    var probe: Probe = .{};
    const w = try Host.init(&probe);
    defer Host.teardown(w);
    const bar = n.get(n.class("NSView"), "new").?;
    defer n.release(bar);
    const group = n.get(n.class("NSView"), "new").?;
    defer n.release(group);
    send(void, bar, "addSubview:", .{group});
    const original = n.Rect{ .origin = .{ .y = 160 }, .size = .{ .width = 400, .height = 40 } };
    send(void, bar, "setFrame:", .{original});
    for (&probe.buttons, 0..) |*entry, i| {
        const rect = n.Rect{
            .origin = .{ .x = 6 + @as(f64, @floatFromInt(i * 19)), .y = 3 },
            .size = .{ .width = 12, .height = 12 },
        };
        const button = send(Id, n.alloc("NSView"), "initWithFrame:", .{rect});
        defer n.release(button);
        send(void, group, "addSubview:", .{button});
        entry.* = button;
    }
    w.setNativeTitlebarVisibility(false);
    try t.expect(n.yes(bar, "isHidden"));
    w.setNativeTitlebarVisibility(true);
    try t.expect(!n.yes(bar, "isHidden"));
    w.chrome.transparent = true;
    w.setTrafficLightPosition(.init(.init(11), .init(8)));
    const moved = n.frame(bar);
    try t.expectEqual(172, moved.origin.y);
    try t.expectEqual(28, moved.size.height);
    try t.expectEqual(n.Point{ .x = 49, .y = 8 }, n.frame(probe.buttons[2]).origin);
    const Notify = fn (Id, n.Sel, ?Id) callconv(.c) void;
    const enter = windowMethod(Notify, "windowWillEnterFullScreen:");
    const leave = windowMethod(Notify, "windowWillExitFullScreen:");
    enter(w.window, n.sel("windowWillEnterFullScreen:"), null);
    try t.expectEqual(original, n.frame(bar));
    windowMethod(Notify, "windowDidFailToEnterFullScreen:")(w.window, n.sel("windowDidFailToEnterFullScreen:"), null);
    try t.expectEqual(moved, n.frame(bar));
    if (n.atLeast(15, 3)) try t.expect(probe.transparent);
    enter(w.window, n.sel("windowWillEnterFullScreen:"), null);
    probe.fullscreen = true;
    try t.expect(w.windowBounds() == .fullscreen);
    try t.expect(!probe.transparent);
    leave(w.window, n.sel("windowWillExitFullScreen:"), null);
    try t.expectEqual(moved, n.frame(bar));
    windowMethod(Notify, "windowDidFailToExitFullScreen:")(w.window, n.sel("windowDidFailToExitFullScreen:"), null);
    try t.expectEqual(original, n.frame(bar));
    leave(w.window, n.sel("windowWillExitFullScreen:"), null);
    probe.fullscreen = false;
    windowMethod(Notify, "windowDidExitFullScreen:")(w.window, n.sel("windowDidExitFullScreen:"), null);
    try t.expectEqual(moved, n.frame(bar));
    try t.expect(w.windowBounds() == .windowed);
    try w.setBackgroundAppearance(.transparent);
    try t.expect(!probe.solid and !n.yes(w.renderer.layer, "isOpaque"));
    try w.setBackgroundAppearance(.@"opaque");
    try t.expect(probe.solid and n.yes(w.renderer.layer, "isOpaque"));
}
