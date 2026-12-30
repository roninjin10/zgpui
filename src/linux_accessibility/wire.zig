//! AT-SPI2 wire contracts for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
//! Method dispatch, introspection and the synthetic bus share one schema.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Str = []const u8;
pub const Z = [:0]const u8;
pub const root = "/org/a11y/atspi/accessible/root";
pub const null_path = "/org/a11y/atspi/null";
pub const cache = "/org/a11y/atspi/cache";
pub const prefix = "/org/a11y/atspi/accessible/";
pub const item = "((so)(so)(so)iiassusau)";
pub const properties = "org.freedesktop.DBus.Properties";
pub const introspect = "org.freedesktop.DBus.Introspectable";
pub const Args = []const Value;
pub fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn values(a: Allocator, args: Args) !Args {
    return a.dupe(Value, args);
}

/// A borrowed value. Response containers and generated strings live in the
/// request arena. Signals must be encoded or copied before the sink returns.
pub const Value = union(enum) {
    s: Str,
    o: Str,
    i: i32,
    n: i16,
    u: u32,
    b: bool,
    d: f64,
    record: Args,
    entry: Args,
    array: struct { element: Z, items: Args },
    variant: struct { signature: Z, value: *const Value },

    pub fn string(v: Str) Value {
        return .{ .s = v };
    }
    pub fn int(v: anytype) Value {
        return .{ .i = std.math.cast(i32, v) orelse std.math.maxInt(i32) };
    }
    pub fn boolean(v: bool) Value {
        return .{ .b = v };
    }
    pub fn number(v: f64) Value {
        return .{ .d = v };
    }
    pub fn list(element: Z, args: Args) Value {
        return .{ .array = .{ .element = element, .items = args } };
    }
    pub fn tuple(a: Allocator, args: Args) !Value {
        return .{ .record = try values(a, args) };
    }
    pub fn reference(a: Allocator, name: Str, path: Str) !Value {
        return tuple(a, &.{ string(name), .{ .o = path } });
    }
    pub fn boxed(self: Value, a: Allocator, signature: Z) !Value {
        const ptr = try a.create(Value);
        ptr.* = self;
        return .{ .variant = .{ .signature = signature, .value = ptr } };
    }
    pub fn matches(self: Value, sig: Str) bool {
        if (sig.len == 0) return false;
        return switch (self) {
            .record => sig[0] == '(' and sig.len >= 2 and sig[sig.len - 1] == ')' and check(self.record, sig[1 .. sig.len - 1]),
            .entry => sig[0] == '{' and sig.len >= 2 and sig[sig.len - 1] == '}' and check(self.entry, sig[1 .. sig.len - 1]),
            .variant => eq(sig, "v") and self.variant.value.matches(self.variant.signature),
            .array => |arr| blk: {
                if (sig[0] != 'a' or !eq(sig[1..], arr.element)) return false;
                for (arr.items) |v| if (!v.matches(arr.element)) return false;
                break :blk true;
            },
            else => eq(sig, @tagName(self)),
        };
    }
};

fn end(sig: Str) usize {
    var level: usize = 0;
    for (sig, 0..) |c, i| {
        switch (c) {
            'a' => continue,
            '(', '{' => level += 1,
            ')', '}' => if (level == 0) return 0 else {
                level -= 1;
            },
            else => {},
        }
        if (level == 0) return i + 1;
    }
    return 0;
}

pub fn check(args: Args, signature: Str) bool {
    var sig = signature;
    for (args) |arg| {
        const n = end(sig);
        if (n == 0 or !arg.matches(sig[0..n])) return false;
        sig = sig[n..];
    }
    return sig.len == 0;
}

