//! Zig rewrite under Apache-2.0 of the action fixtures in
//! crates/gpui_macros/tests/ui/pass/{actions,derive_action_empty_structs}.rs.
const std = @import("std");
const testing = std.testing;
const ar = @import("../action_registry.zig");
const Action = ar.Action;
const a = testing.allocator;
const Editor = ar.actions("editor", .{ .MoveUp, .MoveDown, .Newline });
const SelectNext = ar.deriveAction(struct { count: u32 = 1 }, .{
    .namespace = "editor",
    .name = "SelectNext",
    .deprecated_aliases = &.{"editor::Next"},
    .deprecated = "Use Select.",
    .documentation = "  Select the next match. \r\n   \n  More.  ",
    .deny_unknown_fields = true,
});

test "action registry groups and named data share concrete action identities" {
    const Commands = ar.Inventory(.{ Editor, SelectNext });
    var reg = try Commands.init(a);
    defer reg.deinit();
    const up = try reg.buildActionType(Editor.MoveUp);
    defer up.deinit(a);
    try testing.expect(up.eql(.unit("editor::MoveUp")));
    const next = try reg.buildAction("editor::Next", "{\"count\":3}");
    defer next.deinit(a);
    try testing.expect(ar.matches(next, SelectNext{ .value = .{ .count = 3 } }));
    const view = ar.inspect(&reg);
    try testing.expectEqualStrings("Select the next match.\n\nMore.", view.documentation().get("editor::SelectNext").?);
    var schemas = try view.actionSchemas(a);
    defer schemas.deinit();
    try testing.expectEqual(Commands.definitions.len + 1, schemas.items.len);
    try testing.expectFmt("dyn Action { name: \"editor::SelectNext\" }", "{f}", .{ar.debugAction(next)});
}

const Global = ar.actions(null, .{
    .Quit = .{ .documentation = " Exit. " },
    .Show = .{
        .name = "ShowPalette",
        .deprecated_aliases = &.{ "legacy::Commands", "Palette" },
        .documentation = "\u{2003}Show the palette.\u{A0}\n  \n\tChoose a command.\n ",
        .deprecated = "Use Commands.",
    },
    .Local = .{ .no_register = true },
    .Blocked = .{ .no_json = true },
});

test "action registry empty structs, unqualified names, attributes, no_json and no_register" {
    const Braced = struct {};
    const Unit = ar.deriveAction(void, .{ .name = "Unit", .namespace = "test_only" });
    const Empty = ar.deriveAction(Braced, .{ .namespace = "test_only" });
    const Tuple = ar.deriveAction(@TypeOf(.{}), .{ .namespace = "test_only", .name = "Tuple" });
    const Commands = ar.Inventory(.{ ar.Inventory(.{Global}), Unit, Empty, Tuple, ar.actions(null, .{}) });
    var reg = try Commands.init(a);
    defer reg.deinit();
    const view = ar.inspect(&reg);
    try testing.expectEqualStrings("test_only::Braced", Empty.action_name);
    try testing.expectEqualStrings("ShowPalette", Global.Show.action_name);
    inline for (.{ Unit, Empty, Tuple, Global.Show, Global.Quit }) |T| {
        for ([_][]const u8{ "{}", "null", "true", "123", "[]", "{\"extra\":1}" }) |json| {
            const value = try reg.buildAction(T.action_name, json);
            defer value.deinit(a);
            try testing.expect(ar.matches(value, T{}));
            try testing.expect(value.cast(T) != null);
        }
        try testing.expectError(error.BuildError, reg.buildAction(T.action_name, "{bad json"));
        try testing.expect(try view.actionSchemaByName(T.action_name) == null);
    }
    try testing.expectError(error.BuildError, reg.buildActionType(Global.Blocked));
    try testing.expect(try view.actionSchemaByName("Blocked") == null);
    try testing.expectError(error.NotFound, reg.buildActionType(Global.Local));
    try testing.expectError(error.NotFound, view.actionSchemaByName("Local"));
    const local = try Action.init(a, Global.Local{});
    defer local.deinit(a);
    try testing.expect(ar.matches(local, Global.Local{}));
    try testing.expect(view.tryResolveAction(local.definition) == null);
    try ar.Inventory(.{ar.registerAction(Global.Local)}).install(&reg);
    try testing.expectEqualStrings("Local", view.tryResolveAction(local.definition).?);
    try testing.expect(local.eql(try reg.buildActionType(Global.Local)));
}

