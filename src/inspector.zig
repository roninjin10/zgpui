//! GPUI element inspection. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/inspector.rs and inspection code in app.rs, element.rs,
//! elements/{div,interactivity}.rs, view.rs and window.rs, zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Keep one WindowInspector in each Window. IDs are the same owning handles
//! used by the element protocol and frame records. Renderer registrations
//! live in App's global store. Each inspector entity caches its own mutable
//! renderers but drops all per-element state when its selection changes.
//! Zig captures @src() lexically. Use divAt(W, allocator, @src()), imgAt,
//! svgAt or the corresponding initAt constructors for caller locations.
//! Ordinary constructors supply their own location as a fallback.
//!
//! App.setInspectorRenderer and App.registerInspectorElement install optional
//! callbacks. GPUI renders Empty until a panel renderer is registered.
const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("app.zig");
const App = app.App;
const entity = @import("entity.zig");
const TypeId = entity.TypeId;
const Token = *const u8;
const Window = @import("window.zig").Window;
const AnyElement = Window.AnyElement;
const common = @import("element/common.zig");
const cb = @import("div/callback.zig");
const style = @import("style.zig");
const element = @import("element.zig");
const root = @import("root");

/// Gate the host's inspector aliases and source capture as in GPUI. Release
/// applications can opt in by declaring gpui_inspector_enabled = true.
pub const enabled = @import("builtin").mode == .debug or
    (@hasDecl(root, "gpui_inspector_enabled") and root.gpui_inspector_enabled);

pub const InspectorElementPath = element.InspectorElementPath;
pub const InspectorElementId = @import("frame_records.zig").InspectorElementId;
pub const DivInspectorState = @import("div.zig").DivInspectorState;
pub const WindowInspector = @import("inspector/window.zig").WindowInspector;
pub const WindowMethods = @import("inspector/window.zig").WindowMethods;
pub const inspector_reflection = @import("inspector/reflection.zig");
pub const styled_reflection = inspector_reflection.styled_reflection;

/// Location equality follows the frame's path map. A Zig function name
/// is extra diagnostic metadata and does not participate in identity.
pub fn pathEql(a: InspectorElementPath, b: InspectorElementPath) bool {
    const x = a.source_location;
    const y = b.source_location;
    return x.line == y.line and x.column == y.column and std.mem.eql(u8, x.file, y.file) and a.global_id.eql(b.global_id);
}

pub fn idEql(a: InspectorElementId, b: InspectorElementId) bool {
    return a.instance_id == b.instance_id and pathEql(a.path, b.path);
}

/// Use as the context of a HashMapUnmanaged keyed by owned inspector IDs.
pub const IdContext = struct {
    pub fn eql(_: IdContext, a: InspectorElementId, b: InspectorElementId) bool {
        return idEql(a, b);
    }

    pub fn hash(_: IdContext, id: InspectorElementId) u64 {
        const loc = id.path.source_location;
        var hasher = std.hash.Wyhash.init(id.path.global_id.hash());
        hasher.update(loc.file);
        std.hash.autoHash(&hasher, loc.line);
        std.hash.autoHash(&hasher, loc.column);
        std.hash.autoHash(&hasher, id.instance_id);
        return hasher.final();
    }
};

/// Styles in a live Div borrow their variable-length fields. Preserve each
/// of those fields over arena clears, including individual fallback names.
fn copyStyle(a: Allocator, base: style.StyleRefinement) !style.StyleRefinement {
    var result = base;
    if (base.box_shadow) |shadows| result.box_shadow = try a.dupe(style.BoxShadow, shadows);
    if (base.text.font_family) |family| result.text.font_family = try a.dupe(u8, family);
    if (base.text.font_features) |features| result.text.font_features = try features.clone(a);
    if (base.text.font_fallbacks) |fallbacks| result.text.font_fallbacks = try fallbacks.clone(a);
    if (base.text.text_overflow) |overflow| {
        result.text.text_overflow = switch (overflow) {
            inline else => |bytes, tag| @unionInit(style.TextOverflow, @tagName(tag), try a.dupe(u8, bytes)),
        };
    }
    return result;
}

fn sameBacking(a: style.StyleRefinement, b: style.StyleRefinement) bool {
    if (!std.meta.eql(a.box_shadow, b.box_shadow)) return false;
    inline for (.{ "font_family", "font_features", "font_fallbacks", "text_overflow" }) |field| {
        if (!std.meta.eql(@field(a.text, field), @field(b.text, field))) return false;
    }
    return true;
}

