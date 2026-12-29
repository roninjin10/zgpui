//! Zig rewrite of crates/gpui/examples/data_table.rs from zed-industries/gpui
//! at 8033604e6b36, under Apache-2.0. A virtual table of simulated quotes with
//! a canvas-backed scrollbar. No market data or external service is used.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Allocator = std.mem.Allocator;
const Point = gpui.Point(gpui.Pixels);
const Bounds = gpui.Bounds(gpui.Pixels);
const px = gpui.px;
const rgb = gpui.rgb;
const total_items = 10_000;
const thumb_width = 8;
const thumb_height = 100;
const fixture_seed = 0x8033604e6b36262f;

fn between(rng: std.Random, min: f64, max: f64) f64 {
    return min + rng.float(f64) * (max - min);
}

fn letter(rng: std.Random) u8 {
    return rng.intRangeAtMost(u8, 'A', 'Z');
}

/// Immutable after generation. The table owns one allocation for all quotes.
/// A row borrows its quote and transfers cloned string handles to the frame.
pub const Quote = struct {
    name: gpui.SharedString,
    symbol: gpui.SharedString,
    last_done: f64,
    prev_close: f64,
    open: f64,
    high: f64,
    low: f64,
    timestamp: std.Io.Duration,
    volume: i64,
    turnover: f64,
    ttm: f64,
    market_cap: f64,
    float_cap: f64,
    shares: f64,
    pb: f64,
    pe: f64,
    eps: f64,
    dividend: f64,
    dividend_yield: f64,
    dividend_per_share: f64,
    dividend_date: gpui.SharedString,
    dividend_payment: f64,

    /// Use the same half-open intervals and derived values as the Rust demo.
    pub fn random(a: Allocator, rng: std.Random) !Quote {
        const prev = between(rng, 100, 200);
        const last = prev + between(rng, -5, 5);
        const open = prev + between(rng, -3, 3);
        const high = @max(prev + between(rng, 0, 10), open);
        const low = @min(prev - between(rng, 0, 10), open);
        const timestamp = std.Io.Duration.fromSeconds(rng.uintLessThan(u32, 86400));
        const volume = rng.intRangeLessThan(i64, 1_000_000, 100_000_000);
        var buf: [48]u8 = undefined;
        const ticker = if (rng.boolean())
            try std.fmt.bufPrint(&buf, "{d}.{d}.{c}", .{ rng.intRangeLessThan(u16, 100, 1000), rng.uintLessThan(u8, 10), letter(rng) })
        else
            try std.fmt.bufPrint(&buf, "{c}{c}.{c}", .{ letter(rng), letter(rng), letter(rng) });
        var symbol = try gpui.SharedString.init(a, ticker);
        errdefer symbol.deinit();
        var name = try gpui.SharedString.init(a, try std.fmt.bufPrint(&buf, "{s} {d} - #{d}", .{
            symbol.asStr(), rng.intRangeLessThan(u8, 1, 100), rng.intRangeLessThan(u32, 10000, 100000),
        }));
        errdefer name.deinit();
        const ttm = between(rng, 0, 10);
        const cap = between(rng, 1_000_000, 10_000_000);
        const float_cap = cap + between(rng, 1000, 10000);
        const shares = between(rng, 100, 1000);
        const dividend = between(rng, 0, 10);
        const dividend_yield = between(rng, 0, 10);
        const dividend_per_share = between(rng, 0, 10);
        const date = try std.fmt.bufPrint(&buf, "{d}-{d}-{d}", .{
            rng.intRangeLessThan(u16, 2000, 2023), rng.intRangeLessThan(u8, 1, 12), rng.intRangeLessThan(u8, 1, 28),
        });
        return .{
            .name = name,
            .symbol = symbol,
            .last_done = last,
            .prev_close = prev,
            .open = open,
            .high = high,
            .low = low,
            .timestamp = timestamp,
            .volume = volume,
            .turnover = last * @as(f64, @floatFromInt(volume)),
            .ttm = ttm,
            .market_cap = cap,
            .float_cap = float_cap,
            .shares = shares,
            .pb = cap / shares,
            .pe = cap / shares,
            .eps = cap / shares,
            .dividend = dividend,
            .dividend_yield = dividend_yield,
            .dividend_per_share = dividend_per_share,
            .dividend_date = try gpui.SharedString.init(a, date),
            .dividend_payment = between(rng, 0, 10),
        };
    }

    pub fn deinit(self: *Quote) void {
        self.name.deinit();
        self.symbol.deinit();
        self.dividend_date.deinit();
    }

    fn change(self: *const Quote) f64 {
        return (self.last_done - self.prev_close) / self.prev_close * 100;
    }

    fn changeColor(self: *const Quote) gpui.Hsla {
        return if (self.change() > 0) gpui.green() else gpui.red();
    }

    fn turnoverRatio(self: *const Quote) f64 {
        return @as(f64, @floatFromInt(self.volume)) / self.turnover * 100;
    }
};

