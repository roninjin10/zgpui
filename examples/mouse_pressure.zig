//! Zig rewrite of crates/gpui/examples/mouse_pressure.rs from
//! zed-industries/gpui at 8033604e6b36, under Apache-2.0.
//! Show the pressure stage and the fraction of that stage reported by GPUI.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const Context = gpui.Context(MousePressureExample);

const MousePressureExample = struct {
    pressure_stage: gpui.PressureStage = .zero,
    pressure_amount: f32 = 0,

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(MousePressureExample) {
        return cx.create(MousePressureExample{});
    }

    const Pressure = struct {
        view: gpui.WeakEntity(MousePressureExample),

        pub fn deinit(self: *Pressure) void {
            self.view.deinit();
        }

        pub fn call(self: *Pressure, event: *const gpui.MousePressureEvent, _: *Window, cx: *gpui.App) !void {
            var entity = try self.view.upgrade() orelse return;
            defer entity.deinit();
            var borrow = try entity.asMut(cx);
            defer borrow.deinit();
            borrow.getMut().pressure_amount = event.pressure;
            borrow.getMut().pressure_stage = event.stage;
        }
    };

    pub fn render(self: *MousePressureExample, _: *Window, cx: *Context) !Div {
        const a = cx.app.allocator;
        const stage: []const u8 = switch (self.pressure_stage) {
            .zero => "Pressure stage: Zero",
            .normal => "Pressure stage: Normal",
            .force => "Pressure stage: Force",
        };
        var buf: [80]u8 = undefined;
        const amount = try std.fmt.bufPrint(&buf, "Pressure amount: {d:.2}", .{self.pressure_amount});
        var root = (try gpui.div(Window, a)).id("pressure").role(.status).flex().flexCol().gap3()
            .bg(gpui.rgb(0x505050)).size(px(500)).justifyCenter().itemsCenter().shadowLg()
            .border1().borderColor(gpui.rgb(0x0000ff)).textXl().textColor(gpui.white());
        errdefer root.deinit();
        root = root.child(gpui.text(@src(), stage));
        return root.child(gpui.text(@src(), try gpui.SharedString.init(a, amount)))
            .onMousePressure(Pressure{ .view = cx.weakEntity() });
    }
};

/// Open the pressure readout, or dispatch a deterministic Force Touch sequence.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(500), px(500)), cx.platform().displayContext()),
    }, MousePressureExample.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    var callbacks = w.a11y.callbacks(null) orelse return error.MissingAccessibility;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    const center = w.viewportSize().center();
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = center } });
    const stages = [_]gpui.PressureStage{ .normal, .force, .normal, .zero };
    const labels = [_][]const u8{ "Pressure stage: Normal", "Pressure stage: Force", "Pressure stage: Normal", "Pressure stage: Zero" };
    const amounts = [_][]const u8{ "Pressure amount: 0.38", "Pressure amount: 0.92", "Pressure amount: 0.10", "Pressure amount: 0.00" };
    for (stages, [_]f32{ 0.375, 0.92, 0.1, 0 }, labels, amounts) |stage, amount, label, formatted| {
        _ = try w.dispatchEvent(&.{ .mouse_pressure = .{ .position = center, .stage = stage, .pressure = amount } });
        const model = try handle.read(cx);
        if (model.pressure_stage != stage or model.pressure_amount != amount) return error.PressureNotUpdated;
        try host.draw(true);
        const update = w.a11y.nodes.completed orelse return error.MissingPressureReadout;
        for ([_][]const u8{ label, formatted }) |expected| {
            for (update.nodes) |entry| {
                if (entry.node.role == .label and std.mem.eql(u8, expected, entry.node.value orelse "")) break;
            } else return error.WrongPressureReadout;
        }
    }
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(510), px(120)) } });
    _ = try w.dispatchEvent(&.{ .mouse_pressure = .{ .position = .init(px(510), px(120)), .stage = .force, .pressure = 1 } });
    if ((try handle.read(cx)).pressure_stage != .zero) return error.PressureOutsideView;
}

test "Force Touch stages update accessible two-decimal readouts" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