// A panel may change selection after root layout but before root paint.
// In that case the element continues borrowing the old patch for this frame.
// The frame holds only variable-length data, never the inspector entity.
const StyleStorage = struct {
    arena: std.heap.ArenaAllocator,
    refs: usize = 1,

    fn capture(a: Allocator, patch: *style.StyleRefinement) !?*StyleStorage {
        if (sameBacking(patch.*, .{})) return null;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const storage = try arena.allocator().create(StyleStorage);
        patch.* = try copyStyle(arena.allocator(), patch.*);
        storage.* = .{ .arena = arena };
        return storage;
    }

    fn release(self: *StyleStorage) void {
        self.refs -= 1;
        if (self.refs == 0) {
            const arena = self.arena;
            arena.deinit();
        }
    }

    fn borrowForDraw(self: *StyleStorage) !void {
        if (!element.drawInProgress()) return;
        const Borrow = struct {
            storage: *StyleStorage,
            pub fn deinit(borrow: *@This()) void {
                borrow.storage.release();
            }
        };
        var handle = try (try element.elementArena()).alloc(Borrow{ .storage = self });
        self.refs += 1;
        handle.deinit();
    }
};

fn Slot(comptime T: type) type {
    return struct {
        allocator: Allocator,
        value: ?T = null,
        backing: if (T == DivInspectorState) ?*StyleStorage else void = if (T == DivInspectorState) null else {},

        pub fn deinit(self: *@This()) void {
            common.drop(self.allocator, &self.value);
            if (T == DivInspectorState) {
                if (self.backing) |storage| storage.release();
            }
        }
    };
}

const InspectedElement = struct {
    id: InspectorElementId,
    states: std.AutoHashMapUnmanaged(Token, entity.EntityValue) = .empty,

    pub fn deinit(self: *InspectedElement, a: Allocator) void {
        var iter = self.states.valueIterator();
        while (iter.next()) |state| state.deinit(a);
        self.states.deinit(a);
        self.id.deinit();
    }

    fn slot(self: *InspectedElement, a: Allocator, comptime T: type) !*Slot(T) {
        const key = TypeId.of(T).token;
        if (self.states.getPtr(key)) |box| return box.downcast(Slot(T)).?;
        try self.states.ensureUnusedCapacity(a, 1);
        var box = try entity.EntityValue.init(a, Slot(T), .{ .allocator = a });
        self.states.putAssumeCapacity(key, box);
        return box.downcast(Slot(T)).?;
    }

    fn remove(self: *InspectedElement, a: Allocator, comptime T: type) void {
        var entry = self.states.fetchRemove(TypeId.of(T).token).?;
        entry.value.deinit(a);
    }
};

const Context = app.Context(Inspector);
const PanelArgs = struct { *Inspector, *Window, *Context };
pub const InspectorRenderer = cb.Callback(PanelArgs, AnyElement);
const RenderArgs = struct { *const InspectorElementId, *const entity.EntityValue, *Window, *App };
const ElementRenderer = cb.Callback(RenderArgs, AnyElement);
const FactoryArgs = struct { *Window, *App };
const Factory = cb.Callback(FactoryArgs, ElementRenderer);

/// Application registrations. Factories are hidden during construction and
/// restored on every exit, even if user code grows the registry or fails.
pub const InspectorElementRegistry = struct {
    allocator: Allocator,
    panel: ?InspectorRenderer = null,
    factories: std.AutoHashMapUnmanaged(Token, ?Factory) = .empty,
    refs: usize = 1,

    // The holder is private so App.clearGlobals is the only way to remove
    // the registry while a renderer runs. A calling frame holds a reference.
    const Owner = struct {
        registry: *InspectorElementRegistry,
        pub fn deinit(self: *Owner) void {
            self.registry.release();
        }
    };

    fn existing(cx: *App) ?*InspectorElementRegistry {
        return (cx.tryGlobal(Owner) orelse return null).registry;
    }

    fn getOrCreate(cx: *App) !*InspectorElementRegistry {
        if (existing(cx)) |registry| return registry;
        const registry = try cx.allocator.create(InspectorElementRegistry);
        errdefer cx.allocator.destroy(registry);
        registry.* = .{ .allocator = cx.allocator };
        try cx.setGlobal(Owner{ .registry = registry });
        return registry;
    }

    fn release(self: *InspectorElementRegistry) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const a = self.allocator;
        common.drop(a, &self.panel);
        var iter = self.factories.valueIterator();
        while (iter.next()) |factory| common.drop(a, factory);
        self.factories.deinit(a);
        a.destroy(self);
    }

    fn makeRenderer(self: *InspectorElementRegistry, key: Token, window: *Window, cx: *App) !?ElementRenderer {
        const factory = self.factories.get(key) orelse return null;
        const create = factory orelse return null;
        self.refs += 1;
        defer self.release();
        self.factories.getPtr(key).?.* = null;
        defer cb.replace(self.allocator, self.factories.getPtr(key).?, create);
        return try create.call(.{ window, cx });
    }
};

