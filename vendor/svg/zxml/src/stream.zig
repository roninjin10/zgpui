// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
//
// SPDX-License-Identifier: MIT

//! A pull parser over a `std.Io.Reader`, for a document that is not, or should
//! not be, in memory all at once.
//!
//! It is `Reader` with something else feeding it: the same tokenizer runs over
//! whatever the `Io.Reader` has buffered, and when a token runs off the end of
//! that, more is read and the token is tried again. So the two cannot disagree
//! about a document. What differs is what an event can borrow:
//!
//! - **Every slice in an event is valid only until the next call to `next`.**
//!   The bytes live in the `Io.Reader`'s buffer, which the next call reuses.
//!   `Reader` makes that promise only for `Element.attributes`.
//! - **A run of character data may arrive as several consecutive `.text` or
//!   `.cdata` events** when it is longer than the buffer. A piece never ends
//!   inside an entity reference, a CRLF or a UTF-8 sequence, so each can be
//!   decoded on its own; `textAlloc` joins them without being told.
//! - **Every other token has to fit in the buffer** -- a start tag with all its
//!   attributes, a comment, a processing instruction, the document type
//!   declaration -- or `next` returns `error.TokenTooLong`.
//!
//! The open elements, which `Reader` borrows from the document, and the
//! document type declaration that the declarations borrow from, are copied
//! with the allocator given to `init`. Nothing else is allocated.
//!
//! A document in any other encoding is decoded to UTF-8 on the way in, with
//! zig-charset, after the same detection `toUtf8` does -- so a stream yields
//! exactly what `Reader` yields for `toUtf8` of the same bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const charset = @import("charset");

const xml = @import("root.zig");
const shared = @import("content.zig");

const Reader = xml.Reader;
const Event = xml.Event;
const Dtd = xml.Dtd;
const EntityPolicy = xml.EntityPolicy;
const max_depth = xml.max_depth;

pub const Error = xml.Error || Allocator.Error || error{
    /// The underlying `Io.Reader` failed; it holds the reason.
    ReadFailed,
    /// A token other than character data is longer than the buffer of the
    /// `Io.Reader`. A bigger buffer is the cure.
    TokenTooLong,
};

