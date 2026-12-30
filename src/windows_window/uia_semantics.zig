//! UIA control types, ARIA names and selection conventions for GPUI.
//! Ported from accesskit_windows 0.35.3 and accesskit_consumer 0.39.3,
//! src/node.rs (Copyright The AccessKit Authors, Apache-2.0).
//! This module is independent of COM. Its inputs borrow immutable frames.
const std = @import("std");
const ax = @import("../a11y.zig");
const Id = ax.NodeId;
const Allocator = std.mem.Allocator;

pub fn controlType(role: ax.Role) i32 {
    return switch (role) {
        .button, .default_button, .@"switch", .color_well, .disclosure_triangle => 50000, // Button
        .check_box, .menu_item_check_box => 50002, // CheckBox
        .combo_box, .editable_combo_box => 50003, // ComboBox
        .text_input,
        .multiline_text_input,
        .search_input,
        .date_input,
        .date_time_input,
        .week_input,
        .month_input,
        .time_input,
        .email_input,
        .number_input,
        .password_input,
        .phone_number_input,
        .url_input,
        => 50004, // Edit
        .link, .doc_back_link, .doc_biblio_ref, .doc_gloss_ref, .doc_note_ref => 50005, // Hyperlink
        .image, .canvas, .svg_root, .graphics_symbol, .doc_cover => 50006, // Image
        .list_item, .list_box_option, .menu_list_option, .term, .doc_biblio_entry, .doc_endnote, .doc_footnote => 50007, // ListItem
        .list, .description_list, .list_box, .menu_list_popup => 50008, // List
        .menu => 50009, // Menu
        .menu_bar => 50010, // MenuBar
        .menu_item => 50011, // MenuItem
        .meter, .progress_indicator => 50012, // ProgressBar
        .radio_button, .menu_item_radio => 50013, // RadioButton
        .scroll_bar => 50014, // ScrollBar
        .slider => 50015, // Slider
        .spin_button => 50016, // Spinner
        .status => 50017, // StatusBar
        .tab_list => 50018, // Tab
        .tab => 50019, // TabItem
        .label,
        .abbr,
        .alert,
        .caption,
        .code,
        .emphasis,
        .figure_caption,
        .heading,
        .legend,
        .line_break,
        .mark,
        .marquee,
        .ruby_annotation,
        .strong,
        .time,
        => 50020, // Text
        .toolbar => 50021, // ToolBar
        .tooltip => 50022, // ToolTip
        .tree => 50023, // Tree
        .tree_item => 50024, // TreeItem
        .unknown, .text_run, .pdf_actionable_highlight => 50025, // Custom
        .list_marker,
        .paragraph,
        .generic_container,
        .row_group,
        .article,
        .audio,
        .banner,
        .blockquote,
        .caret,
        .complementary,
        .comment,
        .content_deletion,
        .content_insertion,
        .content_info,
        .definition,
        .details,
        .feed,
        .figure,
        .footer,
        .form,
        .group,
        .header,
        .iframe_presentational,
        .log,
        .main,
        .math,
        .navigation,
        .note,
        .plugin_object,
        .radio_group,
        .region,
        .ruby,
        .search,
        .section,
        .section_footer,
        .section_header,
        .suggestion,
        .video,
        .doc_abstract,
        .doc_acknowledgements,
        .doc_afterword,
        .doc_appendix,
        .doc_bibliography,
        .doc_chapter,
        .doc_colophon,
        .doc_conclusion,
        .doc_credit,
        .doc_credits,
        .doc_dedication,
        .doc_endnotes,
        .doc_epigraph,
        .doc_epilogue,
        .doc_errata,
        .doc_example,
        .doc_foreword,
        .doc_glossary,
        .doc_index,
        .doc_introduction,
        .doc_notice,
        .doc_page_footer,
        .doc_page_header,
        .doc_page_list,
        .doc_part,
        .doc_preface,
        .doc_prologue,
        .doc_pullquote,
        .doc_qna,
        .doc_subtitle,
        .doc_tip,
        .doc_toc,
        => 50026, // Group
        .grid, .tree_grid, .list_grid => 50028, // DataGrid
        .cell, .grid_cell, .row, .row_header, .column_header, .layout_table_cell, .layout_table_row => 50029, // DataItem
        .document, .terminal, .iframe, .root_web_area, .web_view, .pdf_root, .graphics_document => 50030, // Document
        .alert_dialog, .dialog, .window => 50032, // Window
        .pane, .application, .embedded_object, .ime_candidate, .keyboard, .scroll_view, .tab_panel, .timer, .title_bar, .graphics_object => 50033, // Pane
        .table, .layout_table => 50036, // Table
        .splitter, .doc_page_break => 50038, // Separator
    };
}