test "action registry metadata projections and offline inventory agree in declaration order" {
    const Commands = ar.Inventory(.{ Global, ar.Inventory(.{ Editor, SelectNext }) });
    var reg = try Commands.init(a);
    defer reg.deinit();
    const view = ar.inspect(&reg);
    const canonical = [_][]const u8{
        "gpui::NoAction", "gpui::Unbind",     "Quit",            "ShowPalette",        "Blocked",
        "editor::MoveUp", "editor::MoveDown", "editor::Newline", "editor::SelectNext",
    };
    const all = [_][]const u8{
        "gpui::NoAction", "gpui::Unbind",     "Quit",            "legacy::Commands", "Palette",            "ShowPalette", "Blocked",
        "editor::MoveUp", "editor::MoveDown", "editor::Newline", "editor::Next",     "editor::SelectNext",
    };
    try testing.expectEqual(all.len, view.allActionNames().len);
    for (view.allActionNames(), all) |found, expected| try testing.expectEqualStrings(expected, found);
    var it = view.registeredActions();
    var generated = Commands.generateListOfAllRegisteredActions();
    try testing.expectEqual(canonical.len, Commands.definitions.len);
    for (Commands.definitions, canonical) |id, expected| {
        const live = it.next().?;
        const offline = generated.next().?;
        try testing.expectEqual(id, live.type_id);
        try testing.expectEqual(id, offline.type_id);
        try testing.expectEqualStrings(expected, offline.name);
        try testing.expectEqualStrings(expected, live.name);
        try testing.expectEqualDeep(view.documentation().get(expected), offline.documentation);
        try testing.expectEqualDeep(offline.documentation, live.documentation);
        try testing.expectEqualDeep(id.aliases, offline.deprecated_aliases);
        try testing.expectEqual(id.schema, offline.json_schema);
        try testing.expectEqual(id.build, offline.build);
        try testing.expectEqualStrings(expected, view.tryResolveAction(id).?);
    }
    try testing.expect(it.next() == null);
    try testing.expect(generated.next() == null);
    const aliases = view.deprecatedAliases();
    const messages = view.deprecationMessages();
    const documentation = view.documentation();
    try testing.expectEqual(3, aliases.count());
    try testing.expectEqual(2, messages.count());
    try testing.expectEqual(5, documentation.count());
    try testing.expectEqualStrings("Exit.", documentation.get("Quit").?);
    try testing.expectEqualStrings("Show the palette.\n\nChoose a command.", documentation.get("ShowPalette").?);
    try testing.expectEqualStrings("Use Commands.", messages.get("ShowPalette").?);
    try testing.expect(std.mem.find(u8, documentation.get("gpui::Unbind").?, "editor::NewLine") != null);
    try testing.expect(aliases.get("ShowPalette") == null);
    try testing.expect(documentation.get("missing") == null);
    var aliased = aliases.iterator();
    for ([_][]const u8{ "legacy::Commands", "Palette", "editor::Next" }) |expected| {
        const pair = aliased.next().?;
        try testing.expectEqualStrings(expected, pair.key);
        try testing.expectEqualStrings(reg.deprecatedAlias(expected).?, pair.value);
        try testing.expect(messages.get(expected) == null);
        try testing.expect(documentation.get(expected) == null);
        const by_alias = try reg.buildAction(pair.key, null);
        defer by_alias.deinit(a);
        try testing.expect(view.matchesName(by_alias, pair.value));
        try testing.expect(view.matchesName(by_alias, pair.key));
        try testing.expect(!view.matchesName(by_alias, "missing"));
    }
    try testing.expect(aliased.next() == null);
}