/// Install a panel callback (*Inspector, *Window, *Context(Inspector)) -> E.
/// E can be any IntoElement. Value callbacks are consumed even on failure.
/// Function and object pointers borrow their target, as in Div callbacks.
pub fn setInspectorRenderer(cx: *App, callback: anytype) !void {
    const Map = struct {
        fn panel(f: anytype, args: PanelArgs) anyerror!AnyElement {
            return Window.E.intoAnyElement(try common.unwrap(entity.invoke(f, args)));
        }
    };
    var renderer = if (@TypeOf(callback) == InspectorRenderer) callback else try InspectorRenderer.initMapped(cx.allocator, callback, Map.panel);
    errdefer renderer.deinit();
    const registry = try InspectorElementRegistry.getOrCreate(cx);
    cb.replace(cx.allocator, &registry.panel, renderer);
}

/// Register a factory (*Window, *App) -> Renderer. A renderer takes a borrowed
/// (*const InspectorElementId, *const T, *Window, *App) and returns any
/// IntoElement. Both callbacks may fail. Clone the ID to keep it across calls.
/// Replacing a registration leaves already created renderers intact.
pub fn registerInspectorElement(cx: *App, comptime T: type, factory: anytype) !void {
    const Map = struct {
        fn create(f: anytype, args: FactoryArgs) anyerror!ElementRenderer {
            const renderer = try common.unwrap(entity.invoke(f, args));
            return ElementRenderer.initMapped(args[1].allocator, renderer, render);
        }
        fn render(f: anytype, args: RenderArgs) anyerror!AnyElement {
            const state = args[1].downcastConst(Slot(T)) orelse return error.InspectorStateTypeMismatch;
            const value = if (state.value) |*v| v else return error.MissingInspectorState;
            return Window.E.intoAnyElement(try common.unwrap(entity.invoke(f, .{ args[0], value, args[2], args[3] })));
        }
    };
    var owned = try Factory.initMapped(cx.allocator, factory, Map.create);
    errdefer owned.deinit();
    const registry = try InspectorElementRegistry.getOrCreate(cx);
    const entry = try registry.factories.getOrPut(cx.allocator, TypeId.of(T).token);
    if (entry.found_existing) common.drop(cx.allocator, entry.value_ptr);
    entry.value_ptr.* = owned;
}

/// Release all unconsumed handles and the slice from renderInspectorStates.
/// After moving every element into a parent, free just the slice instead.
pub fn deinitElements(a: Allocator, elements: []AnyElement) void {
    for (elements) |*item| item.deinit();
    a.free(elements);
}

