//! Zig rewrite under Apache-2.0 of crates/gpui/src/global.rs and
//! GlobalContext / BorrowAppContext in crates/gpui/src/gpui.rs.
const app = @import("../app.zig");
const App = app.App;
const access = @import("access.zig");
const capture = @import("../window_context/callback.zig").capture;
const Payload = @import("../element/common.zig").Payload;
const invoke = @import("../entity.zig").invoke;

/// Opt in with `pub const gpui_global: Global = .{};`. The declaration
/// occupies no space in a value. Use a private type to restrict access.
pub const Global = struct {};

/// Existing public GPUI globals predate the marker in this module.
pub fn isGlobal(comptime G: type) bool {
    if (!access.container(G) or @typeInfo(G) == .@"opaque") return false;
    if (@hasDecl(G, "gpui_global")) return @TypeOf(G.gpui_global) == Global;
    return G == @import("../colors.zig").GlobalColors or G == app.SystemWindowTabController or
        G == @import("../window_context.zig").PromptBuilder or G == @import("../svg.zig").SvgServices or
        G == @import("../image_loader.zig").Services or G == @import("../image_cache.zig").ImageDrop or
        G == @import("../asset_cache.zig").AssetCache or G == @import("../asset_cache.zig").ViewInvalidator;
}

pub fn requireGlobal(comptime G: type) void {
    if (!isGlobal(G)) @compileError(@typeName(G) ++ " must declare pub const gpui_global: Global = .{};");
}

/// Blanket implementation for a context with a direct mutable App borrow.
/// The callback receives exactly the caller's context, including its extra
/// fields. App owns the lease, notification and restoration on error.
pub fn GlobalContext(comptime Context: type) type {
    if (!access.isGlobalContext(Context))
        @compileError(@typeName(Context) ++ " has no direct mutable App borrow, use updateApp first");
    const P = access.Pointer(Context);
    return struct {
        /// The application takes ownership only on success.
        pub fn setGlobal(cx: P, value: anytype) !void {
            comptime requireGlobal(@TypeOf(value));
            try access.borrowMut(cx).setGlobal(value);
        }

        /// A recursive lease fails with AlreadyLeased. The callback may
        /// modify other globals and cause the backing table to grow.
        pub fn updateGlobal(cx: P, comptime G: type, cb: anytype) anyerror!Payload(@TypeOf(invoke(cb, .{ @as(*G, undefined), cx }))) {
            comptime requireGlobal(G);
            const callback = capture(cb);
            const Lease = struct {
                owner: P,
                f: @TypeOf(callback),

                pub fn call(self: @This(), global: *G, _: *App) @TypeOf(self.f.run(.{ global, self.owner })) {
                    return self.f.run(.{ global, self.owner });
                }
            };
            return access.borrowMut(cx).updateGlobal(G, Lease{ .owner = cx, .f = callback });
        }

        /// Initialize with G{} only on first access. The initialization
        /// and subsequent mutation share the same notification queue.
        pub fn updateDefaultGlobal(cx: P, comptime G: type, cb: anytype) anyerror!Payload(@TypeOf(invoke(cb, .{ @as(*G, undefined), cx }))) {
            comptime requireGlobal(G);
            _ = try access.borrowMut(cx).defaultGlobal(G);
            return updateGlobal(cx, G, cb);
        }
    };
}

/// Static accessors for one marked global. The pointer is borrowed until
/// the next replacement or removal. Missing values panic as in ReadGlobal.
pub fn ReadGlobal(comptime G: type) type {
    requireGlobal(G);
    return struct {
        pub fn global(cx: *const App) *const G {
            return cx.global(G);
        }
    };
}

/// Static setters and updaters for one marked global.
pub fn UpdateGlobal(comptime G: type) type {
    requireGlobal(G);
    return struct {
        pub fn setGlobal(cx: anytype, value: G) !void {
            return GlobalContext(@TypeOf(cx)).setGlobal(cx, value);
        }

        pub fn updateGlobal(cx: anytype, cb: anytype) anyerror!Payload(@TypeOf(invoke(cb, .{ @as(*G, undefined), cx }))) {
            return GlobalContext(@TypeOf(cx)).updateGlobal(cx, G, cb);
        }
    };
}