const Field = enum {
    id,
    symbol,
    name,
    last_done,
    prev_close,
    open,
    low,
    high,
    ttm,
    market_cap,
    float_cap,
    turnover,
    volume,
    turnover_ratio,
    pe,
    pb,
    eps,
    shares,
    dividend,
    yield,
    dividend_per_share,
    dividend_date,
    dividend_payment,
    timestamp,
    change,

    fn colored(self: Field) bool {
        return switch (self) {
            .last_done, .prev_close, .change, .open, .low, .high, .ttm, .eps, .timestamp => true,
            else => false,
        };
    }
};

const Column = struct {
    field: Field,
    width: gpui.Pixels,
    title: []const u8,

    fn init(comptime field: Field, comptime width: f32) Column {
        const title = comptime blk: {
            var name = @tagName(field)[0..@tagName(field).len].*;
            for (&name) |*c| c.* = if (c.* == '_') ' ' else std.ascii.toUpper(c.*);
            break :blk name;
        };
        return .{ .field = field, .width = px(width), .title = &title };
    }
};

// The original formats change as a percentage but uses it only for color
// in this particular selection of 24 visible columns.
const columns = [_]Column{
    .init(.id, 64),            .init(.symbol, 64),           .init(.name, 180),
    .init(.last_done, 80),     .init(.prev_close, 80),       .init(.open, 80),
    .init(.low, 80),           .init(.high, 80),             .init(.ttm, 50),
    .init(.market_cap, 96),    .init(.float_cap, 96),        .init(.turnover, 120),
    .init(.volume, 100),       .init(.turnover_ratio, 96),   .init(.pe, 64),
    .init(.pb, 64),            .init(.eps, 64),              .init(.shares, 96),
    .init(.dividend, 64),      .init(.yield, 64),            .init(.dividend_per_share, 64),
    .init(.dividend_date, 96), .init(.dividend_payment, 64), .init(.timestamp, 120),
};