/// The panel is a real entity-backed view. Each open window starts in picking
/// mode with no selection and a fresh per-type renderer cache.
pub const Inspector = struct {
    allocator: Allocator,
    active_element: ?InspectedElement = null,
    pick_depth: ?f32 = 0,
    renderers: std.AutoHashMapUnmanaged(Token, ElementRenderer) = .empty,
    borrowing_state: bool = false,

    pub fn init(a: Allocator) Inspector {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Inspector) void {
        common.drop(self.allocator, &self.active_element);
        var iter = self.renderers.valueIterator();
        while (iter.next()) |renderer| renderer.deinit();
        self.renderers.deinit(self.allocator);
        self.* = undefined;
    }

    /// Borrowed until selection changes or the inspector is closed.
    pub fn activeElementId(self: *const Inspector) ?*const InspectorElementId {
        return if (self.active_element) |*active| &active.id else null;
    }

    pub fn matches(self: *const Inspector, id: ?*const InspectorElementId) bool {
        return idEql((self.activeElementId() orelse return false).*, (id orelse return false).*);
    }

    pub fn setActiveElementId(self: *Inspector, id: *const InspectorElementId, window: anytype) bool {
        if (self.matches(id)) return false;
        if (self.borrowing_state) @panic("cannot change selection while borrowing inspector state");
        const next = id.clone();
        common.drop(self.allocator, &self.active_element);
        self.active_element = .{ .id = next };
        window.refresh();
        return true;
    }

    pub fn select(self: *Inspector, id: *const InspectorElementId, window: anytype) void {
        _ = self.setActiveElementId(id, window);
        self.pick_depth = null;
    }

    pub fn hover(self: *Inspector, id: *const InspectorElementId, window: anytype) void {
        if (self.isPicking() and self.setActiveElementId(id, window)) self.pick_depth = 0;
    }

    pub fn startPicking(self: *Inspector) void {
        self.pick_depth = 0;
    }

    pub fn isPicking(self: *const Inspector) bool {
        return self.pick_depth != null;
    }

    /// The callback borrows a mutable optional. Like any Zig assignment,
    /// replacing or clearing an owned T requires first moving or dropping it.
    /// On callback error the resulting optional is retained. An absent
    /// selection receives a temporary slot whose contents are discarded.
    /// Newly assigned style slices must live through this call. They are
    /// copied on return. Allocation failure restores the original Div state.
    pub fn withActiveElementState(self: *Inspector, comptime T: type, window: anytype, callback: anytype) anyerror!common.Payload(@TypeOf(entity.invoke(callback, .{ @as(*?T, undefined), window }))) {
        if (self.borrowing_state) return error.InspectorStateInUse;
        self.borrowing_state = true;
        defer self.borrowing_state = false;
        const active = if (self.active_element) |*v| v else {
            var value: ?T = null;
            defer common.drop(self.allocator, &value);
            return entity.invoke(callback, .{ &value, window });
        };
        const slot = try active.slot(self.allocator, T);
        defer if (slot.value == null) active.remove(self.allocator, T);
        if (T == DivInspectorState) {
            const previous = slot.value;
            const result = common.unwrap(entity.invoke(callback, .{ &slot.value, window }));
            if (slot.value) |*value| {
                if (previous == null or !sameBacking(previous.?.base_style, value.base_style)) {
                    const storage = StyleStorage.capture(self.allocator, &value.base_style) catch |err| {
                        slot.value = previous;
                        if (result) |output| {
                            var owned = output;
                            common.drop(self.allocator, &owned);
                        } else |_| {}
                        return err;
                    };
                    if (slot.backing) |old| old.release();
                    slot.backing = storage;
                }
            }
            return result;
        }
        return entity.invoke(callback, .{ &slot.value, window });
    }

    /// Capture the style once. Later layout passes read the edited copy.
    /// Only the selected element may acquire state. The returned pointer
    /// remains valid across growth of the state map.
    /// Pass null during prepaint to update only a previously captured state.
    pub fn divInspectorState(self: *Inspector, id: ?*const InspectorElementId, base: ?style.StyleRefinement) !?*DivInspectorState {
        if (!self.matches(id)) return null;
        if (self.borrowing_state) return error.InspectorStateInUse;
        const active = &self.active_element.?;
        if (base == null and !active.states.contains(TypeId.of(DivInspectorState).token)) return null;
        const slot = try active.slot(self.allocator, DivInspectorState);
        if (slot.value == null) {
            errdefer active.remove(self.allocator, DivInspectorState);
            slot.value = .{ .base_style = base.? };
            slot.backing = try StyleStorage.capture(self.allocator, &slot.value.?.base_style);
        }
        if (base != null) {
            if (slot.backing) |storage| try storage.borrowForDraw();
        }
        return &slot.value.?;
    }

    /// Render one child for each registered state. The caller owns the slice
    /// and its handles. No allocation is required for an empty selection.
    pub fn renderInspectorStates(self: *Inspector, window: *Window, cx: *Context) anyerror![]AnyElement {
        if (self.borrowing_state) return error.InspectorStateInUse;
        var active = self.active_element orelse return &.{};
        self.active_element = null;
        defer {
            common.drop(self.allocator, &self.active_element);
            self.active_element = active;
        }
        var result: std.ArrayList(AnyElement) = .empty;
        errdefer cb.clear(self.allocator, &result);
        var iter = active.states.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const renderer = self.renderers.get(key) orelse create: {
                const registry = InspectorElementRegistry.existing(cx.app) orelse continue;
                var renderer = try registry.makeRenderer(key, window, cx.app) orelse continue;
                errdefer renderer.deinit();
                try self.renderers.put(self.allocator, key, renderer);
                break :create renderer;
            };
            try result.ensureUnusedCapacity(self.allocator, 1);
            result.appendAssumeCapacity(try renderer.call(.{ &active.id, entry.value_ptr, window, cx.app }));
        }
        return result.toOwnedSlice(self.allocator);
    }

    /// Temporarily remove the panel renderer so recursive rendering observes
    /// an Empty element, including when another inspector is drawn inside it.
    pub fn render(self: *Inspector, window: *Window, cx: *Context) anyerror!AnyElement {
        if (InspectorElementRegistry.existing(cx.app)) |registry| {
            if (registry.panel) |renderer| {
                registry.refs += 1;
                defer registry.release();
                registry.panel = null;
                defer cb.replace(registry.allocator, &registry.panel, renderer);
                return renderer.call(.{ self, window, cx });
            }
        }
        return Window.E.intoAnyElement(Window.E.Empty{});
    }
};

test {
    _ = inspector_reflection;
    _ = @import("inspector/tests.zig");
    if (enabled) _ = @import("inspector/integration.zig");
}
