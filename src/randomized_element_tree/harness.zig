//! Window driver for recorded and seeded histories. Zig rewrite under Apache-2.0
//! of crates/gpui/src/randomized_element_tree.rs, zed-industries/gpui 8033604e6b36.
const std = @import("std");
const api = @import("../randomized_element_tree.zig");
const m = @import("model.zig");
const Tree = api.RandomizedElementTree;
const Kind = api.RandomizedElementTreeMutationKind;
const Mutation = api.RandomizedElementTreeMutation;
const Entity = @import("../entity.zig").Entity;
const App = @import("../app.zig").App;
const Window = @import("../window.zig").Window;
const ts = @import("../text_system.zig");
const Snapshot = api.SceneSnapshot;
const g = @import("../geometry.zig");
const px = g.px;
const point = g.point;
const Allocator = std.mem.Allocator;
const viewport = g.size(px(1200), px(900));

/// One in-process GPUI app and window. Stable addresses are required by
/// callbacks and by the layout engine. No platform event loop or GPU needed.
pub const Fixture = struct {
    app: App,
    fonts: ts.NoopTextSystem,
    text: ts.TextSystem,
    window: *Window,
    root: Entity(Tree),
    time_ns: u64 = 0,

    pub fn init(a: Allocator, io: std.Io, config: m.Config) !*Fixture {
        return open(a, io, config, null);
    }
    pub fn fromSnapshot(a: Allocator, io: std.Io, model: *const m.Snapshot) !*Fixture {
        return open(a, io, null, model);
    }
    fn open(a: Allocator, io: std.Io, config: ?m.Config, model: ?*const m.Snapshot) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.time_ns = 0;
        self.app = try App.init(a, io);
        errdefer self.app.deinit();
        self.fonts = ts.NoopTextSystem.init();
        self.text = try ts.TextSystem.init(a, io, .init(&self.fonts));
        errdefer self.text.deinit();
        self.root = if (config) |cfg| try Tree.create(&self.app, cfg) else blk: {
            var restored = try Tree.fromSnapshotWithEntities(model.?, &self.app);
            errdefer restored.deinit();
            break :blk try self.app.create(restored);
        };
        errdefer self.root.deinit();
        self.window = try Window.create(&self.app, &self.text, .{
            .viewport = viewport,
            .root_view = self.root.entityId(),
            .pointer_hooks = .{ .context = self, .now_ns = now, .refresh = refresh, .request_next_frame = schedule },
        });
        return self;
    }
    fn cast(ctx: ?*anyopaque) *Fixture {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn now(ctx: ?*anyopaque) u64 {
        return cast(ctx).time_ns;
    }
    fn refresh(ctx: ?*anyopaque) void {
        cast(ctx).window.refresh();
    }
    fn schedule(ctx: ?*anyopaque) void {
        cast(ctx).window.requestAnimationFrame();
    }
    pub fn advance(self: *Fixture, duration: std.Io.Duration) !void {
        if (duration.nanoseconds < 0) return error.NegativeDuration;
        self.time_ns +|= std.math.cast(u64, duration.nanoseconds) orelse std.math.maxInt(u64);
        try self.window.interactions.pollTooltips(self.window, &self.app, .{ .nanoseconds = self.time_ns });
    }
    pub fn deinit(self: *Fixture) void {
        const a = self.app.allocator;
        self.window.destroy();
        self.root.deinit();
        self.text.deinit();
        self.app.deinit();
        a.destroy(self);
    }
    pub fn tree(self: *Fixture) *const Tree {
        return self.root.read(&self.app);
    }
    pub fn draw(self: *Fixture) !void {
        _ = try self.window.draw(try self.root.clone());
        try self.app.flush();
    }
    pub fn observe(self: *Fixture, reference: bool) !Snapshot {
        if (reference) {
            self.window.engine.clearLayoutCache();
            self.window.refresh();
        }
        if (self.window.dirty) try self.draw();
        return Snapshot.capture(self.window);
    }
    pub fn edit(self: *Fixture, kind: Kind) !Mutation {
        return self.root.update(&self.app, &Tree.Edit{ .kind = kind });
    }
    /// Share the immutable icon for comparable image IDs across both apps.
    fn shareIcon(self: *Fixture, other: *Fixture) !void {
        const resources = &other.tree().shared.resources;
        if (resources.image != null) return error.AlreadyInitialized;
        resources.image = (try self.tree().shared.resources.icon(self.app.allocator)).clone();
    }
    pub fn checkFresh(self: *Fixture) !void {
        const a = self.app.allocator;
        var model = try self.tree().snapshot();
        defer model.deinit();
        try self.draw();
        var actual = try Snapshot.capture(self.window);
        defer actual.deinit();
        var expected_ids: std.ArrayList(u64) = .empty;
        defer expected_ids.deinit(a);
        for (model.nodes.items) |*node| if (node.isKeyed()) {
            try expected_ids.append(a, node.id);
        };
        std.mem.sort(u64, expected_ids.items, {}, std.sort.asc(u64));
        if (!std.mem.eql(u64, expected_ids.items, actual.element_ids)) {
            std.debug.print("keyed model IDs {any}\nframe IDs {any}\n", .{ expected_ids.items, actual.element_ids });
            return error.ElementIdsDiverged;
        }
        const other = try fromSnapshot(a, self.app.io, &model);
        defer other.deinit();
        try self.shareIcon(other);
        var expected = try other.observe(false);
        defer expected.deinit();
        try compare(&actual, &expected);
    }
};

