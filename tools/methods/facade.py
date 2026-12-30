"""Typed migration routes for free functions, constants and generated owners."""
from collections import defaultdict
import json
import re

from catalog import FACADE, hidden, public_modules, reexports

# Each signature describes the public Zig route, including allocator and I/O
# arguments. A null type stands for a Zig parameter or result depending on
# generic arguments. The consumer also instantiates representative calls.
A = "std.mem.Allocator"
IO = "std.Io"
TEXT = "[]const u8"
BOUNDS = "g.Bounds(g.Pixels)"
SIGNATURES = {}


def signature(names, result, *parameters):
    for name in names.split():
        if name in SIGNATURES:
            raise ValueError(f"Duplicate free function {name}")
        SIGNATURES[name] = parameters, result


signature("generate_list_of_all_registered_actions", "g.RegisteredActions")
signature("is_no_action is_unbind", "bool", "g.Action")
signature("block_on", None, A, IO, None)
signature("bench_platform", "!g.BenchPlatform", A, IO,
          "?g.HeadlessRendererFactory(g.PlatformHeadlessRenderer)", "?g.PlatformTextSystem")
signature("hash", "u64", None)
signature("retain_all", "g.RetainAllImageCacheProvider", None)
signature("black transparent_black transparent_white white red blue green yellow", "g.Hsla")
signature("rgb rgba", "g.Rgba", "u32")
signature("swap_rgba_pa_to_bgra", "void", "[]u8")
signature("hsla", "g.Hsla", "f32", "f32", "f32", "f32")
signature("opaque_grey", "g.Hsla", "f32", "f32")
signature("checkerboard", "g.Background", None, "f32")
signature("pattern_slash", "g.Background", None, "f32", "f32")
signature("solid_background", "g.Background", None)
signature("linear_color_stop", "g.LinearColorStop", None, "f32")
signature("linear_gradient", "g.Background", "f32", "g.LinearColorStop", "g.LinearColorStop")
signature("ease_in_out ease_out_quint heartbeat linear quadratic", "f32", "f32")
signature("bounce", None, None)
signature("pulsating_between", "g.easing.Pulsating", "f32", "f32")
signature("anchored div svg", None, "type", A)
signature("canvas", None, "type", A, None, None)
signature("container_query image_cache img", None, "type", A, None)
signature("surface deferred", None, "type", None)
signature("list", None, "type", None, None)
signature("uniform_list", None, "type", A, None, "usize", None)
signature("point size bounds", None, None, None)
signature("px", "g.Pixels", "f32")
signature("rems", "g.Rems", "f32")
signature("percentage", "g.Percentage", "f32")
signature("degrees gradians radians turns", "g.Radians", "f32")
signature("phi", "g.DefiniteLength")
signature("relative", "g.DefiniteLength", "f32")
signature("auto", "g.Length")
signature("get_gamma_correction_ratios", "[4]f32", "f32")
signature("refresh_interval_from_hz", "?std.Io.Duration", "f64")
signature("get_all_timings", "![]g.ThreadTaskTimings", A, "g.TasksIncluded")
signature("get_current_thread_timings get_current_thread_task_timings",
          "!g.ThreadTaskTimings", A, "g.TasksIncluded")
signature("take_all_stats", "![]g.ThreadTaskStatistics", A, "g.TasksIncluded")
signature("update_running_task", "!void", "g.profiler.SpawnTime", "g.SerializedLocation")
signature("save_task_timing", "!void")
signature("take_action_stats", "g.ActionStatistics")
signature("set_trace_enabled", "bool", "bool")
signature("trace_enabled", "bool")
signature("histogram_bucket_counts", "![]u64", A, "g.profiler.Histogram", "[]const u64")
signature("record_frame_event", "!void", "g.FrameEvent")
signature("quad_depth_scale", "f32", "usize")
signature("quad_depth", "f32", "u32", "f32")
signature("calculate_seeds", "!g.Seeds", "u64", "[]const u64")
signature("sampled_easing", "g.SampledEasing", "g.SpringConfig", "f32")
signature("combine_highlights", "!g.CombinedHighlights", A, "[]const g.HighlightSpan",
          "[]const g.HighlightSpan")
