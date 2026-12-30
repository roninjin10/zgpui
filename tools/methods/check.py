#!/usr/bin/env python3
"""Check the downstream Zig method fixture against committed Rust source."""
import argparse
from collections import Counter
from dataclasses import dataclass
import difflib
import io
from pathlib import Path
import re
import subprocess
import tarfile

PIN = "8033604e6b36262fd4548998ff5d0091d824ff37"
SRC = "crates/gpui/src"
FIXTURE = Path(__file__).resolve().parents[2] / "examples/consumer_methods_generated.zig"

# These are Rust owner names, never a list inferred from the Zig implementation.
INHERENT = set("""
    Window WindowHandle AnyWindowHandle App Context Application AsyncApp AsyncWindowContext
    Entity WeakEntity AnyEntity AnyWeakEntity AnyElement AnyView ElementId Div
    TestAppBuilder TestAppContext VisualTestContext VisualTestAppContext
    FocusHandle FocusId WeakFocusHandle Keymap KeyBinding KeyBindingContextPredicate
    KeyContext Keystroke Modifiers Font TextStyle TextSystem WindowTextSystem
    LineLayout WrappedLineLayout ShapedLine WrappedLine LineWrapper
    Text TextLayout StyledText InteractiveText Image ImageFormat ImageSource Img RenderImage
    List ListState ScrollHandle UniformList UniformListScrollHandle Animation
    RetainAllImageCache AnyImageCache ImageCacheItem ImageFrame AnyWeakView
    MissingGlyph FontFeatures FontFallbacks StyleRefinement HighlightStyle
    ClickEvent ClipboardItem MouseDownEvent MouseUpEvent WindowBounds PaintQuad MenuItem
""".split())
TRAITS = set("""
    AppContext WindowContext ReadGlobal GlobalContext TestEntityExt Action
    AsKeystroke Element IntoElement ParentElement InteractiveElement StatefulInteractiveElement
    Styled StyledImage View Render RenderOnce Focusable AnimationExt UpdateGlobal
    ImageCache ImageCacheProvider InputEvent MissingGlyphSink UniformListDecoration
""".split())

# rustfmt at the pin puts each selected top-level header on one line. A
# closing brace at column zero ends the block. This deliberately excludes
# nested test modules, doctests, private methods and trait *implementations*.
HEADER = re.compile(
    r"^(?:impl(?:<[^\n{}]+>)? (?P<owner>\w+)(?:<[^\n{}]+>)?"
    r"|pub trait (?P<trait>\w+)\b[^\n{}]*) *\{ *$", re.M
)
END = re.compile(r"^}", re.M)
METHOD = re.compile(
    r"^    (?P<public>pub )?(?:(?:async|const|unsafe) )*fn (?:r#)?(?P<name>\w+)\b",
    re.M,
)


@dataclass(frozen=True)
class Method:
    owner: str
    name: str
    instance: bool

    @property
    def label(self):
        return f"{self.owner}.{self.name}"


def takes_self(signature):
    """Skip generic parameters, including fn pointer bounds and -> arrows."""
    depth = 0
    for i, char in enumerate(signature):
        if char == "<":
            depth += 1
        elif char == ">" and signature[i - 1] != "-":
            depth -= 1
        elif char == "(" and depth == 0:
            first = signature[i + 1:]
            return bool(re.match(r"\s*(?:&\s*(?:'\w+\s+)?)?(?:mut\s+)?self\b", first))
    raise ValueError(f"Unrecognized Rust signature {signature[:100]!r}")


def methods(source):
    for header in HEADER.finditer(source):
        trait = header["trait"]
        owner = trait or header["owner"]
        if owner not in (TRAITS if trait else INHERENT):
            continue
        end = END.search(source, header.end())
        if end is None:
            raise ValueError(f"Unterminated block for {owner}")
        for method in METHOD.finditer(source, header.end(), end.start()):
            if trait or method["public"]:
                yield Method(owner, method["name"], takes_self(source[method.end():end.start()]))


def read_checkout(checkout):
    """Read git objects so uncommitted changes cannot redefine the baseline."""
    def git(*args):
        return subprocess.check_output(["git", "-C", str(checkout), *args])

    if git("rev-parse", "HEAD").decode().strip() != PIN:
        raise ValueError(f"Expected upstream HEAD {PIN}")
    archive = git("archive", "--format=tar", PIN, SRC)
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as files:
        for member in files:
            if member.isfile() and member.name.endswith(".rs"):
                yield files.extractfile(member).read().decode("utf-8")


def inventory(files):
    table = {}
    for source in files:
        for method in methods(source):
            # Mutually exclusive cfg blocks can declare the same public API.
            if table.setdefault(method.label, method) != method:
                raise ValueError(f"Conflicting receivers for {method.label}")
    absent = (INHERENT | TRAITS) - {method.owner for method in table.values()}
    if absent:
        raise ValueError(f"Missing public owners: {sorted(absent)}")
    return table


# Representative applications of public Zig generic types.
TYPES = {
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


def check_line(method):
    owner, name, key = method.owner, method.name, method.label
    if key in FIELDS:
        namespace, field, expected = FIELDS[key]
        return f'P.field({namespace}, "{field}", {expected}, "{key}");'
    namespace = TYPES.get(owner, "g." + owner)
    receiver = RECEIVERS.get(owner, namespace)
    namespace, receiver, moved_name = MOVED.get(key, (namespace, receiver, None))
    camel = re.sub(r"_([a-z0-9])", lambda match: match[1].upper(), name)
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


def generate(table):
    stale_owners = (TYPES.keys() | RECEIVERS.keys()) - (INHERENT | TRAITS)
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
    for key, method in sorted(table.items()):
        if last != method.owner:
            if last is not None:
                lines.append("")
            last = method.owner
            lines.append(f"    // {last}" + (" (trait)" if last in TRAITS else ""))
        lines.append("    " + check_line(method))
    return "\n".join(lines + ["}", ""])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="Pinned zed-industries/gpui checkout")
    parser.add_argument("--write", action="store_true", help="Regenerate the committed Zig fixture")
    args = parser.parse_args()
    table = inventory(read_checkout(args.checkout))
    expected = generate(table)
    if args.write:
        FIXTURE.write_bytes(expected.encode("utf-8"))
    else:
        actual = FIXTURE.read_text(encoding="utf-8") if FIXTURE.exists() else ""
        if actual != expected:
            diff = difflib.unified_diff(actual.splitlines(), expected.splitlines(),
                                        fromfile=FIXTURE.name, tofile="pinned GPUI", lineterm="")
            raise SystemExit("\n".join(diff) + "\nRegenerate with --write and review the diff.")
    counts = Counter(method.owner for method in table.values())
    print(f"{len(table)} Rust methods on {len(counts)} owners "
          f"({len(TRAITS)} traits), {len(FIELDS)} typed fields or callbacks, "
          f"{len(CLIPBOARD)} target-conditional functions. Run zig build consumer-test.")


if __name__ == "__main__":
    main()
