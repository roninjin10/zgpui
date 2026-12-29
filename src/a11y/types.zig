//! Portable adapter data for the Zig rewrite of crates/gpui/src/window/a11y.rs,
//! elements/interactivity.rs and element.rs (zed-industries/gpui, Apache-2.0).
//! These are semantic values. Adapters map named variants to their native APIs.
//! Input slices are borrowed. The tree builder copies them on insertion.
const std = @import("std");
const geometry = @import("../geometry.zig");
const Allocator = std.mem.Allocator;

pub const NodeId = u64;
pub const root_node_id: NodeId = 0;
pub const TreeId = enum(u128) { root = 0, _ };
pub const TreeInfo = struct { root: NodeId = root_node_id };
pub const Bounds = geometry.Bounds(geometry.Pixels);
pub const Size = geometry.Size(geometry.Pixels);
pub const Point = geometry.Point(f64);

/// Physical pixel edges in window coordinates.
pub const Rect = struct {
    x0: f64 = 0,
    y0: f64 = 0,
    x1: f64 = 0,
    y1: f64 = 0,

    /// The root describes the entire client area, without edge snapping.
    pub fn viewport(size: Size, scale: f32) Rect {
        return .{ .x1 = size.width.value * scale, .y1 = size.height.value * scale };
    }
};

fn edge(value: f32, scale: f32) f64 {
    const physical = value * scale;
    return std.math.copysign(@ceil(@abs(physical) - 0.5), physical);
}

/// Snap each edge independently in f32. GPUI resolves half-pixel ties toward zero.
pub fn a11yDeviceRect(bounds: Bounds, scale: f32) Rect {
    const x = bounds.origin.x.value;
    const y = bounds.origin.y.value;
    return .{
        .x0 = edge(x, scale),
        .y0 = edge(y, scale),
        .x1 = edge(x + bounds.size.width.value, scale),
        .y1 = edge(y + bounds.size.height.value, scale),
    };
}

pub const Role = enum {
    unknown,
    text_run,
    cell,
    label,
    image,
    link,
    row,
    list_item,
    list_marker,
    tree_item,
    list_box_option,
    menu_item,
    menu_list_option,
    paragraph,
    generic_container,
    check_box,
    radio_button,
    text_input,
    button,
    default_button,
    pane,
    row_header,
    column_header,
    row_group,
    list,
    table,
    layout_table_cell,
    layout_table_row,
    layout_table,
    @"switch",
    menu,
    multiline_text_input,
    search_input,
    date_input,
    date_time_input,
    week_input,
    month_input,
    time_input,
    email_input,
    number_input,
    password_input,
    phone_number_input,
    url_input,
    abbr,
    alert,
    alert_dialog,
    application,
    article,
    audio,
    banner,
    blockquote,
    canvas,
    caption,
    caret,
    code,
    color_well,
    combo_box,
    editable_combo_box,
    complementary,
    comment,
    content_deletion,
    content_insertion,
    content_info,
    definition,
    description_list,
    details,
    dialog,
    disclosure_triangle,
    document,
    embedded_object,
    emphasis,
    feed,
    figure_caption,
    figure,
    footer,
    form,
    grid,
    grid_cell,
    group,
    header,
    heading,
    iframe,
    iframe_presentational,
    ime_candidate,
    keyboard,
    legend,
    line_break,
    list_box,
    log,
    main,
    mark,
    marquee,
    math,
    menu_bar,
    menu_item_check_box,
    menu_item_radio,
    menu_list_popup,
    meter,
    navigation,
    note,
    plugin_object,
    progress_indicator,
    radio_group,
    region,
    root_web_area,
    ruby,
    ruby_annotation,
    scroll_bar,
    scroll_view,
    search,
    section,
    section_footer,
    section_header,
    slider,
    spin_button,
    splitter,
    status,
    strong,
    suggestion,
    svg_root,
    tab,
    tab_list,
    tab_panel,
    term,
    time,
    timer,
    title_bar,
    toolbar,
    tooltip,
    tree,
    tree_grid,
    video,
    web_view,
    window,
    pdf_actionable_highlight,
    pdf_root,
    graphics_document,
    graphics_object,
    graphics_symbol,
    doc_abstract,
    doc_acknowledgements,
    doc_afterword,
    doc_appendix,
    doc_back_link,
    doc_biblio_entry,
    doc_bibliography,
    doc_biblio_ref,
    doc_chapter,
    doc_colophon,
    doc_conclusion,
    doc_cover,
    doc_credit,
    doc_credits,
    doc_dedication,
    doc_endnote,
    doc_endnotes,
    doc_epigraph,
    doc_epilogue,
    doc_errata,
    doc_example,
    doc_footnote,
    doc_foreword,
    doc_glossary,
    doc_gloss_ref,
    doc_index,
    doc_introduction,
    doc_note_ref,
    doc_notice,
    doc_page_break,
    doc_page_footer,
    doc_page_header,
    doc_page_list,
    doc_part,
    doc_preface,
    doc_prologue,
    doc_pullquote,
    doc_qna,
    doc_subtitle,
    doc_tip,
    doc_toc,
    list_grid,
    terminal,
};