const TableRow = struct {
    index: usize,
    quote: *const Quote,

    fn value(self: TableRow, field: Field, a: Allocator) !gpui.SharedString {
        const q = self.quote;
        var buf: [64]u8 = undefined;
        const text = switch (field) {
            .symbol => return q.symbol.clone(),
            .name => return q.name.clone(),
            .dividend_date => return q.dividend_date.clone(),
            .id => try std.fmt.bufPrint(&buf, "{d}", .{self.index}),
            .timestamp => try std.fmt.bufPrint(&buf, "{d}", .{q.timestamp.toSeconds()}),
            .change => try std.fmt.bufPrint(&buf, "{d:.2}%", .{q.change()}),
            .turnover_ratio => try std.fmt.bufPrint(&buf, "{d:.2}%", .{q.turnoverRatio()}),
            .yield => try std.fmt.bufPrint(&buf, "{d:.2}%", .{q.dividend_yield}),
            .volume => try std.fmt.bufPrint(&buf, "{d:.2} M", .{@as(f64, @floatFromInt(q.volume)) / 1_000_000}),
            inline .last_done, .prev_close => |tag| try std.fmt.bufPrint(&buf, "{d:.3}", .{@field(q, @tagName(tag))}),
            inline .market_cap, .float_cap, .turnover => |tag| try std.fmt.bufPrint(&buf, "{d:.2} M", .{@field(q, @tagName(tag)) / 1_000_000}),
            inline else => |tag| try std.fmt.bufPrint(&buf, "{d:.2}", .{@field(q, @tagName(tag))}),
        };
        return gpui.SharedString.init(a, text);
    }

    fn cell(self: TableRow, a: Allocator, column: Column, i: usize) !Div {
        var outer = (try gpui.div(Window, a)).id(i).role(.cell).ariaColumnIndex(i)
            .whitespaceNowrap().truncate().w(column.width).px1();
        errdefer outer.deinit();
        var inner = try gpui.div(Window, a);
        errdefer inner.deinit();
        if (column.field.colored()) inner = inner.textColor(self.quote.changeColor());
        return outer.child(inner.child(gpui.text(@src(), try self.value(column.field, a))));
    }

    pub fn render(self: TableRow, _: *Window, cx: *gpui.App) !Div {
        const a = cx.allocator;
        var row = (try gpui.div(Window, a)).id(.{ "quote", self.index }).role(.row).ariaRowIndex(self.index + 1)
            .flex().flexRow().borderB1().borderColor(rgb(0xe0e0e0))
            .bg(rgb(if (self.index % 2 == 0) 0xffffff else 0xfafafa)).py0p5().px2();
        errdefer row.deinit();
        for (columns, 0..) |column, i| row = row.child(try self.cell(a, column, i));
        return row;
    }
};

fn header(a: Allocator) !Div {
    var row = (try gpui.div(Window, a)).id("header").role(.row).ariaRowIndex(0)
        .flex().flexRow().wFull().overflowHidden().borderB1().borderColor(rgb(0xe0e0e0))
        .textColor(rgb(0x555555)).bg(rgb(0xf0f0f0)).py1().px2().textXs();
    errdefer row.deinit();
    for (columns, 0..) |column, i| {
        row = row.child((try gpui.div(Window, a)).id(i).role(.column_header).ariaColumnIndex(i)
            .ariaLabel(column.title).whitespaceNowrap().flexShrink0().truncate().px1().w(column.width).child(column.title));
    }
    return row;
}

