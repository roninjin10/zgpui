//! CCITT T.4 terminating and makeup codes used by T.6 horizontal mode.
//! The wire codes below are from fax 0.2.7 src/maps.rs,
//! the MIT-licensed crate used by tiff 0.11.3. The decoder and prefix
//! tree construction are independent Zig implementations.
const Node = struct {
    next: [2]u8 = .{ 0, 0 },
    length: ?u16 = null,
};

fn tree(comptime words: [104][]const u8) [256]Node {
    @setEvalBranchQuota(10000);
    var nodes: [256]Node = @splat(.{});
    var free: usize = 1;
    for (words, 0..) |word, index| {
        var node: u8 = 0;
        for (word) |digit| {
            if (nodes[node].length != null) @compileError("TIFF fax prefix collision");
            const bit = digit - '0';
            if (nodes[node].next[bit] == 0) {
                nodes[node].next[bit] = @intCast(free);
                free += 1;
            }
            node = nodes[node].next[bit];
        }
        const leaf = &nodes[node];
        if (leaf.length != null or leaf.next[0] != 0 or leaf.next[1] != 0) @compileError("duplicate or incomplete TIFF fax code");
        leaf.length = @intCast(if (index < 64) index else (index - 63) * 64);
    }
    return nodes;
}

// The first 64 entries terminate a run with 0..63 pixels. The rest
// represent 64, 128, ... 2560 pixels and require a following code.
pub const white = tree(.{
    "00110101",     "000111",       "0111",         "1000",         "1011",         "1100",         "1110",         "1111",
    "10011",        "10100",        "00111",        "01000",        "001000",       "000011",       "110100",       "110101",
    "101010",       "101011",       "0100111",      "0001100",      "0001000",      "0010111",      "0000011",      "0000100",
    "0101000",      "0101011",      "0010011",      "0100100",      "0011000",      "00000010",     "00000011",     "00011010",
    "00011011",     "00010010",     "00010011",     "00010100",     "00010101",     "00010110",     "00010111",     "00101000",
    "00101001",     "00101010",     "00101011",     "00101100",     "00101101",     "00000100",     "00000101",     "00001010",
    "00001011",     "01010010",     "01010011",     "01010100",     "01010101",     "00100100",     "00100101",     "01011000",
    "01011001",     "01011010",     "01011011",     "01001010",     "01001011",     "00110010",     "00110011",     "00110100",
    "11011",        "10010",        "010111",       "0110111",      "00110110",     "00110111",     "01100100",     "01100101",
    "01101000",     "01100111",     "011001100",    "011001101",    "011010010",    "011010011",    "011010100",    "011010101",
    "011010110",    "011010111",    "011011000",    "011011001",    "011011010",    "011011011",    "010011000",    "010011001",
    "010011010",    "011000",       "010011011",    "00000001000",  "00000001100",  "00000001101",  "000000010010", "000000010011",
    "000000010100", "000000010101", "000000010110", "000000010111", "000000011100", "000000011101", "000000011110", "000000011111",
});

pub const black = tree(.{
    "0000110111",    "010",           "11",            "10",            "011",           "0011",          "0010",          "00011",
    "000101",        "000100",        "0000100",       "0000101",       "0000111",       "00000100",      "00000111",      "000011000",
    "0000010111",    "0000011000",    "0000001000",    "00001100111",   "00001101000",   "00001101100",   "00000110111",   "00000101000",
    "00000010111",   "00000011000",   "000011001010",  "000011001011",  "000011001100",  "000011001101",  "000001101000",  "000001101001",
    "000001101010",  "000001101011",  "000011010010",  "000011010011",  "000011010100",  "000011010101",  "000011010110",  "000011010111",
    "000001101100",  "000001101101",  "000011011010",  "000011011011",  "000001010100",  "000001010101",  "000001010110",  "000001010111",
    "000001100100",  "000001100101",  "000001010010",  "000001010011",  "000000100100",  "000000110111",  "000000111000",  "000000100111",
    "000000101000",  "000001011000",  "000001011001",  "000000101011",  "000000101100",  "000001011010",  "000001100110",  "000001100111",
    "0000001111",    "000011001000",  "000011001001",  "000001011011",  "000000110011",  "000000110100",  "000000110101",  "0000001101100",
    "0000001101101", "0000001001010", "0000001001011", "0000001001100", "0000001001101", "0000001110010", "0000001110011", "0000001110100",
    "0000001110101", "0000001110110", "0000001110111", "0000001010010", "0000001010011", "0000001010100", "0000001010101", "0000001011010",
    "0000001011011", "0000001100100", "0000001100101", "00000001000",   "00000001100",   "00000001101",   "000000010010",  "000000010011",
    "000000010100",  "000000010101",  "000000010110",  "000000010111",  "000000011100",  "000000011101",  "000000011110",  "000000011111",
});

// Copyright © 2021 The pdf-rs contributers.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the “Software”), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
