// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The CSS token stream: [CSS Syntax Level 3][syntax] §4.
//!
//! It exists so that everything above it can read tokens rather than bytes.
//! Nothing does yet -- the parser and `declaration.zig` still scan bytes, and
//! moving them across is the next piece of work.
//!
//! The byte scanning it is meant to replace gets the easy cases right and
//! disagrees with itself on the hard ones -- the brace scanner knows what a
//! string is and the declaration splitter does not, so
//! `background: url(data:image/png;base64,iVBOR...)` still splits at the
//! semicolon inside the URL and `font-family: "Foo; Bar", serif` still splits
//! inside the string. There is no way to be sure two hand-written scanners
//! agree about that; there is only one way to be sure they do, which is for
//! there to be one of them.
//!
//! ## It allocates nothing, so a token is a span
//!
//! A token says where it is in the source, not what it says. That keeps the
//! tokenizer allocator-free -- which is what lets `declaration.zig` keep its
//! promise of reading a `style` attribute with no allocator at all -- and it
//! keeps the common case free, because an identifier almost never contains
//! anything that has to be decoded.
//!
//! When one does, `Token.needs_decode` is set and `decode` writes the real
//! text into a buffer the caller supplies. Two things set it: an escape
//! (`\26 ` is `&`), and a NUL, which CSS replaces with U+FFFD. Code that
//! compares an identifier without checking that flag is code that will one day
//! fail to match `\66 ill` against `fill`.
//!
//! ## Preprocessing happens here rather than to the source
//!
//! §3.3 says to normalise newlines and replace NUL before tokenizing. Doing it
//! literally means copying the whole source to change almost nothing, and this
//! library does not have an allocator to copy it into. So it is done where it
//! is observed instead: `\r\n`, `\r` and `\f` are read as one newline
//! wherever a newline matters, and NUL is handled by `decode`.
//!
//! The consequence is worth stating plainly, because it is the one place a
//! span is not simply the text: a token's bytes are the *original* bytes, so a
//! string token that contained a `\r\n` still contains it.
//!
//! [syntax]: https://www.w3.org/TR/css-syntax-3/

const std = @import("std");
const testing = std.testing;

/// A half-open byte range of the source.
pub const Span = struct {
    start: usize = 0,
    end: usize = 0,

    pub fn slice(self: Span, src: []const u8) []const u8 {
        return src[self.start..self.end];
    }

    pub fn len(self: Span) usize {
        return self.end - self.start;
    }
};

/// §4 names twenty-odd tokens. These are they, with the punctuation ones
/// spelled out rather than folded into `delim`, because a parser switching on
/// a tag reads better than one switching on a tag and then a byte.
pub const Tag = enum {
    /// `fill`, `-webkit-box`, `\66 ill`.
    ident,
    /// An identifier immediately followed by `(`: `rgb(`, `url(` with a
    /// quoted argument, `calc(`.
    function,
    /// `@media`, `@import`.
    at_keyword,
    /// `#fff`, `#logo`. See `Token.is_id` for which of those can be a
    /// selector.
    hash,
    string,
    /// A string with a newline in it, or one the source ended inside. §4.3.5
    /// makes it a token of its own rather than an error so that a parser can
    /// recover at the right place.
    bad_string,
    /// `url(...)` with an *unquoted* argument. A quoted one is a `function`
    /// followed by a `string`, which is §4.3.4's rule and not an oversight.
    url,
    bad_url,
    /// Any other single code point: `*`, `>`, `+`, `~`, `/`, `!`, `$`, `^`.
    delim,
    number,
    percentage,
    /// A number with a unit: `10px`, `2em`, `1.5e3q`.
    dimension,
    whitespace,
    /// `<!--` and `-->`, which are how a stylesheet was hidden from a browser
    /// that had never heard of one. They are tokens because §4.3.1 says so.
    cdo,
    cdc,
    colon,
    semicolon,
    comma,
    open_square,
    close_square,
    open_paren,
    close_paren,
    open_curly,
    close_curly,
    /// The end of the source. `next` returns this for ever once it is
    /// reached, so a loop that forgets to stop spins rather than reading past
    /// the end.
    eof,
};

pub const Token = struct {
    tag: Tag,
    /// The whole token, punctuation included: the `@` of an at-keyword, the
    /// quotes of a string, the `url(` and `)` of a url.
    loc: Span = .{},
    /// The part that means something, with the punctuation removed: the name
    /// of an ident, at-keyword, hash or function, the contents of a string or
    /// a url, the digits of a number.
    ///
    /// Equal to `loc` for the tokens where there is nothing to remove.
    value: Span = .{},
    /// The unit of a `dimension`, and empty otherwise.
    unit: Span = .{},
    /// Whether `value` (or `unit`) has to go through `decode` before it is
    /// compared: it holds an escape, or a NUL that CSS reads as U+FFFD.
    needs_decode: bool = false,
    /// Whether a `number`, `percentage` or `dimension` was written without a
    /// `.` and without an exponent. §4.3.12's type flag, which is the
    /// difference between `1` and `1.0` where a grammar asks for an integer.
    is_integer: bool = false,
    /// Whether a `hash`'s value is a valid identifier, which is what decides
    /// whether it can be an id selector. `#logo` can; `#0ff`, which is a
    /// perfectly good colour, cannot.
    is_id: bool = false,
    /// Whether the source ran out inside a `string` or a `url`.
    ///
    /// §4.3.5 and §4.3.6 both say to return the token anyway rather than a
    /// bad one, and that is right for reading a document -- a truncated
    /// stylesheet should still give up what it managed to say. But such a
    /// token's text has an opening quote or paren and no closing one, so
    /// anything that *concatenates* token text has to know: put one beside
    /// other text and the quote pairs with something it was never meant to,
    /// which silently changes what the text around it means.
    ///
    /// `custom.zig` is the only thing that concatenates, and it refuses
    /// these rather than producing a value that means something else.
    unterminated: bool = false,

    /// The token's own bytes, undecoded.
    pub fn text(self: Token, src: []const u8) []const u8 {
        return self.loc.slice(src);
    }

    /// The meaningful bytes, undecoded. Correct only when `needs_decode` is
    /// false; `decode` is what to call when it is not.
    pub fn raw(self: Token, src: []const u8) []const u8 {
        return self.value.slice(src);
    }

    /// The numeric value of a `number`, `percentage` or `dimension`.
    ///
    /// Computed on demand rather than at tokenizing time, because most tokens
    /// are never asked and CSS's number syntax is a subset of the one
    /// `parseFloat` already reads -- there is nothing here for it to get
    /// wrong that the scanner has not already rejected.
    pub fn number(self: Token, src: []const u8) f64 {
        return std.fmt.parseFloat(f64, self.value.slice(src)) catch 0;
    }
};

