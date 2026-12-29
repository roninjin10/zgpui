//! Emit little-endian test vectors from the pinned reference source.
#![allow(dead_code)]

mod color;
mod easing;
mod spring;

use color::{Colors, Hsla, Rgba, rgba, swap_rgba_pa_to_bgra};
use spring::{Interpolate, SpringConfig, SpringState};
use std::io::{self, Write};

const COUNT: usize = 4096;

fn main() -> io::Result<()> {
    let mut output = io::BufWriter::new(io::stdout().lock());
    for colors in [Colors::light(), Colors::dark()] {
        for c in [
            colors.text,
            colors.selected_text,
            colors.background,
            colors.disabled,
            colors.selected,
            colors.border,
            colors.separator,
            colors.container,
        ] {
            output.write_all(&u32::from(c).to_le_bytes())?;
        }
    }

    let mut seed = 0x9e3779b9u32;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed
    };
    for index in 0..COUNT {
        let first = match index {
            0 => 0,
            1 => 0xffffffff,
            2 => 0xff0000ff,
            3 => 0x0000ffff,
            4 => 0x00ff00ff,
            5 => 0x80808080,
            _ => next(),
        };
        let second = next();
        let mut pixel = first.to_be_bytes();
        swap_rgba_pa_to_bgra(&mut pixel);
        let a = rgba(first);
        let b = rgba(second);
        let h = Hsla::from(a);
        let mut scalar = || (next() as f32) / (u32::MAX as f32);
        let x = match index {
            0 => 0.,
            1 => 1.,
            2 => 0.5,
            3 => 0.2,
            4 => 0.4,
            5 => 0.25,
            6 => 0.75,
            _ => scalar() * 2.0 - 0.5,
        };
        let mix = Hsla::interpolate(h, Hsla::from(b), x);

        let stiffness = scalar() * 1000.0 + 1.0;
        let mass = scalar() * 7.0 + 0.1;
        // Cover all damping regimes and both tolerance boundaries.
        let ratio = match index % 13 {
            0 => 0.0,
            1 => 0.4,
            2 => 0.8,
            3 => 0.9998,
            4 => 0.9999,
            5 => 0.99995,
            6 => 1.0,
            7 => 1.00005,
            8 => 1.0001,
            9 => 1.0002,
            10 => 1.5,
            11 => 100.0,
            _ => scalar() * 5.0,
        };
        let damping = 2.0 * ratio * (stiffness * mass).sqrt();
        let config = SpringConfig::new(stiffness, damping, mass);
        let state = SpringState {
            position: scalar() * 120.0 - 60.0,
            velocity: scalar() * 400.0 - 200.0,
        };
        let target = scalar() * 100.0 - 50.0;
        let speed = scalar() * 80.0 - 40.0;
        let time = match index % 17 {
            0 => 0.0,
            1 => 1.0 / 60.0,
            2 => 1.0 / 144.0,
            _ => scalar() * 0.4,
        };
        let fixed = config.step(state, target, time);
        let ramp = config.step_ramp(state, target, speed, time);
        let duration = config.settle_time(state, target, 0.001);
        let (ease_duration, ease) = spring::sampled_easing(config, 0.001);

        for word in [
            first,
            second,
            u32::from_be_bytes(pixel),
            u32::from(Rgba::from(h)),
            u32::from(a.blend(b)),
        ] {
            output.write_all(&word.to_le_bytes())?;
        }
        for value in [
            x,
            h.h,
            h.s,
            h.l,
            h.a,
            mix.h,
            mix.s,
            mix.l,
            mix.a,
            easing::linear(x),
            easing::quadratic(x),
            easing::ease_in_out(x),
            easing::ease_out_quint()(x),
            easing::heartbeat(x),
            easing::bounce(easing::ease_in_out)(x),
            easing::pulsating_between(0.04, 0.24)(x),
            stiffness,
            damping,
            mass,
            state.position,
            state.velocity,
            target,
            speed,
            time,
            fixed.position,
            fixed.velocity,
            ramp.position,
            ramp.velocity,
            duration.as_secs_f32(),
            ease_duration.as_secs_f32(),
            ease(x),
        ] {
            output.write_all(&value.to_le_bytes())?;
        }
    }
    output.flush()
}
