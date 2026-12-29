//! Compute a candidate tree and a set of drawable rows. Intrinsic sizing
//! can discard both without disturbing a pending scroll. Prepaint commits
//! only the successful pass.
const std = @import("std");
const Allocator = std.mem.Allocator;
const e = @import("../element.zig");
const App = @import("../app.zig").App;
const g = @import("../geometry.zig");
const lay = @import("../layout.zig");
const styles = @import("../style.zig");
const cb = @import("../div/callback.zig");
const m = @import("state.zig");
const P = g.Pixels;
const px = g.px;
const Size = g.Size(P);
const Padding = g.Edges(P);
const Bounds = g.Bounds(P);
const Point = g.Point(P);

/// A pure measurement key shared by both list kinds. Distinguish an
/// intrinsic measurement from the final width-constrained pass.
pub const Intrinsic = struct {
    width: P,
    height: P,
    count: usize = 1,

    fn reuse(self: *Intrinsic, previous: *Intrinsic) bool {
        return self.width.eql(previous.width) and self.height.eql(previous.height) and self.count == previous.count;
    }
    const Measure = struct {
        pub fn measure(_: *const Measure, key: *const Intrinsic, known: lay.KnownDimensions, available: lay.Constraints, _: bool, _: anytype) lay.LeafMeasurement {
            const desired: f32 = @floatCast(@as(f64, key.height.value) * @as(f64, @floatFromInt(key.count)));
            const width = known.width orelse switch (available.width) {
                .definite => |w| w,
                else => key.width,
            };
            const height = switch (available.height) {
                .definite => |h| px(@min(h.value, desired)),
                else => px(desired),
            };
            return .{ .size = .init(width, height) };
        }
    };
    pub fn request(self: Intrinsic, style: styles.Style, window: anytype) !lay.LayoutId {
        return window.requestKeyedMeasure(style, self, reuse, Measure{});
    }
};

pub fn Renderer(comptime W: type) type {
    return cb.Callback(struct { usize, *W, *App }, e.Elements(W).AnyElement);
}
pub fn Layout(comptime W: type) type {
    return struct {
        const Self = @This();
        const Entry = struct { index: usize, element: e.Elements(W).AnyElement, size: Size };
        allocator: Allocator,
        scroll_top: m.ListOffset,
        items: std.ArrayList(Entry) = .empty,

        pub fn deinit(self: *Self) void {
            self.retain(0);
            self.items.deinit(self.allocator);
            self.* = undefined;
        }
        fn retain(self: *Self, count: usize) void {
            for (self.items.items[count..]) |*entry| entry.element.deinit();
            self.items.shrinkRetainingCapacity(count);
        }
    };
}

/// Backfill is collected in descending index order after the forward pass.
/// Restore row order once, without repeated inserts at the front of a vector.
fn restoreOrder(comptime T: type, rows: []T, forward_len: usize) void {
    if (forward_len == rows.len) return;
    std.mem.reverse(T, rows[0..forward_len]);
    std.mem.reverse(T, rows);
}