test "action registry a same-name impostor fails type, alias and value matching" {
    const Impostor = struct {
        pub const action_name = SelectNext.action_name;
    };
    const imp = try Action.init(a, Impostor{});
    defer imp.deinit(a);
    var reg = try ar.Inventory(.{SelectNext}).init(a);
    defer reg.deinit();
    const view = ar.inspect(&reg);
    const action = try view.buildActionType(ar.definitionFor(SelectNext));
    defer action.deinit(a);
    try testing.expect(ar.matches(action, SelectNext{ .value = .{} }));
    try testing.expect(!ar.matches(action, Impostor{}));
    try testing.expect(!ar.matches(action, imp));
    try testing.expect(!view.matchesName(imp, "editor::Next"));
    try testing.expect(view.tryResolveAction(imp.definition) == null);
    try testing.expectError(error.NotFound, view.buildActionType(imp.definition));
    try testing.expectError(error.BuildError, view.buildActionType(ar.definitionFor(ar.Unbind)));
    const unbind = try reg.buildAction("gpui::Unbind", "\"editor::SelectNext\"");
    defer unbind.deinit(a);
    try testing.expect(ar.matches(unbind, ar.Unbind{ .target = SelectNext.action_name }));
    try testing.expect(!ar.matches(unbind, ar.Unbind{ .target = "editor::Next" }));
    try testing.expect(ar.matches(Action.noAction(), ar.NoAction{}));
}

test "action registry strict data errors keep the requested alias and clear diagnostics on success" {
    var reg = try ar.Inventory(.{SelectNext}).init(a);
    defer reg.deinit();
    const view = ar.inspect(&reg);
    var failure: ?ar.BuildFailure = null;
    try testing.expectError(error.NotFound, view.buildAction("gone", "{}", &failure));
    try testing.expectFmt("Didn't find an action named \"gone\"", "{f}", .{failure.?});
    for ([_][]const u8{
        "{",              "[]",                     "null",             "{\"count\":3,\"unknown\":4}", "{\"count\":\"3\"}", "{\"count\":3.0}",
        "{\"count\":-1}", "{\"count\":4294967296}", "{\"count\":null}", "{\"count\":true}",
    }) |bad| {
        try testing.expectError(error.BuildError, view.buildAction("editor::Next", bad, &failure));
        try testing.expectEqualStrings("editor::Next", failure.?.name);
        try testing.expectEqual(error.BuildError, failure.?.cause);
    }
    const built = try view.buildAction("editor::Next", "{\"count\":2,\"count\":9}", &failure);
    defer built.deinit(a);
    try testing.expect(failure == null);
    try testing.expectEqual(9, built.cast(SelectNext).?.value.count);
}

