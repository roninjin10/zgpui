//! Runtime dispatch for native implementations. A method signature declares
//! only ordinary parameters. The generated thunk supplies the typed receiver
//! without storing a second function table in each window.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Result(comptime Signature: type) type {
    return @typeInfo(Signature).@"fn".return_type.?;
}

pub fn drop(a: Allocator, value: anytype) void {
    const T = @TypeOf(value.*);
    if (comptime std.meta.hasFn(T, "deinit")) {
        if (comptime @typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
            value.deinit(a)
        else
            value.deinit();
    }
}

const Owner = struct {
    refs: usize = 1,
    destroy: *const fn (*Owner) void,
};

fn Thunk(comptime Signature: type) type {
    return *const fn (*anyopaque, std.meta.ArgsTuple(Signature)) Result(Signature);
}

fn thunk(comptime P: type, comptime name: []const u8, comptime Signature: type) Thunk(Signature) {
    const Backend = @typeInfo(P).pointer.child;
    const method = @field(Backend, name);
    const receiver = @typeInfo(@TypeOf(method)).@"fn".param_types[0];
    return struct {
        fn call(ctx: *anyopaque, args: std.meta.ArgsTuple(Signature)) Result(Signature) {
            const ptr: P = @ptrCast(@alignCast(ctx));
            const first = if (comptime receiver == Backend) ptr.* else ptr;
            return @call(.auto, method, .{first} ++ args);
        }
    }.call;
}

/// The declaration is a struct of function types. Optional function fields
/// describe overridable defaults implemented by the public adapter.
pub fn Binding(comptime Methods: type) type {
    const fields = @typeInfo(Methods).@"struct";
    const Table = comptime blk: {
        @setEvalBranchQuota(20000);
        var types: [fields.field_names.len]type = undefined;
        for (fields.field_types, &types) |field, *dest| {
            dest.* = switch (@typeInfo(field)) {
                .optional => |info| ?Thunk(info.child),
                else => Thunk(field),
            };
        }
        break :blk @Struct(.auto, null, fields.field_names, &types, &@splat(.{}));
    };
    return struct {
        const Self = @This();
        context: *anyopaque,
        methods: *const Table,
        owner: ?*Owner = null,

        fn signature(comptime name: []const u8) type {
            const Field = @FieldType(Methods, name);
            return if (@typeInfo(Field) == .optional) @typeInfo(Field).optional.child else Field;
        }

        fn table(comptime P: type) Table {
            @setEvalBranchQuota(100000);
            const Backend = @typeInfo(P).pointer.child;
            var entries: Table = undefined;
            inline for (fields.field_names, fields.field_types) |name, field| {
                if (comptime std.meta.hasFn(Backend, name)) {
                    @field(entries, name) = thunk(P, name, signature(name));
                } else if (@typeInfo(field) == .optional) {
                    @field(entries, name) = null;
                } else {
                    @compileError(@typeName(Backend) ++ " must implement " ++ name ++ " with signature " ++ @typeName(field));
                }
            }
            return entries;
        }

        pub fn init(ptr: anytype) Self {
            const P = @TypeOf(ptr);
            const Static = struct {
                const methods = table(P);
            };
            return .{ .context = @ptrCast(@constCast(ptr)), .methods = &Static.methods };
        }

        /// Adopt a pinned backend on success. Its deinit method must also
        /// release its own allocation. The backend is never moved or copied.
        pub fn initPinned(a: Allocator, ptr: anytype) !Self {
            return initPinnedOwner(a, ptr, ptr);
        }

        /// Keep a separate, pinned owner alive for the borrowed dispatch
        /// target. The owner is consumed on success and releases the target.
        pub fn initPinnedOwner(a: Allocator, ptr: anytype, owner: anytype) !Self {
            const Box = struct {
                header: Owner,
                allocator: Allocator,
                value: @TypeOf(owner),
                fn release(header: *Owner) void {
                    const box: *@This() = @alignCast(@fieldParentPtr("header", header));
                    const allocator = box.allocator;
                    box.value.deinit();
                    allocator.destroy(box);
                }
            };
            const box = try a.create(Box);
            box.* = .{ .header = .{ .destroy = Box.release }, .allocator = a, .value = owner };
            var result = init(ptr);
            result.owner = &box.header;
            return result;
        }

        /// Move on success. Use init when the backend already has an owner.
        pub fn initOwned(a: Allocator, backend: anytype) !Self {
            const Box = struct {
                header: Owner,
                allocator: Allocator,
                value: @TypeOf(backend),
                fn release(header: *Owner) void {
                    const box: *@This() = @alignCast(@fieldParentPtr("header", header));
                    const allocator = box.allocator;
                    drop(allocator, &box.value);
                    allocator.destroy(box);
                }
            };
            const box = try a.create(Box);
            box.* = .{ .header = .{ .destroy = Box.release }, .allocator = a, .value = backend };
            var result = init(&box.value);
            result.owner = &box.header;
            return result;
        }

        pub fn clone(self: Self) Self {
            if (self.owner) |owner| owner.refs += 1;
            return self;
        }

        pub fn deinit(self: *Self) void {
            const owner = self.owner;
            self.* = undefined;
            if (owner) |box| {
                box.refs -= 1;
                if (box.refs == 0) box.destroy(box);
            }
        }

        pub fn has(self: Self, comptime name: []const u8) bool {
            return if (@typeInfo(@FieldType(Methods, name)) == .optional) @field(self.methods, name) != null else true;
        }

        pub fn call(self: Self, comptime name: []const u8, args: std.meta.ArgsTuple(signature(name))) Result(signature(name)) {
            const slot = @field(self.methods, name);
            const method = if (@typeInfo(@TypeOf(slot)) == .optional) slot.? else slot;
            return method(self.context, args);
        }
    };
}
