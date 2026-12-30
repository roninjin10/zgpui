//! Controls, workspace and sprite presentation. Zig rewrite under Apache-2.0
//! of crates/gpui_platform/benches/randomized_element_tree.rs at 8033604e6b36.
const std = @import("std");
const c = @import("common.zig");
const bc = @import("../../bench_context.zig");
const gp = @import("../../randomized_element_tree.zig");
const scene = @import("../../scene.zig");
const Matrix = @import("../../transformation.zig").TransformationMatrix;

pub const counts = [_]usize{ 1000, 3000, 10000 };
pub const workspace_counts = [_]usize{ 64, 256, 1024 };
pub const spinner_counts = [_]usize{ 1, 8, 32 };

pub const Action = enum { input, color, size, shared, refresh, workspace };

fn checkContent(mounted: *c.Mounted, config: c.Config) !u64 {
    const counts_ = try mounted.win.update(struct {
        fn read(w: *c.Window, _: *c.App) scene.PrimitiveCounts {
            return w.renderedScene().primitiveCounts();
        }
    }.read);
    const glyphs = counts_.monochrome_sprites + counts_.subpixel_sprites;
    const valid = if (config.paint == .workspace)
        counts_.quads > 1 and glyphs > config.element_count / 4
    else
        counts_.quads > 50 and counts_.paths > 0 and counts_.polychrome_sprites > 0 and glyphs > 100;
    if (!valid) {
        std.debug.print("missing visible content for {any}: {any}\n", .{ config, counts_ });
        return error.MissingVisibleContent;
    }
    return c.draws(&mounted.win);
}

fn validate(win: *c.Win, before: u64, expected: u64, label: c.String) !void {
    const count = try c.draws(win) - before;
    if (count != expected) {
        std.debug.print("draws for {s}: expected {d}, got {d}\n", .{ label, expected, count });
        return error.UnexpectedDrawCount;
    }
    try c.report(win, label);
}

const Cycle = struct {
    config: c.Config,
    stop: bc.StopFlag = .init(false),
    failure: ?anyerror = null,

    fn steps(self: *const Cycle) u64 {
        return if (self.config.paint == .workspace) 8 else 12;
    }
    const Run = struct {
        owner: *Cycle,
        mounted: c.Mounted,
        before: u64,

        pub fn deinit(self: *Run) void {
            defer self.mounted.deinit();
            if (!self.owner.stop.load(.acquire)) return;
            const name = if (self.owner.config.paint == .workspace) "Workspace cycle" else "Input cycle";
            validate(&self.mounted.win, self.before, self.owner.steps(), name) catch |err| {
                self.owner.failure = err;
            };
        }

        fn input(self: *Run, step: u64, w: *c.Window, cx: *c.App) !void {
            if (self.owner.config.paint == .workspace) {
                try c.Tree.workspaceUpdate(&self.mounted.tree, @intCast(step), w, cx);
            } else {
                // Mouse-down can already have focused the drag source.
                // Preserve the idempotent focus step. Tab draws once to
                // update keyboard modality and again after changing focus.
                try c.Tree.controlUpdate(&self.mounted.tree, @intCast(step), w, cx);
                // The benchmark uses a real dispatcher. A delayed tooltip
                // would add an unmeasured input and race the next step.
                if (@import("builtin").is_test and step == 1 and w.interactions.nextTooltipDeadline() != null)
                    return error.UnexpectedTooltipDeadline;
            }
            if (step + 1 == self.owner.steps()) self.owner.stop.store(true, .release);
        }
    };

    pub fn call(self: *Cycle, cx: *c.Cx) !bc.RendererSession(Run) {
        if (self.failure) |err| return err;
        self.stop.store(false, .release);
        var mounted = try c.Mounted.init(cx, self.config, true);
        errdefer mounted.deinit();
        const before = try checkContent(&mounted, self.config);
        return .{ .state = .{ .owner = self, .mounted = mounted, .before = before }, .window = mounted.win.windowHandle(), .stopped = &self.stop };
    }
};

