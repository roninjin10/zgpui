//! Checks the public free-function routes and values extracted from the pin.
//! This consumer only imports the package and the Zig standard library.
const std = @import("std");
const g = @import("zgpui");
const t = std.testing;

pub fn signature(
    comptime Namespace: type,
    comptime name: []const u8,
    comptime parameters: []const ?type,
    comptime result: ?type,
    comptime fallible: bool,
    comptime rust: []const u8,
) void {
    const path = rust ++ " -> " ++ @typeName(Namespace) ++ "." ++ name;
    if (!@hasDecl(Namespace, name)) @compileError(path ++ " is missing or private");
    const info = @typeInfo(@TypeOf(@field(Namespace, name)));
    if (info != .@"fn") @compileError(path ++ " must be a function");
    const function = info.@"fn";
    if (function.param_types.len != parameters.len or function.attrs.varargs)
        @compileError(path ++ " has an incompatible parameter count");
    for (parameters, function.param_types, 0..) |want, got, index| {
        if (want != got)
            @compileError(std.fmt.comptimePrint("{s} parameter {d} expected {any}, found {any}", .{ path, index, want, got }));
    }
    // A dependent result type only becomes available after instantiation.
    var actual = function.return_type;
    if (fallible) {
        if (actual == null or @typeInfo(actual.?) != .error_union)
            @compileError(path ++ " must return an error union");
        actual = @typeInfo(actual.?).error_union.payload;
    }
    if (actual != result)
        @compileError(std.fmt.comptimePrint("{s} expected result {any}, found {any}", .{ path, result, actual }));
}

pub fn constant(comptime actual: anytype, comptime expected: anytype, comptime name: []const u8) void {
    if (@TypeOf(actual) != @TypeOf(expected)) @compileError(name ++ " has an incompatible type");
    const equal = if (@typeInfo(@TypeOf(expected)) == .pointer)
        std.mem.eql(u8, expected, actual)
    else
        std.meta.eql(expected, actual);
    if (!equal) @compileError(name ++ " differs from the pinned GPUI value");
}

pub fn refinement(comptime Base: type, comptime Patch: type) void {
    if (Base.Refinement != Patch or Patch.Refinement != Patch)
        @compileError(@typeName(Patch) ++ " has an incompatible refinement binding");
    const empty = Patch{};
    if (!empty.isEmpty() or empty.isSome() or !empty.refined(empty).isEmpty())
        @compileError(@typeName(Patch) ++ " has an invalid empty state");
    const value = Base{};
    const applied: Base = value.refined(empty);
    if (!applied.isSupersetOf(empty) or !empty.subtract(empty).isEmpty())
        @compileError(@typeName(Patch) ++ " does not compose");
}

/// Check declaration order, actual field wiring and both iteration protocols.
pub fn flags(comptime Flags: type, comptime Wire: type, comptime names: []const []const u8) void {
    if (@bitSizeOf(Flags) != @bitSizeOf(Wire)) @compileError("incorrect flag storage width");
    const all = Flags.fromBitsRetain(std.math.maxInt(Wire));
    const unknown = ~Flags.all().bits();
    var bits = all.iter();
    var entries = all.iterNames();
    for (names, 0..) |name, index| {
        const bit: Wire = 1 << @intCast(index);
        const value = Flags.fromName(name) orelse @compileError("missing " ++ name);
        if (@TypeOf(value.bits()) != Wire or value.bits() != bit) @compileError("invalid bit for " ++ name);
        const entry = entries.next() orelse @compileError("missing named flag " ++ name);
        if (!std.mem.eql(u8, name, entry.name) or !entry.value.eql(value) or !bits.next().?.eql(value))
            @compileError("wrong iteration order at " ++ name);
    }
    if (entries.next() != null or entries.remaining().bits() != unknown or
        bits.next().?.bits() != unknown or bits.next() != null)
        @compileError(@typeName(Flags) ++ " does not preserve unknown bits");
}

pub fn cursorOrder(comptime expected: []const g.CursorStyle) void {
    var it: g.CursorStyleIter = g.CursorStyle.iter();
    if (it.len() != expected.len) @compileError("cursor variant count changed");
    for (expected) |item| {
        if (it.next() != item) @compileError("cursor order differs at " ++ @tagName(item));
    }
    if (it.next() != null or it.nextBack() != null) @compileError("cursor iteration did not end");
}

test "scheduler instants and public profiler aliases preserve their provider types" {
    try t.expect(g.Instant == g.scheduler.Instant);
    try t.expect(g.Instant == std.Io.Timestamp);
    try t.expect(g.hang == g.profiler.hang);
    try t.expect(g.journal == g.profiler.journal);
    try t.expect(g.GLOBAL_THREAD_TIMINGS == &g.profiler.GLOBAL_THREAD_TIMINGS);
}

