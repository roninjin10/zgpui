//! Zig rewrite under Apache-2.0 of crates/gpui_platform/benches/line_layout.rs.
//! Timed cache batches include the window-local use lists and their teardown.
//! Frame and coordinate cases shape once, before any measured iteration.
const std = @import("std");
const driver = @import("driver.zig");
const frame = @import("frame.zig");
const app = @import("../../app.zig");
const ctx = @import("../../bench_context.zig");
const scheduler = @import("../../scheduler.zig");
const text = @import("../../text_system.zig");
const layout = @import("../../line_layout.zig");
const font = @import("../../font.zig");
const color = @import("../../color.zig");
const g = @import("../../geometry.zig");
const Scene = @import("../../scene.zig").Scene;
const Window = @import("../../window.zig").Window;
const WrappedLine = text.WrappedLine;
const Cx = ctx.BenchAppContext;
const App = app.App;
const px = g.px;
const Point = g.Point(g.Pixels);
const String = []const u8;
const Allocator = std.mem.Allocator;
const blackBox = std.mem.doNotOptimizeAway;
const label = "Repeated label";
const height = px(18);

fn repeat(a: Allocator, word: String, count: usize) ![]u8 {
    const bytes = try a.alloc(u8, word.len * count);
    for (0..count) |i| @memcpy(bytes[i * word.len ..][0..word.len], word);
    return bytes;
}

const CacheCase = enum { plain, wrapped, ascii, accented, combining, cjk, cold_ascii, cold_accented, cold_combining, cold_cjk, cold_label };
const Cache = struct {
    benchmark_name: String,
    case: CacheCase,

    pub fn sample(self: Cache, cx: *Cx) !void {
        const word = switch (self.case) {
            .plain, .wrapped, .cold_label => label,
            .ascii, .cold_ascii => "cafe au lait ",
            .accented, .cold_accented => "café au lait ",
            .combining, .cold_combining => "cafe\u{301} au lait ",
            .cjk, .cold_cjk => "春眠不覺曉處處聞啼鳥夜來風",
        };
        const a = cx.shared.allocator();
        const bytes = try repeat(a, word, if (std.mem.eql(u8, word, label)) 1 else 256);
        defer a.free(bytes);
        const batch = Batch{
            .a = a,
            .case = self.case,
            .cold = std.mem.startsWith(u8, @tagName(self.case), "cold_"),
            .system = try cx.read(App.textSystem),
            .bytes = bytes,
            .run = .{ .len = bytes.len, .font = .init("Menlo") },
        };
        try batch.call(cx);
        try cx.benchIter(&batch);
    }
    const Batch = struct {
        a: Allocator,
        case: CacheCase,
        cold: bool,
        system: *text.TextSystem,
        bytes: String,
        run: font.TextRun,

        fn shape(self: *const Batch, w: *text.WindowTextSystem, width: f32) ![]WrappedLine {
            return w.shapeText(self.bytes, px(12), &.{self.run}, px(width), null);
        }
        pub fn call(self: *const Batch, _: *Cx) !void {
            var w = text.WindowTextSystem.init(self.a, self.system);
            defer w.deinit();
            if (self.cold) {
                const lines = try self.shape(&w, 320);
                defer WrappedLine.deinitMany(self.a, lines);
                if (lines.len != 1 or lines[0].len() != self.bytes.len or
                    (lines[0].layout.wrapBoundaries().len == 0) != (self.case == .cold_label)) return error.UnexpectedColdWrap;
                blackBox(lines.ptr);
                return;
            }
            const line = try w.layoutLine(self.bytes, px(12), &.{self.run}, null);
            defer line.release();
            switch (self.case) {
                .plain => {
                    for (0..1024) |_| {
                        const hit = try w.layoutLine(self.bytes, px(12), &.{self.run}, null);
                        blackBox(hit);
                        hit.release();
                    }
                    const last = try w.layoutLine(self.bytes, px(12), &.{self.run}, null);
                    defer last.release();
                    if (line != last) return error.LayoutNotReused;
                },
                .wrapped => {
                    const first = try self.shape(&w, 60);
                    defer WrappedLine.deinitMany(self.a, first);
                    for (0..1024) |_| {
                        const lines = try self.shape(&w, 60);
                        defer WrappedLine.deinitMany(self.a, lines);
                        blackBox(lines.ptr);
                    }
                    if (first.len != 1 or first[0].layout.wrapBoundaries().len == 0 or first[0].owner.line != line) return error.LayoutNotReused;
                },
                else => {
                    var previous: usize = std.math.maxInt(usize);
                    for (0..32) |i| {
                        const lines = try self.shape(&w, 320 + @as(f32, @floatFromInt(i)) * 16);
                        defer WrappedLine.deinitMany(self.a, lines);
                        if (lines.len != 1 or lines[0].owner.line != line) return error.LayoutNotReused;
                        const breaks = lines[0].layout.wrapBoundaries().len;
                        if (breaks == 0 or breaks > previous) return error.NonMonotonicWrap;
                        previous = breaks;
                        blackBox(lines.ptr);
                    }
                },
            }
        }
    };
};

