//! Comptime contracts for allocator backends and pointer-free DOD type classification.

const std = @import("std");

/// Returns `true` if `T` contains no pointers, slices, function pointers, or opaque handles.
/// Used to route allocations to `GC_malloc_atomic` under Boehm GC so large byte buffers,
/// numeric columns, and DOD handles are never conservatively scanned.
pub fn isPointerFree(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void,
        .bool,
        .int,
        .float,
        .comptime_int,
        .comptime_float,
        .@"enum",
        .enum_literal,
        .null,
        .undefined,
        => true,
        .pointer, .@"fn", .@"opaque", .frame, .@"anyframe", .error_set, .type => false,
        .optional => |opt| isPointerFree(opt.child),
        .error_union => |eu| isPointerFree(eu.payload),
        .array => |arr| isPointerFree(arr.child),
        .vector => |vec| isPointerFree(vec.child),
        .@"struct" => |st| {
            inline for (st.field_types) |ft| {
                if (!isPointerFree(ft)) return false;
            }
            return true;
        },
        .@"union" => |un| {
            inline for (un.field_types) |ft| {
                if (!isPointerFree(ft)) return false;
            }
            return true;
        },
        else => false,
    };
}

/// Comptime interface validator for memory allocator backends.
pub fn assertAllocatorBackend(comptime Backend: type) void {
    if (!@hasDecl(Backend, "allocator")) {
        @compileError(@typeName(Backend) ++ " must declare `pub fn allocator() std.mem.Allocator`");
    }
    if (!@hasDecl(Backend, "atomicAllocator")) {
        @compileError(@typeName(Backend) ++ " must declare `pub fn atomicAllocator() std.mem.Allocator`");
    }
    if (!@hasDecl(Backend, "ensureInit")) {
        @compileError(@typeName(Backend) ++ " must declare `pub fn ensureInit() void`");
    }
    if (!@hasDecl(Backend, "ensureThreadRegistered")) {
        @compileError(@typeName(Backend) ++ " must declare `pub fn ensureThreadRegistered() void`");
    }
}

test "isPointerFree classification" {
    const Vec3 = struct { x: f32, y: f32, z: f32 };
    const Handle = packed struct(u64) { index: u32, gen: u32 };
    const NodeWithPtr = struct { next: ?*@This(), val: u64 };
    const SliceHolder = struct { bytes: []const u8 };

    try std.testing.expect(isPointerFree(u8));
    try std.testing.expect(isPointerFree(f64));
    try std.testing.expect(isPointerFree(Vec3));
    try std.testing.expect(isPointerFree(Handle));
    try std.testing.expect(isPointerFree([16]u8));
    try std.testing.expect(!isPointerFree(*u8));
    try std.testing.expect(!isPointerFree([]const u8));
    try std.testing.expect(!isPointerFree(NodeWithPtr));
    try std.testing.expect(!isPointerFree(SliceHolder));
}
