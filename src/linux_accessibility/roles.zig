//! AccessKit semantics mapped to AT-SPI2 enums. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
//! Consumer semantics follow accesskit_consumer 0.38.0 and 0.39.3. Role
//! dispatch follows accesskit_atspi_common 0.21.2 node.rs and the protocol
//! IDs in atspi-common 0.13.0 role.rs. AccessKit is Apache-2.0,
//! Copyright The AccessKit Authors.
const std = @import("std");
const ax = @import("../a11y.zig");

/// Numeric values are the AT-SPI protocol ABI, independent of GPUI's enum order.
pub const Role = enum(u32) {
    alert = 2,
    canvas = 6,
    check_box = 7,
    check_menu_item = 8,
    color_chooser = 9,
    column_header = 10,
    combo_box = 11,
    date_editor = 12,
    dialog = 16,
    frame = 23,
    image = 27,
    internal_frame = 28,
    label = 29,
    list = 31,
    list_item = 32,
    menu = 33,
    menu_bar = 34,
    menu_item = 35,
    page_tab = 37,
    page_tab_list = 38,
    panel = 39,
    password_text = 40,
    popup_menu = 41,
    progress_bar = 42,
    push_button = 43,
    radio_button = 44,
    radio_menu_item = 45,
    row_header = 47,
    scroll_bar = 48,
    scroll_pane = 49,
    separator = 50,
    slider = 51,
    spin_button = 52,
    status_bar = 54,
    table = 55,
    table_cell = 56,
    table_column_header = 57,
    table_row_header = 58,
    terminal = 60,
    text = 61,
    toggle_button = 62,
    tool_bar = 63,
    tool_tip = 64,
    tree = 65,
    tree_table = 66,
    unknown = 67,
    window = 69,
    extended = 70,
    header = 71,
    footer = 72,
    paragraph = 73,
    application = 75,
    embedded = 78,
    entry = 79,
    caption = 81,
    document_frame = 82,
    heading = 83,
    section = 85,
    redundant_object = 86,
    form = 87,
    link = 88,
    table_row = 90,
    tree_item = 91,
    document_text = 94,
    document_web = 95,
    comment = 97,
    list_box = 98,
    grouping = 99,
    notification = 101,
    level_bar = 103,
    title_bar = 104,
    block_quote = 105,
    audio = 106,
    video = 107,
    definition = 108,
    article = 109,
    landmark = 110,
    log = 111,
    marquee = 112,
    math = 113,
    timer = 115,
    static = 116,
    description_list = 121,
    description_term = 122,
    description_value = 123,
    footnote = 124,
    content_deletion = 125,
    content_insertion = 126,
    mark = 127,
    suggestion = 128,
    pub fn name(self: Role) []const u8 {
        inline for (std.enums.values(Role)) |r| {
            if (self == r) return comptime blk: {
                var result = @tagName(r)[0..@tagName(r).len].*;
                for (&result) |*c| if (c.* == '_') {
                    c.* = ' ';
                };
                const stable = result;
                break :blk &stable;
            };
        }
        unreachable;
    }
};

