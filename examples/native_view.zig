//! A native WKWebView, GPUI palette and resizable sidebar. Zig rewrite under
//! Apache-2.0 of crates/gpui/examples/native_view.rs and the window adapter
//! in crates/gpui/src/window/native_view.rs at 8033604e6b36.
//! Only desktop mode loads WebKit. Virtual windows exercise the same GPUI
//! attachment, scene, hit-testing, key reservation and focus paths with an
//! in-memory page. Both HTML documents are local.
const std = @import("std");
const builtin = @import("builtin");
const gpui = @import("zgpui");
const ui = @import("view_example/support.zig");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Native = gpui.native_view;
const ViewId = gpui.NativeViewId;
const px = gpui.px;
const rgb = gpui.rgb;
const TogglePalette = gpui.UnitAction("native_view_example::TogglePalette");
const DismissPalette = gpui.UnitAction("native_view_example::DismissPalette");
const mac = builtin.os.tag == .macos;

const report_background: [:0]const u8 =
    \\(function () {
    \\  let reported = null;
    \\  let scheduled = false;
    \\  function report() {
    \\    scheduled = false;
    \\    const transparent = "rgba(0, 0, 0, 0)";
    \\    let color = getComputedStyle(document.body).backgroundColor;
    \\    if (color === transparent) {
    \\      color = getComputedStyle(document.documentElement).backgroundColor;
    \\    }
    \\    if (color === transparent) {
    \\      color = "rgb(255, 255, 255)";
    \\    }
    \\    if (color !== reported) {
    \\      reported = color;
    \\      window.webkit.messageHandlers.background.postMessage(color);
    \\    }
    \\  }
    \\  function schedule() {
    \\    if (!scheduled) {
    \\      scheduled = true;
    \\      requestAnimationFrame(report);
    \\    }
    \\  }
    \\  report();
    \\  window.addEventListener("load", schedule);
    \\  const observer = new MutationObserver(schedule);
    \\  observer.observe(document.documentElement, { attributes: true });
    \\  observer.observe(document.body, { attributes: true });
    \\  observer.observe(document.head, { attributes: true, childList: true, subtree: true });
    \\  matchMedia("(prefers-color-scheme: dark)").addEventListener("change", schedule);
    \\  for (const element of [document.documentElement, document.body]) {
    \\    element.addEventListener("transitionend", schedule);
    \\  }
    \\})();
;

const other_page: [:0]const u8 =
    \\<!doctype html>
    \\<html>
    \\  <body style="font: 15px -apple-system; margin: 24px; color: #eee; background: #204060">
    \\    <h2>Another page</h2>
    \\    <p><input placeholder="Type here" size="36" /></p>
    \\  </body>
    \\</html>
;

const page: [:0]const u8 =
    \\<!doctype html>
    \\<html>
    \\  <body style="font: 15px -apple-system; margin: 24px; color: #222; background: #fdf6e3">
    \\    <h2>A live WKWebView</h2>
    \\    <p>
    \\      <input placeholder="Type here, then press cmd-shift-p" size="36" autofocus />
    \\    </p>
    \\    <p><textarea rows="3" cols="38">A textarea with some text to select.</textarea></p>
    \\    <p contenteditable style="border: 1px solid #999; padding: 6px">An editable paragraph.</p>
    \\    <p><a href="#kept">A link, for the pointing-hand cursor</a></p>
    \\    <p id="kept">This page keeps cmd-k for itself.</p>
    \\    <button onclick="this.textContent = 'Clicked ' + (++window.clicks || (window.clicks = 1))">
    \\      A page button
    \\    </button>
    \\    <button onclick="document.body.style.background = window.dark ? '#fdf6e3' : '#30343a'; document.body.style.color = window.dark ? '#222' : '#ddd'; window.dark = !window.dark">
    \\      Toggle the page's colors
    \\    </button>
    \\    <script>
    \\      document.addEventListener("keydown", (event) => {
    \\        if (event.metaKey && event.key === "k") {
    \\          event.preventDefault();
    \\          window.keptCount = (window.keptCount || 0) + 1;
    \\          document.getElementById("kept").textContent =
    \\            "This page kept cmd-k " + window.keptCount + " times.";
    \\        }
    \\      });
    \\      for (let line = 1; line <= 60; line++) {
    \\        const paragraph = document.createElement("p");
    \\        paragraph.textContent = "Scrollable line " + line;
    \\        document.body.appendChild(paragraph);
    \\      }
    \\    </script>
    \\  </body>
    \\</html>
