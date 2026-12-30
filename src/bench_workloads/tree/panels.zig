//! Text panels, first populated frame and layout churn. Zig rewrite under
//! Apache-2.0 of crates/gpui_platform/benches/randomized_element_tree.rs at 8033604e6b36.
const std = @import("std");
const c = @import("common.zig");
const bench = @import("../../bench.zig");
const px = c.px;
const installed = c.installed_font;
pub const counts = [_]usize{ 8, 32, 96 };
pub const Churn = enum {
    replace,
    remount,
    id,
    text,

    pub fn name(self: Churn) c.String {
        return switch (self) {
            .replace => "replace-8-of-96",
            .remount => "remount-48-of-96",
            .id => "id-and-anonymous-count",
            .text => "text-96",
        };
    }
};
pub const Mode = enum { two_updates, installed_updates, first_populated };

/// Per-suite bookkeeping survives fresh application contexts and calibration.
pub const Described = struct {
    population: [counts.len]bool = @splat(false),
    churn: std.EnumSet(Churn) = .empty,
};

fn requireFont(cx: *c.Cx) !void {
    const system = cx.application.textSystem();
    const a = cx.shared.allocator();
    const id = try system.resolveFont(.init(installed));
    var font = try system.getFontForId(a, id) orelse return error.RequiredFontMissing;
    defer font.deinit(a);
    if (!std.mem.eql(u8, font.family, installed)) {
        std.debug.print("the text benchmarks require {s} to be installed\n", .{installed});
        return error.RequiredFontMissing;
    }
}

const Panel = struct {
    index: usize,
    frame: usize = 0,
    workload: ?Churn,

    fn advance(self: *Panel, cx: *c.Context(Panel)) void {
        self.frame = (self.frame + 1) % 1_000_000;
        cx.notify();
    }

    const SetFrame = struct {
        frame: usize,
        pub fn call(self: *const @This(), panel: *Panel, cx: *c.Context(Panel)) void {
            panel.frame = self.frame;
            cx.notify();
        }
    };
    fn key(self: Panel) usize {
        return if (self.workload == .id) self.frame * 96 + self.index else self.index;
    }
    fn labelCount(self: Panel) usize {
        return if (self.workload == .id) 56 + self.frame % 10 else 64;
    }
    fn value(self: Panel) usize {
        return if (self.workload == .id) 0 else self.frame % 1_000_000;
    }
    pub fn render(self: *Panel, w: *c.Window, _: *c.Context(Panel)) !c.Div {
        const name: c.String = if (self.workload == null) "text-panel" else "churn-panel";
        var panel = (try c.div(w)).id(.{ name, @as(u64, @intCast(self.key())) }).flex().flexCol().w(px(220)).h(px(192)).bg(c.rgb(0x181818)).overflowHidden();
        errdefer panel.deinit();
        const number = self.value();
        for (0..self.labelCount()) |index| {
            var row = (try c.div(w)).flexShrink0().h(px(16));
            errdefer row.deinit();
            panel = panel.child(row.child(try c.label(w, "Metric {d:0>2}: {d:0>6}", .{ index, number })));
        }
        return panel;
    }
};

