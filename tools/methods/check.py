#!/usr/bin/env python3
"""Check the downstream Zig method fixture against committed Rust source."""
import argparse
import difflib
from pathlib import Path
import re

from catalog import Catalog, PIN, read_checkout
from facade import Facade

FIXTURE = Path(__file__).resolve().parents[2] / "examples/consumer_methods_generated.zig"
REPORT = Path(__file__).with_name("coverage.md")


def camel_case(name):
    return re.sub(r"_([a-z0-9])", lambda match: match[1].upper(), name)


# Representative applications of public Zig generic types.
TYPES = {
    "inspector_reflection.FunctionReflection": "g.inspector_reflection.FunctionReflection(Div)",
    "prelude.FluentBuilder": "g.prelude.FluentBuilder(Div)",
    **{k: f"g.{k}(g.Pixels)" for k in
       ("Point", "Size", "Bounds", "Corners", "Edges", "ContentMask", "Half", "IsZero")},
    **{k: f"g.{k}(g.Window)" for k in
       ("Anchored", "Deferred", "Surface", "Svg", "Interactivity")},
    **{k: f"g.{k}(u32)" for k in
       ("Task", "FallibleTask", "DragMoveEvent", "Reservation")},
    **{k: f"g.{k}(f32)" for k in ("SpringAnimation", "SpringTarget", "Interpolate")},
    "Along": "g.Along(g.Point(g.Pixels))",
    "Asset": "g.Asset(g.ImageAssetLoader)",
    "Refineable": "g.Refineable(P.Settings)",
    "IsEmpty": "g.IsEmpty(g.Refineable(P.Settings).Refinement)",
    "Cascade": "g.Cascade(P.Settings)",
    "PlatformFrameSignal": "g.PlatformFrameSignal(false)",
    "AnimationElement": "g.AnimationElement(g.Window, Div, fn (Div, f32) Div)",
    "SpringAnimationElement": "g.SpringAnimationElement(g.Window, Div, g.SpringAnimation(f32), fn (Div, f32) Div)",
    "EntityInputHandler": "g.EntityInputHandler(P.Editor)",
    "ElementInputHandler": "g.ElementInputHandler(P.Editor)",
    "InputHandler": "P.Handler",
    "PlatformInputHandler": "g.PlatformInputHandler(P.Handler, g.WindowContext, g.FocusId)",
    **{key: f"g.{key}(P.View)" for key in
       ("WindowHandle", "Context", "Entity", "WeakEntity", "TestEntityExt")},
    **{key: f"g.{key}(g.Window)" for key in
       ("Div", "List", "ListState", "UniformList", "Img", "AnyView",
        "AnyElement", "AnyWeakView", "InteractiveText", "UniformListDecoration",
        "ImageCacheProvider")},
    "GlobalContext": "g.GlobalContext(g.App)",
    "ReadGlobal": "g.ReadGlobal(g.GlobalColors)",
    "UpdateGlobal": "g.UpdateGlobal(g.GlobalColors)",
    "AnimationExt": "g.AnimationExt(g.Window, Div)",
    "ImageCache": "g.ImageCache(g.RetainAllImageCache)",
    "InputEvent": "g.KeyDownEvent",
    "Focusable": "g.Focusable(P.View)",
    "AsKeystroke": "g.Keystroke",
    "Element": "g.Element(g.Window, Div)",
    "IntoElement": "g.IntoElement(g.Window, Div)",
    "ParentElement": "g.ParentElement(g.Window, Div)",
    "InteractiveElement": "Div",
    "StatefulInteractiveElement": "Div",
    "Styled": "Div",
    "StyledImage": "g.Img(g.Window)",
    "View": "g.View(g.Window, g.Entity(P.View))",
    "Render": "g.Render(g.Window, P.View)",
    "RenderOnce": "g.RenderOnce(g.Window, P.Component)",
}
RECEIVERS = {
    "prelude.FluentBuilder": "Div",
    "Along": "g.Point(g.Pixels)",
    "Half": "g.Pixels",
    "IsZero": "g.Pixels",
    "IsEmpty": "g.Refineable(P.Settings).Refinement",
    "EntityInputHandler": "P.Editor",
    "SpringTarget": "f32",
    "ParentElement": "Div", "Element": "Div", "IntoElement": "Div", "AnimationExt": "Div",
    "GlobalContext": "g.App", "Focusable": "P.View", "View": "g.Entity(P.View)",
    "Render": "P.View", "RenderOnce": "P.Component",
}
# Application builder methods are options passed to initWithOptions.
OPTIONS = {
    "new_inaccessible": ("accessibility_force_disabled", "bool"),
    "with_assets": ("asset_source", "g.AssetSource"),
    "with_shared_assets": ("asset_source", "g.AssetSource"),
    "with_restart_arguments": ("restart_arguments", "[]const []const u8"),
    "with_image_decoder": ("image_decoder", "?g.ImageDecoder"),
    "with_clipboard_image_preferences": ("clipboard_image_preferences", "?[]const g.ImageFormat"),
    "with_http_client": ("http_client", "?g.HttpClient"),
    "with_quit_mode": ("quit_mode", "g.QuitMode"),
    "with_windowing": ("windowing", "?g.WindowingRequest"),
}
# Plain data and callbacks, accounted for separately from fn declarations.
FIELDS = {
    "RunnableMeta.spawned": ("g.RunnableMeta", "spawned", "g.SpawnTime"),
    "RunnableMeta.location": ("g.RunnableMeta", "location", "?std.lang.SourceLocation"),
    **{f"randomized_element_tree.RandomizedElementTreeConfig.{name}":
       ("g.randomized_element_tree.RandomizedElementTreeConfig", name, expected)
       for name, expected in (
           ("seed", "u64"), ("element_count", "usize"),
           ("topology", "g.randomized_element_tree.RandomizedElementTreeTopology"),
           ("entity_density", "f64"), ("handler_density", "f64"),
       )},
    "KeybindingKeystroke.inner": ("g.KeybindingKeystroke", "inner", "g.Keystroke"),
    "KeybindingKeystroke.key": ("g.KeybindingKeystroke", "display_key", "[]const u8"),
    "KeybindingKeystroke.modifiers": ("g.KeybindingKeystroke", "display_modifiers", "g.Modifiers"),
    "PendingInputStatus.keystrokes": ("g.PendingInputStatus", "keystrokes", "[]const g.Keystroke"),
    "PendingInputStatus.timeout": ("g.PendingInputStatus", "timeout", "?g.PendingInputTimeoutStatus"),
    "PendingInputTimeoutStatus.duration": ("g.PendingInputTimeoutStatus", "duration_ns", "u64"),
    "PlatformKeyboardLayout.id": ("g.PlatformKeyboardLayout", "id", "[]const u8"),
    "PlatformKeyboardLayout.name": ("g.PlatformKeyboardLayout", "name", "[]const u8"),
    "PlatformKeyboardLayout.mapper": ("g.PlatformKeyboardLayout", "mapper", "g.PlatformKeyboardMapper"),
    **{f"Application.{name}": ("g.ApplicationOptions", *field)
       for name, field in OPTIONS.items()},
    "KeyBinding.keystrokes": ("g.KeyBinding", "keystrokes", "[]g.KeybindingKeystroke"),
    "KeyBinding.action": ("g.KeyBinding", "action", "g.Action"),
    "KeyBinding.predicate": ("g.KeyBinding", "context_predicate", "?g.KeyBindingContextPredicate"),
    "KeyBinding.meta": ("g.KeyBinding", "meta", "?g.KeyBindingMetaIndex"),
    "KeyBinding.action_input": ("g.KeyBinding", "action_input", "?[]const u8"),
    "MenuItem.separator": ("g.MenuItem", "separator", "void"),
    "MenuItem.submenu": ("g.MenuItem", "submenu", "g.Menu"),
    "MissingGlyph.grapheme": ("g.MissingGlyph", "grapheme", "[]const u8"),
    "MissingGlyph.font_class": ("g.MissingGlyph", "font_class", "g.FallbackFontClass"),
    "WindowHandle.new": ("g.WindowHandle(P.View)", "id", "g.WindowId"),
    "Action.name_for_type": ("g.ActionData", "name", "[]const u8"),
    "Action.deprecated_aliases": ("g.ActionData", "deprecated_aliases", "[]const []const u8"),
    "Action.deprecation_message": ("g.ActionData", "deprecation_message", "?[]const u8"),
    "Action.documentation": ("g.ActionData", "documentation", "?[]const u8"),
    "Action.build": ("g.ActionData", "build", "*const fn (std.mem.Allocator, []const u8) g.ActionBuildError!g.Action"),
    "Action.action_json_schema": ("g.ActionData", "json_schema", "?*const fn (std.mem.Allocator) std.mem.Allocator.Error![]u8"),
}
NAMES = {
    "randomized_element_tree.RandomizedElementTree.new_with_config": "initWithConfig",
    "Action.as_any": "cast",
    "Bounds.union": "unite",
    "BoxShadow.inset": "withInset",
    "DispatchPhase.bubble": "isBubble",
    "DispatchPhase.capture": "isCapture",
    "Fill.color": "asColor",
    "LineFragment.text": "fromText",
    "LineFragment.element": "fromElement",
    "Menu.items": "withItems",
    "Menu.disabled": "withDisabled",
    "PromptButton.ok": "initOk",
    "PromptButton.cancel": "initCancel",
    **{f"FontMetrics.{k}": camel_case(k) + "Px"
       for k in ("ascent", "descent", "line_gap", "underline_position", "underline_thickness",
                 "cap_height", "x_height", "bounding_box")},
    "Application.with_platform": "init",
    "App.defer": "deferCallback",
    "Window.defer": "deferCallback",
    "Window.simulate_next_frame": "runNextFrameCallbacks",
    "WindowHandle.root": "entity",
    "Keymap.new": "initWithBindings",
    "RenderImage.delay": "frameDuration",
    "HighlightStyle.color": "from",
    "PaintQuad.background": "withBackground",
    "MenuItem.action": "initAction",
    "UniformListDecoration.compute": "call",
    "Action.boxed_clone": "clone",
    "Action.partial_eq": "eql",
    **{f"Modifiers.{k}": f"{k}Key" for k in ("control", "alt", "shift", "function")},
}
# Zig's split modules and extension adapters. Check the actual receiver.
MOVED = {
    "colors.DefaultColors.default_colors": ("g", "g.App", "defaultColors"),
    "BgraImage.from_rgba": ("g.image_codec", None, "fromRgba"),
    "Bounds.centered": ("g", None, "centered"),
    "Bounds.maximized": ("g", None, "maximized"),
    "Scene.report_scene_stats": ("g", "g.Scene", "reportSceneStats"),
    "LineLayout.paint": ("g", "g.LineLayout", "paintLayout"),
    "LineLayout.paint_background": ("g", "g.LineLayout", "paintLayoutBackground"),
    "RenderImage.new": ("g.image_codec", None, "fromLegacyFrames"),
    "ImageFrame.from_rgba": ("g.image_codec", None, "frameFromRgba"),
    "Entity.cached": ("g.Views(g.Window)", "g.Entity(P.View)", "cached"),
    "AnyWindowHandle.build_entity": ("g.ScopedWindowContext", "g.ScopedWindowContext", "newWindowEntity"),
    "AnyWindowHandle.read": ("g.AppContext(g.App)", "g.AppContext(g.App)", "readWindow"),
    **{f"Image.{name}": ("g.image_source", "g.Image", None) for name in
       ("use_render_image", "get_render_image", "remove_asset", "claim_asset",
        "release_asset", "is_asset_cached")},
    **{f"AsyncWindowContext.{name}": ("g.WindowContext", "g.WindowContext", None)
       for name in ("window_handle", "update_root", "on_next_frame",
                    "read_global", "update_global", "spawn")},
}
CLIPBOARD = {
    "App.read_from_primary": "primary", "App.write_to_primary": "primary",
    "App.read_from_find_pasteboard": "find", "App.write_to_find_pasteboard": "find",
}


