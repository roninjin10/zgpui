//! Directions, attachment points and grid coordinates.
const std = @import("std");
const json = std.json;
const records = @import("json.zig");

pub const Axis = enum {
    vertical,
    horizontal,

    pub fn invert(self: Axis) Axis {
        return if (self == .vertical) .horizontal else .vertical;
    }

    const Wire = enum { Vertical, Horizontal };

    pub fn jsonStringify(self: Axis, out: *json.Stringify) json.Stringify.Error!void {
        try out.write(if (self == .vertical) "Vertical" else "Horizontal");
    }

    fn fromWire(wire: Wire) Axis {
        return if (wire == .Vertical) .vertical else .horizontal;
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!Axis {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return fromWire(try json.innerParse(Wire, allocator, source, options));
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!Axis {
        if (source != .string) return error.UnexpectedToken;
        return fromWire(try json.innerParseFromValue(Wire, allocator, source, options));
    }
};

/// A corner or the midpoint of an edge. There is no middle-of-rectangle anchor.
pub const Anchor = enum {
    top_left,
    top_right,
    bottom_left,
    bottom_right,
    top_center,
    bottom_center,
    left_center,
    right_center,

    pub fn opposite(self: Anchor) Anchor {
        return self.otherSideAlong(.horizontal).otherSideAlong(.vertical);
    }

    /// Reflect the specified component. An edge midpoint stays put when
    /// reflecting a component that is already centered.
    pub fn otherSideAlong(self: Anchor, axis: Axis) Anchor {
        return switch (axis) {
            .vertical => switch (self) {
                .top_left => .bottom_left,
                .top_right => .bottom_right,
                .bottom_left => .top_left,
                .bottom_right => .top_right,
                .top_center => .bottom_center,
                .bottom_center => .top_center,
                .left_center, .right_center => self,
            },
            .horizontal => switch (self) {
                .top_left => .top_right,
                .top_right => .top_left,
                .bottom_left => .bottom_right,
                .bottom_right => .bottom_left,
                .left_center => .right_center,
                .right_center => .left_center,
                .top_center, .bottom_center => self,
            },
        };
    }

    pub fn isCenter(self: Anchor) bool {
        return switch (self) {
            .top_center, .bottom_center, .left_center, .right_center => true,
            else => false,
        };
    }

    pub fn isBottom(self: Anchor) bool {
        return switch (self) {
            .bottom_center, .bottom_left, .bottom_right => true,
            else => false,
        };
    }
};

pub const GridLocation = struct {
    row: Range = .{},
    column: Range = .{},

    pub const json_schema = records.recordSchema(GridLocation);
    pub const jsonParse = records.Record(GridLocation).parse;
    pub const jsonParseFromValue = records.Record(GridLocation).parseFromValue;

    pub const Range = struct {
        start: GridPlacement = .auto,
        end: GridPlacement = .auto,

        pub const json_schema = records.recordSchema(Range);
        pub const jsonParse = records.Record(Range).parse;
        pub const jsonParseFromValue = records.Record(Range).parseFromValue;
    };
};

pub const GridPlacement = union(enum) {
    line: i16,
    span: u16,
    auto,

    // GPUI uses externally tagged JSON. Auto is a string, the other
    // variants are one-key objects named after their Rust constructors.
    const Wire = union(enum) { Line: records.Scalar(i16), Span: records.Scalar(u16) };
    pub const json_schema =
        \\{"oneOf":[{"const":"Auto"},
        \\{"type":"object","properties":{"Line":{"type":"integer","minimum":-32768,"maximum":32767}},"required":["Line"],"additionalProperties":false},
        \\{"type":"object","properties":{"Span":{"type":"integer","minimum":0,"maximum":65535}},"required":["Span"],"additionalProperties":false}]}
    ;

    fn fromWire(wire: Wire) GridPlacement {
        return switch (wire) {
            .Line => |line| .{ .line = line.value },
            .Span => |span| .{ .span = span.value },
        };
    }

    pub fn jsonStringify(self: GridPlacement, out: *json.Stringify) json.Stringify.Error!void {
        switch (self) {
            .auto => try out.write("Auto"),
            .line => |index| try out.write(Wire{ .Line = .{ .value = index } }),
            .span => |count| try out.write(Wire{ .Span = .{ .value = count } }),
        }
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!GridPlacement {
        if (try source.peekNextTokenType() == .string) {
            const name = try json.innerParse([]const u8, allocator, source, options);
            if (!std.mem.eql(u8, name, "Auto")) return error.InvalidEnumTag;
            return .auto;
        }
        return fromWire(try json.innerParse(Wire, allocator, source, options));
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!GridPlacement {
        if (source == .string) {
            if (!std.mem.eql(u8, source.string, "Auto")) return error.InvalidEnumTag;
            return .auto;
        }
        return fromWire(try json.innerParseFromValue(Wire, allocator, source, options));
    }
};
