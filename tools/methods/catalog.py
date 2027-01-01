"""Public, directly written Rust declarations at GPUI's pinned facade."""
from collections import Counter, defaultdict
from dataclasses import dataclass
import io
import re
import subprocess
import tarfile

PIN = "5a09cf57d011855eba165537805d8cb2b07238e4"
FACADE = "gpui/src/gpui.rs"
# Only the crates with public type re-exports in gpui.rs. In particular,
# private structs in the platform implementations are not part of this API.
SOURCES = {
    "gpui": "src",
    "gpui_scheduler": "src",
    "gpui_shared_string": "gpui_shared_string.rs",
    "gpui_util": "src",
    "refineable": "src",
    "bench_metrics": "src",
}


def read_checkout(checkout):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(checkout), *args])

    if git("rev-parse", "HEAD").decode().strip() != PIN:
        raise ValueError(f"Expected upstream HEAD {PIN}")
    paths = [f"crates/{crate}/{path}" for crate, path in SOURCES.items()]
    paths.extend([
        "crates/gpui_macros/src/derive_inspector_reflection.rs",
        "crates/refineable/derive_refineable/src/derive_refineable.rs",
    ])
    archive = git("archive", "--format=tar", PIN, *paths)
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as files:
        return {
            member.name[len("crates/"):]: files.extractfile(member).read().decode("utf-8")
            for member in files
            if member.isfile() and member.name.endswith(".rs")
        }


DECL = re.compile(r"^pub (?:unsafe )?(?:struct|enum|trait|union|type) (\w+)", re.M)
PRIVATE = re.compile(r"^(?:pub\([^)]+\) )?(?:struct|enum|union|trait|type) (\w+)", re.M)
USE = re.compile(r"^pub use ([^;]+);", re.M)
MODULE = re.compile(r"^pub mod (\w+);", re.M)
# Direct, top-level rustfmt blocks. Handles generic impls, where clauses
# and qualified impl crate::Scene. Do not descend into nested tests.
HEADER = re.compile(r"^(?:impl\b|pub (?:unsafe )?trait\b)[^{};]*\{ *$", re.M)
END = re.compile(r"^}", re.M)
METHOD = re.compile(
    r"^    (?P<public>pub )?(?:(?:async|const|unsafe) )*fn (?:r#)?(?P<name>\w+)\b",
    re.M,
)


def hidden(source, pos):
    """Inspect the immediately preceding attribute and rustdoc lines."""
    at = pos
    in_attribute = False
    while at:
        start = source.rfind("\n", 0, at - 1) + 1
        line = source[start:at].strip()
        at = start
        if line.startswith("///"):
            continue
        if line in {"#[doc(hidden)]", "#[cfg(test)]"}:
            return True
        if line.startswith("#[cfg("):
            # cfg(all(test, ...)) still requires compiling the dependency
            # as a test crate. Keep cfg(any(test, feature = "test-support"))
            # even when that disjunction appears inside an all(...) group.
            attr = re.match(r"#\[cfg\(\s*all\((.*?)\)\s*\)\]", source[start:pos].strip(), re.S)
            if attr:
                expr = attr[1]
                while "(" in expr:
                    shorter = re.sub(r"\([^()]*\)", "", expr)
                    if shorter == expr:
                        raise ValueError(f"Unbalanced cfg {attr[0]}")
                    expr = shorter
                if "test" in (condition.strip() for condition in expr.split(",")):
                    return True
        if line.startswith("#["):
            in_attribute = False
        elif line.endswith("]"):
            in_attribute = True
        elif not in_attribute:
            break
    return False


@dataclass(frozen=True)
class Method:
    owner: str
    name: str
    instance: bool

    @property
    def label(self):
        return f"{self.owner}.{self.name}"


def skip_params(text):
    """Skip a balanced generic parameter list, including Fn bounds and ->."""
    text = text.lstrip()
    if not text.startswith("<"):
        return text
    depth = 0
    for i, ch in enumerate(text):
        if ch == "<":
            depth += 1
        elif ch == ">" and text[i - 1] != "-":
            depth -= 1
            if not depth:
                return text[i + 1:].lstrip()
    raise ValueError(f"Unbalanced generics {text[:100]!r}")


def takes_self(signature):
    params = skip_params(signature)
    if not params.startswith("("):
        raise ValueError(f"Unrecognized signature {signature[:100]!r}")
    return bool(re.match(r"\(\s*(?:&\s*(?:'\w+\s+)?)?(?:mut\s+)?self\b", params))


