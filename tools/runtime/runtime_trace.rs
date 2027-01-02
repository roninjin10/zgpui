//! Reference-only public client for GPUI e7aeb804605e.
//! The Zig library and its applications never link this executable.
use gpui::{AppContext as _, EventEmitter, TestAppContext, Window, point, px, size};

struct Counter(u32);
impl EventEmitter<u32> for Counter {}

fn snapshot(w: &Window) {
    let size = w.viewport_size();
    let pos = w.mouse_position();
    println!(
        "window {} {} {} {} {} {} {}",
        f32::from(size.width),
        f32::from(size.height),
        w.scale_factor(),
        f32::from(pos.x),
        f32::from(pos.y),
        u8::from(w.last_input_was_keyboard()),
        u8::from(w.is_window_hovered()),
    );
}

#[allow(deprecated)]
fn images() {
    use gpui::{ImageFrame, RenderImage};
    use image::{Delay, Frame, RgbaImage};
    use std::time::Duration;

    fn record(label: &str, image: RenderImage) {
        for index in 0..=image.frame_count() {
            let size = image.size(index);
            let pixel = image
                .as_bytes(index)
                .map_or(0, |data| u32::from_be_bytes(data.try_into().unwrap()));
            let ns = image.frame_duration(index).as_nanos();
            let (n, d) = image.delay(index).numer_denom_ms();
            println!(
                "image {label} {index} {} {} {pixel} {ns} {n} {d}",
                size.width.0, size.height.0
            );
        }
    }

    let buffer = || RgbaImage::from_raw(1, 1, vec![255, 32, 0, 128, 99]).unwrap();
    record("still", RenderImage::from_rgba(buffer()).unwrap());
    record(
        "legacy",
        RenderImage::new(vec![
            Frame::new(RgbaImage::new(0, 1)),
            Frame::from_parts(buffer(), 0, 0, Delay::from_numer_denom_ms(17, 1)),
            Frame::new(RgbaImage::new(1, 0)),
        ]),
    );
    // Only the first of two declared red pixels is present. The blue
    // frame that follows must survive with its own delay.
    use gpui::{DefaultImageDecoder, ImageDecoder};
    let gif = b"GIF89a\x01\0\x01\0\x80\0\0\xff\0\0\0\0\xff\
        \x2c\0\0\0\0\x02\0\x01\0\0\x02\x02\x44\x01\0\
        \x21\xf9\x04\0\x0d\0\0\0\
        \x2c\0\0\0\0\x01\0\x01\0\0\x02\x02\x4c\x01\0\
        \x2c\0\0\0\0\x01\0\x01\0\0\x02\x02\x54\x01\0\
        \x2c\0\0\0\0\x01\0\x01\0\x80\x00\xff\x00\xff\xff\xff\x02\x02\x44\x01\0\
        \x2c\0\0\0\0\x01\0\x01\0\0\x02\x02\x4c\x01\0\x3b";
    let recovered = DefaultImageDecoder
        .decode(gif, None, Default::default())
        .unwrap()
        .unwrap();
    record("gif", recovered);
    for (kind, attributes, mime) in [(2, 1, "image/x-targa"), (3, 8, "image/x-tga")] {
        let mut data = vec![0, 0, kind, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 16, attributes];
        for x in 0..256u16 {
            let sample = if kind == 2 {
                (x & 31) | ((31 - (x & 31)) << 5) | ((x & 31) << 10) | ((x & 1) << 15)
            } else {
                (255 - x) | (x << 8)
            };
            data.extend(sample.to_le_bytes());
        }
        let format = gpui::ImageFormat::from_mime_type(mime).unwrap();
        let image = DefaultImageDecoder
            .decode(&data, Some(&format), Default::default())
            .unwrap()
            .unwrap();
        for (x, pixel) in image.as_bytes(0).unwrap().chunks_exact(4).enumerate() {
            let value = u32::from_be_bytes(pixel.try_into().unwrap());
            println!("tga {kind} {x} {value}");
        }
    }
    // A 256 x 2 icon. The same alpha ramp appears on both rows.
    // Only the lower row is transparent in the bottom-up AND mask.
    let mut ico = vec![0u8; 62 + 2048 + 64];
    ico[2] = 1;
    ico[4] = 1;
    ico[7] = 2;
    ico[10] = 1;
    ico[12] = 32;
    ico[14..18].copy_from_slice(&2152u32.to_le_bytes());
    ico[18] = 22;
    ico[22] = 40;
    ico[27] = 1;
    ico[30] = 4;
    ico[34] = 1;
    ico[36] = 32;
    for (i, pixel) in ico[62..2110].chunks_exact_mut(4).enumerate() {
        pixel.copy_from_slice(&[1, 2, 3, i as u8]);
    }
    ico[2110..2142].fill(255);
    let icon = DefaultImageDecoder
        .decode(&ico, None, Default::default())
        .unwrap()
        .unwrap();
    for (i, pixel) in icon.as_bytes(0).unwrap().chunks_exact(4).enumerate() {
        let value = u32::from_be_bytes(pixel.try_into().unwrap());
        println!("ico {i} {value}");
    }
    let rasters: &[&[u8]] = &[
        b"P1\n# comment\r2 1\n01",
        b"P2\n2 1\n255\n35\x0b10",
        b"P3\n2 1\n255\n35 32 10 1 2 3",
        b"P4\n2 1\n\x40",
        b"P5\n2 1\n255\n#\n",
        b"P6\n2 1\n255\n# \n\x01\x02\x03",
        b"P1\n2 1\n0#bad\n1",
        b"P2\n1 1\n255\n4x",
        b"P3\n1 1\n255\n3 4 5.5",
    ];
    for (index, bytes) in rasters.iter().enumerate() {
        match DefaultImageDecoder.decode(bytes, None, Default::default()) {
            Ok(Some(image)) => {
                let pixels = u64::from_be_bytes(image.as_bytes(0).unwrap().try_into().unwrap());
                println!("pnm {index} {pixels}");
            }
            Ok(None) => panic!("unrecognized PNM"),
            Err(_) => println!("pnm {index} invalid"),
        }
    }
    for max in [1u32, 14, 28, 127, 255, 256, 352, 386, 1023, 65535] {
        let mut data = format!(
            "P7\nWIDTH 34\nHEIGHT 1\nDEPTH 1\nMAXVAL {max}\nTUPLTYPE GRAYSCALE\nENDHDR\n"
        )
        .into_bytes();
        for x in 0..34 {
            let sample = (x * max / 32).min(65535) as u16;
            if max <= 255 {
                data.push(sample.min(255) as u8);
            } else {
                data.extend(sample.to_be_bytes());
            }
        }
        let image = DefaultImageDecoder
            .decode(&data, None, Default::default())
            .unwrap()
            .unwrap();
        for (x, pixel) in image.as_bytes(0).unwrap().chunks_exact(4).enumerate() {
            let value = u32::from_be_bytes(pixel.try_into().unwrap());
            println!("pam {max} {x} {value}");
        }
    }
    let frames = (0..256u64).map(|i| {
        let alpha = i as u8;
        let pixels = RgbaImage::from_raw(1, 1, vec![alpha, 47, 255 - alpha, alpha]).unwrap();
        let duration = Duration::from_nanos(i * i * i * 245_123_457 + 1);
        ImageFrame::from_rgba(pixels, duration).unwrap()
    });
    record("animation", RenderImage::from_frames(frames));
}

