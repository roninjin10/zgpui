//! GPUI's examples/hello_world.rs at 8033604e6b36,
//! rewritten in Zig under Apache-2.0. On macOS pass --window to run
//! the AppKit application, --headless to run with a virtual window or a PNG
//! path to capture the 500 x 500 view at twice the logical resolution.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const div = gpui.div;

pub const HelloWorld = struct {
    text: gpui.SharedString,

    pub fn deinit(self: *HelloWorld) void {
        self.text.deinit();
    }

    pub fn render(self: *HelloWorld, _: *Window, cx: *gpui.Context(HelloWorld)) !Div {
        const a = cx.app.allocator;
        var blocks = (try div(Window, a)).flex().gap2();
        errdefer blocks.deinit();
        for ([_]gpui.Hsla{ gpui.red(), gpui.green(), gpui.blue(), gpui.yellow(), gpui.black(), gpui.white() }, 0..) |color, i| {
            const block = (try div(Window, a)).bg(color).size8().border1().borderDashed().roundedMd();
            blocks = blocks.child(block.borderColor(if (i == 5) gpui.black() else gpui.white()));
        }

        const greeting = try std.fmt.allocPrint(a, "Hello, {s}!", .{self.text.asStr()});
        defer a.free(greeting);
        const root = (try div(Window, a)).flex().flexCol().gap3().bg(gpui.rgb(0x505050))
            .size(px(500)).justifyCenter().itemsCenter().shadowLg().border1()
            .borderColor(gpui.rgb(0x0000ff)).textXl().textColor(gpui.rgb(0xffffff));
        var label = root;
        errdefer label.deinit();
        return label.child(gpui.text(@src(), try gpui.SharedString.init(a, greeting))).child(blocks);
    }
};

const viewport = gpui.size(px(500), px(500));

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) return error.ExpectedSingleOutputPath;
    const destination: ?[]const u8 = if (args.len == 2) args[1] else null;
    if (destination) |arg| {
        if (std.mem.eql(u8, arg, "--window")) return hosted(init, false);
        if (std.mem.eql(u8, arg, "--headless")) return hosted(init, true);
    }
    var app = try gpui.App.init(init.gpa, init.io);
    defer app.deinit();
    if (@import("builtin").os.tag == .macos) {
        var backend = gpui.apple_text.AppleTextSystem.init(init.gpa, init.io);
        defer backend.deinit();
        var system = try gpui.TextSystem.init(init.gpa, init.io, backend.platform());
        defer system.deinit();
        if (destination) |path| {
            var driver = try gpui.metal.MetalHeadlessRenderer.init(init.gpa);
            defer driver.deinit();
            const w = try Window.create(&app, &system, .{ .viewport = viewport, .scale_factor = 2, .sprite_atlas = driver.spriteAtlas() });
            defer w.destroy();
            try draw(w);
            var output = try driver.renderSceneToImage(w.scene(), gpui.atlas.deviceSize(1000, 1000));
            // Metal readback is already straight-alpha. Transfer it once.
            var bitmap = gpui.BgraImage.fromBgra(init.gpa, 1000, 1000, output.bytes) catch |err| {
                output.deinit();
                return err;
            };
            _ = output.intoBytes();
            defer bitmap.deinit();
            var png = try gpui.apple_image.encodeBgra(init.gpa, &bitmap, gpui.ImageFormat.PNG, .{});
            defer png.deinit();
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = png.bytes() });
            return;
        }
        try renderOffscreen(&app, &system);
    } else {
        if (destination != null) return error.NoNativeCaptureBackend;
        var fonts = gpui.NoopTextSystem.init();
        var system = try gpui.TextSystem.init(init.gpa, init.io, .init(&fonts));
        defer system.deinit();
        try renderOffscreen(&app, &system);
    }
}

fn renderOffscreen(app: *gpui.App, system: *gpui.TextSystem) !void {
    const w = try Window.create(app, system, .{ .viewport = viewport });
    defer w.destroy();
    try draw(w);
}

fn draw(w: *Window) !void {
    const view = try w.app.create(HelloWorld{ .text = .newStatic("World") });
    const scene = try w.draw(view);
    if (scene.quads.items.len < 7) return error.MissingBlocks;
}

fn makeRoot(_: *Window, cx: *gpui.App) !gpui.Entity(HelloWorld) {
    return cx.create(HelloWorld{ .text = .newStatic("World") });
}

pub fn launch(cx: *gpui.App, headless: bool) !void {
    _ = try cx.openWindow(.{
        .window_bounds = .centered(null, viewport, cx.platform().displayContext()),
    }, makeRoot);
    if (!headless) cx.activate(true);
}

fn hosted(init: std.process.Init, headless: bool) !void {
    var application = try gpui.gpui_platform.init(init.gpa, init.io, headless, .{ .quit_mode = .last_window_closed });
    defer application.deinit();
    const Launch = struct {
        virtual: bool,
        launched: bool = false,

        fn finish(w: *Window, _: *gpui.App) !void {
            defer w.removeWindow();
            if (w.scene().quads.items.len < 7) return error.MissingBlocks;
        }

        pub fn call(self: *@This(), cx: *gpui.App) !void {
            errdefer cx.quit();
            const handle = try cx.openWindow(.{
                .window_bounds = .centered(null, viewport, cx.platform().displayContext()),
            }, makeRoot);
            self.launched = true;
            if (self.virtual) {
                const w = (try handle.erase().resolve(cx)).window;
                try w.onNextFrame(finish);
            } else cx.activate(true);
        }
    };
    var job = Launch{ .virtual = headless };
    try application.run(&job);
    if (!job.launched) return error.ApplicationDidNotLaunch;
}
