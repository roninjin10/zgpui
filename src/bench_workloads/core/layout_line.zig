//! Zig rewrite under Apache-2.0 of crates/gpui_renderer_wgpu/benches/layout_line.rs.
//! This is the source benchmark's literal text corpus, with newlines replaced
//! by spaces. Only the mixed case contains a bidi paragraph separator.
const std = @import("std");
const driver = @import("driver.zig");
const ctx = @import("../../bench_context.zig");
const CosmicTextSystem = @import("../../linux_text.zig").CosmicTextSystem;
const Font = @import("../../font.zig").Font;
const FontRun = @import("../../line_layout.zig").FontRun;
const px = @import("../../geometry.zig").px;

const block =
    "    fn compute_run_spans( " ++
    "        text: &str, " ++
    "        run_offset: usize, " ++
    "        run_len: usize, " ++
    "        primary: FontId, " ++
    "        fallback_chain: &[(FontId, SharedString)], " ++
    "        covers: &impl Fn(FontId, char) -> bool, " ++
    "    ) -> SmallVec<[RunSpan; 4]> { " ++
    "        let mut spans = SmallVec::new(); " ++
    "        let run_end = run_offset + run_len; " ++
    "        if run_end <= run_offset { return spans; } " ++
    "        let run_text = &text[run_offset..run_end]; " ++
    "        let mut span_start = run_offset; " ++
    "        let mut span_slot: Option<usize> = None; " ++
    "        for (ch_idx, ch) in run_text.char_indices() { " ++
    "            let abs = run_offset + ch_idx; " ++
    "            let next = pick_covering_slot(ch, span_slot, primary, fallback_chain, covers); " ++
    "            if next == span_slot { continue; } " ++
    "            if abs > span_start { " ++
    "                spans.push(RunSpan { start: span_start, end: abs, slot: span_slot }); " ++
    "            } " ++
    "            span_start = abs; " ++
    "            span_slot = next; " ++
    "        } " ++
    "        spans " ++
    "    } ";
const code = block ++ block ++ block ++ block ++ block ++ block ++ block ++ block;
const mixed = code ++ "\u{001c}\u{05d0}\u{05d1}";
const Case = enum { no_fallback, with_fallback_ascii, mixed_direction_paragraphs };

const Work = struct {
    system: *CosmicTextSystem,
    bytes: []const u8,
    run: FontRun,
    a: std.mem.Allocator,

    pub fn call(self: *Work) !void {
        var line = try self.system.layoutLine(self.a, self.bytes, px(14), &.{self.run});
        defer line.deinit(self.a);
        std.mem.doNotOptimizeAway(&line);
    }
    pub fn sample(self: *Work, b: *ctx.Bencher, report: *ctx.BenchReport) !void {
        try report.metrics().iter(b, self);
    }
};

pub fn cases(r: *driver.Runner) !void {
    if (comptime std.mem.indexOfScalar(u8, block, '\n') != null) @compileError("layout corpus contains a newline");
    var backend: ?CosmicTextSystem = null;
    defer if (backend) |*system| system.deinit();
    for (std.enums.values(Case)) |case| {
        const name = @tagName(case);
        if (!try r.selected(name)) continue;
        if (backend == null) {
            backend = try .initWithoutSystemFonts(r.a, r.b.io, "Lilex");
            try backend.?.addFonts(&.{
                @embedFile("../../font/fixtures/lilex/Lilex-Regular.ttf"),
                @embedFile("../../linux_text/fixtures/plex/IBMPlexSans-Regular.ttf"),
            });
        }
        var font = Font.init("Lilex");
        if (case == .with_fallback_ascii) font.fallbacks = .fromFonts(&.{"IBM Plex Sans"});
        const bytes: []const u8 = if (case == .mixed_direction_paragraphs) mixed else code;
        const run = FontRun{ .len = bytes.len, .font_id = try backend.?.fontId(font) };
        var work = Work{ .a = r.a, .system = &backend.?, .bytes = bytes, .run = run };
        try r.measure(name, 1, &work);
    }
}