fn main() {
    images();
    shortcuts();
    let mut cx = TestAppContext::single();
    {
        let counter = cx.new(|_| Counter(0));
        let events = cx.update(|app| {
            app.observe(&counter, |value, app| {
                println!("notify {}", value.read(app).0);
            })
            .detach();
            app.observe_release(&counter, |value, _| println!("release {}", value.0))
                .detach();
            app.subscribe(&counter, |value, number: &u32, app| {
                println!("event {number} {}", value.read(app).0);
            })
        });
        let batch = |n: u32| {
            cx.update(|app| {
                println!("begin {n}");
                for _ in 0..n {
                    counter.update(app, |value, ctx| {
                        value.0 += 1;
                        ctx.notify();
                        ctx.emit(value.0);
                        ctx.notify();
                    });
                }
                app.defer(|_| println!("deferred"));
                println!("end {}", counter.read(app).0);
            });
        };
        for i in 0..128 {
            batch((i * 17 + 13) % 9);
        }
        drop(events);
        batch(2);
    }
    cx.update(|_| ());
    accessibility(&mut cx);
    scrolling(&mut cx);
    clipped_button(&mut cx);
    let mut visual = cx.add_empty_window();
    let _listener = cx.update(|app| {
        app.observe_keystrokes(|event, _, _| {
            let stroke = &event.keystroke;
            println!("key {}", stroke.key_char.as_deref().unwrap_or(&stroke.key));
        })
    });
    for i in 0..12 {
        let n = i as f32;
        visual.simulate_resize(size(px(300.0 + 31.0 * n), px(240.0 + 17.0 * n)));
        visual.simulate_scale_factor_change(if i % 2 == 0 { 1.0 } else { 2.0 });
        visual.simulate_mouse_move(point(px(n + 10.0), px(n + 15.0)), None, Default::default());
        visual.update(|w, _| snapshot(w));
        visual.simulate_input("A -é界🌍");
        visual.simulate_keystrokes("  left\t  right   shift-tab  ");
        visual.update(|w, _| snapshot(w));
        visual.simulate_click(point(px(13.0), px(27.0)), Default::default());
        cx.run_until_parked_with_frame();
        visual.update(|w, _| snapshot(w));
    }
    println!("close {}", u8::from(visual.simulate_close()));
    cx.run_until_parked();
}