;

/// Only system AppKit/WebKit selectors cross this boundary. A fixed C
/// prototype is required for each selector on Apple Silicon.
pub const Cocoa = struct {
    pub const Id = *anyopaque;
    const Sel = *opaque {};
    pub const Rect = extern struct {
        origin: extern struct { x: f64 = 0, y: f64 = 0 } = .{},
        size: extern struct { width: f64, height: f64 },
    };
    pub const Bool = if (builtin.cpu.arch == .x86_64) i8 else bool;
    pub fn boolean(value: bool) Bool {
        return if (Bool == bool) value else @intFromBool(value);
    }
    extern fn objc_getClass([*:0]const u8) ?Id;
    extern fn objc_allocateClassPair(Id, [*:0]const u8, usize) ?Id;
    extern fn objc_disposeClassPair(Id) void;
    extern fn objc_registerClassPair(Id) void;
    extern fn sel_registerName([*:0]const u8) Sel;
    extern fn class_addMethod(Id, Sel, *const anyopaque, [*:0]const u8) bool;
    extern fn class_addIvar(Id, [*:0]const u8, usize, u8, [*:0]const u8) bool;
    extern fn class_getInstanceVariable(Id, [*:0]const u8) ?Id;
    extern fn object_getClass(Id) Id;
    extern fn ivar_getOffset(Id) isize;
    extern fn objc_msgSend() void;
    extern fn objc_msgSend_stret() void;
    extern fn objc_release(Id) void;
    pub const release = objc_release;

    pub fn class(name: [:0]const u8) !Id {
        return objc_getClass(name.ptr) orelse error.MissingFrameworkClass;
    }
    pub inline fn send(comptime R: type, receiver: Id, comptime selector: [:0]const u8, args: anytype) R {
        const Fn = switch (args.len) {
            0 => fn (Id, Sel) callconv(.c) R,
            1 => fn (Id, Sel, @TypeOf(args[0])) callconv(.c) R,
            2 => fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
            3 => fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.c) R,
            else => @compileError("unexpected selector arity"),
        };
        const f: *const Fn = @ptrCast(if (R == Rect and builtin.cpu.arch == .x86_64) &objc_msgSend_stret else &objc_msgSend);
        return @call(.auto, f, .{ receiver, sel_registerName(selector.ptr) } ++ args);
    }
    pub fn string(value: [:0]const u8) !Id {
        return send(?Id, try class("NSString"), "stringWithUTF8String:", .{value.ptr}) orelse error.StringCreationFailed;
    }
    pub fn create(cls: Id) !Id {
        return send(?Id, cls, "new", .{}) orelse error.ObjectCreationFailed;
    }
    fn newWebView() !Id {
        // NSBundle loads the system framework once for the process. No
        // extra framework flags are required in the example runner.
        if (objc_getClass("WKWebView") == null) {
            const path = try string("/System/Library/Frameworks/WebKit.framework");
            const framework = send(?Id, try class("NSBundle"), "bundleWithPath:", .{path}) orelse return error.WebKitUnavailable;
            if (send(Bool, framework, "load", .{}) == boolean(false)) return error.WebKitUnavailable;
        }
        return create(try class("WKWebView"));
    }

    const reporter_class = "ZgpuiExampleBackgroundReporter";
    fn reporterClass() !Id {
        if (objc_getClass(reporter_class)) |cls| return cls;
        const cls = objc_allocateClassPair(try class("NSObject"), reporter_class, 0) orelse return error.ClassCreationFailed;
        errdefer objc_disposeClassPair(cls);
        if (!class_addIvar(cls, "target", @sizeOf(Id), @ctz(@as(usize, @alignOf(Id))), "^v")) return error.IvarCreationFailed;
        if (!class_addMethod(cls, sel_registerName("userContentController:didReceiveScriptMessage:"), &received, "v@:@@")) return error.MethodCreationFailed;
        objc_registerClassPair(cls);
        return cls;
    }
    fn target(reporter: Id) *?*Reporter {
        const ivar = class_getInstanceVariable(object_getClass(reporter), "target").?;
        return @ptrFromInt(@intFromPtr(reporter) + @as(usize, @intCast(ivar_getOffset(ivar))));
    }
    fn received(obj: Id, _: Sel, _: Id, message: Id) callconv(.c) void {
        const reporter = target(obj).* orelse return;
        const body = send(?Id, message, "body", .{}) orelse return;
        if (send(Bool, body, "isKindOfClass:", .{class("NSString") catch return}) == boolean(false)) return;
        const text = send(?[*:0]const u8, body, "UTF8String", .{}) orelse return;
        if (parseCssColor(std.mem.span(text))) |color| reporter.view.setBackground(color);
    }
    // WebKit posts on the main thread. Clear the borrowed slot before
    // unregistering, including on failure and while callbacks are in flight.
    const Reporter = struct {
        allocator: std.mem.Allocator,
        object: Id,
        controller: Id,
        name: Id,
        view: gpui.NativeView,
        fn init(a: std.mem.Allocator, web: Id, view: gpui.NativeView) !*Reporter {
            const cfg = send(Id, web, "configuration", .{});
            const controller = send(Id, cfg, "userContentController", .{});
            const source = try string(report_background);
            const script_alloc = send(?Id, try class("WKUserScript"), "alloc", .{}) orelse return error.ObjectCreationFailed;
            const script = send(?Id, script_alloc, "initWithSource:injectionTime:forMainFrameOnly:", .{ source, @as(isize, 1), boolean(true) }) orelse return error.ObjectCreationFailed;
            defer release(script);
            const disabled = send(Id, try class("NSNumber"), "numberWithBool:", .{boolean(false)});
            send(void, web, "setValue:forKey:", .{ disabled, try string("drawsBackground") });
            const reporter = try create(try reporterClass());
            errdefer release(reporter);
            const name = send(Id, try string("background"), "copy", .{});
            errdefer release(name);
            const self = try a.create(Reporter);
            self.* = .{ .allocator = a, .object = reporter, .controller = controller, .name = name, .view = view.clone() };
            target(reporter).* = self;
            send(void, controller, "addUserScript:", .{script});
            send(void, controller, "addScriptMessageHandler:name:", .{ reporter, name });
            return self;
        }
        fn deinit(self: *Reporter) void {
            target(self.object).* = null;
            send(void, self.controller, "removeScriptMessageHandlerForName:", .{self.name});
            release(self.object);
            release(self.name);
            self.view.deinit();
            self.allocator.destroy(self);
        }
    };
};