/// One decoded run of bytes at a time: the escapes and NULs of a span,
/// resolved.
///
/// It exists so that `decode` and `eqlDecoded` cannot come to disagree about
/// what an escape means. Writing the text out and comparing it against
/// something are the same walk with a different ending, and this library has
/// already been bitten once by two hand-written scanners that were supposed
/// to agree about strings and did not.
pub const Decoder = struct {
    /// Bounded at the span's end, so nothing here can read past it.
    src: []const u8,
    i: usize,
    /// Whether the span runs to the end of the *source*, which is what
    /// makes a backslash at the end of it a truncated escape rather than a
    /// backslash. A span that stops earlier stops because a token ended,
    /// and a token that ended at a backslash did not swallow it.
    at_source_end: bool,
    buf: [4]u8 = undefined,

    pub fn init(src: []const u8, span: Span) Decoder {
        return .{
            .src = src[0..span.end],
            .i = span.start,
            .at_source_end = span.end == src.len,
        };
    }

    /// The next run of decoded bytes, or null at the end. The slice points
    /// either into the source or into the decoder, so it is valid until the
    /// next call.
    pub fn next(d: *Decoder) ?[]const u8 {
        if (d.i >= d.src.len) return null;
        const c = d.src[d.i];

        if (c == 0) {
            d.i += 1;
            return d.encode(replacement);
        }
        if (c != '\\') {
            const n = codePointLen(d.src, d.i);
            defer d.i += n;
            return d.src[d.i..][0..n];
        }
        if (d.i + 1 >= d.src.len) {
            d.i += 1;
            // §4.3.7: an escape that runs out of input is U+FFFD -- but
            // only where the input really did run out. A `\` that is the
            // whole of a `delim`'s span is a backslash and nothing more,
            // and such a span stops short of the source's end.
            return if (d.at_source_end) d.encode(replacement) else "\\";
        }

        d.i += 1; // past the backslash

        // A backslash before a newline is a line continuation and stands
        // for nothing at all. §4.3.5 puts it in the rule for consuming a
        // *string*, which is why the comment below used to say this could
        // not happen: it cannot in a name, because `startsEscape` refuses
        // one there and the name ends before the backslash. A string is
        // decoded by the same code, and a stylesheet with a long quoted
        // value broken across lines is the ordinary way to write one.
        if (isNewline(d.src[d.i])) {
            d.i += newlineLen(d.src, d.i);
            return "";
        }

        if (!isHex(d.src[d.i])) {
            // §4.3.7: any other code point stands for itself.
            //
            // Except a NUL, which §3.3 replaced with U+FFFD *before* any of
            // this: an escaped NUL is an escaped replacement character, not
            // a NUL that happened to be escaped. The corpus found this one
            // -- the preprocessing was being applied to a code point on its
            // own and not to one an escape had reached.
            if (d.src[d.i] == 0) {
                d.i += 1;
                return d.encode(replacement);
            }
            const n = codePointLen(d.src, d.i);
            defer d.i += n;
            return d.src[d.i..][0..n];
        }

        // One to six hex digits, then at most one whitespace that belongs to
        // the escape rather than to what follows it. That trailing space is
        // why `\66 ill` is `fill` and not `f ill`.
        var cp: u32 = 0;
        var digits: usize = 0;
        while (d.i < d.src.len and digits < 6 and isHex(d.src[d.i])) : (digits += 1) {
            cp = cp * 16 + hexValue(d.src[d.i]);
            d.i += 1;
        }
        if (d.i < d.src.len and isWhitespace(d.src[d.i])) {
            // A CRLF counts as the one whitespace.
            if (d.src[d.i] == '\r' and d.i + 1 < d.src.len and d.src[d.i + 1] == '\n') d.i += 1;
            d.i += 1;
        }
        const ok = cp != 0 and cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF);
        return d.encode(if (ok) cp else replacement);
    }

    fn encode(d: *Decoder, cp: u32) []const u8 {
        const n = std.unicode.utf8Encode(@intCast(cp), &d.buf) catch
            std.unicode.utf8Encode(replacement, &d.buf) catch unreachable;
        return d.buf[0..n];
    }
};

/// Write the real text of `span` into `buf`, resolving escapes and NULs.
///
/// Returns the decoded slice, or `error.NoSpace` when `buf` is too small. The
/// decoded form is never longer than three bytes per input byte -- the worst
/// case is a lone NUL becoming U+FFFD -- so a buffer three times the span is
/// always enough, and for anything without escapes the span's own length is.
pub fn decode(src: []const u8, span: Span, buf: []u8) error{NoSpace}![]const u8 {
    var out: usize = 0;
    var d: Decoder = .init(src, span);
    while (d.next()) |run| {
        if (out + run.len > buf.len) return error.NoSpace;
        @memcpy(buf[out..][0..run.len], run);
        out += run.len;
    }
    return buf[0..out];
}

/// Whether ASCII case matters to a comparison.
pub const Fold = enum { exact, ascii };

/// Whether the decoded text of `span` is `want`.
///
/// Decodes as it compares, so it needs no buffer and cannot be defeated by a
/// name longer than one would be: the first byte that differs ends it. That
/// is what lets `\66 ill` match `fill` in a reader that has no allocator to
/// decode into.
pub fn eqlDecoded(src: []const u8, span: Span, want: []const u8, fold: Fold) bool {
    var at: usize = 0;
    var d: Decoder = .init(src, span);
    while (d.next()) |run| {
        if (at + run.len > want.len) return false;
        const against = want[at..][0..run.len];
        const same = switch (fold) {
            .exact => std.mem.eql(u8, run, against),
            .ascii => std.ascii.eqlIgnoreCase(run, against),
        };
        if (!same) return false;
        at += run.len;
    }
    return at == want.len;
}

/// U+FFFD, which is what CSS reads a NUL and an out-of-range escape as.
const replacement: u32 = 0xFFFD;

/// How many bytes the code point at `i` occupies -- one, if what is there is
/// not a valid sequence.
///
/// Taking a lead byte's *claimed* length instead is a bug with teeth, and the
/// fuzzer found it: `F0` claims four bytes, so a name containing `F0 FB A4 00`
/// stepped straight over the NUL without looking at it, and came back flagged
/// as needing no decoding while holding one. Every byte that matters to the
/// tokenizer is ASCII and every continuation byte is not, so a malformed
/// sequence is safe to walk one byte at a time -- what is not safe is
/// trusting a length the bytes do not honour.
fn codePointLen(src: []const u8, i: usize) usize {
    const n = std.unicode.utf8ByteSequenceLength(src[i]) catch return 1;
    if (i + n > src.len) return 1;
    _ = std.unicode.utf8Decode(src[i..][0..n]) catch return 1;
    return n;
}