gpui::actions!(trace, [Alpha, Beta, Gamma]);

fn shortcuts() {
    use gpui::{
        AsKeystroke, KeyBinding, KeyBindingMetaIndex, KeyContext, KeySequencePrecedence, Keymap,
        Keystroke, NoAction, Unbind,
    };
    const CHORDS: [&str; 7] = [
        "ctrl-k",
        "ctrl-k ctrl-c",
        "ctrl-k ctrl-x",
        "ctrl-k ctrl-c x",
        "x",
        "x x",
        "shift-tab",
    ];
    const PREDICATES: [Option<&str>; 9] = [
        None,
        Some("Workspace"),
        Some("Editor"),
        Some("Pane > Editor"),
        Some("Editor && mode == full"),
        Some("!Terminal"),
        Some("mode != mini"),
        Some("Workspace > Pane > Editor"),
        Some("Pane || Terminal"),
    ];
    const COMPOSED: [&str; 7] = [
        "alt-s", "ß", "alt-s a", "ß a", "ß a b", "ctrl-alt-q x", "@ x",
    ];
    const COMPOSED_PREDICATES: [Option<&str>; 9] = [
        None,
        Some("Workspace"),
        Some("Editor"),
        Some("Pane>!Modal"),
        Some("Editor && mode == full"),
        Some("!Modal"),
        Some("mode != mini"),
        Some("Pane>mode!=mini"),
        Some("Pane>(Pane>Editor)"),
    ];
    let summarize = |b: &KeyBinding| {
        let name = b.action().name().split("::").last().unwrap();
        let mut label = format!("{}{}:", &name[..1], b.meta().map_or(9, |m| m.0));
        for (i, stroke) in b.keystrokes().iter().enumerate() {
            if i != 0 {
                label.push(' ');
            }
            let key = stroke.as_keystroke();
            if key.modifiers.control {
                label.push_str("ctrl-");
            }
            if key.modifiers.alt {
                label.push_str("alt-");
            }
            if key.modifiers.shift {
                label.push_str("shift-");
            }
            label.push_str(&key.key);
        }
        label.push(';');
        label
    };
    for (index, mask) in ["k ß", "k alt-s"].into_iter().enumerate() {
        let mut map = Keymap::new(vec![
            KeyBinding::new("k alt-s->ß x", Alpha, None),
            KeyBinding::new("k alt-s", Beta, None),
            KeyBinding::new(mask, NoAction, None),
        ]);
        let typed = ["k", "alt-s->ß"].map(|s| Keystroke::parse(s).unwrap());
        for (label, policy) in [
            ("deeper_or_later", KeySequencePrecedence::DeeperOrLater),
            ("deepest_then_latest", KeySequencePrecedence::DeepestThenLatest),
        ] {
            map.set_key_sequence_precedence(policy);
            let visible = map.bindings_for_action_in_context(&Alpha, &[]).count();
            for n in 0..=typed.len() {
                let next = map.possible_next_bindings_for_input(&typed[..n], &[]);
                let candidates: String = next.iter().map(summarize).collect();
                println!("suffix {label} {index} {n} {visible} [{candidates}]");
            }
        }
    }
    let mut state = 0x76543210_u32;
    let mut choose = |count: usize| {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        (state >> 8) as usize % count
    };
    for case in 0..64 {
        let base = case < 32;
        let pool = if base { CHORDS } else { COMPOSED };
        let conditions = if base { PREDICATES } else { COMPOSED_PREDICATES };
        let extras: &[&str] = if base {
            &["", "ctrl-k x", "tab"]
        } else {
            &["", "@", "alt-s->ß", "alt-s->ß a", "alt-s->ß a b", "ctrl-alt-q->@", "ctrl-alt-q->@ x"]
        };
        let contexts = if base {
            ["Workspace", "Pane", "Editor mode=full", "Terminal", "Editor mode=mini"]
        } else {
            ["Workspace mode=mini", "Pane", "Modal", "Pane", "Editor mode=full"]
        }.map(|s| KeyContext::parse(s).unwrap());
        let mut map = Keymap::default();
        for _ in 0..36 {
            let keys = pool[choose(pool.len())];
            let when = conditions[choose(conditions.len())];
            let mut binding = match choose(5) {
                0 => KeyBinding::new(keys, Alpha, when),
                1 => KeyBinding::new(keys, Beta, when),
                2 => KeyBinding::new(keys, Gamma, when),
                3 => KeyBinding::new(keys, NoAction, when),
                _ => KeyBinding::new(keys, Unbind("trace::Alpha".into()), when),
            };
            let source = choose(4);
            if source != 3 {
                binding.set_meta(KeyBindingMetaIndex(source as u32));
            }
            map.add_bindings([binding]);
        }
        for (label, policy) in [
            ("deeper_or_later", KeySequencePrecedence::DeeperOrLater),
            ("deepest_then_latest", KeySequencePrecedence::DeepestThenLatest),
        ] {
            map.set_key_sequence_precedence(policy);
            for depth in 0..=contexts.len() {
                let stack = &contexts[..depth];
                let visible: String = map
                    .bindings_for_action_in_context(&Alpha, stack)
                    .map(summarize)
                    .collect();
                println!("visible {label} {case} {depth} [{visible}]");
                for keys in pool.into_iter().chain(extras.iter().copied()) {
                    let input: Vec<_> = keys
                        .split_whitespace()
                        .map(|s| Keystroke::parse(s).unwrap())
                        .collect();
                    let (matches, pending) = map.bindings_for_input(&input, stack);
                    let next = map.possible_next_bindings_for_input(&input, stack);
                    let matched: String = matches.iter().map(summarize).collect();
                    let candidates: String = next.iter().map(summarize).collect();
                    println!(
                        "shortcut {label} {case} {depth} [{keys}] {} [{matched}] [{candidates}]",
                        u8::from(pending)
                    );
                }
            }
        }
    }
}

