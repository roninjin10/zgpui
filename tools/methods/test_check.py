"""Small parser and migration regressions. No GPUI checkout required."""
import unittest

import check
from catalog import Catalog, FACADE, Method


class MethodTest(unittest.TestCase):
    def test_public_api_only(self):
        source = """
impl<'a, T: 'static> Context<'a, T> {
    /// fn doc_example(&self)
    pub async fn spawn<F: FnOnce(u8) -> Vec<u8>>(
        &'a mut self, op: F,
    ) {}
    pub const fn empty() -> Self { todo!() }
    pub fn r#type(mut self) {}
    fn hidden(&self) {}
    pub(crate) fn internal(&self) {}
}
impl<T: Render> Entity<T> {
    pub fn cached(self: Arc<Self>) {}
}
impl Element for Div {
    fn id(&self) {}
}
pub trait Element: Sized {
    fn id(&self) -> Option<ElementId>;
    fn into_any(self) {
        fn nested() {}
    }
}
mod tests {
    impl Window {
        pub fn test_only(&self) {}
    }
}
"""
        catalog = Catalog({FACADE: "pub use app::{Context, Entity};\n" + source})
        members = [(m.label, m.instance) for m in catalog.table.values()]
        self.assertEqual(members, [
            ("Context.spawn", True),
            ("Context.empty", False),
            ("Context.type", True),
            ("Entity.cached", True),
            ("Element.id", True),
            ("Element.into_any", True),
        ])

    def test_empty_trait_and_later_impl_do_not_swallow_other_owners(self):
        source = """
pub trait Action {}
impl App {
    #[cfg(test)]
    pub fn debug(&self) {}
}
impl App {
    #[cfg(not(test))]
    pub fn debug(&self) {}
}
pub trait AppContext {
    fn new<T>(&mut self, callback: impl FnOnce() -> T) -> Entity<T>;
}
"""
        source = "pub use app::App;\n" + source
        catalog = Catalog({FACADE: source})
        self.assertEqual(list(catalog.table), ["App.debug", "AppContext.new"])
        with self.assertRaisesRegex(ValueError, "Conflicting receivers"):
            Catalog({FACADE: source + "impl App {\n    pub fn debug() {}\n}\n"})

    def test_same_spelling_can_require_different_routes(self):
        def line(owner, name, instance=True):
            return check.check_line(Method(owner, name, instance))

        self.assertIn('g.Element(g.Window, Div), Div, "id"', line("Element", "id"))
        self.assertIn('g.InteractiveElement(g.Window, Div), Div, "id"',
                      line("InteractiveElement", "id"))
        self.assertIn('"init"', line("VisualTestAppContext", "new", False))
        self.assertIn('"new"', line("AppContext", "new"))
        self.assertIn('P.field(g.KeyBinding, "context_predicate"',
                      line("KeyBinding", "predicate"))
        self.assertIn('P.clipboard("primary"', line("App", "read_from_primary"))

    def test_direct_exports_hide_local_homonyms_and_internal_methods(self):
        catalog = Catalog({
            FACADE: """
pub use scene::{Scene, Other};
#[doc(hidden)]
pub use internal::Helper;
pub use accesskit::Action as AccessibleAction;
pub use context::WindowContext;
pub use context::WindowContext as VisualContext;
pub trait Action {
    fn name(&self) -> &str;
}
impl dyn Action {
    pub fn clone_box(&self) {}
}
""",
            "gpui/src/scene.rs": """
pub struct Scene;
impl crate::Scene {
    #[doc(hidden)]
    pub fn hidden(&self) {}
    #[cfg(test)]
    pub fn test_only(&self) {}
    #[cfg(all(feature = "profiler", test))]
    pub fn test_profiler(&self) {}
    #[cfg(all(not(target_family = "wasm"), any(test, feature = "test-support")))]
    pub fn simulate(&self) {}
}
pub trait WindowContext {
    fn read(&self);
}
pub struct Helper;
impl Helper {
    pub fn hidden() {}
}
pub struct NotReexported;
impl NotReexported {
    pub fn private() {}
}
""",
            "gpui/src/other.rs": """
struct Scene;
impl Scene {
    pub fn unrelated(&self) {}
}
""",
        })
        self.assertEqual(set(catalog.table), {
            "Scene.simulate", "Action.name", "Action.clone_box", "WindowContext.read",
        })
        self.assertEqual(catalog.foreign, {"AccessibleAction"})
        self.assertEqual(catalog.aliases, {"VisualContext": "WindowContext"})
        self.assertEqual(catalog.hidden, {"Helper"})
        self.assertEqual(catalog.hidden_methods, {"Scene.hidden", "Scene.test_only", "Scene.test_profiler"})
        self.assertIn("`Other`", catalog.report(0, 0))

    def test_specialized_geometry_requires_each_receiver(self):
        catalog = Catalog({FACADE: """
pub use geometry::{Bounds, Edges};
impl<T>
    Bounds<T>
where
    T: Clone,
{
    pub fn center(&self) {}
}
impl Edges<AbsoluteLength> {
    pub fn to_pixels(&self) {}
}
impl Edges<DefiniteLength> {
    pub fn to_pixels(&self) {}
}
"""})
        self.assertEqual(set(catalog.table), {"Bounds.center", "Edges.to_pixels"})
        checks = check.checks_for(catalog, catalog.table["Edges.to_pixels"])
        self.assertEqual(len(checks), 2)
        self.assertIn("P.method(g.Edges(g.AbsoluteLength)", checks[0])
        self.assertIn("P.method(g.Edges(g.DefiniteLength)", checks[1])

    def test_only_named_owners_in_nested_feature_module(self):
        catalog = Catalog({
            FACADE: "pub use color::{Hsla, Color};",
            "gpui/src/color.rs": """
mod properties {
    impl Hsla {
        pub fn opaque_strategy() {}
    }
    impl Color {
        pub fn private_fixture() {}
    }
}
""",
        })
        self.assertEqual(list(catalog.table), ["Hsla.opaque_strategy"])
        self.assertFalse(catalog.table["Hsla.opaque_strategy"].instance)

    def test_owners_resolve_by_source_crate(self):
        catalog = Catalog({
            FACADE: "pub use gpui_scheduler::Task;",
            "gpui_scheduler/src/task.rs": """
pub struct Task<T>(T);
impl<T> Task<T> {
    pub fn fallible(self) {}
}
""",
            "gpui/src/mock.rs": """
pub struct Task;
impl Task {
    pub fn foreign() {}
}
""",
        })
        self.assertEqual(list(catalog.table), ["Task.fallible"])
        with self.assertRaisesRegex(ValueError, "Stale owner mappings"):
            check.generate(catalog)

    def test_qualified_module_methods_and_prelude_reexports(self):
        files = {
            FACADE: """
pub use util::AppContext;
pub mod prelude;
pub mod profiler;
#[doc(hidden)]
pub mod private;
""",
            "gpui/src/prelude.rs": """
pub use crate::{AppContext as _, util::FluentBuilder};
""",
            "gpui/src/util.rs": """
pub trait AppContext {
    fn read(&self);
}
pub trait FluentBuilder {
    fn apply(self);
}
""",
            "gpui/src/profiler.rs": "pub mod journal;",
            "gpui/src/profiler/journal.rs": """
pub struct Snapshot;
impl Snapshot {
    pub fn duration(&self) {}
}
""",
        }
        catalog = Catalog(files)
        self.assertEqual(set(catalog.table), {
            "AppContext.read", "prelude.FluentBuilder.apply", "profiler.journal.Snapshot.duration",
        })
        self.assertIn("2 more are reached through public modules", catalog.report(0, 0))
        del files["gpui/src/profiler/journal.rs"]
        with self.assertRaisesRegex(ValueError, "Missing public module profiler.journal"):
            Catalog(files)

    def test_missing_owners_fail_closed(self):
        with self.assertRaisesRegex(ValueError, "Missing public owners"):
            Catalog({FACADE: ""})


if __name__ == "__main__":
    unittest.main()
