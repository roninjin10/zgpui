//! Text, styled spans and interactive labels. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/elements/text.rs in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use text(@src(), "Label") for a stable accessibility identity, or
//! Text.init("counter", value) for an explicit one. Passing a string directly
//! to Elements(W).intoElement is equivalent to Text.newInaccessible.
//! Text takes ownership of SharedString and ArcCowStr values. It borrows
//! ordinary byte slices until layout, then snapshots them for reuse.
//!
//! A window supplies textStyle(), remSize(), scaleFactor(), pixelSnap(),
//! textSystem() and requestKeyedMeasure(style, key, reuse, measure). Keys
//! transfer on success. The window's text system must have a stable address
//! while keys are retained. See text_system/paint.zig for painting hooks.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("geometry.zig");
const f = @import("font.zig");
const element = @import("element.zig");
const App = @import("app.zig").App;
const accessibility = @import("a11y.zig");
const SharedString = @import("shared_string.zig").SharedString;
const ArcCowStr = @import("arc_cow.zig").ArcCowStr;
const style = @import("style.zig");
const layout_api = @import("text/layout.zig");
const ElementId = element.ElementId;
const GlobalId = element.GlobalElementId;
const Bounds = g.Bounds(g.Pixels);
pub const TextLayout = layout_api.TextLayout;
pub const TextMeasure = layout_api.TextMeasure;
pub const InteractiveText = @import("text/interactive.zig").InteractiveText;
pub const InteractiveTextState = @import("text/interactive.zig").InteractiveTextState;
pub const ByteRange = @import("line_wrapper.zig").ByteRange;
pub const FontFamilyOverride = struct { start: usize, end: usize, family: []const u8 };

pub fn isTextInput(comptime T: type) bool {
    if (T == SharedString or T == ArcCowStr) return true;
    return switch (@typeInfo(T)) {
        .pointer => |p| !p.attrs.@"volatile" and !p.attrs.@"allowzero" and ((p.size == .slice and p.child == u8) or
            (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8)),
        else => false,
    };
}

/// The call-site hash covers the source path, line and column, independent
/// of text content. Use explicit IDs inside loops to distinguish siblings.
pub fn text(comptime source: std.lang.SourceLocation, input: anytype) Text {
    return Text.init(ElementId.textSource(source), input);
}

fn Request(comptime Pointer: type, comptime S: type) type {
    return element.Elements(std.meta.Child(Pointer)).LayoutRequest(S);
}

pub const Text = struct {
    pub const RequestLayoutState = TextLayout;
    pub const PrepaintState = void;

    identity: ?ElementId,
    content: union(enum) { borrowed: []const u8, owned: SharedString },

    pub fn init(identity: anytype, input: anytype) Text {
        return newInaccessible(input).withId(identity);
    }

    pub fn newInaccessible(input: anytype) Text {
        const T = @TypeOf(input);
        if (T == SharedString) return .{ .identity = null, .content = .{ .owned = input } };
        if (T == ArcCowStr) return switch (input) {
            .borrowed => |s| .{ .identity = null, .content = .{ .borrowed = s } },
            .owned => |bytes| .{ .identity = null, .content = .{ .owned = .{ .storage = .{ .shared = bytes } } } },
        };
        return .{ .identity = null, .content = .{ .borrowed = input } };
    }

    pub fn deinit(self: *Text) void {
        if (self.content == .owned) self.content.owned.deinit();
        self.* = undefined;
    }

    pub fn clone(self: *const Text) Text {
        var result = self.*;
        if (self.content == .owned) result.content.owned = self.content.owned.clone();
        return result;
    }

    pub fn id(self: *const Text) ?ElementId {
        return self.identity;
    }
    pub fn withId(self: Text, identity: anytype) Text {
        var next = self;
        next.identity = .from(identity);
        return next;
    }
    pub fn asStr(self: *const Text) []const u8 {
        return switch (self.content) {
            .borrowed => |s| s,
            .owned => |*s| s.asStr(),
        };
    }
    pub const text = asStr;

    pub fn a11yRole(self: *const Text) ?accessibility.Role {
        return if (self.identity != null) .label else null;
    }
    pub fn writeA11yInfo(self: *const Text, node: *accessibility.Node) void {
        node.value = self.asStr();
    }

    pub fn requestLayout(self: *Text, _: ?*const GlobalId, _: anytype, window: anytype, cx: *App) !Request(@TypeOf(window), TextLayout) {
        if (self.content == .borrowed) {
            const owned = try SharedString.init(cx.allocator, self.content.borrowed);
            self.content = .{ .owned = owned };
        }
        var state = if (@TypeOf(window.textSystem()) == *@import("text_system.zig").WindowTextSystem) blk: {
            const system = window.textSystem();
            break :blk try system.labels.acquire(system.allocator);
        } else try TextLayout.initLabel(cx.allocator);
        errdefer state.deinit();
        return .{ .layout_id = try state.request(&self.content.owned, null, window), .state = state };
    }

    pub fn prepaint(_: *Text, _: ?*const GlobalId, _: anytype, bounds: Bounds, state: *TextLayout, window: anytype, _: *App) !void {
        try state.prepaint(bounds, inheritedAlignment(window));
    }

    pub fn paint(_: *Text, _: ?*const GlobalId, _: anytype, _: Bounds, state: *TextLayout, _: *void, window: anytype, _: *App) !void {
        try state.paint(window);
    }
};