pub const StreamReader = struct {
    gpa: Allocator,
    /// The reader handed to `init`.
    raw: *Io.Reader,
    /// What the tokenizer reads: `raw`, or `transcoder` decoding it.
    source: *Io.Reader,
    transcoder: ?Transcoder,
    /// How much of `source`'s buffer has to be free for reading more to make
    /// progress; see `full`.
    slack: usize,
    started: bool,
    /// The tokenizer, pointed at `source`'s buffered bytes on every call.
    core: Reader,
    options: Options,
    /// How much of `source`'s buffer the event last returned took up. It is
    /// consumed at the start of the next call, not the end of this one, which
    /// is what keeps that event's slices valid in the meantime.
    consumed: usize,
    /// Bytes of the document consumed so far, counted after any byte order
    /// mark and after transcoding: where the next event starts. It means what
    /// `Reader.pos` means.
    pos: u64,
    /// Inside a CDATA section longer than the buffer, whose opening has been
    /// reported and whose `]]>` has not.
    in_cdata: bool,
    /// The names of the open elements, end to end; `core.stack` points into
    /// this rather than into a buffer that is about to be reused.
    names: std.ArrayList(u8),
    name_ends: [max_depth]usize,
    /// How long `names` is to be once the `end_element` just returned, whose
    /// name may be in it, has been read.
    names_len: ?usize,
    /// The copy of the document type declaration the declarations borrow from.
    doctype: ?[]u8,

    /// The smallest buffer the `Io.Reader` may have. Long enough for every
    /// token that has a fixed opening, with room to make progress past it.
    pub const min_buffer_len = 64;

    pub const Options = struct {
        /// Read the internal subset of the `<!DOCTYPE>` and use what it
        /// declares, as `Reader.initDtd` does. Off, the document type is an
        /// opaque token, as with `Reader.init`.
        dtd: bool = false,
        /// With `dtd`: resolve the general entities it declares.
        entities: bool = true,
        /// With `dtd`: supply the attribute values it defaults.
        defaults: bool = true,
    };

    /// A reader of the document `in` produces. `in`'s buffer must be at least
    /// `min_buffer_len` bytes, and is the limit on the length of a token.
    ///
    /// Nothing is read until the first `next`, and the reader must not be
    /// moved once that has been called: it hands out pointers into itself.
    pub fn init(gpa: Allocator, in: *Io.Reader, options: Options) StreamReader {
        std.debug.assert(in.buffer.len >= min_buffer_len);
        var core: Reader = .init("");
        core.more = true;
        core.options = .{ .entities = options.entities, .defaults = options.defaults };
        return .{
            .gpa = gpa,
            .raw = in,
            .source = in,
            .transcoder = null,
            .slack = 1,
            .started = false,
            .core = core,
            .options = options,
            .consumed = 0,
            .pos = 0,
            .in_cdata = false,
            .names = .empty,
            .name_ends = undefined,
            .names_len = null,
            .doctype = null,
        };
    }

    pub fn deinit(s: *StreamReader) void {
        s.core.deinit();
        if (s.doctype) |body| s.gpa.free(body);
        s.doctype = null;
        s.names.deinit(s.gpa);
        if (s.transcoder) |t| s.gpa.free(t.interface.buffer);
        s.transcoder = null;
    }

    /// The nesting level after the most recent event, as `Reader.depth`.
    pub fn depth(s: *const StreamReader) usize {
        return s.core.depth;
    }

    /// What the document's own `<!DOCTYPE>` declared, once it has been read,
    /// as `Reader.dtd`. Null before that, and without `Options.dtd`.
    pub fn dtd(s: *const StreamReader) ?*const Dtd {
        return if (s.core.dtd) |*declarations| declarations else null;
    }

    /// `policy` with the document's own declarations added, as
    /// `Reader.entityPolicy`.
    pub fn entityPolicy(s: *const StreamReader, policy: EntityPolicy) EntityPolicy {
        return s.core.entityPolicy(policy);
    }

    /// The next event, or `.eof` once the document is exhausted. The slices in
    /// it are valid until the next call.
    pub fn next(s: *StreamReader) Error!Event {
        if (!s.started) try s.start();
        s.source.toss(s.consumed);
        s.consumed = 0;
        if (s.names_len) |len| s.names.shrinkRetainingCapacity(len);
        s.names_len = null;

        if (s.in_cdata) {
            if (try s.continueCdata()) |event| return event;
        }

        while (true) {
            s.core.src = s.source.buffered();
            s.core.pos = 0;
            const event = s.core.nextToken() catch |err| switch (err) {
                error.NeedMore => {
                    if (s.full()) return s.split();
                    try s.fill();
                    continue;
                },
                else => |e| return e,
            };
            try s.track(event);
            s.take(s.core.pos);
            return event;
        }
    }

    /// Consumes the rest of the element whose `start_element` was just
    /// returned, including its `end_element`, as `Reader.skipElement`.
    pub fn skipElement(s: *StreamReader) Error!void {
        return shared.skipElementOf(s);
    }

    /// The text of the element whose `start_element` was just returned, as
    /// `Reader.textAlloc`. Text that arrived in pieces comes back whole.
    pub fn textAlloc(s: *StreamReader, gpa: Allocator, policy: EntityPolicy) ![]u8 {
        return shared.textAllocOf(s, gpa, policy);
    }

    /// Like `textAlloc`, but with surrounding whitespace removed.
    pub fn trimmedTextAlloc(s: *StreamReader, gpa: Allocator, policy: EntityPolicy) ![]u8 {
        return shared.trimmedTextAllocOf(s, gpa, policy);
    }

    /// Works out the encoding as `xml.sniffEncoding` does, steps over a byte
    /// order mark, and puts a decoder between `raw` and the tokenizer if the
    /// bytes are not UTF-8 already.
    fn start(s: *StreamReader) Error!void {
        s.started = true;
        while (!canSniff(s.raw.buffered())) {
            if (s.raw.buffer.len == s.raw.bufferedLen()) break;
            s.raw.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.ReadFailed,
            };
        }
        const head = s.raw.buffered();
        // An encoding the standard does not know is passed through as it is,
        // the same as `toUtf8` does.
        const encoding = xml.sniffEncoding(head) orelse .utf8;
        if (charset.bom.sniff(head)) |marked| s.raw.toss(charset.bom.length(marked));
        if (encoding == .utf8) return;

        const buffer = try s.gpa.alloc(u8, 2 * s.raw.buffer.len + Transcoder.min_room);
        s.transcoder = .init(s.raw, encoding, buffer);
        s.source = &s.transcoder.?.interface;
        s.slack = Transcoder.min_room;
    }

    /// Whether `bytes` holds enough of the start of the document to say what
    /// its encoding is.
    fn canSniff(bytes: []const u8) bool {
        // A byte order mark, or `<?` in UTF-16, can take four bytes to see.
        if (bytes.len < 4) return false;
        if (charset.bom.sniff(bytes) != null) return true;
        const decl = "<?xml";
        const n = @min(bytes.len, decl.len);
        if (!std.mem.eql(u8, bytes[0..n], decl[0..n])) return true;
        if (bytes.len < decl.len) return false;
        return std.mem.indexOf(u8, bytes, "?>") != null;
    }

    /// True when the buffer cannot take enough more to make progress, so a
    /// token that still does not fit never will. The slack is one byte, or
    /// the room a decoder needs to be handed any input at all.
    fn full(s: *const StreamReader) bool {
        return s.source.buffer.len - s.source.bufferedLen() < s.slack;
    }

    fn fill(s: *StreamReader) Error!void {
        s.source.fillMore() catch |err| switch (err) {
            // Whatever is buffered is now the whole of the rest, and the
            // tokenizer reports it exactly as `Reader` would.
            error.EndOfStream => s.core.more = false,
            error.ReadFailed => return error.ReadFailed,
        };
    }

    fn take(s: *StreamReader, n: usize) void {
        s.consumed = n;
        s.pos += n;
    }

    /// Reports as much of an over-long run of character data as can safely be
    /// reported alone. Anything else that does not fit is an error.
    fn split(s: *StreamReader) Error!Event {
        const bytes = s.source.buffered();
        if (bytes[0] != '<') {
            const cut = textCut(bytes);
            if (cut == 0) return error.TokenTooLong;
            s.take(cut);
            return .{ .text = bytes[0..cut] };
        }
        const open = "<![CDATA[";
        if (std.mem.startsWith(u8, bytes, open)) {
            const content = bytes[open.len..];
            const cut = cdataCut(content);
            s.in_cdata = true;
            s.take(open.len + cut);
            return .{ .cdata = content[0..cut] };
        }
        return error.TokenTooLong;
    }

    /// The next piece of a CDATA section `split` started, or null if all that
    /// was left of it was the `]]>`.
    fn continueCdata(s: *StreamReader) Error!?Event {
        while (true) {
            const bytes = s.source.buffered();
            if (std.mem.indexOf(u8, bytes, "]]>")) |end| {
                s.in_cdata = false;
                if (end == 0) {
                    s.source.toss("]]>".len);
                    s.pos += "]]>".len;
                    return null;
                }
                s.take(end + "]]>".len);
                return .{ .cdata = bytes[0..end] };
            }
            if (!s.core.more) return error.InvalidCdata;
            if (s.full()) {
                const cut = cdataCut(bytes);
                s.take(cut);
                return .{ .cdata = bytes[0..cut] };
            }
            try s.fill();
        }
    }

    /// Keeps the bookkeeping that cannot borrow from the buffer: the names of
    /// the open elements, and the document type declaration.
    fn track(s: *StreamReader, event: Event) Error!void {
        switch (event) {
            .start_element => |e| {
                const d = s.core.depth;
                const start_at = s.names.items.len;
                const before = s.names.items.ptr;
                try s.names.appendSlice(s.gpa, e.name);
                s.name_ends[d - 1] = s.names.items.len;
                if (s.names.items.ptr != before) {
                    // The names moved; every open element's slice has to
                    // follow them.
                    for (0..d - 1) |i| {
                        const from = if (i == 0) 0 else s.name_ends[i - 1];
                        s.core.stack[i] = s.names.items[from..s.name_ends[i]];
                    }
                }
                s.core.stack[d - 1] = s.names.items[start_at..];
                if (s.core.pending_end != null) s.core.pending_end = s.core.stack[d - 1];
            },
            // Not yet: the name of a self-closing element is handed out from
            // `names`, and has to stay good until the next call.
            .end_element => s.names_len = if (s.core.depth == 0) 0 else s.name_ends[s.core.depth - 1],
            .doctype => |body| if (s.options.dtd and s.core.dtd == null) {
                const copy = try s.gpa.dupe(u8, body);
                errdefer s.gpa.free(copy);
                s.core.dtd = try Dtd.parse(s.gpa, copy);
                s.doctype = copy;
            },
            else => {},
        }
    }
};

