//! Catalog of crates/gpui_visual_tests/src/scenes.rs and scenes/*.rs.
//! Zig rewrite under Apache-2.0, retaining upstream descriptions verbatim.
const s = @import("scene.zig");
pub const Kind = enum {
    quad_corners,
    quad_borders,
    subpixel_position,
    patterns,
    gradients,
    shadows,
    opacity_blend,
    content_masks,
    paths,
    underlines,
    image_fit,
    sprites,
    path_geometry,
    draw_order,
    text_scripts,
    text_sizes,
    text_contrast,
    text_subpixel,
    text_baselines,
    text_shaping,
    text_wrap,
    text_decorations,
    kitchen_sink,
    atlas_filler,
    layout,
    lists_scrolled,
    states,
    still_pointer,
    overlays,
    animation_frames,
};
pub const entries = [_]s.SceneSpec{
    s.SceneSpec.init(
        .quad_corners,
        "Filled quads in the accent color. Columns set the corner radius: 0, 0.5, 1 and 4 px; half the " ++
            "shorter side, which makes a circle or a pill; the whole side; and mixed radii of 0, a quarter, " ++
            "a half and an eighth of the side, clockwise from the top left. Rows set the quad's size. These " ++
            "columns clamp the radii to half the shorter side, as divs do, so the 4 px radius on the 4×4 " ++
            "quad and the whole-side radius make the same circle or pill as the half column. The last column " ++
            "paints the whole-side radius unclamped, which `paint_quad` allows: its arcs must meet in sharp " ++
            "points, making a diamond on a square. Corners must be smooth and symmetric, and no quad may " ++
            "extend past its size.",
        760,
        400,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .quad_borders,
        "48 px squares with an accent border over a surface fill. Columns set the border width: 0.5, 1, " ++
            "1.5 and 3 px on every side, then 1, 2, 3 and 4 px on the top, right, bottom and left. Rows set " ++
            "the style and corner radius; the last row has no fill. Borders must sit inside the square, have " ++
            "the width their column says (rounded to whole device pixels, at least one), follow the rounded " ++
            "corners without gaps, and dashes must be evenly spaced around the whole outline.",
        540,
        540,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .subpixel_position,
        "The same shape placed at fractional offsets from the cell's top left corner (columns: 0, 0.25, " ++
            "0.5 and 0.75 px, horizontally, or both ways where the row says (x,y)). GPUI rounds each quad " ++
            "edge to the nearest device pixel on its own (halves toward zero), so a column may look " ++
            "identical to its neighbour. Edges must stay sharp: no partially covered, blurred or doubled " ++
            "edge pixels. A shape whose size is a whole number of device pixels must keep that size in every " ++
            "column; a shape whose size isn't (10 px at 1.25x, a 1 px hairline at 1.25x or 1.5x) may be one " ++
            "device pixel narrower or wider from one column to the next, since its width is round(right) - " ++
            "round(left).",
        420,
        440,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .gradients,
        "Linear gradients. Columns set the angle in degrees: 0 runs bottom to top, 90 left to right, as " ++
            "in CSS. Rows: red to blue mixed in sRGB, the same in Oklab (a brighter, more purple middle), " ++
            "and sRGB inside a 16 px corner radius. Two alpha ramps show the checkerboard through " ++
            "transparent-to-accent and through red at 25% opacity to blue at 70%. Four rows move the opaque " ++
            "red and blue stops: narrow (45–55%), asymmetric (10–60%), inset (25–75%), and hard (both at " ++
            "50%). Outside the stops, the endpoint colors should hold steady. Coincident stops should meet " ++
            "without a visible ramp. The last two rows repeat the sRGB ramp in wide and tall rectangles. " ++
            "Diagonal bands must stay at 45° instead of stretching to follow the box's diagonal. Below the " ++
            "grid, long strips between nearby dark and light grays reveal banding, and red to green has a " ++
            "muddy brown middle in sRGB and a yellow one in Oklab.",
        780,
        1114,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .patterns,
        "Pattern fills. Slash rows give stripe width and gap; checker rows give square size. The first " ++
            "two columns must start at the same phase relative to the box, even when shifted. Stripes run " ++
            "from bottom left to top right and the top left checker is clear. Rounding clips the pattern " ++
            "without moving it; half opacity fades only the ink.",
        600,
        510,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .shadows,
        "40 px boxes with box shadows in the palette's shadow color. Rows set the blur radius. Columns: " ++
            "a centered shadow; 4 px of spread; offset 6 px right and down; the same offset with −4 px " ++
            "spread, so the shadow is smaller; uniform 12 px corners; mixed 0, 6, 12 and 18 px corners " ++
            "clockwise from the top left; an inset shadow offset 2 px, drawn inside the box over its fill; " ++
            "two stacked shadows, a tight one and a wide one; and a box with a translucent fill that reveals " ++
            "the shadow beneath. The shadows should follow the corner radii. With blur 0 the shadow has a " ++
            "hard edge. Blurs must fade smoothly to nothing, without banding or a visible clip at the edge " ++
            "of the shadow's bounds.",
        1120,
        520,
    ),
    s.SceneSpec.init(
        .opacity_blend,
        "Element opacity and translucent colors over the checkerboard. Rows set the opacity of the " ++
            "element each cell tests. Columns: one accent square; three nested elements each with the row's " ++
            "opacity, so the square inside is the row's opacity cubed; red, green and blue circles at the " ++
            "row's opacity overlapping, where overlaps mix; a bordered box with a shadow; the text \"Aa\"; an " ++
            "image; and an accent square in a cached view inside an element with the row's opacity, which " ++
            "must look the same as the first column. Translucent edges must not show dark or light fringes.",
        760,
        260,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .draw_order,
        "Both rows show dark GPUI lettering over an orange pennant and a soft shadow over the right half " ++
            "of a color-bar sprite. In the top row, the blue band is behind everything: the lettering and " ++
            "bars are unbroken, and the shadow darkens the blue where they meet. In the bottom row, the blue " ++
            "band is in front: it cuts through the pennant, lettering, bars, and shadow without a break or " ++
            "any darkening.",
        408,
        280,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .content_masks,
        "Containers that clip their children. Columns: a 40 px box clipping a wider bar; two nested " ++
            "clips offset by 16 px, leaving only their 24 px overlap; a clip whose bounds are fractional " ++
            "(x+0.5, y+0.25, 40.25×40.75); a box with 16 px corner radius clipping stripes (children are " ++
            "clipped to the box's rectangle, so the stripes keep square corners); a scrolled container " ++
            "showing rows from the middle, cut at the top and bottom; text cut at the box's right edge; and " ++
            "a child's shadow cut by the box. The second row draws the same inside an element with opacity " ++
            "0.6. Nothing may be drawn outside a clipping box's bounds, and clipped edges must be straight.",
        760,
        260,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .paths,
        "Vector paths. The first grid strokes a zigzag and a curve at the column's width, solid and with " ++
            "a 4 px dash pattern; lines must have even width along their length, and the 0.5 px stroke must " ++
            "still be visible. The second grid fills shapes: a self-intersecting five-pointed star (its " ++
            "center pentagon is filled, by the non-zero rule), a circle made of arcs, a long thin sliver, " ++
            "two overlapping translucent circles whose overlap is darker, and a curved shape filled with a " ++
            "vertical gradient. Edges must be antialiased.",
        720,
        420,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .path_geometry,
        "Stroke caps on identical lines; joins on the same acute corner at miter limits 5 and 2. At " ++
            "limit 2, Miter bevels and MiterClip truncates the tip. The same cubic is stroked, dashed with " ++
            "the repeating 18,9,5 pattern, and filled. EvenOdd leaves holes in the star and both nested " ++
            "contours. NonZero fills the star center and the same-winding contours but leaves a hole for " ++
            "opposite windings.",
        624,
        688,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .underlines,
        "Underline and strikethrough primitives, 100 px long, in the accent color. Columns set the " ++
            "thickness. A solid underline is a straight bar; a wavy underline is a smooth wave of even " ++
            "amplitude whose thickness grows with the column; a strikethrough is a straight bar. Every line " ++
            "starts and ends at the same x in each column.",
        700,
        240,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .sprites,
        "Images and SVGs. Rows: a stroked monochrome icon tinted with the accent color, at the column's " ++
            "size; a multi-colored SVG drawn as a monochrome mask, which tints all of it the accent color; " ++
            "8×8 color bars magnified (bars must keep their order: white, yellow, cyan, green, magenta, red, " ++
            "blue, black; the bottom row is half transparent); a 256 px zone plate of concentric rings " ++
            "minified, where new rings that don't follow the source's are aliasing; and a 64 px field of " ++
            "hues, light at the top and dark at the bottom, with corner radii 0, 8 and full, and in " ++
            "grayscale. Images must not bleed colors from the atlas at their edges. SVG text below the grid " ++
            "shows Plex regular, semibold, italic and monospaced Lilex. Below that, only the digits are bold " ++
            "Lilex at 12 and 20 px. The two Å│Å samples must match: Plex lacks │, so the first falls back to " ++
            "Lilex and the second selects it explicitly.",
        540,
        560,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .image_fit,
        "A 64×48 image with a white circle and red, yellow, green and blue corners clockwise from the " ++
            "top left. Only fill stretches the circle. Contain centers the whole image; cover crops it " ++
            "symmetrically. Scale down matches contain in small boxes but centers the original in larger " ++
            "ones. None keeps the original size at the top left. No color may escape the box.",
        720,
        460,
    ).withVariants(s.Variants.shapes),
    s.SceneSpec.init(
        .text_sizes,
        "The same sample, \"Hxbg 0Oo1lI\", at sizes from 8 to 48 px (rows) in four faces of the bundled " ++
            "fonts (columns): IBM Plex Sans Regular, IBM Plex Sans SemiBold Italic, Lilex Regular and Lilex " ++
            "Bold. The sample shows the x-height, descenders and the characters that are easy to confuse. " ++
            "Glyph shapes come from each platform's rasterizer, so stem darkness and hinting differ between " ++
            "platforms; sizes, weights, slants and spacing must not.",
        1600,
        620,
    ),
    s.SceneSpec.init(
        .text_contrast,
        "A sentence in foreground colors from full contrast to low contrast against the backdrop (rows), " ++
            "at 11, 13 and 16 px in IBM Plex Sans and 13 px in Lilex (columns). The last rows draw colored " ++
            "text and text on an accent background. Platforms apply different gamma and contrast to text, so " ++
            "the same color may look lighter or heavier on one platform; each row must still be lighter or " ++
            "heavier than the next in the same order everywhere, and no text may vanish or show colored " ++
            "fringes on the dark backdrop.",
        1040,
        360,
    ),
    s.SceneSpec.init(
        .text_subpixel,
        "The word \"illusion|\" placed at fractional horizontal offsets from 4 px right of a one device " ++
            "pixel wide reference line (rows: 0 to 0.875 px in eighths), in IBM Plex Sans and Lilex at 13 " ++
            "px. Text systems that position glyphs at subpixel offsets move the word smoothly from row to " ++
            "row; others jump by whole pixels. Every row must show the same glyph shapes and spacing, and no " ++
            "glyph may be cut off or doubled.",
        560,
        440,
    ),
    s.SceneSpec.init(
        .text_baselines,
        "Text of mixed sizes and fonts in one row: 10 px Plex, 16 px Lilex, 32 px Plex SemiBold, 20 px " ++
            "Plex Italic, then a 24 px box. Rows set the cross-axis alignment. With baseline alignment the " ++
            "text must share one baseline; with start, center and end alignment the items' tops, centers or " ++
            "bottoms line up instead. Below, a paragraph wraps at a fixed width with line heights of 1, " ++
            "1.25, 1.5, 2 and 24 px: each box's height is its line count times the line height, and the text " ++
            "sits in the middle of each line.",
        980,
        560,
    ),
    s.SceneSpec.init(
        .text_shaping,
        "Shaping features with the bundled fonts. Rows: Lilex programming ligatures, which join \"=>\", " ++
            "\"!=\" and the like into single glyphs; the same with the `calt` feature off, which must show the " ++
            "characters separately; GpuiTestColor, whose \"A\" is a red color glyph and whose \"m\" is blank, " ++
            "with \"b\" falling back to Lilex in the text color; GpuiTestColor falling back to " ++
            "GpuiTestFallback, whose Bold face alone has an \"x\"; combining accents next to the same letters " ++
            "precomposed, which must look identical; kerning pairs in IBM Plex Sans; and one line mixing " ++
            "fonts, weights and slants, whose runs must share a baseline.",
        900,
        520,
    ),
    s.SceneSpec.init(
        .text_wrap,
        "Text in 180 px boxes. Cards: a paragraph wrapping at word boundaries; a word longer than the " ++
            "box, which must break inside the word; truncation with an ellipsis at the end, at the start and " ++
            "in the middle; two lines clamped with an ellipsis; a line that doesn't wrap and is clipped; tab " ++
            "stops in Lilex, where each column of letters must line up; a selection highlight across a line " ++
            "break; and right and center alignment. Line breaks fall at the same words on every platform " ++
            "unless the fonts' advances differ, which they must not, since the fonts are bundled. Across " ++
            "scale factors, breaks may move by a letter where a glyph ends within a fraction of a pixel of " ++
            "the box's edge: the 1 px border stays one device pixel at 1.25x and 1.5x, so the content box is " ++
            "slightly wider there (170.4 and 170.67 px instead of 170). In the long word this puts the break " ++
            "after \"expialidoc\" at 1x, 1.25x and 2x but after \"expialidoci\" at 1.5x.",
        860,
        472,
    ),
    s.SceneSpec.init(
        .text_decorations,
        "Decorations on text at 13 and 20 px (columns). Rows: a solid underline; a 2 px wavy underline " ++
            "in red; a strikethrough; background highlights over parts of a line that change color and " ++
            "weight inside the highlight, which must be one continuous highlight per range; an underline " ++
            "spanning a change to bold, which must be one continuous line; and a background behind a whole " ++
            "element's text. Underlines sit below the baseline without touching descenders' bottoms by more " ++
            "than their thickness; strikethroughs cross the x-height's middle.",
        980,
        400,
    ),
    s.SceneSpec.init(
        .text_scripts,
        "Text in scripts beyond Latin, drawn by the bundled Noto fonts through font fallback from IBM " ++
            "Plex Sans, at 20 px. Hebrew and Arabic must read right to left, with Arabic letters joined into " ++
            "words (the isolated row shows the same letters apart); Latin words and digits inside " ++
            "right-to-left text keep their left-to-right order; Devanagari vowel signs attach to their " ++
            "consonants, and the conjunct in नमस्ते is one cluster; Chinese, Japanese and Korean glyphs " ++
            "share a baseline with Latin text. Below, a Chinese paragraph wraps between any two characters, " ++
            "and an Arabic paragraph wraps at spaces with its lines in reading order: the first line holds " ++
            "the paragraph's first words, هذا نص, at its right end. The last row holds Private Use Area " ++
            "characters, which no bundled font covers, so they must show as crossed boxes, never in a font " ++
            "from the machine.",
        760,
        620,
    ),
    s.SceneSpec.init(
        .kitchen_sink,
        "A mock code editor window: a tab bar with the first tab active and a focused search field with " ++
            "a focus ring; a file tree with one selected row; an editor with line numbers, highlighted Rust " ++
            "code, a highlighted current line, a selection and a cursor; a completion popover with a shadow " ++
            "over the code; a scrollbar; a status bar; and a toast in the bottom right corner. The \"modal\" " ++
            "frame dims the window and shows a dialog over it. Check z-order (popover and toast above the " ++
            "code, dialog above everything), that clipped text stops at its panel's edge, and that shadows " ++
            "overlap text without hiding it.",
        960,
        600,
    ).withVariants(s.Variants.interface).withFrames(&s.kitchen_sink_frames),
    s.SceneSpec.init(
        .layout,
        "Layout edge cases in labelled cards. A four-column grid where B spans two columns and E two " ++
            "rows; boxes wrapping in a narrow flex container; three boxes justified to the start, center, " ++
            "end, with space between and with space around; growing items limited by min and max widths (the " ++
            "middle one stops at 60 px, the last starts at 80 px); and absolutely positioned children at " ++
            "each corner, one overflowing. In the last row, a div, list and uniform list each measure 160 × " ++
            "64 px inside a 200 px wide parent. Their 10% padding must leave identical 20 px gaps on all " ++
            "four sides. A popover anchored past the window's bottom right corner must move inside the " ++
            "window with an 8 px margin. Boxes are labelled so that a wrong order or size can be named.",
        900,
        560,
    ).withVariants(s.Variants.light_interface),
    s.SceneSpec.init(
        .lists_scrolled,
        "Virtualized lists scrolled into their middle. Left: a uniform list of 1000 rows, 24 px each, " ++
            "scrolled so that row 500 starts 7.5 px above the top edge. Right: a list of 200 rows of varying " ++
            "heights, scrolled to 10.5 px into row 50. Rows cut by the top and bottom edges must be clipped " ++
            "cleanly, row numbers must be consecutive with no gaps or repeats, and the alternating row " ++
            "backgrounds must line up with the row text.",
        620,
        400,
    ).withVariants(s.Variants.light_interface),
    s.SceneSpec.init(
        .states,
        "Interaction states, one per frame, driven by real mouse and keyboard events. A card holds a " ++
            "button; hovering the button also hovers the card, whose border turns accent and whose \"more\" " ++
            "dot appears. Frames: \"normal\"; \"hover\", the button lighter; \"active\", the mouse pressed on the " ++
            "button, filled with the accent color; and \"focus_visible\", after the mouse is released and " ++
            "moved away and a key is pressed, the text field focused by keyboard, its 2 px border turned " ++
            "accent without moving its text. A disabled button stays the same in every frame.",
        560,
        300,
    ).withVariants(s.Variants.light_interface).withFrames(&s.states_frames),
    s.SceneSpec.init(.still_pointer, "Rows moving under a pointer that stays where it is. Each row fills with the accent color and turns its text light while hovered. A red mark left of each panel shows the height at which the pointer rests in it. In every frame except \"covered\", the row next to the mark of the panel with the pointer is the only one highlighted, both fill and text. Frames: \"resting\", on \"Row 3\" of the left panel; \"scrolled\", 50 px further down, \"Row 5\"; \"row_inserted\", with a row \"New\" added at the top, \"Row 4\"; \"covered\", with a dialog and its backdrop over everything, no row; \"uncovered\", \"Row 4\" again; \"uniform_list_scrolled\", \"Row 7\" of the middle panel; and \"list_scrolled\", \"Row 5\" of the right panel, whose rows vary in height.", 576, 304).withVariants(s.Variants.light_interface).withFrames(&s.still_pointer_frames),
    s.SceneSpec.init(.overlays, "What draws above the rest of the window. In the middle, a panel clips its text at its bottom edge, while the deferred popover inside it reaches past that edge and covers the box that comes after the panel. On the right, a deferred box with priority 1 covers one with priority 0, although it comes first. Both look the same in every frame. Frames: \"normal\"; \"tooltip\", below and right of the pointer on the \"Tooltip\" button, over the popover; \"tooltip_in_corner\", above and left of the pointer on the \"Corner\" button; \"tooltip_too_wide\", which fits on neither side of the pointer on the \"Wide\" button and ends at the window's right edge; \"drag\", with a preview of the dragged item at the pointer over the drop target, whose border turns accent; and \"menu\", a deferred menu over the \"Tooltip\" button and the \"Behind\" button, with its second item hovered, while \"Behind\" keeps its gray border.", 560, 360).withVariants(s.Variants.light_interface).withFrames(&s.overlays_frames),
    s.SceneSpec.init(
        .animation_frames,
        "Animations captured at 0, 250, 500 and 1000 ms of a one second animation, with the clock " ++
            "advanced by the test scheduler. Rows: a box moving 300 px right with ease-in-out easing (at 250 " ++
            "ms it has moved less than a quarter of the way, at 500 ms exactly half); a box fading in from " ++
            "transparent; a box growing from 20 to 120 px wide; and an arrow turning clockwise a full " ++
            "circle, pointing right, down, left and right again in the four frames. At 1000 ms every " ++
            "animation is at its end state.",
        560,
        300,
    ).withVariants(s.Variants.animation).withFrames(&s.animation_steps),
};
pub const SCRIPT_SAMPLES = [_]struct { []const u8, []const u8 }{
    .{ "Hebrew, RTL", "שלום עולם" },
    .{ "Arabic, joined", "مرحبا بالعالم" },
    .{ "Arabic, isolated", "م ر ح ب ا" },
    .{ "RTL with Latin", "Hello שלום 123 world" },
    .{ "Arabic with digits", "العدد 42 مكتوب" },
    .{ "Devanagari", "नमस्ते दुनिया" },
    .{ "Chinese", "你好，世界。排版测试" },
    .{ "Japanese", "こんにちは、世界。カタカナと漢字" },
    .{ "Korean", "안녕하세요, 세계" },
    .{ "CJK with Latin", "GPUI 渲染测试 Rendering テスト 123" },
};
pub const WRAPPED_SCRIPT_SAMPLES = [_]struct { []const u8, []const u8 }{
    .{ "Chinese, wrapped", "这是一段用于测试自动换行的中文文本，每个汉字之间都可以断行。" },
    .{ "Arabic, wrapped", "هذا نص عربي طويل لاختبار التفاف الأسطر من اليمين إلى اليسار" },
};
