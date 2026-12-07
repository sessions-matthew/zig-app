//! Pure-Zig thread-safe standard allocator backend (`std.heap.smp_allocator`).

const std = @import("std");

pub fn ensureInit() void {}

pub fn ensureThreadRegistered() void {}

pub fn allocator() std.mem.Allocator {
    return std.heap.smp_allocator;
}

pub fn atomicAllocator() std.mem.Allocator {
    return std.heap.smp_allocator;
}

test "std_alloc basic alloc and free" {
    const a = allocator();
    const buf = try a.alloc(u64, 16);
    defer a.free(buf);
    buf[0] = 42;
    try std.testing.expectEqual(@as(u64, 42), buf[0]);
}