pub const Tokenizer = struct {
    src: []const u8,
    pos: usize = 0,

    pub fn init(src: []const u8) Tokenizer {
        return .{ .src = src };
    }

    /// The next token. `.eof` for ever once the source runs out.
    pub fn next(self: *Tokenizer) Token {
        self.skipComments();
        const start = self.pos;
        if (self.pos >= self.src.len) return self.make(.eof, start);

        const c = self.src[self.pos];
        switch (c) {
            ' ', '\t', '\n', '\r', 0x0c => {
                while (self.pos < self.src.len and isWhitespace(self.src[self.pos])) self.pos += 1;
                return self.make(.whitespace, start);
            },
            '"', '\'' => return self.string(c),
            '#' => {
                // A `#` is only a hash when something can follow it: §4.3.1
                // makes a bare one a delim, which is what keeps `#` in
                // `url(#g)` from swallowing the paren.
                if (self.pos + 1 < self.src.len and
                    (isNameChar(self.src[self.pos + 1]) or self.startsEscape(self.pos + 1)))
                {
                    self.pos += 1;
                    const is_id = self.startsIdent(self.pos);
                    const v = self.name();
                    var t = self.make(.hash, start);
                    t.value = v.span;
                    t.needs_decode = v.needs_decode;
                    t.is_id = is_id;
                    return t;
                }
                self.pos += 1;
                return self.make(.delim, start);
            },
            '(' => return self.one(.open_paren),
            ')' => return self.one(.close_paren),
            '[' => return self.one(.open_square),
            ']' => return self.one(.close_square),
            '{' => return self.one(.open_curly),
            '}' => return self.one(.close_curly),
            ',' => return self.one(.comma),
            ':' => return self.one(.colon),
            ';' => return self.one(.semicolon),
            '+', '.' => {
                if (self.startsNumber(self.pos)) return self.numeric();
                self.pos += 1;
                return self.make(.delim, start);
            },
            '-' => {
                if (self.startsNumber(self.pos)) return self.numeric();
                if (self.has("-->")) {
                    self.pos += 3;
                    return self.make(.cdc, start);
                }
                if (self.startsIdent(self.pos)) return self.identLike();
                self.pos += 1;
                return self.make(.delim, start);
            },
            '<' => {
                if (self.has("<!--")) {
                    self.pos += 4;
                    return self.make(.cdo, start);
                }
                self.pos += 1;
                return self.make(.delim, start);
            },
            '@' => {
                if (self.pos + 1 < self.src.len and self.startsIdent(self.pos + 1)) {
                    self.pos += 1;
                    const v = self.name();
                    var t = self.make(.at_keyword, start);
                    t.value = v.span;
                    t.needs_decode = v.needs_decode;
                    return t;
                }
                self.pos += 1;
                return self.make(.delim, start);
            },
            '\\' => {
                if (self.startsEscape(self.pos)) return self.identLike();
                // A backslash at the end of a line is not an escape and not a
                // name; §4.3.1 says it is a parse error and a delim.
                self.pos += 1;
                return self.make(.delim, start);
            },
            '0'...'9' => return self.numeric(),
            else => {
                if (isNameStart(c)) return self.identLike();
                self.pos += codePointLen(self.src, self.pos);
                return self.make(.delim, start);
            },
        }
    }

    fn one(self: *Tokenizer, tag: Tag) Token {
        const start = self.pos;
        self.pos += 1;
        return self.make(tag, start);
    }

    /// A token whose `value` is the whole of it, which is every tag that has
    /// no punctuation to strip.
    fn make(self: *Tokenizer, tag: Tag, start: usize) Token {
        const span: Span = .{ .start = start, .end = self.pos };
        return .{ .tag = tag, .loc = span, .value = span };
    }

    /// `/* ... */`, as many as sit here. Comments are not tokens: §4.3.2
    /// consumes them where they stand, which is why `a/**/b` is two
    /// identifiers and not one.
    fn skipComments(self: *Tokenizer) void {
        while (self.pos + 1 < self.src.len and
            self.src[self.pos] == '/' and self.src[self.pos + 1] == '*')
        {
            // An unterminated comment runs to the end of the source, which is
            // what §4.3.2 says to do with one.
            const end = std.mem.indexOfPos(u8, self.src, self.pos + 2, "*/") orelse {
                self.pos = self.src.len;
                return;
            };
            self.pos = end + 2;
        }
    }

    fn has(self: *const Tokenizer, lit: []const u8) bool {
        return std.mem.startsWith(u8, self.src[self.pos..], lit);
    }

    fn string(self: *Tokenizer, quote: u8) Token {
        const start = self.pos;
        self.pos += 1;
        const value_start = self.pos;
        var needs_decode = false;
        // Where a backslash that the source ran out after begins, since the
        // value ends before it. See the branch that sets it.
        var trailing_backslash: ?usize = null;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == quote) {
                const t = Token{
                    .tag = .string,
                    .loc = .{ .start = start, .end = self.pos + 1 },
                    .value = .{ .start = value_start, .end = self.pos },
                    .needs_decode = needs_decode,
                };
                self.pos += 1;
                return t;
            }
            if (isNewline(c)) {
                // §4.3.5: a newline ends a bad-string, and is *not* consumed
                // -- the parser gets to see it, which is how it knows where
                // the broken declaration stopped.
                return .{
                    .tag = .bad_string,
                    .loc = .{ .start = start, .end = self.pos },
                    .value = .{ .start = value_start, .end = self.pos },
                    .needs_decode = needs_decode,
                };
            }
            if (c == 0) {
                needs_decode = true;
                self.pos += 1;
                continue;
            }
            if (c == '\\') {
                if (self.pos + 1 >= self.src.len) {
                    // §4.3.5: a backslash the source ran out after does
                    // *nothing* -- the specification says so in as many
                    // words, and it is the one place a truncated escape is
                    // not U+FFFD. An identifier's is: §4.3.4 consumes it as
                    // a valid escape and §4.3.7 answers U+FFFD. So the
                    // value has to end before the backslash, because the
                    // decoder cannot tell a string's span from a name's.
                    trailing_backslash = self.pos;
                    self.pos += 1;
                    continue;
                }
                if (isNewline(self.src[self.pos + 1])) {
                    // An escaped newline continues the string.
                    self.pos += 1 + newlineLen(self.src, self.pos + 1);
                    needs_decode = true;
                    continue;
                }
                needs_decode = true;
                self.pos += 1;
                self.pos += codePointLen(self.src, self.pos);
                continue;
            }
            self.pos += codePointLen(self.src, self.pos);
        }
        // The source ended inside the string. §4.3.5 calls that a parse error
        // and returns the string anyway, rather than a bad-string.
        return .{
            .tag = .string,
            .loc = .{ .start = start, .end = self.pos },
            .value = .{ .start = value_start, .end = trailing_backslash orelse self.pos },
            .needs_decode = needs_decode,
            .unterminated = true,
        };
    }

    const Name = struct { span: Span, needs_decode: bool };

    /// §4.3.11. Assumes the caller has checked that a name starts here.
    fn name(self: *Tokenizer) Name {
        const start = self.pos;
        var needs_decode = false;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == 0) {
                needs_decode = true;
                self.pos += 1;
                continue;
            }
            if (isNameChar(c)) {
                self.pos += codePointLen(self.src, self.pos);
                continue;
            }
            if (self.startsEscape(self.pos)) {
                needs_decode = true;
                self.pos += 1;
                if (self.pos < self.src.len) {
                    if (isHex(self.src[self.pos])) {
                        var digits: usize = 0;
                        while (self.pos < self.src.len and digits < 6 and isHex(self.src[self.pos])) : (digits += 1) {
                            self.pos += 1;
                        }
                        if (self.pos < self.src.len and isWhitespace(self.src[self.pos])) {
                            self.pos += newlineLen(self.src, self.pos);
                        }
                    } else {
                        self.pos += codePointLen(self.src, self.pos);
                    }
                }
                continue;
            }
            break;
        }
        return .{ .span = .{ .start = start, .end = self.pos }, .needs_decode = needs_decode };
    }

    /// §4.3.4: an identifier, a function, or a url.
    fn identLike(self: *Tokenizer) Token {
        const start = self.pos;
        const n = self.name();

        if (self.pos < self.src.len and self.src[self.pos] == '(') {
            const is_url = std.ascii.eqlIgnoreCase(n.span.slice(self.src), "url") and !n.needs_decode;
            self.pos += 1;
            if (is_url) {
                // `url(` with a quoted argument is a *function*, so that the
                // string goes through the string rules. Only an unquoted one
                // is a url token. That is §4.3.4's rule and the reason
                // `url("a(b")` works at all.
                var look = self.pos;
                while (look < self.src.len and isWhitespace(self.src[look])) look += 1;
                if (look >= self.src.len or (self.src[look] != '"' and self.src[look] != '\'')) {
                    return self.url(start);
                }
            }
            var t = self.make(.function, start);
            t.value = n.span;
            t.needs_decode = n.needs_decode;
            return t;
        }

        var t = self.make(.ident, start);
        t.value = n.span;
        t.needs_decode = n.needs_decode;
        return t;
    }

    /// §4.3.6, from just after the `(`.
    fn url(self: *Tokenizer, start: usize) Token {
        while (self.pos < self.src.len and isWhitespace(self.src[self.pos])) self.pos += 1;
        const value_start = self.pos;
        var value_end = self.pos;
        var needs_decode = false;

        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ')') {
                const t = Token{
                    .tag = .url,
                    .loc = .{ .start = start, .end = self.pos + 1 },
                    .value = .{ .start = value_start, .end = value_end },
                    .needs_decode = needs_decode,
                };
                self.pos += 1;
                return t;
            }
            if (isWhitespace(c)) {
                while (self.pos < self.src.len and isWhitespace(self.src[self.pos])) self.pos += 1;
                if (self.pos < self.src.len and self.src[self.pos] != ')') return self.badUrl(start);
                continue;
            }
            // §4.3.6 calls these out one by one, and the reason is that a url
            // is unquoted: without them, `url(a"b)` would be a url containing
            // a quote, and any later attempt to re-serialise it would produce
            // something that no longer parses.
            // A NUL is *not* one of the non-printables here, though 0x00 is
            // in the range §4.3.6 names: §3.3 replaced it with U+FFFD before
            // any of this ran, and U+FFFD is an ordinary character. Reading
            // the range literally made `url(<NUL>a)` a bad url. That is the
            // same mistake in a third place -- the first two were an escaped
            // NUL and a NUL starting an identifier -- and the corpus found
            // all three, because preprocessing is exactly the sort of thing
            // a reader implements once and then forgets is still in force.
            if (c == '"' or c == '\'' or c == '(' or (c > 0 and c <= 0x08) or c == 0x0b or
                (c >= 0x0e and c <= 0x1f) or c == 0x7f)
            {
                return self.badUrl(start);
            }
            if (c == '\\') {
                if (!self.startsEscape(self.pos)) return self.badUrl(start);
                needs_decode = true;
                self.pos += 1;
                // A backslash the source ran out after is a valid escape
                // and there is nothing after it to step over. That became
                // reachable the moment `startsEscape` started saying so at
                // the end of the input, and stepping anyway read past it.
                if (self.pos >= self.src.len) {
                    value_end = self.pos;
                    break;
                }
                self.pos += codePointLen(self.src, self.pos);
                value_end = self.pos;
                continue;
            }
            if (c == 0) needs_decode = true;
            self.pos += codePointLen(self.src, self.pos);
            value_end = self.pos;
        }
        // Ran out: §4.3.6 returns the url rather than a bad-url.
        return .{
            .tag = .url,
            .loc = .{ .start = start, .end = self.pos },
            .value = .{ .start = value_start, .end = value_end },
            .needs_decode = needs_decode,
            .unterminated = true,
        };
    }

    /// §4.3.14: everything up to the `)` that ends the broken url, so that a
    /// parser resumes after it rather than inside it.
    fn badUrl(self: *Tokenizer, start: usize) Token {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ')') {
                self.pos += 1;
                break;
            }
            if (c == '\\' and self.startsEscape(self.pos)) {
                self.pos += 1;
                if (self.pos < self.src.len) self.pos += codePointLen(self.src, self.pos);
                continue;
            }
            self.pos += codePointLen(self.src, self.pos);
        }
        return self.make(.bad_url, start);
    }

    /// §4.3.3: a number, and then whatever turns it into a percentage or a
    /// dimension.
    fn numeric(self: *Tokenizer) Token {
        const start = self.pos;
        const is_integer = self.number();
        const value: Span = .{ .start = start, .end = self.pos };

        if (self.pos < self.src.len and self.startsIdent(self.pos)) {
            const u = self.name();
            var t = self.make(.dimension, start);
            t.value = value;
            t.unit = u.span;
            t.needs_decode = u.needs_decode;
            t.is_integer = is_integer;
            return t;
        }
        if (self.pos < self.src.len and self.src[self.pos] == '%') {
            self.pos += 1;
            var t = self.make(.percentage, start);
            t.value = value;
            t.is_integer = is_integer;
            return t;
        }
        var t = self.make(.number, start);
        t.value = value;
        t.is_integer = is_integer;
        return t;
    }

    /// §4.3.12. Returns whether the number is an integer -- written with no
    /// `.` and no exponent.
    fn number(self: *Tokenizer) bool {
        var is_integer = true;
        if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) {
            self.pos += 1;
        }
        while (self.pos < self.src.len and isDigit(self.src[self.pos])) self.pos += 1;
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '.' and isDigit(self.src[self.pos + 1])) {
            is_integer = false;
            self.pos += 2;
            while (self.pos < self.src.len and isDigit(self.src[self.pos])) self.pos += 1;
        }
        if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
            var look = self.pos + 1;
            if (look < self.src.len and (self.src[look] == '+' or self.src[look] == '-')) look += 1;
            if (look < self.src.len and isDigit(self.src[look])) {
                is_integer = false;
                self.pos = look;
                while (self.pos < self.src.len and isDigit(self.src[self.pos])) self.pos += 1;
            }
        }
        return is_integer;
    }

    /// §4.3.8.
    fn startsEscape(self: *const Tokenizer, i: usize) bool {
        if (i >= self.src.len or self.src[i] != '\\') return false;
        // §4.3.8 asks only whether the *second* code point is a newline.
        // At the end of the input there is no second code point and so no
        // newline, which makes a trailing backslash a valid escape -- and
        // §4.3.7 then reads it as U+FFFD rather than as a delimiter. This
        // said `false` here instead, which ended an identifier one
        // character early and left a stray delimiter after it. The corpus
        // found it; nothing written from the same reading of §4 would have.
        if (i + 1 >= self.src.len) return true;
        return !isNewline(self.src[i + 1]);
    }

    /// §4.3.9.
    fn startsIdent(self: *const Tokenizer, i: usize) bool {
        if (i >= self.src.len) return false;
        const c = self.src[i];
        if (c == '-') {
            if (i + 1 >= self.src.len) return false;
            const d = self.src[i + 1];
            return isNameStart(d) or d == '-' or self.startsEscape(i + 1);
        }
        if (isNameStart(c)) return true;
        return self.startsEscape(i);
    }

    /// §4.3.10.
    fn startsNumber(self: *const Tokenizer, i: usize) bool {
        if (i >= self.src.len) return false;
        const c = self.src[i];
        if (isDigit(c)) return true;
        if (c == '.') return i + 1 < self.src.len and isDigit(self.src[i + 1]);
        if (c == '+' or c == '-') {
            if (i + 1 >= self.src.len) return false;
            if (isDigit(self.src[i + 1])) return true;
            return self.src[i + 1] == '.' and i + 2 < self.src.len and isDigit(self.src[i + 2]);
        }
        return false;
    }
};

