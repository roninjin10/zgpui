//! Compile as an independent consumer. No imports into src/ or the Zig
//! package's private dependencies are available here.
const std = @import("std");
const gpui = @import("zgpui");
const t = std.testing;

test "package exports and prelude resolve across the module boundary" {
    @setEvalBranchQuota(2_000_000);
    inline for (.{ gpui, gpui.prelude }) |api| {
        inline for (@typeInfo(api).@"struct".decl_names) |name| {
            _ = @field(api, name);
        }
    }
    try t.expect(gpui.prelude.Context(u32) == gpui.Context(u32));
}

test "action registration and JSON construction" {
    const Jump = struct {
        pub const action_name = "editor::Jump";
        pub const no_register = true;
        line: u32,
    };
    const Commands = gpui.Inventory(.{ Jump, gpui.registerAction(Jump) });
    var registry = try Commands.init(t.allocator);
    defer registry.deinit();
    var descriptions = Commands.generateListOfAllRegisteredActions();
    var live = gpui.action_registry.inspect(&registry).registeredActions();
    for ([_][]const u8{ "gpui::NoAction", "gpui::Unbind", Jump.action_name }) |expected| {
        const meta: gpui.ActionData = descriptions.next() orelse return error.MissingCommand;
        try t.expectEqualStrings(expected, meta.name);
        try t.expectEqual(meta.type_id, (live.next() orelse return error.MissingRegistration).type_id);
        if (std.mem.eql(u8, meta.name, Jump.action_name)) {
            const action = try meta.build(t.allocator, "{\"line\":42}");
            defer action.deinit(t.allocator);
            try t.expectEqual(42, (action.cast(Jump) orelse return error.WrongAction).line);
            try t.expectError(error.BuildError, registry.buildAction(expected, "{}"));
        }
    }
    try t.expect(descriptions.next() == null and live.next() == null);
}

test "stable text identity at one source location" {
    const location = @src();
    var first = gpui.text(location, "before");
    defer first.deinit();
    var second = gpui.text(location, "after");
    defer second.deinit();
    const id = gpui.ElementId.textLocation(location.file, location.line, location.column);
    try t.expect(first.identity.?.eql(id) and second.identity.?.eql(id));
    try t.expect(!gpui.ElementId.textSource(@src()).eql(id));
}

test "style generators preserve independent fields" {
    const style = gpui.styled(gpui.StyleRefinement{}).absolute().invisible().m4().px4()
        .border1().shadowSm().cursorPointer().overflowHidden().finish().resolve();
    try t.expectEqual(gpui.Position.absolute, style.position);
    try t.expectEqual(gpui.Visibility.hidden, style.visibility);
    try t.expectEqual(gpui.Length.from(gpui.rems(1)), style.margin.bottom);
    try t.expectEqual(gpui.DefiniteLength.from(gpui.rems(1)), style.padding.left);
    try t.expectEqual(gpui.AbsoluteLength.from(gpui.px(1)), style.border_widths.right);
    try t.expect(style.box_shadow.len > 0);
    try t.expectEqual(gpui.CursorStyle.pointing_hand, style.mouse_cursor.?);
    try t.expectEqual(gpui.Overflow.hidden, style.overflow.x);
    try t.expectEqual(gpui.Overflow.hidden, style.overflow.y);
}

test "seeded application and property tests" {
    const Harness = struct {
        fn check(cx: *gpui.TestAppContext, rng: *gpui.SeededRng) !void {
            var expected = gpui.SeededRng.init(cx.scheduler().seed);
            try t.expectEqual(expected.random(u64), rng.random(u64));
            var window = try cx.addEmptyWindow();
            defer window.deinit();
            try window.simulateClick(.{}, .{});
        }
        fn property(value: u16) !void {
            try t.expect(value >= 9 and value < 801);
            const id = gpui.ElementId.from(@as(u64, value));
            try t.expectEqual(value, id.integer);
        }
    };
    const options = gpui.testing.Options{ .environment = .{}, .explicit_seeds = &.{ 1, 17 }, .log_seeds = false };
    try gpui.gpuiTest(t.allocator, t.io, "consumer", options, Harness.check);
    try gpui.propertyTest(t.allocator, t.io, "consumer.ids", .{
        .environment = .{},
        .cases = 32,
        .failure_persistence = null,
    }, .{gpui.property_test.range(u16, 9, 801)}, Harness.property);
}

test "development host validates target and revision" {
    const host = gpui.hot_reload;
    const Test = struct {
        fn run(app: *gpui.App) !void {
            try host.install(app, .{ .build_id = 9, .process_id = 7 });
            var patch = host.Patch.init(t.allocator);
            defer patch.deinit();
            try t.expect(!try host.publish(app, 9, 8, 1, &patch));
            try t.expect(try host.publish(app, 9, 7, 1, &patch));
            try t.expect(!try host.publish(app, 9, 7, 1, &patch));
        }
    };
    try gpui.gpuiTest(t.allocator, t.io, "consumer.revisions", .{ .environment = .{} }, Test.run);
}

test {
    _ = @import("consumer_methods.zig");
}