pub fn isBoundary(bytes: []const u8, index: usize) bool {
    return index == bytes.len or (index < bytes.len and (bytes[index] & 0xc0) != 0x80);
}

// Every span, including an empty one, emits a run. Count unstyled gaps
// during validation so the final buffer can be allocated at its exact size.
fn validatedRunCount(bytes: []const u8, spans: anytype) !usize {
    var end: usize = 0;
    var count = spans.len;
    for (spans) |span| {
        if (span.start < end or span.end < span.start or !isBoundary(bytes, span.start) or !isBoundary(bytes, span.end)) return error.InvalidTextRange;
        count += @intFromBool(end < span.start);
        end = span.end;
    }
    return count + @intFromBool(end < bytes.len);
}

/// Owned UTF-8 and optional styles. with* builders consume the previous
/// value (also on failure). Span data and descriptors are copied. Keep
/// layout().clone() to query placement after handing the element to a view.
pub const StyledText = struct {
    pub const RequestLayoutState = void;
    pub const PrepaintState = void;
    allocator: Allocator,
    content: SharedString,
    runs: ?[]f.TextRun = null,
    highlights: ?[]style.HighlightSpan = null,
    overrides: []FontFamilyOverride = &.{},
    text_layout: TextLayout,

    /// Copies or retains input. The caller still owns its original value.
    pub fn init(a: Allocator, input: anytype) !StyledText {
        var content = try SharedString.from(a, input);
        errdefer content.deinit();
        return .{ .allocator = a, .content = content, .text_layout = try .init(a) };
    }

    pub fn deinit(self: *StyledText) void {
        self.content.deinit();
        self.text_layout.deinit();
        if (self.runs) |runs| layout_api.freeRuns(self.allocator, runs);
        if (self.highlights) |spans| self.allocator.free(spans);
        self.clearOverrides();
        self.* = undefined;
    }

    fn clearOverrides(self: *StyledText) void {
        for (self.overrides) |span| self.allocator.free(span.family);
        self.allocator.free(self.overrides);
        self.overrides = &.{};
    }

    pub fn asStr(self: *const StyledText) []const u8 {
        return self.content.asStr();
    }
    pub fn layout(self: *const StyledText) TextLayout {
        return self.text_layout;
    }

    pub fn withRuns(self: StyledText, runs: []const f.TextRun) !StyledText {
        var result = self;
        errdefer result.deinit();
        if (self.highlights != null) return error.ConflictingStyles;
        const bytes = self.asStr();
        var offset: usize = 0;
        for (runs) |run| {
            if (run.len > bytes.len - offset) return error.InvalidTextRun;
            offset += run.len;
            if (!isBoundary(bytes, offset)) return error.InvalidTextRun;
        }
        if (offset != bytes.len) return error.InvalidTextRun;
        const owned = try layout_api.cloneRuns(self.allocator, runs);
        if (result.runs) |old| layout_api.freeRuns(self.allocator, old);
        result.runs = owned;
        return result;
    }

    pub fn withDefaultHighlights(self: StyledText, base: style.TextStyle, spans: []const style.HighlightSpan) !StyledText {
        const runs = computeRuns(self.allocator, self.asStr(), base, spans) catch |err| {
            var release = self;
            release.deinit();
            return err;
        };
        defer self.allocator.free(runs);
        return self.withRuns(runs);
    }

    pub fn withHighlights(self: StyledText, spans: []const style.HighlightSpan) !StyledText {
        var result = self;
        errdefer result.deinit();
        if (self.runs != null) return error.ConflictingStyles;
        _ = try validatedRunCount(self.asStr(), spans);
        const copy = try self.allocator.dupe(style.HighlightSpan, spans);
        if (result.highlights) |old| result.allocator.free(old);
        result.highlights = copy;
        return result;
    }

    pub fn withFontFamilyOverrides(self: StyledText, spans: []const FontFamilyOverride) !StyledText {
        var result = self;
        errdefer result.deinit();
        _ = try validatedRunCount(self.asStr(), spans);
        const owned = try self.allocator.alloc(FontFamilyOverride, spans.len);
        var count: usize = 0;
        errdefer {
            for (owned[0..count]) |span| self.allocator.free(span.family);
            self.allocator.free(owned);
        }
        for (spans, owned) |span, *copy| {
            copy.* = span;
            copy.family = try self.allocator.dupe(u8, span.family);
            count += 1;
        }
        result.clearOverrides();
        result.overrides = owned;
        return result;
    }

    /// The returned run slice owns only its array. Font names and feature
    /// lists borrow the input descriptors. Free it with the supplied allocator.
    pub fn computeRuns(a: Allocator, bytes: []const u8, base: style.TextStyle, spans: []const style.HighlightSpan) ![]f.TextRun {
        const runs = try a.alloc(f.TextRun, try validatedRunCount(bytes, spans));
        var index: usize = 0;
        var offset: usize = 0;
        for (spans) |span| {
            if (offset < span.start) {
                runs[index] = base.toRun(span.start - offset);
                index += 1;
            }
            runs[index] = base.highlight(span.style).toRun(span.end - span.start);
            index += 1;
            offset = span.end;
        }
        if (offset < bytes.len) runs[index] = base.toRun(bytes.len - offset);
        return runs;
    }

    /// Apply inherited styles and then override family at the byte boundaries
    /// of each sorted, non-overlapping range. Only the returned array is owned.
    pub fn resolveRuns(self: *const StyledText, a: Allocator, inherited: style.TextStyle) ![]f.TextRun {
        const base = [_]f.TextRun{inherited.toRun(self.asStr().len)};
        if (self.overrides.len == 0) {
            if (self.runs) |runs| return a.dupe(f.TextRun, runs);
            if (self.highlights) |spans| return computeRuns(a, self.asStr(), inherited, spans);
            return a.dupe(f.TextRun, &base);
        }
        const highlighted = if (self.highlights) |spans| try computeRuns(a, self.asStr(), inherited, spans) else null;
        defer if (highlighted) |runs| a.free(runs);
        const runs: []const f.TextRun = if (self.runs) |r| r else if (highlighted) |r| r else &base;
        var output: std.ArrayList(f.TextRun) = try .initCapacity(a, runs.len);
        defer output.deinit(a);
        var cursor: usize = 0;
        var offset: usize = 0;
        for (runs) |run| {
            if (run.len == 0) {
                try output.append(a, run);
                continue;
            }
            const end = offset + run.len;
            while (offset < end) {
                while (cursor < self.overrides.len) {
                    const span = self.overrides[cursor];
                    if (span.start != span.end and span.end > offset) break;
                    cursor += 1;
                }
                var piece = run;
                var limit = end;
                if (cursor < self.overrides.len) {
                    const span = self.overrides[cursor];
                    if (span.start <= offset) {
                        piece.font.family = span.family;
                        limit = @min(limit, span.end);
                    } else limit = @min(limit, span.start);
                }
                piece.len = limit - offset;
                try output.append(a, piece);
                offset = limit;
            }
        }
        return output.toOwnedSlice(a);
    }

    pub fn requestLayout(self: *StyledText, _: ?*const GlobalId, _: anytype, window: anytype, _: *App) !Request(@TypeOf(window), void) {
        if (self.overrides.len == 0) {
            const id = if (self.highlights) |spans|
                try self.text_layout.requestHighlighted(&self.content, spans, window)
            else
                try self.text_layout.request(&self.content, self.runs, window);
            return .{ .layout_id = id, .state = {} };
        }
        const runs = try self.resolveRuns(self.allocator, window.textStyle());
        defer self.allocator.free(runs);
        return .{ .layout_id = try self.text_layout.request(&self.content, runs, window), .state = {} };
    }

    pub fn prepaint(self: *StyledText, _: ?*const GlobalId, _: anytype, bounds: Bounds, _: *void, window: anytype, _: *App) !void {
        try self.text_layout.prepaint(bounds, inheritedAlignment(window));
    }

    pub fn paint(self: *StyledText, _: ?*const GlobalId, _: anytype, _: Bounds, _: *void, _: *void, window: anytype, _: *App) !void {
        try self.text_layout.paint(window);
    }
};

