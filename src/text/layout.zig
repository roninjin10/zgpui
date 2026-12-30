//! Keyed measurement and retained placement of GPUI text elements.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/elements/text.rs at
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//! TextLayout is local to one UI thread. Its clones share placement, but the
//! next frame receives a distinct placement even if its measured lines match.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("../geometry.zig");
const lay = @import("../layout.zig");
const ts = @import("../text_system.zig");
const l = @import("../line_layout.zig");
const w = @import("../line_wrapper.zig");
const f = @import("../font.zig");
const style = @import("../style.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const Pixels = g.Pixels;
const Bounds = g.Bounds(Pixels);
const Point = g.Point(Pixels);
const px = g.px;

const Measurement = struct {
    refs: usize = 1,
    allocator: Allocator,
    lines: []ts.WrappedLine,
    len: usize,
    line_height: Pixels,
    wrap_width: ?Pixels,
    truncate_width: ?Pixels,
    result: lay.LeafMeasurement,
    embedded: bool = false,

    // A retained measurement is stable and shared independently of its
    // element. A line can therefore move here from the measurement stack.
    const Single = struct {
        measurement: Measurement,
        line: [1]ts.WrappedLine,
    };

    fn release(self: *Measurement) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        if (self.embedded) {
            const owner: *Single = @fieldParentPtr("measurement", self);
            owner.line[0].deinit();
            self.allocator.destroy(owner);
        } else {
            ts.WrappedLine.deinitMany(self.allocator, self.lines);
            self.allocator.destroy(self);
        }
    }
};

// Syntax-highlighted lines can move between layout slots while scrolling.
// Index the immutable inputs of *live* keys, never the placement or the
// originating element. A collision just removes the older weak entry. The
// final key or window shutdown disconnects the entry in either drop order.
const HighlightIndex = struct {
    const capacity = 512;
    allocator: Allocator,
    slots: [capacity]?*HighlightKey = @splat(null),

    fn slot(input: *const SharedString) usize {
        return @intCast(std.hash.Wyhash.hash(0, input.asStr()) % capacity);
    }

    fn deinit(self: *HighlightIndex) void {
        for (self.slots) |entry| if (entry) |key| key.unlink();
        self.allocator.destroy(self);
    }
};

const HighlightKey = struct {
    refs: usize = 1,
    index: ?*HighlightIndex,
    position: usize,
    bytes: []const u8,
    spans: []const style.HighlightSpan,
    text_style: style.TextStyle,
    runs: []f.TextRun,
    size: Pixels,
    height: Pixels,
    scale: f32,
    generation: usize,
    measured: ?*Measurement = null,

    fn matches(self: *const HighlightKey, input: *const SharedString, spans: []const style.HighlightSpan, base: *const style.TextStyle, size: Pixels, height: Pixels, scale: f32, generation: usize) bool {
        if (self.spans.len != spans.len or self.generation != generation or self.scale != scale or
            !self.size.eql(size) or !self.height.eql(height) or !input.eqlStr(self.bytes) or
            !self.text_style.eql(base.*)) return false;
        for (spans, self.spans) |*next, *old| {
            if (next.start != old.start or next.end != old.end or !next.style.eql(old.style)) return false;
        }
        return true;
    }

    fn unlink(self: *HighlightKey) void {
        const index = self.index orelse return;
        std.debug.assert(index.slots[self.position] == self);
        index.slots[self.position] = null;
        self.index = null;
        index.allocator.free(self.bytes);
        index.allocator.free(self.spans);
        if (self.measured) |m| m.release();
        self.measured = null;
    }

    fn release(self: *HighlightKey, a: Allocator) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.unlink();
        a.free(self.runs);
        var descriptor = self.text_style.font();
        descriptor.deinit(a);
        TextMeasure.freeOverflow(a, self.text_style);
        a.destroy(self);
    }
};

const Placement = struct { bounds: Bounds, alignment: f.TextAlign };
const RunSource = union(enum) {
    runs: ?[]const f.TextRun,
    highlights: []const style.HighlightSpan,
};
// A label can keep a short font family beside its placement. The
// public single run and the built-in engine snapshot share storage.
const Label = struct {
    state: State,
    family: [32]u8,
    pool: ?*LabelPool.Owner,
};

/// Key replacement retires the previous label immediately after the next
/// label was created. A single spare covers that pattern even for very long
/// lists. Never reuse a live label or keep the measurement it used to own.
pub const LabelPool = struct {
    owner: ?*Owner = null,
    highlights: ?*HighlightIndex = null,

    // Layouts and retained measure keys can outlive their originating window.
    // Only the window and live labels own references. The spare owns none.
    const Owner = struct {
        a: Allocator,
        refs: usize = 1,
        spare: ?*Label = null,

        fn release(self: *Owner) void {
            self.refs -= 1;
            if (self.refs != 0) return;
            if (self.spare) |label| self.a.destroy(label);
            self.a.destroy(self);
        }
        fn recycle(self: *Owner, label: *Label) void {
            if (self.spare == null) self.spare = label else self.a.destroy(label);
            self.release();
        }
    };

    pub fn acquire(self: *LabelPool, a: Allocator) !TextLayout {
        const owner = self.owner orelse blk: {
            const owner = try a.create(Owner);
            owner.* = .{ .a = a };
            self.owner = owner;
            break :blk owner;
        };
        const label = owner.spare orelse try owner.a.create(Label);
        owner.spare = null;
        owner.refs += 1;
        label.pool = owner;
        label.state.reset(owner.a, true);
        return .{ .state = &label.state };
    }

    pub fn deinit(self: *LabelPool) void {
        if (self.owner) |owner| owner.release();
        self.owner = null;
        if (self.highlights) |index| index.deinit();
        self.highlights = null;
    }
};

const State = struct {
    label: enum { none, available, borrowed },
    allocator: Allocator,
    refs: usize,
    next_key: u64,
    measured_key: u64,
    measured: ?*Measurement,
    placement: ?Placement,

    // One immutable engine key normally owns the layout. Reuse the space
    // for the public single-run borrow only while the key is absent.
    has_submission: bool,
    slot: union {
        single: [1]f.TextRun,
        submitted: TextMeasure,
    },

    // Avoid clearing the inactive slot on every pooled acquisition.
    fn reset(self: *State, allocator: Allocator, label: bool) void {
        self.allocator = allocator;
        self.label = if (label) .available else .none;
        self.refs = 1;
        self.next_key = 0;
        self.measured_key = 0;
        self.measured = null;
        self.placement = null;
        self.has_submission = false;
    }

    fn replace(self: *State, key: u64, measured: *Measurement) void {
        if (self.measured) |old| old.release();
        self.measured_key = key;
        self.measured = measured;
        self.placement = null;
    }
};

