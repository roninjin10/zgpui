//! Lifecycle for a single, concrete element. Layout and prepaint state
//! remain typed until erased by AnyElement.
const std = @import("std");
const Allocator = std.mem.Allocator;
const App = @import("../app.zig").App;
const g = @import("../geometry.zig");
const DispatchNodeId = @import("../key_dispatch.zig").DispatchNodeId;
const GlobalElementId = @import("id.zig").GlobalElementId;
const ElementId = @import("id.zig").ElementId;
const common = @import("common.zig");
const unwrap = common.unwrap;
const Bounds = g.Bounds(g.Pixels);

pub const Phase = enum { start, request_layout, layout_computed, prepaint, painted, failed };

/// The inspector borrows this path during buildInspectorElementId. Clone
/// global_id before retaining it in the inspector or the returned handle.
pub const InspectorElementPath = struct {
    global_id: GlobalElementId,
    source_location: std.lang.SourceLocation,
};

pub fn Drawable(comptime Family: type, comptime E: type, comptime erased: bool) type {
    const W = Family.Window;
    const LayoutId = Family.LayoutId;
    const Space = Family.Space;
    const InspectorId = Family.InspectorElementId;
    // A typed caller owns the full request state. Erased drawing drops it
    // internally, so an element can supply matching hooks that retain only
    // the fields needed by its own prepaint and paint passes.
    const compact = erased and @hasDecl(E, "ErasedLayoutOps") and E.ErasedLayoutOps != void;
    const Req = if (compact) E.ErasedLayoutOps.Request else E.RequestLayoutState;
    const Prep = E.PrepaintState;
    // Only the erased handle pins the drawable for the entire request and
    // drops both states itself. A typed caller may move the returned state.
    const has_scratch = erased and @hasDecl(E, "RequestLayoutScratch") and std.meta.hasFn(E, "requestLayoutWithScratch");
    const accessible = @hasDecl(W, "A11y") and std.meta.hasFn(E, "a11yRole");
    // Only the private erased drawable can omit this field. Public typed
    // drawables and hosts with their own inspector keep the usual handle.
    const store_inspector = !erased or W != @import("../window.zig").Window or @import("../inspector.zig").enabled;

    return struct {
        const Self = @This();
        element: E,
        phase: Phase = .start,
        busy: bool = false,
        layout_id: LayoutId = undefined,
        available_space: Space = undefined,
        node_id: DispatchNodeId = undefined,
        bounds: Bounds = undefined,
        global_id: ?GlobalElementId = null,
        inspector_id: if (store_inspector) ?InspectorId else void = if (store_inspector) null else {},
        request: ?Req = null,
        request_scratch: if (has_scratch) E.RequestLayoutScratch else void = undefined,
        prepared: ?Prep = null,
        state_allocator: ?Allocator = null,

        /// The caller of typed paint owns both states and must deinit them.
        /// An erased paint drops them automatically.
        pub const Painted = struct {
            request: Req,
            prepaint: Prep,
            allocator: Allocator,

            pub fn deinit(self: *Painted) void {
                common.drop(self.allocator, &self.request);
                common.drop(self.allocator, &self.prepaint);
                self.* = undefined;
            }
        };

        pub fn init(element: E) Self {
            return .{ .element = element };
        }

        /// Write only initialized fields directly into the destination slot,
        /// leaving scratch/layout fields uninitialized until requestLayout.
        pub fn initInPlace(dst: *Self, element: *const E) void {
            dst.element = element.*;
            dst.phase = .start;
            dst.busy = false;
            dst.global_id = null;
            if (store_inspector) dst.inspector_id = null;
            dst.request = null;
            dst.prepared = null;
            dst.state_allocator = null;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            if (self.busy) @panic("cannot release an active GPUI element");
            const a = self.state_allocator orelse allocator;
            common.drop(a, &self.request);
            common.drop(a, &self.prepared);
            self.finishIdentity(a);
            common.drop(allocator, &self.element);
            self.* = undefined;
        }

        fn finishIdentity(self: *Self, allocator: Allocator) void {
            if (store_inspector) {
                common.drop(allocator, &self.inspector_id);
                self.inspector_id = null;
            }
            if (self.global_id) |*id| id.deinit();
            self.global_id = null;
        }

        inline fn localId(self: *const Self) ?ElementId {
            // Interactive builders reserve id(value) for assigning an ID.
            if (comptime std.meta.hasFn(E, "elementId")) return self.element.elementId();
            return if (comptime std.meta.hasFn(E, "id")) self.element.id() else null;
        }

        fn sourceLocation(self: *const Self) ?std.lang.SourceLocation {
            return if (comptime std.meta.hasFn(E, "sourceLocation")) self.element.sourceLocation() else null;
        }

        fn idPtr(self: *const Self) ?*const GlobalElementId {
            return if (self.global_id) |*id| id else null;
        }

        fn inspectorPtr(self: *const Self) ?*const InspectorId {
            if (!store_inspector) return null;
            return if (self.inspector_id) |*id| id else null;
        }

        // During mutable element callbacks only borrow local IDs from the
        // snapshot, even if the element replaces its own name or parent.
        inline fn pushIdentity(self: *Self, window: *W, first: bool) !bool {
            const local = self.localId() orelse {
                if (self.global_id != null) return error.ChangedElementId;
                return false;
            };
            return self.pushNamed(window, first, &local);
        }

        // Keep stack growth, snapshotting and comparison off the anonymous
        // path. Always read the element's current ID before deciding.
        noinline fn pushNamed(self: *Self, window: *W, first: bool, local: *const ElementId) !bool {
            const stack = &window.element_id_stack;
            try stack.push(local.*);
            errdefer _ = stack.pop();
            if (first) {
                self.global_id = if (comptime @hasDecl(E, "ElementStateKey") and @hasField(W, "element_states"))
                    try window.element_states.snapshotId(E.ElementStateKey, stack)
                else
                    try stack.globalId();
            } else if (self.global_id == null or !stack.matches(self.global_id.?)) {
                return error.ChangedElementId;
            }
            const last = stack.ids.items.len - 1;
            stack.ids.items[last] = self.global_id.?.ids[last];
            return true;
        }

        fn prepareInspector(self: *Self, window: *W) !void {
            if (comptime store_inspector and std.meta.hasFn(W, "inspectorEnabled")) {
                if (!window.inspectorEnabled()) return;
                const location = self.sourceLocation() orelse return;
                var path: InspectorElementPath = .{
                    .global_id = if (self.global_id) |id| id.clone() else try window.element_id_stack.globalId(),
                    .source_location = location,
                };
                defer path.global_id.deinit();
                self.inspector_id = try unwrap(window.buildInspectorElementId(&path));
            }
        }

        pub fn requestLayout(self: *Self, window: *W, cx: *App) anyerror!LayoutId {
            if (self.busy) return error.ReentrantDraw;
            if (self.phase != .start) return error.LayoutAlreadyRequested;
            self.busy = true;
            defer self.busy = false;
            self.state_allocator = cx.allocator;
            errdefer self.finishIdentity(cx.allocator);
            const pushed = try self.pushIdentity(window, true);
            defer if (pushed) {
                _ = window.element_id_stack.pop();
            };
            try self.prepareInspector(window);
            // A failing user callback may have consumed part of its input.
            // Quarantine it instead of invoking the callback a second time.
            errdefer self.phase = .failed;
            const result: Family.LayoutRequest(Req) = if (E == Family.AnyElement)
                .{ .layout_id = try self.element.requestLayout(window, cx), .state = {} }
            else if (compact)
                try unwrap(E.ErasedLayoutOps.requestLayout(&self.element, self.idPtr(), self.inspectorPtr(), window, cx))
            else if (has_scratch)
                try unwrap(self.element.requestLayoutWithScratch(self.idPtr(), self.inspectorPtr(), window, cx, &self.request_scratch))
            else
                try unwrap(self.element.requestLayout(self.idPtr(), self.inspectorPtr(), window, cx));
            self.layout_id = result.layout_id;
            self.request = result.state;
            self.phase = .request_layout;
            return result.layout_id;
        }

        pub fn layoutAsRoot(self: *Self, available: Space, window: *W, cx: *App) anyerror!g.Size(g.Pixels) {
            if (self.busy) return error.ReentrantDraw;
            if (self.phase == .start) _ = try self.requestLayout(window, cx);
            if (self.phase != .request_layout and self.phase != .layout_computed) return error.CannotMeasureAfterPrepaint;
            self.busy = true;
            defer self.busy = false;
            if (self.phase != .layout_computed or !self.available_space.eql(available)) {
                try unwrap(window.computeLayout(self.layout_id, available, cx));
                self.available_space = available;
                self.phase = .layout_computed;
            }
            const bounds: Bounds = try unwrap(window.layoutBounds(self.layout_id));
            return bounds.size;
        }

        /// Start a subtree transaction even for an anonymous container.
        /// A failing sibling must not leave earlier children in the tree.
        fn prepareAccessible(self: *Self, window: *W, cx: *App) !void {
            const a11y = &window.a11y;
            const checkpoint = a11y.beginTransaction();
            defer a11y.endTransaction();
            errdefer a11y.rollback(checkpoint);
            var scope: ?W.A11y.A11ySubtreeBuilder = null;
            if (accessible) {
                if (self.idPtr()) |id| {
                    if (self.element.a11yRole()) |role| {
                        var node = W.A11y.Node.init(role);
                        const scale = window.scaleFactor();
                        node.bounds = W.A11y.a11yDeviceRect(self.bounds, scale);
                        if (comptime std.meta.hasFn(E, "writeA11yInfo")) try unwrap(self.element.writeA11yInfo(&node));

                        // beginElement copies debug strings into frame storage.
                        const debug = @import("builtin").mode == .debug;
                        const leaf: ?[]u8 = if (debug) try std.fmt.allocPrint(cx.allocator, "{f}", .{id.ids[id.ids.len - 1]}) else null;
                        defer if (leaf) |s| cx.allocator.free(s);
                        const source: ?std.lang.SourceLocation = if (debug) self.sourceLocation() else null;
                        const location: ?[]u8 = if (source) |s| try std.fmt.allocPrint(cx.allocator, "{s}:{d}:{d}", .{ s.file, s.line, s.column }) else null;
                        defer if (location) |s| cx.allocator.free(s);
                        const creator: W.A11y.NodeCreator = if (comptime std.meta.hasFn(W, "currentView"))
                            a11y.nodeCreator(window.currentView(), leaf, location)
                        else
                            .{ .element_id = leaf, .source_location = location };
                        scope = try a11y.beginElement(id.accesskitNodeId(), node, self.bounds, scale, creator);
                    }
                }
            }
            self.prepared = try self.prepare(window, cx);
            if (scope) |*builder| {
                if (comptime std.meta.hasFn(E, "writeA11ySyntheticChildren")) {
                    try unwrap(self.element.writeA11ySyntheticChildren(&self.prepared.?, builder));
                } else if (comptime std.meta.hasFn(E, "a11ySyntheticChildren")) {
                    try unwrap(self.element.a11ySyntheticChildren(&self.prepared.?, builder));
                }
            }
            try a11y.endElement(scope);
        }

        fn prepare(self: *Self, window: *W, cx: *App) !Prep {
            self.node_id = try unwrap(window.pushDispatchNode(self.layout_id));
            defer window.popDispatchNode();
            if (E == Family.AnyElement) {
                try self.element.prepaintChild(window, cx);
                return {};
            }
            if (compact) return E.ErasedLayoutOps.prepaint(&self.element, self.idPtr(), self.inspectorPtr(), self.bounds, &self.request.?, window, cx);
            return self.element.prepaint(self.idPtr(), self.inspectorPtr(), self.bounds, &self.request.?, window, cx);
        }

        pub fn prepaint(self: *Self, window: *W, cx: *App) anyerror!void {
            if (self.busy) return error.ReentrantDraw;
            if (self.phase != .request_layout and self.phase != .layout_computed) return error.InvalidPrepaintPhase;
            self.busy = true;
            defer self.busy = false;
            const pushed = try self.pushIdentity(window, false);
            defer if (pushed) {
                _ = window.element_id_stack.pop();
            };
            self.bounds = try unwrap(window.layoutBounds(self.layout_id));
            errdefer self.phase = .failed;
            if (@hasDecl(W, "A11y") and window.a11y.isActive()) {
                try self.prepareAccessible(window, cx);
            } else {
                self.prepared = try self.prepare(window, cx);
            }
            self.phase = .prepaint;
        }

        pub fn paint(self: *Self, window: *W, cx: *App) anyerror!Painted {
            if (self.busy) return error.ReentrantDraw;
            if (self.phase != .prepaint) return error.InvalidPaintPhase;
            self.busy = true;
            defer self.busy = false;
            {
                const pushed = try self.pushIdentity(window, false);
                defer if (pushed) {
                    _ = window.element_id_stack.pop();
                };
                try unwrap(window.setActiveDispatchNode(self.node_id));
                errdefer self.phase = .failed;
                if (E == Family.AnyElement) {
                    try self.element.paint(window, cx);
                } else if (compact) {
                    try unwrap(E.ErasedLayoutOps.paint(&self.element, self.idPtr(), self.inspectorPtr(), self.bounds, &self.request.?, &self.prepared.?, window, cx));
                } else {
                    try unwrap(self.element.paint(self.idPtr(), self.inspectorPtr(), self.bounds, &self.request.?, &self.prepared.?, window, cx));
                }
            }
            const result: Painted = .{
                .request = self.request.?,
                .prepaint = self.prepared.?,
                .allocator = self.state_allocator.?,
            };
            self.request = null;
            self.prepared = null;
            self.phase = .painted;
            self.finishIdentity(result.allocator);
            return result;
        }
    };
}