// Placement needs only the innermost explicit alignment. Style can change
// after measurement, so look it up in the current prepaint scope.
fn inheritedAlignment(window: anytype) f.TextAlign {
    if (@TypeOf(window) != *@import("window.zig").Window) return window.textStyle().text_align;
    const stack = window.text_style_stack.items;
    var i = stack.len;
    while (i != 0) {
        i -= 1;
        if (stack[i].text_align) |alignment| return alignment;
    }
    return window.state.base_text.text_align;
}

test "text: current alignment and clipped paint preserve layout checks and painter errors" {
    const t = std.testing;
    const ts = @import("text_system.zig");
    const Window = @import("window.zig").Window;
    var app = try App.init(t.allocator, t.io);
    defer app.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&app, &system, .{ .viewport = g.size(g.px(160), g.px(60)) });
    defer w.destroy();
    w.state.base_text.text_align = .center;
    try t.expectEqual(.center, inheritedAlignment(w));
    try w.pushTextStyle(&.{ .text_align = .right });
    defer w.popTextStyle();
    try w.pushTextStyle(&.{ .font_size = .from(g.px(18)) });
    defer w.popTextStyle();
    try t.expectEqual(w.textStyle().text_align, inheritedAlignment(w));
    try w.pushTextStyle(&.{ .text_align = .left });
    try t.expectEqual(.left, inheritedAlignment(w));
    w.popTextStyle();
    try t.expectEqual(.right, inheritedAlignment(w));

    var layout = try TextLayout.init(t.allocator);
    defer layout.deinit();
    const input = SharedString.newStatic("clipped");
    var key = try TextMeasure.init(layout, &input, null, w.textStyle(), g.px(16), g.px(22), 1, 0);
    defer key.deinit();
    const phase = w.phase;
    w.phase = .paint;
    defer w.phase = phase;
    try w.pushContentMask(.{ .bounds = .{} });
    defer w.popContentMask();
    try t.expectError(error.NotMeasured, layout.paint(w));
    const size = (try key.measure(.{}, @import("layout.zig").AvailableSpace.maxSize(), true, w.textSystem())).size;
    try t.expectError(error.NotPrepainted, layout.paint(w));
    try layout.prepaint(.{ .size = size }, inheritedAlignment(w));
    try layout.paint(w);
    w.sprite_painter.deferred_error = error.PaintFailed;
    defer w.sprite_painter.deferred_error = null;
    try t.expectError(error.PaintFailed, layout.paintBackground(w));
    try t.expectError(error.PaintFailed, layout.paintForeground(w));
}

test {
    _ = @import("text/tests.zig");
}