pub const Interface = enum {
    accessible,
    application,
    component,
    image,
    action,
    value,
    text,
    editable_text,
    selection,
    cache,
    pub fn name(self: Interface) Z {
        return switch (self) {
            .accessible => "org.a11y.atspi.Accessible",
            .application => "org.a11y.atspi.Application",
            .component => "org.a11y.atspi.Component",
            .image => "org.a11y.atspi.Image",
            .action => "org.a11y.atspi.Action",
            .value => "org.a11y.atspi.Value",
            .text => "org.a11y.atspi.Text",
            .editable_text => "org.a11y.atspi.EditableText",
            .selection => "org.a11y.atspi.Selection",
            .cache => "org.a11y.atspi.Cache",
        };
    }
    pub fn from(s: Str) ?Interface {
        for (std.enums.values(Interface)) |i| if (eq(i.name(), s)) return i;
        return null;
    }

    /// The slices must outlive their callers, including in Debug builds.
    pub fn methods(self: Interface) []const Method {
        return switch (self) {
            .accessible => comptime &.{
                m("GetChildAtIndex", "i", "(so)"),    m("GetChildren", "", "a(so)"), m("GetIndexInParent", "", "i"),
                m("GetRelationSet", "", "a(ua(so))"), m("GetRole", "", "u"),         m("GetRoleName", "", "s"),
                m("GetLocalizedRoleName", "", "s"),   m("GetState", "", "au"),       m("GetAttributes", "", "a{ss}"),
                m("GetApplication", "", "(so)"),      m("GetInterfaces", "", "as"),
            },
            .application => comptime &.{m("GetLocale", "u", "s")},
            .component => comptime &.{
                m("Contains", "iiu", "b"),     m("GetAccessibleAtPoint", "iiu", "(so)"), m("GetExtents", "u", "(iiii)"),
                m("GetPosition", "u", "ii"),   m("GetSize", "", "ii"),                   m("GetLayer", "", "u"),
                m("GetMDIZOrder", "", "n"),    m("GrabFocus", "", "b"),                  m("GetAlpha", "", "d"),
                m("SetExtents", "iiiiu", "b"), m("SetPosition", "iiu", "b"),             m("SetSize", "ii", "b"),
                m("ScrollTo", "u", "b"),       m("ScrollToPoint", "uii", "b"),
            },
            // accesskit_unix 0.24.2, interfaces/image.rs (The AccessKit Authors,
            // Apache-2.0). Extents return one struct, position and size two ints.
            .image => comptime &.{
                m("GetImageExtents", "u", "(iiii)"), m("GetImagePosition", "u", "ii"), m("GetImageSize", "", "ii"),
            },
            .action => comptime &.{
                m("GetDescription", "i", "s"), m("GetName", "i", "s"),        m("GetLocalizedName", "i", "s"),
                m("GetKeyBinding", "i", "s"),  m("GetActions", "", "a(sss)"), m("DoAction", "i", "b"),
            },
            .value => comptime &.{},
            .text => comptime &.{
                m("GetStringAtOffset", "iu", "sii"),         m("GetText", "ii", "s"),                   m("SetCaretOffset", "i", "b"),
                m("GetTextBeforeOffset", "iu", "sii"),       m("GetTextAtOffset", "iu", "sii"),         m("GetTextAfterOffset", "iu", "sii"),
                m("GetCharacterAtOffset", "i", "i"),         m("GetAttributeValue", "is", "s"),         m("GetAttributes", "i", "a{ss}ii"),
                m("GetDefaultAttributes", "", "a{ss}"),      m("GetCharacterExtents", "iu", "iiii"),    m("GetOffsetAtPoint", "iiu", "i"),
                m("GetNSelections", "", "i"),                m("GetSelection", "i", "ii"),              m("AddSelection", "ii", "b"),
                m("RemoveSelection", "i", "b"),              m("SetSelection", "iii", "b"),             m("GetRangeExtents", "iiu", "iiii"),
                m("GetBoundedRanges", "iiiiuuu", "a(iisv)"), m("GetAttributeRun", "ib", "a{ss}ii"),     m("GetDefaultAttributeSet", "", "a{ss}"),
                m("ScrollSubstringTo", "iiu", "b"),          m("ScrollSubstringToPoint", "iiuii", "b"),
            },
            .editable_text => comptime &.{ m("SetTextContents", "s", "b"), m("InsertText", "isi", "b"), m("DeleteText", "ii", "b") },
            .selection => comptime &.{
                m("GetSelectedChild", "i", "(so)"), m("SelectChild", "i", "b"), m("DeselectSelectedChild", "i", "b"),
                m("IsChildSelected", "i", "b"),     m("SelectAll", "", "b"),    m("ClearSelection", "", "b"),
                m("DeselectChild", "i", "b"),
            },
            .cache => comptime &.{m("GetItems", "", "a" ++ item)},
        };
    }
    pub fn props(self: Interface) []const Prop {
        return switch (self) {
            .accessible => comptime &.{ p("Name", "s"), p("Description", "s"), p("Parent", "(so)"), p("ChildCount", "i"), p("Locale", "s"), p("AccessibleId", "s"), p("HelpText", "s") },
            .application => comptime &.{ p("ToolkitName", "s"), p("Version", "s"), p("AtspiVersion", "s"), rw("Id", "i") },
            .action => comptime &.{p("NActions", "i")},
            .value => comptime &.{ p("MinimumValue", "d"), p("MaximumValue", "d"), p("MinimumIncrement", "d"), rw("CurrentValue", "d"), p("Text", "s") },
            .image => comptime &.{ p("ImageDescription", "s"), p("ImageLocale", "s") },
            .text => comptime &.{ p("CharacterCount", "i"), p("CaretOffset", "i") },
            .selection => comptime &.{p("NSelectedChildren", "i")},
            else => comptime &.{},
        };
    }
};
pub const Interfaces = std.EnumSet(Interface);
const Method = struct { name: Str, input: Str, output: Str };
const Prop = struct { name: Str, sig: Z, write: bool = false };
fn m(name: Str, input: Str, output: Str) Method {
    return .{ .name = name, .input = input, .output = output };
}
fn p(name: Str, sig: Z) Prop {
    return .{ .name = name, .sig = sig };
}
fn rw(name: Str, sig: Z) Prop {
    return .{ .name = name, .sig = sig, .write = true };
}

