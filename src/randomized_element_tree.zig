//! Seeded rendering fixtures. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/src/randomized_element_tree.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use RandomizedElementTree.init for a standalone model, or mount a config
//! with RandomizedElementTree.create(app, config). Draw a clone of the handle
//! with Window.draw. Mutate the mounted tree inside Entity.update and pass its
//! Context to applyMutation so GPUI invalidates the owning view.
//! Tree, snapshot and entity handles each own their storage. Use deinit on
//! each. Work counters and references into the model borrow until the next
//! edit or render. SEED and ITERATIONS replay the differential tests.
//! The adjacent-hover regression at seed 29 runs with and without cached views.
//! Scene comparisons inspect frame registrations and primitive contents.
//! They exclude atlas-local tile coordinates and do not compare GPU pixels.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const app = @import("app.zig");
const App = app.App;
const Entity = @import("entity.zig").Entity;
const Window = @import("window.zig").Window;
const geom = @import("geometry.zig");
const px = geom.px;
const point = geom.point;
const input = @import("interactive.zig");
const colors = @import("color.zig");
const m = @import("randomized_element_tree/model.zig");
const renderer = @import("randomized_element_tree/render.zig");
const Tree = RandomizedElementTree;
const Config = m.Config;
const Cx = app.Context(Tree);
const Kind = RandomizedElementTreeMutationKind;
const Mutation = RandomizedElementTreeMutation;
const Snapshot = m.Snapshot;
const Node = m.Node;

pub const RandomizedElementTreeConfig = m.Config;
pub const RandomizedElementTreeBounds = m.Bounds;
pub const RandomizedElementTreeTopology = m.Topology;
pub const TreePaint = m.TreePaint;
pub const RandomizedElementTreeSnapshot = m.Snapshot;
pub const RandomizedElementTreeAction = @import("action.zig").UnitAction("randomized_element_tree::RandomizedElementTreeAction");
pub const SceneSnapshot = @import("randomized_element_tree/oracle.zig").SceneSnapshot;
pub const PrimitiveCounts = @import("scene.zig").PrimitiveCounts;
pub const SeededRng = m.Rng;
pub const ChangeLocality = enum { localized, spread };
pub const RecoloredChildren = struct { recolored: usize, notified: usize };

pub const RandomizedElementTreeMutationKind = enum {
    root_color,
    root_opacity,
    root_border,
    root_bounds,
    root_clipping,
    root_visibility,
    root_text_style,
    root_scope,
    child_color,
    child_opacity,
    child_border,
    child_bounds,
    child_clipping,
    child_visibility,
    child_text,
    child_display,
    child_layout,
    child_text_style,
    child_measured_content,
    child_popup,
    reorder,
    insert,
    remove,
    remove_leaf,
    pub const all = std.enums.values(Kind);
};

/// The actual edit can differ from the request. Empty child selections
/// and impossible reorders fall back to an insertion.
pub const RandomizedElementTreeMutation = union(enum) {
    root_color,
    root_opacity,
    root_border,
    root_bounds,
    root_clipping,
    root_visibility,
    root_text_style,
    root_scope,
    child_color: Child,
    child_opacity: Child,
    child_border: Child,
    child_bounds: Child,
    child_clipping: Child,
    child_visibility: Child,
    child_text: Child,
    child_display: Child,
    child_layout: Child,
    child_text_style: Child,
    child_measured_content: Child,
    child_popup: Child,
    reordered: struct { element_id: u64, parent_id: ?u64, old_index: usize, new_index: usize },
    inserted: struct { element_id: u64, parent_id: ?u64, index: usize },
    removed: struct { element_id: u64, parent_id: ?u64, index: usize, removed_element_count: usize },
    pub const Child = struct { element_id: u64 };
};
const Applied = struct { mutation: Mutation, owner: ?u64 = null };

/// Compiled out of benchmark builds. The ID slice is in render order.
pub const RandomizedElementTreeWorkCounters = struct {
    root_render_count: usize = 0,
    entity_render_count: usize = 0,
    element_render_count: usize = 0,
    handler_registration_count: usize = 0,
    rendered_entity_ids: std.ArrayList(u64) = .empty,

    pub fn recordElement(self: *@This(), node: *const Node) void {
        if (!builtin.is_test) return;
        self.element_render_count += 1;
        self.handler_registration_count += node.features.handlerCount();
    }
};