/// Shared handle to the result of text layout. Keep a clone to query it
/// after moving a StyledText into an erased element. Release every handle
/// once. All byte indices address the visible text, after any truncation.
pub const TextLayout = struct {
    state: *State,

    pub fn init(allocator: Allocator) !TextLayout {
        const state = try allocator.create(State);
        state.reset(allocator, false);
        return .{ .state = state };
    }

    /// Use inline storage for a single, unstyled run. Additional measures
    /// can coexist with the first and retain independent snapshots.
    pub fn initLabel(allocator: Allocator) !TextLayout {
        const label = try allocator.create(Label);
        label.pool = null;
        label.state.reset(allocator, true);
        return .{ .state = &label.state };
    }

    pub fn clone(self: TextLayout) TextLayout {
        self.state.refs += 1;
        return self;
    }

    pub fn deinit(self: *TextLayout) void {
        const state = self.state;
        self.* = undefined;
        state.refs -= 1;
        if (state.refs != 0) return;
        std.debug.assert(!state.has_submission);
        if (state.measured) |m| m.release();
        if (state.label == .none) {
            state.allocator.destroy(state);
        } else {
            std.debug.assert(state.label == .available);
            const label: *Label = @fieldParentPtr("state", state);
            if (label.pool) |pool| pool.recycle(label) else state.allocator.destroy(label);
        }
    }

    /// Snapshot all layout inputs, including inherited styles and fallbacks.
    pub fn measurement(self: TextLayout, input: *const SharedString, runs: ?[]const f.TextRun, window: anytype) !TextMeasure {
        return self.measurementFor(input, .{ .runs = runs }, window, false);
    }

    inline fn measurementFor(self: TextLayout, input: *const SharedString, source: RunSource, window: anytype, comptime derive_run: bool) !TextMeasure {
        const inherited: style.TextStyle = window.textStyle();
        const rem = window.remSize();
        const size = inherited.font_size.toPixels(rem);
        const height = window.pixelSnap(inherited.line_height.toPixels(.from(size), rem));
        const system = window.textSystem();
        if (@TypeOf(system) == *ts.WindowTextSystem and source == .highlights)
            return TextMeasure.initHighlights(self, input, source.highlights, inherited, size, height, window.scaleFactor(), system);
        return TextMeasure.initForRequest(self, input, source, &inherited, size, height, window.scaleFactor(), system.fontGeneration(), derive_run);
    }

    pub fn request(self: TextLayout, input: *const SharedString, runs: ?[]const f.TextRun, window: anytype) !lay.LayoutId {
        return self.requestSource(input, .{ .runs = runs }, window);
    }

    /// Resolve spans against the retained font descriptor. Neither the spans
    /// nor the window's current style need to survive this call.
    pub fn requestHighlighted(self: TextLayout, input: *const SharedString, spans: []const style.HighlightSpan, window: anytype) !lay.LayoutId {
        return self.requestSource(input, .{ .highlights = spans }, window);
    }

    fn requestSource(self: TextLayout, input: *const SharedString, source: RunSource, window: anytype) !lay.LayoutId {
        // Only the built-in layout engine treats the key as opaque.
        // Public measurements and custom hosts receive materialized runs.
        const builtin_window = @TypeOf(window) == *@import("../window.zig").Window;
        if (builtin_window) {
            var submitted = try Submission.take(try self.measurementFor(input, source, window, true));
            errdefer submitted.deinit();
            return window.requestDefaultKeyedMeasure(submitted, Submission.reuse, Submission.EngineCallback{ .system = window.textSystem() });
        }
        var key = try self.measurementFor(input, source, window, false);
        errdefer key.deinit();
        const callback = Callback{ .system = window.textSystem() };
        if (comptime std.meta.hasMethod(@TypeOf(window), "requestDefaultKeyedMeasure"))
            return window.requestDefaultKeyedMeasure(key, TextMeasure.reuseMeasurement, callback);
        return window.requestKeyedMeasure(style.Style{}, key, TextMeasure.reuseMeasurement, callback);
    }

    pub fn prepaint(self: TextLayout, rect: Bounds, alignment: f.TextAlign) !void {
        if (self.state.measured == null) return error.NotMeasured;
        self.state.placement = .{ .bounds = rect, .alignment = alignment };
    }

    pub fn isMeasured(self: TextLayout) bool {
        return self.state.measured != null;
    }
    pub fn isPlaced(self: TextLayout) bool {
        return self.state.placement != null;
    }

    pub fn paint(self: TextLayout, window: anytype) !void {
        return self.paintLines(.all, window);
    }
    pub fn paintBackground(self: TextLayout, window: anytype) !void {
        return self.paintLines(.background, window);
    }
    pub fn paintForeground(self: TextLayout, window: anytype) !void {
        return self.paintLines(.foreground, window);
    }

    fn paintLines(self: TextLayout, pass: enum { all, background, foreground }, window: anytype) !void {
        const m = self.state.measured orelse return error.NotMeasured;
        const placement = self.state.placement orelse return error.NotPrepainted;
        // An empty clip survives device rounding. No decoration or overhanging
        // glyph can escape it. Custom text sinks still receive all callbacks.
        if (@TypeOf(window) == *@import("../window.zig").Window and window.contentMask().bounds.isEmpty())
            return window.spritePainter().checkPaint();
        var origin = placement.bounds.origin;
        for (m.lines) |*line| {
            if (pass != .foreground) try line.paintBackground(origin, m.line_height, placement.alignment, placement.bounds, window);
            if (pass != .background) try line.paint(origin, m.line_height, placement.alignment, placement.bounds, window);
            origin.y.value += line.layout.size(m.line_height).height.value;
        }
    }

    /// Return an inside hit or the nearest outside row edge. An unplaced
    /// layout has no interactive area. Hard newlines occupy one source byte.
    pub fn indexForPosition(self: TextLayout, position: Point) l.Hit {
        return self.hit(position, false);
    }

    pub fn closestIndexForPosition(self: TextLayout, position: Point) l.Hit {
        return self.hit(position, true);
    }

    fn hit(self: TextLayout, position: Point, closest: bool) l.Hit {
        const m = self.state.measured orelse return .{ .outside = 0 };
        const placement = self.state.placement orelse return .{ .outside = 0 };
        var origin = placement.bounds.origin;
        if (position.y.value < origin.y.value) return .{ .outside = 0 };
        var base: usize = 0;
        for (m.lines) |*line| {
            const bottom = origin.y.value + line.layout.size(m.line_height).height.value;
            if (position.y.value < bottom) {
                const row = line.placement(origin, m.line_height, placement.alignment, placement.bounds);
                const result = if (closest) row.closestIndexForPosition(position) else row.indexForPosition(position);
                return switch (result) {
                    .inside => |ix| .{ .inside = base + ix },
                    .outside => |ix| .{ .outside = base + ix },
                };
            }
            origin.y = px(bottom);
            base += line.len() + 1;
        }
        return .{ .outside = m.len };
    }

    /// Upstream affinity keeps the caret at the end of the preceding visual
    /// row when the index falls at a soft wrap.
    pub fn positionForIndex(self: TextLayout, index: usize) ?Point {
        return self.positionForIndexWithAffinity(index, .upstream);
    }

    pub fn positionForIndexWithAffinity(self: TextLayout, index: usize, affinity: l.WrapAffinity) ?Point {
        const m = self.state.measured orelse return null;
        const placement = self.state.placement orelse return null;
        var origin = placement.bounds.origin;
        var base: usize = 0;
        for (m.lines) |*line| {
            if (index <= base + line.len()) return line.placement(origin, m.line_height, placement.alignment, placement.bounds).positionForIndex(index - base, affinity);
            origin.y.value += line.layout.size(m.line_height).height.value;
            base += line.len() + 1;
        }
        return null;
    }

    /// Returns a retained layout. Release it independently of this handle.
    pub fn lineLayoutForIndex(self: TextLayout, index: usize) ?*l.WrappedRef {
        const m = self.state.measured orelse return null;
        var base: usize = 0;
        for (m.lines) |*line| {
            if (index <= base + line.len()) return line.owner.retain();
            base += line.len() + 1;
        }
        return null;
    }

    pub fn lineLayouts(self: TextLayout, a: Allocator) ![]*l.WrappedRef {
        const m = self.state.measured orelse return error.NotMeasured;
        const result = try a.alloc(*l.WrappedRef, m.lines.len);
        for (m.lines, result) |line, *out| out.* = line.owner.retain();
        return result;
    }

    pub fn freeLineLayouts(a: Allocator, refs: []*l.WrappedRef) void {
        for (refs) |ref| ref.release();
        a.free(refs);
    }

    pub fn bounds(self: TextLayout) ?Bounds {
        return if (self.state.placement) |p| p.bounds else null;
    }
    pub fn lineHeight(self: TextLayout) ?Pixels {
        return if (self.state.measured) |m| m.line_height else null;
    }
    pub fn len(self: TextLayout) usize {
        return if (self.state.measured) |m| m.len else 0;
    }

    /// Borrow the measured lines until the next measurement or release.
    pub fn lines(self: TextLayout) []const ts.WrappedLine {
        return if (self.state.measured) |m| m.lines else &.{};
    }

    pub fn text(self: TextLayout, a: Allocator) ![]u8 {
        return self.join(a, false);
    }
    pub fn wrappedText(self: TextLayout, a: Allocator) ![]u8 {
        return self.join(a, true);
    }

    fn join(self: TextLayout, a: Allocator, soft: bool) ![]u8 {
        const m = self.state.measured orelse return error.NotMeasured;
        var output: std.ArrayList(u8) = try .initCapacity(a, m.len);
        defer output.deinit(a);
        for (m.lines, 0..) |line, i| {
            if (i > 0) try output.append(a, '\n');
            var seen: usize = 0;
            if (soft) {
                const breaks = try line.layout.sourceBreaks(a);
                defer a.free(breaks);
                for (breaks) |index| {
                    if (index < seen or index > line.text.len) return error.InvalidWrapBoundary;
                    try output.appendSlice(a, line.text[seen..index]);
                    try output.append(a, '\n');
                    seen = index;
                }
            }
            try output.appendSlice(a, line.text[seen..]);
        }
        return output.toOwnedSlice(a);
    }
};