pub fn Pass(comptime W: type) type {
    const State = m.ListState(W);
    const Draw = Layout(W);
    return struct {
        const Self = @This();
        state: State,
        render: Renderer(W),
        window: *W,
        cx: *App,
        width: ?P,
        height: P,
        padding: Padding,

        const Response = struct {
            max_width: P,
            items: m.Tree,
            anchor: ?m.Anchor,
            follow: m.Follow,
            layout: Draw,

            pub fn deinit(self: *@This()) void {
                self.items.deinit();
                self.layout.deinit();
            }
        };
        fn create(self: Self, index: usize) !Draw.Entry {
            var element = try self.render.call(.{ index, self.window, self.cx });
            errdefer element.deinit();
            const size = try element.layoutAsRoot(.init(if (self.width) |w| .fromPixels(w) else .max_content, .min_content), self.window, self.cx);
            return .{ .index = index, .element = element, .size = size };
        }
        fn sizeOf(self: Self, index: usize, row: *const m.Row) !Size {
            if (row.size()) |size| return size;
            var entry = try self.create(index);
            defer entry.element.deinit();
            return entry.size;
        }
        fn appendVisible(self: Self, layout: *Draw, index: usize) !Size {
            try layout.items.ensureUnusedCapacity(layout.allocator, 1);
            const entry = try self.create(index);
            layout.items.appendAssumeCapacity(entry);
            return entry.size;
        }
        fn measureAll(self: Self) !void {
            const s = self.state.inner;
            if (s.measuring != .measure or s.measuring.measure) return;
            // Feed the bulk tree builder directly. It borrows each temporary
            // row until next(), so no second full-size row array is needed.
            const Measuring = struct {
                pass: Self,
                iter: m.Tree.Iter,
                index: usize = 0,
                ready: bool = true,
                failure: ?anyerror = null,

                pub fn next(it: *@This()) ?m.Row {
                    const row = it.iter.next() orelse return null;
                    return it.measure(row) catch |err| {
                        it.failure = err;
                        return null;
                    };
                }
                fn measure(it: *@This(), row: *const m.Row) !m.Row {
                    const size = try it.pass.sizeOf(it.index, row);
                    const ready = try it.pass.state.isReady(it.index, it.pass.cx);
                    it.ready = it.ready and ready;
                    it.index += 1;
                    return row.withMeasurement(size, ready);
                }
            };
            var all = Measuring{ .pass = self, .iter = s.items.iter() };
            var result = try m.Tree.fromIter(s.allocator, &all, {});
            errdefer result.deinit();
            if (all.failure) |err| return err;
            self.state.install(result);
            s.measuring = .{ .measure = all.ready };
        }
        fn hasFocus(summary: *const m.Summary) bool {
            return summary.has_focus_handles;
        }
        pub fn run(self: Self) !Response {
            const s = self.state.inner;
            var anchor = s.anchor;
            var follow = s.follow;
            var measured: std.ArrayList(m.Row) = .empty;
            defer measured.deinit(s.allocator);
            var layout = Draw{ .allocator = s.allocator, .scroll_top = self.state.logicalScrollTop() };
            errdefer layout.deinit();
            const top = &layout.scroll_top;
            const count = self.state.itemCount();
            if (follow == .following or (anchor != null and anchor.?.pending_end)) {
                top.* = .{ .item_ix = count };
                anchor = .{ .position = top.* };
            }
            const preserve = top.item_ix < count;
            const height = self.height.value;
            var rendered = self.padding.top.value;
            var reveal: f32 = 0;
            var max_width: f32 = 0;
            var focused = false;
            var provisional = false;

            var cursor = s.items.cursor(m.Summary, {});
            _ = cursor.seek(m.Count{ .index = top.item_ix }, .right);
            while (cursor.item()) |row| : (cursor.next()) {
                const visible = rendered + reveal - top.offset_in_item.value;
                if (visible >= height + s.overdraw.value) break;
                const index = cursor.start().count;
                const cached = visible >= height and row.measured;
                const size = if (visible < height) try self.appendVisible(&layout, index) else try self.sizeOf(index, row);
                const ready = try self.state.isReady(index, self.cx);
                if (index == top.item_ix and !cached and ready) {
                    if (anchor) |*a| {
                        if (a.pending) |pending| {
                            if (self.width != null or pending != .reveal) {
                                a.pending = null;
                                top.offset_in_item = px(switch (pending) {
                                    .absolute => |requested| @min(requested.value, size.height.value),
                                    .proportional => |ratio| size.height.value * ratio,
                                    .reveal => |space| blk: {
                                        const offset = m.revealOffset(size.height.value, height, self.padding);
                                        reveal = @min(@max(-offset, 0), space.value);
                                        break :blk @max(offset, 0);
                                    },
                                });
                                a.position = top.*;
                            }
                        }
                    }
                }
                if (visible < height and row.containsFocused(self.window)) focused = true;
                rendered += size.height.value;
                max_width = @max(max_width, size.width.value);
                provisional = provisional or !ready;
                try measured.append(s.allocator, row.withMeasurement(size, ready));
                if (!ready and visible >= height) break;
            }
            rendered += self.padding.bottom.value;
            const forward_count = layout.items.items.len;
            const forward_measurements = measured.items.len;
            const reached_end = top.item_ix + forward_count == count;
            const at_bottom = reached_end and rendered + reveal - top.offset_in_item.value <= height + 1;

            _ = cursor.seek(m.Count{ .index = top.item_ix }, .right);
            var backfill = height - rendered;
            if (reveal > 0) backfill = @max(backfill, reveal);
            if (!provisional and backfill > -top.offset_in_item.value) {
                const forward_focused = focused;
                while (backfill > 0) {
                    cursor.prev();
                    const row = cursor.item() orelse break;
                    const index = cursor.start().count;
                    const size = try self.appendVisible(&layout, index);
                    const ready = try self.state.isReady(index, self.cx);
                    provisional = provisional or !ready;
                    backfill -= size.height.value;
                    try measured.append(s.allocator, row.withMeasurement(size, ready));
                    if (row.containsFocused(self.window)) focused = true;
                    if (preserve and provisional) break;
                }
                if (preserve and provisional) {
                    layout.retain(forward_count);
                    focused = forward_focused;
                } else {
                    restoreOrder(Draw.Entry, layout.items.items, forward_count);
                    top.* = .{ .item_ix = cursor.start().count, .offset_in_item = px(-backfill) };
                    if (s.alignment == .bottom and reached_end) {
                        anchor = null;
                    } else {
                        top.offset_in_item = px(@max(0, top.offset_in_item.value));
                        anchor = .{ .position = top.* };
                    }
                }
            }
            if (anchor) |*a| {
                a.provisional = preserve and provisional;
                a.pending_end = !preserve and provisional;
            }

            // Leading overdraw only needs measurements. Stop on an unstable
            // row so repeated frames cannot chase an unbounded unknown prefix.
            if (!provisional) {
                var leading = top.offset_in_item.value;
                while (leading < s.overdraw.value) {
                    cursor.prev();
                    const row = cursor.item() orelse break;
                    const index = cursor.start().count;
                    const size = try self.sizeOf(index, row);
                    leading += size.height.value;
                    const ready = try self.state.isReady(index, self.cx);
                    try measured.append(s.allocator, row.withMeasurement(size, ready));
                    if (!ready) break;
                }
            }
            restoreOrder(m.Row, measured.items, forward_measurements);
            if ((!preserve or (!provisional and at_bottom)) and follow == .paused) follow = .following;
            const first = cursor.start().count;
            var items = if (measured.items.len == 0) s.items.clone() else try m.replace(&s.items, .{ .start = first, .end = first + measured.items.len }, measured.items);
            errdefer items.deinit();

            if (!focused and items.summary().has_focus_handles) {
                var filtered = items.filter(m.Summary, {}, hasFocus);
                filtered.next();
                while (filtered.item()) |row| : (filtered.next()) {
                    if (row.containsFocused(self.window)) {
                        _ = try self.appendVisible(&layout, filtered.start().count);
                        break;
                    }
                }
            }
            return .{ .items = items, .max_width = px(max_width), .anchor = anchor, .follow = follow, .layout = layout };
        }

        /// Compute an offset in the candidate tree. A requested top can be
        /// above the row that issued it, so walk back until the offset is
        /// nonnegative or the beginning of the list is reached.
        fn scrollRequest(self: Self, items: *const m.Tree, rect: Bounds, request: Bounds, index: usize, origin: Point) !?m.ListOffset {
            var offset: f32 = if (request.top().value < rect.top().value)
                request.top().value - origin.y.value
            else if (request.bottom().value > rect.bottom().value)
                (request.bottom().value - origin.y.value) - (rect.size.height.value - self.padding.top.value - self.padding.bottom.value)
            else
                return null;
            var cursor = items.cursor(m.Summary, {});
            _ = cursor.seek(m.Count{ .index = index }, .right);
            while (offset < 0) {
                cursor.prev();
                const previous = cursor.item() orelse break;
                const size = try self.sizeOf(cursor.start().count, previous);
                offset += size.height.value;
            }
            return .{ .item_ix = cursor.start().count, .offset_in_item = px(@max(0, offset)) };
        }
        fn place(self: Self, response: *Response, bounds: Bounds, autoscroll: bool) !?m.ListOffset {
            const w = self.window;
            _ = w.takeAutoscroll();
            if (bounds.size.height.value <= self.padding.along(.vertical).value) {
                response.layout.retain(0);
                return null;
            }
            var origin = bounds.origin.add(.init(self.padding.left, self.padding.top));
            origin.y.value -= response.layout.scroll_top.offset_in_item.value;
            for (response.layout.items.items) |*item| {
                {
                    try w.pushContentMask(.{ .bounds = bounds });
                    defer w.popContentMask();
                    var found = try item.element.prepaintAt(origin, w, self.cx);
                    if (found) |*focus| focus.deinit();
                }
                if (w.takeAutoscroll()) |request| {
                    if (autoscroll) {
                        if (try self.scrollRequest(&response.items, bounds, request, item.index, origin)) |next| return next;
                    }
                }
                origin.y.value += item.size.height.value;
            }
            return null;
        }
        const Prepared = union(enum) { jump: m.ListOffset, done: Draw };
        pub fn prepaint(self: Self, bounds: Bounds, autoscroll: bool) !Prepared {
            self.state.beginLayout();
            defer self.state.endLayout();
            const w = self.window;
            const checkpoint = try w.prepaintIndex();
            var open = true;
            errdefer if (open) w.truncatePrepaint(checkpoint) catch |err| w.interactions.report(err);
            try self.measureAll();
            var candidate = try self.run();
            errdefer candidate.deinit();
            if (try self.place(&candidate, bounds, autoscroll)) |jump| {
                open = false;
                try w.truncatePrepaint(checkpoint);
                self.state.inner.anchor = candidate.anchor;
                candidate.deinit();
                return .{ .jump = jump };
            }
            w.commitPrepaint(checkpoint);
            self.state.install(candidate.items);
            self.state.inner.anchor = candidate.anchor;
            self.state.inner.follow = candidate.follow;
            return .{ .done = candidate.layout };
        }
    };
}