const Shape = struct {
    len: usize,
    decorated: bool = false,
    width: ?g.Pixels = null,

    pub fn call(self: *const Shape, w: *Window, cx: *App) !WrappedLine {
        const a = cx.allocator;
        const bytes = try repeat(a, "abcdefgh", self.len / 8);
        defer a.free(bytes);
        const runs = try a.alloc(font.TextRun, if (self.decorated) self.len / 8 else 1);
        defer a.free(runs);
        for (runs, 0..) |*run, i| {
            run.* = .{ .len = if (self.decorated) 8 else self.len, .font = .init("Menlo"), .color = color.rgb(0x444444).toHsla() };
            if (self.decorated and i % 2 == 0) {
                run.color = color.rgb(0x2244aa).toHsla();
                run.background_color = color.rgb(0xeeeeff).toHsla();
                run.underline = .{ .thickness = px(1) };
            }
        }
        const lines = try w.textSystem().shapeText(bytes, px(12), runs, self.width, null);
        errdefer WrappedLine.deinitMany(a, lines);
        if (lines.len != 1) return error.UnexpectedHardBreak;
        const line = lines[0];
        var glyphs: usize = 0;
        for (line.layout.runs()) |run| glyphs += run.glyphs.items().len;
        if (glyphs != self.len or (line.layout.wrapBoundaries().len == 0) != (self.width == null)) return error.UnexpectedLayout;
        a.free(lines);
        return line;
    }
};

const Paint = struct {
    benchmark_name: String = "paint",
    case: enum { labels, wrapped, decorated, clipped },

    pub fn sample(self: Paint, cx: *Cx) !void {
        var win = try cx.addEmptyWindow();
        try win.simulateResize(.init(px(1280), px(800)));
        const shape: Shape = switch (self.case) {
            .labels => .{ .len = 16 },
            .clipped => .{ .len = 32_000 },
            .wrapped, .decorated => .{ .len = 3200, .width = px(600), .decorated = self.case == .decorated },
        };
        var line = try win.update(&shape);
        defer line.deinit();
        try frame.paint(&win, &TextFrame{ .line = &line, .shape = shape }, true);
    }
    const TextFrame = struct {
        line: *const WrappedLine,
        shape: Shape,

        pub fn paint(self: *const TextFrame, w: *Window) !void {
            const count: usize = if (self.line.len() == 16) 400 else 1;
            for (0..count) |i| {
                const origin = g.point(px(@as(f32, @floatFromInt(i % 10)) * 128), px(@as(f32, @floatFromInt(i / 10)) * 18));
                try self.line.paintBackground(origin, height, .left, null, w);
                try self.line.paint(origin, height, .left, null, w);
            }
        }
        pub fn validate(self: *const TextFrame, s: *const Scene) !void {
            const glyphs = s.monochrome_sprites.items.len + s.subpixel_sprites.items.len;
            if (self.shape.len == 32_000) {
                if (glyphs < 100 or glyphs >= 300) return error.InvalidGlyphClipping;
            } else if (glyphs != (if (self.shape.len == 16) 6400 else self.shape.len)) return error.IncompleteTextFrame;
            if (self.shape.decorated) {
                if (s.quads.items.len < 200 or s.underlines.items.len < 200) return error.MissingDecorations;
                const blue = color.rgb(0x2244aa).toHsla();
                var colored: usize = 0;
                inline for (.{ s.monochrome_sprites.items, s.subpixel_sprites.items }) |sprites| {
                    for (sprites) |glyph| if (glyph.color.eql(blue)) {
                        colored += 1;
                    };
                }
                if (colored != self.shape.len / 2) return error.IncorrectDecorationColor;
            }
        }
    };
};

const Query = enum { position, hit, closest, combined };
const QueryCase = struct {
    benchmark_name: String = "query",
    kind: Query,
    len: usize,

    pub fn sample(self: QueryCase, cx: *Cx) !void {
        var win = try cx.addEmptyWindow();
        var line = try win.update(&Shape{ .len = self.len, .width = if (self.len > 16) px(600) else null });
        defer line.deinit();
        var work = Queries{ .kind = self.kind, .line = line.layout, .queries = undefined };
        for (&work.queries, 0..) |*q, i| {
            const index = (i * 7937 + 7) % (self.len - 1);
            var pos = line.layout.positionForIndex(index, height) orelse return error.NoCaret;
            pos.x.value += 1;
            if (line.layout.indexForPosition(pos, height) == .outside) {
                pos.x = px(1);
                pos.y.value += height.value;
            }
            const hit = line.layout.indexForPosition(pos, height);
            const closest = line.layout.closestIndexForPosition(pos, height);
            if (hit != .inside or hit.inside != index or closest != .inside or closest.inside != index) return error.CaretMismatch;
            q.* = .{ .index = index, .position = pos };
        }
        try cx.benchIter(&work);
        try win.windowHandle().close(cx.application.runtime.appContext());
    }
    const Queries = struct {
        kind: Query,
        line: *const layout.WrappedLineLayout,
        queries: [256]struct { index: usize, position: Point },
        pub fn call(self: *const Queries, _: *Cx) void {
            for (&self.queries) |q| {
                switch (self.kind) {
                    inline else => |kind| {
                        if (kind == .position or kind == .combined) blackBox(self.line.positionForIndex(q.index, height));
                        if (kind == .hit or kind == .combined) blackBox(self.line.indexForPosition(q.position, height));
                        if (kind == .closest or kind == .combined) blackBox(self.line.closestIndexForPosition(q.position, height));
                    },
                }
            }
        }
    };
};