def blocks(source):
    private = set(PRIVATE.findall(source))
    for header in HEADER.finditer(source):
        trait = header[0].startswith("pub ")
        if trait:
            owner = header[0].split("trait ", 1)[1].split("<")[0].split(":")[0].split()[0]
            specialization = None
        else:
            target = " ".join(skip_params(header[0][4:-1]).split()).split(" where ", 1)[0]
            match = re.fullmatch(r"(?:dyn )?(?:crate::)?(\w+)(?:<([^<>]+)>)?", target)
            if not match:
                # Methods are counted on their trait, not once per impl.
                continue
            owner, specialization = match.groups()
        if owner in private or hidden(source, header.start()):
            continue
        end = END.search(source, header.end())
        if end is None:
            raise ValueError(f"Unterminated block for {owner}")
        yield owner, trait, specialization, header.end(), end.start()


def exports(source):
    """Resolve names by source crate before matching any implementation."""
    for decl in DECL.finditer(source):
        yield "gpui", decl[1], decl[1], hidden(source, decl.start())
    for root, name, alias, internal in reexports(source):
        if not name[0].isupper() or name.isupper() or root == "gpui_macros":
            continue
        provider = root if root in SOURCES or root in {"accesskit", "anyhow", "lyon_path"} else "gpui"
        yield provider, name, alias, internal


def reexports(source):
    for use in USE.finditer(source):
        prefix, brace, tail = use[1].partition("{")
        if brace and ("{" in tail or not tail.endswith("}")):
            raise ValueError(f"Review nested re-export {use[1]}")
        parts = tail[:-1].split(",") if brace else [use[1]]
        for part in parts:
            if not part.strip():
                continue
            path = prefix + part.strip() if brace else part
            original, _, alias = path.partition(" as ")
            root, name = original.split("::")[0], original.split("::")[-1]
            yield root, name, alias or name, hidden(source, use.start())


def public_modules(files, source, prefix=""):
    """Follow public out-of-line modules, including profiler's nested modules."""
    if not prefix:
        # These names are re-exported modules of private implementation
        # modules. The inspection protocol is written inline.
        for root, name, alias, internal in reexports(source):
            if internal:
                continue
            if root == "platform" and name in {"popup", "layer_shell"}:
                yield alias, files[f"gpui/src/platform/{name}.rs"]
            if root == "inspector" and name == "inspector_reflection":
                src = files["gpui/src/inspector.rs"]
                start = src.index("pub mod inspector_reflection {")
                end = END.search(src, start)
                yield alias, "\n".join(line[4:] for line in src[start:end.start()].splitlines()[1:])
    for module in MODULE.finditer(source):
        if hidden(source, module.start()):
            continue
        name = prefix + module[1]
        path = "gpui/src/" + name.replace(".", "/")
        child = files.get(path + ".rs", files.get(path + "/mod.rs"))
        if child is None:
            raise ValueError(f"Missing public module {name}")
        yield name, child
        yield from public_modules(files, child, name + ".")


def sections(files):
    # The remaining public inherent impls at the pin are inside a feature
    # module or cfg_select! branch. Only admit the named owners there.
    nested = {
        "gpui/src/action.rs": (4, {"Unbind"}),
        "gpui/src/color.rs": (4, {"Hsla"}),
        "gpui/src/geometry.rs": (4, {"Percentage"}),
        "gpui/src/inspector.rs": (4, {"Inspector", "InspectorRenderer", "InspectorElementPath", "FunctionReflection"}),
        "gpui/src/platform.rs": (8, {"GraphicalEnvironment"}),
    }
    for path, source in files.items():
        provider = path.split("/")[0]
        yield provider, source, None
        if path in nested:
            indent, owners = nested[path]
            lines = source.splitlines()
            yield provider, "\n".join(
                line[indent:] if line.startswith(" " * indent) else "" for line in lines
            ), owners