pub fn ariaRole(role: ax.Role) ?[]const u8 {
    return switch (role) {
        .alert => "alert",
        .alert_dialog => "alertdialog",
        .application => "application",
        .article => "article",
        .banner, .header => "banner",
        .button, .default_button => "button",
        .blockquote => "blockquote",
        .caption, .figure_caption => "caption",
        .cell => "cell",
        .check_box => "checkbox",
        .code => "code",
        .column_header => "columnheader",
        .combo_box, .editable_combo_box => "combobox",
        .comment => "comment",
        .complementary => "complementary",
        .content_info, .footer => "contentinfo",
        .definition => "definition",
        .content_deletion => "deletion",
        .dialog => "dialog",
        .document, .iframe, .web_view, .root_web_area, .terminal, .pdf_root => "document",
        .emphasis => "emphasis",
        .feed => "feed",
        .figure => "figure",
        .form => "form",
        .generic_container => "generic",
        .graphics_document => "graphics-document",
        .graphics_object => "graphics-object",
        .graphics_symbol => "graphics-symbol",
        .grid, .list_grid => "grid",
        .grid_cell => "gridcell",
        .group,
        .details,
        .iframe_presentational,
        .title_bar,
        .layout_table,
        .layout_table_cell,
        .layout_table_row,
        .audio,
        .video,
        .list_marker,
        .embedded_object,
        .ime_candidate,
        => "group",
        .heading => "heading",
        .image, .canvas => "img",
        .content_insertion => "insertion",
        .link => "link",
        .list, .description_list, .menu_list_popup => "list",
        .list_box => "listbox",
        .list_item => "listitem",
        .log => "log",
        .main => "main",
        .mark => "marker",
        .marquee => "marquee",
        .math => "math",
        .menu => "menu",
        .menu_bar => "menubar",
        .menu_item => "menuitem",
        .menu_item_check_box => "menuitemcheckbox",
        .menu_item_radio => "menuitemradio",
        .meter => "meter",
        .navigation => "navigation",
        .note => "note",
        .list_box_option, .menu_list_option => "option",
        .paragraph => "paragraph",
        .progress_indicator => "progressbar",
        .radio_button => "radio",
        .radio_group => "radiogroup",
        .region, .pane, .window, .keyboard, .unknown, .scroll_view, .caret => "region",
        .row => "row",
        .row_group => "rowgroup",
        .row_header => "rowheader",
        .scroll_bar => "scrollbar",
        .search => "search",
        .search_input => "searchbox",
        .section_footer => "sectionfooter",
        .section_header => "sectionheader",
        .splitter => "separator",
        .slider => "slider",
        .spin_button => "spinbutton",
        .status => "status",
        .strong => "strong",
        .suggestion => "suggestion",
        .@"switch" => "switch",
        .tab => "tab",
        .table => "table",
        .tab_list => "tablist",
        .tab_panel => "tabpanel",
        .term => "term",
        .text_input,
        .multiline_text_input,
        .date_input,
        .date_time_input,
        .week_input,
        .month_input,
        .time_input,
        .email_input,
        .number_input,
        .password_input,
        .phone_number_input,
        .url_input,
        .color_well,
        => "textbox",
        .time => "time",
        .timer => "timer",
        .toolbar => "toolbar",
        .tooltip => "tooltip",
        .tree => "tree",
        .tree_grid => "treegrid",
        .tree_item => "treeitem",
        else => null,
    };
}

/// A Boolean radio is a choice in a group. Mixed state cannot be
/// represented by IsSelected and stays on the three-state Toggle pattern.
pub fn selected(n: *const ax.Node) ?bool {
    return switch (n.role) {
        .radio_button, .menu_item_radio => switch (n.toggled orelse return null) {
            .true => true,
            .false => false,
            .mixed => null,
        },
        .list_box_option, .list_item, .menu_list_option, .tab, .tree_item => n.selected,
        .grid_cell => n.selected orelse false,
        else => null,
    };
}

pub fn toggle(n: *const ax.Node) ?ax.Toggled {
    return if (selected(n) != null) null else n.toggled;
}

pub fn expandable(n: *const ax.Node) bool {
    if (n.expanded != null) return true;
    return switch (n.role) {
        .combo_box, .editable_combo_box, .disclosure_triangle, .tree_item => true,
        else => false,
    };
}

pub fn invocable(n: *const ax.Node) bool {
    if (!n.supportsAction(.click) or n.toggled != null or n.selected != null or expandable(n)) return false;
    // A click that only focuses an editor isn't an independent action.
    return switch (n.role) {
        .text_input,
        .multiline_text_input,
        .search_input,
        .date_input,
        .date_time_input,
        .week_input,
        .month_input,
        .time_input,
        .email_input,
        .number_input,
        .password_input,
        .phone_number_input,
        .url_input,
        .spin_button,
        .document,
        .terminal,
        => false,
        else => true,
    };
}

pub fn selectionContainer(role: ax.Role) bool {
    return switch (role) {
        .combo_box,
        .editable_combo_box,
        .grid,
        .list_box,
        .list_grid,
        .menu,
        .menu_bar,
        .menu_list_popup,
        .radio_group,
        .tab_list,
        .toolbar,
        .tree,
        .tree_grid,
        => true,
        else => false,
    };
}