/// How much of a buffer full of text can be reported on its own: everything
/// but an entity reference that may not have ended, a CR whose LF may be next,
/// and a UTF-8 sequence that has not finished arriving. Zero when there is no
/// such place.
fn textCut(bytes: []const u8) usize {
    var cut = utf8End(bytes);
    // `&` up to `;` is what the decoder reads as one reference. If nothing
    // after the last `&` stops a name, the `;` may be still to come, and the
    // reference has to wait for it. If something does, the reference cannot
    // resolve whether it is cut or not.
    if (std.mem.findScalarLast(u8, bytes[0..cut], '&')) |amp| {
        if (std.mem.findAny(u8, bytes[amp + 1 .. cut], ";&" ++ xml.whitespace) == null) cut = amp;
    }
    // CRLF decodes to one line end, and each half decoded alone to two.
    if (cut > 0 and bytes[cut - 1] == '\r') cut -= 1;
    return cut;
}

/// How much of a buffer of CDATA content can be reported now: all but the last
/// two bytes, which may be the start of `]]>`, and any unfinished UTF-8.
fn cdataCut(content: []const u8) usize {
    return utf8End(content[0 .. content.len - 2]);
}

/// The length of the longest prefix of `bytes` that does not end partway
/// through a UTF-8 sequence. Bytes that are not UTF-8 at all are left alone:
/// what to make of them is not this function's business.
fn utf8End(bytes: []const u8) usize {
    var i = bytes.len;
    while (i > 0 and bytes.len - i < 4) {
        i -= 1;
        const c = bytes[i];
        if (c & 0xC0 == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(c) catch return bytes.len;
        return if (bytes.len - i >= need) bytes.len else i;
    }
    return bytes.len;
}

/// An `Io.Reader` that decodes what another one reads into UTF-8.
const Transcoder = struct {
    in: *Io.Reader,
    decoder: charset.Decoder,
    finished: bool,
    interface: Io.Reader,

    /// UTF-8 bytes per input byte, at most: no character takes more than
    /// three for each byte of its encoded form, and neither does the U+FFFD
    /// a bad byte becomes.
    const expansion = 4;
    /// Room for what a decoder was holding from the last call -- the start of
    /// a character it could not finish -- which may come out as replacements
    /// in this one.
    const margin = 64;
    /// The least room worth calling the decoder with: enough for one byte of
    /// input.
    const min_room = margin + expansion;

    fn init(in: *Io.Reader, encoding: charset.Encoding, buffer: []u8) Transcoder {
        return .{
            .in = in,
            .decoder = .init(encoding, .{}),
            .finished = false,
            .interface = .{
                .vtable = &.{ .stream = stream, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    // Both write straight into the buffer and report nothing written to
    // `data` or `w`, which the interface allows and which is all a
    // `StreamReader` asks of it.
    fn readVec(r: *Io.Reader, _: [][]u8) Io.Reader.Error!usize {
        try transcode(r);
        return 0;
    }

    fn stream(r: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
        try transcode(r);
        return 0;
    }

    fn transcode(r: *Io.Reader) Io.Reader.Error!void {
        const t: *Transcoder = @alignCast(@fieldParentPtr("interface", r));
        if (r.buffer.len - r.end < min_room and r.seek > 0) {
            const data = r.buffer[r.seek..r.end];
            @memmove(r.buffer[0..data.len], data);
            r.seek = 0;
            r.end = data.len;
        }
        const room = r.buffer.len - r.end;
        if (room < min_room) return;
        if (t.finished) return error.EndOfStream;

        var out: Io.Writer = .fixed(r.buffer[r.end..]);
        defer r.end += out.end;
        const input = t.in.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                // A character left half-read at the end becomes U+FFFD.
                t.finished = true;
                t.decoder.finish(&out) catch |e| return decodeFailed(e);
                if (out.end == 0) return error.EndOfStream;
                return;
            },
            error.ReadFailed => |e| return e,
        };
        // Only as much input as is sure to fit once decoded.
        const n = @min(input.len, (room - margin) / expansion);
        t.decoder.decode(input[0..n], &out) catch |e| return decodeFailed(e);
        t.in.toss(n);
    }

    fn decodeFailed(err: charset.Decoder.Error) Io.Reader.Error {
        return switch (err) {
            // Only `.fatal` reports a bad byte; the default is to replace it.
            error.InvalidByteSequence => unreachable,
            // The input was cut to fit. If the bound above is ever wrong,
            // this is a failed read rather than a crash.
            error.WriteFailed => error.ReadFailed,
        };
    }
};

// -- Tests -------------------------------------------------------------------

const testing = std.testing;

/// A transcript of the events a reader produced, in which consecutive text,
/// and consecutive CDATA, are one entry: a `StreamReader` may deliver either
/// in pieces, and the pieces are not the point.
///
/// Text is recorded decoded, a piece at a time, which is what makes the
/// pieces' boundaries the point after all: a cut through a reference or a
/// CRLF decodes differently from the whole, and shows up here. It is decoded
/// without the document's declarations, whose expansion is budgeted per call
/// and so would differ for a reason that has nothing to do with the cut.
const Transcript = struct {
    out: std.ArrayList(u8) = .empty,
    run: enum { none, text, cdata } = .none,
    /// Where the current run of character data started, so that an error can
    /// take back a run the document never finished.
    run_start: usize = 0,

    fn deinit(t: *Transcript, gpa: Allocator) void {
        t.out.deinit(gpa);
    }

    fn event(t: *Transcript, gpa: Allocator, e: Event, d: usize) !void {
        switch (e) {
            .text, .cdata => |bytes| {
                const kind: @TypeOf(t.run) = if (e == .text) .text else .cdata;
                if (t.run != kind) {
                    t.run_start = t.out.items.len;
                    try t.out.appendSlice(gpa, if (kind == .text) "\nT " else "\nC ");
                    t.run = kind;
                }
                if (kind == .text) {
                    try xml.decodeAppend(gpa, &t.out, bytes, .lenient, .text);
                } else {
                    try t.out.appendSlice(gpa, bytes);
                }
                return;
            },
            else => t.run = .none,
        }
        switch (e) {
            .declaration => |decl| try t.out.print(gpa, "\nD {?s} {?s} {?s}", .{
                decl.version, decl.encoding, decl.standalone,
            }),
            .doctype => |body| try t.out.print(gpa, "\nY {s}", .{body}),
            .start_element => |el| {
                try t.out.print(gpa, "\nS{d} {s}{s}", .{ d, el.name, if (el.self_closing) "/" else "" });
                for (el.attributes) |a| try t.out.print(gpa, " {s}{s}={s}", .{
                    if (a.defaulted) "*" else "", a.name, a.raw_value,
                });
            },
            .end_element => |name| try t.out.print(gpa, "\nE{d} {s}", .{ d, name }),
            .comment => |c| try t.out.print(gpa, "\n! {s}", .{c}),
            .pi => |pi| try t.out.print(gpa, "\nP {s} {s}", .{ pi.target, pi.data }),
            .eof => try t.out.appendSlice(gpa, "\n$"),
            .text, .cdata => unreachable,
        }
    }

    /// Records the error, taking back an unfinished run of character data:
    /// `Reader` reports the text before a truncation and a `StreamReader`
    /// splitting a long CDATA section reports some of it, and neither is
    /// wrong.
    fn fail(t: *Transcript, gpa: Allocator, err: anyerror) !void {
        if (t.run != .none) t.out.shrinkRetainingCapacity(t.run_start);
        t.run = .none;
        try t.out.print(gpa, "\nX {t}", .{err});
    }
};

fn transcribe(gpa: Allocator, t: *Transcript, r: anytype) !void {
    while (true) {
        const e = r.next() catch |err| {
            if (err == error.TokenTooLong) return err;
            return t.fail(gpa, err);
        };
        const d = if (@TypeOf(r) == *Reader) r.depth else r.depth();
        try t.event(gpa, e, d);
        if (e == .eof) return;
    }
}

fn transcribeWhole(gpa: Allocator, doc: []const u8, options: StreamReader.Options) !Transcript {
    const utf8 = try xml.toUtf8(gpa, doc);
    // `toUtf8` hands back a slice of `doc` unless it had to transcode.
    const borrowed = @intFromPtr(utf8.ptr) >= @intFromPtr(doc.ptr) and
        @intFromPtr(utf8.ptr) <= @intFromPtr(doc.ptr) + doc.len;
    defer if (!borrowed) gpa.free(utf8);
    var r: Reader = if (options.dtd)
        .initDtd(gpa, utf8, .{ .entities = options.entities, .defaults = options.defaults })
    else
        .init(utf8);
    defer r.deinit();
    var t: Transcript = .{};
    errdefer t.deinit(gpa);
    try transcribe(gpa, &t, &r);
    return t;
}

/// The transcript of `doc` read as a stream through a buffer of `size` bytes,
/// arriving `chunk` bytes at a time; null if a token did not fit.
fn transcribeStream(
    gpa: Allocator,
    doc: []const u8,
    options: StreamReader.Options,
    size: usize,
    chunk: usize,
) !?Transcript {
    const buffer = try gpa.alloc(u8, size);
    defer gpa.free(buffer);
    var in: std.testing.Reader = .init(buffer, &.{.{ .buffer = doc }});
    in.artificial_limit = .limited(chunk);
    var s: StreamReader = .init(gpa, &in.interface, options);
    defer s.deinit();
    var t: Transcript = .{};
    errdefer t.deinit(gpa);
    transcribe(gpa, &t, &s) catch |err| switch (err) {
        error.TokenTooLong => {
            t.deinit(gpa);
            return null;
        },
        else => |e| return e,
    };
    return t;
}

/// Reads `doc` whole and as a stream, through buffers from the smallest
/// allowed up, and fails unless every stream says what the whole read said.
fn expectSameAsWhole(doc: []const u8, options: StreamReader.Options) !void {
    const gpa = testing.allocator;
    var whole = try transcribeWhole(gpa, doc, options);
    defer whole.deinit(gpa);
    for ([_]usize{ 64, 65, 67, 100, 128, 4096 }) |size| {
        for ([_]usize{ 1, 3, 64, 1 << 20 }) |chunk| {
            var t = try transcribeStream(gpa, doc, options, size, chunk) orelse {
                // Only a buffer smaller than the document can be too small.
                try testing.expect(size < doc.len);
                continue;
            };
            defer t.deinit(gpa);
            testing.expectEqualStrings(whole.out.items, t.out.items) catch |err| {
                std.debug.print("buffer {d}, chunk {d}\n", .{ size, chunk });
                return err;
            };
        }
    }
}

/// `s` written out `n` times.
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        @setEvalBranchQuota(10 * n);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        break :blk &final;
    };
}

const sample_documents = [_][]const u8{
    "",
    "<a/>",
    "<a>text</a>",
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<root a="1" b='two'>hello<child/></root>
    ,
    \\<!DOCTYPE nzb PUBLIC "-//newzBin//DTD NZB 1.1//EN" "http://www.newzbin.com/DTD/nzb/nzb-1.1.dtd">
    \\<?php echo "hi"; ?>
    \\<a><!-- note --><![CDATA[ raw & <text> ]]></a>
    ,
    \\<?xml version="1.0"?>
    \\<!--Generated by Site-Server v@build.version@
    \\--><rss/>
    \\<!-- trailing -->
    ,
    "\xEF\xBB\xBF<a>after a byte order mark</a>",
    "<a>x" ++ repeat("\r\n", 100) ++ "</a>",
    "<a>" ++ repeat("\r\n", 100) ++ "</a>",
    "<a>CRLF\r\nline\r\nends\r\n repeated\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n</a>",
    "<a>" ++ repeat("caf\xC3\xA9 \xE2\x80\x94 \xF0\x9F\x98\x80 ", 12) ++ "</a>",
    "<a>" ++ repeat("x &amp; y &#233; z &unknown; &bare ", 10) ++ "</a>",
    "<a>" ++ repeat("&amp;&lt;&gt;&quot;&apos;&#x1F600;", 20) ++ "</a>",
    "<a><![CDATA[" ++ repeat("]] ]]] ]>", 30) ++ "]]></a>",
    "<a><![CDATA[" ++ repeat("caf\xC3\xA9 ", 40) ++ "]]><![CDATA[]]><![CDATA[x]]></a>",
    "<a><![CDATA[" ++ repeat("y", 62) ++ "]]></a>",
    "<a><![CDATA[" ++ repeat("y", 61) ++ "]]></a>",
    "<a><![CDATA[" ++ repeat("y", 63) ++ "]]></a>",
    repeat("<deep>", 40) ++ "<x/>" ++ repeat("</deep>", 40),
    "<" ++ repeat("n", 30) ++ "><" ++ repeat("m", 30) ++ "/><" ++ repeat("o", 30) ++ "/></" ++ repeat("n", 30) ++ ">",
    "<a>" ++ repeat("t", 300) ++ "<b/>" ++ repeat("u", 300) ++ "</a>",
    // Malformed and truncated.
    "<a>",
    "<a>unterminated text",
    "<a><b></a>",
    "</a>",
    "<a><!-- never closed",
    "<a><![CDATA[" ++ repeat("z", 200),
    "<a b=\"1",
    "<a b",
    "<a/",
    "<a></",
    "<?pi",
    "<!DOCTYPE",
    "<:/>",
    "<a x='1' x='2'/>",
    "text after nothing<",
};

test "a stream reads what the whole document reads" {
    for (sample_documents) |doc| {
        expectSameAsWhole(doc, .{}) catch |err| {
            std.debug.print("document: {s}\n", .{doc});
            return err;
        };
    }
}

test "a stream reads declarations as initDtd does" {
    const docs = [_][]const u8{
        \\<!DOCTYPE d [
        \\  <!ENTITY e "an entity">
        \\  <!ATTLIST d a CDATA "defaulted" b CDATA #IMPLIED>
        \\]><d>&e; and &e;<d/><d a="written"/></d>
        ,
        \\<!DOCTYPE d [<!ENTITY e "x">]><d>&e;</d><!DOCTYPE d [<!ENTITY e "y">]>
        ,
        "<!DOCTYPE d [<!ENTITY e 'x'>]><d>" ++ repeat("&e; ", 40) ++ "</d>",
    };
    for (docs) |doc| {
        try expectSameAsWhole(doc, .{ .dtd = true });
        try expectSameAsWhole(doc, .{ .dtd = true, .defaults = false });
        try expectSameAsWhole(doc, .{ .dtd = true, .entities = false });
    }
}

/// `ascii` as UTF-16, two bytes to each of its characters, in the byte order
/// asked for.
fn widen(comptime ascii: []const u8, comptime big_endian: bool) *const [ascii.len * 2]u8 {
    return comptime blk: {
        @setEvalBranchQuota(10 * ascii.len);
        var out: [ascii.len * 2]u8 = undefined;
        for (ascii, 0..) |c, i| {
            out[2 * i + @intFromBool(!big_endian)] = 0;
            out[2 * i + @intFromBool(big_endian)] = c;
        }
        const final = out;
        break :blk &final;
    };
}

test "a document in another encoding is decoded as toUtf8 decodes it" {
    const docs = [_][]const u8{
        "<?xml version=\"1.0\" encoding=\"iso-8859-1\"?><a b=\"caf\xE9\">" ++
            repeat("\x93quoted\x94 caf\xE9 ", 20) ++ "</a>",
        // Two-byte characters, so that some are cut in half by the buffer.
        "<?xml version='1.0' encoding='Shift_JIS'?><a t='\x82\xA0'>" ++
            repeat("\x82\xA0\x82\xA2x", 40) ++ "</a>",
        // Four-byte ones.
        "<?xml version='1.0' encoding='gb18030'?><a>" ++ repeat("\x81\x30\x81\x30\xA1\xA1", 30) ++ "</a>",
        // Escape sequences that change what the bytes after them mean.
        "<?xml version='1.0' encoding='iso-2022-jp'?><a>" ++ repeat("\x1B$B$\"\x1B(B ", 30) ++ "</a>",
        "<?xml version='1.0' encoding='euc-kr'?><a>" ++ repeat("\xB0\xA1 ", 40) ++ "</a>",
        // Bytes that mean nothing become U+FFFD, wherever the cut falls.
        "<?xml version='1.0' encoding='Shift_JIS'?><a>" ++ repeat("\x82\x82\xFF\x82", 30) ++ "</a>",
        "<?xml version='1.0' encoding='Shift_JIS'?><a>trailing lead byte\x82",
        // A label the standard refuses: the whole document is one U+FFFD.
        "<?xml version='1.0' encoding='iso-2022-kr'?><a/>",
        // A label nobody knows: passed through as it is.
        "<?xml version='1.0' encoding='x-klingon'?><a>\xFF\xFE</a>",
        "\xFF\xFE" ++ widen("<?xml version='1.0'?><a>", false) ++ repeat("\xE9\x00\x3D\xD8\x00\xDE", 30) ++
            widen("</a>", false),
        widen("<?xml version='1.0'?><a>", true) ++ repeat("\x00\xE9\xD8\x3D\xDE\x00", 30) ++
            widen("</a>", true),
        "\xFE\xFF" ++ widen("<a>odd number of bytes</a>", true) ++ "\x00",
    };
    for (docs) |doc| {
        expectSameAsWhole(doc, .{}) catch |err| {
            std.debug.print("document: {x}\n", .{doc});
            return err;
        };
    }

    const gpa = testing.allocator;
    var buffer: [64]u8 = undefined;
    var src: std.testing.Reader = .init(&buffer, &.{.{ .buffer = "<?xml version='1.0' encoding='Shift_JIS'?><a>\x82\xA0</a>" }});
    var s: StreamReader = .init(gpa, &src.interface, .{});
    defer s.deinit();
    _ = try s.next(); // declaration
    _ = try s.next(); // <a>
    try testing.expectEqualStrings("\u{3042}", (try s.next()).text);
}

test "long text arrives in pieces that decode to the whole" {
    const gpa = testing.allocator;
    const doc = "<a>" ++ repeat("one &amp; two\r\n", 30) ++ "</a>";
    var buffer: [64]u8 = undefined;
    var src: std.testing.Reader = .init(&buffer, &.{.{ .buffer = doc }});
    var s: StreamReader = .init(gpa, &src.interface, .{});
    defer s.deinit();
    _ = try s.next(); // <a>
    var pieces: usize = 0;
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(gpa);
    while (true) {
        switch (try s.next()) {
            .text => |t| {
                pieces += 1;
                try xml.decodeAppend(gpa, &decoded, t, .lenient, .text);
            },
            .end_element => break,
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expect(pieces > 1);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    for (0..30) |_| try expected.appendSlice(gpa, "one & two\n");
    try testing.expectEqualStrings(expected.items, decoded.items);
}

test "pieces of text never split a UTF-8 sequence" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "", "x", "xy" }) |offset| {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(gpa);
        try doc.print(gpa, "<a>{s}{s}</a>", .{ offset, repeat("\xE2\x80\x94\xF0\x9F\x98\x80", 40) });
        var buffer: [64]u8 = undefined;
        var src: std.testing.Reader = .init(&buffer, &.{.{ .buffer = doc.items }});
        var s: StreamReader = .init(gpa, &src.interface, .{});
        defer s.deinit();
        var pieces: usize = 0;
        while (true) {
            switch (try s.next()) {
                .text => |t| {
                    pieces += 1;
                    try testing.expect(std.unicode.utf8ValidateSlice(t));
                },
                .eof => break,
                else => {},
            }
        }
        try testing.expect(pieces > 1);
    }
}

