//! Generate Unicode 18.0 keyboard tables with rustc 1.100.0. Run check.py.
fn main() {
    assert_eq!(char::UNICODE_VERSION, (18, 0, 0));
    println!("//! Unicode 18.0 scalar data for GPUI keyboard input (Rust 1.100.0).");
    println!("//! Enumerate each char in U+0080..=U+10FFFF. Store the inclusive bounds of");
    println!("//! consecutive is_alphanumeric() scalars. Group single-scalar to_uppercase()");
    println!("//! mappings by constant delta and stride 1 or 2. Record expansions separately.");
    println!("//! ASCII is handled directly in unicode.zig.\n");
    println!("// zig fmt: off");
    println!("pub const alphanumeric = [_][2]u21{{");
    let chars = || (128..=0x10ffff).filter_map(char::from_u32);
    let mut seq = chars()
        .filter(|c| c.is_alphanumeric())
        .map(|c| c as u32)
        .peekable();
    let mut n = 0;
    while let Some(lo) = seq.next() {
        let mut hi = lo;
        while seq.peek() == Some(&(hi + 1)) {
            hi = seq.next().unwrap();
        }
        if n % 4 == 0 {
            print!("    ");
        } else {
            print!(" ");
        }
        print!(".{{0x{:x}, 0x{:x}}},", lo, hi);
        n += 1;
        if n % 4 == 0 {
            println!()
        }
    }
    println!("\n}};\n");
    println!("pub const changes = [_]struct {{ first: u21, last: u21, stride: u2, delta: i32 }}{{");
    let map = chars()
        .filter_map(|c| {
            let mut eq = c.to_uppercase();
            let upper = eq.next().unwrap();
            (upper != c && eq.next().is_none()).then_some((c as u32, upper as i32 - c as i32))
        })
        .collect::<Vec<_>>();
    let mut i = 0;
    while i < map.len() {
        let (lo, d) = map[i];
        let mut hi = lo;
        let step = if i + 1 < map.len() && map[i + 1] == (lo + 2, d) {
            2
        } else {
            1
        };
        i += 1;
        while i < map.len() && map[i] == (hi + step, d) {
            hi += step;
            i += 1;
        }
        println!(
            "    .{{ .first = 0x{:x}, .last = 0x{:x}, .stride = {}, .delta = {} }},",
            lo, hi, step, d
        );
    }
    println!("}};\n");
    println!("pub const expansions = [_]struct {{ cp: u21, upper: []const u8 }}{{");
    for c in chars() {
        let upper = c.to_uppercase().collect::<String>();
        if upper.chars().count() > 1 {
            println!("    .{{ .cp = 0x{:x}, .upper = {:?} }},", c as u32, upper);
        }
    }
    println!("}};\n// zig fmt: on");
}