fn compare(actual: *const Snapshot, expected: *const Snapshot) !void {
    if (actual.eql(expected)) return;
    actual.diagnose(expected);
    return error.StaleFrame;
}

pub const FrameDriver = enum { when_dirty, adjacent_hover, cached_updates };

fn observePair(pair: [2]*Fixture, tooltip: bool) !void {
    var actual = try pair[0].observe(false);
    defer actual.deinit();
    var expected = try pair[1].observe(true);
    defer expected.deinit();
    try compare(&actual, &expected);
    if (tooltip and std.mem.findScalar(bool, actual.frame.tooltips, true) == null) return error.MissingTooltip;
}

/// Compare after each event without forcing the candidate to draw. Both
/// windows retain scroll, focus, drag and list state throughout the history.
pub fn compareFrames(a: Allocator, io: std.Io, config: m.Config, driver: FrameDriver, r: *m.Rng) !void {
    const left = try Fixture.init(a, io, config);
    defer left.deinit();
    const right = try Fixture.init(a, io, config);
    defer right.deinit();
    try left.shareIcon(right);
    const pair = [_]*Fixture{ left, right };
    const steps: usize = switch (config.paint) {
        .oracle => 26,
        .controls => 25,
        else => 24,
    };
    var step: ?usize = null;
    var kind: ?Kind = null;
    errdefer std.debug.print("frame history step {?}, mutation {?}, driver {s}, config {any}\n", .{ step, kind, @tagName(driver), config });
    try observePair(pair, false);
    for (0..steps) |i| {
        step = i;
        if (config.paint == .controls and i == 2) {
            for (pair) |fixture| try fixture.advance(.fromMilliseconds(600));
            try observePair(pair, true);
        }
        kind = if (config.paint == .workspace or config.paint == .controls or i == 0) null else switch (i) {
            1, 24, 25 => .root_color,
            2 => .child_popup,
            3 => .child_color,
            4 => .child_text,
            5 => .child_measured_content,
            else => blk: {
                const k = Kind.all[m.pick(r, Kind.all.len)];
                break :blk if (driver == .cached_updates and (k == .root_visibility or k == .child_visibility)) .child_color else k;
            },
        };
        for (pair) |fixture| {
            const w = fixture.window;
            const root = &fixture.root;
            const cx = &fixture.app;
            switch (config.paint) {
                .controls => if (i == 24) {
                    try root.update(cx, Tree.toggleSharedStyle);
                } else try Tree.controlUpdate(root, i, w, cx),
                .workspace => if (driver == .adjacent_hover and i % 4 == 2) {
                    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = Tree.workspacePosition(i / 4) } });
                } else try Tree.workspaceUpdate(root, i, w, cx),
                else => if (kind) |k| {
                    _ = try fixture.edit(k);
                },
            }
            if (config.paint == .oracle and i == 24) _ = try w.dispatchEvent(&.{ .scroll = .{ .position = point(px(48), px(48)), .delta = .{ .pixels = point(px(0), px(-32.5)) } } });
            if (config.paint == .oracle and i == 25) w.focusNext();
        }
        try observePair(pair, false);
    }
}

/// Keep layout nodes in one window and evict them in the other. Both draw
/// unconditionally, independent of dirty tracking, for 48 seeded changes.
pub fn compareLayoutCache(a: Allocator, io: std.Io, r: *m.Rng, cached: bool) !void {
    const seed = r.random(u64);
    const count = m.pick(r, 64);
    const density = @as(f64, @floatFromInt(r.random(u64) >> 12)) * 0x1p-53;
    const config = m.Config.init(seed, count).withEntityDensity(density).withHandlerDensity(0.2).withCachedViews(cached);
    const left = try Fixture.init(a, io, config);
    defer left.deinit();
    const right = try Fixture.init(a, io, config);
    defer right.deinit();
    try left.draw();
    try right.draw();
    for (0..48) |i| {
        const change = m.pick(r, 100);
        const kind = Kind.all[m.pick(r, Kind.all.len)];
        const size = g.size(px(m.real(r, 200, 1400)), px(m.real(r, 150, 1000)));
        const rem = px(m.real(r, 8, 24));
        const scale = ([_]f32{ 1, 1.25, 1.5, 2, 2.5 })[m.pick(r, 5)];
        const position = point(px(m.real(r, 0, 1200)), px(m.real(r, 0, 900)));
        errdefer std.debug.print("layout history step {d}, change {d}, {s}, scale {d}, rem {d}, config {any}\n", .{ i, change, @tagName(kind), scale, rem.value, config });
        for ([_]*Fixture{ left, right }) |fixture| {
            const w = fixture.window;
            switch (change) {
                0...59 => _ = try fixture.edit(kind),
                60...67 => try fixture.root.update(&fixture.app, Tree.churnElementIds),
                68...75 => try w.resize(size, w.scaleFactor()),
                76...81 => {
                    w.state.root_rem = rem;
                    w.refresh();
                },
                82...87 => try w.resize(w.viewportSize(), scale),
                88...93 => _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = position } }),
                else => fixture.app.notify(fixture.root.entityId()),
            }
        }
        right.window.engine.clearLayoutCache();
        try left.draw();
        try right.draw();
        var actual = try Snapshot.capture(left.window);
        defer actual.deinit();
        var expected = try Snapshot.capture(right.window);
        defer expected.deinit();
        try compare(&actual, &expected);
    }
}