const GlyphBounds = struct {
    benchmark_name: String = "glyph_bounds",
    case: enum { warm, changing_size, with_layout },

    pub fn sample(self: GlyphBounds, cx: *Cx) !void {
        const a = cx.shared.allocator();
        var backend = try driver.initText(a, cx.shared.io());
        defer backend.deinit();
        const system = backend.platform();
        try system.addFonts(&.{@embedFile("../../linux_text/fixtures/plex/IBMPlexSans-Regular.ttf")});
        const id = try system.fontId(.init("IBM Plex Sans"));
        var work = Work{ .changing = self.case == .changing_size, .id = id, .system = system, .a = a, .glyphs = undefined };
        try work.layoutLine();
        for (&work.glyphs, '!'..) |*glyph, ch| glyph.* = try system.glyphForChar(id, @intCast(ch)) orelse return error.MissingGlyph;
        if (self.case == .with_layout) {
            // In the cancellation path the worker can still borrow the backend.
            defer cx.runUntilIdle() catch {};
            try cx.benchTask(&Background{ .work = &work });
        } else try cx.benchIter(&work);
    }

    const Work = struct {
        a: Allocator,
        system: text.PlatformTextSystem,
        id: font.FontId,
        changing: bool,
        glyphs: ['~' - '!' + 1]font.GlyphId,
        const phrase = "The quick brown fox jumps over the lazy dog. ";
        const bytes = phrase ++ phrase ++ phrase ++ phrase;
        fn layoutLine(self: *const Work) !void {
            var line = try self.system.layoutLine(self.a, bytes, px(16), &.{.{ .font_id = self.id, .len = bytes.len }});
            defer line.deinit(self.a);
            if (line.len != bytes.len) return error.BadLayoutLength;
            blackBox(&line);
        }
        pub fn call(self: *const Work, _: *Cx) !void {
            for (0..512) |i| {
                const size: f32 = if (self.changing) 16 + @as(f32, @floatFromInt(i)) / 64 else 16;
                const bounds = try self.system.glyphRasterBounds(.{ .font_id = self.id, .glyph_id = self.glyphs[i % self.glyphs.len], .font_size = px(size), .scale_factor = 2 });
                blackBox(&bounds);
                if (bounds.isEmpty()) return error.EmptyRasterBounds;
            }
        }
    };
    const Background = struct {
        work: *const Work,
        pub const Output = void;
        pub fn poll(self: *Background, _: scheduler.Waker) scheduler.Poll(void) {
            for (0..16) |_| self.work.layoutLine() catch |err| return .{ .failed = err };
            return .{ .ready = {} };
        }
        pub fn call(self: *const Background, cx: *Cx) !scheduler.Task(void) {
            var task = try cx.backgroundExecutor().spawn(self.*);
            errdefer task.deinit();
            try self.work.call(cx);
            return task;
        }
    };
};

pub fn cacheAndPaint(r: *driver.Runner) !void {
    var buffer: [64]u8 = undefined;
    for (std.enums.values(CacheCase)) |case| {
        const hit = case == .plain or case == .wrapped;
        const name = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ if (hit) "hits" else "reflow", @tagName(case) });
        std.mem.replaceScalar(u8, name, '_', '-');
        if (try r.selected(name)) try r.app(name, Cache{ .benchmark_name = if (hit) "cache_hits" else "reflow", .case = case });
    }
    for (std.enums.values(@FieldType(Paint, "case"))) |case| {
        const name = try std.fmt.bufPrint(&buffer, "frame/{s}", .{@tagName(case)});
        if (try r.selected(name)) try r.app(name, Paint{ .case = case });
    }
}
pub fn queries(r: *driver.Runner) !void {
    for ([_]usize{ 16, 1024, 10240 }) |len| {
        for (std.enums.values(Query)) |kind| {
            var buffer: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "case/{s}-{d}", .{ @tagName(kind), len });
            if (try r.selected(name)) try r.app(name, QueryCase{ .kind = kind, .len = len });
        }
    }
}
pub fn glyphBounds(r: *driver.Runner) !void {
    for (std.enums.values(@FieldType(GlyphBounds, "case"))) |case| {
        var buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "bounds/{s}", .{@tagName(case)});
        std.mem.replaceScalar(u8, name, '_', '-');
        if (try r.selected(name)) try r.app(name, GlyphBounds{ .case = case });
    }
}