const Root = struct {
    allocator: std.mem.Allocator,
    panels: []c.Entity(Panel),
    font: c.String,
    workload: ?Churn,
    frame: usize = 0,

    const Build = struct {
        count: usize,
        font: c.String = installed,
        workload: ?Churn = null,

        pub fn call(self: *const @This(), _: *c.Window, cx: *c.App) !c.Entity(Root) {
            return self.create(cx);
        }

        fn create(self: *const @This(), cx: *c.App) !c.Entity(Root) {
            const panels = try cx.allocator.alloc(c.Entity(Panel), self.count);
            errdefer cx.allocator.free(panels);
            var initialized: usize = 0;
            errdefer for (panels[0..initialized]) |*panel| panel.deinit();
            for (panels, 0..) |*panel, index| {
                panel.* = try cx.create(Panel{ .index = index, .workload = self.workload });
                initialized += 1;
            }
            return cx.create(Root{ .allocator = cx.allocator, .panels = panels, .font = self.font, .workload = self.workload });
        }
    };
    pub fn deinit(self: *Root) void {
        for (self.panels) |*panel| panel.deinit();
        self.allocator.free(self.panels);
    }
    fn visible(self: *const Root) usize {
        return if (self.workload == .remount and self.frame % 2 == 1) 48 else self.panels.len;
    }
    pub fn render(self: *Root, w: *c.Window, _: *c.Context(Root)) !c.Div {
        const id: c.String = if (self.workload == null) "text-panels" else "churn-root";
        var el = (try c.div(w)).id(id).flex().flexWrap().fontFamily(self.font).textSize(px(12)).textColor(c.rgb(0xffffff)).child("0123456789");
        errdefer el.deinit();
        for (self.panels[0..self.visible()]) |*panel| el = el.child(try panel.clone());
        return el;
    }

    fn step(self: *Root, _: *c.Window, cx: *c.Context(Root)) !void {
        try self.advance(cx);
    }
    fn advance(self: *Root, cx: *c.Context(Root)) !void {
        if (self.workload == null) {
            for ([_]usize{ 0, self.panels.len / 2 }) |i| {
                if (i < self.panels.len) try self.panels[i].update(cx.app, Panel.advance);
            }
            return;
        }
        self.frame += 1;
        switch (self.workload.?) {
            .replace => for (0..8) |offset| {
                const i = ((self.frame - 1) * 8 + offset) % 96;
                const next = try cx.app.create(Panel{ .index = i, .frame = self.frame, .workload = self.workload });
                self.panels[i].deinit();
                self.panels[i] = next;
            },
            .remount => {},
            .id, .text => for (self.panels) |*panel| try panel.update(cx.app, &Panel.SetFrame{ .frame = self.frame }),
        }
        cx.notify();
    }
};

/// BenchAppContext drops the task result after the interval and GPU trace.
const Populated = struct {
    win: c.Win,

    pub fn deinit(self: *Populated) void {
        c.close(&self.win);
    }
    const Populate = struct {
        count: usize,
        pub fn call(self: *const @This(), win: *c.Win, _: *c.Cx) !c.Task(Populated) {
            try populate(win, self.count);
            return .ready(.{ .win = win.* });
        }
    };

    fn populate(win: *c.Win, count: usize) !void {
        var root = try win.replaceRoot(&Root.Build{ .count = count });
        root.deinit();
    }
    fn describe(b: *bench.Benchmark, cx: *c.Cx, count: usize) !void {
        const before = b.allocationStats();
        var win = try cx.addEmptyWindow();
        defer c.close(&win);
        const empty = b.allocationStats();
        try populate(&win, count);
        try cx.runUntilIdle();
        const after = b.allocationStats();
        std.debug.print("first populated panels: {d}, family {s}", .{ count, installed });
        if (before != null and empty != null and after != null) {
            std.debug.print("; live heap before window {d} B, empty window {d} B, populated {d} B; population delta {d} B (process-wide estimates, not exclusive window ownership)", .{ before.?.liveBytes(), empty.?.liveBytes(), after.?.liveBytes(), after.?.liveBytes() - empty.?.liveBytes() });
        }
        std.debug.print("\n", .{});
        var buf: [80]u8 = undefined;
        try c.report(&win, try std.fmt.bufPrint(&buf, "TextPanels first populated/{d}", .{count}));
    }
};

pub fn measure(b: *bench.Benchmark, cx: *c.Cx, described: *Described, mode: Mode, index: usize) !void {
    const count = counts[index];
    if (mode != .two_updates) try requireFont(cx);
    if (mode == .first_populated) {
        if (!described.population[index]) {
            try Populated.describe(b, cx, count);
            try cx.runUntilIdle();
            described.population[index] = true;
        }
        return cx.benchBatchedTask(c.Cx.addEmptyWindow, &Populated.Populate{ .count = count });
    }
    var win = try cx.addEmptyWindow();
    defer c.close(&win);
    var root = try win.replaceRoot(&Root.Build{ .count = count, .font = if (mode == .two_updates) "monospace" else installed });
    defer root.deinit();
    try c.warm(&win);
    try cx.benchRenderer(&root, Root.step);
    var buf: [64]u8 = undefined;
    try c.report(&win, try std.fmt.bufPrint(&buf, "TextPanels/{d}", .{count}));
}