pub fn role(n: *const ax.Node) Role {
    if (n.role_description != null) return .extended;
    return switch (n.role) {
        .button => if (n.toggled != null) .toggle_button else .push_button,
        .alert_dialog => .alert,
        .canvas => .canvas,
        .check_box => .check_box,
        .menu_item_check_box => .check_menu_item,
        .column_header => .column_header,
        .combo_box, .editable_combo_box => .combo_box,
        .date_input, .date_time_input, .week_input, .month_input, .time_input => .date_editor,
        .dialog => .dialog,
        .window => .frame,
        .doc_cover, .graphics_symbol, .image => .image,
        .iframe, .iframe_presentational => .internal_frame,
        .legend, .label => .label,
        .list => .list,
        .doc_biblio_entry, .doc_endnote, .list_box_option, .list_item => .list_item,
        .menu, .menu_list_popup => .menu,
        .menu_bar => .menu_bar,
        .menu_item, .menu_list_option => .menu_item,
        .tab => .page_tab,
        .tab_list => .page_tab_list,
        .details, .figure, .feed, .graphics_object, .group, .pane, .scroll_view, .radio_group, .row_group, .web_view => .panel,
        .password_input => .password_text,
        .progress_indicator => .progress_bar,
        .default_button, .color_well, .pdf_actionable_highlight => .push_button,
        .radio_button => .radio_button,
        .menu_item_radio => .radio_menu_item,
        .row_header => .row_header,
        .scroll_bar => .scroll_bar,
        .tab_panel => .scroll_pane,
        .doc_page_break, .splitter => .separator,
        .slider => .slider,
        .spin_button => .spin_button,
        .status => .status_bar,
        .grid, .list_grid, .table => .table,
        .cell, .grid_cell => .table_cell,
        .terminal => .terminal,
        .@"switch", .disclosure_triangle => .toggle_button,
        .toolbar => .tool_bar,
        .tooltip => .tool_tip,
        .tree => .tree,
        .tree_grid => .tree_table,
        .caret, .unknown => .unknown,
        .doc_page_header, .section_header => .header,
        .doc_page_footer, .section_footer => .footer,
        .paragraph => .paragraph,
        .application, .embedded_object, .plugin_object => .embedded,
        .text_input, .multiline_text_input, .search_input, .email_input, .number_input, .phone_number_input, .url_input => .entry,
        .caption, .figure_caption => .caption,
        .document, .graphics_document, .pdf_root, .svg_root => .document_frame,
        .doc_subtitle, .heading => .heading,
        .comment,
        .suggestion,
        .doc_abstract,
        .doc_colophon,
        .doc_credit,
        .doc_dedication,
        .doc_epigraph,
        .doc_example,
        .doc_pullquote,
        .doc_qna,
        .generic_container,
        .ruby,
        .layout_table,
        .layout_table_cell,
        .layout_table_row,
        .section,
        => .section,
        .ime_candidate, .keyboard => .redundant_object,
        .form => .form,
        .doc_back_link, .doc_biblio_ref, .doc_gloss_ref, .doc_note_ref, .link => .link,
        .row => .table_row,
        .tree_item => .tree_item,
        .root_web_area => .document_web,
        .doc_notice, .doc_tip, .note => .comment,
        .list_box => .list_box,
        .alert => .notification,
        .meter => .level_bar,
        .title_bar => .title_bar,
        .blockquote => .block_quote,
        .audio => .audio,
        .video => .video,
        .article => .article,
        .banner,
        .header,
        .complementary,
        .content_info,
        .footer,
        .doc_acknowledgements,
        .doc_afterword,
        .doc_appendix,
        .doc_bibliography,
        .doc_chapter,
        .doc_conclusion,
        .doc_credits,
        .doc_endnotes,
        .doc_epilogue,
        .doc_errata,
        .doc_foreword,
        .doc_glossary,
        .doc_index,
        .doc_introduction,
        .doc_page_list,
        .doc_part,
        .doc_preface,
        .doc_prologue,
        .doc_toc,
        .main,
        .navigation,
        .region,
        .search,
        => .landmark,
        .log => .log,
        .marquee => .marquee,
        .math => .math,
        .timer => .timer,
        .text_run, .line_break, .list_marker, .mark, .ruby_annotation, .abbr, .code, .emphasis, .strong, .time => .static,
        .description_list => .description_list,
        .term => .description_term,
        .definition => .description_value,
        .doc_footnote => .footnote,
        .content_deletion => .content_deletion,
        .content_insertion => .content_insertion,
    };
}

pub fn input(r: ax.Role) bool {
    return switch (r) {
        .text_input, .multiline_text_input, .search_input, .date_input, .date_time_input, .week_input, .month_input, .time_input, .email_input, .number_input, .password_input, .phone_number_input, .url_input, .editable_combo_box, .spin_button => true,
        else => false,
    };
}
pub fn takesLabel(r: ax.Role) bool {
    return switch (r) {
        .button, .check_box, .default_button, .link, .menu_item, .menu_item_check_box, .menu_item_radio, .radio_button => true,
        else => false,
    };
}
pub fn selection(r: ax.Role) bool {
    return switch (r) {
        .combo_box, .editable_combo_box, .grid, .list_box, .list_grid, .menu, .menu_bar, .menu_list_popup, .radio_group, .tab_list, .toolbar, .tree, .tree_grid => true,
        else => false,
    };
}