class Catalog:
    def __init__(self, files):
        self.table = {}
        self.traits = set()
        self.specializations = defaultdict(set)
        self.hidden = set()
        self.hidden_methods = set()
        self.foreign = set()
        self.aliases = {}
        self.declared = set()
        # Keep distinct owners in different crates separate, even when an
        # external dependency exports a homonym (e.g. accesskit::Action).
        visible = defaultdict(set)
        for crate, src, public, internal in exports(files[FACADE]):
            if internal:
                self.hidden.add(public)
            elif crate not in SOURCES:
                self.foreign.add(public)
            else:
                visible[crate, src].add(public)
        # A handful of owners are public only beneath a named module, such
        # as prelude::FluentBuilder. Group repeated root re-exports just once.
        root_names = self.hidden.union(self.foreign, *visible.values())
        for module, source in public_modules(files, files[FACADE]):
            for crate, src, public, internal in exports(source):
                if public == "_" or public in root_names:
                    continue
                name = module + "." + public
                if internal:
                    self.hidden.add(name)
                elif crate not in SOURCES:
                    self.foreign.add(name)
                else:
                    visible[crate, src].add(name)
        self.owners = {}
        for key, names in visible.items():
            name = key[1] if key[1] in names else min(names)
            if name in self.owners.values():
                raise ValueError(f"Ambiguous facade name {name}")
            self.owners[key] = name
            for alias in names - {name}:
                self.aliases[alias] = name
        for crate, source, allowed in sections(files):
            for decl in DECL.finditer(source):
                if allowed and decl[1] not in allowed:
                    continue
                name = self.owners.get((crate, decl[1]))
                if not name:
                    continue
                if hidden(source, decl.start()):
                    self.hidden.add(name)
                else:
                    self.declared.add(name)
        self.hidden -= self.declared
        for crate, source, allowed in sections(files):
            self.add_source(crate, source, allowed)
        if not self.table:
            raise ValueError("Missing public owners")

    def add_source(self, crate, source, allowed):
        for src, trait, specialization, start, end in blocks(source):
            if allowed and src not in allowed:
                continue
            owner = self.owners.get((crate, src))
            if not owner or owner in self.hidden:
                continue
            if trait:
                self.traits.add(owner)
            for fn in METHOD.finditer(source, start, end):
                if not trait and not fn["public"]:
                    continue
                if hidden(source, fn.start()):
                    self.hidden_methods.add(owner + "." + fn["name"])
                    continue
                method = Method(owner, fn["name"], takes_self(source[fn.end():end]))
                # Mutually exclusive cfg branches can declare the same API.
                if self.table.setdefault(method.label, method) != method:
                    raise ValueError(f"Conflicting receivers for {method.label}")
                if specialization:
                    self.specializations[method.label].add(specialization)

    def report(self, fields, conditional, facade=None):
        counts = Counter(m.owner for m in self.table.values())
        owners = set(counts)
        nonhidden = set(self.owners.values()) - self.hidden
        module_pairs = sum(count for name, count in counts.items() if "." in name)
        lines = [
            "# Public method coverage",
            "",
            "<!-- Generated by tools/methods/check.py --write. -->",
            "",
            f"Source [zed-industries/gpui {PIN[:8]}](https://github.com/zed-industries/gpui/tree/{PIN}).",
            "",
            f"The fixture checks {len(self.table):,} distinct owner and method pairs on "
            f"{len(owners)} public owners, including {len(owners & self.traits)} named traits. "
            f"{len(self.table) - module_pairs:,} pairs are available from the root and "
            f"{module_pairs:,} more are reached through public modules. "
            f"{fields} pairs use typed fields or callback pointers and {conditional} use "
            "target-specific clipboard functions. The remaining pairs require public Zig functions.",
            "",
            "Every detected method has a fixture entry. Counts combine cfg variants and "
            "generic specializations. The check is limited to directly written methods. "
            "See [scope and limitations](README.md) before interpreting the totals.",
        ]

        def section(title, entries):
            items = sorted(entries)
            lines.extend(["", f"## {title} ({len(items)})", ""])
            # Keep each label intact when wrapping the list.
            row = ""
            for entry in items:
                item = f"`{entry}`"
                if row and len(row) + len(item) > 96:
                    lines.append(row + ",")
                    row = ""
                row += (", " if row else "") + item
            lines.append(row or "None.")

        if facade:
            lines.extend(facade.summary())
        for crate in SOURCES:
            section(f"Checked owners in {crate}", [
                f"{public} ({counts[public]})" for (provider, _), public in self.owners.items()
                if provider == crate and public in owners
            ])
        classified = set(facade.classified) if facade else set()
        section("Declared public owners without a detected direct method",
                (self.declared & nonhidden) - owners - classified)
        section("Other public names without a resolved owner or direct method",
                nonhidden - self.declared - owners - classified)
        section("Aliases grouped with another owner",
                [f"{alias} → {target}" for alias, target in self.aliases.items()])
        section("External dependency types outside the pinned source", self.foreign)
        section("Hidden owners excluded", self.hidden)
        section("Hidden or test-only methods on otherwise public owners excluded", self.hidden_methods - self.table.keys())
        return "\n".join(lines) + "\n"