test "special action payloads retain the requested unbind target" {
    const none = g.Action.noAction();
    try t.expect(g.isNoAction(none));
    try t.expect(none.cast(g.NoAction) != null);
    try t.expect(!g.isUnbind(none));
    const request = g.Action.unbind("app::Save");
    const owned = try request.clone(t.allocator);
    defer owned.deinit(t.allocator);
    try t.expect(g.isUnbind(owned));
    try t.expect(!g.isNoAction(owned));
    try t.expectEqualStrings("app::Save", owned.cast(g.Unbind).?.target);
}

test "a real reflected style method can be looked up and invoked" {
    const Patch = g.StyleRefinement;
    const found = comptime blk: {
        @setEvalBranchQuota(3_000_000);
        const methods = g.styled_reflection.methods(Patch);
        if (methods.len == 0) @compileError("empty style reflection table");
        break :blk g.styled_reflection.findMethod(Patch, "absolute") orelse @compileError("missing position setter");
    };
    const applied: Patch = found.invoke(.{});
    try t.expectEqual(g.Position.absolute, applied.resolve().position);
}

test "geometry and animation constructors expose callable typed results" {
    const p: g.Point(g.Pixels) = g.point(g.px(7), g.px(9));
    const s: g.Size(g.Pixels) = g.size(g.px(17), g.px(19));
    const b: g.Bounds(g.Pixels) = g.bounds(p, s);
    try t.expectEqual(p, b.origin);
    try t.expectEqual(s, b.size);
    const curve = g.bounce(g.easeOutQuint);
    try t.expectEqual(1, curve.sample(0.5));
    try t.expectEqual(0, curve.sample(1));
    const pulse = g.pulsatingBetween(0, 1);
    try t.expectEqual(0.5, pulse.sample(0));
    var ui = try g.SharedString.init(t.allocator, g.SYSTEM_UI_FONT);
    defer ui.deinit();
    var system = try g.SharedString.init(t.allocator, "Sample Family");
    defer system.deinit();
    try t.expect(g.fontNameWithFallbacksShared(&ui, &system) == &system);
}

test "consumer owns generic element builders and their callback storage" {
    const W = g.Window;
    const alloc = t.allocator;
    const Render = struct {
        fn row(_: usize, _: *W, _: *g.App) g.Text {
            return g.text(@src(), "row");
        }
        fn rows(_: g.RowRange, _: *W, _: *g.App, _: *g.UniformListItems(W)) void {}
        fn sized(_: g.Size(g.Pixels), _: *W, _: *g.App) g.Text {
            return g.text(@src(), "query");
        }
    };
    var anchor: g.Anchored(W) = g.anchored(W, alloc);
    defer anchor.deinit();
    var query: g.ContainerQuery(W) = try g.containerQuery(W, alloc, Render.sized);
    defer query.deinit();
    var asset: g.Img(W) = try g.img(W, alloc, "sample.png");
    defer asset.deinit();
    var svg: g.Svg(W) = try g.svg(W, alloc);
    defer svg.deinit();
    var cache: g.ImageCacheElement(W) = try g.imageCache(W, alloc, g.retainAll("photos"));
    defer cache.deinit();
    var deferred: g.Deferred(W) = try g.deferred(W, try g.div(W, alloc));
    defer deferred.deinit();
    var state = try g.ListState(W).init(alloc, 1, .top, g.px(8));
    defer state.deinit();
    var list: g.List(W) = try g.list(W, state, Render.row);
    defer list.deinit();
    var uniform: g.UniformList(W) = try g.uniformList(W, alloc, "rows", 0, Render.rows);
    defer uniform.deinit();
}

test "Apple surfaces consume one owned buffer reference" {
    if (!g.PaintSurface.has_image_buffer) return error.SkipZigTest;
    const Buffer = struct {
        count: usize = 1,
        fn retain(self: *@This()) void {
            self.count += 1;
        }
        fn release(self: *@This()) void {
            self.count -= 1;
        }
        fn dimensions(_: *anyopaque) g.Size(g.DevicePixels) {
            return .init(.from(4), .from(2));
        }
    };
    var buffer = Buffer{};
    const image = g.ImageBuffer.init(&buffer, Buffer.retain, Buffer.release);
    const source = g.SurfaceSource.init(image, Buffer.dimensions);
    var surface: g.Surface(g.Window) = g.surface(g.Window, source);
    try t.expectEqual(Buffer.dimensions(&buffer), surface.source.size());
    surface.deinit();
    try t.expectEqual(0, buffer.count);
}

test "scheduler and seeded runtime preserve dependent result types" {
    const Sample = struct {
        fn run(_: *g.TestRuntime) u32 {
            return 19;
        }
    };
    const result: u32 = try g.runTestOnce(t.allocator, t.io, 15, Sample.run);
    try t.expectEqual(19, result);
    if (!@import("builtin").cpu.arch.isWasm()) {
        const ready = g.Task(u32).ready(result);
        const value: u32 = try g.blockOn(t.allocator, t.io, ready);
        try t.expectEqual(result, value);
    }
    const Config = struct { rng_seed: u64 = 0 };
    const Ret = @TypeOf(g.applySeedToProptestConfig(Config{}));
    try t.expect(@typeInfo(Ret).error_union.payload == Config);
}