/// A shared model survives any retained child view. The root drops the
/// entity map on release, breaking the back edge even if views outlive it.
pub const Shared = struct {
    refs: usize = 1,
    model: Snapshot,
    counters: RandomizedElementTreeWorkCounters = .{},
    entities: std.AutoHashMapUnmanaged(u64, Entity(ElementEntity)) = .empty,
    preference: ?Entity(bool) = null,
    resources: renderer.Resources = .{},

    fn release(self: *Shared) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const a = self.model.allocator;
        self.resources.deinit(a);
        if (self.preference) |*pref| pref.deinit();
        self.counters.rendered_entity_ids.deinit(a);
        self.model.deinit();
        a.destroy(self);
    }
};

const ElementEntity = struct {
    shared: *Shared,
    id: u64,
    focus: ?@import("focus.zig").FocusHandle = null,
    observation: ?@import("subscription.zig").Subscription = null,
    const Context = app.Context(ElementEntity);

    const Builder = struct {
        shared: *Shared,
        id: u64,
        pub fn call(self: *const @This(), cx: *Context) !ElementEntity {
            self.shared.refs += 1;
            var out = ElementEntity{ .shared = self.shared, .id = self.id };
            errdefer out.deinit();
            if (self.shared.preference) |*pref| {
                out.observation = try cx.observe(pref, onPreference);
                if (self.id == 1) out.focus = (try cx.app.focusHandle()).tabStop(true);
            }
            return out;
        }
    };
    fn onPreference(_: *ElementEntity, _: *const Entity(bool), cx: *Context) void {
        cx.notify();
    }
    pub fn deinit(self: *ElementEntity) void {
        if (self.focus) |*focus| focus.deinit();
        if (self.observation) |*observer| observer.deinit();
        self.shared.release();
    }
    pub fn render(self: *ElementEntity, w: *Window, cx: *Context) anyerror!Window.AnyElement {
        if (builtin.is_test) {
            const counters = &self.shared.counters;
            try counters.rendered_entity_ids.append(self.shared.model.allocator, self.id);
            counters.entity_render_count += 1;
        }
        return renderer.entity(self.shared, self.id, if (self.focus) |*focus| focus else null, w, cx.app);
    }
};

