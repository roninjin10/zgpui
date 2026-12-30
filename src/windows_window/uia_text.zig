//! UI Automation TextPattern for the accessibility integration in
//! crates/gpui_platform_windows/src/window.rs. Zig rewrite under Apache-2.0,
//! zed-industries/gpui 8033604e. COM ranges own their provider, never a slice
//! of a GPUI frame. Resolve positions against the current tree on every call.
const std = @import("std");
const w = @import("win32.zig");
const ax = @import("../a11y.zig");
const u = @import("accessibility.zig");
const text = @import("text_document.zig");
const Span = text.Span;
const Document = text.Document;
const H = w.Handle;
const cc = w.cc;
const Interface = u.Interface;
const Provider = u.Provider;
const Arena = std.heap.ArenaAllocator;
const Point = extern struct { x: f64, y: f64 };
pub const iid = w.Guid.parse("{3589c92c-63f3-4367-99bb-ada653b77cf2}");
const range_iid = w.Guid.parse("{5347ad7b-c355-46f8-aff5-909033582f63}");
const invalid: i32 = @bitCast(@as(u32, 0x80070057));
const invalid_operation: i32 = @bitCast(@as(u32, 0x80131509));
extern "oleaut32" fn SysStringLen(?[*:0]const u16) callconv(cc) u32;
extern "kernel32" fn CompareStringOrdinal([*]const u16, i32, [*]const u16, i32, i32) callconv(cc) i32;
extern "uiautomationcore" fn UiaGetReservedNotSupportedValue(*?H) callconv(cc) i32;