const Control = struct {
    root: *const c.Entity(c.Tree),
    action: Action,
    step: u64 = 0,

    fn color(tree: *c.Tree, cx: *c.TreeCx) !void {
        if (!tree.alternateElementColor(1, cx)) return error.MissingControl;
    }
    const Update = struct {
        state: *Control,
        pub fn call(self: *const @This(), w: *c.Window, cx: *c.App) !void {
            const root = self.state.root;
            switch (self.state.action) {
                .color => try root.update(cx, color),
                .size => try root.update(cx, c.Tree.resizeControl),
                .shared => try root.update(cx, c.Tree.toggleSharedStyle),
                .refresh => w.refresh(),
                else => unreachable,
            }
        }
    };
    pub fn call(self: *Control, win: *c.Win) !void {
        try win.update(&Update{ .state = self });
        self.step += 1;
    }
};

/// Input and workspace time whole sessions. The four other controls measure
/// individual changes against one warmed window and one fixed deep entity.
pub fn measure(cx: *c.Cx, seed: u64, count: usize, action: Action, group: c.String) !void {
    var rng = gp.SeededRng.init(seed);
    const config = if (action == .workspace) c.Config.workspace(rng.random(u64), count) else c.Config.controls(rng.random(u64), count).withCachedViews(true);
    if (action == .input or action == .workspace) {
        var cycle = Cycle{ .config = config };
        try cx.benchRendererSession(.fromSeconds(30), &cycle, Cycle.Run.input);
        if (cycle.failure) |err| return err;
        return;
    }
    var mounted = try c.Mounted.init(cx, config, true);
    defer mounted.deinit();
    const before = try checkContent(&mounted, config);
    var control = Control{ .root = &mounted.tree, .action = action };
    try mounted.win.benchWindow(&control);
    var buf: [80]u8 = undefined;
    try validate(&mounted.win, before, control.step, try std.fmt.bufPrint(&buf, "{s}/{d}", .{ group, count }));
}

const SpinnerPane = struct {
    controls: c.Entity(c.Tree),
    count: usize,
    const spinner =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path d="M8 2a6 6 0 1 1-6 6" stroke="black" stroke-width="2" fill="none"/></svg>
    ;
    pub fn deinit(self: *SpinnerPane) void {
        self.controls.deinit();
    }
    pub fn render(self: *SpinnerPane, w: *c.Window, _: *c.Context(SpinnerPane)) !c.Div {
        var pane = (try c.div(w)).flex().flexCol();
        errdefer pane.deinit();
        {
            var row = (try c.div(w)).flex();
            errdefer row.deinit();
            for (0..self.count) |_| {
                const icon = (try @import("../../svg.zig").svg(c.Window, w.allocator)).data(spinner).size(c.px(16)).textColor(c.rgb(0xffffff)).withTimedTransformation(.rotation(.fromSeconds(1), .{}));
                row = row.child(icon);
            }
            pane = pane.child(row);
        }
        return pane.child(try self.controls.clone());
    }
    const Build = struct {
        count: usize,
        pub fn call(self: *const @This(), _: *c.Window, cx: *c.App) !c.Entity(SpinnerPane) {
            var tree = try c.Tree.create(cx, .controls(0, 1000));
            errdefer tree.deinit();
            return cx.create(SpinnerPane{ .controls = tree, .count = self.count });
        }
    };
    const Pose = struct { count: usize, matrix: Matrix };
    fn pose(w: *c.Window, _: *c.App) !Pose {
        var result: Pose = .{ .count = 0, .matrix = undefined };
        for (w.renderedScene().monochrome_sprites.items) |sprite| {
            if (sprite.animation.value == scene.SpriteAnimationId.NONE.value) continue;
            if (result.count == 0) result.matrix = sprite.transformation;
            result.count += 1;
        }
        if (result.count == 0) return error.SpinnerNotVisible;
        return result;
    }
    const Present = struct {
        redraw: bool,
        pub fn call(self: *const @This(), win: *c.Win) !void {
            if (self.redraw) try win.update(c.refresh);
        }
    };
};

pub fn spinnerFrames(cx: *c.Cx, count: usize, redraw: bool) !void {
    var win = try cx.addEmptyWindow();
    defer c.close(&win);
    var root = try win.replaceRoot(&SpinnerPane.Build{ .count = count });
    root.deinit();
    try win.runUntilIdle();
    const before = try win.update(SpinnerPane.pose);
    if (before.count != count) return error.UnexpectedSpinnerCount;
    const initial = try c.draws(&win);
    try win.benchWindow(&SpinnerPane.Present{ .redraw = redraw });
    if ((try c.draws(&win) > initial) != redraw) return error.UnexpectedDrawActivity;
    if (before.matrix.eql((try win.update(SpinnerPane.pose)).matrix)) return error.SpinnerDidNotAdvance;
}