pub const RandomizedElementTree = struct {
    shared: *Shared,
    config: Config,
    rng: m.Rng,

    pub fn init(a: Allocator, seed: u64, count: usize) !Tree {
        return fromConfig(a, Config.init(seed, count));
    }
    /// Construct only the value model, without mounting persistent entities.
    pub fn fromConfig(a: Allocator, config: Config) !Tree {
        var rng = m.Rng.init(config.seed);
        const shared = try a.create(Shared);
        errdefer a.destroy(shared);
        shared.* = .{ .model = try Snapshot.init(a, config, &rng) };
        return .{ .shared = shared, .config = config, .rng = rng };
    }
    /// Build with persistent children in the given app.
    pub fn initWithConfig(config: Config, cx: *Cx) !Tree {
        var out = try fromConfig(cx.app.allocator, config);
        errdefer out.deinit();
        try out.synchronizeEntities(cx.app);
        return out;
    }
    pub fn create(cx: *App, config: Config) !Entity(Tree) {
        const Builder = struct {
            config: Config,
            pub fn call(self: *const @This(), context: *Cx) !Tree {
                return initWithConfig(self.config, context);
            }
        };
        return cx.new(Tree, &Builder{ .config = config });
    }
    /// Clone a borrowed snapshot, restarting the mutation stream at zero.
    pub fn fromSnapshot(a: Allocator, state: *const Snapshot) !Tree {
        const shared = try a.create(Shared);
        errdefer a.destroy(shared);
        shared.* = .{ .model = try state.clone(a) };
        return .{ .shared = shared, .config = Config.init(0, state.descendantCount()), .rng = .init(0) };
    }
    pub fn fromSnapshotWithEntities(state: *const Snapshot, cx: *App) !Tree {
        var out = try fromSnapshot(cx.allocator, state);
        errdefer out.deinit();
        try out.synchronizeEntities(cx);
        return out;
    }
    pub fn deinit(self: *Tree) void {
        const map = &self.shared.entities;
        var it = map.valueIterator();
        while (it.next()) |handle| handle.deinit();
        map.deinit(self.shared.model.allocator);
        map.* = .empty;
        self.shared.release();
        self.* = undefined;
    }
    pub fn snapshot(self: *const Tree) !Snapshot {
        return self.shared.model.clone(self.shared.model.allocator);
    }
    pub fn model(self: *const Tree) *const Snapshot {
        return &self.shared.model;
    }
    pub fn workCounters(self: *const Tree) *const RandomizedElementTreeWorkCounters {
        return &self.shared.counters;
    }
    pub fn resetWorkCounters(self: *Tree) void {
        const counters = &self.shared.counters;
        counters.rendered_entity_ids.clearRetainingCapacity();
        counters.* = .{ .rendered_entity_ids = counters.rendered_entity_ids };
    }
    pub fn render(self: *Tree, w: *Window, _: *Cx) anyerror!Window.AnyElement {
        if (builtin.is_test) self.shared.counters.root_render_count += 1;
        return renderer.root(self.shared, w);
    }
    fn synchronizeEntities(self: *Tree, cx: *App) !void {
        const shared = self.shared;
        const map = &shared.entities;
        const a = shared.model.allocator;
        if (shared.model.render_options.paint == .controls and shared.preference == null) shared.preference = try cx.create(false);
        var it = map.iterator();
        while (it.next()) |entry| {
            if (shared.model.positions.contains(entry.key_ptr.*)) continue;
            entry.value_ptr.deinit();
            map.removeByPtr(entry.key_ptr);
        }
        for (shared.model.nodes.items) |*n| {
            if (!n.is_entity or map.contains(n.id)) continue;
            try map.ensureUnusedCapacity(a, 1);
            const handle = try cx.new(ElementEntity, &ElementEntity.Builder{ .shared = shared, .id = n.id });
            map.putAssumeCapacityNoClobber(n.id, handle);
        }
    }
    fn notifyOwner(self: *const Tree, owner: ?u64, cx: *Cx) void {
        if (owner) |id| if (self.shared.entities.getPtr(id)) |handle| return cx.app.notify(handle.entityId());
        cx.notify();
    }
    pub fn randomElementId(self: *Tree) ?u64 {
        const nodes = self.model().nodes.items;
        return if (nodes.len == 0) null else nodes[m.pick(&self.rng, nodes.len)].id;
    }
    pub fn alternateElementColor(self: *Tree, id: u64, cx: *Cx) bool {
        const model_ = &self.shared.model;
        const n = &model_.nodes.items[model_.positions.get(id) orelse return false];
        n.style.background = if (std.meta.eql(n.style.background, colors.red())) colors.hsla(0.5, 1, 0.5, 1) else colors.red();
        self.notifyOwner(n.owner, cx);
        return true;
    }
    pub fn churnElementIds(self: *Tree, cx: *Cx) void {
        self.shared.model.render_options.id_generation +%= 1;
        cx.notify();
    }
    pub fn insertChild(self: *Tree) !Mutation {
        return (try self.insert(null)).mutation;
    }
    pub fn removeChild(self: *Tree) ?Mutation {
        return (self.remove(false) orelse return null).mutation;
    }
    pub fn mutate(self: *Tree) !Mutation {
        return self.applyMutationWithoutNotification(Kind.all[m.pick(&self.rng, Kind.all.len)]);
    }
    /// Apply a particular model edit without notifying a window. Use this
    /// on standalone models, as it does not synchronize mounted entities.
    pub fn applyMutationWithoutNotification(self: *Tree, kind: Kind) !Mutation {
        return (try self.apply(kind, null)).mutation;
    }
    pub fn applyRandomMutation(self: *Tree, cx: *Cx) !Mutation {
        return self.applyMutation(Kind.all[m.pick(&self.rng, Kind.all.len)], cx);
    }
    pub fn applyMutation(self: *Tree, kind: Kind, cx: *Cx) !Mutation {
        const applied = try self.apply(kind, cx.app);
        if (applied.mutation == .removed) try self.synchronizeEntities(cx.app);
        self.notifyOwner(applied.owner, cx);
        return applied.mutation;
    }
    fn apply(self: *Tree, kind: Kind, cx: ?*App) !Applied {
        const state = &self.shared.model;
        const r = &self.rng;
        switch (kind) {
            .insert => return self.insert(cx),
            .remove, .remove_leaf => return self.remove(kind == .remove_leaf) orelse self.insert(cx),
            .reorder => return self.reorder() orelse self.insert(cx),
            .root_color, .root_opacity, .root_border, .root_bounds, .root_clipping, .root_visibility, .root_text_style, .root_scope => {
                const root = &state.root;
                switch (kind) {
                    .root_color => root.background = m.color(r),
                    .root_opacity => root.opacity = m.real(r, 0.25, 1),
                    .root_border => root.randomizeBorder(r),
                    .root_bounds => {
                        root.width = m.real(r, 520, 980);
                        root.height = m.real(r, 360, 760);
                    },
                    .root_clipping => root.clipped = !root.clipped,
                    .root_visibility => root.visible = !root.visible,
                    .root_text_style => root.rich.text.mutate(r),
                    .root_scope => state.render_options.root_scope = (state.render_options.root_scope + 1) % 3,
                    else => unreachable,
                }
                return .{ .mutation = styleMutation(kind, 0) };
            },
            else => {},
        }
        if (state.nodes.items.len == 0) return self.insert(cx);
        const n = &state.nodes.items[m.pick(r, state.nodes.items.len)];
        const style = &n.style;
        switch (kind) {
            .child_color => style.background = m.color(r),
            .child_opacity => style.opacity = m.real(r, 0.25, 1),
            .child_border => style.randomizeBorder(r),
            .child_bounds => {
                style.width = if (m.chance(r, 0.02)) 0 else m.real(r, 36, 220);
                style.height = if (m.chance(r, 0.02)) 0 else m.real(r, 28, 180);
            },
            .child_clipping => style.clipped = !style.clipped,
            .child_visibility => style.visible = !style.visible,
            .child_text => style.label = m.changeLabel(r, style.label),
            .child_display => style.rich.display_none = !style.rich.display_none,
            .child_layout => style.mutateLayout(r),
            .child_text_style => {
                style.rich.text_override = true;
                style.rich.text.mutate(r);
            },
            .child_measured_content => style.rich.mutateMeasured(r),
            .child_popup => style.rich.mutatePopup(r),
            else => unreachable,
        }
        return .{ .mutation = styleMutation(kind, n.id), .owner = n.owner };
    }
    fn styleMutation(kind: Kind, id: u64) Mutation {
        return switch (kind) {
            .insert, .reorder, .remove, .remove_leaf => unreachable,
            inline else => |tag| if (comptime std.mem.startsWith(u8, @tagName(tag), "root_")) @unionInit(Mutation, @tagName(tag), {}) else @unionInit(Mutation, @tagName(tag), .{ .element_id = id }),
        };
    }
    fn insert(self: *Tree, cx: ?*App) !Applied {
        const state = &self.shared.model;
        if (state.next_element_id == std.math.maxInt(u64)) return error.ElementIdExhausted;
        const len = state.nodes.items.len;
        try state.reserve(len + 1);
        var r = self.rng;
        const at = r.range(0, len);
        const parent = if (at < len) &state.nodes.items[at] else null;
        const owner = if (parent) |p| p.owner else null;
        const index = if (parent) |p| p.child_count else state.root_count;
        const pos = if (parent) |p| p.end else len;
        var n = Node.random(state.next_element_id, self.config, &r);
        n.parent = if (parent) |p| p.id else null;
        // Reserve and create before publishing an edit. A failed allocation
        // must leave a usable model and the original mutation stream.
        if (cx) |context| {
            try self.synchronizeEntities(context);
            if (n.is_entity) {
                try self.shared.entities.ensureUnusedCapacity(state.allocator, 1);
                const handle = try context.new(ElementEntity, &ElementEntity.Builder{ .shared = self.shared, .id = n.id });
                self.shared.entities.putAssumeCapacityNoClobber(n.id, handle);
            }
        }
        state.nodes.insertAssumeCapacity(pos, n);
        state.next_element_id += 1;
        self.rng = r;
        state.reindex();
        return .{ .mutation = .{ .inserted = .{ .element_id = n.id, .parent_id = n.parent, .index = index } }, .owner = owner };
    }
    fn remove(self: *Tree, leaf_only: bool) ?Applied {
        const state = &self.shared.model;
        const nodes = state.nodes.items;
        if (nodes.len == 0) return null;
        var at: usize = 0;
        if (leaf_only) {
            var count: usize = 0;
            for (nodes) |*n| count += @intFromBool(n.child_count == 0);
            var remaining = m.pick(&self.rng, count);
            while (at < nodes.len) : (at += 1) {
                if (nodes[at].child_count != 0) continue;
                if (remaining == 0) break;
                remaining -= 1;
            }
        } else at = m.pick(&self.rng, nodes.len);
        const n = &nodes[at];
        const owner = if (n.parent) |id| state.node(id).?.owner else null;
        const count = n.end - at;
        const result = Mutation{ .removed = .{ .element_id = n.id, .parent_id = n.parent, .index = n.index, .removed_element_count = count } };
        for (nodes[at..n.end]) |*removed| self.shared.resources.remove(removed.id);
        state.nodes.replaceRangeAssumeCapacity(at, count, &.{});
        state.reindex();
        return .{ .mutation = result, .owner = owner };
    }
    fn reorder(self: *Tree) ?Applied {
        const state = &self.shared.model;
        const nodes = state.nodes.items;
        var count: usize = @intFromBool(state.root_count >= 2);
        for (nodes) |*n| count += @intFromBool(n.child_count >= 2);
        if (count == 0) return null;
        var target = m.pick(&self.rng, count);
        var parent: ?*const Node = null;
        var first: usize = 0;
        if (state.root_count < 2 or target != 0) {
            target -= @intFromBool(state.root_count >= 2);
            for (nodes, 0..) |*n, i| {
                if (n.child_count < 2) continue;
                if (target == 0) {
                    parent = n;
                    first = i + 1;
                    break;
                }
                target -= 1;
            }
        }
        const children = if (parent) |p| p.child_count else state.root_count;
        const old = m.pick(&self.rng, children);
        var new = m.pick(&self.rng, children - 1);
        if (new >= old) new += 1;
        var a = first;
        for (0..@min(old, new)) |_| a = nodes[a].end;
        var b = a;
        for (0..@max(old, new) - @min(old, new)) |_| b = nodes[b].end;
        const moved = &nodes[if (old < new) a else b];
        const result = Mutation{ .reordered = .{ .element_id = moved.id, .old_index = old, .new_index = new, .parent_id = moved.parent } };
        const owner = if (parent) |p| p.owner else null;
        std.mem.rotate(Node, nodes[a..nodes[b].end], if (old < new) nodes[a].end - a else b - a);
        state.reindex();
        return .{ .mutation = result, .owner = owner };
    }

    /// Partial Fisher-Yates selection, with a stable subtree-first partition
    /// for localized edits. Notify each distinct owner exactly once.
    pub fn recolorChildren(self: *Tree, requested: usize, locality: ChangeLocality, cx: *Cx) !RecoloredChildren {
        const state = &self.shared.model;
        const nodes = state.nodes.items;
        const a = state.allocator;
        const count = @min(requested, nodes.len);
        const order = try a.alloc(usize, nodes.len);
        defer a.free(order);
        var owners: std.AutoHashMapUnmanaged(?u64, void) = .empty;
        defer owners.deinit(a);
        try owners.ensureTotalCapacity(a, @intCast(count));
        for (order, 0..) |*ix, i| ix.* = i;
        if (locality == .localized) {
            var choice = m.pick(&self.rng, @max(1, state.entityCount()));
            for (nodes, 0..) |*n, i| {
                if (!n.is_entity) continue;
                if (choice == 0) {
                    std.mem.rotate(usize, order[0..n.end], i);
                    break;
                }
                choice -= 1;
            }
        }
        const end = if (locality == .spread) order.len else count;
        for (0..count) |i| std.mem.swap(usize, &order[i], &order[self.rng.range(i, end - 1)]);
        for (order[0..count]) |index| {
            const node = &nodes[index];
            owners.putAssumeCapacity(node.owner, {});
            node.style.background = m.color(&self.rng);
        }
        var it = owners.keyIterator();
        while (it.next()) |owner| self.notifyOwner(owner.*, cx);
        return .{ .notified = owners.count(), .recolored = count };
    }
    pub fn toggleSharedStyle(self: *const Tree, cx: *Cx) !void {
        const pref = if (self.shared.preference) |*p| p else return error.NotControls;
        try pref.update(cx.app, struct {
            fn toggle(value: *bool, context: *app.Context(bool)) void {
                value.* = !value.*;
                context.notify();
            }
        }.toggle);
    }
    pub fn resizeControl(self: *Tree, cx: *Cx) !void {
        const state = &self.shared.model;
        const node = &state.nodes.items[state.positions.get(1) orelse return error.MissingControl];
        node.style.width = if (node.style.width == 154) 180 else 154;
        self.notifyOwner(1, cx);
    }
    pub fn workspacePosition(target: usize) geom.Point(geom.Pixels) {
        return point(px(50 + @as(f32, @floatFromInt(target % 5)) * 128), px(30 + @as(f32, @floatFromInt(target / 5 % 4)) * 28));
    }
    pub const Edit = struct {
        kind: Kind,
        pub fn call(self: *const Edit, tree: *Tree, cx: *Cx) !Mutation {
            return tree.applyMutation(self.kind, cx);
        }
    };
    pub fn workspaceUpdate(root: *const Entity(Tree), step: usize, w: *Window, cx: *App) !void {
        const index = step % 8;
        const kind: Kind = switch (index) {
            0 => .root_color,
            1, 5 => .child_text,
            2, 6 => {
                _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = if (index == 2) workspacePosition(step / 8) else point(px(-1), px(-1)) } });
                return;
            },
            3 => .child_popup,
            4 => .child_bounds,
            else => .child_text_style,
        };
        _ = try root.update(cx, &Edit{ .kind = kind });
    }
    pub fn controlUpdate(root: *const Entity(Tree), step: usize, w: *Window, cx: *App) !void {
        const source = point(px(56), px(16));
        const target = point(px(222), px(16));
        const event: input.PlatformInput = switch (step % 12) {
            0 => return root.update(cx, struct {
                fn edit(tree: *Tree, context: *Cx) void {
                    _ = tree.alternateElementColor(1, context);
                }
            }.edit),
            1 => .{ .mouse_move = .{ .position = source } },
            2 => .{ .mouse_down = .{ .position = source, .click_count = 1 } },
            3, 4 => .{ .mouse_move = .{ .position = if (step % 12 == 3) point(px(90), px(16)) else target, .pressed_button = .left } },
            5 => .{ .mouse_up = .{ .position = target, .click_count = 1 } },
            6 => {
                const handle = root.read(cx).shared.entities.getPtr(1) orelse return error.MissingControl;
                const child = handle.read(cx);
                if (child.focus) |*focus| return w.focus(focus, cx);
                return error.MissingControl;
            },
            7 => .{ .key_down = .{ .keystroke = .{ .key = "tab" } } },
            8, 10 => .{ .scroll = .{ .position = target, .delta = .{ .pixels = point(px(0), px(if (step % 12 == 8) -72 else 72)) } } },
            9 => return root.update(cx, resizeControl),
            else => .{ .mouse_move = .{ .position = point(px(1150), px(740)) } },
        };
        _ = try w.dispatchEvent(&event);
    }
};

pub fn reportSceneStats(scene: *const @import("scene.zig").Scene, label: []const u8) void {
    const key = "GPUI_BENCH_SCENE_STATS";
    const value = if (builtin.link_libc) std.mem.span(std.c.getenv(key) orelse return) else if (builtin.is_test and std.process.Environ.Block == std.process.Environ.PosixBlock) std.testing.environ.getPosix(key) orelse return else return;
    if (!std.mem.eql(u8, value, "1")) return;
    const counts = scene.primitiveCounts();
    var batches = scene.batches();
    var n: usize = 0;
    while (batches.next() != null) n += 1;
    std.debug.print("scene stats {s}: batches={d}, primitives={d} {any}\n", .{ label, n, counts.total(), counts });
}

test {
    _ = @import("randomized_element_tree/tests.zig");
}

const harness = @import("randomized_element_tree/harness.zig");
pub const Fixture = harness.Fixture;
pub const FrameDriver = harness.FrameDriver;
pub const compareFrames = harness.compareFrames;
pub const compareLayoutCache = harness.compareLayoutCache;
pub const RenderHistory = harness.RenderHistory;