def check_line(method, specialization=None):
    owner, name, key = method.owner, method.name, method.label
    if key in FIELDS:
        namespace, field, expected = FIELDS[key]
        return f'P.field({namespace}, "{field}", {expected}, "{key}");'
    namespace = TYPES.get(owner, "g." + owner)
    if specialization:
        argument = "void" if specialization == "()" else "g." + specialization
        namespace = f"g.{owner}({argument})"
    receiver = RECEIVERS.get(owner, namespace)
    namespace, receiver, moved_name = MOVED.get(key, (namespace, receiver, None))
    camel = camel_case(name)
    decl = moved_name or NAMES.get(key, "init" if name == "new" and not method.instance else camel)
    args = f'"{decl}", "{key}"'
    if owner in {"AppContext", "WindowContext"}:
        return f'P.{owner[0].lower() + owner[1:]}({args});'
    if owner in {"InteractiveElement", "StatefulInteractiveElement", "StyledImage"} and name not in {"interactivity", "image_style"}:
        return f'P.builder(g.{owner}(g.Window, {namespace}), {namespace}, {args});'
    if owner == "Styled":
        return f'P.styled({args});'
    if key in CLIPBOARD:
        return f'P.clipboard("{CLIPBOARD[key]}", {args});'
    if not method.instance:
        return f'P.function({namespace}, {args});'
    if receiver != namespace:
        return f'P.extension({namespace}, {receiver}, {args});'
    return f'P.method({namespace}, {args});'