fn reportHeap(b: *bench.Benchmark, cx: *c.Cx, workload: Churn) !void {
    const checkpoints = [_]usize{ 0, 50, 200, 500 };
    var readings: [checkpoints.len]?bench.AllocationStats = undefined;
    const before = b.allocationStats();
    {
        var win = try cx.addEmptyWindow();
        defer c.close(&win);
        var root = try win.replaceRoot(&Root.Build{ .count = 96, .workload = workload });
        defer root.deinit();
        try cx.runUntilIdle();
        var frame: usize = 0;
        for (checkpoints, &readings) |checkpoint, *reading| {
            while (frame < checkpoint) : (frame += 1) {
                try win.updateWindowEntity(&root, Root.step);
                try cx.runUntilIdle();
            }
            reading.* = b.allocationStats();
        }
    }
    try cx.runUntilIdle();
    // Logging may allocate. Keep it out of the live heap readings.
    for (checkpoints, readings) |frame, stats| {
        if (before != null and stats != null) {
            std.debug.print("layout churn {s}: frame {d}, live heap {d} B, window delta {d} B (process-wide requested bytes)\n", .{ workload.name(), frame, stats.?.liveBytes(), stats.?.liveBytes() - before.?.liveBytes() });
        } else std.debug.print("layout churn {s}: frame {d}, heap unavailable\n", .{ workload.name(), frame });
    }
}

pub fn churn(b: *bench.Benchmark, cx: *c.Cx, described: *Described, workload: Churn) !void {
    try requireFont(cx);
    if (!described.churn.contains(workload)) {
        try reportHeap(b, cx, workload);
        described.churn.insert(workload);
    }
    var win = try cx.addEmptyWindow();
    defer c.close(&win);
    var root = try win.replaceRoot(&Root.Build{ .count = 96, .workload = workload });
    defer root.deinit();
    try win.runUntilIdle();
    try cx.benchRenderer(&root, Root.step);
}

test "tree workload churn has a ten-frame ID cycle and constant values" {
    const t = std.testing;
    for (0..501) |frame| {
        const panel = Panel{ .frame = frame, .index = 37, .workload = .id };
        try t.expectEqual(96 * frame + 37, panel.key());
        try t.expectEqual(56 + frame % 10, panel.labelCount());
        try t.expectEqual(0, panel.value());
        const text = Panel{ .frame = frame, .index = 3, .workload = .text };
        try t.expectEqual(3, text.key());
        try t.expectEqual(64, text.labelCount());
        try t.expectEqual(frame, text.value());
    }
}

test "tree workload updates only two panel entities and wraps at one million" {
    const t = std.testing;
    var app = try c.App.init(t.allocator, t.io);
    defer app.deinit();
    var root = try (Root.Build{ .count = 8 }).create(&app);
    defer root.deinit();
    const state = root.read(&app);
    try state.panels[4].update(&app, &Panel.SetFrame{ .frame = 999999 });
    try root.update(&app, Root.advance);
    for (state.panels, 0..) |*panel, i| try t.expectEqual(@as(usize, @intFromBool(i == 0)), panel.read(&app).frame);
    try root.update(&app, Root.advance);
    try t.expectEqual(2, state.panels[0].read(&app).frame);
    try t.expectEqual(1, state.panels[4].read(&app).frame);
}

test "tree workload replacement wraps through the 96 live entities and remount retains them" {
    const t = std.testing;
    var app = try c.App.init(t.allocator, t.io);
    defer app.deinit();
    for ([_]Churn{ .replace, .remount, .id, .text }) |mode| {
        var root = try (Root.Build{ .count = 96, .workload = mode }).create(&app);
        defer root.deinit();
        const state = root.read(&app);
        for (0..13) |turn| {
            var ids: [96]@import("../../entity.zig").EntityId = undefined;
            for (&ids, state.panels) |*id, *panel| id.* = panel.entityId();
            try root.update(&app, Root.advance);
            try t.expectEqual(@as(usize, if (mode == .remount and turn % 2 == 0) 48 else 96), state.visible());
            for (ids, state.panels, 0..) |id, *panel, index| {
                const replaced = mode == .replace and index / 8 == turn % 12;
                try t.expectEqual(replaced, !id.eql(panel.entityId()));
                const value = panel.read(&app);
                try t.expectEqual(index, value.index);
                if (replaced or mode == .id or mode == .text) try t.expectEqual(turn + 1, value.frame);
                if (mode == .remount) try t.expectEqual(0, value.frame);
            }
        }
    }
}