fn parseCssColor(text: []const u8) ?gpui.Rgba {
    const start = std.mem.findScalar(u8, text, '(') orelse return null;
    if (text[text.len - 1] != ')') return null;
    var it = std.mem.splitScalar(u8, text[start + 1 .. text.len - 1], ',');
    var rgb_values: [3]f32 = undefined;
    for (&rgb_values) |*component| {
        const part = std.mem.trim(u8, it.next() orelse return null, " \t\n\r");
        component.* = (std.fmt.parseFloat(f32, part) catch return null) / 255;
    }
    return .{ .r = rgb_values[0], .g = rgb_values[1], .b = rgb_values[2], .a = 1 };
}

/// A virtual attachment has the same ownership contract as an NSView. The
/// headless platform never receives a synthetic pointer as an AppKit object.
const Fixture = struct {
    allocator: std.mem.Allocator,
    attachment: ?Native.Attachment = null,
    id: ?ViewId = null,
    focused: bool = false,
    document: []const u8 = "",
    fn init(w: *Window) !gpui.NativeView {
        if (w.native_views == null) try w.installNativeViewAdapter(.{
            .context = w,
            .attach_native_view = attach,
            .set_focused_native_view = focus,
        });
        const self = try w.allocator.create(Fixture);
        errdefer w.allocator.destroy(self);
        self.* = .{ .allocator = w.allocator };
        return w.attachNativeView(self);
    }
    fn attach(raw: ?*anyopaque, id: ViewId, object: *anyopaque) !Native.Attachment {
        const w: *Window = @ptrCast(@alignCast(raw.?));
        const self: *Fixture = @ptrCast(@alignCast(object));
        if (self.id != null) return error.InvalidNativeView;
        const host = w.host.?;
        if (builtin.is_test and w.app.isTest() and !host.native.impl.has("windowHandle"))
            self.attachment = host.native.attachNativeView(id, object);
        self.id = id;
        return .{ .context = self, .release = release };
    }
    fn release(raw: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.attachment) |*token| token.deinit();
        self.allocator.destroy(self);
    }
    fn focus(raw: ?*anyopaque, id: ?ViewId) void {
        const w: *Window = @ptrCast(@alignCast(raw.?));
        for (w.native_views.?.views.items) |state| {
            const self: *Fixture = @ptrCast(@alignCast(state.attachment.context));
            self.focused = if (id) |current| state.id.eql(current) else false;
        }
        if (w.host) |host| {
            if (builtin.is_test and w.app.isTest() and !host.native.impl.has("windowHandle"))
                host.native.setFocusedNativeView(id);
        }
    }
};