// -- the character classes ---------------------------------------------------

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn isNewline(c: u8) bool {
    return c == '\n' or c == '\r' or c == 0x0c;
}

/// How many bytes the newline at `i` takes, so that a CRLF counts once.
fn newlineLen(src: []const u8, i: usize) usize {
    if (src[i] == '\r' and i + 1 < src.len and src[i + 1] == '\n') return 2;
    return 1;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHex(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn hexValue(c: u8) u32 {
    if (isDigit(c)) return c - '0';
    return (c | 0x20) - 'a' + 10;
}

/// A letter, `_`, or anything non-ASCII. Everything above 0x7f counts without
/// being decoded, which is what lets a class name in another script be one
/// identifier rather than a run of delims.
///
/// NUL counts too, and that is not an oversight either way round: §3.3
/// replaces it with U+FFFD before tokenizing, and U+FFFD is non-ASCII, so a
/// NUL starts an identifier rather than standing as a delim. Since the
/// replacement here happens in `decode` rather than to the source, this is
/// the one place that has to know it.
fn isNameStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c >= 0x80 or c == 0;
}

fn isNameChar(c: u8) bool {
    return isNameStart(c) or isDigit(c) or c == '-';
}

/// Whether a token's text ends inside a hex escape that has not already
/// taken its one whitespace.
///
/// Walked forwards rather than backwards, because a backslash may itself be
/// escaped -- `\\\\41` is a backslash and then the digits `41`, not an escape
/// -- and only a scan from the start can tell which one a given backslash is.
fn endsWithHexEscape(src: []const u8, tok: Token) bool {
    const text = tok.text(src);
    var i: usize = 0;
    var open = false;
    while (i < text.len) {
        if (text[i] != '\\') {
            open = false;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= text.len) return false; // a truncated escape takes nothing
        if (!isHex(text[i])) {
            open = false;
            i += 1;
            continue;
        }
        var digits: usize = 0;
        while (i < text.len and digits < 6 and isHex(text[i])) : (digits += 1) i += 1;
        if (i < text.len and isWhitespace(text[i])) {
            // It already took one, so another cannot be taken.
            i += newlineLen(text, i);
            open = false;
        } else {
            open = true;
        }
    }
    return open;
}

/// Whether `b` written straight after `a` would be read as something else.
///
/// CSS Syntax §9's table, written out. It is longer than it looks because a
/// delimiter carries its own character -- `.` then a number is one number,
/// and `.` then an identifier is two tokens -- and because one of the pairs
/// is the reason this function exists at all: an identifier followed by `(`
/// is a *function*, so a `var()` whose fallback is the bare word `var`,
/// substituted in front of a `(`, builds a live `var(` out of two things
/// that were never one.
///
/// The fuzzer found that one, in `custom.zig`, which was where this lived
/// until something else needed it. It is a fact about two tokens rather than
/// about substitution, so it belongs here -- and a second copy of a table
/// this fiddly is a second copy that can be wrong on its own.
pub fn wouldMerge(
    a_src: []const u8,
    a: Token,
    b_src: []const u8,
    b: Token,
) bool {
    // A hex escape swallows one whitespace character after it -- that is
    // what makes `\66 ill` the four letters `fill` -- so text ending with
    // one welds to a space that follows and eats it. §9's table does not
    // mention it, because §9 writes a value out escaped afresh; anything
    // that puts token *text* back verbatim has to know. The round-trip
    // found it on `\a` followed by a space.
    //
    // Only the name-shaped tokens, and the exclusions are the point. A
    // terminated string ends with its quote and a `function` with its
    // paren, so neither can end inside an escape. A `bad_string` can --
    // and putting a comment after one does not separate it from the
    // newline that ended it, it puts the comment *inside* the string. The
    // fuzzer found that, a minute after this rule was added.
    if (b.tag == .whitespace) return switch (a.tag) {
        .ident, .at_keyword, .hash, .dimension => endsWithHexEscape(a_src, a),
        else => false,
    };

    // `-->` is one token, so a name ending in a hyphen welds to a `>` after
    // it: the identifier `--` and the delimiter `>` become a CDC. §9's
    // table says "ident then CDC", which is the same fact about a pair the
    // *tokenizer* can produce -- and a serializer builds pairs it cannot,
    // which is how this was missed. Erring on a single trailing hyphen
    // rather than working out whether the last one is escaped: a comment
    // written where none was needed changes nothing.
    if (b.tag == .delim and b_src[b.loc.start] == '>') return switch (a.tag) {
        .ident, .at_keyword, .hash, .dimension => std.mem.endsWith(u8, a.text(a_src), "-"),
        else => false,
    };

    // Whitespace on the other side separates whatever is around it, which
    // is the common case and the cheap one.
    if (a.tag == .whitespace) return false;

    const a_char: u8 = if (a.tag == .delim) a_src[a.loc.start] else 0;
    const b_char: u8 = if (b.tag == .delim) b_src[b.loc.start] else 0;

    // What `b` begins with, in the three shapes the table cares about.
    const ident_like = switch (b.tag) {
        .ident, .function, .url, .bad_url => true,
        else => false,
    };
    const numeric = switch (b.tag) {
        .number, .percentage, .dimension => true,
        else => false,
    };
    const hyphen = b_char == '-';

    return switch (a.tag) {
        // The only row with `(` in it: a name welded to a paren is a
        // function.
        .ident => ident_like or numeric or hyphen or b.tag == .cdc or b.tag == .open_paren,
        .at_keyword, .hash, .dimension => ident_like or numeric or hyphen or b.tag == .cdc,
        // A percentage is not a row of its own, because `%` cannot begin
        // anything and so cannot continue into what follows.
        .number => ident_like or numeric or hyphen or b_char == '%' or b.tag == .cdc,
        .delim => switch (a_char) {
            // `#abc` is a hash and `-a` an identifier.
            '#', '-' => ident_like or numeric or hyphen or b.tag == .cdc,
            // `@media` is an at-keyword, which needs a *name* after it --
            // `@5` is a delimiter and a number and stays two tokens.
            '@' => ident_like or hyphen or b.tag == .cdc,
            // `.5` and `+5` are numbers.
            '.', '+' => numeric,
            // `/*` opens a comment, which would swallow what follows.
            '/' => b_char == '*',
            // Not in the table, because `<!--` is one token and never two.
            // Kept because inserting a separator that was not needed is
            // harmless and missing one is not.
            '<' => b_char == '!',
            else => false,
        },
        else => false,
    };
}

// -- tests -------------------------------------------------------------------

/// Every token of `src`, for a test to compare against a list.
fn tags(src: []const u8, out: []Tag) []Tag {
    var t: Tokenizer = .init(src);
    var n: usize = 0;
    while (n < out.len) {
        const tok = t.next();
        if (tok.tag == .eof) break;
        out[n] = tok.tag;
        n += 1;
    }
    return out[0..n];
}

fn expectTags(src: []const u8, want: []const Tag) !void {
    var buf: [64]Tag = undefined;
    try testing.expectEqualSlices(Tag, want, tags(src, &buf));
}

/// The first token of `src`, which is what most of these are about.
fn first(src: []const u8) Token {
    var t: Tokenizer = .init(src);
    return t.next();
}

test "the shapes a stylesheet is made of" {
    try expectTags("rect{fill:red}", &.{ .ident, .open_curly, .ident, .colon, .ident, .close_curly });
    try expectTags("a, b", &.{ .ident, .comma, .whitespace, .ident });
    try expectTags("#id .cls", &.{ .hash, .whitespace, .delim, .ident });
    try expectTags("@media print", &.{ .at_keyword, .whitespace, .ident });
    try expectTags("a > b + c ~ d", &.{
        .ident,      .whitespace, .delim,      .whitespace, .ident,      .whitespace, .delim,
        .whitespace, .ident,      .whitespace, .delim,      .whitespace, .ident,
    });
    try expectTags("<!-- a -->", &.{ .cdo, .whitespace, .ident, .whitespace, .cdc });
    try expectTags("[a=b]", &.{ .open_square, .ident, .delim, .ident, .close_square });
}

test "a comment is consumed where it stands, so `a/**/b` is two identifiers" {
    // Which is the rule that makes the descendant combinator readable: a
    // comment is not whitespace, so it does not join or separate anything.
    try expectTags("a/**/b", &.{ .ident, .ident });
    try expectTags("/* leading */a", &.{.ident});
    try expectTags("a/* trailing */", &.{.ident});
    // An unterminated comment runs to the end, §4.3.2.
    try expectTags("a/* never closed", &.{.ident});
    try expectTags("/**/", &.{});
    // Not every solidus opens one.
    try expectTags("a/b", &.{ .ident, .delim, .ident });
}

test "numbers, and the three tokens they turn into" {
    const src = "1 1.5 1e3 10px 2.5em 50% -3 +4 .5 1E+2 5e-3";
    try expectTags(src, &.{
        .number,    .whitespace, .number,    .whitespace, .number,     .whitespace,
        .dimension, .whitespace, .dimension, .whitespace, .percentage, .whitespace,
        .number,    .whitespace, .number,    .whitespace, .number,     .whitespace,
        .number,    .whitespace, .number,
    });

    // The integer flag is §4.3.12's, and is the difference between `1` and
    // `1.0` where a grammar asks for an integer.
    try testing.expect(first("1").is_integer);
    try testing.expect(first("-7").is_integer);
    try testing.expect(!first("1.0").is_integer);
    try testing.expect(!first("1e3").is_integer);

    try testing.expectEqual(@as(f64, 1.5), first("1.5").number("1.5"));
    try testing.expectEqual(@as(f64, -3), first("-3").number("-3"));
    try testing.expectEqual(@as(f64, 1000), first("1e3").number("1e3"));
    try testing.expectEqual(@as(f64, 10), first("10px").number("10px"));
    try testing.expectEqualStrings("px", first("10px").unit.slice("10px"));
    try testing.expectEqual(@as(f64, 50), first("50%").number("50%"));

    // A `.` or a sign that does not begin a number is a delim, not the start
    // of one -- which is how `+` and `-` stay usable as combinators.
    try expectTags(".", &.{.delim});
    try expectTags("+", &.{.delim});
    try expectTags("+a", &.{ .delim, .ident });
    // `1.5.5` is a number and then a *dimension*, because `.5` starts an
    // identifier as far as §4.3.9 is concerned. Worth pinning: it looks like
    // it should be two numbers and is not.
    try expectTags("1.5.5", &.{ .number, .number });
}

test "a string keeps its own punctuation, which is the bug this fixes" {
    // The declaration splitter read `;` anywhere as the end of a declaration.
    // Here the semicolon is inside one token and cannot be mistaken for one.
    const src = "\"Foo; Bar\"";
    const t = first(src);
    try testing.expectEqual(Tag.string, t.tag);
    try testing.expectEqualStrings("Foo; Bar", t.raw(src));
    try testing.expect(!t.needs_decode);

    try testing.expectEqualStrings("a'b", first("\"a'b\"").raw("\"a'b\""));
    try testing.expectEqualStrings("", first("''").raw("''"));

    // A newline ends a bad-string and is *not* consumed, so the parser sees
    // where the damage stopped. The quote left over at the end opens a string
    // that the source then runs out of, which §4.3.5 makes a plain `string`
    // rather than a second bad one.
    try expectTags("\"a\nb\"", &.{ .bad_string, .whitespace, .ident, .string });
    // Running out is a plain string, §4.3.5 -- and it says so, because its
    // text has an opening quote and no closing one and anything that
    // concatenates token text has to know.
    try testing.expectEqual(Tag.string, first("\"unfinished").tag);
    try testing.expect(first("\"unfinished").unterminated);
    try testing.expect(!first("\"finished\"").unterminated);
    try testing.expect(!first("''").unterminated);
    // The same for a url that the source ran out inside of.
    try testing.expect(first("url(abc").unterminated);
    try testing.expect(!first("url(abc)").unterminated);
}

test "a url keeps its own punctuation too" {
    // The other half of the same bug: every `;` here is inside one token.
    const src = "url(data:image/png;base64,iVBORw0KGgo=)";
    const t = first(src);
    try testing.expectEqual(Tag.url, t.tag);
    try testing.expectEqualStrings("data:image/png;base64,iVBORw0KGgo=", t.raw(src));

    // A *quoted* argument is a function and a string instead, §4.3.4 -- which
    // is what lets a URL contain a paren at all.
    try expectTags("url(\"a(b\")", &.{ .function, .string, .close_paren });
    try expectTags("url('x')", &.{ .function, .string, .close_paren });
    // Whitespace around an unquoted one is trimmed, not kept.
    try testing.expectEqualStrings("a", first("url(  a  )").raw("url(  a  )"));
    try testing.expectEqual(Tag.url, first("url()").tag);
    // And the things that cannot appear unquoted make a bad-url, which
    // consumes to the closing paren so a parser resumes after it.
    try expectTags("url(a\"b) c", &.{ .bad_url, .whitespace, .ident });
    try expectTags("url(a b) c", &.{ .bad_url, .whitespace, .ident });
    // `url` is matched without regard to case, like every keyword.
    try testing.expectEqual(Tag.url, first("URL(x)").tag);
}

test "a hash knows whether it could be an id" {
    // `#logo` can select; `#0ff`, which is a perfectly good colour, cannot.
    try testing.expect(first("#logo").is_id);
    try testing.expect(first("#-a").is_id);
    try testing.expect(!first("#0ff").is_id);
    try testing.expect(!first("#123").is_id);
    try testing.expectEqualStrings("logo", first("#logo").raw("#logo"));
    // A `#` with nothing a name can start with is a delim, which is what
    // keeps it from swallowing the paren in `url(#g)`.
    try expectTags("#", &.{.delim});
    try expectTags("# a", &.{ .delim, .whitespace, .ident });
}

test "an escape is found, flagged, and decoded on request" {
    // The flag is the contract: an identifier almost never needs decoding, so
    // the common path stays a slice of the source, and code that compares
    // without checking the flag is code that will fail to match `\66 ill`.
    try testing.expect(!first("fill").needs_decode);

    var buf: [64]u8 = undefined;
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "\\66 ill", .want = "fill" }, // the space belongs to the escape
        .{ .src = "\\66ill", .want = "fill" }, // six digits max, so `66ill` is not one escape
        .{ .src = "\\-a", .want = "-a" },
        .{ .src = "a\\-b", .want = "a-b" },
        .{ .src = "\\@media", .want = "@media" }, // an escaped `@` is just a name
        .{ .src = "\\000041", .want = "A" },
        .{ .src = "\\4E2D", .want = "中" },
    };
    for (cases) |c| {
        const t = first(c.src);
        try testing.expectEqual(Tag.ident, t.tag);
        try testing.expect(t.needs_decode);
        try testing.expectEqualStrings(c.want, try decode(c.src, t.value, &buf));
    }

    // An escape that is out of range, or a surrogate, or zero, is U+FFFD --
    // and so is a bare NUL, which is the other thing that sets the flag.
    for ([_][]const u8{ "\\0", "\\110000", "\\D800" }) |src| {
        try testing.expectEqualStrings("\u{FFFD}", try decode(src, first(src).value, &buf));
    }
    const nul = "a\x00b";
    try testing.expect(first(nul).needs_decode);
    try testing.expectEqualStrings("a\u{FFFD}b", try decode(nul, first(nul).value, &buf));

    // And a NUL *starting* a token is an identifier, not a delim, because
    // §3.3 turns it into U+FFFD before §4 ever sees it and U+FFFD is an
    // ident-start code point. This looks like a detail and is the difference
    // between `\x00 { }` being a rule and being three pieces of rubbish.
    try expectTags("\x00", &.{.ident});
    try expectTags("\x00b", &.{.ident});
    try testing.expectEqualStrings("\u{FFFD}b", try decode("\x00b", first("\x00b").value, &buf));

    // A buffer too small says so rather than truncating.
    var tiny: [1]u8 = undefined;
    try testing.expectError(error.NoSpace, decode("\\4E2D", first("\\4E2D").value, &tiny));
}