fn arguments(a: Allocator, out: *std.ArrayList(u8), signature: Str, direction: Str) !void {
    var sig = signature;
    while (sig.len > 0) {
        const n = end(sig);
        std.debug.assert(n != 0);
        try out.print(a, "<arg direction=\"{s}\" type=\"{s}\"/>", .{ direction, sig[0..n] });
        sig = sig[n..];
    }
}

pub fn xml(a: Allocator, interfaces: Interfaces) !Str {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<node><interface name=\"" ++ introspect ++ "\"><method name=\"Introspect\"><arg type=\"s\" direction=\"out\"/></method></interface>" ++
        "<interface name=\"" ++ properties ++ "\"><method name=\"Get\"><arg type=\"s\"/><arg type=\"s\"/><arg type=\"v\" direction=\"out\"/></method>" ++
        "<method name=\"GetAll\"><arg type=\"s\"/><arg type=\"a{sv}\" direction=\"out\"/></method><method name=\"Set\"><arg type=\"s\"/><arg type=\"s\"/><arg type=\"v\"/></method></interface>");
    var it = interfaces.iterator();
    while (it.next()) |iface| {
        try out.print(a, "<interface name=\"{s}\">", .{iface.name()});
        for (iface.methods()) |method| {
            try out.print(a, "<method name=\"{s}\">", .{method.name});
            try arguments(a, &out, method.input, "in");
            try arguments(a, &out, method.output, "out");
            try out.appendSlice(a, "</method>");
        }
        for (iface.props()) |prop| try out.print(a, "<property name=\"{s}\" type=\"{s}\" access=\"{s}\"/>", .{ prop.name, prop.sig, if (prop.write) "readwrite" else "read" });
        if (iface == .cache) try out.appendSlice(a, "<signal name=\"AddAccessible\"><arg type=\"" ++ item ++ "\"/></signal><signal name=\"RemoveAccessible\"><arg type=\"(so)\"/></signal>");
        try out.appendSlice(a, "</interface>");
    }
    try out.appendSlice(a, "</node>");
    return out.items;
}
