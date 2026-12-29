// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
//
// SPDX-License-Identifier: MIT

//! What `Reader` and `StreamReader` both do with the content of an element.
//!
//! Each of these is nothing but `next`, `depth` and `entityPolicy`, so there is
//! one of each, written for either reader, rather than two to drift apart.

const std = @import("std");
const Allocator = std.mem.Allocator;

const xml = @import("root.zig");
const EntityPolicy = xml.EntityPolicy;
const decodeAppend = xml.decodeAppend;
const whitespace = xml.whitespace;

/// `skipElement` for either reader.
pub fn skipElementOf(r: anytype) !void {
    if (depthOf(r) == 0) return;
    const target = depthOf(r);
    while (true) {
        switch (try r.next()) {
            .end_element => if (depthOf(r) < target) return,
            .eof => return error.UnexpectedEndOfDocument,
            else => {},
        }
    }
}

/// A `StreamReader` keeps its nesting in the `Reader` it drives.
fn depthOf(r: anytype) usize {
    return if (@hasField(@TypeOf(r.*), "core")) r.core.depth else r.depth;
}

pub fn textAllocOf(r: anytype, gpa: Allocator, policy: EntityPolicy) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendTextOf(r, gpa, &out, policy);
    return out.toOwnedSlice(gpa);
}

pub fn trimmedTextAllocOf(r: anytype, gpa: Allocator, policy: EntityPolicy) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendTextOf(r, gpa, &out, policy);
    // Trim before handing the buffer over, so that what comes back is
    // exactly as long as its allocation and safe to free.
    const trimmed = std.mem.trim(u8, out.items, whitespace);
    if (trimmed.len != out.items.len) {
        std.mem.copyForwards(u8, out.items[0..trimmed.len], trimmed);
        out.shrinkRetainingCapacity(trimmed.len);
    }
    return out.toOwnedSlice(gpa);
}

/// Appends the text of the element whose `start_element` was just returned
/// to `out`, and consumes its `end_element`. Consecutive text and CDATA are
/// simply concatenated, which is also what makes a run of character data
/// that a `StreamReader` delivered in pieces indistinguishable from one that
/// arrived whole.
fn appendTextOf(
    r: anytype,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    policy: EntityPolicy,
) !void {
    if (depthOf(r) == 0) return;
    const target = depthOf(r);
    while (true) {
        switch (try r.next()) {
            .text => |t| try decodeAppend(gpa, out, t, r.entityPolicy(policy), .text),
            .cdata => |t| try out.appendSlice(gpa, t),
            .end_element => if (depthOf(r) < target) return,
            .eof => return error.UnexpectedEndOfDocument,
            else => {},
        }
    }
}