/// Owns both the native GPUI handle and the independent WebKit reference.
pub const Web = struct {
    native: gpui.NativeView,
    object: ?Cocoa.Id,
    reporter: ?*Cocoa.Reporter = null,

    pub fn init(w: *Window, headless: bool, document: [:0]const u8, track_color: bool) !Web {
        const object = if (mac and !headless) try Cocoa.newWebView() else null;
        errdefer if (mac) {
            if (object) |obj| Cocoa.release(obj);
        };
        var native = if (object) |obj| try w.attachNativeView(obj) else try Fixture.init(w);
        errdefer native.deinit();
        var web = Web{ .native = native, .object = object };
        if (mac and object != null and track_color) web.reporter = try Cocoa.Reporter.init(w.allocator, object.?, native);
        errdefer if (mac) {
            if (web.reporter) |reporter| reporter.deinit();
        };
        try web.load(document);
        return web;
    }
    pub fn deinit(self: *Web) void {
        if (mac) if (self.reporter) |reporter| reporter.deinit();
        self.native.deinit();
        if (mac) if (self.object) |obj| Cocoa.release(obj);
    }
    pub fn fixture(self: *const Web) *Fixture {
        std.debug.assert(self.object == null);
        return @ptrCast(@alignCast(self.native.state.attachment.context));
    }
    fn load(self: *const Web, document: [:0]const u8) !void {
        if (mac) if (self.object) |object| {
            _ = Cocoa.send(?Cocoa.Id, object, "loadHTMLString:baseURL:", .{ try Cocoa.string(document), @as(?Cocoa.Id, null) }) orelse return error.CannotLoadDocument;
            return;
        };
        self.fixture().document = document;
        if (std.mem.eql(u8, document, page)) self.native.setBackground(parseCssColor("rgb(253, 246, 227)").?);
        if (std.mem.eql(u8, document, other_page)) self.native.setBackground(parseCssColor("rgb(32, 64, 96)").?);
    }
    pub fn mount(self: *const Web, a: std.mem.Allocator) !Div {
        var container = (try Div.init(a)).id("native-page").role(.web_view).ariaLabel("Web page");
        try self.native.mount(&container);
        return container;
    }
};