/// A bounded property case with no external allocation. The stream seed
/// stays fixed while the initial size and edit sequence are minimized.
pub const RenderHistory = struct {
    seed: u64,
    count: usize,
    mutations: [24]Kind = @splat(.root_color),
    len: usize = 0,

    pub fn generate(seed: u64) RenderHistory {
        var r = m.Rng.init(seed);
        var history = RenderHistory{ .seed = seed, .count = r.range(1, 32), .len = r.range(1, 24) };
        for (history.mutations[0..history.len]) |*kind| kind.* = Kind.all[m.pick(&r, Kind.all.len)];
        return history;
    }
    pub fn replay(self: *const RenderHistory, a: Allocator, io: std.Io) !void {
        if (self.len > self.mutations.len) return error.InvalidHistory;
        const config = m.Config.init(self.seed, self.count).withEntityDensity(0.6).withHandlerDensity(0.3).withPaint(.oracle);
        const fixture = try Fixture.init(a, io, config);
        defer fixture.deinit();
        try fixture.draw();
        for (self.mutations[0..self.len]) |kind| {
            _ = try fixture.edit(kind);
            try fixture.checkFresh();
        }
    }
    const Failure = struct {
        a: Allocator,
        io: std.Io,
        reason: anyerror,
        fn matches(self: Failure, candidate: *const RenderHistory) bool {
            candidate.replay(self.a, self.io) catch |err| return err == self.reason;
            return false;
        }
    };
    /// Delete edits and reduce model size while retaining the same failure.
    /// Revisit earlier removals after every size change or successful deletion.
    pub fn shrink(self: *RenderHistory, predicate: anytype) void {
        while (true) {
            var changed = false;
            var i: usize = 0;
            while (self.len > 1 and i < self.len) {
                var candidate = self.*;
                candidate.len -= 1;
                std.mem.copyForwards(Kind, candidate.mutations[i..candidate.len], self.mutations[i + 1 .. self.len]);
                if (predicate.matches(&candidate)) {
                    self.* = candidate;
                    i = 0;
                    changed = true;
                } else i += 1;
            }
            for (1..@max(1, self.count)) |size| {
                var candidate = self.*;
                candidate.count = size;
                if (predicate.matches(&candidate)) {
                    self.* = candidate;
                    changed = true;
                    break;
                }
            }
            if (!changed) break;
        }
    }
    pub fn verify(self: RenderHistory, a: Allocator, io: std.Io) !void {
        self.replay(a, io) catch |err| {
            var reduced = self;
            if (err != error.OutOfMemory) reduced.shrink(Failure{ .a = a, .io = io, .reason = err });
            std.debug.print("replay with SEED={d} ITERATIONS=1, reduced count {d}, edits", .{ self.seed, reduced.count });
            for (reduced.mutations[0..reduced.len]) |kind| std.debug.print(" .{s}", .{@tagName(kind)});
            std.debug.print("\n", .{});
            return err;
        };
    }
};

test "GPUI tree history shrinking preserves seed and ordering" {
    var h = RenderHistory{ .seed = 99, .count = 20, .len = 5 };
    h.mutations[1] = .child_layout;
    h.mutations[3] = .child_color;
    const Predicate = struct {
        fn matches(_: @This(), candidate: *const RenderHistory) bool {
            if (candidate.count < 7) return false;
            var layout_seen = false;
            for (candidate.mutations[0..candidate.len]) |kind| {
                if (kind == .child_layout) layout_seen = true;
                if (kind == .child_color and layout_seen) return true;
            }
            return false;
        }
    };
    h.shrink(Predicate{});
    try std.testing.expectEqual(99, h.seed);
    try std.testing.expectEqual(7, h.count);
    try std.testing.expectEqualSlices(Kind, &.{ .child_layout, .child_color }, h.mutations[0..h.len]);
}
