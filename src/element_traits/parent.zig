//! ParentElement and child composition. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/element.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const elements = @import("../element.zig");
const storage = @import("../element/arena.zig");
const common = @import("../element/common.zig");
const conversion = @import("conversion.zig");
const text = @import("../text.zig");

fn drop(owned: anytype) void {
    common.drop(storage.activeAllocator() orelse std.heap.page_allocator, owned);
}

fn discard(value: anytype) void {
    if (@TypeOf(value) == @TypeOf(null)) return;
    var owned = value;
    drop(&owned);
}

/// Implement extend(*P, []const AnyElement(W)) returning void or !void.
/// It borrows the slice and moves its entries on success only. The methods
/// below consume children, including on failure. The parent keeps every
/// successful insertion. The failing entry and unvisited tuple/array/slice
/// entries are released. A null child never calls extend.
///
/// next() returns ?T or !?T and transfers each yielded entry. An iterator
/// passed by pointer remains with its caller, which owns any unvisited
/// suffix. A by-value iterator is consumed and its deinit releases any
/// unvisited entries. An intoIterator() factory consumes its source even
/// on error. An iterator() factory borrows its source during iteration and
/// must yield owned values. Both can fail and return an owned iterator.
pub fn ParentElement(comptime W: type, comptime P: type) type {
    const Any = elements.AnyElement(W);
    if (!std.meta.hasFn(P, "extend"))
        @compileError(@typeName(P) ++ " must implement extend(self: *Self, items: []const AnyElement)");
    return struct {
        /// Move erased children from any supported iterable. Contiguous
        /// batches go through the parent hook in a single call.
        pub fn extend(self: *P, items: anytype) anyerror!void {
            _ = try appendMany(self, items, true);
        }

        /// Move one element or omit an absent optional.
        pub fn child(self: *P, item: anytype) anyerror!*P {
            return appendOne(self, item, false);
        }

        /// Stream in input order. No temporary collection or iterator
        /// draining is required when the parent rejects an item.
        pub fn children(self: *P, items: anytype) anyerror!*P {
            return appendMany(self, items, false);
        }

        fn appendOne(self: *P, item: anytype, comptime erased: bool) anyerror!*P {
            switch (@typeInfo(@TypeOf(item))) {
                .null => return self,
                .optional => return if (item) |value| appendOne(self, value, erased) else self,
                else => {},
            }
            var owned: Any = if (erased) item else try conversion.intoAnyElement(W, item);
            errdefer owned.deinit();
            try common.unwrap(self.extend(@as([]const Any, &.{owned})));
            return self;
        }

        fn consumeIterator(self: *P, iterator: anytype, comptime erased: bool) anyerror!*P {
            var iter = iterator;
            defer drop(&iter);
            while (try common.unwrap(iter.next())) |item| {
                _ = try appendOne(self, item, erased);
            }
            return self;
        }

        fn appendMany(self: *P, items: anytype, comptime erased: bool) anyerror!*P {
            const T = @TypeOf(items);
            if (comptime std.meta.hasMethod(T, "next")) return consumeIterator(self, items, erased);
            if (comptime std.meta.hasMethod(T, "intoIterator")) {
                return consumeIterator(self, try common.unwrap(items.intoIterator()), erased);
            }
            if (comptime std.meta.hasMethod(T, "iterator")) {
                var source = items;
                defer drop(&source);
                return consumeIterator(self, try common.unwrap(source.iterator()), erased);
            }
            if (comptime text.isTextInput(T)) return appendOne(self, items, erased);
            switch (@typeInfo(T)) {
                .null, .optional => return appendOne(self, items, erased),
                .@"struct" => |info| {
                    if (!info.is_tuple) @compileError(@typeName(T) ++ " is not a child iterable");
                    // Track transfers once so cleanup grows linearly with
                    // the tuple, even when each entry has a different type.
                    var transferred: usize = 0;
                    errdefer inline for (items, 0..) |item, i| {
                        if (i >= transferred) discard(item);
                    };
                    inline for (items, 0..) |item, i| {
                        transferred = i + 1;
                        _ = try appendOne(self, item, erased);
                    }
                },
                .array, .pointer => {
                    if (comptime @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one and
                        @typeInfo(std.meta.Child(T)) == .@"struct" and @typeInfo(std.meta.Child(T)).@"struct".is_tuple)
                        return appendMany(self, items.*, erased);
                    if (comptime erased and std.meta.Elem(T) == Any) {
                        const batch: []const Any = items[0..];
                        errdefer for (batch) |item| discard(item);
                        if (batch.len != 0) try common.unwrap(self.extend(batch));
                        return self;
                    }
                    for (items, 0..) |item, i| {
                        _ = appendOne(self, item, erased) catch |err| {
                            for (items[i + 1 ..]) |remaining| discard(remaining);
                            return err;
                        };
                    }
                },
                else => @compileError(@typeName(T) ++ " is not a child iterable"),
            }
            return self;
        }
    };
}

/// Consuming form of ParentElement.child. On failure the parent, including
/// its previous contents, is released. Use the pointer method to retain it.
pub fn child(comptime W: type, parent: anytype, item: anytype) anyerror!@TypeOf(parent) {
    var result = parent;
    errdefer drop(&result);
    _ = try ParentElement(W, @TypeOf(parent)).child(&result, item);
    return result;
}

/// Consuming form of ParentElement.children. The parent must provide deinit
/// if it owns resources, including any successfully appended handles.
pub fn children(comptime W: type, parent: anytype, items: anytype) anyerror!@TypeOf(parent) {
    var result = parent;
    errdefer drop(&result);
    _ = try ParentElement(W, @TypeOf(parent)).children(&result, items);
    return result;
}