const DataTable = struct {
    allocator: Allocator,
    quotes: []Quote,
    scroll: gpui.UniformListScrollHandle,
    visible_range: gpui.RowRange = .{ .start = 0, .end = 0 },
    drag_position: ?Point = null,

    const Builder = struct {
        seed: u64,

        pub fn call(self: *Builder, _: *Window, cx: *gpui.App) !gpui.Entity(DataTable) {
            var table = try DataTable.init(cx.allocator, self.seed);
            errdefer table.deinit();
            return cx.create(table);
        }
    };

    fn init(a: Allocator, seed: u64) !DataTable {
        var prng = std.Random.DefaultPrng.init(seed);
        const quotes = try a.alloc(Quote, total_items);
        errdefer a.free(quotes);
        var initialized: usize = 0;
        errdefer for (quotes[0..initialized]) |*q| q.deinit();
        for (quotes) |*q| {
            q.* = try Quote.random(a, prng.random());
            initialized += 1;
        }
        return .{ .allocator = a, .quotes = quotes, .scroll = try .init(a) };
    }

    pub fn deinit(self: *DataTable) void {
        for (self.quotes) |*q| q.deinit();
        self.allocator.free(self.quotes);
        self.scroll.deinit();
    }

    const Rows = struct {
        view: gpui.WeakEntity(DataTable),

        pub fn deinit(self: *Rows) void {
            self.view.deinit();
        }

        pub fn call(self: *Rows, range: gpui.RowRange, _: *Window, cx: *gpui.App, items: *gpui.UniformListItems(Window)) !void {
            var batch = Batch{ .range = range, .items = items };
            try self.view.update(cx, &batch);
        }
    };

    const Batch = struct {
        range: gpui.RowRange,
        items: *gpui.UniformListItems(Window),

        pub fn call(self: *Batch, view: *DataTable, _: *gpui.Context(DataTable)) !void {
            view.visible_range = self.range;
            for (self.range.start..self.range.end) |i| {
                if (i >= view.quotes.len) break;
                try self.items.append(TableRow{ .index = i, .quote = &view.quotes[i] });
            }
        }
    };

    // A uniform list measures an individual sample before it asks for the
    // visible rows. Compare only after prepaint, once the final range is known.
    const AfterLayout = struct {
        view: gpui.WeakEntity(DataTable),
        previous: gpui.RowRange,
        thumb_top: ?f32,

        pub fn deinit(self: *AfterLayout) void {
            self.view.deinit();
        }

        pub fn call(self: *AfterLayout, _: []const Bounds, w: *Window, cx: *gpui.App) !void {
            var entity = try self.view.upgrade() orelse return;
            defer entity.deinit();
            const view = entity.read(cx);
            if (!std.meta.eql(view.visible_range, self.previous) or view.thumbTop() != self.thumb_top)
                w.requestAnimationFrame();
        }
    };

    fn scrollHeight(self: *const DataTable) f32 {
        const size = self.scroll.state.last_item_size orelse return 0;
        return size.contents.height.value;
    }

    fn thumbTop(self: *const DataTable) ?f32 {
        const base = self.scroll.state.base_handle;
        const height = base.bounds().size.height.value;
        const total = self.scrollHeight();
        if (height <= 0 or total <= 0) return null;
        const percentage = -base.offset().y.value / total;
        return std.math.clamp(height * percentage, 4, @max(4, height - thumb_height - 4));
    }

    fn scrollbar(self: *DataTable, cx: *gpui.Context(DataTable)) !Div {
        const a = cx.app.allocator;
        var bar = (try gpui.div(Window, a)).id("scrollbar");
        errdefer bar.deinit();
        const top = self.thumbTop() orelse return bar;
        const base = self.scroll.state.base_handle;
        const step = self.scrollHeight() / @as(f32, @floatFromInt(self.quotes.len));
        bar = bar.role(.scroll_bar).ariaLabel("Table scroll position").ariaOrientation(.vertical)
            .ariaMinNumericValue(0).ariaMaxNumericValue(base.maxOffset().y.value).ariaNumericValue(-base.offset().y.value)
            .ariaNumericValueStep(step)
            .onA11yAction(.increment, ScrollAction{ .base = base.clone(), .step = step })
            .onA11yAction(.decrement, ScrollAction{ .base = base.clone(), .step = -step })
            .onA11yAction(.set_value, ScrollAction{ .base = base.clone(), .step = null })
            .absolute().top(px(top)).right1().h(px(thumb_height)).w(px(thumb_width)).bg(rgb(0xc0c0c0))
            .hover(gpui.styled(gpui.StyleRefinement{}).bg(rgb(0xa0a0a0)).finish()).roundedLg();
        const paint = PaintThumb{ .view = cx.weakEntity(), .table = base.bounds(), .total = self.scrollHeight() };
        return bar.child((try gpui.canvas(Window, a, prepareThumb, paint)).sizeFull());
    }

    pub fn render(self: *DataTable, _: *Window, cx: *gpui.Context(DataTable)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).bg(gpui.white()).textSm().sizeFull().p4().gap2().flex().flexCol();
        errdefer root.deinit();
        var buf: [96]u8 = undefined;
        const summary = try std.fmt.bufPrint(&buf, "Total {d} items, visible range: {d}..{d}", .{ self.quotes.len, self.visible_range.start, self.visible_range.end });
        root = root.child(gpui.text(@src(), try gpui.SharedString.init(a, summary)));
        var table = (try gpui.div(Window, a)).id("quotes").role(.table).ariaLabel("Simulated quotes")
            .ariaRowCount(self.quotes.len + 1).ariaColumnCount(columns.len).flex().flexCol().flex1()
            .overflowHidden().border1().borderColor(rgb(0xe0e0e0)).roundedSm();
        errdefer table.deinit();
        table = table.child(try header(a));
        var body = (try gpui.div(Window, a)).relative().sizeFull().onChildrenPrepainted(AfterLayout{
            .view = cx.weakEntity(),
            .previous = self.visible_range,
            .thumb_top = self.thumbTop(),
        });
        errdefer body.deinit();
        const items = try gpui.uniformList(Window, a, "items", self.quotes.len, Rows{ .view = cx.weakEntity() });
        body = body.child(items.sizeFull().role(.row_group).trackScroll(self.scroll));
        body = body.child(try self.scrollbar(cx));
        return root.child(table.child(body));
    }
};