/// Retained key for LayoutEngine.requestKeyedMeasure. The key owns every
/// borrowed descriptor and affix so frame-local styles can be discarded.
pub const TextMeasure = struct {
    text: SharedString,
    runs: []f.TextRun,
    text_style: style.TextStyle,
    font_size: Pixels,
    line_height: Pixels,
    scale_factor: f32,
    font_generation: usize,
    element_state: TextLayout,
    key: u64,
    // Highlighted runs typically change only color, weight and style. The
    // key already owns a deep copy of all the inherited font slices.
    runs_borrow_font: bool = false,
    inline_label: bool = false,
    // An unstyled run is exactly text_style.toRun(text.len). In the
    // engine's private key we can derive it on a real shape, avoiding a
    // second copy and comparison of the same descriptor on retained hits.
    // Explicit empty run arrays are distinct from an absent run list.
    derived_run: bool = false,
    highlight_key: ?*HighlightKey = null,

    fn inheritFontData(runs: []const f.TextRun, base: f.Font) bool {
        for (runs) |*run| {
            var font = run.font;
            font.weight = base.weight;
            font.style = base.style;
            if (!font.eql(base)) return false;
        }
        return true;
    }

    pub fn init(layout: TextLayout, input: *const SharedString, input_runs: ?[]const f.TextRun, inherited: style.TextStyle, size: Pixels, height: Pixels, scale: f32, generation: usize) !TextMeasure {
        return initSource(layout, input, .{ .runs = input_runs }, inherited, size, height, scale, generation);
    }

    noinline fn initHighlights(layout: TextLayout, input: *const SharedString, spans: []const style.HighlightSpan, inherited: style.TextStyle, size: Pixels, height: Pixels, scale: f32, system: *ts.WindowTextSystem) !TextMeasure {
        const generation = system.fontGeneration();
        const a = layout.state.allocator;
        // A shared descriptor must not extend a temporary allocator's lifetime.
        // Large documents already have a line cache. Bound the extra copies.
        if (a.ptr != system.allocator.ptr or a.vtable != system.allocator.vtable or
            input.asStr().len > 2048 or spans.len > 64)
            return initSource(layout, input, .{ .highlights = spans }, inherited, size, height, scale, generation);
        const index = system.labels.highlights orelse blk: {
            const index = try a.create(HighlightIndex);
            index.* = .{ .allocator = a };
            system.labels.highlights = index;
            break :blk index;
        };
        const position = HighlightIndex.slot(input);
        const old = index.slots[position];
        if (old) |key| {
            if (key.matches(input, spans, &inherited, size, height, scale, generation)) {
                key.refs += 1;
                layout.state.next_key +%= 1;
                return .{
                    .text = input.clone(),
                    .runs = key.runs,
                    .text_style = key.text_style,
                    .font_size = size,
                    .line_height = height,
                    .scale_factor = scale,
                    .font_generation = generation,
                    .element_state = layout.clone(),
                    .key = layout.state.next_key,
                    .runs_borrow_font = true,
                    .highlight_key = key,
                };
            }
        }
        // Validation, descriptor cloning and run resolution all precede
        // publication. An invalid span or failed allocation keeps the old hit.
        var result = try initSource(layout, input, .{ .highlights = spans }, inherited, size, height, scale, generation);
        errdefer result.deinit();
        const key = try a.create(HighlightKey);
        errdefer a.destroy(key);
        const bytes = try a.dupe(u8, input.asStr());
        errdefer a.free(bytes);
        key.* = .{
            .index = index,
            .position = position,
            .bytes = bytes,
            .spans = try a.dupe(style.HighlightSpan, spans),
            .text_style = result.text_style,
            .runs = result.runs,
            .size = size,
            .height = height,
            .scale = scale,
            .generation = generation,
        };
        if (old) |prior| prior.unlink();
        index.slots[position] = key;
        result.highlight_key = key;
        return result;
    }

    fn initSource(layout: TextLayout, input: *const SharedString, source: RunSource, inherited: style.TextStyle, size: Pixels, height: Pixels, scale: f32, generation: usize) !TextMeasure {
        return initForRequest(layout, input, source, &inherited, size, height, scale, generation, false);
    }

    inline fn initForRequest(layout: TextLayout, input: *const SharedString, source: RunSource, inherited: *const style.TextStyle, size: Pixels, height: Pixels, scale: f32, generation: usize, comptime derive_run: bool) !TextMeasure {
        if (layout.state.label == .available and (derive_run or !layout.state.has_submission) and
            source == .runs and source.runs == null and
            inherited.font_features.items.len == 0 and inherited.font_fallbacks == null and
            inherited.text_overflow == null and inherited.font_family.len <= @sizeOf(@FieldType(Label, "family")))
        {
            const label: *Label = @fieldParentPtr("state", layout.state);
            const family = label.family[0..inherited.font_family.len];
            @memcpy(family, inherited.font_family);
            layout.state.label = .borrowed;
            layout.state.next_key +%= 1;
            if (!derive_run) layout.state.slot = .{ .single = undefined };
            var result = TextMeasure{
                .text = input.clone(),
                .runs = if (derive_run) &.{} else &layout.state.slot.single,
                .text_style = inherited.*,
                .font_size = size,
                .line_height = height,
                .scale_factor = scale,
                .font_generation = generation,
                .element_state = layout.clone(),
                .key = layout.state.next_key,
                .inline_label = true,
                .runs_borrow_font = true,
                .derived_run = derive_run,
            };
            result.text_style.font_family = family;
            result.text_style.font_features = .{};
            if (!derive_run) layout.state.slot.single[0] = result.text_style.toRun(input.asStr().len);
            return result;
        }
        return initOwned(layout, input, source, inherited.*, size, height, scale, generation, derive_run and source == .runs and source.runs == null);
    }

    // Keep deep cloning, run validation and their failure cleanup out of
    // the ordinary label request. Both paths snapshot the same style.
    noinline fn initOwned(layout: TextLayout, input: *const SharedString, source: RunSource, inherited: style.TextStyle, size: Pixels, height: Pixels, scale: f32, generation: usize, derive_run: bool) !TextMeasure {
        const a = layout.state.allocator;
        var owned_style = inherited;
        var descriptor = try inherited.font().clone(a);
        errdefer descriptor.deinit(a);
        owned_style.font_family = descriptor.family;
        owned_style.font_features = descriptor.features;
        owned_style.font_fallbacks = descriptor.fallbacks;
        if (inherited.text_overflow) |overflow| {
            owned_style.text_overflow = switch (overflow) {
                inline else => |s, tag| @unionInit(style.TextOverflow, @tagName(tag), try a.dupe(u8, s)),
            };
        }
        errdefer freeOverflow(a, owned_style);
        var borrow_font = true;
        const runs = switch (source) {
            // Highlights can override weight and style, never font slices.
            .highlights => |spans| try @import("../text.zig").StyledText.computeRuns(a, input.asStr(), owned_style, spans),
            .runs => |provided| blk: {
                if (derive_run) break :blk @as([]f.TextRun, &.{});
                const input_runs = provided orelse break :blk try a.dupe(f.TextRun, &.{owned_style.toRun(input.asStr().len)});
                borrow_font = inheritFontData(input_runs, inherited.font());
                if (!borrow_font) break :blk try cloneRuns(a, input_runs);
                const copies = try a.alloc(f.TextRun, input_runs.len);
                for (input_runs, copies) |*run, *copy| {
                    copy.* = run.*;
                    copy.font.family = descriptor.family;
                    copy.font.features = descriptor.features;
                    copy.font.fallbacks = descriptor.fallbacks;
                }
                break :blk copies;
            },
        };
        layout.state.next_key +%= 1;
        return .{
            .text = input.clone(),
            .runs = runs,
            .text_style = owned_style,
            .font_size = size,
            .line_height = height,
            .scale_factor = scale,
            .font_generation = generation,
            .element_state = layout.clone(),
            .key = layout.state.next_key,
            .runs_borrow_font = borrow_font,
            .derived_run = derive_run,
        };
    }

    fn freeOverflow(a: Allocator, s: style.TextStyle) void {
        if (s.text_overflow) |overflow| switch (overflow) {
            inline else => |text_bytes| a.free(text_bytes),
        };
    }

    fn releaseDescriptor(self: *TextMeasure) void {
        const a = self.element_state.state.allocator;
        if (self.highlight_key) |key| {
            key.release(a);
        } else if (self.inline_label) {
            std.debug.assert(self.element_state.state.label == .borrowed);
            self.element_state.state.label = .available;
        } else {
            if (self.runs_borrow_font) a.free(self.runs) else freeRuns(a, self.runs);
            var descriptor = self.text_style.font();
            descriptor.deinit(a);
            freeOverflow(a, self.text_style);
        }
    }

    pub fn deinit(self: *TextMeasure) void {
        self.releaseDescriptor();
        self.element_state.deinit();
        self.text.deinit();
        self.* = undefined;
    }

    fn resolvedRuns(self: *const TextMeasure, single: *[1]f.TextRun) []const f.TextRun {
        if (!self.derived_run) return self.runs;
        single[0] = self.text_style.toRun(self.text.asStr().len);
        return single;
    }

    // A layout slot can move between plain, highlighted and explicitly
    // styled text. Compare the actual run when only one side derives it.
    noinline fn sameRuns(self: *const TextMeasure, previous: *const TextMeasure) bool {
        std.debug.assert(!self.derived_run or !previous.derived_run);
        var single: [1]f.TextRun = undefined;
        const next = self.resolvedRuns(&single);
        const old = previous.resolvedRuns(&single);
        if (next.len != old.len) return false;
        for (next, old) |*a, *b| if (!a.eql(b.*)) return false;
        return true;
    }

    pub fn reuseMeasurement(self: *TextMeasure, previous: *TextMeasure) bool {
        if (self.highlight_key == null or self.highlight_key != previous.highlight_key) {
            if (!self.text.eql(previous.text) or !self.font_size.eql(previous.font_size) or !self.line_height.eql(previous.line_height) or
                self.scale_factor != previous.scale_factor or self.font_generation != previous.font_generation or
                !self.text_style.eql(previous.text_style)) return false;
            if (!(self.derived_run and previous.derived_run) and !self.sameRuns(previous)) return false;
        }
        const previous_state = previous.element_state.state;
        const m = previous_state.measured orelse return false;
        // Immutable measured lines are safe to share when the previous
        // frame is retained by an event handler. Placement belongs to each
        // layout independently. Moving the last reference needs no increment.
        if (previous_state.measured_key != previous.key) return false;
        if (previous_state.refs == 1) {
            previous_state.measured = null;
            previous_state.placement = null;
        } else m.refs += 1;
        self.element_state.state.replace(self.key, m);
        return true;
    }

    pub fn measure(self: *const TextMeasure, known: lay.KnownDimensions, space: lay.Constraints, final: bool, system: *ts.WindowTextSystem) !lay.LeafMeasurement {
        const available: ?Pixels = switch (space.width) {
            .definite => |width| width,
            else => null,
        };
        const width = known.width orelse available;
        const s = self.text_style;
        const wrap_width = if (s.white_space == .normal) width else null;
        const hard_break = self.hardLineEnd();
        const trunc_width = if (s.text_overflow == null) null else if (known.width == null and s.line_clamp != null and hard_break == null)
            if (available) |w_px| px(w_px.value * @as(f32, @floatFromInt(s.line_clamp.?))) else null
        else
            width;
        const state = self.element_state.state;
        // Callers can request another measurement for the same retained
        // layout with different text or style but identical width constraints.
        const current = if (state.measured_key == self.key) state.measured else null;
        if (current) |existing| {
            if (equalWidth(wrap_width, existing.wrap_width) and equalWidth(trunc_width, existing.truncate_width)) return existing.result;
        }
        // Another layout slot may own the same highlighted content. Only
        // share immutable lines under the same constraints and font epoch.
        // Keep ellipsis handling on the regular line-wrapper path.
        const shared = if (self.highlight_key) |key|
            if (key.index != null and key.index == system.labels.highlights and s.text_overflow == null and
                self.font_generation == system.fontGeneration()) key else null
        else
            null;
        if (shared) |key| {
            if (key.measured) |m| {
                if (equalWidth(wrap_width, m.wrap_width) and equalWidth(trunc_width, m.truncate_width)) {
                    if (final or current == null) {
                        m.refs += 1;
                        state.replace(self.key, m);
                    }
                    return m.result;
                }
            }
        }
        var single: [1]f.TextRun = undefined;
        const runs = self.resolvedRuns(&single);
        var clipped = try self.truncated(system, hard_break, wrap_width, trunc_width, runs);
        defer clipped.deinit(system.text_system.allocator);
        var buffer: ts.MeasurementBuffer = .{};
        const shaped = buffer.shape(system, clipped.text, self.font_size, clipped.runs, wrap_width, s.line_clamp) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A backend that cannot shape the text contributes no size.
            else => @as([]ts.WrappedLine, &.{}),
        };
        var retained = false;
        defer if (!retained) buffer.release(system.allocator, shaped);
        var result: lay.LeafMeasurement = .{ .size = .{} };
        var length = shaped.len -| 1;
        for (shaped) |*line| {
            length += line.len();
            const size = line.layout.size(self.line_height);
            result.size.width = result.size.width.max(size.width);
            result.size.height.value += size.height.value;
        }
        if (shaped.len > 0) result.first_baseline = shaped[0].layout.unwrapped_layout.baselineOffset(self.line_height);
        // A sizing probe must never replace the final lines used by paint.
        if (final or current == null) {
            const embedded = if (buffer.contains(shaped)) try system.allocator.create(Measurement.Single) else null;
            const m = if (embedded) |owner| &owner.measurement else try system.allocator.create(Measurement);
            if (embedded) |owner| owner.line = buffer.one;
            m.* = .{
                .allocator = system.allocator,
                .lines = if (embedded) |owner| &owner.line else shaped,
                .embedded = embedded != null,
                .len = length,
                .line_height = self.line_height,
                .wrap_width = wrap_width,
                .truncate_width = trunc_width,
                .result = result,
            };
            state.replace(self.key, m);
            retained = true;
            if (shared) |key| {
                // Do not publish a failed backend shape or a stale font epoch.
                if (shaped.len != 0 and key.index != null and self.font_generation == system.fontGeneration()) {
                    if (key.measured) |old| old.release();
                    m.refs += 1;
                    key.measured = m;
                }
            }
        }
        return result;
    }

    fn equalWidth(a: ?Pixels, b: ?Pixels) bool {
        return if (a) |x| b != null and x.eql(b.?) else b == null;
    }

    fn hardLineEnd(self: *const TextMeasure) ?usize {
        const s = self.text_style;
        const limit = s.line_clamp orelse return null;
        const overflow = s.text_overflow orelse return null;
        if (limit == 0 or s.white_space != .nowrap or overflow != .truncate) return null;
        const bytes = self.text.asStr();
        var count: usize = 0;
        for (bytes, 0..) |byte, i| {
            if (byte != '\n') continue;
            count += 1;
            if (count == limit) return i;
        }
        return null;
    }

    fn truncated(self: *const TextMeasure, system: *ts.WindowTextSystem, hard_break: ?usize, wrap_width: ?Pixels, trunc_width: ?Pixels, runs: []const f.TextRun) !w.TruncatedLine {
        const s = self.text_style;
        if (s.line_clamp == 0) return .{ .text = "", .runs = &.{} };
        const bytes = self.text.asStr();
        const original = w.TruncatedLine{ .text = bytes, .runs = runs };
        const overflow = s.text_overflow orelse return original;
        if (hard_break == null and trunc_width == null) return original;
        const affix = switch (overflow) {
            inline else => |v| v,
        };
        const direction: w.TruncateFrom = switch (overflow) {
            .truncate => .end,
            .truncate_start => .start,
            .truncate_middle => .middle,
        };
        var handle = try system.text_system.lineWrapper(s.font(), self.font_size);
        defer handle.deinit();
        const wrapper = &handle.wrapper;
        if (hard_break) |index| return wrapper.truncateAtHardBreak(bytes, index, trunc_width, affix, runs);
        if (s.line_clamp) |limit| {
            if (wrap_width) |wrap| return wrapper.truncateWrappedLine(bytes, wrap, limit, affix, runs, direction);
        }
        const limit = trunc_width.?;
        // Summed scalar advances can overestimate shaped width due to kerning.
        var buffer: ts.MeasurementBuffer = .{};
        if (buffer.shape(system, bytes, self.font_size, runs, null, null)) |unclipped| {
            defer buffer.release(system.allocator, unclipped);
            for (unclipped) |line| {
                if (line.layout.size(self.line_height).width.value > limit.value) break;
            } else return original;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        return wrapper.truncateLine(bytes, limit, affix, runs, direction);
    }
};