signature("apply_seed_to_proptest_config", None, None)
signature("seed_strategy", "!g.SeedStrategy")
signature("run_test", "!void", A, IO, "g.testing.Options", None)
signature("run_test_once", None, A, IO, "u64", None)
signature("observe", "!g.Observation(void)", None, "*g.App")
signature("underline_y_offset", "g.Pixels", "g.Pixels", "g.Pixels", "g.Pixels")
signature("font", "g.Font", TEXT)
signature("font_name_with_fallbacks", TEXT, TEXT, TEXT)
signature("font_name_with_fallbacks_shared", None, None, None)
signature("fill", "g.PaintQuad", BOUNDS, None)
signature("outline", "g.PaintQuad", BOUNDS, None, "g.BorderStyle")
signature("quad", "g.PaintQuad", BOUNDS, None, None, None, None, "g.BorderStyle")
signature("fallback_prompt_renderer", "!g.RenderablePromptHandle", "g.PromptLevel",
          TEXT, "?" + TEXT, "[]const g.PromptButton", "g.PromptHandle", "*g.Window", "*g.App")
signature("styled_reflection.methods", None, "type")
signature("styled_reflection.find_method", None, "type", TEXT)

FUNCTION = re.compile(r"^pub (?:(?:unsafe|async|const) )*fn (\w+)", re.M)
CONSTANT = re.compile(r"^pub const (\w+): ([^=]+) = (.*?);$", re.M | re.S)
MODULES = {"popup", "layer_shell", "hang", "journal", "inspector_reflection", "styled_reflection"}
NESTED = {"is_no_action", "is_unbind", "percentage"}
ALIAS = {"test": "testing"}


def rust_constant(ty, expr):
    """Translate the literal forms used by exported constants at this pin."""
    if ty in {"usize", "u8", "u32", "f32"} and re.fullmatch(r"[\d_]+\.?", expr):
        return f"@as({ty}, {expr.rstrip('.')})"
    if ty == "Duration":
        match = re.fullmatch(r"Duration::from_(secs|millis|micros|nanos)\(([\d_]+)\)", expr)
        if match:
            unit = {"secs": "Seconds", "millis": "Milliseconds", "micros": "Microseconds",
                    "nanos": "Nanoseconds"}[match[1]]
            return f"std.Io.Duration.from{unit}({match[2]})"
    if ty == "Size<Pixels>":
        match = re.fullmatch(r"size\(px\((\d+)\.\), px\((\d+)\.\)\)", expr)
        if match:
            return f"g.Size(g.Pixels).init(g.px({match[1]}), g.px({match[2]}))"
    if ty == "&str":
        return json.dumps(json.loads(re.sub(r"\\\n\s*", "", expr)))
    if re.fullmatch(r"\[u64; \d+\]", ty):
        values = json.loads(expr)
        if len(values) == int(ty[6:-1]) and all(type(v) is int for v in values):
            return "[" + str(len(values)) + "]u64{ " + ", ".join(map(str, values)) + " }"
    raise ValueError(f"Review Rust constant {ty} = {expr}")


def flag_values(source, name):
    """GPUI uses one bit per name in each public bitflags! declaration."""
    decl = re.search(rf"^    pub struct {name}: (u8|u32) \{{\n(.*?)^    }}", source, re.M | re.S)
    if decl is None:
        raise ValueError(f"Missing flag declaration for {name}")
    flags = []
    for key, expr in re.findall(r"^        const (\w+) = (.*?);$", decl[2], re.M):
        match = re.fullmatch(r"(\d+)(?: << (\d+))?", expr)
        if not match:
            raise ValueError(f"Unsupported flag {key} = {expr}")
        bits = int(match[1]) << int(match[2] or 0)
        if bits != 1 << len(flags):
            raise ValueError(f"Review wire order for {name}.{key}")
        flags.append(key)
    if not flags:
        raise ValueError(f"Empty flags {name}")
    return decl[1], flags


def derive_source(src, name, derive):
    decl = re.search(rf"^pub (?:struct|enum) {re.escape(name)}\b", src, re.M)
    if decl is None:
        return False
    _, marker, attrs = src[:decl.start()].rpartition("#[derive(")
    if not marker:
        return False
    return bool(re.match(rf"[^\]]*\b{derive}\b[^\]]*\)\]\s*(?:#\[[^\]]+\]\s*)*$", attrs))


def exposed_values(root):
    """Keep free functions and constants distinct from modules and macros."""
    exposed = set()
    for crate, src, alias, internal in reexports(root):
        if internal or crate == "gpui_macros" or (src[0].isupper() and not src.isupper()):
            continue
        if src != alias:
            raise ValueError(f"Review free function alias {src} as {alias}")
        exposed.add(src)
    if MODULES - exposed:
        raise ValueError(f"Missing module exports {sorted(MODULES - exposed)}")
    exposed -= MODULES
    return exposed