const ScrollAction = struct {
    base: gpui.ScrollHandle,
    step: ?f32,

    pub fn deinit(self: *ScrollAction) void {
        self.base.deinit();
    }

    pub fn call(self: *ScrollAction, data: ?*const gpui.a11y.ActionData, w: *Window, _: *gpui.App) void {
        const requested: f64 = if (self.step) |step| -self.base.offset().y.value + step else switch ((data orelse return).*) {
            .numeric_value => |value| value,
            else => return,
        };
        if (!std.math.isFinite(requested)) return;
        const clamped = std.math.clamp(requested, 0, @as(f64, self.base.maxOffset().y.value));
        self.base.setOffset(.init(px(0), px(@floatCast(-clamped))));
        w.refresh();
    }
};

// Prepaint has no state to transfer. Registration needs the final paint bounds.
fn prepareThumb(_: Bounds, _: *Window, _: *gpui.App) void {}

/// The canvas supplies the final, snapped bounds. The listener belongs to
/// the window so the drag keeps working after the cursor leaves the thumb.
const PaintThumb = struct {
    view: gpui.WeakEntity(DataTable),
    table: Bounds,
    total: f32,

    pub fn deinit(self: *PaintThumb) void {
        self.view.deinit();
    }

    pub fn call(self: *PaintThumb, bounds: Bounds, _: void, w: *Window, cx: *gpui.App) !void {
        const listener = try cx.allocator.create(ThumbListener);
        listener.* = .{ .window = w, .view = self.view.clone(), .thumb = bounds, .table = self.table, .total = self.total };
        errdefer ThumbListener.release(listener);
        try w.pointer.onMouseEvent(.{ .context = listener, .call = ThumbListener.dispatch, .release = ThumbListener.release });
    }
};

const ThumbListener = struct {
    window: *Window,
    view: gpui.WeakEntity(DataTable),
    thumb: Bounds,
    table: Bounds,
    total: f32,

    fn release(raw: ?*anyopaque) void {
        const self: *ThumbListener = @ptrCast(@alignCast(raw.?));
        self.view.deinit();
        self.window.allocator.destroy(self);
    }

    fn dispatch(raw: ?*anyopaque, event: gpui.MouseEvent, phase: gpui.DispatchPhase, _: ?gpui.window_pointer.Hitbox, _: *gpui.WindowPointer) void {
        if (phase != .capture) return;
        const self: *ThumbListener = @ptrCast(@alignCast(raw.?));
        self.handle(event) catch |err| self.window.interactions.report(err);
    }

    fn handle(self: *ThumbListener, event: gpui.MouseEvent) !void {
        switch (event) {
            .mouse_down => |ev| if (!self.thumb.contains(ev.position)) return,
            .mouse_up => {},
            .mouse_move => |ev| if (!ev.dragging()) return,
            else => return,
        }
        var entity = try self.view.upgrade() orelse return;
        defer entity.deinit();
        const cx = self.window.app;
        if (event != .mouse_down and entity.read(cx).drag_position == null) return;
        var borrow = try entity.asMut(cx);
        defer borrow.deinit();
        const view = borrow.getMut();
        switch (event) {
            .mouse_down => |ev| view.drag_position = ev.position.sub(self.thumb.origin).sub(self.table.origin),
            .mouse_up => view.drag_position = null,
            .mouse_move => |ev| {
                const offset = dragOffset(ev.position.y.value, view.drag_position.?.y.value, self.table, self.total);
                view.scroll.state.base_handle.setOffset(.init(px(0), px(-offset)));
            },
            else => unreachable,
        }
    }
};

