"""Source inventory regressions that need no upstream checkout."""
import unittest

from catalog import Catalog, FACADE, public_modules
from facade import derive_source, exposed_values, flag_values, rust_constant


class FacadeTest(unittest.TestCase):
    def test_constants_preserve_type_and_value(self):
        self.assertEqual(rust_constant("u8", "4"), "@as(u8, 4)")
        self.assertEqual(rust_constant("f32", "2."), "@as(f32, 2)")
        self.assertEqual(rust_constant("Duration", "Duration::from_nanos(8_333_333)"),
                         "std.Io.Duration.fromNanoseconds(8_333_333)")
        self.assertEqual(rust_constant("[u64; 3]", "[7, 11, 21]"), "[3]u64{ 7, 11, 21 }")
        self.assertEqual(rust_constant("&str", '"a \\\n    b"'), '"a b"')
        self.assertEqual(rust_constant("Size<Pixels>", "size(px(300.), px(250.))"),
                         "g.Size(g.Pixels).init(g.px(300), g.px(250))")

    def test_unknown_constant_forms_require_review(self):
        for ty, expression in (("u32", "WIDTH * 2"), ("Duration", "Duration::ZERO"),
                               ("[u64; 1]", "[7, 11]")):
            with self.assertRaisesRegex(ValueError, "Review Rust constant"):
                rust_constant(ty, expression)

    def test_bitflags_follow_both_wire_and_declaration_order(self):
        source = """
bitflags::bitflags! {
    pub struct Changes: u8 {
        const BOUNDS = 1;
        const REFRESH_INTERVAL = 1 << 1;
    }
}
"""
        self.assertEqual(flag_values(source, "Changes"), ("u8", ["BOUNDS", "REFRESH_INTERVAL"]))
        with self.assertRaisesRegex(ValueError, "Review wire order"):
            flag_values(source.replace("1 << 1", "1 << 2"), "Changes")
        with self.assertRaisesRegex(ValueError, "Unsupported flag"):
            flag_values(source.replace("1 << 1", "OTHER"), "Changes")

    def test_derives_apply_to_their_own_declaration(self):
        source = """
#[derive(
    Debug, Refineable,
)]
#[refineable(Debug)]
#[repr(C)]
pub struct Size<T> { width: T, height: T }
#[derive(Debug)]
pub struct Other;
"""
        self.assertTrue(derive_source(source, "Size", "Refineable"))
        self.assertFalse(derive_source(source, "Other", "Refineable"))
        self.assertFalse(derive_source(source, "Size", "EnumIter"))

    def test_inline_inspection_and_reexported_platform_modules(self):
        files = {
            FACADE: """
pub use inspector::inspector_reflection;
pub use platform::popup;
""",
            "gpui/src/inspector.rs": """
pub mod inspector_reflection {
    pub struct FunctionReflection<T>(T);
    impl<T> FunctionReflection<T> {
        pub fn invoke(&self, t: T) -> T { t }
    }
}
""",
            "gpui/src/platform/popup.rs": "pub struct PopupOptions;",
        }
        modules = dict(public_modules(files, files[FACADE]))
        self.assertEqual(set(modules), {"inspector_reflection", "popup"})
        inventory = Catalog(files)
        self.assertIn("inspector_reflection.FunctionReflection.invoke", inventory.table)
        self.assertIn("popup.PopupOptions", inventory.declared)

    def test_missing_module_providers_fail_closed(self):
        with self.assertRaisesRegex(ValueError, "Missing module exports"):
            exposed_values("pub use util::hash;")

    def test_explicit_values_exclude_types_modules_hidden_and_macro_names(self):
        source = """
pub use platform::{layer_shell, popup, DEFAULT_WINDOW_SIZE};
pub use profiler::{hang, journal, record_frame_event};
pub use inspector::inspector_reflection;
pub use styled::styled_reflection;
pub use gpui_macros::{Action, bench, register_action};
pub use app::{App, Context, bench_platform};
#[doc(hidden)]
pub use util::helper;
"""
        self.assertEqual(exposed_values(source),
                         {"DEFAULT_WINDOW_SIZE", "record_frame_event", "bench_platform"})


if __name__ == "__main__":
    unittest.main()