test "action registry duplicate names, alias collisions and invalid registrations roll back atomically" {
    const Extras = ar.actions("more", .{ .One, .Two, .Three, .Four, .Five, .Six, .Seven, .Eight, .Nine, .Ten });
    var reg = try ar.Inventory(.{Global}).init(a);
    defer reg.deinit();
    const before = try a.dupe([]const u8, reg.allActionNames());
    defer a.free(before);
    inline for (.{
        Global.Quit,
        ar.actions(null, .{.Palette}).Palette,
        ar.actions(null, .{ .Cmd = .{ .deprecated_aliases = &.{ "other", "Quit" } } }).Cmd,
        ar.actions(null, .{ .Cmd = .{ .deprecated_aliases = &.{ "other", "Palette" } } }).Cmd,
        ar.actions(null, .{ .Cmd = .{ .deprecated_aliases = &.{ "other", "more::Ten" } } }).Cmd,
        ar.actions(null, .{ .Cmd = .{ .deprecated_aliases = &.{ "other", "other" } } }).Cmd,
        ar.actions(null, .{ .Cmd = .{ .deprecated_aliases = &.{"Cmd"} } }).Cmd,
    }) |Conflict| {
        try testing.expectError(error.DuplicateAction, ar.Inventory(.{ Extras, Conflict }).install(&reg));
        try testing.expectEqual(before.len, reg.allActionNames().len);
        for (reg.allActionNames(), before) |name, old| {
            try testing.expectEqualStrings(old, name);
            try testing.expect(reg.lookup(old) != null);
        }
        try testing.expect(reg.lookup("more::One") == null);
        try testing.expect(reg.lookup("other") == null);
    }
    const Invalid = ar.actions(null, .{ .Cmd = .{ .deprecated_aliases = &.{""} } });
    try testing.expectError(error.InvalidName, ar.Inventory(.{ Extras, Invalid }).install(&reg));
    try testing.expectError(error.InvalidName, ar.Inventory(.{struct {
        pub const action_name = "";
    }}).init(a));
    try testing.expectError(error.DuplicateAction, ar.Inventory(.{ Extras, Extras }).init(a));
    try testing.expectError(error.DuplicateAction, ar.Inventory(.{ar.NoAction}).init(a));
    try ar.Inventory(.{Extras}).install(&reg);
    try testing.expectEqual(before.len + 10, reg.allActionNames().len);
}

const Mode = enum { one, many };
const Destination = union(enum) { origin, row: u32, section: struct { id: []const u8 } };
const Navigate = ar.deriveAction(struct {
    active: bool,
    ratio: f32,
    modes: []const Mode,
    destination: Destination,
    labels: []const []const u8,
    coords: [2]i16,
    maybe: ?[]const u8,
    count: u16 = 7,
}, .{ .name = "Navigate", .namespace = "browser", .deprecated_aliases = &.{"Go"} });

const navigation_json =
    \\{"active":true,"ratio":1.75,"modes":["many","one"],"destination":{"section":{"id":"上"}},
    \\ "labels":["one","two"],"coords":[-1,32767],"extra":null}
;

test "action registry derived wire shapes, defaults, variants and owned clones outlive input and registry" {
    const original = blk: {
        var reg = try ar.Inventory(.{Navigate}).init(a);
        defer reg.deinit();
        var source = navigation_json.*;
        const built = try reg.buildAction("Go", &source);
        @memset(&source, 0);
        break :blk built;
    };
    defer original.deinit(a);
    const copy = try original.clone(a);
    defer copy.deinit(a);
    try testing.expect(original.eql(copy));
    const v = copy.cast(Navigate).?.value;
    try testing.expect(v.active and v.ratio == 1.75 and v.count == 7 and v.maybe == null);
    try testing.expectEqualSlices(Mode, &.{ .many, .one }, v.modes);
    try testing.expectEqualSlices(i16, &.{ -1, 32767 }, &v.coords);
    try testing.expectEqualStrings("上", v.destination.section.id);
    try testing.expectEqualStrings("two", v.labels[1]);
    try testing.expect(v.labels[0].ptr != original.cast(Navigate).?.value.labels[0].ptr);
    try testing.expect(v.destination.section.id.ptr != original.cast(Navigate).?.value.destination.section.id.ptr);
    try testing.expect(ar.matches(copy, Navigate{ .value = v }));
    var different = v;
    different.destination = .origin;
    try testing.expect(!ar.matches(copy, Navigate{ .value = different }));
}