// Keep the retained layout-engine key pointer-sized. Measurement erasure,
// replacement, and ownership transfer no longer copy the entire font and
// style descriptor. The key still owns a layout reference, so the slot
// survives both element teardown and destruction of the window's pool.
const Submission = struct {
    key: *TextMeasure,

    // Takes ownership, including on failure to reserve an overlapping key.
    inline fn take(value: TextMeasure) !Submission {
        const state = value.element_state.state;
        std.debug.assert(!value.inline_label or value.derived_run);
        if (!state.has_submission and (state.label != .borrowed or value.inline_label)) {
            state.slot = .{ .submitted = value };
            state.has_submission = true;
            return .{ .key = &state.slot.submitted };
        }
        return takeOverlapping(state.allocator, value);
    }

    // A second request through a cloned handle may overlap an earlier
    // submission or a public run borrow. Neither snapshot may be moved.
    noinline fn takeOverlapping(a: Allocator, value: TextMeasure) !Submission {
        const key = a.create(TextMeasure) catch |err| {
            var failed = value;
            failed.deinit();
            return err;
        };
        key.* = value;
        return .{ .key = key };
    }

    pub fn deinit(self: *Submission) void {
        const key = self.key;
        var layout = key.element_state;
        var text = key.text;
        const state = layout.state;
        key.releaseDescriptor();
        if (state.has_submission and self.key == &state.slot.submitted) {
            state.has_submission = false;
        } else {
            state.allocator.destroy(key);
        }
        // Releasing this reference can recycle or destroy the slot itself.
        layout.deinit();
        text.deinit();
        self.* = undefined;
    }

    fn reuse(next: *Submission, previous: *Submission) bool {
        return next.key.reuseMeasurement(previous.key);
    }

    const EngineCallback = struct {
        system: *ts.WindowTextSystem,
        pub fn measure(self: *const @This(), submitted: *const Submission, known: lay.KnownDimensions, space: lay.Constraints, final: bool, _: anytype) !lay.LeafMeasurement {
            return submitted.key.measure(known, space, final, self.system);
        }
    };
};

