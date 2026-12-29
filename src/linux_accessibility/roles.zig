//! AccessKit semantics mapped to AT-SPI2 enums. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
//! Consumer semantics follow accesskit_consumer 0.38.0 node.rs and filters.rs
//! (Apache-2.0, Copyright The AccessKit Authors).
const std = @import("std");
const ax = @import("../a11y.zig");

/// Numeric values are the AT-SPI protocol ABI, independent of GPUI's enum order.
pub const Role = enum(u32) {
    alert = 2,
    canvas = 6,
    check_box = 7,
    check_menu_item = 8,
    color_chooser = 9,
    combo_box = 11,
    date_editor = 12,
    dialog = 16,
    frame = 23,
    image = 27,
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
    form = 87,
    link = 88,
    table_row = 90,
    tree_item = 91,
    document_text = 94,
    document_web = 95,
    comment = 97,
    list_box = 98,
    grouping = 99,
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
    return switch (n.role) {
        .window => .frame,
        .application => .application,
        .dialog, .alert_dialog => .dialog,
        .alert => .alert,
        .label => .label,
        .text_run => .static,
        .image, .svg_root, .graphics_symbol, .doc_cover => .image,
        .link, .doc_back_link, .doc_biblio_ref, .doc_gloss_ref, .doc_note_ref => .link,
        .list_item, .list_marker, .list_box_option, .menu_list_option, .doc_biblio_entry, .doc_endnote => .list_item,
        .tree_item => .tree_item,
        .tree => .tree,
        .tree_grid => .tree_table,
        .list => .list,
        .list_box => .list_box,
        .menu_bar => .menu_bar,
        .menu => .menu,
        .menu_list_popup => .popup_menu,
        .menu_item => .menu_item,
        .menu_item_radio => .radio_menu_item,
        .menu_item_check_box => .check_menu_item,
        .button, .default_button, .disclosure_triangle => if (n.toggled != null) .toggle_button else .push_button,
        .radio_button => .radio_button,
        .@"switch", .check_box => .check_box,
        .text_input, .search_input, .email_input, .phone_number_input, .url_input => .entry,
        .date_input, .date_time_input, .week_input, .month_input, .time_input => .date_editor,
        .password_input => .password_text,
        .multiline_text_input => .text,
        .number_input, .spin_button => .spin_button,
        .combo_box, .editable_combo_box => .combo_box,
        .tab => .page_tab,
        .tab_list => .page_tab_list,
        .tab_panel, .pane, .generic_container => .panel,
        .slider => .slider,
        .splitter => .separator,
        .scroll_bar => .scroll_bar,
        .scroll_view => .scroll_pane,
        .toolbar => .tool_bar,
        .tooltip => .tool_tip,
        .title_bar => .title_bar,
        .cell, .grid_cell, .layout_table_cell => .table_cell,
        .row, .layout_table_row => .table_row,
        .row_header => .table_row_header,
        .column_header => .table_column_header,
        .table, .grid, .list_grid, .layout_table => .table,
        .caption, .figure_caption => .caption,
        .canvas => .canvas,
        .color_well => .color_chooser,
        .progress_indicator => .progress_bar,
        .meter => .level_bar,
        .terminal => .terminal,
        .status => .status_bar,
        .log => .log,
        .timer => .timer,
        .paragraph => .paragraph,
        .heading, .doc_subtitle => .heading,
        .blockquote, .doc_epigraph, .doc_pullquote => .block_quote,
        .article => .article,
        .document, .graphics_document => .document_frame,
        .pdf_root => .document_text,
        .root_web_area, .web_view => .document_web,
        .iframe, .embedded_object, .plugin_object => .embedded,
        .description_list => .description_list,
        .term => .description_term,
        .definition => .definition,
        .comment => .comment,
        .doc_footnote => .footnote,
        .content_insertion => .content_insertion,
        .content_deletion => .content_deletion,
        .form => .form,
        .header, .section_header, .doc_page_header => .header,
        .footer, .section_footer, .doc_page_footer => .footer,
        .banner, .complementary, .content_info, .main, .navigation, .region, .search, .doc_toc, .doc_index, .doc_bibliography => .landmark,
        .audio => .audio,
        .video => .video,
        .marquee => .marquee,
        .mark, .pdf_actionable_highlight => .mark,
        .math => .math,
        .suggestion => .suggestion,
        .group, .radio_group, .row_group, .details, .figure, .graphics_object => .grouping,
        .unknown, .caret, .ime_candidate, .keyboard, .iframe_presentational => .unknown,
        .abbr, .code, .emphasis, .legend, .line_break, .ruby, .ruby_annotation, .strong, .time => .static,
        .section, .note, .feed, .doc_abstract, .doc_acknowledgements, .doc_afterword, .doc_appendix, .doc_chapter, .doc_colophon, .doc_conclusion, .doc_credit, .doc_credits, .doc_dedication, .doc_endnotes, .doc_epilogue, .doc_errata, .doc_example, .doc_foreword, .doc_glossary, .doc_introduction, .doc_notice, .doc_page_break, .doc_page_list, .doc_part, .doc_preface, .doc_prologue, .doc_qna, .doc_tip => .section,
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
        .list_box, .tab_list, .tree, .tree_grid, .list_grid, .grid, .menu_list_popup, .radio_group => true,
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
    if (text and n.supportsAction(.set_text_selection)) bits |= State.selectable_text.bit();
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