/// GPUI supplies selectable text as a container and one or more text runs.
pub fn supports(tree: ax.TreeUpdate, id: ax.NodeId) bool {
    const n = tree.get(id) orelse return false;
    if (n.role == .password_input or n.role == .text_run) return false;
    for (n.children) |child| if ((tree.get(child) orelse continue).text_run != null) return true;
    return n.children.len != 0 and (n.text_selection != null or n.actions.contains(.set_text_selection));
}
fn document(p: *Provider, arena: *Arena, out: *Document) i32 {
    if (p.node() == null) return u.unavailable;
    out.* = Document.init(arena.allocator(), p.bridge.tree.?, p.id) catch |err| return switch (err) {
        error.OutOfMemory => w.out_of_memory,
        error.NoDocument => u.unavailable,
    };
    return 0;
}
fn one(p: *Provider, span: ?Span, out: *?H) i32 {
    out.* = null;
    const array = u.SafeArrayCreateVector(13, 0, @intFromBool(span != null)) orelse return w.out_of_memory;
    if (span) |s| {
        var r: ?*Range = null;
        const status = Range.create(p, s, &r);
        if (status < 0) {
            _ = u.SafeArrayDestroy(array);
            return status;
        }
        defer _ = Range.drop(r.?);
        // VT_UNKNOWN expects the interface pointer itself and takes a reference.
        const hr = u.SafeArrayPutElement(array, &@as(i32, 0), r.?);
        if (hr < 0) {
            _ = u.SafeArrayDestroy(array);
            return hr;
        }
    }
    out.* = array;
    return 0;
}
pub fn selection(self: *Interface, out: *?H) callconv(cc) i32 {
    out.* = null;
    var arena = Arena.init(self.owner.bridge.allocator);
    defer arena.deinit();
    var doc: Document = undefined;
    const hr = document(self.owner, &arena, &doc);
    if (hr < 0) return hr;
    return one(self.owner, doc.selection, out);
}
pub fn visible(self: *Interface, out: *?H) callconv(cc) i32 {
    out.* = null;
    var arena = Arena.init(self.owner.bridge.allocator);
    defer arena.deinit();
    var doc: Document = undefined;
    const hr = document(self.owner, &arena, &doc);
    if (hr < 0) return hr;
    var client: w.Rect = .{};
    if (w.GetClientRect(self.owner.bridge.hwnd.?, &client) == 0) return u.unavailable;
    const width: f64 = @floatFromInt(client.width());
    const height: f64 = @floatFromInt(client.height());
    var span: ?Span = null;
    for (doc.chars, 0..) |c, i| {
        if (c.bounds) |r| if (r.x1 <= 0 or r.y1 <= 0 or r.x0 >= width or r.y0 >= height) continue;
        if (span == null) span = .caret(i);
        span.?.end = i + 1;
    }
    return one(self.owner, span, out);
}
pub fn fromChild(self: *Interface, child: ?*Interface, out: *?*Range) callconv(cc) i32 {
    out.* = null;
    const other = child orelse return invalid;
    if (other.table != self.owner.simple.table or other.owner.bridge != self.owner.bridge) return invalid;
    var arena = Arena.init(self.owner.bridge.allocator);
    defer arena.deinit();
    var doc: Document = undefined;
    const hr = document(self.owner, &arena, &doc);
    if (hr < 0) return hr;
    return Range.create(self.owner, doc.child(other.owner.id) orelse return invalid, out);
}
pub fn fromPoint(self: *Interface, pt: Point, out: *?*Range) callconv(cc) i32 {
    out.* = null;
    var origin: w.Point = .{};
    if (w.ClientToScreen(self.owner.bridge.hwnd orelse return u.unavailable, &origin) == 0) return u.unavailable;
    var arena = Arena.init(self.owner.bridge.allocator);
    defer arena.deinit();
    var doc: Document = undefined;
    const hr = document(self.owner, &arena, &doc);
    if (hr < 0) return hr;
    return Range.create(self.owner, .caret(doc.nearest(pt.x - @as(f64, @floatFromInt(origin.x)), pt.y - @as(f64, @floatFromInt(origin.y)))), out);
}
pub fn documentRange(self: *Interface, out: *?*Range) callconv(cc) i32 {
    out.* = null;
    var arena = Arena.init(self.owner.bridge.allocator);
    defer arena.deinit();
    var doc: Document = undefined;
    const hr = document(self.owner, &arena, &doc);
    if (hr < 0) return hr;
    return Range.create(self.owner, doc.all(), out);
}
pub fn supportedSelection(self: *Interface, out: *i32) callconv(cc) i32 {
    const n = self.owner.node() orelse return u.unavailable;
    out.* = @intFromBool(n.text_selection != null or n.actions.contains(.set_text_selection));
    return 0;
}

