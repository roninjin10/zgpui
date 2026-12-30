"""Small parser and migration regressions. No GPUI checkout required."""
import unittest

import check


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
        members = [(m.label, m.instance) for m in check.methods(source)]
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
        self.assertEqual([m.label for m in check.methods(source)],
                         ["App.debug", "App.debug", "AppContext.new"])
        with self.assertRaisesRegex(ValueError, "Conflicting receivers"):
            check.inventory([source, "impl App {\n    pub fn debug() {}\n}\n"])

    def test_same_spelling_can_require_different_routes(self):
        def line(owner, name, instance=True):
            return check.check_line(check.Method(owner, name, instance))

        self.assertIn('g.Element(g.Window, Div), Div, "id"', line("Element", "id"))
        self.assertIn('g.InteractiveElement(g.Window, Div), Div, "id"',
                      line("InteractiveElement", "id"))
        self.assertIn('"init"', line("VisualTestAppContext", "new", False))
        self.assertIn('"new"', line("AppContext", "new"))
        self.assertIn('P.field(g.KeyBinding, "context_predicate"',
                      line("KeyBinding", "predicate"))
        self.assertIn('P.clipboard("primary"', line("App", "read_from_primary"))

    def test_missing_owners_fail_closed(self):
        with self.assertRaisesRegex(ValueError, "Missing public owners"):
            check.inventory([])


if __name__ == "__main__":
    unittest.main()