test "a malformed UTF-8 sequence cannot hide a NUL inside a name" {
    // `\xf0` is a lead byte claiming four bytes, and what follows it is not a
    // valid sequence. Stepping over the length it claims walks straight past
    // the NUL at the fourth byte -- so the token came back saying it needed
    // no decoding while holding one, and every slice taken on the strength of
    // that flag would have carried the NUL through untouched.
    //
    // The fuzzer found this; it is not a shape anyone writes on purpose, and
    // it arrives the moment a stylesheet is read from somewhere that is not a
    // text editor.
    const src = "\xf0\xfb\xa4\x00\x92";
    const t = first(src);
    try testing.expectEqual(Tag.ident, t.tag);
    try testing.expect(t.needs_decode);
    try testing.expectEqualStrings(src, t.text(src));

    // A *valid* sequence is still taken whole, which is the thing the naive
    // version got right and must not be lost.
    try expectTags("中文", &.{.ident});
    try testing.expectEqualStrings("中文", first("中文").raw("中文"));
    try testing.expect(!first("中文").needs_decode);

    // And a lone lead byte at the very end does not read past it.
    try expectTags("a\xf0", &.{.ident});
    try expectTags("\xf0", &.{.ident});
}

test "a name can be compared without a buffer to decode it into" {
    // `find` in `declaration.zig` has no allocator, so it cannot decode a
    // property name before comparing it. `eqlDecoded` decodes as it compares
    // instead, and stops at the first byte that differs.
    const cases = [_]struct { src: []const u8, want: []const u8, eq: bool }{
        .{ .src = "fill", .want = "fill", .eq = true },
        .{ .src = "\\66 ill", .want = "fill", .eq = true },
        .{ .src = "f\\69 ll", .want = "fill", .eq = true },
        .{ .src = "\\66\\69\\6C\\6C", .want = "fill", .eq = true },
        .{ .src = "\\67 ill", .want = "fill", .eq = false },
        // A decoded name longer or shorter than what it is compared against
        // is not equal, and neither runs off the end of the other.
        .{ .src = "fillx", .want = "fill", .eq = false },
        .{ .src = "fil", .want = "fill", .eq = false },
        .{ .src = "\\4E2D", .want = "fill", .eq = false },
        .{ .src = "\\4E2D", .want = "中", .eq = true },
        .{ .src = "a", .want = "", .eq = false },
    };
    for (cases) |c| {
        const t = first(c.src);
        try testing.expectEqual(c.eq, eqlDecoded(c.src, t.value, c.want, .exact));
    }

    // Folding is the caller's choice, because the two things this is used for
    // want different answers: a property name is matched with regard to case
    // here, and `!important` is not.
    const up = "IMPORTANT";
    try testing.expect(eqlDecoded(up, first(up).value, "important", .ascii));
    try testing.expect(!eqlDecoded(up, first(up).value, "important", .exact));

    // An empty span is only equal to an empty string.
    const empty: Span = .{ .start = 0, .end = 0 };
    try testing.expect(eqlDecoded("abc", empty, "", .exact));
    try testing.expect(!eqlDecoded("abc", empty, "a", .exact));
}

