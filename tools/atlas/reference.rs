//! Reproduce the allocation and deallocation trace in src/atlas/allocator.zig.
//! Build as a standalone crate with the GPUI dependency etagere = "=0.3.1".
use etagere::{AtlasAllocator, size2};

fn next(state: &mut u32) -> u32 {
    *state = state.wrapping_mul(1664525).wrapping_add(1013904223);
    *state
}

fn main() {
    let mut value = 0x9e3779b9u32;
    for side in [64, 513, 1024, 2048] {
        let mut atlas = AtlasAllocator::new(size2(side, side));
        let mut live = Vec::new();
        let mut hash = 0xcbf29ce484222325_u64;
        for _ in 0..32768 {
            let choice = next(&mut value);
            let code = if !live.is_empty() && (choice >> 24) < 105 {
                let index = next(&mut value) as usize % live.len();
                atlas.deallocate(live.swap_remove(index));
                u32::MAX
            } else {
                let width = 1 + next(&mut value) % 73;
                let height = 1 + next(&mut value) % 137;
                match atlas.allocate(size2(width as i32, height as i32)) {
                    None => u32::MAX - 1,
                    Some(a) => {
                        live.push(a.id);
                        let p = a.rectangle.min;
                        ((p.x as u32) << 16) | p.y as u32
                    }
                }
            };
            hash = (hash ^ u64::from(code)).wrapping_mul(0x100000001b3);
        }
        println!("{side} {hash:#018x} {}", live.len());
    }
}