/// The engine stores this callback while the window and text system remain
/// stable. Its layout context can carry other application state.
const Callback = struct {
    system: *ts.WindowTextSystem,
    pub fn measure(self: *const Callback, key: *const TextMeasure, known: lay.KnownDimensions, space: lay.Constraints, final: bool, _: anytype) !lay.LeafMeasurement {
        return key.measure(known, space, final, self.system);
    }
};

pub fn cloneRuns(a: Allocator, runs: []const f.TextRun) ![]f.TextRun {
    const owned = try a.alloc(f.TextRun, runs.len);
    var count: usize = 0;
    errdefer {
        for (owned[0..count]) |*run| run.deinit(a);
        a.free(owned);
    }
    for (runs, owned) |run, *copy| {
        copy.* = try run.clone(a);
        count += 1;
    }
    return owned;
}

pub fn freeRuns(a: Allocator, runs: []f.TextRun) void {
    for (runs) |*run| run.deinit(a);
    a.free(runs);
}

test "measurement owns inherited font slices once and preserves per-run overrides" {
    const t = std.testing;
    var counted = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    const a = counted.allocator();
    var layout = try TextLayout.init(a);
    defer layout.deinit();
    const input = SharedString.newStatic("abc");
    var family = "Source".*;
    var fallback = "Emoji".*;
    var features = [_]f.FontFeature{.{ .tag = .CALT, .value = 0 }};
    const base = style.TextStyle{
        .font_family = &family,
        .font_features = .init(&features),
        .font_fallbacks = .fromFonts(&.{&fallback}),
    };
    var runs = [_]f.TextRun{ base.toRun(1), base.toRun(1), base.toRun(1) };
    runs[1].font = runs[1].font.bold().italic();
    runs[2].color = f.Hsla.blue();
    const before = counted.allocations;
    var plain = try TextMeasure.init(layout, &input, null, base, px(12), px(16), 1, 0);
    defer plain.deinit();
    const after_plain = counted.allocations;
    var styled = try TextMeasure.init(layout, &input, &runs, base, px(12), px(16), 1, 0);
    defer styled.deinit();
    try t.expectEqual(after_plain - before, counted.allocations - after_plain);
    try t.expect(styled.runs_borrow_font and plain.runs_borrow_font);
    for (styled.runs, runs) |copy, source| {
        try t.expect(copy.eql(source));
        try t.expect(copy.font.family.ptr == styled.text_style.font_family.ptr);
        try t.expect(copy.font.features.items.ptr == styled.text_style.font_features.items.ptr);
        try t.expect(copy.font.fallbacks.?.families.ptr == styled.text_style.font_fallbacks.?.families.ptr);
    }
    runs[1].font.fallbacks = null;
    var mixed = try TextMeasure.init(layout, &input, &runs, base, px(12), px(16), 1, 0);
    defer mixed.deinit();
    try t.expect(!mixed.runs_borrow_font);
    try t.expect(mixed.runs[1].font.fallbacks == null);
    family[0] = 'x';
    fallback[0] = 'y';
    features[0].value = 1;
    try t.expectEqualStrings("Source", styled.runs[1].font.family);
    try t.expectEqualStrings("Emoji", styled.runs[1].font.fallbacks.?.families[0]);
    try t.expectEqual(false, styled.runs[1].font.features.isCaltEnabled().?);
    try t.expectEqualStrings("Source", mixed.runs[1].font.family);
}

fn exerciseHighlights(a: Allocator) !void {
    const t = std.testing;
    var layout = try TextLayout.init(a);
    defer layout.deinit();
    const input = SharedString.newStatic("aébc");
    var name = "Example".*;
    var fallback = "Symbols".*;
    const base = style.TextStyle{ .font_family = &name, .font_fallbacks = .fromFonts(&.{&fallback}), .text_overflow = .{ .truncate = "..." } };
    const spans = [_]style.HighlightSpan{
        .init(0, 0, f.Hsla.blue()),
        .init(1, 3, f.FontWeight.BOLD),
        .init(3, 4, f.FontStyle.italic),
    };
    var key = try TextMeasure.initSource(layout, &input, .{ .highlights = &spans }, base, px(12), px(16), 1, 0);
    defer key.deinit();
    name[0] = 'X';
    fallback[0] = 'X';
    try t.expect(key.runs_borrow_font);
    try t.expectEqual(5, key.runs.len);
    for (key.runs, [_]usize{ 0, 1, 2, 1, 1 }) |run, len| {
        try t.expectEqual(len, run.len);
        try t.expectEqualStrings("Example", run.font.family);
        try t.expectEqualStrings("Symbols", run.font.fallbacks.?.families[0]);
        try t.expect(run.font.family.ptr == key.text_style.font_family.ptr);
    }
    try t.expect(key.runs[0].color.eql(f.Hsla.blue()));
    try t.expect(key.runs[2].font.weight.eql(.BOLD));
    try t.expectEqual(f.FontStyle.italic, key.runs[3].font.style);
}

test "highlighted measurement owns its descriptor through allocation failures and UTF-8 gaps" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseHighlights, .{});
}

fn exerciseLabel(a: Allocator) !void {
    const t = std.testing;
    var layout = try TextLayout.initLabel(a);
    var held = true;
    defer if (held) layout.deinit();
    var family = "A temporary family".*;
    const input = SharedString.newStatic("Wi");
    const base = style.TextStyle{ .font_family = &family, .underline = .{} };
    {
        var first = try TextMeasure.init(layout, &input, null, base, px(12), px(17), 1, 0);
        defer first.deinit();
        try t.expect(first.inline_label);
        family[0] = 'B';
        var second = try TextMeasure.init(layout, &input, null, base, px(12), px(17), 1, 0);
        defer second.deinit();
        try t.expect(!second.inline_label);
        family[0] = 'C';
        try t.expectEqualStrings("A temporary family", first.text_style.font_family);
        try t.expectEqualStrings("A temporary family", first.runs[0].font.family);
        try t.expectEqualStrings("B temporary family", second.runs[0].font.family);
        try t.expect(first.runs[0].underline != null);
    }
    const cases = [_]style.TextStyle{
        .{ .font_family = "a font name with more than thirty two bytes" },
        .{ .text_overflow = .{ .truncate = "…" } },
        .{ .font_features = .disableLigatures() },
        .{ .font_fallbacks = .fromFonts(&.{"Emoji"}) },
    };
    for (cases) |s| {
        var key = try TextMeasure.init(layout, &input, null, s, px(12), px(17), 1, 0);
        defer key.deinit();
        try t.expect(!key.inline_label);
        try t.expect(key.text_style.eql(s));
    }
    // A cached key can outlive the element that initiated the request.
    var last = try TextMeasure.init(layout, &input, null, base, px(12), px(17), 1, 0);
    defer last.deinit();
    layout.deinit();
    held = false;
    try t.expect(last.inline_label);
    try t.expectEqualStrings("C temporary family", last.runs[0].font.family);
}

test "plain text snapshots stay independent across shared layouts and failed allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseLabel, .{});
}