/// Order also determines the order of actions in debug dumps.
pub const Action = enum {
    click,
    focus,
    blur,
    collapse,
    expand,
    custom_action,
    decrement,
    increment,
    hide_tooltip,
    show_tooltip,
    replace_selected_text,
    scroll_down,
    scroll_left,
    scroll_right,
    scroll_up,
    scroll_into_view,
    scroll_to_point,
    set_scroll_offset,
    set_text_selection,
    set_sequential_focus_navigation_starting_point,
    set_value,
    show_context_menu,
};
pub const Toggled = enum { false, true, mixed };
pub const Orientation = enum { horizontal, vertical };
pub const TextDirection = enum { left_to_right, right_to_left, top_to_bottom, bottom_to_top };
pub const TextPosition = struct { node: NodeId, character_index: usize };
pub const TextSelection = struct { anchor: TextPosition, focus: TextPosition };
pub const ScrollUnit = enum { item, page };
pub const ScrollHint = enum { top_left, bottom_right, top_edge, bottom_edge, left_edge, right_edge };
pub const ActionData = union(enum) {
    custom_action: i32,
    value: []const u8,
    numeric_value: f64,
    scroll_unit: ScrollUnit,
    scroll_hint: ScrollHint,
    scroll_to_point: Point,
    set_scroll_offset: Point,
    set_text_selection: TextSelection,
};

pub const ActionRequest = struct {
    action: Action,
    target_tree: TreeId = .root,
    target_node: NodeId,
    data: ?ActionData = null,

    /// Make an owned copy suitable for delivery on another thread.
    pub fn clone(self: ActionRequest, allocator: Allocator) !ActionRequest {
        var copy = self;
        if (self.data) |data| {
            if (data == .value) copy.data = .{ .value = try allocator.dupe(u8, data.value) };
        }
        return copy;
    }

    /// Only for owned copies returned by clone.
    pub fn deinit(self: *ActionRequest, allocator: Allocator) void {
        if (self.data) |data| {
            if (data == .value) allocator.free(data.value);
        }
        self.* = undefined;
    }
};

/// Character boundaries come from the editor. A selectable unit can contain
/// multiple scalars, including a trailing CRLF. Words are indexed in units.
pub const TextRun = struct {
    character_lengths: []const u8,
    word_starts: []const u8 = &.{},
    character_positions: ?[]const f32 = null,
    character_widths: ?[]const f32 = null,
    text_direction: ?TextDirection = null,
    previous_on_line: ?NodeId = null,
    next_on_line: ?NodeId = null,

    pub fn validate(self: TextRun, value: []const u8) error{InvalidTextRun}!void {
        const count = self.character_lengths.len;
        if (self.character_positions) |p| if (p.len != count) return error.InvalidTextRun;
        if (self.character_widths) |w| if (w.len != count) return error.InvalidTextRun;
        var rest = value;
        for (self.character_lengths) |len| {
            if (len == 0 or len > rest.len or !std.unicode.utf8ValidateSlice(rest[0..len]))
                return error.InvalidTextRun;
            rest = rest[len..];
            if (rest.len > 0 and rest[0] == '\n' and value[value.len - rest.len - 1] == '\r')
                return error.InvalidTextRun;
        }
        if (rest.len != 0) return error.InvalidTextRun;
        for (self.word_starts, 0..) |index, i| {
            if (index >= count or (i > 0 and self.word_starts[i - 1] >= index)) return error.InvalidTextRun;
        }
    }

    pub fn byteOffset(self: TextRun, character_index: usize) ?usize {
        if (character_index > self.character_lengths.len) return null;
        var offset: usize = 0;
        for (self.character_lengths[0..character_index]) |length| offset += length;
        return offset;
    }

    pub fn characterIndex(self: TextRun, byte_offset: usize) ?usize {
        var offset: usize = 0;
        for (self.character_lengths, 0..) |length, i| {
            if (offset == byte_offset) return i;
            offset += length;
        }
        return if (offset == byte_offset) self.character_lengths.len else null;
    }

    fn copyInto(self: TextRun, arena: Allocator) !TextRun {
        var copy = self;
        copy.character_lengths = try arena.dupe(u8, self.character_lengths);
        copy.word_starts = try arena.dupe(u8, self.word_starts);
        if (self.character_positions) |p| copy.character_positions = try arena.dupe(f32, p);
        if (self.character_widths) |w| copy.character_widths = try arena.dupe(f32, w);
        return copy;
    }
};

