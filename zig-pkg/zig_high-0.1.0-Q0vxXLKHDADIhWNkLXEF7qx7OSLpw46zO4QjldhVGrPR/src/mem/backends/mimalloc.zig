//! Microsoft `mimalloc` (v2.1.9) deterministic slab allocator backend.

const std = @import("std");

extern "c" fn mi_malloc_aligned(size: usize, alignment: usize) ?*anyopaque;
extern "c" fn mi_realloc_aligned(p: ?*anyopaque, newsize: usize, alignment: usize) ?*anyopaque;
extern "c" fn mi_expand(p: ?*anyopaque, newsize: usize) ?*anyopaque;
extern "c" fn mi_usable_size(p: ?*const anyopaque) usize;
extern "c" fn mi_free(p: ?*anyopaque) void;

pub fn ensureInit() void {}

pub fn ensureThreadRegistered() void {}

fn miAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = ret_addr;
    const align_bytes = @max(alignment.toByteUnits(), @alignOf(usize));
    const ptr = mi_malloc_aligned(len, align_bytes) orelse return null;
    return @ptrCast(ptr);
}

fn miResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = ctx;
    _ = alignment;
    _ = ret_addr;
    if (new_len <= memory.len) return true;
    const usable = mi_usable_size(memory.ptr);
    if (new_len <= usable) return true;
    return mi_expand(memory.ptr, new_len) != null;
}

fn miRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = ret_addr;
    const align_bytes = @max(alignment.toByteUnits(), @alignOf(usize));
    const ptr = mi_realloc_aligned(memory.ptr, new_len, align_bytes) orelse return null;
    return @ptrCast(ptr);
}

fn miFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = ctx;
    _ = alignment;
    _ = ret_addr;
    mi_free(memory.ptr);
}

const mi_vtable: std.mem.Allocator.VTable = .{
    .alloc = miAlloc,
    .resize = miResize,
    .remap = miRemap,
    .free = miFree,
};

var dummy_state: u8 = 0;

pub fn allocator() std.mem.Allocator {
    return .{
        .ptr = @ptrCast(&dummy_state),
        .vtable = &mi_vtable,
    };
}

pub fn atomicAllocator() std.mem.Allocator {
    return allocator();
}

test "mimalloc aligned alloc, realloc, and free" {
    const a = allocator();
    var buf = try a.alignedAlloc(u64, .@"64", 8);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(buf.ptr) % 64);
    buf[0] = 42;
    buf = try a.realloc(buf, 256);
    try std.testing.expectEqual(@as(u64, 42), buf[0]);
    a.free(buf);
}
