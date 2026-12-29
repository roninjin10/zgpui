const std = @import("std");
const Allocator = std.mem.Allocator;
const entity = @import("../entity.zig");
const app = @import("../app.zig");
const App = app.App;
const FocusHandle = @import("../focus.zig").FocusHandle;
const g = @import("../geometry.zig");
const Style = @import("../style.zig").Style;
const ElementId = @import("id.zig").ElementId;
const GlobalElementId = @import("id.zig").GlobalElementId;
const storage = @import("arena.zig");
const common = @import("common.zig");
const draw = @import("draw.zig");
const text = @import("../text.zig");
const Payload = common.Payload;
const invoke = entity.invoke;
const unwrap = common.unwrap;
const Bounds = g.Bounds(g.Pixels);
const Point = g.Point(g.Pixels);
const Size = g.Size(g.Pixels);

/// Optional mixin for any consuming builder. The conditional methods keep
/// the original type. map() accepts a transformation to any type.
pub fn FluentBuilder(comptime T: type) type {
    return struct {
        pub fn map(self: T, callback: anytype) @TypeOf(invoke(callback, .{self})) {
            return invoke(callback, .{self});
        }

        pub fn when(self: T, condition: bool, then: anytype) T {
            return if (condition) map(self, then) else self;
        }

        pub fn whenElse(self: T, condition: bool, then: anytype, otherwise: anytype) T {
            return if (condition) map(self, then) else map(self, otherwise);
        }

        pub fn whenSome(self: T, option: anytype, then: anytype) T {
            return if (option) |v| invoke(then, .{ self, v }) else self;
        }

        pub fn whenNone(self: T, option: anytype, then: anytype) T {
            return when(self, option == null, then);
        }
    };
}

fn isEntity(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "Value") and T == entity.Entity(T.Value);
}