/// All strings are UTF-8. Absence differs from an explicit false, zero or empty value.
pub const Node = struct {
    role: Role,
    bounds: ?Rect = null,
    children: []const NodeId = &.{},
    actions: std.EnumSet(Action) = .empty,
    author_id: ?[]const u8 = null,
    label: ?[]const u8 = null,
    description: ?[]const u8 = null,
    value: ?[]const u8 = null,
    keyboard_shortcut: ?[]const u8 = null,
    access_key: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    role_description: ?[]const u8 = null,
    disabled: bool = false,
    selected: ?bool = null,
    expanded: ?bool = null,
    toggled: ?Toggled = null,
    orientation: ?Orientation = null,
    numeric_value: ?f64 = null,
    min_numeric_value: ?f64 = null,
    max_numeric_value: ?f64 = null,
    numeric_value_step: ?f64 = null,
    level: ?usize = null,
    position_in_set: ?usize = null,
    size_of_set: ?usize = null,
    row_index: ?usize = null,
    column_index: ?usize = null,
    row_count: ?usize = null,
    column_count: ?usize = null,
    text_run: ?TextRun = null,
    text_selection: ?TextSelection = null,

    pub fn init(role: Role) Node {
        return .{ .role = role };
    }

    pub fn text(value: []const u8) Node {
        return .{ .role = .label, .value = value };
    }

    pub fn textRun(value: []const u8, run: TextRun) !Node {
        try run.validate(value);
        return .{ .role = .text_run, .value = value, .text_run = run };
    }

    pub fn addAction(self: *Node, action: Action) void {
        self.actions.insert(action);
    }

    pub fn supportsAction(self: *const Node, action: Action) bool {
        return self.actions.contains(action);
    }

    /// Duplicate every borrowed slice in a frame arena. The arena owns partial
    /// copies too, so the operation can fail before publishing any node.
    pub fn copyInto(self: *const Node, arena: Allocator) !Node {
        var copy = self.*;
        if (self.text_run) |run| {
            if (self.role != .text_run) return error.InvalidTextRun;
            try run.validate(self.value orelse return error.InvalidTextRun);
            copy.text_run = try run.copyInto(arena);
        } else if (self.role == .text_run) return error.InvalidTextRun;
        inline for (@typeInfo(Node).@"struct".field_names) |name| {
            if (@FieldType(Node, name) == ?[]const u8) {
                if (@field(self, name)) |s| {
                    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
                    @field(copy, name) = try arena.dupe(u8, s);
                }
            }
        }
        copy.children = try arena.dupe(NodeId, self.children);
        return copy;
    }

    pub fn eql(self: *const Node, other: *const Node) bool {
        return equalContents(self.*, other.*);
    }
};

fn equalContents(a: anytype, b: @TypeOf(a)) bool {
    return switch (@typeInfo(@TypeOf(a))) {
        .pointer => |info| std.mem.eql(info.child, a, b),
        .optional => if (a) |x| b != null and equalContents(x, b.?) else b == null,
        .@"struct" => |info| blk: {
            inline for (info.field_names) |name| {
                if (!equalContents(@field(a, name), @field(b, name))) break :blk false;
            }
            break :blk true;
        },
        else => a == b,
    };
}

/// GPUI interactive element properties, before conversion to adapter units.
pub const AriaProperties = struct {
    author_id: ?[]const u8 = null,
    label: ?[]const u8 = null,
    description: ?[]const u8 = null,
    keyshortcuts: ?[]const u8 = null,
    selected: ?bool = null,
    disabled: bool = false,
    expanded: ?bool = null,
    toggled: ?Toggled = null,
    numeric_value: ?f64 = null,
    min_numeric_value: ?f64 = null,
    max_numeric_value: ?f64 = null,
    numeric_value_step: ?f64 = null,
    value: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    orientation: ?Orientation = null,
    level: ?usize = null,
    position_in_set: ?usize = null,
    size_of_set: ?usize = null,
    row_index: ?usize = null,
    column_index: ?usize = null,
    row_count: ?usize = null,
    column_count: ?usize = null,

    pub fn writeTo(self: AriaProperties, node: *Node) void {
        inline for (@typeInfo(AriaProperties).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "disabled")) {
                if (self.disabled) node.disabled = true;
            } else if (comptime std.mem.eql(u8, name, "position_in_set")) {
                if (self.position_in_set) |p| {
                    if (p > 0) node.position_in_set = p - 1;
                }
            } else if (comptime std.mem.eql(u8, name, "keyshortcuts")) {
                if (self.keyshortcuts) |s| node.keyboard_shortcut = s;
            } else if (@field(self, name)) |v| @field(node, name) = v;
        }
    }
};

/// Div filters generic containers. Custom elements can still use any role.
pub fn divRole(role: ?Role) ?Role {
    return if (role == .generic_container) null else role;
}