const Example = struct {
    const Cx = gpui.Context(Example);
    allocator: std.mem.Allocator,
    web: Web,
    showing_other_page: bool = false,
    visible: bool = true,
    width: gpui.Pixels = px(240),
    resizing: bool = false,
    text_focus: gpui.FocusHandle,
    text: std.ArrayList(u8) = .empty,
    palette_focus: gpui.FocusHandle,
    palette_text: std.ArrayList(u8) = .empty,
    clicks: usize = 0,
    previous: ?gpui.FocusHandle = null,
    leftover: std.ArrayList([]u8) = .empty,

    const Builder = struct {
        headless: bool,
        pub fn call(self: *const Builder, w: *Window, cx: *App) !gpui.Entity(Example) {
            var web = try Web.init(w, self.headless, page, true);
            errdefer web.deinit();
            try web.native.reserveAction(TogglePalette);
            var text = try cx.focusHandle();
            errdefer text.deinit();
            var palette_handle = try cx.focusHandle();
            errdefer palette_handle.deinit();
            return cx.create(Example{ .allocator = cx.allocator, .web = web, .text_focus = text, .palette_focus = palette_handle });
        }
    };
    pub fn deinit(self: *Example) void {
        if (self.previous) |*old| old.deinit();
        self.text_focus.deinit();
        self.palette_focus.deinit();
        self.text.deinit(self.allocator);
        self.palette_text.deinit(self.allocator);
        for (self.leftover.items) |key| self.allocator.free(key);
        self.leftover.deinit(self.allocator);
        self.web.deinit();
    }
    fn toggle(self: *Example, _: *const TogglePalette, w: *Window, cx: *Cx) !void {
        if (self.previous != null) return self.dismiss(&.{}, w, cx);
        var previous = w.focus_state.focused() orelse self.text_focus.clone();
        errdefer previous.deinit();
        try w.focus(&self.palette_focus, cx.app);
        self.previous = previous;
        cx.notify();
    }
    fn dismiss(self: *Example, _: *const DismissPalette, w: *Window, cx: *Cx) !void {
        var previous = self.previous orelse return;
        try w.focus(&previous, cx.app);
        self.previous = null;
        previous.deinit();
        cx.notify();
    }
    fn outside(self: *Example, _: *const gpui.MouseDownEvent, w: *Window, cx: *Cx) !void {
        try self.dismiss(&.{}, w, cx);
    }
    fn keyboard(self: *Example, event: *const gpui.KeyDownEvent, w: *Window, cx: *Cx) !void {
        var focus = self.web.native.focusHandle({});
        defer focus.deinit();
        if (!w.isFocused(focus.id)) return;
        const name = try event.keystroke.unparse(self.allocator, .mac);
        errdefer self.allocator.free(name);
        try self.leftover.append(self.allocator, name);
        if (self.leftover.items.len > 8) self.allocator.free(self.leftover.orderedRemove(0));
        cx.notify();
    }
    fn typePalette(self: *Example, event: *const gpui.KeyDownEvent, _: *Window, cx: *Cx) !void {
        try self.palette_text.appendSlice(self.allocator, event.keystroke.key_char orelse return);
        cx.notify();
    }
    fn typeBox(self: *Example, event: *const gpui.KeyDownEvent, _: *Window, cx: *Cx) !void {
        try self.text.appendSlice(self.allocator, event.keystroke.key_char orelse return);
        cx.notify();
    }
    fn focusBox(self: *Example, _: *const gpui.ClickEvent, w: *Window, cx: *Cx) !void {
        try w.focus(&self.text_focus, cx.app);
    }
    fn clicked(self: *Example, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.clicks += 1;
        cx.notify();
    }
    fn visibility(self: *Example, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.visible = !self.visible;
        cx.notify();
    }
    fn navigate(self: *Example, _: *const gpui.ClickEvent, _: *Window, _: *Cx) !void {
        try self.web.load(if (self.showing_other_page) page else other_page);
        self.showing_other_page = !self.showing_other_page;
    }
    fn startResize(self: *Example, _: *const gpui.MouseDownEvent, _: *Window, cx: *Cx) !void {
        self.resizing = true;
        cx.notify();
    }
    fn resize(self: *Example, event: *const gpui.MouseMoveEvent, _: *Window, cx: *Cx) !void {
        self.width = px(std.math.clamp(event.position.x.value, 120, 600));
        cx.notify();
    }
    fn stopResize(self: *Example, _: *const gpui.MouseUpEvent, _: *Window, cx: *Cx) !void {
        self.resizing = false;
        cx.notify();
    }

    fn sidebar(self: *Example, w: *Window, cx: *Cx) !Div {
        const a = self.allocator;
        var side = (try Div.init(a)).flexNone().w(self.width).p4().flex().flexCol().gap3()
            .child(gpui.text(@src(), "GPUI content"));
        errdefer side.deinit();
        {
            var field = (try Div.init(a)).id("text-box").role(.text_input).ariaLabel("GPUI text box").ariaValue(self.text.items)
                .trackFocus(&self.text_focus).onKeyDown(ui.listen(cx.handle, gpui.KeyDownEvent, typeBox))
                .onClick(ui.listen(cx.handle, gpui.ClickEvent, focusBox))
                .minH(px(60)).p2().roundedMd().border1()
                .borderColor(if (w.isFocused(self.text_focus.id)) rgb(0x3e7bfa) else rgb(0x9aa5b1)).bg(gpui.white());
            errdefer field.deinit();
            side = side.child(field.child(try ui.label(a, @src(), "Click, then type: {s}", .{self.text.items})));
        }
        const caption: []const u8 = if (self.visible) "Hide the web view" else "Show the web view";
        side = side.child((try Div.init(a)).id("toggle-web-view").role(.button).ariaLabel(caption)
            .p2().roundedMd().bg(rgb(0xd9e2ec)).cursorPointer()
            .child(gpui.text(@src(), caption)).onClick(ui.listen(cx.handle, gpui.ClickEvent, visibility)));
        side = side.child((try Div.init(a)).id("load-other-page").role(.button).ariaLabel("Load the other page")
            .p2().roundedMd().bg(rgb(0xd9e2ec)).cursorPointer().child(gpui.text(@src(), "Load the other page"))
            .onClick(ui.listen(cx.handle, gpui.ClickEvent, navigate)));
        const keys = try std.mem.join(a, " ", self.leftover.items);
        defer a.free(keys);
        side = side.child(gpui.text(@src(), "cmd-shift-p toggles the palette, escape dismisses it."));
        return side.child(try ui.label(a, @src(), "Keys the page left for GPUI: {s}", .{keys}));
    }
    fn palette(self: *Example, cx: *Cx) !Div {
        const a = self.allocator;
        var body = (try Div.init(a)).id("palette").role(.dialog).ariaLabel("GPUI palette")
            .trackFocus(&self.palette_focus).onMouseDownOut(ui.listen(cx.handle, gpui.MouseDownEvent, outside))
            .onKeyDown(ui.listen(cx.handle, gpui.KeyDownEvent, typePalette)).occlude()
            .w(px(320)).p4().flex().flexCol().gap3().roundedLg().shadowXl().bg(rgb(0x1f2933)).textColor(gpui.white())
            .child(gpui.text(@src(), "A GPUI palette over the page"));
        errdefer body.deinit();
        {
            var entry = (try Div.init(a)).id("palette-text").p2().roundedMd().bg(rgb(0x323f4b)).role(.text_input)
                .ariaLabel("Typed").ariaValue(self.palette_text.items);
            errdefer entry.deinit();
            body = body.child(entry.child(try ui.label(a, @src(), "Typed: {s}", .{self.palette_text.items})));
        }
        var button = (try Div.init(a)).id("palette-button").role(.button).ariaLabel("Count palette clicks")
            .p2().roundedMd().bg(rgb(0x3e7bfa)).cursorPointer().onClick(ui.listen(cx.handle, gpui.ClickEvent, clicked));
        errdefer button.deinit();
        return body.child(button.child(try ui.label(a, @src(), "Clicked {d} times", .{self.clicks})));
    }
    pub fn render(self: *Example, w: *Window, cx: *Cx) !Div {
        const a = self.allocator;
        var root = (try Div.init(a)).sizeFull().flex().bg(rgb(0xf0f4f8)).textColor(rgb(0x1f2933))
            .onAction(TogglePalette, ui.listen(cx.handle, TogglePalette, toggle))
            .onAction(DismissPalette, ui.listen(cx.handle, DismissPalette, dismiss))
            .onKeyDown(ui.listen(cx.handle, gpui.KeyDownEvent, keyboard));
        errdefer root.deinit();
        root = root.child(try self.sidebar(w, cx));
        root = root.child((try Div.init(a)).id("divider").role(.splitter).ariaLabel("Sidebar width")
            .ariaNumericValue(self.width.value).ariaMinNumericValue(120).ariaMaxNumericValue(600)
            .flexNone().w(px(6)).hFull().bg(rgb(0x9aa5b1)).cursorColResize()
            .onMouseDown(.left, ui.listen(cx.handle, gpui.MouseDownEvent, startResize)));
        {
            var area = (try Div.init(a)).flex1().minW0().hFull();
            errdefer area.deinit();
            if (self.visible) area = area.child(try self.web.mount(a));
            root = root.child(area);
        }
        if (self.previous != null) {
            const overlay = gpui.anchored(Window, a).position(.init(px(170), px(120))).child(try self.palette(cx));
            root = root.child((try gpui.deferred(Window, overlay)).withPriority(1));
        }
        if (self.resizing) {
            root = root.child((try Div.init(a)).absolute().inset0().occlude().cursorColResize()
                .onMouseMove(ui.listen(cx.handle, gpui.MouseMoveEvent, resize))
                .onMouseUp(.left, ui.listen(cx.handle, gpui.MouseUpEvent, stopResize)));
        }
        return root;
    }
};