test "deferred inherited runs match public snapshots across shaping, wrapping, truncation and reflow" {
    const t = std.testing;
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(t.allocator, &system);
    defer window.deinit();

    const input = SharedString.newStatic("e\u{301}通 hello world\nsecond line");
    for (0..6) |variant| {
        var family = "Mutable family".*;
        var fallback = "Fallback".*;
        var marker = "...".*;
        var base = style.TextStyle{
            .font_family = &family,
            .font_style = .italic,
            .font_weight = .BOLD,
            .color = f.Hsla.blue(),
            .underline = .{},
            .strikethrough = .{},
            .background_color = f.Hsla.black(),
        };
        switch (variant) {
            0 => {},
            1 => {
                base.font_fallbacks = .fromFonts(&.{&fallback});
                base.font_features = .disableLigatures();
            },
            2 => {
                base.text_overflow = .{ .truncate = &marker };
                base.white_space = .nowrap;
                base.line_clamp = 1;
            },
            3 => base.text_overflow = .{ .truncate_middle = &marker },
            4 => base.text_overflow = .{ .truncate_start = &marker },
            5 => base.line_clamp = 0,
            else => unreachable,
        }
        var reference = try TextLayout.initLabel(t.allocator);
        defer reference.deinit();
        var target = try TextLayout.initLabel(t.allocator);
        defer target.deinit();
        var eager = try TextMeasure.init(reference, &input, null, base, px(12), px(17), 1, 0);
        defer eager.deinit();
        var lazy = try TextMeasure.initForRequest(target, &input, .{ .runs = null }, &base, px(12), px(17), 1, 0, true);
        defer lazy.deinit();
        try t.expect(lazy.derived_run and lazy.runs.len == 0);
        try t.expect(!eager.derived_run and eager.runs.len == 1);
        family[0] = 'X';
        fallback[0] = 'X';
        marker[0] = 'X';
        try t.expect(lazy.sameRuns(&eager));
        try t.expect(eager.sameRuns(&lazy));
        try t.expect(lazy.text_style.eql(eager.text_style));
        try t.expectEqualStrings("Mutable family", lazy.text_style.font_family);
        if (lazy.text_style.font_fallbacks) |list| try t.expectEqualStrings("Fallback", list.families[0]);
        for ([_]f32{ 36, 300, 24 }) |width| {
            const space = lay.Constraints{ .width = .fromPixels(px(width)), .height = .max_content };
            const expected = try eager.measure(.{}, space, true, &window);
            const actual = try lazy.measure(.{}, space, true, &window);
            try t.expectEqual(expected, actual);
            try t.expectEqual(reference.len(), target.len());
            try t.expectEqual(reference.lines().len, target.lines().len);
            for (reference.lines(), target.lines()) |a, b| {
                try t.expectEqualStrings(a.text, b.text);
                try t.expectEqualSlices(ts.DecorationRun, a.decoration_runs, b.decoration_runs);
                try t.expectEqualSlices(l.WrapBoundary, a.layout.wrap_boundaries, b.layout.wrap_boundaries);
            }
        }
    }
}

test "retained label reuse distinguishes absent, empty, equivalent and changed runs" {
    const t = std.testing;
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(t.allocator, &system);
    defer window.deinit();
    const input = SharedString.newStatic("plain");
    const base = style.TextStyle{ .font_family = "UI", .underline = .{} };
    var previous = try TextLayout.initLabel(t.allocator);
    defer previous.deinit();
    var old = try TextMeasure.initForRequest(previous, &input, .{ .runs = null }, &base, px(12), px(17), 1, 0, true);
    defer old.deinit();
    const measured = try old.measure(.{}, lay.AvailableSpace.maxSize(), true, &window);
    try previous.prepaint(.{ .size = measured.size }, .left);
    for (0..7) |variant| {
        var next_layout = try TextLayout.initLabel(t.allocator);
        defer next_layout.deinit();
        var next_style = base;
        var explicit = [_]f.TextRun{base.toRun(input.asStr().len)};
        var runs: ?[]const f.TextRun = null;
        switch (variant) {
            0 => {},
            1 => runs = &.{},
            2 => runs = &explicit,
            3 => {
                explicit[0].color = f.Hsla.blue();
                runs = &explicit;
            },
            4 => next_style.underline = null,
            5 => next_style.line_clamp = 1,
            6 => next_style.font_family = "Other",
            else => unreachable,
        }
        var next = try TextMeasure.initForRequest(next_layout, &input, .{ .runs = runs }, &next_style, px(12), px(17), 1, 0, true);
        defer next.deinit();
        try t.expectEqual(runs == null, next.derived_run);
        const equal = variant == 0 or variant == 2;
        try t.expectEqual(equal, next.reuseMeasurement(&old));
        try t.expectEqual(equal, next_layout.isMeasured());
        try t.expect(!next_layout.isPlaced() and previous.isPlaced());
        if (equal) {
            try t.expectEqual(previous.state.measured, next_layout.state.measured);
            try t.expectEqual(measured, try next.measure(.{}, lay.AvailableSpace.maxSize(), true, &window));
        }
    }
}

test "custom text hosts still receive materialized runs on failed submissions" {
    const t = std.testing;
    const Host = struct {
        system: *ts.WindowTextSystem,
        pub fn textStyle(_: *@This()) style.TextStyle {
            return .{ .font_family = "Public" };
        }
        pub fn remSize(_: *@This()) Pixels {
            return px(16);
        }
        pub fn pixelSnap(_: *@This(), size: Pixels) Pixels {
            return size;
        }
        pub fn textSystem(self: *@This()) *ts.WindowTextSystem {
            return self.system;
        }
        pub fn scaleFactor(_: *@This()) f32 {
            return 1;
        }
        pub fn requestDefaultKeyedMeasure(_: *@This(), key: TextMeasure, _: anytype, _: anytype) !lay.LayoutId {
            try t.expect(!key.derived_run);
            try t.expectEqual(1, key.runs.len);
            try t.expectEqualStrings("Public", key.runs[0].font.family);
            return error.Refused;
        }
    };
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(t.allocator, &system);
    defer window.deinit();
    var host = Host{ .system = &window };
    var layout = try TextLayout.initLabel(t.allocator);
    defer layout.deinit();
    const input = SharedString.newStatic("measure");
    try t.expectError(error.Refused, layout.request(&input, null, &host));
    var snapshot = try layout.measurement(&input, null, &host);
    defer snapshot.deinit();
    try t.expect(snapshot.inline_label and !snapshot.derived_run);
    try t.expectEqual(input.asStr().len, snapshot.runs[0].len);
}

test "one allocation holds the layout and a plain label snapshot" {
    const t = std.testing;
    var counted = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    var layout = try TextLayout.initLabel(counted.allocator());
    defer layout.deinit();
    const input = SharedString.newStatic("One run");
    var key = try TextMeasure.init(layout, &input, null, .{}, px(12), px(17), 1, 0);
    defer key.deinit();
    try t.expectEqual(1, counted.allocations);
    try t.expectEqual(input.asStr().len, key.runs[0].len);
}

fn exerciseLabelPool(a: Allocator) !void {
    const t = std.testing;
    var pool: LabelPool = .{};
    defer pool.deinit();
    const input = SharedString.newStatic("Retained");
    var retained = blk: {
        var original = try pool.acquire(a);
        defer original.deinit();
        break :blk try TextMeasure.init(original, &input, null, .{ .font_family = "Original" }, px(12), px(17), 1, 0);
    };
    defer retained.deinit();

    const previous = blk: {
        var view = try pool.acquire(a);
        defer view.deinit();
        try t.expect(view.state != retained.element_state.state);
        view.state.placement = .{ .bounds = .{}, .alignment = .left };
        break :blk @intFromPtr(view.state);
    };
    var second = try pool.acquire(a);
    defer second.deinit();
    try t.expectEqual(previous, @intFromPtr(second.state));
    try t.expect(!second.isPlaced() and !second.isMeasured());
    var extra = try pool.acquire(a);
    extra.deinit();
    pool.deinit();
    try t.expectEqualStrings("Original", retained.runs[0].font.family);
    try t.expectEqualStrings("Retained", retained.text.asStr());
    var after = second.clone();
    after.deinit();
}

test "window label pool never recycles a retained key and supports outstanding handles at shutdown" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseLabelPool, .{});
}

test "window label pool holds only one spare during steady-state key replacement" {
    const t = std.testing;
    var counted = t.FailingAllocator.init(t.allocator, .{ .fail_index = 3 });
    const a = counted.allocator();
    var pool: LabelPool = .{};
    defer pool.deinit();
    var old = try pool.acquire(a);
    defer old.deinit();
    for (0..1000) |_| {
        const next = try pool.acquire(a);
        try t.expect(old.state != next.state);
        old.deinit();
        old = next;
    }
    try t.expectEqual(3, counted.allocations);
}