test "an identifier may begin with a hyphen, and `--` is a custom property" {
    try expectTags("-webkit-box", &.{.ident});
    try expectTags("--brand", &.{.ident});
    try testing.expectEqualStrings("--brand", first("--brand").raw("--brand"));
    // A lone `-` is a delim; so is `-` before something that cannot continue
    // a name.
    try expectTags("-", &.{.delim});
    try expectTags("- a", &.{ .delim, .whitespace, .ident });
    // But `-->` is the CDC, which wins over both.
    try expectTags("-->", &.{.cdc});
}

test "a function is an identifier welded to its paren" {
    try expectTags("rgb(1,2,3)", &.{
        .function, .number, .comma, .number, .comma, .number, .close_paren,
    });
    try testing.expectEqualStrings("rgb", first("rgb(1)").raw("rgb(1)"));
    // A space between them makes it two tokens, which is why `rgb (1)` is not
    // a function call.
    try expectTags("rgb (1)", &.{ .ident, .whitespace, .open_paren, .number, .close_paren });
}

test "every newline spelling is one newline" {
    // §3.3 asks for the source to be normalised first. There is no allocator
    // to normalise it into, so it is done where it is read instead -- and a
    // CRLF has to count once, or the escape that swallows one trailing space
    // would swallow half of it.
    try expectTags("a\r\nb", &.{ .ident, .whitespace, .ident });
    try expectTags("a\rb", &.{ .ident, .whitespace, .ident });
    try expectTags("a\x0cb", &.{ .ident, .whitespace, .ident });
    var t: Tokenizer = .init("a\r\n\r\nb");
    _ = t.next();
    try testing.expectEqual(Tag.whitespace, t.next().tag);
    try testing.expectEqual(Tag.ident, t.next().tag);

    var buf: [8]u8 = undefined;
    const src = "\\41\r\nb";
    try testing.expectEqualStrings("Ab", try decode(src, first(src).value, &buf));
}