struct Controls(u32);

impl gpui::Render for Controls {
    fn render(&mut self, _: &mut Window, cx: &mut gpui::Context<Self>) -> impl gpui::IntoElement {
        use gpui::{AccessibleAction, Role, Toggled, div, prelude::*};
        div()
            .id("panel")
            .role(Role::Application)
            .aria_label("Panel")
            .flex()
            .flex_col()
            .size_full()
            .child(
                div()
                    .id("advance")
                    .role(Role::Button)
                    .aria_label("Advance")
                    .focusable()
                    .tab_stop(true)
                    .w(px(80.))
                    .h(px(30.))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.0 += 1;
                        cx.notify();
                    })),
            )
            .child(
                div()
                    .id("count")
                    .role(Role::SpinButton)
                    .aria_label("Count")
                    .aria_numeric_value(f64::from(self.0))
                    .aria_min_numeric_value(0.)
                    .on_a11y_action(AccessibleAction::Increment, |_, _, _| {})
                    .w(px(120.))
                    .h(px(28.)),
            )
            .child(
                div()
                    .id("odd")
                    .role(Role::Switch)
                    .aria_label("Odd")
                    .aria_toggled(if self.0 % 2 == 1 {
                        Toggled::True
                    } else {
                        Toggled::False
                    })
                    .w(px(62.))
                    .h(px(24.)),
            )
    }
}

fn accessibility(cx: &mut TestAppContext) {
    use gpui::{AccessibleAction, Role, Toggled};
    let (_controls, mut win) = cx.add_window_view(|_, _| Controls(0));
    win.simulate_accessibility_activation();
    let mut original = None;
    for step in 0..8 {
        win.simulate_resize(size(px(320. + step as f32), px(240.)));
        win.simulate_scale_factor_change(if step % 2 == 0 { 1. } else { 2. });
        win.run_until_parked_with_frame();
        if step != 0 {
            win.simulate_click(point(px(17.), px(11.)), Default::default());
            win.run_until_parked_with_frame();
        }
        let ids = win.update(|window, _| {
            let tree = window.last_a11y_tree_update().unwrap();
            let mut ids = Vec::new();
            for (id, node) in &tree.nodes {
                let Some(label) = node.label() else { continue };
                let role = node.role();
                if !matches!(
                    role,
                    Role::Application | Role::Button | Role::SpinButton | Role::Switch
                ) {
                    continue;
                }
                ids.push(*id);
                let rect = node.bounds().unwrap();
                println!(
                    "control {label} {role:?} {} {} {} {} {} {} {} {} {}",
                    rect.x0,
                    rect.y0,
                    rect.x1,
                    rect.y1,
                    u8::from(node.supports_action(AccessibleAction::Click)),
                    u8::from(node.supports_action(AccessibleAction::Focus)),
                    u8::from(node.supports_action(AccessibleAction::Increment)),
                    node.numeric_value().unwrap_or(-1.),
                    node.toggled().map_or(-1, |v| i8::from(v == Toggled::True)),
                );
            }
            ids
        });
        assert_eq!(ids.len(), 4);
        assert_eq!(*original.get_or_insert_with(|| ids.clone()), ids);
    }
    println!("controls close {}", u8::from(win.simulate_close()));
    cx.run_until_parked();
}