test "highlighted content can change layout slots without allocating, aliasing placement or overwriting a final width" {
    const t = std.testing;
    var counted = t.FailingAllocator.init(t.allocator, .{});
    const a = counted.allocator();
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    var alive = true;
    defer if (alive) window.deinit();
    const input = SharedString.newStatic("Several words that wrap in a narrow parent");
    const spans = [_]style.HighlightSpan{ .init(0, 7, f.Hsla.blue()), .init(8, 13, f.FontWeight.BOLD) };
    var first = try TextLayout.init(a);
    defer first.deinit();
    var second = try TextLayout.init(a);
    defer second.deinit();
    var old = try TextMeasure.initHighlights(first, &input, &spans, .{}, px(10), px(16), 1, &window);
    defer old.deinit();
    const wide = lay.AvailableSpace.maxSize();
    const narrow = lay.Constraints{ .width = .fromPixels(px(60)), .height = .max_content };
    const natural = try old.measure(.{}, wide, true, &window);
    const placed = Bounds.init(.init(px(3), px(17)), natural.size);
    try first.prepaint(placed, .left);
    window.finishFrame();
    window.finishFrame();
    try t.expectEqual(0, window.lastFrameWrappedLineCount());

    counted.fail_index = counted.alloc_index;
    var next = try TextMeasure.initHighlights(second, &input, &spans, .{}, px(10), px(16), 1, &window);
    defer next.deinit();
    try t.expect(old.highlight_key != null and old.highlight_key == next.highlight_key);
    try t.expect(!second.isMeasured());
    try t.expectEqual(natural, try next.measure(.{}, wide, true, &window));
    try t.expect(first.state.measured == second.state.measured);
    try t.expect(!second.isPlaced() and !counted.has_induced_failure);
    counted.fail_index = std.math.maxInt(usize);
    const wrapped = try next.measure(.{}, narrow, true, &window);
    try t.expect(wrapped.size.height.value > natural.size.height.value);
    try t.expect(first.state.measured != second.state.measured);
    try t.expectEqual(wrapped, try old.measure(.{}, narrow, false, &window));
    try t.expectEqual(placed, first.bounds().?);
    try t.expectEqual(natural.size, first.lines()[0].layout.size(px(16)));
    try t.expectEqual(wrapped.size, second.lines()[0].layout.size(px(16)));
    window.deinit();
    alive = false;
    try t.expect(old.highlight_key.?.index == null);
    try t.expectEqualStrings(input.asStr(), first.lines()[0].text);
    try t.expect(next.runs[0].color.eql(f.Hsla.blue()));
}

test "highlighted snapshots match cold resolution through descriptor, span, generation and constraint changes" {
    const t = std.testing;
    const a = t.allocator;
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const input = SharedString.newStatic("aébc def ghi jkl");
    const spans = [_]style.HighlightSpan{ .init(1, 3, f.Hsla.blue()), .init(5, 5, f.FontStyle.italic) };
    for (0..18) |change| {
        var first = try TextLayout.init(a);
        defer first.deinit();
        var old = try TextMeasure.initHighlights(first, &input, &spans, .{}, px(10), px(16), 1, &window);
        defer old.deinit();
        _ = try old.measure(.{}, lay.AvailableSpace.maxSize(), true, &window);

        var base = style.TextStyle{};
        var edited = spans;
        var size = px(10);
        var height = px(16);
        var scale: f32 = 1;
        switch (change) {
            0 => edited[0].start = 0,
            1 => edited[0].end = 4,
            2 => edited[0].style.color = null,
            3 => edited[0].style.font_weight = .BOLD,
            4 => edited[0].style.font_style = .italic,
            5 => edited[0].style.underline = .{},
            6 => edited[0].style.background_color = f.Hsla.blue(),
            7 => edited[0].style.fade_out = 0.25,
            8 => edited[0].style.strikethrough = .{},
            9 => base.font_fallbacks = .fromFonts(&.{"Emoji"}),
            10 => base.font_features = .disableLigatures(),
            11 => base.text_overflow = .{ .truncate = "..." },
            12 => base.white_space = .nowrap,
            13 => base.line_clamp = 1,
            14 => size = px(12),
            15 => height = px(20),
            16 => scale = 2,
            else => try system.addFonts(&.{"new font data"}),
        }
        var second = try TextLayout.init(a);
        defer second.deinit();
        var next = try TextMeasure.initHighlights(second, &input, &edited, base, size, height, scale, &window);
        defer next.deinit();
        try t.expect(old.highlight_key != next.highlight_key);
        try t.expect(old.highlight_key.?.index == null);
        try t.expectEqualStrings(input.asStr(), first.lines()[0].text);
        var cold_layout = try TextLayout.init(a);
        defer cold_layout.deinit();
        var cold = try TextMeasure.initSource(cold_layout, &input, .{ .highlights = &edited }, base, size, height, scale, system.fontGeneration());
        defer cold.deinit();
        try t.expectEqual(cold.runs.len, next.runs.len);
        for (cold.runs, next.runs) |*expected, *actual| try t.expect(expected.eql(actual.*));
        const width = lay.Constraints{ .width = .fromPixels(px(32)), .height = .max_content };
        try t.expectEqual(try cold.measure(.{}, width, true, &window), try next.measure(.{}, width, true, &window));
        const expected = try cold_layout.wrappedText(a);
        defer a.free(expected);
        const actual = try second.wrappedText(a);
        defer a.free(actual);
        try t.expectEqualStrings(expected, actual);
        try t.expectEqualDeep(cold_layout.lines()[0].decoration_runs, second.lines()[0].decoration_runs);
    }
}

fn exerciseHighlightReplacement(a: Allocator) !void {
    const t = std.testing;
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    const input = SharedString.newStatic("aébc");
    const spans = [_]style.HighlightSpan{.init(1, 3, f.FontWeight.BOLD)};
    var layout = try TextLayout.init(a);
    defer layout.deinit();
    var retained = try TextMeasure.initHighlights(layout, &input, &spans, .{}, px(12), px(16), 1, &window);
    defer retained.deinit();
    var family = "Emoji".*;
    var marker = "...".*;
    var edited = spans;
    edited[0].style.underline = .{};
    const next = style.TextStyle{ .font_fallbacks = .fromFonts(&.{&family}), .text_overflow = .{ .truncate = &marker } };
    var replacement = TextMeasure.initHighlights(layout, &input, &edited, next, px(12), px(16), 1, &window) catch |err| {
        var retry = try TextMeasure.initHighlights(layout, &input, &spans, .{}, px(12), px(16), 1, &window);
        defer retry.deinit();
        try t.expect(retained.highlight_key == retry.highlight_key);
        return err;
    };
    defer replacement.deinit();
    family[0] = 'X';
    marker[0] = 'X';
    edited[0].style.underline = null;
    try t.expectEqualStrings("Emoji", replacement.text_style.font_fallbacks.?.families[0]);
    try t.expectEqualStrings("...", replacement.text_style.text_overflow.?.truncate);
    try t.expect(replacement.highlight_key.?.spans[0].style.underline != null);
    try t.expect(retained.highlight_key.?.index == null);
    try t.expect(retained.runs[1].font.weight.eql(.BOLD));
}

test "highlighted entry replacement is atomic under allocation failure and owns all copied inputs" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseHighlightReplacement, .{});
}

test "highlight collisions, invalid UTF-8 boundaries and transient backend failures never supply another line" {
    const t = std.testing;
    const a = t.allocator;
    const Backend = struct {
        fn fail(_: *anyopaque, _: Allocator, _: []const u8, _: Pixels, _: []const l.FontRun) anyerror!l.LineLayout {
            return error.ShapeFailed;
        }
    };
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&backend));
    defer system.deinit();
    const original = system.backend.vtable;
    var faulty = original.*;
    faulty.layoutLine = Backend.fail;
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    var first = try TextLayout.init(a);
    defer first.deinit();
    var second = try TextLayout.init(a);
    defer second.deinit();
    const input = SharedString.newStatic("aébc");
    const spans = [_]style.HighlightSpan{.init(1, 3, f.Hsla.blue())};
    var old = try TextMeasure.initHighlights(first, &input, &spans, .{}, px(10), px(16), 1, &window);
    defer old.deinit();
    const invalid = [_]style.HighlightSpan{.init(1, 2, f.Hsla.blue())};
    try t.expectError(error.InvalidTextRange, TextMeasure.initHighlights(second, &input, &invalid, .{}, px(10), px(16), 1, &window));
    system.backend.vtable = &faulty;
    _ = try old.measure(.{}, lay.AvailableSpace.maxSize(), true, &window);
    try t.expect(first.lines().len == 0 and old.highlight_key.?.measured == null);
    system.backend.vtable = original;
    var retry = try TextMeasure.initHighlights(second, &input, &spans, .{}, px(10), px(16), 1, &window);
    defer retry.deinit();
    try t.expect(old.highlight_key == retry.highlight_key);
    _ = try retry.measure(.{}, lay.AvailableSpace.maxSize(), true, &window);
    try t.expectEqualStrings(input.asStr(), second.lines()[0].text);
    var buf: [16]u8 = undefined;
    for (0..16384) |n| {
        const bytes = try std.fmt.bufPrint(&buf, "abc{d}", .{n});
        var candidate = try SharedString.init(a, bytes);
        defer candidate.deinit();
        if (HighlightIndex.slot(&input) != HighlightIndex.slot(&candidate)) continue;
        var changed = try TextMeasure.initHighlights(first, &candidate, &spans, .{}, px(10), px(16), 1, &window);
        defer changed.deinit();
        try t.expect(changed.highlight_key != retry.highlight_key);
        try t.expect(retry.highlight_key.?.index == null);
        _ = try changed.measure(.{}, lay.AvailableSpace.maxSize(), true, &window);
        try t.expectEqualStrings(bytes, first.lines()[0].text);
        try t.expectEqualStrings(input.asStr(), second.lines()[0].text);
        return;
    }
    return error.NoCollisionFound;
}