fn open(cx: *App, headless: bool) !gpui.WindowHandle(Example) {
    try ui.bind(cx, "cmd-shift-p", TogglePalette, null);
    try ui.bind(cx, "escape", DismissPalette, null);
    return cx.openWindow(.{}, &Example.Builder{ .headless = headless });
}
fn offer(w: *Window, key: []const u8) !bool {
    var stroke = try gpui.Keystroke.parseWithOs(w.allocator, key, .mac);
    defer stroke.deinit(w.allocator);
    return w.dispatchKeyDownBeforeNativeView(.{ .keystroke = stroke });
}
fn point(x: f32, y: f32) ui.Point {
    return .init(px(x), px(y));
}

fn exercise(cx: *App, handle: gpui.WindowHandle(Example)) !void {
    const w = (try handle.erase().resolve(cx)).window;
    var model = try handle.entity(cx);
    defer model.deinit();
    var view = model.read(cx).web.native.clone();
    defer view.deinit();
    if (w.scene().native_views.items.len != 1) return error.MissingOpening;
    const exposed = point(520, 80);
    if (w.hitTestNativeView(exposed) == null) return error.MissingPageHit;
    w.focusNativeView(view.id());
    if (!model.read(cx).web.fixture().focused) return error.PageDidNotFocus;
    if (try offer(w, "cmd-k")) return error.PageShortcutStolen;
    for ("abcdefghi") |char| {
        const text = [_]u8{char};
        _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = .{ .key = &text, .key_char = &text } } });
    }
    const history = model.read(cx).leftover.items;
    if (history.len != 8 or !std.mem.eql(u8, history[0], "b")) return error.KeyHistoryMismatch;
    if (!try offer(w, "cmd-shift-p")) return error.MissingReservedShortcut;
    try ui.redraw(w);
    if (!w.isFocused(model.read(cx).palette_focus.id) or model.read(cx).web.fixture().focused) return error.PaletteFocus;
    try ui.typeText(w, "hi");
    if (!std.mem.eql(u8, model.read(cx).palette_text.items, "hi")) return error.PaletteInput;
    var button: ?ui.Point = null;
    for (w.pointer.recordedHitboxes()) |box| {
        if (box.bounds.size.width.value == 288 and box.bounds.left().value >= 170) button = box.bounds.center();
    }
    const over = button orelse return error.PaletteButtonMissing;
    if (w.hitTestNativeView(over) != null or w.hitTestNativeView(exposed) == null) return error.IncorrectOcclusion;
    try ui.click(w, over);
    if (model.read(cx).clicks != 1) return error.PaletteClick;
    try ui.key(w, "escape");
    try ui.redraw(w);
    if (model.read(cx).previous != null) return error.EscapeNotDispatched;
    if (!model.read(cx).web.fixture().focused) return error.FocusNotRestored;
    if (!try offer(w, "cmd-shift-p")) return error.MissingReservedShortcut;
    try ui.redraw(w);
    try ui.click(w, exposed);
    if (model.read(cx).previous != null) return error.OutsideClick;
    try ui.redraw(w);
    var controls: [3]ui.Point = undefined;
    var n: usize = 0;
    for (w.pointer.recordedHitboxes()) |box| {
        if (box.bounds.size.width.value != 208) continue;
        if (n == controls.len) return error.TooManyControls;
        controls[n] = box.bounds.center();
        n += 1;
    }
    if (n != controls.len) return error.SidebarButtonsMissing;
    try ui.click(w, controls[0]);
    try ui.redraw(w);
    try ui.typeText(w, "xy");
    if (!std.mem.eql(u8, model.read(cx).text.items, "xy")) return error.BoxInput;
    try ui.key(w, "cmd-shift-p");
    try ui.redraw(w);
    if (!w.isFocused(model.read(cx).palette_focus.id)) return error.PaletteFocus;
    try ui.key(w, "cmd-shift-p");
    try ui.redraw(w);
    if (!w.isFocused(model.read(cx).text_focus.id) or model.read(cx).previous != null) return error.BoxFocusNotRestored;
    try ui.click(w, controls[1]);
    try ui.redraw(w);
    if (w.scene().native_views.items.len != 0 or w.hitTestNativeView(exposed) != null) return error.HiddenPage;
    try ui.click(w, controls[1]);
    try ui.click(w, controls[2]);
    try ui.redraw(w);
    if (!model.read(cx).showing_other_page or !std.mem.eql(u8, model.read(cx).web.fixture().document, other_page)) return error.Navigation;
    if (!w.scene().native_views.items[0].background.eql(.from(rgb(0x204060)))) return error.PageBackground;
    try ui.click(w, controls[2]);
    try ui.redraw(w);
    if (model.read(cx).showing_other_page or !std.mem.eql(u8, model.read(cx).web.fixture().document, page)) return error.Navigation;
    if (!w.scene().native_views.items[0].background.eql(.from(rgb(0xfdf6e3)))) return error.RestoredPageBackground;
    try ui.down(w, point(243, 70));
    try ui.redraw(w);
    if (!model.read(cx).resizing or w.hitTestNativeView(exposed) != null) return error.DragCapture;
    try ui.move(w, point(40, 100), true);
    if (model.read(cx).width.value != 120) return error.MinimumSidebarWidth;
    try ui.move(w, point(620, 100), true);
    if (model.read(cx).width.value != 600) return error.MaximumSidebarWidth;
    try ui.move(w, point(300, 100), true);
    try ui.up(w, point(300, 100));
    try ui.redraw(w);
    if (model.read(cx).resizing or model.read(cx).width.value != 300 or w.hitTestNativeView(point(305, 80)) != null or w.hitTestNativeView(point(307, 80)) == null) return error.DragRelease;
}

