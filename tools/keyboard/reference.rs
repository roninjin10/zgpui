//! Test-only harness for zed-industries/gpui 5a09cf57d011. Run check.py.
//! The script supplies host.rs and keyboard.rs from the pinned revision.
#![allow(dead_code)]
mod host;
pub use host::*;

pub struct App;
impl App {
    pub fn platform_info(&self) -> PlatformInfo {
        unreachable!()
    }
}
pub trait PlatformKeyboardMapper {
    fn map_key_equivalent(&self, k: Keystroke, enabled: bool) -> KeybindingKeystroke;
}

mod keyboard;
pub use keyboard::*;
fn mix(h: &mut u64, b: u8) {
    *h = (*h ^ (b as u64)).wrapping_mul(1099511628211);
}
fn add(h: &mut u64, s: &str) {
    for b in s.bytes() {
        mix(h, b);
    }
    mix(h, 0xff);
}
fn main() {
    let mut h = 14695981039346656037;
    for c in (0..=0x10ffff).filter_map(char::from_u32) {
        mix(&mut h, c.is_alphanumeric() as u8);
        mix(&mut h, c.is_whitespace() as u8);
        add(&mut h, &c.to_uppercase().collect::<String>());
    }
    println!("scalar {:x}", h);
    let mut h = 14695981039346656037;
    let mut count = 0;
    for os in [
        OperatingSystem::Mac,
        OperatingSystem::Windows,
        OperatingSystem::Linux,
        OperatingSystem::FreeBsd,
        OperatingSystem::Illumos,
        OperatingSystem::Ios,
        OperatingSystem::Android,
        OperatingSystem::Unknown,
    ] {
        for prefix in [
            "",
            "CTRL-",
            "cmd-alt-",
            "sHIft-",
            "fn-win-",
            "ctrl-alt-",
            "secondary-",
            "alt-super-shift-",
            "meta-",
            "ctrl-ctrl-",
        ] {
            for label in [
                "a",
                "A",
                "a-",
                "-",
                "--",
                "x->ß",
                "A->A",
                "s->",
                "space",
                "Ë",
                "ß",
                "ω",
                "や",
                "tab",
                "Escape",
                "left",
                "PageUp",
                "f1",
                "f09",
                "f35",
                "f36",
                "fn",
                "cmd",
                "ctrl",
                "alt",
                "shift",
                "shift-alt",
                "ctrl-cmd-shift",
                "x-y",
                "2->@",
                "",
            ] {
                count += 1;
                let source = format!("{}{}", prefix, label);
                if let Ok(k) = Keystroke::parse_with_os(&source, os) {
                    add(&mut h, &k.unparse(os));
                    add(&mut h, &k.display(os).to_string());
                    mix(&mut h, k.is_ime_in_progress() as u8);
                    mix(&mut h, k.is_modifier_key() as u8);
                    add(&mut h, &k.with_simulated_ime().key_char.unwrap_or_default());
                } else {
                    mix(&mut h, 0xfe)
                }
            }
        }
    }
    println!("keys {:x} count {count}", h);
}
