//! Reference-only public client for GPUI 8033604e6b36.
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

fn main() {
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