test "action registry ordered schema JSON describes the public payload and all aliases" {
    var list = blk: {
        var reg = try ar.Inventory(.{ SelectNext, Navigate, Global }).init(a);
        defer reg.deinit();
        const view = ar.inspect(&reg);
        const schemas = try view.actionSchemas(a);
        for (schemas.items, view.allActionNames()) |entry, name| {
            try testing.expectEqualStrings(name, entry.name);
            if (entry.schema) |json| try testing.expect(try std.json.validate(a, json));
        }
        break :blk schemas;
    };
    defer list.deinit();
    try testing.expect(list.items[0].schema == null);
    try testing.expectEqualStrings("{\"type\":\"string\"}", list.items[1].schema.?);
    try testing.expectEqualStrings("editor::Next", list.items[2].name);
    try testing.expectEqualStrings(list.items[2].schema.?, list.items[3].schema.?);
    try testing.expect(list.items[2].schema.?.ptr != list.items[3].schema.?.ptr);
    const strict = try std.json.parseFromSlice(std.json.Value, a, list.items[2].schema.?, .{});
    defer strict.deinit();
    const root = strict.value.object;
    try testing.expect(!root.get("additionalProperties").?.bool);
    try testing.expectEqual(0, root.get("required").?.array.items.len);
    const props = root.get("properties").?.object;
    try testing.expect(!props.contains("value"));
    try testing.expectEqual(4294967295, props.get("count").?.object.get("maximum").?.integer);
    try testing.expectEqualStrings(list.items[4].schema.?, list.items[5].schema.?);
    const rich = try std.json.parseFromSlice(std.json.Value, a, list.items[4].schema.?, .{});
    defer rich.deinit();
    const fields = rich.value.object.get("properties").?.object;
    try testing.expectEqual(6, rich.value.object.get("required").?.array.items.len);
    try testing.expectEqual(2, fields.get("coords").?.object.get("minItems").?.integer);
    try testing.expectEqual(3, fields.get("destination").?.object.get("oneOf").?.array.items.len);
    try testing.expectEqual(2, fields.get("maybe").?.object.get("anyOf").?.array.items.len);
}

test "action registry newtypes, tuples, strings, enums, tagged unions and recursive schemas" {
    const Name = ar.deriveAction(struct { []const u8 }, .{ .name = "Name" });
    const Position = ar.deriveAction(struct { i8, ?[]const u8 }, .{ .name = "Position" });
    const Tag = ar.deriveAction(Mode, .{});
    const Jump = ar.deriveAction(Destination, .{ .name = "Jump" });
    const Scale = ar.deriveAction(f32, .{ .name = "Scale" });
    const Tree = struct { @"a/b c~": []const @This() };
    const Recursive = ar.deriveAction(struct { @"a/b c~": Tree }, .{ .name = "Tree" });
    var reg = try ar.Inventory(.{ Name, Position, Tag, Jump, Scale, Recursive }).init(a);
    defer reg.deinit();
    const name = try reg.buildAction("Name", "\"Zig\"");
    defer name.deinit(a);
    try testing.expect(ar.matches(name, Name{ .value = .{"Zig"} }));
    const pos = try reg.buildAction("Position", "[-128,null]");
    defer pos.deinit(a);
    try testing.expect(ar.matches(pos, Position{ .value = .{ -128, null } }));
    const tag = try reg.buildAction("Mode", "\"one\"");
    defer tag.deinit(a);
    try testing.expect(ar.matches(tag, Tag{ .value = .one }));
    const origin = try reg.buildAction("Jump", "\"origin\"");
    defer origin.deinit(a);
    try testing.expect(ar.matches(origin, Jump{ .value = .origin }));
    const row = try reg.buildAction("Jump", "{\"row\":17}");
    defer row.deinit(a);
    try testing.expect(ar.matches(row, Jump{ .value = .{ .row = 17 } }));
    const tree = try reg.buildAction("Tree", "{\"a/b c~\":{\"a/b c~\":[{\"a/b c~\":[]}]}}");
    defer tree.deinit(a);
    try testing.expectEqual(1, tree.cast(Recursive).?.value.@"a/b c~".@"a/b c~".len);
    var schemas = try ar.inspect(&reg).actionSchemas(a);
    defer schemas.deinit();
    for (schemas.items) |entry| if (entry.schema) |json| try testing.expect(try std.json.validate(a, json));
    try testing.expectEqualStrings("{\"type\":\"string\"}", schemas.items[2].schema.?);
    try testing.expect(std.mem.find(u8, schemas.items[3].schema.?, "prefixItems") != null);
    try testing.expect(std.mem.find(u8, schemas.items[7].schema.?, "#/properties/a~1b%20c~0") != null);
    for ([_]struct { []const u8, []const u8 }{
        .{ "Name", "[\"x\"]" },         .{ "Name", "null" },                    .{ "Position", "[]" },
        .{ "Position", "[128,\"\"]" },  .{ "Position", "[0,false]" },           .{ "Mode", "0" },
        .{ "Mode", "\"ONE\"" },         .{ "Jump", "\"row\"" },                 .{ "Jump", "{}" },
        .{ "Jump", "{\"origin\":{}}" }, .{ "Jump", "{\"row\":0,\"other\":1}" }, .{ "Jump", "{\"section\":{}}" },
        .{ "Scale", "1e100" },          .{ "Scale", "\"0.5\"" },
    }) |bad| try testing.expectError(error.BuildError, reg.buildAction(bad[0], bad[1]));
}