fn exerciseSubmissionOverlap(a: Allocator) !void {
    const t = std.testing;
    var layout = try TextLayout.initLabel(a);
    defer layout.deinit();
    var text = try SharedString.init(a, "Long enough to own shared text across every failure");
    defer text.deinit();
    var family = "Original".*;
    const base = style.TextStyle{ .font_family = &family };
    const Key = struct {
        fn build(target: TextLayout, input: *const SharedString, inherited: *const style.TextStyle) !Submission {
            return Submission.take(try TextMeasure.initForRequest(target, input, .{ .runs = null }, inherited, px(12), px(18), 1, 0, true));
        }
    };
    var first = try Key.build(layout, &text, &base);
    var first_live = true;
    defer if (first_live) first.deinit();
    try t.expect(first.key == &layout.state.slot.submitted);
    family[0] = 'A';
    var second = try Key.build(layout, &text, &base);
    defer second.deinit();
    try t.expect(first.key != second.key);
    try t.expectEqualStrings("Original", first.key.text_style.font_family);
    first.deinit();
    first_live = false;
    try t.expect(!layout.state.has_submission);

    // An engine request while a public run is borrowed must leave the
    // latter intact. Both overlapping submissions outlive the first key.
    family[0] = 'B';
    var public = try TextMeasure.init(layout, &text, null, base, px(12), px(18), 1, 0);
    defer public.deinit();
    try t.expect(public.inline_label);
    family[0] = 'C';
    var third = try Key.build(layout, &text, &base);
    defer third.deinit();
    try t.expect(!layout.state.has_submission);
    try t.expectEqualStrings("Ariginal", second.key.text_style.font_family);
    try t.expectEqualStrings("Briginal", public.runs[0].font.family);
    try t.expectEqualStrings("Criginal", third.key.text_style.font_family);
}

test "text submissions preserve overlapping snapshots and public run borrows through allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseSubmissionOverlap, .{});
}

test "text submission retains a pooled label without a second key allocation" {
    const t = std.testing;
    var counted = t.FailingAllocator.init(t.allocator, .{ .fail_index = 2 });
    var pool: LabelPool = .{};
    defer pool.deinit();
    var layout = try pool.acquire(counted.allocator());
    var owned = true;
    defer if (owned) layout.deinit();
    const input = SharedString.newStatic("Label");
    var submitted = try Submission.take(try TextMeasure.initForRequest(layout, &input, .{ .runs = null }, &.{}, px(12), px(18), 1, 0, true));
    defer submitted.deinit();
    layout.deinit();
    owned = false;
    pool.deinit();
    try t.expectEqual(2, counted.allocations);
    try t.expectEqual(@sizeOf(usize), @sizeOf(Submission));
    try t.expectEqualStrings("Label", submitted.key.text.asStr());
    try t.expect(submitted.key.inline_label and submitted.key.derived_run);
}

test "text submissions reuse measured lines across plain, highlighted and explicit runs with separate placements" {
    const t = std.testing;
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var window = ts.WindowTextSystem.init(t.allocator, &system);
    defer window.deinit();
    const cb = Submission.EngineCallback{ .system = &window };
    const input = SharedString.newStatic("Combining e\u{301} and 通");
    const base = style.TextStyle{ .font_family = "UI", .underline = .{} };
    const epoch = window.fontGeneration();
    var plain = try TextLayout.initLabel(t.allocator);
    defer plain.deinit();
    var styled = try TextLayout.init(t.allocator);
    defer styled.deinit();
    var explicit = try TextLayout.init(t.allocator);
    defer explicit.deinit();
    var first = try Submission.take(try TextMeasure.initForRequest(plain, &input, .{ .runs = null }, &base, px(12), px(18), 1, epoch, true));
    defer first.deinit();
    const size = try cb.measure(&first, .{}, lay.AvailableSpace.maxSize(), true, {});
    try plain.prepaint(.{ .size = size.size }, .left);
    var second = try Submission.take(try TextMeasure.initHighlights(styled, &input, &.{}, base, px(12), px(18), 1, &window));
    defer second.deinit();
    try t.expect(second.key.highlight_key != null);
    try t.expect(Submission.reuse(&second, &first));
    try t.expect(plain.isPlaced() and !styled.isPlaced());
    try t.expect(plain.state.measured == styled.state.measured);
    const runs = [_]f.TextRun{base.toRun(input.asStr().len)};
    var third = try Submission.take(try TextMeasure.init(explicit, &input, &runs, base, px(12), px(18), 1, epoch));
    defer third.deinit();
    try t.expect(Submission.reuse(&third, &second));
    const narrow = lay.Constraints{ .width = .fromPixels(px(20)), .height = .max_content };
    _ = try cb.measure(&third, .{}, narrow, true, {});
    try t.expect(explicit.state.measured != plain.state.measured);
    try t.expectEqual(size.size, plain.bounds().?.size);
    try t.expectEqual(size, try cb.measure(&second, .{}, lay.AvailableSpace.maxSize(), true, {}));
}

test "single-line measurements retain one allocation, probe without allocating and unwind failed replacement" {
    const t = std.testing;
    var backend = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&backend));
    defer system.deinit();
    var counted = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    const a = counted.allocator();
    var window = ts.WindowTextSystem.init(a, &system);
    defer window.deinit();
    var layout = try TextLayout.initLabel(t.allocator);
    defer layout.deinit();
    const text = SharedString.newStatic("Combining e\u{301} and repeated words");
    const base = style.TextStyle{ .font_family = "UI", .color = f.Hsla.blue() };
    var key = try TextMeasure.init(layout, &text, null, base, px(10), px(16), 1, window.fontGeneration());
    defer key.deinit();
    const wide = lay.AvailableSpace.maxSize();
    const narrow = lay.Constraints{ .width = .fromPixels(px(24)), .height = .max_content };
    // Prime both widths and reserve frame history independently of the
    // result allocation. Public shapeText still returns an owned slice.
    const start = window.layoutIndex();
    for (0..6) |i| {
        const width = if (i % 2 == 0) null else px(24);
        const lines = try window.shapeText(text.asStr(), px(10), key.runs, width, null);
        ts.WrappedLine.deinitMany(a, lines);
    }
    window.truncateLayouts(start);
    const before = counted.allocations;
    const natural = try key.measure(.{}, wide, true, &window);
    try t.expectEqual(1, counted.allocations - before);
    try t.expect(layout.state.measured.?.embedded);
    try layout.prepaint(.{ .size = natural.size }, .left);
    const old_lines = layout.lines();
    const old_style = old_lines[0].shared_style.?;
    const refs = old_style.refs.load(.acquire);
    counted.fail_index = counted.alloc_index;
    const probe = try key.measure(.{}, narrow, false, &window);
    try t.expect(probe.size.height.value > natural.size.height.value);
    try t.expect(!counted.has_induced_failure);
    try t.expectEqual(refs, old_style.refs.load(.acquire));
    try t.expectError(error.OutOfMemory, key.measure(.{}, narrow, true, &window));
    try t.expectEqual(refs, old_style.refs.load(.acquire));
    try t.expectEqual(old_lines.ptr, layout.lines().ptr);
    try t.expectEqual(natural.size, layout.bounds().?.size);
    counted.fail_index = std.math.maxInt(usize);
    try t.expectEqual(probe, try key.measure(.{}, narrow, true, &window));
    try t.expect(!layout.isPlaced());
    try t.expectEqual(1, layout.lines().len);
    try t.expect(layout.lines()[0].layout.rowCount() > 1);
    try t.expectEqualStrings(text.asStr(), layout.lines()[0].text);
}