test "a token longer than the buffer is an error, unless it is character data" {
    const gpa = testing.allocator;
    const cases = [_][]const u8{
        "<a b=\"" ++ repeat("v", 100) ++ "\"/>",
        "<!--" ++ repeat("c", 100) ++ "-->",
        "<?pi " ++ repeat("d", 100) ++ "?>",
        "<!DOCTYPE " ++ repeat("d", 100) ++ ">",
        "<a>&" ++ repeat("n", 100) ++ ";</a>",
    };
    for (cases) |doc| {
        var buffer: [64]u8 = undefined;
        var src: std.testing.Reader = .init(&buffer, &.{.{ .buffer = doc }});
        var s: StreamReader = .init(gpa, &src.interface, .{});
        defer s.deinit();
        const result = while (true) {
            const e = s.next() catch |err| break err;
            if (e == .eof) break error.TestUnexpectedResult;
        };
        try testing.expectEqual(error.TokenTooLong, result);
    }
}

test "the open elements survive their names being moved" {
    // Long enough names, and enough of them, that the name stack reallocates
    // several times on the way down, checked by every end tag on the way up.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    for (0..xml.max_depth) |i| try doc.print(testing.allocator, "<e{d:0>40}>", .{i});
    var i: usize = xml.max_depth;
    while (i > 0) {
        i -= 1;
        try doc.print(testing.allocator, "</e{d:0>40}>", .{i});
    }
    try expectSameAsWhole(doc.items, .{});
}