const Range = extern struct {
    table: *const anyopaque = &methods,
    refs: u32 = 1,
    provider: *Provider,
    start: usize,
    end: usize,
    const methods = [_]*const anyopaque{
        &query,    &add,            &drop,           &clone,            &compare,  &compareEndpoints, &expand,       &findAttribute,
        &findText, &attribute,      &rectangles,     &enclosingElement, &getText,  &move,             &moveEndpoint, &copyEndpoint,
        &select,   &multiSelection, &multiSelection, &scroll,           &children,
    };
    fn create(p: *Provider, s: Span, out: *?*Range) i32 {
        out.* = null;
        const self = p.bridge.comAllocator().create(Range) catch return w.out_of_memory;
        _ = Interface.add(&p.simple);
        self.* = .{ .provider = p, .start = s.start, .end = s.end };
        out.* = self;
        return 0;
    }
    fn query(self: *Range, id: *const w.Guid, out: *?H) callconv(cc) i32 {
        out.* = null;
        if (!w.is(id, w.unknown) and !w.is(id, range_iid)) return w.no_interface;
        _ = add(self);
        out.* = self;
        return 0;
    }
    fn add(self: *Range) callconv(cc) u32 {
        return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
    }
    fn drop(self: *Range) callconv(cc) u32 {
        const n = @atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel) - 1;
        if (n == 0) {
            const p = self.provider;
            p.bridge.comAllocator().destroy(self);
            _ = Interface.drop(&p.simple);
        }
        return n;
    }
    fn span(self: *Range) Span {
        return .{ .start = self.start, .end = self.end };
    }
    fn set(self: *Range, s: Span) void {
        self.start = s.start;
        self.end = s.end;
    }
    fn read(self: *Range, arena: *Arena, doc: *Document) i32 {
        const hr = document(self.provider, arena, doc);
        if (hr >= 0) {
            self.start = @min(self.start, doc.chars.len);
            self.end = @min(self.end, doc.chars.len);
        }
        return hr;
    }
    fn compatible(self: *Range, candidate: ?*Range) bool {
        const r = candidate orelse return false;
        return self.table == r.table and self.provider.bridge == r.provider.bridge and self.provider.id == r.provider.id;
    }
    fn clone(self: *Range, out: *?*Range) callconv(cc) i32 {
        out.* = null;
        if (self.provider.node() == null) return u.unavailable;
        return create(self.provider, self.span(), out);
    }
    fn compare(self: *Range, other: ?*Range, out: *i32) callconv(cc) i32 {
        out.* = 0;
        if (self.provider.node() == null) return u.unavailable;
        out.* = @intFromBool(self.compatible(other) and std.meta.eql(self.span(), other.?.span()));
        return 0;
    }
    fn compareEndpoints(self: *Range, endpoint: u32, other: ?*Range, target: u32, out: *i32) callconv(cc) i32 {
        if (!self.compatible(other) or endpoint > 1 or target > 1) return invalid;
        if (self.provider.node() == null) return u.unavailable;
        out.* = switch (std.math.order(self.span().at(endpoint == 1), other.?.span().at(target == 1))) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
        return 0;
    }
    fn expand(self: *Range, unit: i32) callconv(cc) i32 {
        if (unit < 0 or unit > 6) return invalid;
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        self.set(doc.enclosing(self.start, unit));
        return 0;
    }
    fn boolAttribute(self: *Range, id: i32) ?bool {
        const n = self.provider.node() orelse return null;
        return switch (id) {
            40013 => false, // IsHidden
            40015 => !n.actions.contains(.set_value) and !n.actions.contains(.replace_selected_text),
            else => null,
        };
    }
    fn findAttribute(self: *Range, id: i32, value: u.Variant, _: i32, out: *?*Range) callconv(cc) i32 {
        out.* = null;
        if (self.provider.node() == null) return u.unavailable;
        const b = self.boolAttribute(id) orelse return 0;
        if (value.kind != 11 or (value.data.boolean != 0) != b) return 0;
        return clone(self, out);
    }
    fn attribute(self: *Range, id: i32, out: *u.Variant) callconv(cc) i32 {
        out.* = .{};
        if (self.provider.node() == null) return u.unavailable;
        if (self.boolAttribute(id)) |b| {
            out.* = .boolean(b);
            return 0;
        }
        var unknown: ?H = null;
        const hr = UiaGetReservedNotSupportedValue(&unknown);
        if (hr >= 0) out.* = .{ .kind = 13, .data = .{ .record = .{ @intFromPtr(unknown), 0 } } };
        return hr;
    }
    fn findText(self: *Range, value: ?[*:0]const u16, backwards: i32, ignore_case: i32, out: *?*Range) callconv(cc) i32 {
        out.* = null;
        const needle = value orelse return invalid;
        const length = std.math.cast(i32, SysStringLen(value)) orelse return invalid;
        if (length <= 0) return invalid;
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        const buf = doc.utf16(arena.allocator(), self.span(), std.math.maxInt(usize)) catch return w.out_of_memory;
        const offsets = arena.allocator().alloc(usize, self.end - self.start + 1) catch return w.out_of_memory;
        offsets[0] = 0;
        for (doc.chars[self.start..self.end], 0..) |c, i| offsets[i + 1] = offsets[i] + (std.unicode.calcUtf16LeLen(c.bytes) catch return invalid);
        const len: usize = @intCast(length);
        var found: ?Span = null;
        var j: usize = 0;
        for (offsets, 0..) |offset, i| {
            if (len > buf.len - offset) break;
            while (offsets[j] < offset + len) j += 1;
            if (offsets[j] == offset + len and CompareStringOrdinal(buf[offset..].ptr, length, needle, length, ignore_case) == 2) {
                found = .{ .start = self.start + i, .end = self.start + j };
                if (backwards == 0) break;
            }
        }
        return create(self.provider, found orelse return 0, out);
    }
    fn getText(self: *Range, max: i32, out: *?[*:0]u16) callconv(cc) i32 {
        out.* = null;
        if (max < -1) return invalid;
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        const buf = doc.utf16(arena.allocator(), self.span(), if (max < 0) std.math.maxInt(u32) else @intCast(max)) catch return w.out_of_memory;
        out.* = u.SysAllocStringLen(buf.ptr, @intCast(buf.len)) orelse return w.out_of_memory;
        return 0;
    }
    fn enclosingElement(self: *Range, out: *?H) callconv(cc) i32 {
        out.* = null;
        if (self.provider.node() == null) return u.unavailable;
        _ = Interface.add(&self.provider.simple);
        out.* = &self.provider.simple;
        return 0;
    }
    fn rectangles(self: *Range, out: *?H) callconv(cc) i32 {
        out.* = null;
        var origin: w.Point = .{};
        if (w.ClientToScreen(self.provider.bridge.hwnd orelse return u.unavailable, &origin) == 0) return u.unavailable;
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        var lines: std.ArrayList(ax.Rect) = .empty;
        for (doc.chars[self.start..self.end]) |c| {
            const r = c.bounds orelse continue;
            if (c.line or lines.items.len == 0) {
                lines.append(arena.allocator(), r) catch return w.out_of_memory;
            } else {
                const prev = &lines.items[lines.items.len - 1];
                prev.x0 = @min(prev.x0, r.x0);
                prev.x1 = @max(prev.x1, r.x1);
                prev.y0 = @min(prev.y0, r.y0);
                prev.y1 = @max(prev.y1, r.y1);
            }
        }
        if (lines.items.len > std.math.maxInt(i32) / 4) return w.out_of_memory;
        const arr = u.SafeArrayCreateVector(5, 0, @intCast(lines.items.len * 4)) orelse return w.out_of_memory;
        var index: i32 = 0;
        for (lines.items) |line| {
            for ([_]f64{ line.x0 + @as(f64, @floatFromInt(origin.x)), line.y0 + @as(f64, @floatFromInt(origin.y)), line.x1 - line.x0, line.y1 - line.y0 }) |v| {
                const status = u.SafeArrayPutElement(arr, &index, &v);
                if (status < 0) {
                    _ = u.SafeArrayDestroy(arr);
                    return status;
                }
                index += 1;
            }
        }
        out.* = arr;
        return 0;
    }
    fn move(self: *Range, unit: i32, count: i32, out: *i32) callconv(cc) i32 {
        if (unit < 0 or unit > 6) return invalid;
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        const caret = self.start == self.end;
        var point = if (caret) self.start else doc.enclosing(self.start, unit).start;
        out.* = doc.step(&point, unit, count, caret);
        if (count != 0) self.set(if (caret) .caret(point) else doc.enclosing(point, unit));
        return 0;
    }
    fn moveEndpoint(self: *Range, endpoint: u32, unit: i32, count: i32, out: *i32) callconv(cc) i32 {
        if (endpoint > 1 or unit < 0 or unit > 6) return invalid;
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        var s = self.span();
        var point = s.at(endpoint == 1);
        out.* = doc.step(&point, unit, count, true);
        s.set(endpoint == 1, point);
        self.set(s);
        return 0;
    }
    fn copyEndpoint(self: *Range, endpoint: u32, other: ?*Range, target: u32) callconv(cc) i32 {
        if (!self.compatible(other) or endpoint > 1 or target > 1) return invalid;
        if (self.provider.node() == null) return u.unavailable;
        var s = self.span();
        s.set(endpoint == 1, other.?.span().at(target == 1));
        self.set(s);
        return 0;
    }
    fn select(self: *Range) callconv(cc) i32 {
        var arena = Arena.init(self.provider.bridge.allocator);
        defer arena.deinit();
        var doc: Document = undefined;
        const hr = self.read(&arena, &doc);
        if (hr < 0) return hr;
        return self.provider.action(.set_text_selection, .{ .set_text_selection = .{ .anchor = doc.position(self.start), .focus = doc.position(self.end) } });
    }
    // GPUI's TextSelection represents exactly one contiguous range.
    fn multiSelection(_: *Range) callconv(cc) i32 {
        return invalid_operation;
    }
    fn scroll(self: *Range, top: i32) callconv(cc) i32 {
        return self.provider.action(.scroll_into_view, .{ .scroll_hint = if (top != 0) .top_edge else .bottom_edge });
    }
    fn children(self: *Range, out: *?H) callconv(cc) i32 {
        // Text runs contain only characters. UIA asks for *embedded objects*.
        out.* = null;
        if (self.provider.node() == null) return u.unavailable;
        out.* = u.SafeArrayCreateVector(13, 0, 0) orelse return w.out_of_memory;
        return 0;
    }
};
test {
    _ = text;
}
test "Windows UIA TextRange retains the provider, selects editor units and rejects disconnected requests" {
    if (!w.windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Capture = struct {
        result: ?ax.TextSelection = null,
        fn activation(_: H) ?ax.TreeUpdate {
            return null;
        }
        fn deactivation(_: H) void {}
        fn action(ctx: H, request: ax.ActionRequest) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.result = request.data.?.set_text_selection;
        }
    };
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame(null, null);
    var field = ax.Node.init(.text_input);
    field.actions.insert(.set_text_selection);
    _ = try builder.push(7, field);
    _ = try builder.pushLeaf(8, try .textRun("a😀b", .{ .character_lengths = &.{ 1, 4, 1 } }));
    try builder.pop();
    var capture: Capture = .{};
    const bridge = try a.create(u.Bridge);
    bridge.* = .{
        .allocator = a,
        .hwnd = &capture,
        .callbacks = .{ .context = &capture, .activation = Capture.activation, .deactivation = Capture.deactivation, .action = Capture.action },
    };
    var connected = true;
    defer if (connected) bridge.release();
    bridge.tree = try builder.finalize();
    var result: ?*Range = null;
    {
        const provider = try Provider.create(bridge, 7);
        defer _ = Interface.drop(&provider.simple);
        try w.check(documentRange(&provider.text, &result));
    }
    const range = result.?;
    defer _ = Range.drop(range);
    var moved: i32 = 0;
    try w.check(Range.moveEndpoint(range, 0, 0, 1, &moved));
    try std.testing.expectEqual(1, moved);
    try w.check(Range.moveEndpoint(range, 1, 0, -1, &moved));
    try std.testing.expectEqual(-1, moved);
    try w.check(Range.select(range));
    try std.testing.expectEqual(1, capture.result.?.anchor.character_index);
    try std.testing.expectEqual(2, capture.result.?.focus.character_index);
    var value: ?[*:0]u16 = null;
    try w.check(Range.getText(range, -1, &value));
    defer u.SysFreeString(value);
    try std.testing.expectEqualSlices(u16, w.wide("😀"), std.mem.span(value.?));
    var other: ?*Range = null;
    try w.check(Range.findText(range, value, 1, 1, &other));
    try std.testing.expect(other != null);
    defer _ = Range.drop(other.?);
    var equal: i32 = 0;
    try w.check(Range.compare(range, other, &equal));
    try std.testing.expectEqual(1, equal);
    connected = false;
    bridge.release();
    try std.testing.expect(bridge.tree == null);
    try std.testing.expectEqual(u.unavailable, Range.select(range));
}