/// Bind the protocol once to the application's concrete window. Each
/// instance uses that window's layout IDs, available space and inspector
/// handles. Hooks and their return values may be fallible.
pub fn Elements(comptime W: type) type {
    return struct {
        const Family = @This();
        pub const Window = W;
        pub const LayoutId = W.LayoutId;
        pub const Space = g.Size(W.AvailableSpace);
        pub const InspectorElementId = if (@hasDecl(W, "InspectorElementId")) W.InspectorElementId else void;

        pub fn LayoutRequest(comptime S: type) type {
            return struct {
                layout_id: LayoutId,
                state: S,
            };
        }

        /// Check the structural element contract without allocating.
        pub fn Element(comptime E: type) type {
            inline for (.{ "RequestLayoutState", "PrepaintState", "requestLayout", "prepaint", "paint" }) |name| {
                if (!@hasDecl(E, name)) @compileError(@typeName(E) ++ " must declare " ++ name);
            }
            return E;
        }

        pub fn Drawable(comptime E: type) type {
            return draw.Drawable(Family, Element(E));
        }

        /// Resolve a user conversion, a concrete element, or a renderable
        /// component. Windows with full view caching provide viewElement().
        pub fn IntoElement(comptime T: type) type {
            if (comptime text.isTextInput(T)) return text.Text;
            if (comptime std.meta.hasFn(T, "intoElement"))
                return Payload(@TypeOf(@as(T, undefined).intoElement()));
            if (comptime std.meta.hasFn(T, "requestLayout")) return Element(T);
            if (comptime isEntity(T) or std.meta.hasFn(T, "render")) {
                if (comptime std.meta.hasFn(W, "viewElement"))
                    return Payload(@TypeOf(W.viewElement(@as(T, undefined))));
                return Component(T);
            }
            @compileError("expected an element, renderable, or intoElement implementation, found " ++ @typeName(T));
        }

        /// A conversion consumes its input, including on error. A custom
        /// intoElement method should obey this same convention.
        pub fn intoElement(value: anytype) anyerror!IntoElement(@TypeOf(value)) {
            const T = @TypeOf(value);
            if (comptime text.isTextInput(T)) return text.Text.newInaccessible(value);
            if (comptime std.meta.hasFn(T, "intoElement")) return value.intoElement();
            if (comptime std.meta.hasFn(T, "requestLayout")) return value;
            if (comptime std.meta.hasFn(W, "viewElement")) return W.viewElement(value);
            return Component(T).init(value);
        }

        /// Consumes value and returns an owned erased handle. An existing
        /// AnyElement is moved through unchanged without an extra arena box.
        pub fn intoAnyElement(value: anytype) anyerror!AnyElement {
            return intoAny(try intoElement(value));
        }

        pub fn intoAny(value: anytype) anyerror!AnyElement {
            const E = @TypeOf(value);
            if (E == AnyElement) return value;
            var drawable = Drawable(E).init(value);
            const allocator = storage.activeAllocator() orelse std.heap.page_allocator;
            errdefer drawable.deinit(allocator);
            var boxed = try storage.ElementBox(Drawable(E)).init(allocator, drawable);
            const Ops = Erased(E);
            return .{ .box = boxed.map(anyopaque, Ops.erase), .vtable = &Ops.table };
        }

        /// Render an entity's state under its typed App context. The context
        /// remains borrowed only until the call completes.
        pub fn Render(comptime T: type) type {
            return struct {
                pub const Output = Payload(@TypeOf(@as(*T, undefined).render(@as(*W, undefined), @as(*app.Context(T), undefined))));
                pub fn render(value: *T, window: *W, cx: *app.Context(T)) anyerror!Output {
                    return value.render(window, cx);
                }
                pub fn renderAny(value: *T, window: *W, cx: *app.Context(T)) anyerror!AnyElement {
                    return intoAnyElement(try render(value, window, cx));
                }
            };
        }

        /// Stateless components consume their inputs when rendered.
        pub fn RenderOnce(comptime T: type) type {
            return struct {
                pub const Output = Payload(@TypeOf(@as(T, undefined).render(@as(*W, undefined), @as(*App, undefined))));
                pub fn render(value: T, window: *W, cx: *App) anyerror!Output {
                    return value.render(window, cx);
                }
                pub fn renderAny(value: T, window: *W, cx: *App) anyerror!AnyElement {
                    return intoAnyElement(try render(value, window, cx));
                }
            };
        }

        /// Deferred, uncached adapter for RenderOnce and Entity(T). The
        /// concrete Window may supply viewElement() to add record reuse.
        pub fn Component(comptime T: type) type {
            return struct {
                const Self = @This();
                pub const RequestLayoutState = AnyElement;
                pub const PrepaintState = void;
                input: ?T,
                identity: ?ElementId,

                pub fn init(value: T) Self {
                    const identity: ?entity.EntityId = if (comptime std.meta.hasFn(T, "entityId")) value.entityId() else null;
                    return .{ .input = value, .identity = if (identity) |v| .{ .view = v } else null };
                }

                pub fn deinit(self: *Self, a: Allocator) void {
                    common.drop(a, &self.input);
                }

                pub fn id(self: *const Self) ?ElementId {
                    return self.identity;
                }

                fn renderBody(self: *Self, window: *W, cx: *App) !AnyElement {
                    var input = self.input orelse return error.ComponentAlreadyRendered;
                    self.input = null;
                    if (comptime isEntity(T)) {
                        defer input.deinit();
                        const Update = struct {
                            win: *W,
                            pub fn call(update: *@This(), view: *T.Value, context: *app.Context(T.Value)) anyerror!AnyElement {
                                return Render(T.Value).renderAny(view, update.win, context);
                            }
                        };
                        var update = Update{ .win = window };
                        return cx.updateEntity(&input, &update);
                    }
                    return RenderOnce(T).renderAny(input, window, cx);
                }

                pub fn requestLayout(self: *Self, _: ?*const GlobalElementId, _: ?*const InspectorElementId, window: *W, cx: *App) !LayoutRequest(AnyElement) {
                    var body = try self.renderBody(window, cx);
                    errdefer body.deinit();
                    return .{ .layout_id = try body.requestLayout(window, cx), .state = body };
                }

                pub fn prepaint(_: *Self, _: ?*const GlobalElementId, _: ?*const InspectorElementId, _: Bounds, body: *AnyElement, window: *W, cx: *App) !void {
                    var focused = try body.prepaint(window, cx);
                    if (focused) |*handle| handle.deinit();
                }

                pub fn paint(_: *Self, _: ?*const GlobalElementId, _: ?*const InspectorElementId, _: Bounds, body: *AnyElement, _: *void, window: *W, cx: *App) !void {
                    try body.paint(window, cx);
                }
            };
        }

        /// Add child and children as methods with pub const child =
        /// ParentElement(Self).child. extend([]const AnyElement) must take
        /// ownership on success, copying the handles before returning.
        pub fn ParentElement(comptime Parent: type) type {
            return struct {
                pub fn child(self: *Parent, item: anytype) anyerror!*Parent {
                    var erased = try intoAnyElement(item);
                    errdefer erased.deinit();
                    try unwrap(self.extend(@as([]const AnyElement, &.{erased})));
                    return self;
                }

                /// Accept heterogeneous tuples, slices, arrays or a pointer to
                /// an iterator with next(). Already appended children remain
                /// owned by the parent on error. All input values are consumed.
                pub fn children(self: *Parent, items: anytype) anyerror!*Parent {
                    const T = @TypeOf(items);
                    if (comptime @typeInfo(T) == .pointer and std.meta.hasFn(@typeInfo(T).pointer.child, "next")) {
                        while (try unwrap(items.next())) |item| _ = try child(self, item);
                    } else if (comptime @typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple) {
                        inline for (items, 0..) |item, i| {
                            _ = child(self, item) catch |err| {
                                inline for (i + 1..items.len) |j| discard(items[j]);
                                return err;
                            };
                        }
                    } else {
                        for (items, 0..) |item, i| {
                            _ = child(self, item) catch |err| {
                                for (items[i + 1 ..]) |remaining| discard(remaining);
                                return err;
                            };
                        }
                    }
                    return self;
                }

                fn discard(value: anytype) void {
                    var owned = value;
                    const arena = storage.elementArena() catch {
                        common.drop(std.heap.page_allocator, &owned);
                        return;
                    };
                    common.drop(arena.allocator, &owned);
                }
            };
        }

        const VTable = struct {
            type_id: entity.TypeId,
            inner: *const fn (*anyopaque) *anyopaque,
            request: *const fn (*anyopaque, *W, *App) anyerror!LayoutId,
            layout: *const fn (*anyopaque, Space, *W, *App) anyerror!Size,
            prepaint: *const fn (*anyopaque, *W, *App) anyerror!void,
            paint: *const fn (*anyopaque, *W, *App) anyerror!void,
        };

        fn Erased(comptime E: type) type {
            const D = Drawable(E);
            return struct {
                const table: VTable = .{
                    .type_id = entity.TypeId.of(E),
                    .inner = inner,
                    .request = request,
                    .layout = layout,
                    .prepaint = prepaint,
                    .paint = paint,
                };
                fn erase(value: *D) *anyopaque {
                    return value;
                }
                fn typed(raw: *anyopaque) *D {
                    return @ptrCast(@alignCast(raw));
                }
                fn inner(raw: *anyopaque) *anyopaque {
                    return &typed(raw).element;
                }
                fn request(raw: *anyopaque, w: *W, cx: *App) anyerror!LayoutId {
                    return typed(raw).requestLayout(w, cx);
                }
                fn layout(raw: *anyopaque, space: Space, w: *W, cx: *App) anyerror!Size {
                    return typed(raw).layoutAsRoot(space, w, cx);
                }
                fn prepaint(raw: *anyopaque, w: *W, cx: *App) anyerror!void {
                    try typed(raw).prepaint(w, cx);
                }
                fn paint(raw: *anyopaque, w: *W, cx: *App) anyerror!void {
                    var result = try typed(raw).paint(w, cx);
                    result.deinit();
                }
            };
        }

        /// Move-only handle. Small elements built in a draw belong to that
        /// frame. Outside a draw, the handle owns its allocation and releases
        /// it on deinit, independently of other prebuilt element trees.
        pub const AnyElement = struct {
            const Self = @This();
            pub const RequestLayoutState = void;
            pub const PrepaintState = void;

            box: storage.ElementBox(anyopaque),
            vtable: *const VTable,

            pub fn deinit(self: *Self) void {
                self.box.deinit();
            }
            pub fn isValid(self: *const Self) bool {
                return self.box.isValid();
            }
            pub fn id(_: *const Self) ?ElementId {
                return null;
            }
            pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
                return null;
            }
            pub fn intoAny(self: Self) Self {
                return self;
            }

            /// The returned pointer borrows the element until frame end.
            pub fn downcastMut(self: *Self, comptime E: type) error{InvalidArenaBox}!?*E {
                const raw = try self.box.tryGetMut();
                if (!self.vtable.type_id.is(E)) return null;
                return @ptrCast(@alignCast(self.vtable.inner(raw)));
            }

            pub fn requestLayout(self: *Self, window: *W, cx: *App) anyerror!LayoutId {
                return self.vtable.request(try self.box.tryGetMut(), window, cx);
            }

            pub fn layoutAsRoot(self: *Self, available: Space, window: *W, cx: *App) anyerror!Size {
                return self.vtable.layout(try self.box.tryGetMut(), available, window, cx);
            }

            /// The first subtree to acquire focus returns an owned handle.
            pub fn prepaint(self: *Self, window: *W, cx: *App) anyerror!?FocusHandle {
                const tracks_focus = comptime std.meta.hasFn(W, "hasFocus");
                const had_focus = tracks_focus and window.hasFocus();
                try self.vtable.prepaint(try self.box.tryGetMut(), window, cx);
                if (tracks_focus and !had_focus) return window.focusedHandle();
                return null;
            }

            pub fn prepaintAt(self: *Self, origin: Point, window: *W, cx: *App) anyerror!?FocusHandle {
                try unwrap(window.pushAbsoluteElementOffset(origin));
                defer window.popAbsoluteElementOffset();
                return self.prepaint(window, cx);
            }

            pub fn prepaintAsRoot(self: *Self, origin: Point, available: Space, window: *W, cx: *App) anyerror!?FocusHandle {
                _ = try self.layoutAsRoot(available, window, cx);
                return self.prepaintAt(origin, window, cx);
            }

            pub fn paint(self: *Self, window: *W, cx: *App) anyerror!void {
                return self.vtable.paint(try self.box.tryGetMut(), window, cx);
            }
        };

        /// A hidden leaf, also usable as the root view of an empty window.
        pub const Empty = struct {
            const Self = @This();
            pub const RequestLayoutState = void;
            pub const PrepaintState = void;

            pub fn id(_: *const Self) ?ElementId {
                return null;
            }
            pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
                return null;
            }
            pub fn render(_: *Self, _: *W, _: *app.Context(Self)) Self {
                return .{};
            }

            pub fn requestLayout(_: *Self, _: ?*const GlobalElementId, _: ?*const InspectorElementId, window: *W, cx: *App) !LayoutRequest(void) {
                return .{
                    .layout_id = try unwrap(window.requestLayout(Style{ .display = .none }, @as([]const LayoutId, &.{}), cx)),
                    .state = {},
                };
            }
            pub fn prepaint(_: *Self, _: ?*const GlobalElementId, _: ?*const InspectorElementId, _: Bounds, _: *void, _: *W, _: *App) void {}
            pub fn paint(_: *Self, _: ?*const GlobalElementId, _: ?*const InspectorElementId, _: Bounds, _: *void, _: *void, _: *W, _: *App) void {}
        };
    };
}