test "pos is where the next event starts" {
    const gpa = testing.allocator;
    const doc = "\xEF\xBB\xBF<a>text<b/></a>";
    var buffer: [64]u8 = undefined;
    var src: std.testing.Reader = .init(&buffer, &.{.{ .buffer = doc }});
    var s: StreamReader = .init(gpa, &src.interface, .{});
    defer s.deinit();
    var r: Reader = .init(doc);
    while (true) {
        const e = try r.next();
        _ = try s.next();
        try testing.expectEqual(@as(u64, r.pos), s.pos);
        if (e == .eof) break;
    }
}

test "fuzz: a stream reads what the whole document reads" {
    try testing.fuzz({}, fuzzStream, .{});
}

fn fuzzStream(_: void, smith: *std.testing.Smith) !void {
    const gpa = testing.allocator;
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    const size = smith.valueRangeAtMost(u32, StreamReader.min_buffer_len, 512);
    const chunk = smith.valueRangeAtMost(u32, 1, 64);
    const options: StreamReader.Options = .{ .dtd = smith.value(bool) };
    // Random bytes essentially never declare an encoding, so one is put in
    // front of them, to put the decoder in the path.
    const heads = [_][]const u8{
        "",
        "<?xml version='1.0' encoding='Shift_JIS'?>",
        "<?xml version='1.0' encoding='gb18030'?>",
        "<?xml version='1.0' encoding='iso-2022-jp'?>",
        "<?xml version='1.0' encoding='windows-1252'?>",
        "\xFF\xFE",
        "\xFE\xFF",
    };
    const head = heads[smith.valueRangeAtMost(u8, 0, heads.len - 1)];
    const longest = comptime blk: {
        var n: usize = 0;
        for (heads) |h| n = @max(n, h.len);
        break :blk n;
    };
    var doc_buf: [longest + buf.len]u8 = undefined;
    @memcpy(doc_buf[0..head.len], head);
    @memcpy(doc_buf[head.len..][0..len], buf[0..len]);
    const doc = doc_buf[0 .. head.len + len];

    var whole = try transcribeWhole(gpa, doc, options);
    defer whole.deinit(gpa);
    var t = try transcribeStream(gpa, doc, options, size, chunk) orelse return;
    defer t.deinit(gpa);
    try testing.expectEqualStrings(whole.out.items, t.out.items);
}

