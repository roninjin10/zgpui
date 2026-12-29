//! Offscreen version of GPUI's examples/hello_world.rs at 8033604e6b36,
//! rewritten in Zig under Apache-2.0. On macOS pass a PNG path after --
//! to capture the 500 x 500 view at twice the logical resolution.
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
    var app = try gpui.App.init(init.gpa, init.io);
    defer app.deinit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) return error.ExpectedSingleOutputPath;
    const destination: ?[]const u8 = if (args.len == 2) args[1] else null;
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
            defer output.deinit();
            const bitmap = try gpui.BgraImage.fromPremultipliedBgra(init.gpa, 1000, 1000, output.bytes);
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