const Manual = struct {
    pub const action_name = ar.actionName(@This(), "test_only", null);
    pub const deprecated_aliases: []const []const u8 = &.{"Manual"};
    pub const documentation = "A manual command.";
    key: *const u32,

    pub fn fromActionJson(allocator: std.mem.Allocator, input: std.json.Value) ar.ActionBuildError!@This() {
        if (input != .string or !std.mem.startsWith(u8, input.string, "#")) return error.BuildError;
        const key = try allocator.create(u32);
        key.* = std.fmt.parseInt(u32, input.string[1..], 16) catch return error.BuildError;
        return .{ .key = key };
    }

    pub fn actionJsonSchema(allocator: std.mem.Allocator) ![]u8 {
        return allocator.dupe(u8, "{\"type\":\"string\",\"pattern\":\"^#[0-9a-fA-F]+$\"}");
    }

    pub fn cloneForAction(self: @This(), allocator: std.mem.Allocator) !@This() {
        const key = try allocator.create(u32);
        key.* = self.key.*;
        return .{ .key = key };
    }

    pub fn eql(self: @This(), other: @This()) bool {
        return self.key.* == other.key.*;
    }
};

test "action registry register_action manual hooks, nested codecs and non-JSON local dispatch" {
    const Wrapper = ar.deriveAction(struct { custom: Manual }, .{ .name = "Wrapper" });
    const Local = ar.deriveAction(Manual, .{ .name = "Runtime", .no_json = true, .no_register = true });
    var reg = try ar.Inventory(.{ ar.registerAction(Manual), Wrapper, Local }).init(a);
    defer reg.deinit();
    try testing.expectEqualStrings("test_only::Manual", Manual.action_name);
    const command = try reg.buildAction("Manual", "\"#fF\"");
    defer command.deinit(a);
    const copy = try command.clone(a);
    defer copy.deinit(a);
    try testing.expect(ar.matches(copy, Manual{ .key = &255 }));
    try testing.expect(command.cast(Manual).?.key != copy.cast(Manual).?.key);
    try testing.expectError(error.BuildError, reg.buildAction("Manual", "\"#g\""));
    const wrapped = try reg.buildAction("Wrapper", "{\"custom\":\"#FF\"}");
    defer wrapped.deinit(a);
    try testing.expect(wrapped.cast(Wrapper).?.value.custom.eql(copy.cast(Manual).?.*));
    const schema = (try reg.actionSchemaByName("Wrapper")).?;
    defer a.free(schema);
    try testing.expect(try std.json.validate(a, schema));
    try testing.expect(std.mem.find(u8, schema, "pattern") != null);
    const runtime = try Action.init(a, Local{ .value = .{ .key = &42 } });
    defer runtime.deinit(a);
    try testing.expectEqual(42, runtime.cast(Local).?.value.key.*);
    try testing.expectError(error.NotFound, reg.buildActionType(Local));
    try testing.expectError(error.BuildError, runtime.definition.build(a, "\"#FF\""));
    try testing.expect(runtime.definition.schema == null);
}