class Facade:
    def __init__(self, files, catalog):
        self.functions = set()
        self.constants = {}
        self.auxiliary = set()
        self.aliases = defaultdict(set)
        self.classified = {}
        self.refinements = {}
        self.bitflags = {}
        self.sources = files
        self.inspect_types(catalog)
        self.inspect_values()

    def inspect_types(self, catalog):
        files = self.sources
        derive = files["refineable/derive_refineable/src/derive_refineable.rs"]
        if "pub fn is_some(&self)" not in derive:
            raise ValueError("Review Refineable method generation")
        for path, types in (
            ("geometry", "Point Bounds Size Edges Corners"),
            ("style", "Style GridTemplate TextStyle"),
            ("text_system", "UnderlineStyle StrikethroughStyle"),
        ):
            for base in types.split():
                if not derive_source(files[f"gpui/src/{path}.rs"], base, "Refineable"):
                    raise ValueError(f"Missing Refineable derive for {base}")
                name = base + "Refinement"
                self.refinements[name] = (base, "(g.Pixels)" if path == "geometry" else "")
                self.classified[name] = f"Refineable derive on {base}"
        for path, name in (
            ("platform", "DisplayChanges"),
            ("platform", "WindowingModes"),
            ("platform/layer_shell", "layer_shell.Anchor"),
            ("platform/popup", "popup.PopupConstraintAdjustment"),
        ):
            self.bitflags[name] = flag_values(files[f"gpui/src/{path}.rs"], name.split(".")[-1])
            self.classified[name] = f"bitflags! in {path}.rs"
        platform = files["gpui/src/platform.rs"]
        if not derive_source(platform, "CursorStyle", "EnumIter"):
            raise ValueError("Missing EnumIter on CursorStyle")
        enum = platform.split("pub enum CursorStyle {", 1)[1].split("\n}", 1)[0]
        self.cursors = re.findall(r"^    (\w+),$", enum, re.M)
        if not self.cursors:
            raise ValueError("Missing cursor variants")
        action = files["gpui/src/action.rs"]
        if not re.search(r"actions!\(\s*gpui,\s*\[[^\]]*\bNoAction\b", action):
            raise ValueError("Review NoAction macro")
        if "pub struct Unbind(pub gpui::SharedString);" not in action:
            raise ValueError("Review Unbind payload")
        if not re.search(r"pub use web_time::\{[^}]*\bInstant\b", files["gpui_scheduler/src/gpui_scheduler.rs"]):
            raise ValueError("Review scheduler clock provider")
        self.classified.update({
            "CursorStyleIter": "EnumIter derive on CursorStyle",
            "Instant": "web_time re-export through gpui_scheduler",
            "NoAction": "actions! in action::no_action",
            "Unbind": "tuple struct inside action::no_action",
        })
        # The two scoped flags live inside bitflags! blocks. The other
        # classified names must also be present in the actual root exports.
        scoped = {name for name in self.bitflags if "." in name}
        names = set(catalog.owners.values()) - catalog.hidden
        missing = self.classified.keys() - names - scoped
        unresolved = names - catalog.declared - {m.owner for m in catalog.table.values()}
        if missing or unresolved - self.classified.keys():
            raise ValueError(f"Missing {sorted(missing)} or unclassified "
                             f"{sorted(unresolved - self.classified.keys())} public names")

    def inspect_values(self):
        root = self.sources[FACADE]
        exposed = exposed_values(root)
        # Use the actual public definition for const values and visibility.
        # A few doc-hidden profiler helpers also have a public root re-export.
        definitions = defaultdict(set)
        for path, source in self.sources.items():
            if path != "gpui_scheduler/src/seeds.rs" and not path.startswith("gpui/src/"):
                continue
            for item in FUNCTION.finditer(source):
                definitions[item[1]].add(hidden(source, item.start()))
            for name in NESTED:
                if re.search(rf"^    pub fn {name}\b", source, re.M):
                    definitions[name].add(False)
            for item in CONSTANT.finditer(source):
                if item[1] in exposed:
                    self.constants[item[1]] = rust_constant(item[2], item[3])
        if "GLOBAL_THREAD_TIMINGS" not in exposed or not re.search(
            r"^pub static GLOBAL_THREAD_TIMINGS: spin::Mutex<Vec<GlobalThreadTimings>>",
            self.sources["gpui/src/profiler.rs"], re.M,
        ):
            raise ValueError("Review global thread timings storage")
        exposed.remove("GLOBAL_THREAD_TIMINGS")
        for name in exposed - self.constants.keys():
            if name == "block_on":
                # Re-export from pollster, whose source is external.
                self.functions.add(name)
            elif not definitions[name]:
                raise ValueError(f"No public source for {name}")
            elif definitions[name] == {True}:
                self.auxiliary.add(name)
            else:
                self.functions.add(name)

        for module, src in public_modules(self.sources, root):
            for item in FUNCTION.finditer(src):
                if not hidden(src, item.start()):
                    self.add_module_function(module, item[1])
            for item in CONSTANT.finditer(src):
                if hidden(src, item.start()):
                    continue
                name = item[1]
                value = rust_constant(item[2], item[3])
                if name in exposed:
                    if self.constants[name] != value:
                        raise ValueError(f"Conflicting constant {module}.{name}")
                    self.aliases[name].add(module)
                else:
                    self.constants[f"{module}.{name}"] = value

        derive = self.sources["gpui_macros/src/derive_inspector_reflection.rs"]
        for fn in re.findall(r"^            pub fn (\w+)", derive, re.M):
            self.add_module_function("styled_reflection", fn)
        found = self.functions | self.auxiliary
        if found != SIGNATURES.keys():
            raise ValueError(f"Missing or stale free function routes {sorted(found ^ SIGNATURES.keys())}")

    def add_module_function(self, module, name):
        if name in self.functions:
            self.aliases[name].add(module)
        else:
            self.functions.add(f"{module}.{name}")

    def summary(self):
        lines = [
            "",
            "## Free functions and constants",
            "",
            f"Checks cover {len(self.functions)} distinct public functions including "
            "the external `block_on` re-export and the two generated styled reflection functions. "
            f"All {len(self.constants)} public constants have value and type checks. "
            "Repeated module exports count once. The fixture separately validates "
            f"{len(self.auxiliary)} doc-hidden helper functions and the public reference "
            "to the shared profiler registry.",
            "",
            "The doc-hidden helpers are "
            + ", ".join(f"`{name}`" for name in sorted(self.auxiliary)) + ".",
            "",
            "## Generated, indirect and nested public types",
            "",
            "The following entries have specialized consumer checks. Generated methods "
            "are excluded from the directly written method total.",
            "",
            "| Type | Source |",
            "| --- | --- |",
        ]
        for name, source in sorted(self.classified.items()):
            lines.append(f"| `{name}` | `{source}` |")
        return lines

    def checks(self, camel):
        yield "// Free functions, including module-qualified exports"
        for key in sorted(self.functions | self.auxiliary):
            namespace, _, name = key.rpartition(".")
            params, result = SIGNATURES[key]
            args = ", ".join(param or "null" for param in params)
            if len(params) > 1:
                args = " " + args + " "
            expected = result.lstrip("!") if result else "null"
            fallible = "true" if result and result.startswith("!") else "false"
            for module in [namespace, *sorted(self.aliases[key])]:
                label = f"{module}.{name}" if module else name
                path = "g." + ALIAS.get(module, module) if module else "g"
                if key == "generate_list_of_all_registered_actions":
                    path = "g.Inventory(.{})"
                yield (f'P.facade.signature({path}, "{camel(name)}", &.{{{args}}}, '
                       f'{expected}, {fallible}, "{label}");')
        yield "// Pinned constants"
        for key, expr in sorted(self.constants.items()):
            module, _, name = key.rpartition(".")
            for path in [module, *sorted(self.aliases[key])]:
                label = f"{path}.{name}" if path else name
                yield f'P.facade.constant(g.{label}, {expr}, "{label}");'
        yield "// Refinement types and bitflags"
        for name, (base, args) in sorted(self.refinements.items()):
            yield f'P.facade.refinement(g.{base}{args}, g.{name}{args});'
        for name, (wire, flags) in sorted(self.bitflags.items()):
            values = ", ".join(json.dumps(flag) for flag in flags)
            yield f'P.facade.flags(g.{name}, {wire}, &.{{ {values} }});'
        variants = ", ".join("." + re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower()
                             for name in self.cursors)
        yield f'P.facade.cursorOrder(&.{{ {variants} }});'