test "element detects a Div gaining or losing its ID between erased passes" {
    const t = std.testing;
    const W = @import("../window.zig").Window;
    const Div = @import("../div.zig").Div(W);
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(.init(g.px(200), g.px(100)), 1);
    defer fixture.deinit();
    const w = fixture.window;
    const cx = &fixture.app;
    try w.element_states.beginFrame();
    defer w.element_states.endFrame() catch unreachable;
    for ([_]bool{ false, true }) |named| {
        var div = try Div.init(t.allocator);
        if (named) div = div.id("row");
        var erased = try div.intoAny();
        defer erased.deinit();
        _ = try erased.layoutAsRoot(@import("../layout.zig").AvailableSpace.maxSize(), w, cx);
        const inner = (try erased.downcastMut(Div)).?;
        inner.interactivity().element_id = if (named) null else .from("row");
        try t.expectError(error.ChangedElementId, erased.prepaintChild(w, cx));
        try t.expectEqual(0, w.element_id_stack.ids.items.len);
        inner.interactivity().element_id = if (named) .from("row") else null;
        try erased.prepaintChild(w, cx);
        inner.interactivity().element_id = if (named) null else .from("row");
        try t.expectError(error.ChangedElementId, erased.paint(w, cx));
        try t.expectEqual(0, w.element_id_stack.ids.items.len);
    }
}

test "element only omits private inspector storage for a disabled built-in host" {
    const t = std.testing;
    const Elements = @import("protocol.zig").Elements;
    const Builtin = Elements(@import("../window.zig").Window);
    const Typed = Builtin.Drawable(Builtin.Empty);
    const Erased = Drawable(Builtin, Builtin.Empty, true);
    try t.expect(@FieldType(Typed, "inspector_id") == ?Builtin.InspectorElementId);
    if (@import("../inspector.zig").enabled) {
        try t.expect(@FieldType(Erased, "inspector_id") == ?Builtin.InspectorElementId);
    } else {
        try t.expect(@FieldType(Erased, "inspector_id") == void);
        try t.expect(@sizeOf(Erased) < @sizeOf(Typed));
        const item = Erased.init(.{});
        try t.expect(item.inspectorPtr() == null);
    }

    const Custom = Elements(struct {
        pub const LayoutId = usize;
        pub const AvailableSpace = @import("../layout.zig").AvailableSpace;
        pub const InspectorElementId = u64;
    });
    var custom = Drawable(Custom, Custom.Empty, true).init(.{});
    defer custom.deinit(t.allocator);
    custom.inspector_id = 42;
    try t.expectEqual(42, custom.inspectorPtr().?.*);
}