test "the stream ends, and keeps ending" {
    var t: Tokenizer = .init("a");
    try testing.expectEqual(Tag.ident, t.next().tag);
    // A loop that forgets to stop spins rather than reading past the end.
    for (0..4) |_| try testing.expectEqual(Tag.eof, t.next().tag);

    var empty: Tokenizer = .init("");
    try testing.expectEqual(Tag.eof, empty.next().tag);
}

test "every token covers its own bytes, and they cover the source" {
    // The invariant the fuzz target leans on, and the one a span-based
    // tokenizer most needs: no byte is read twice and none is skipped, so a
    // parser that concatenates `loc` gets the source back.
    const sources = [_][]const u8{
        "rect{fill:red}",
        "@media(min-width:1px){a{b:c}}",
        "url(data:a;base64,b) '\\41' 1.5e3px --x #0ff <!-- -->",
        "a/**/b/* unterminated",
        "\"bad\nstring\" url(a\"b) \\",
        "",
    };
    for (sources) |src| {
        var t: Tokenizer = .init(src);
        var at: usize = 0;
        while (true) {
            const tok = t.next();
            if (tok.tag == .eof) break;
            // A comment is consumed rather than emitted, so a token may begin
            // after where the last one ended -- but never before it, and
            // never beyond the end.
            try testing.expect(tok.loc.start >= at);
            try testing.expect(tok.loc.end <= src.len);
            try testing.expect(tok.loc.end > tok.loc.start);
            // The meaningful part is inside the whole.
            try testing.expect(tok.value.start >= tok.loc.start);
            try testing.expect(tok.value.end <= tok.loc.end);
            try testing.expect(tok.value.end >= tok.value.start);
            at = tok.loc.end;
        }
        // Every byte is accounted for -- but by the *tokenizer*, not
        // necessarily by a token, because a comment is consumed without
        // producing one. `a/* unterminated` ends with nine bytes no token
        // covers, and that is correct rather than a gap.
        try testing.expectEqual(src.len, t.pos);
    }
}