struct Scroller {
    handle: gpui::ScrollHandle,
    count: u32,
}

impl gpui::Render for Scroller {
    fn render(&mut self, _: &mut Window, cx: &mut gpui::Context<Self>) -> impl gpui::IntoElement {
        use gpui::{div, prelude::*};
        div()
            .size_full()
            .on_scroll(|_, _, _| println!("scroll parent"))
            .child(
                div()
                    .id("scroll")
                    .size(px(80.))
                    .overflow_y_scroll()
                    .track_scroll(&self.handle)
                    .on_scroll(cx.listener(|this, _, _, cx| {
                        this.count += 1;
                        println!("scroll child {} {}", this.count, f32::from(this.handle.offset().y));
                        if this.count == 2 {
                            cx.stop_propagation();
                        }
                    }))
                    .child(div().w(px(80.)).h(px(200.))),
            )
    }
}

fn scrolling(cx: &mut TestAppContext) {
    let (_scroller, mut win) = cx.add_window_view(|_, _| Scroller {
        handle: gpui::ScrollHandle::new(),
        count: 0,
    });
    win.simulate_resize(size(px(320.), px(240.)));
    win.run_until_parked_with_frame();
    for dy in [-10., -20., -200., -20., 15.] {
        win.simulate_scroll(point(px(20.), px(20.)), point(px(0.), px(dy)));
        win.run_until_parked_with_frame();
    }
    println!("scroll close {}", u8::from(win.simulate_close()));
    cx.run_until_parked();
}

struct ClippedButton;

impl gpui::Render for ClippedButton {
    fn render(&mut self, _: &mut Window, _: &mut gpui::Context<Self>) -> impl gpui::IntoElement {
        use gpui::{ClickEvent, KeyboardButton, MouseButton, div, prelude::*};
        div()
            .w(px(50.))
            .h(px(40.))
            .overflow_hidden()
            .on_key_up(|e, _, _| println!("activate parent {}", e.keystroke.key))
            .child(
                div()
                    .id("button")
                    .focusable()
                    .w(px(100.))
                    .h(px(40.))
                    .on_mouse_down(MouseButton::Left, |e, _, _| {
                        println!("clip down {}", f32::from(e.position.x));
                    })
                    .on_mouse_down_out(|e, _, _| {
                        println!("clip down-out {}", f32::from(e.position.x));
                    })
                    .on_mouse_up_out(MouseButton::Left, |e, _, _| {
                        println!("clip up-out {}", f32::from(e.position.x));
                    })
                    .on_click(|event, _, cx| {
                        if let ClickEvent::Keyboard(click) = event {
                            match click.button {
                                KeyboardButton::Enter => {
                                    println!("activate click enter");
                                    cx.stop_propagation();
                                }
                                KeyboardButton::Space => println!("activate click space"),
                            }
                        }
                    })
                    .on_key_up(|e, _, _| println!("activate child {}", e.keystroke.key)),
            )
    }
}

fn clipped_button(cx: &mut TestAppContext) {
    use gpui::{KeyDownEvent, KeyUpEvent, Keystroke};
    let (_button, mut win) = cx.add_window_view(|_, _| ClippedButton);
    win.simulate_resize(size(px(320.), px(240.)));
    win.run_until_parked_with_frame();
    for x in [125., 75., 25.] {
        win.simulate_click(point(px(x), px(10.)), Default::default());
        win.run_until_parked_with_frame();
    }
    for key in ["enter", "space"] {
        let keystroke = Keystroke::parse(key).unwrap();
        win.simulate_event(KeyDownEvent {
            keystroke: keystroke.clone(),
            is_held: false,
            prefer_character_input: false,
        });
        win.simulate_event(KeyUpEvent { keystroke });
    }
    println!("clip close {}", u8::from(win.simulate_close()));
    cx.run_until_parked();
}
