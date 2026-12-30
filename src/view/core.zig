//! Stateful and stateless draw boundaries. Zig rewrite under Apache-2.0
//! of crates/gpui/src/view.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const builtin = @import("builtin");
const elem = @import("../element.zig");
const common = @import("../element/common.zig");
const app = @import("../app.zig");
const entity = @import("../entity.zig");
const g = @import("../geometry.zig");
const StyleRefinement = @import("../style.zig").StyleRefinement;
const App = app.App;
const EntityId = entity.EntityId;
const GlobalId = elem.GlobalElementId;
const Bounds = g.Bounds(g.Pixels);
const Source = std.lang.SourceLocation;
const Allocator = std.mem.Allocator;
const unwrap = common.unwrap;
const debug = builtin.mode == .debug;

/// An entity whose content is the hidden Empty element.
pub const EmptyView = struct {
    pub fn render(_: *EmptyView, window: anytype, _: *app.Context(EmptyView)) elem.Empty(@TypeOf(window.*)) {
        return .{};
    }
};

fn isEntity(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "Value") and T == entity.Entity(T.Value);
}

/// Bind the view family to the same concrete window as Elements(W).
pub fn Views(comptime W: type) type {
    return struct {
        const Family = @This();
        const E = elem.Elements(W);
        const AnyElement = E.AnyElement;
        const InspectorId = E.InspectorElementId;
        const Request = E.LayoutRequest(?AnyElement);
        const profiling = std.meta.hasFn(W, "beginViewProfile");
        const ProfileStart = if (profiling) common.Payload(@TypeOf(@as(*W, undefined).beginViewProfile())) else void;

        pub const Render = E.Render;
        pub const RenderOnce = E.RenderOnce;
        pub const WithView = @import("with_view.zig").WithView;
        pub const withView = @import("with_view.zig").withView;

        fn renderEntity(handle: anytype, window: *W, cx: *App) anyerror!AnyElement {
            const T = @TypeOf(handle.*).Value;
            const Update = struct {
                win: *W,
                pub fn call(update: *@This(), value: *T, context: *app.Context(T)) anyerror!AnyElement {
                    // Resolve after taking the entity lease, shared by typed
                    // and erased handles. Custom windows keep their existing
                    // dispatch hook at the outer view boundary only.
                    const render = @import("../hot_reload.zig").resolve(context.app, &Render(T).renderAny);
                    return render(value, update.win, context);
                }
            };
            var update = Update{ .win = window };
            return cx.updateEntity(handle, &update);
        }

        /// The window can resolve a replacement for either the generic
        /// render boundary or the function captured by an erased handle.
        /// A resolver must preserve the original function pointer type and
        /// the consuming/borrowing convention of the replaced function.
        fn current(window: *W, function: anytype) @TypeOf(function) {
            if (comptime std.meta.hasFn(W, "resolveViewRender")) return window.resolveViewRender(function);
            return function;
        }

        pub const ErasedRender = *const fn (*const AnyView, *W, *App) anyerror!AnyElement;

        fn erasedRender(comptime T: type) ErasedRender {
            return struct {
                fn render(view: *const AnyView, window: *W, cx: *App) anyerror!AnyElement {
                    var copy = try view.entity.clone();
                    defer copy.deinit();
                    var handle = try copy.downcast(T);
                    defer handle.deinit();
                    if (debug) {
                        if (comptime std.meta.hasFn(W, "recordA11yViewType")) {
                            try unwrap(window.recordA11yViewType(handle.entityId(), @typeName(T)));
                        } else if (comptime @hasDecl(W, "A11y") and std.meta.hasFn(@FieldType(W, "a11y"), "recordViewType")) {
                            try unwrap(window.a11y.recordViewType(handle.entityId(), @typeName(T)));
                        }
                    }
                    return renderEntity(&handle, window, cx);
                }
            }.render;
        }

        /// A strong entity paired with its typed render thunk. The name is
        /// static metadata for the inspector and profiler, never a type key.
        pub const AnyView = struct {
            entity: entity.AnyEntity,
            render_fn: ErasedRender,
            view_type_name: []const u8,

            pub const init = from;

            /// Move a typed Entity(T) into this handle.
            pub fn from(value: anytype) AnyView {
                const T = @TypeOf(value).Value;
                var handle: entity.Entity(T) = value;
                return .{ .entity = handle.intoAny(), .render_fn = erasedRender(T), .view_type_name = @typeName(T) };
            }

            pub fn clone(self: *const AnyView) !AnyView {
                return .{ .entity = try self.entity.clone(), .render_fn = self.render_fn, .view_type_name = self.view_type_name };
            }

            pub fn deinit(self: *AnyView) void {
                self.entity.deinit();
            }

            pub fn downgrade(self: *const AnyView) AnyWeakView {
                return .{ .entity = self.entity.downgrade(), .render_fn = self.render_fn, .view_type_name = self.view_type_name };
            }

            /// On TypeMismatch self remains intact. Success moves the handle.
            pub fn downcast(self: *AnyView, comptime T: type) error{TypeMismatch}!entity.Entity(T) {
                return self.entity.downcast(T);
            }

            pub fn entityType(self: *const AnyView) entity.TypeId {
                return self.entity.entityType();
            }

            pub fn entityId(self: *const AnyView) EntityId {
                return self.entity.entityId();
            }

            pub fn eql(self: *const AnyView, other: *const AnyView) bool {
                return self.entity.eql(&other.entity);
            }

            pub fn format(self: AnyView, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                try writer.print("AnyView {{ entity = {f}, view_type_name = {s} }}", .{ self.entity, self.view_type_name });
            }

            /// Consumes this handle, including when the typed update fails.
            pub fn render(self: AnyView, window: *W, cx: *App) anyerror!AnyElement {
                var owned = self;
                defer owned.deinit();
                return current(window, self.render_fn)(&owned, window, cx);
            }

            pub fn intoElement(self: AnyView) ViewElement(AnyView) {
                return viewElement(self);
            }

            pub fn intoAnyElement(self: AnyView) anyerror!AnyElement {
                return E.intoAny(self.intoElement());
            }

            pub fn cached(self: AnyView, style: StyleRefinement) ViewElement(AnyView) {
                return Family.cached(self, style);
            }
        };

        /// Keeps only the weak control block and static render metadata alive.
        pub const AnyWeakView = struct {
            entity: entity.AnyWeakEntity,
            render_fn: ErasedRender,
            view_type_name: []const u8,

            pub const init = from;

            /// Move a typed WeakEntity(T) into this handle.
            pub fn from(value: anytype) AnyWeakView {
                const T = @TypeOf(value).Value;
                var handle: entity.WeakEntity(T) = value;
                return .{ .entity = handle.intoAny(), .render_fn = erasedRender(T), .view_type_name = @typeName(T) };
            }

            pub fn clone(self: *const AnyWeakView) AnyWeakView {
                return .{ .entity = self.entity.clone(), .render_fn = self.render_fn, .view_type_name = self.view_type_name };
            }

            pub fn deinit(self: *AnyWeakView) void {
                self.entity.deinit();
            }

            pub fn entityId(self: *const AnyWeakView) EntityId {
                return self.entity.entityId();
            }

            pub fn upgrade(self: *const AnyWeakView) !?AnyView {
                return .{ .entity = try self.entity.upgrade() orelse return null, .render_fn = self.render_fn, .view_type_name = self.view_type_name };
            }

            pub fn eql(self: *const AnyWeakView, other: *const AnyWeakView) bool {
                return self.entity.eql(&other.entity);
            }

            pub fn format(self: AnyWeakView, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                try writer.print("AnyWeakView {{ entity_id = {f}, .. }}", .{self.entityId()});
            }
        };

        /// An optional entity identity and a consuming render. A typed
        /// entity's output is converted before the update lease ends.
        pub fn View(comptime V: type) type {
            return struct {
                pub const Output = if (isEntity(V)) AnyElement else RenderOnce(V).Output;

                pub fn entityId(value: *const V) ?EntityId {
                    if (comptime std.meta.hasFn(V, "entityId")) return value.entityId();
                    return null;
                }

                pub fn render(value: V, window: *W, cx: *App) anyerror!Output {
                    if (comptime isEntity(V)) {
                        var handle = value;
                        defer handle.deinit();
                        return renderEntity(&handle, window, cx);
                    }
                    return RenderOnce(V).render(value, window, cx);
                }

                pub fn renderAny(value: V, window: *W, cx: *App) anyerror!AnyElement {
                    return E.intoAnyElement(try render(value, window, cx));
                }
            };
        }

        /// Automatic conversion hook for Elements(W). Preserve the actual
        /// view's type name when the input is an entity or erased handle.
        pub fn viewElement(value: anytype) ViewElement(@TypeOf(value)) {
            const V = @TypeOf(value);
            const name = if (comptime isEntity(V)) @typeName(V.Value) else if (V == AnyView) value.view_type_name else @typeName(V);
            return ViewElement(V).withTypeName(value, name);
        }

        /// Only entities have the notify contract required for reuse.
        /// The patch and its borrowed slices live through this draw only.
        pub fn cached(value: anytype, style: StyleRefinement) ViewElement(@TypeOf(value)) {
            const V = @TypeOf(value);
            if (comptime !isEntity(V) and V != AnyView) @compileError("only Entity(T) and AnyView can be cached");
            var result = viewElement(value);
            result.cached_style = style;
            return result;
        }

        /// A synchronous, one-use callback. A replay hit leaves the view
        /// unconsumed. A miss invokes call during prepaint. Do not retain
        /// the callback or its context in a frame record.
        pub const RenderCallback = struct {
            context: *anyopaque,
            invoke: *const fn (*anyopaque, *W, *App) anyerror!AnyElement,

            pub fn call(self: *const RenderCallback, window: *W, cx: *App) anyerror!AnyElement {
                return self.invoke(self.context, window, cx);
            }
        };

        fn beginProfile(window: *W) anyerror!ProfileStart {
            if (profiling) return window.beginViewProfile();
        }

        fn endProfile(window: *W, start: ProfileStart, name: []const u8, comptime phase: anytype) void {
            if (profiling) window.endViewProfile(start, name, phase);
        }

        fn layoutBody(callback: *const RenderCallback, window: *W, cx: *App) anyerror!Request {
            var body = try callback.call(window, cx);
            errdefer body.deinit();
            return .{ .layout_id = try body.requestLayout(window, cx), .state = body };
        }

        const RequestView = struct {
            cx: *App,
            style: ?*const StyleRefinement,
            callback: *const RenderCallback,

            pub fn call(self: *const RequestView, window: *W) anyerror!Request {
                const picking = if (comptime std.meta.hasFn(W, "isInspectorPicking")) window.isInspectorPicking(self.cx) else false;
                if (!picking) {
                    if (self.style) |style| {
                        const id = try unwrap(window.requestLayout(style.resolve(), @as([]const W.LayoutId, &.{}), self.cx));
                        return .{ .layout_id = id, .state = null };
                    }
                }
                return layoutBody(self.callback, window, self.cx);
            }
        };

        /// Draws a single View. A null layout state denotes deferred
        /// measurement. A null prepaint state denotes replay. The drawable
        /// owns both states and drops whichever phase was reached on error.
        pub fn ViewElement(comptime V: type) type {
            return struct {
                const Self = @This();
                pub const RequestLayoutState = ?AnyElement;
                pub const PrepaintState = ?AnyElement;

                view: ?V,
                entity_id: ?EntityId,
                cached_style: ?StyleRefinement = null,
                copy_index: usize = 0,
                view_type_name: []const u8,
                source: if (debug) Source else void,

                pub fn init(value: V) Self {
                    return withTypeName(value, @typeName(V));
                }

                /// The profiler may retain name after the draw. Supply
                /// a static string, normally @typeName of the backing type.
                pub fn withTypeName(value: V, name: []const u8) Self {
                    return .{
                        .view = value,
                        .entity_id = View(V).entityId(&value),
                        .view_type_name = name,
                        .source = if (debug) @src() else {},
                    };
                }

                /// Zig's @src() records the lexical call site. Pass it here
                /// from the composer to identify that site to the inspector.
                pub fn withSource(self: Self, location: Source) Self {
                    var result = self;
                    if (debug) result.source = location;
                    return result;
                }

                pub fn deinit(self: *Self, allocator: Allocator) void {
                    common.drop(allocator, &self.view);
                    self.view = null;
                }

                pub fn id(self: *const Self) ?elem.ElementId {
                    return if (self.entity_id) |key| .{ .view = key } else null;
                }

                pub fn sourceLocation(self: *const Self) ?Source {
                    return if (debug) self.source else null;
                }

                fn render(context: *anyopaque, window: *W, cx: *App) anyerror!AnyElement {
                    const self: *Self = @ptrCast(@alignCast(context));
                    const value = self.view orelse return error.ViewAlreadyRendered;
                    self.view = null;
                    return current(window, &View(V).renderAny)(value, window, cx);
                }

                fn callback(self: *Self) RenderCallback {
                    return .{ .context = self, .invoke = render };
                }

                pub fn requestLayout(self: *Self, _: ?*const GlobalId, _: ?*const InspectorId, window: *W, cx: *App) anyerror!Request {
                    var draw = self.callback();
                    if (self.entity_id) |key| {
                        const start = try beginProfile(window);
                        defer endProfile(window, start, self.view_type_name, .request_layout);
                        var request = RequestView{ .cx = cx, .style = if (self.cached_style) |*s| s else null, .callback = &draw };
                        return window.withRenderedView(key, &request);
                    }

                    try window.element_id_stack.push(.from(@typeName(V)));
                    defer _ = window.element_id_stack.pop();
                    return layoutBody(&draw, window, cx);
                }

                pub fn prepaint(self: *Self, global_id: ?*const GlobalId, _: ?*const InspectorId, bounds: Bounds, body: *RequestLayoutState, window: *W, cx: *App) anyerror!PrepaintState {
                    if (self.entity_id) |key| {
                        const start = try beginProfile(window);
                        defer endProfile(window, start, self.view_type_name, .prepaint);
                        var draw = self.callback();
                        // The frame adapter updates the request slot in place.
                        // Leave it owned by Drawable if the pass aborts.
                        if (@hasField(W, "rendered_frame") and @hasDecl(@FieldType(W, "rendered_frame"), "mountView") and self.cached_style != null and global_id != null) {
                            self.copy_index = try window.rendered_frame.mountView(global_id.?.*);
                        }
                        if (self.copy_index != 0) {
                            try window.element_id_stack.push(.{ .view_copy = self.copy_index });
                            defer _ = window.element_id_stack.pop();
                            var path = try window.element_id_stack.globalId();
                            defer path.deinit();
                            try window.prepaintView(key, &path, bounds, body, cx, &draw);
                        } else try window.prepaintView(key, global_id, bounds, body, cx, &draw);
                        const result = body.*;
                        body.* = null;
                        return result;
                    }

                    try window.element_id_stack.push(.from(@typeName(V)));
                    defer _ = window.element_id_stack.pop();
                    const child = if (body.*) |*child| child else return error.MissingViewElement;
                    var focus = try child.prepaint(window, cx);
                    if (focus) |*handle| handle.deinit();
                    const result = body.*;
                    body.* = null;
                    return result;
                }

                pub fn paint(self: *Self, global_id: ?*const GlobalId, _: ?*const InspectorId, _: Bounds, _: *RequestLayoutState, body: *PrepaintState, window: *W, cx: *App) anyerror!void {
                    if (self.entity_id) |key| {
                        const start = try beginProfile(window);
                        defer endProfile(window, start, self.view_type_name, .paint);
                        if (self.copy_index != 0) {
                            try window.element_id_stack.push(.{ .view_copy = self.copy_index });
                            defer _ = window.element_id_stack.pop();
                            var path = try window.element_id_stack.globalId();
                            defer path.deinit();
                            return window.paintView(key, true, &path, body, cx);
                        }
                        return window.paintView(key, self.cached_style != null, global_id, body, cx);
                    }

                    try window.element_id_stack.push(.from(@typeName(V)));
                    defer _ = window.element_id_stack.pop();
                    if (body.*) |*child| return child.paint(window, cx);
                    return error.MissingViewElement;
                }
            };
        }
    };
}