// The text_input group follows crates/gpui/examples/input.rs. It also drives
// growth past the small, unindexed representation of the registry.
const TextInput = ar.actions("text_input", .{
    .Backspace, .Delete, .Left,  .Right, .SelectLeft, .SelectRight, .SelectAll,
    .Home,      .End,    .Paste, .Cut,   .Copy,       .Quit,        .ShowCharacterPalette,
});

fn exerciseFailures(gpa: std.mem.Allocator) !void {
    const Commands = ar.Inventory(.{ TextInput, Global, SelectNext, Navigate, ar.registerAction(Manual) });
    var reg = try ar.ActionRegistry.init(gpa);
    defer reg.deinit();
    Commands.install(&reg) catch |err| {
        try testing.expectEqual(2, reg.allActionNames().len);
        try testing.expectEqual(ar.definitionFor(ar.NoAction), reg.lookup("gpui::NoAction").?);
        try testing.expectEqual(ar.definitionFor(ar.Unbind), reg.lookup("gpui::Unbind").?);
        try testing.expect(reg.lookup("text_input::Backspace") == null);
        try testing.expect(reg.lookup("Palette") == null);
        return err;
    };
    const view = ar.inspect(&reg);
    var schemas = try view.actionSchemas(gpa);
    defer schemas.deinit();
    try testing.expectEqual(view.allActionNames().len, schemas.items.len);
    var failure: ?ar.BuildFailure = null;
    const cmd = view.buildAction("Go", navigation_json, &failure) catch |err| {
        try testing.expectEqualStrings("Go", failure.?.name);
        try testing.expectEqual(error.OutOfMemory, failure.?.cause);
        return err;
    };
    defer cmd.deinit(gpa);
    const copy = try cmd.clone(gpa);
    defer copy.deinit(gpa);
    try testing.expect(copy.eql(cmd));
    const custom = try reg.buildAction("Manual", "\"#1a\"");
    defer custom.deinit(gpa);
    const other = try custom.clone(gpa);
    defer other.deinit(gpa);
    try testing.expect(custom.eql(other));
}

test "action registry every allocation failure unwinds installation, schema arrays, payloads and custom builders" {
    try testing.checkAllAllocationFailures(a, exerciseFailures, .{});
}

test "action registry randomized alias lookup, typed bounds, equality and clone independence" {
    var prng = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const rand = prng.random();
    const Row = ar.deriveAction(struct { id: i16, label: []const u8 }, .{
        .name = "Row",
        .deprecated_aliases = &.{ "OldRow", "list::Go" },
    });
    var reg = try ar.Inventory(.{ TextInput, Row }).init(a);
    defer reg.deinit();
    const view = ar.inspect(&reg);
    var buf: [96]u8 = undefined;
    const names = [_][]const u8{ "Row", "OldRow", "list::Go" };
    for (0..512) |i| {
        const requested = names[rand.uintLessThan(usize, names.len)];
        const n = rand.intRangeAtMost(i32, -50000, 50000);
        const json = try std.fmt.bufPrint(&buf, "{{\"id\":{d},\"label\":\"item {d}\"}}", .{ n, i });
        const id = std.math.cast(i16, n) orelse {
            try testing.expectError(error.BuildError, reg.buildAction(requested, json));
            continue;
        };
        const built = try reg.buildAction(requested, json);
        defer built.deinit(a);
        const copy = try built.clone(a);
        defer copy.deinit(a);
        @memset(&buf, 0);
        try testing.expect(view.matchesName(copy, requested));
        try testing.expectEqualStrings("Row", copy.name());
        try testing.expect(built.eql(copy));
        const expected = try std.fmt.bufPrint(&buf, "item {d}", .{i});
        try testing.expect(ar.matches(copy, Row{ .value = .{ .id = id, .label = expected } }));
        try testing.expect(!ar.matches(copy, Row{ .value = .{ .id = id +% 1, .label = expected } }));
        try testing.expect(!ar.matches(copy, Row{ .value = .{ .id = id, .label = "different" } }));
    }
}