test "§3.3's preprocessing is still in force inside §4's rules" {
    // A NUL becomes U+FFFD *before* anything in §4 looks at the input, and
    // three places here were reading the byte instead. Servo's corpus found
    // all three, which is what an implementation written from the same
    // reading of the specification as its tests will not.
    // An escaped NUL is an escaped replacement character.
    {
        var buf: [16]u8 = undefined;
        const src = "\\\x00red";
        var t: Tokenizer = .init(src);
        const tok = t.next();
        try testing.expectEqual(Tag.ident, tok.tag);
        try testing.expectEqualStrings("\u{FFFD}red", try decode(src, tok.value, &buf));
    }

    // A NUL in a url is an ordinary character, not one of §4.3.6's
    // non-printables -- the range starts at U+0000 and nothing is there.
    {
        var buf: [16]u8 = undefined;
        const src = "url(\x00a)";
        var t: Tokenizer = .init(src);
        const tok = t.next();
        try testing.expectEqual(Tag.url, tok.tag);
        try testing.expectEqualStrings("\u{FFFD}a", try decode(src, tok.value, &buf));
    }
}

test "a backslash the source ran out after" {
    var buf: [16]u8 = undefined;

    // In an identifier it is a valid escape -- §4.3.8 asks only whether the
    // *second* code point is a newline, and at the end there is none -- so
    // §4.3.7 answers U+FFFD.
    {
        const src = "ab\\";
        var t: Tokenizer = .init(src);
        const tok = t.next();
        try testing.expectEqual(Tag.ident, tok.tag);
        try testing.expectEqualStrings("ab\u{FFFD}", try decode(src, tok.value, &buf));
        try testing.expectEqual(Tag.eof, t.next().tag);
    }

    // In a string it is nothing at all: §4.3.5 says so in as many words,
    // and it is the one place a truncated escape is not U+FFFD.
    {
        const src = "\"ab\\";
        var t: Tokenizer = .init(src);
        const tok = t.next();
        try testing.expectEqual(Tag.string, tok.tag);
        try testing.expect(tok.unterminated);
        try testing.expectEqualStrings("ab", try decode(src, tok.value, &buf));
    }
}

test "a backslash before a newline continues a string" {
    // §4.3.5's line continuation, which the decoder had never met because
    // it was written for names -- and a name ends before such a backslash,
    // so the case could not arise there. A long quoted value broken across
    // lines is the ordinary way to write one.
    var buf: [32]u8 = undefined;
    const src = "\"one\\\ntwo\\\r\nthree\"";
    var t: Tokenizer = .init(src);
    const tok = t.next();
    try testing.expectEqual(Tag.string, tok.tag);
    try testing.expectEqualStrings("onetwothree", try decode(src, tok.value, &buf));
}