fn dragOffset(y: f32, inside: f32, table: Bounds, total: f32) f32 {
    const height = table.size.height.value;
    if (height <= 0 or total <= height) return 0;
    const fraction = std.math.clamp((y - table.origin.y.value + inside) / height, 0, 1);
    return std.math.clamp((total - height) * fraction, 0, @max(0, total - thumb_height));
}

fn thumbBounds(w: *Window) !Bounds {
    for (w.pointer.recordedHitboxes()) |hit| {
        if (hit.bounds.size.width.value == thumb_width and hit.bounds.size.height.value == thumb_height)
            return hit.bounds;
    }
    return error.MissingScrollbar;
}

/// Generate 10,000 local quotes, fixing the seed only for the headless fixture.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    var builder = DataTable.Builder{ .seed = fixture_seed };
    if (!headless) cx.io.random(std.mem.asBytes(&builder.seed));
    const handle = try cx.openWindow(.{
        .focus = true,
        .window_bounds = .centered(null, gpui.size(px(1280), px(1000)), cx.platform().displayContext()),
    }, &builder);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    const view = try handle.read(cx);
    const base = view.scroll.state.base_handle;
    const first = view.visible_range;
    const height = view.scrollHeight();
    if (view.quotes.len != total_items or first.start != 0 or first.end < 2 or first.end >= 100)
        return error.InitialRange;
    try host.draw(true);
    const thumb = try thumbBounds(w);
    const start = thumb.center();
    const center = base.bounds().center();
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = center } });
    if ((try handle.read(cx)).drag_position != null) return error.PressOutsideThumb;
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = center } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = start } });
    if ((try handle.read(cx)).drag_position == null) return error.DragNotStarted;
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = center, .pressed_button = .left } });
    try host.draw(true);
    const middle = (try handle.read(cx)).visible_range;
    if (middle.start < 3000 or middle.start > 6000 or middle.end <= middle.start) return error.DragRange;
    if ((try thumbBounds(w)).origin.y.value <= thumb.origin.y.value) return error.ThumbNotMoved;
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = center } });
    if ((try handle.read(cx)).drag_position != null) return error.DragNotReleased;
    const saved = base.offset();
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = start, .pressed_button = .left } });
    if (!saved.eql(base.offset())) return error.DragAfterRelease;
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = center, .delta = .{ .pixels = .init(px(0), px(-height)) } } });
    try host.draw(true);
    const last = (try handle.read(cx)).visible_range;
    if (last.end != total_items or last.start <= middle.start or base.isScrolledToEnd() != true) return error.LastRange;

    var callbacks = w.a11y.callbacks(null) orelse return error.MissingAccessibility;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try host.draw(true);
    const tree = w.a11y.nodes.completed orelse return error.MissingTable;
    var headers: usize = 0;
    var cells: usize = 0;
    var scrollbar_id: ?gpui.a11y.NodeId = null;
    for (tree.nodes) |entry| switch (entry.node.role) {
        .column_header => headers += 1,
        .cell => cells += 1,
        .scroll_bar => scrollbar_id = entry.id,
        else => {},
    };
    if (headers != columns.len or cells != (last.end - last.start) * columns.len) return error.IncorrectAccessibleRange;
    if (!w.a11y.handleA11yAction(.{
        .target_node = scrollbar_id orelse return error.MissingScrollbar,
        .action = .set_value,
        .data = .{ .numeric_value = -1 },
    }, .{ .window = w, .app = cx })) return error.UnhandledScrollAction;
    try w.interactions.checkCallbacks();
    try host.draw(true);
    if ((try handle.read(cx)).visible_range.start != 0) return error.ScrollActionNotClamped;
}