def checks_for(catalog, method):
    # Zig generic bodies may reject an otherwise plausible instantiation.
    # In particular SpringAnimation.init can only operate on the void state.
    concrete = catalog.specializations[method.label] & {
        "Pixels", "DevicePixels", "Length", "AbsoluteLength", "DefiniteLength", "()"
    }
    return [check_line(method, unit) for unit in sorted(concrete) or [None]]


def generate(catalog, facade=None):
    table = catalog.table
    stale_owners = (TYPES.keys() | RECEIVERS.keys()) - {m.owner for m in table.values()}
    if stale_owners:
        raise ValueError(f"Stale owner mappings: {sorted(stale_owners)}")
    for mapping in (FIELDS, NAMES, MOVED, CLIPBOARD):
        stale = set(mapping) - table.keys()
        if stale:
            raise ValueError(f"Stale migration entries: {sorted(stale)}")
    lines = [
        "// Generated by tools/methods/check.py --write. Do not edit by hand.",
        "// zed-industries/gpui " + PIN,
        'const std = @import("std");',
        'const g = @import("zgpui");',
        "const Div = g.Div(g.Window);",
        "",
        "pub fn verify(comptime P: type) void {",
    ]
    last = None
    for _, method in sorted(table.items()):
        if last != method.owner:
            if last is not None:
                lines.append("")
            last = method.owner
            lines.append(f"    // {last}" + (" (trait)" if last in catalog.traits else ""))
        for line in checks_for(catalog, method):
            lines.append("    " + line)
    if facade:
        lines.append("")
        lines.extend("    " + line for line in facade.checks(camel_case))
    return "\n".join(lines + ["}", ""])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="Pinned zed-industries/gpui checkout")
    parser.add_argument("--write", action="store_true", help="Regenerate the committed Zig fixture and coverage report")
    args = parser.parse_args()
    files = read_checkout(args.checkout)
    catalog = Catalog(files)
    facade = Facade(files, catalog)
    outputs = {
        FIXTURE: generate(catalog, facade),
        REPORT: catalog.report(len(FIELDS), len(CLIPBOARD), facade),
    }
    changes = []
    for path, expected in outputs.items():
        if args.write:
            path.write_bytes(expected.encode("utf-8"))
            continue
        actual = path.read_text(encoding="utf-8") if path.exists() else ""
        if actual != expected:
            changes.extend(difflib.unified_diff(
                actual.splitlines(), expected.splitlines(),
                fromfile=path.name, tofile="pinned GPUI", lineterm=""))
    if changes:
        raise SystemExit("\n".join(changes) + "\nRegenerate with --write and review the diff.")
    owners = {method.owner for method in catalog.table.values()}
    print(f"{len(catalog.table)} Rust methods on {len(owners)} owners "
          f"({len(owners & catalog.traits)} traits), {len(FIELDS)} typed fields or callbacks, "
          f"{len(CLIPBOARD)} target-conditional functions. "
          f"{len(facade.functions)} public free functions and {len(facade.constants)} constants. "
          "Run zig build consumer-test.")


if __name__ == "__main__":
    main()