/// GPUI's full tree is postorder. Every parent appears after its children,
/// so one forward pass suffices even for nested transparent containers.
pub fn ancestor(tree: ax.TreeUpdate, id: Id, comptime purpose: enum { size, selection }) ?Id {
    const index = tree.indexOf(id) orelse return null;
    var current = id;
    for (tree.nodes[index + 1 ..]) |*entry| {
        const n = &entry.node;
        if (std.mem.indexOfScalar(Id, n.children, current) == null) continue;
        current = entry.id;
        if (n.role == .generic_container or n.role == .text_run) continue;
        if (switch (purpose) {
            .size => n.size_of_set != null,
            .selection => selectionContainer(n.role),
        }) return current;
    }
    return null;
}

pub fn sizeOfSet(tree: ax.TreeUpdate, id: Id) ?usize {
    const container = ancestor(tree, id, .size) orelse return null;
    return tree.get(container).?.size_of_set;
}

pub fn oneBased(index: ?usize) ?i32 {
    const i = index orelse return null;
    return std.math.cast(i32, i +| 1);
}

/// Iterative preorder visit. Keep the ordinary direct-children case
/// allocation-free and only save a continuation for unvisited siblings.
/// Callers use temporary arenas scoped to a UIA query or frame comparison.
const Children = struct {
    ids: []const Id,
    pending: std.ArrayList([]const Id) = .empty,
    remaining: usize,

    fn next(self: *Children) ?Id {
        if (self.remaining == 0) return null;
        if (self.ids.len == 0) self.ids = self.pending.pop() orelse return null;
        self.remaining -= 1;
        const id = self.ids[0];
        self.ids = self.ids[1..];
        return id;
    }

    fn descend(self: *Children, arena: Allocator, n: *const ax.Node) !void {
        if (n.children.len == 0) return;
        if (self.ids.len != 0) try self.pending.append(arena, self.ids);
        self.ids = n.children;
    }
};

pub fn selectedItems(arena: Allocator, tree: ax.TreeUpdate, n: *const ax.Node) ![]const Id {
    var result: std.ArrayList(Id) = .empty;
    var it = Children{ .ids = n.children, .remaining = tree.nodes.len };
    while (it.next()) |id| {
        const child = tree.get(id) orelse continue;
        switch (child.role) {
            .password_input => continue,
            .article,
            .comment,
            .list_item,
            .menu_item,
            .menu_item_radio,
            .menu_item_check_box,
            .tab,
            .tree_item,
            .list_box_option,
            .menu_list_option,
            .radio_button,
            .term,
            .grid_cell,
            => {
                // Preserve item boundaries. A nested choice belongs to its
                // own item, not to this selection container.
                if (selected(child) orelse false) try result.append(arena, id);
            },
            else => if (!selectionContainer(child.role)) try it.descend(arena, child),
        }
    }
    return result.items;
}

/// Text runs within one label are contiguous. Distinct labels of a
/// button or link are separated by a space.
const Joined = struct {
    first: ?[]const u8 = null,
    buffer: std.ArrayList(u8) = .empty,

    fn add(self: *Joined, arena: Allocator, value: []const u8, spaced: bool) !void {
        if (self.first) |first| {
            if (self.buffer.items.len == 0) try self.buffer.appendSlice(arena, first);
            if (spaced) try self.buffer.append(arena, ' ');
            try self.buffer.appendSlice(arena, value);
        } else self.first = value;
    }

    fn bytes(self: *const Joined) ?[]const u8 {
        return if (self.buffer.items.len == 0) self.first else self.buffer.items;
    }
};

fn labelValue(arena: Allocator, tree: ax.TreeUpdate, n: *const ax.Node) !?[]const u8 {
    if (n.value) |text| return text;
    var label: Joined = .{};
    for (n.children) |id| {
        const run = tree.get(id) orelse continue;
        if (run.role == .text_run) try label.add(arena, run.value orelse continue, false);
    }
    return label.bytes() orelse n.label;
}

pub fn name(arena: Allocator, tree: ax.TreeUpdate, n: *const ax.Node) !?[]const u8 {
    if (n.role == .label) return labelValue(arena, tree, n);
    if (n.label) |label| return label;
    switch (n.role) {
        .button, .check_box, .default_button, .link, .menu_item, .menu_item_check_box, .menu_item_radio, .radio_button => {},
        .text_run, .paragraph, .heading, .caption, .list_marker => return n.value,
        else => return null,
    }
    var joined: Joined = .{};
    var it = Children{ .ids = n.children, .remaining = tree.nodes.len };
    while (it.next()) |id| {
        const child = tree.get(id) orelse continue;
        switch (child.role) {
            .generic_container => try it.descend(arena, child),
            .label => try joined.add(arena, try labelValue(arena, tree, child) orelse continue, true),
            .image => try joined.add(arena, child.label orelse continue, true),
            // Never borrow the text of a separate control or password subtree.
            else => {},
        }
    }
    return joined.bytes();
}