test "seeded random quotes retain both ticker formats, ranges and derived metrics" {
    var prng = std.Random.DefaultPrng.init(fixture_seed);
    var numeric = false;
    var alphabetic = false;
    for (0..1024) |_| {
        var quote = try Quote.random(std.testing.allocator, prng.random());
        defer quote.deinit();
        const symbol = quote.symbol.asStr();
        if (symbol.len == 7) {
            try std.testing.expect(std.ascii.isDigit(symbol[0]) and symbol[3] == '.' and symbol[5] == '.');
            numeric = true;
        } else {
            try std.testing.expect(symbol.len == 4 and std.ascii.isUpper(symbol[0]) and symbol[2] == '.');
            alphabetic = true;
        }
        try std.testing.expect(std.mem.startsWith(u8, quote.name.asStr(), symbol));
        try std.testing.expect(quote.prev_close >= 100 and quote.prev_close < 200);
        try std.testing.expect(quote.low <= quote.open and quote.open <= quote.high);
        try std.testing.expect(quote.timestamp.toSeconds() >= 0 and quote.timestamp.toSeconds() < 86400);
        try std.testing.expect(quote.volume >= 1_000_000 and quote.volume < 100_000_000);
        try std.testing.expectEqual(quote.market_cap / quote.shares, quote.pe);
        try std.testing.expect(quote.float_cap > quote.market_cap);
        try std.testing.expectApproxEqAbs(100 / quote.last_done, quote.turnoverRatio(), 1e-12);
        try std.testing.expectEqual(if (quote.last_done > quote.prev_close) gpui.green() else gpui.red(), quote.changeColor());
    }
    try std.testing.expect(numeric and alphabetic);
}

test "cell precision, million and percent suffixes, zero change and tiny viewport" {
    var prng = std.Random.DefaultPrng.init(1);
    var quote = try Quote.random(std.testing.allocator, prng.random());
    defer quote.deinit();
    quote.prev_close = 100;
    quote.last_done = 100;
    quote.market_cap = 1_500_000;
    quote.dividend_yield = 5.1251;
    try std.testing.expectEqual(gpui.red(), quote.changeColor());
    const row = TableRow{ .index = 42, .quote = &quote };
    for ([_]Field{ .id, .last_done, .change, .market_cap, .yield }, [_][]const u8{ "42", "100.000", "0.00%", "1.50 M", "5.13%" }) |field, text| {
        var result = try row.value(field, std.testing.allocator);
        defer result.deinit();
        try std.testing.expectEqualStrings(text, result.asStr());
    }
    try std.testing.expectEqualStrings("DIVIDEND PER SHARE", columns[20].title);
    try std.testing.expectEqual(0, dragOffset(1, 0, .{}, 0));
    const rect = Bounds.init(.init(px(0), px(20)), .init(px(50), px(200)));
    try std.testing.expectEqual(0, dragOffset(-100, 14, rect, 1000));
    try std.testing.expectEqual(800, dragOffset(999, 14, rect, 1000));
}

test "partial quote and scroll state construction unwinds on allocation failure" {
    const Fixture = struct {
        fn run(a: Allocator) !void {
            var table = try DataTable.init(a, fixture_seed);
            defer table.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.run, .{});
}

test "virtual quote ranges, canvas dragging and accessible scrolling" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