pub const State = enum(u6) {
    active = 1,
    checked = 4,
    collapsed = 5,
    defunct = 6,
    editable = 7,
    enabled = 8,
    expandable = 9,
    expanded = 10,
    focusable = 11,
    focused = 12,
    horizontal = 14,
    multi_line = 17,
    pressed = 20,
    selectable = 22,
    selected = 23,
    sensitive = 24,
    showing = 25,
    single_line = 26,
    vertical = 29,
    visible = 30,
    indeterminate = 32,
    selectable_text = 38,
    is_default = 39,
    checkable = 41,
    read_only = 43,
    pub fn bit(self: State) u64 {
        return @as(u64, 1) << @backingInt(self);
    }
    pub fn name(self: State) []const u8 {
        return switch (self) {
            .multi_line => "multi-line",
            .single_line => "single-line",
            .selectable_text => "selectable-text",
            .is_default => "is-default",
            .read_only => "read-only",
            else => @tagName(self),
        };
    }
};

pub fn states(n: *const ax.Node, root: bool, active: bool, focus: bool, text: bool) u64 {
    var bits = State.visible.bit() | State.showing.bit();
    if (!n.disabled) bits |= State.enabled.bit() | State.sensitive.bit();
    if (root and active) bits |= State.active.bit();
    if (n.supportsAction(.focus) or focus) bits |= State.focusable.bit();
    if (focus and active) bits |= State.focused.bit();
    if (n.role == .default_button) bits |= State.is_default.bit();
    if (n.role == .progress_indicator and n.numeric_value == null) bits |= State.indeterminate.bit();
    if (n.toggled) |v| {
        const button = role(n) == .toggle_button;
        if (!button) bits |= State.checkable.bit();
        if (v == .true) bits |= if (button) State.pressed.bit() else State.checked.bit();
        if (v == .mixed) bits |= State.indeterminate.bit();
    }
    if (n.selected) |selected| {
        if (!n.disabled) bits |= State.selectable.bit();
        if (selected) bits |= State.selected.bit();
    }
    if (n.expanded) |expanded| bits |= State.expandable.bit() | (if (expanded) State.expanded.bit() else State.collapsed.bit());
    const orient: ?ax.Orientation = n.orientation orelse switch (n.role) {
        .list_box => .vertical,
        .tab_list => .horizontal,
        else => null,
    };
    if (orient) |o| bits |= if (o == .horizontal) State.horizontal.bit() else State.vertical.bit();
    if (input(n.role)) {
        bits |= if (n.role == .multiline_text_input) State.multi_line.bit() else State.single_line.bit();
        if (!n.disabled) bits |= State.editable.bit();
    } else if (text) bits |= State.read_only.bit();
    if (input(n.role) or (text and n.supportsAction(.set_text_selection))) bits |= State.selectable_text.bit();
    return bits;
}

/// Actions represented by their own Component, Text or Value methods are
/// excluded here. Keep click first for clients that invoke the default action.
pub const Action = struct { action: ax.Action, name: []const u8 };
pub const actions = [_]Action{
    .{ .action = .click, .name = "click" },               .{ .action = .expand, .name = "expand" },                                                                                 .{ .action = .collapse, .name = "collapse" },
    .{ .action = .increment, .name = "increment" },       .{ .action = .decrement, .name = "decrement" },                                                                           .{ .action = .show_context_menu, .name = "show context menu" },
    .{ .action = .show_tooltip, .name = "show tooltip" }, .{ .action = .hide_tooltip, .name = "hide tooltip" },                                                                     .{ .action = .scroll_up, .name = "scroll up" },
    .{ .action = .scroll_down, .name = "scroll down" },   .{ .action = .scroll_left, .name = "scroll left" },                                                                       .{ .action = .scroll_right, .name = "scroll right" },
    .{ .action = .blur, .name = "blur" },                 .{ .action = .set_sequential_focus_navigation_starting_point, .name = "set sequential focus navigation starting point" },
};
pub fn actionAt(n: *const ax.Node, index: usize) ?Action {
    var i: usize = 0;
    for (actions) |act| {
        if (!n.supportsAction(act.action)) continue;
        if (i == index) return act;
        i += 1;
    }
    return null;
}
pub fn actionCount(n: *const ax.Node) usize {
    var count: usize = 0;
    for (actions) |act| count += @intFromBool(n.supportsAction(act.action));
    return count;
}
