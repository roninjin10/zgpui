use icu_segmenter::provider::Baked;
pub fn emit() {
    let d = Baked::SINGLETON_SEGMENTER_BREAK_LINE_V1;
    println!("//! Generated from ICU4X icu_segmenter_data 2.4.0, line V1.");
    println!("//! Copyright Unicode, Inc. See UNICODE-LICENSE.txt in this directory.");
    println!("//! Packed range starts are (codepoint << 8) | property. Transition bytes");
    println!("//! are the row-major unaligned representation of the ICU4X state table.");
    println!("pub const stride: usize = {};", d.property_count);
    println!("pub const last_simple: u8 = {};", d.last_codepoint_property);
    println!("pub const end: u8 = {};", d.eot_property);
    println!("pub const complex: u8 = {};", d.complex_property);
    println!("// zig fmt: off");
    println!("pub const ascii = [_]u8{{");
    for i in 0..128 {
        if i % 16 == 0 {
            print!("    ")
        }
        print!("{:3},", d.property_table.get32(i));
        if i % 16 == 15 {
            println!()
        }
    }
    println!("}};\npub const ranges = [_]u32{{");
    let mut last = u8::MAX;
    let mut i = 0;
    for cp in 128..=0x10ffff {
        let value = d.property_table.get32(cp);
        if last != value {
            if i % 8 == 0 {
                print!("    ")
            }
            print!("0x{:08x},", (cp << 8) | value as u32);
            if i % 8 == 7 {
                println!()
            }
            i += 1;
            last = value;
        }
    }
    println!("\n}};\npub const transitions = [_]u8{{");
    for row in d.break_state_table.as_bytes().chunks(17) {
        print!("    ");
        for value in row {
            print!("{value:3},");
        }
        println!()
    }
    println!("}};\n// zig fmt: on");
}