/// Desktop compositing is macOS-only. The virtual attachment runs without WebKit.
pub fn launch(cx: *App, headless: bool) !void {
    if (!mac and !headless) return error.NativeViewsRequireMacOS;
    const handle = try open(cx, headless);
    if (headless) return exercise(cx, handle);
    cx.activate(true);
}

test "computed CSS colors use opaque RGB channels, including rgba and whitespace" {
    try std.testing.expectEqual(rgb(0x204060), parseCssColor("rgba( 32, 64, 96, 0.1)").?);
    try std.testing.expectEqual(rgb(0xfdf6e3), parseCssColor("rgb(253,246,227)").?);
    for ([_][]const u8{ "", "none", "rgb(1, 2)", "rgba(bad, 0, 0, 1)", "rgb(3,4,5" }) |bad| try std.testing.expect(parseCssColor(bad) == null);
}

test "virtual page shares scene, keyboard dispatch, overlay hitboxes and drag capture" {
    const Start = struct {
        fn run(cx: *App) !void {
            try launch(cx, true);
        }
    };
    var app = try gpui.TestAppContext.single(std.testing.allocator, std.testing.io);
    defer app.deinit();
    try app.update(Start.run);
    try app.runUntilParkedWithFrame();
}

test "a retained native view outlives window callbacks and can be released after close" {
    const Inspect = struct {
        fn start(cx: *App) !gpui.WindowHandle(Example) {
            return open(cx, true);
        }
        fn view(model: *const Example, _: *const App) gpui.NativeView {
            return model.web.native.clone();
        }
        fn paletteTree(w: *Window, _: *App) !void {
            const tree = w.a11y.lastA11yTreeUpdate() orelse return error.MissingTree;
            const focused = tree.get(tree.focus) orelse return error.MissingFocus;
            try std.testing.expectEqual(.dialog, focused.role);
            try std.testing.expectEqualStrings("GPUI palette", focused.label orelse return error.MissingLabel);
            var web = false;
            var splitter = false;
            for (tree.nodes) |entry| switch (entry.node.role) {
                .web_view => web = true,
                .splitter => {
                    try std.testing.expectEqual(240, entry.node.numeric_value.?);
                    splitter = true;
                },
                else => {},
            };
            try std.testing.expect(web and splitter);
        }
        fn close(w: *Window, _: *App) void {
            w.removeWindow();
        }
    };
    var app = try gpui.TestAppContext.single(std.testing.allocator, std.testing.io);
    defer app.deinit();
    const handle = try app.update(Inspect.start);
    var visual = gpui.VisualTestContext.fromWindow(handle.erase(), &app);
    defer visual.deinit();
    var native = try visual.platformWindow();
    defer native.deinit();
    const t = std.testing;
    {
        var view = try app.readWindow(handle, Inspect.view);
        defer view.deinit();
        try t.expectEqual(1, native.attachedNativeViewCount());
        try t.expect(view.id().eql(native.hitTestNativeView(point(520, 80)).?));
        try visual.simulateAccessibilityActivation();
        native.simulateNativeViewFocused(view.id());
        try visual.runUntilParkedWithFrame();
        try t.expect(view.id().eql(native.focusedNativeView().?));
        var stroke = try gpui.Keystroke.parseWithOs(t.allocator, "cmd-shift-p", .mac);
        defer stroke.deinit(t.allocator);
        try t.expect(native.simulateKeyDownBeforeNativeView(.{ .keystroke = stroke }));
        try visual.runUntilParkedWithFrame();
        try t.expect(native.focusedNativeView() == null);
        try t.expect(native.hitTestNativeView(point(300, 145)) == null);
        try visual.update(Inspect.paletteTree);
        try visual.simulateKeystrokes("escape");
        try visual.runUntilParkedWithFrame();
        try t.expect(view.id().eql(native.focusedNativeView().?));
        try visual.update(Inspect.close);
        try app.runUntilParked();
        try t.expect(view.state.window == null);
        try t.expect(native.hitTestNativeView(point(520, 80)) == null);
        try t.expect(!native.simulateKeyDownBeforeNativeView(.{ .keystroke = stroke }));
        try t.expectEqual(1, native.attachedNativeViewCount());
        view.setBackground(rgb(0x30343a));
        try t.expect(view.state.background.eql(.from(rgb(0x30343a))));
    }
    try t.expectEqual(0, native.attachedNativeViewCount());
}