test "action registry real keymap distinguishes payloads and respects canonical Unbind and NoAction" {
    const keymap = @import("../keymap.zig");
    const Keystroke = @import("../keystroke.zig").Keystroke;
    var reg = try ar.Inventory(.{ TextInput, SelectNext }).init(a);
    defer reg.deinit();
    var map = keymap.Keymap.init(a);
    defer map.deinit();
    const one = try reg.buildActionType(SelectNext);
    defer one.deinit(a);
    const two = try reg.buildAction("editor::Next", "{\"count\":2}");
    defer two.deinit(a);
    {
        var first = try keymap.KeyBinding.init(a, "ctrl-j", one, null);
        defer first.deinit(a);
        var second = try keymap.KeyBinding.load(a, "ctrl-k", two, .{ .action_input = "{\"count\":2}" });
        defer second.deinit(a);
        var third = try keymap.KeyBinding.init(a, "ctrl-k", try reg.buildActionType(TextInput.Left), null);
        defer third.deinit(a);
        try map.addBindings(&.{ first, second, third });
    }
    var first = map.bindingsForAction(one);
    var second = map.bindingsForAction(two);
    try testing.expect(first.next().?.action_input == null);
    try testing.expectEqualStrings("{\"count\":2}", second.next().?.action_input.?);
    try testing.expect(first.next() == null and second.next() == null);
    const unbind = try reg.buildAction("gpui::Unbind", "\"editor::SelectNext\"");
    defer unbind.deinit(a);
    var disable = try keymap.KeyBinding.init(a, "ctrl-k", unbind, null);
    defer disable.deinit(a);
    try map.addBindings(&.{disable});
    var key = try Keystroke.parse(a, "ctrl-k");
    defer key.deinit(a);
    {
        const matches = try map.bindingsForInput(a, &.{key}, &.{});
        defer matches.deinit(a);
        try testing.expectEqual(1, matches.bindings.len);
        try testing.expect(ar.matches(matches.bindings[0].action, TextInput.Left{}));
    }
    var blocked = try keymap.KeyBinding.init(a, "ctrl-k", try reg.buildActionType(ar.NoAction), null);
    defer blocked.deinit(a);
    try map.addBindings(&.{blocked});
    const none = try map.bindingsForInput(a, &.{key}, &.{});
    defer none.deinit(a);
    try testing.expectEqual(0, none.bindings.len);
}

test "action registry overrides retain nominal type identity and per-item namespaces" {
    const Renamed = ar.actions(null, .{
        .Visible = .{ .namespace = "editor", .name = "Select" },
        .Other = .{ .namespace = "editor", .name = "Select" },
        .Plain = .{},
    });
    try testing.expectEqualStrings("editor::Select", Renamed.Visible.action_name);
    try testing.expectEqualStrings("Plain", Renamed.Plain.action_name);
    const command = try Action.init(a, Renamed.Visible{});
    defer command.deinit(a);
    try testing.expect(!ar.matches(command, Renamed.Other{}));
    try testing.expectError(error.DuplicateAction, ar.Inventory(.{Renamed}).init(a));
}

test "action registry excessive nesting in recursive payloads fails cleanly" {
    const Tree = struct { children: []const @This() };
    const Recursive = ar.deriveAction(Tree, .{});
    var reg = try ar.Inventory(.{Recursive}).init(a);
    defer reg.deinit();
    const too_deep = comptime blk: {
        var json: []const u8 = "";
        for (0..80) |_| json = "{\"children\":[" ++ json ++ "]}";
        break :blk json;
    };
    try testing.expectError(error.BuildError, reg.buildAction(Recursive.action_name, too_deep));
}