// -- Examples ----------------------------------------------------------------

test "StreamReader.init" {
    // Any `Io.Reader` will do: a file, a socket, a decompressor. This one
    // hands the document over a few bytes at a time.
    var buffer: [256]u8 = undefined;
    var in: std.testing.Reader = .init(&buffer, &.{.{ .buffer = "<greeting>hello</greeting>" }});
    in.artificial_limit = .limited(3);
    var s: StreamReader = .init(testing.allocator, &in.interface, .{});
    defer s.deinit();
    try testing.expectEqualStrings("greeting", (try s.next()).start_element.name);
}

test "StreamReader.next" {
    var buffer: [256]u8 = undefined;
    var in: std.testing.Reader = .init(&buffer, &.{.{ .buffer = "<a>text</a>" }});
    var s: StreamReader = .init(testing.allocator, &in.interface, .{});
    defer s.deinit();
    try testing.expectEqualStrings("a", (try s.next()).start_element.name);
    try testing.expectEqualStrings("text", (try s.next()).text);
    try testing.expectEqualStrings("a", (try s.next()).end_element);
    try testing.expectEqual(Event.eof, try s.next());
}

test "StreamReader.skipElement" {
    var buffer: [256]u8 = undefined;
    var in: std.testing.Reader = .init(&buffer, &.{.{ .buffer = "<root><boring><deep/></boring><wanted/></root>" }});
    var s: StreamReader = .init(testing.allocator, &in.interface, .{});
    defer s.deinit();
    _ = try s.next(); // <root>
    _ = try s.next(); // <boring>
    try s.skipElement();
    try testing.expectEqualStrings("wanted", (try s.next()).start_element.name);
}

test "StreamReader.textAlloc" {
    const gpa = testing.allocator;
    var buffer: [64]u8 = undefined;
    const doc = "<title>" ++ repeat("Fish &amp; Chips ", 8) ++ "</title>";
    var in: std.testing.Reader = .init(&buffer, &.{.{ .buffer = doc }});
    var s: StreamReader = .init(gpa, &in.interface, .{});
    defer s.deinit();
    _ = try s.next(); // <title>
    const text = try s.trimmedTextAlloc(gpa, .lenient);
    defer gpa.free(text);
    try testing.expectEqualStrings(repeat("Fish & Chips ", 7) ++ "Fish & Chips", text);
}
