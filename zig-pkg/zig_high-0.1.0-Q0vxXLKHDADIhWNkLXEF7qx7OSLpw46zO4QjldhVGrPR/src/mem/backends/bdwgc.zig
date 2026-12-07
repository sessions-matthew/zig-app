//! Boehm-Demers-Weiser Conservative Garbage Collector (`bdwgc` v8.2.12) backend.
//! Provides a Zig 0.17 `std.mem.Allocator` implementation for both scannable (`GC_malloc`)
//! and pointer-free atomic (`GC_malloc_atomic`) allocations, plus worker-thread registration
//! and finalizer registration.

const std = @import("std");
const builtin = @import("builtin");

pub const FinalizerFn = *const fn (obj: ?*anyopaque, client_data: ?*anyopaque) callconv(.c) void;

pub const StackBase = extern struct {
    mem_base: ?*const anyopaque,
    reg_base: ?*const anyopaque = null,
};

extern "c" fn GC_init() void;
extern "c" fn GC_allow_register_threads() void;
extern "c" fn GC_get_stack_base(sb: *StackBase) c_int;
extern "c" fn GC_register_my_thread(sb: *const StackBase) c_int;
extern "c" fn GC_unregister_my_thread() c_int;
extern "c" fn GC_thread_is_registered() c_int;

extern "c" fn GC_malloc(size_in_bytes: usize) ?*anyopaque;
extern "c" fn GC_malloc_atomic(size_in_bytes: usize) ?*anyopaque;
extern "c" fn GC_realloc(old_object: ?*anyopaque, new_size_in_bytes: usize) ?*anyopaque;
extern "c" fn GC_free(object: ?*anyopaque) void;
extern "c" fn GC_base(displaced_pointer: ?*anyopaque) ?*anyopaque;
extern "c" fn GC_size(obj_addr: ?*const anyopaque) usize;

extern "c" fn GC_gcollect() void;
extern "c" fn GC_enable() void;
extern "c" fn GC_disable() void;
extern "c" fn GC_get_heap_size() usize;
extern "c" fn GC_get_free_bytes() usize;
extern "c" fn GC_get_total_bytes() usize;
extern "c" fn GC_register_finalizer_no_order(
    obj: ?*anyopaque,
    fn_ptr: ?FinalizerFn,
    cd: ?*anyopaque,
    ofn: ?*?FinalizerFn,
    ocd: ?*?*anyopaque,
) void;

const GC_SUCCESS: c_int = 0;

const use_pthread_cleanup = !builtin.single_threaded and builtin.os.tag != .windows;

var init_state: std.atomic.Value(u8) = .init(0); // 0=uninit, 1=initing, 2=ready
var tls_cleanup_key: if (use_pthread_cleanup) std.c.pthread_key_t else void = undefined;
var tls_cleanup_key_ready: bool = false;
threadlocal var tls_registered: bool = false;

fn threadExitCleanup(val: ?*anyopaque) callconv(.c) void {
    _ = val;
    if (GC_thread_is_registered() != 0) {
        _ = GC_unregister_my_thread();
    }
    tls_registered = false;
}

/// Initializes Boehm GC once across all threads and enables dynamic thread registration.
pub fn ensureInit() void {
    if (init_state.load(.acquire) == 2) return;

    while (true) {
        const prev = init_state.cmpxchgWeak(0, 1, .acq_rel, .acquire);
        if (prev == null) {
            GC_init();
            if (!builtin.single_threaded) {
                GC_allow_register_threads();
                if (use_pthread_cleanup) {
                    if (std.c.pthread_key_create(&tls_cleanup_key, threadExitCleanup) == .SUCCESS) {
                        tls_cleanup_key_ready = true;
                    }
                }
            }
            tls_registered = true;
            init_state.store(2, .release);
            return;
        }
        if (prev.? == 2) return;
        std.atomic.spinLoopHint();
    }
}

/// Ensures the calling OS thread is registered with Boehm GC for stop-the-world stack scanning.
/// Safe to call repeatedly; fast-paths via a `threadlocal` boolean.
pub fn ensureThreadRegistered() void {
    ensureInit();
    if (builtin.single_threaded or tls_registered) return;

    if (GC_thread_is_registered() != 0) {
        tls_registered = true;
        return;
    }

    var sb: StackBase = .{ .mem_base = null, .reg_base = null };
    if (GC_get_stack_base(&sb) == GC_SUCCESS) {
        const rc = GC_register_my_thread(&sb);
        if (rc == GC_SUCCESS or GC_thread_is_registered() != 0) {
            if (use_pthread_cleanup and tls_cleanup_key_ready) {
                // Non-null sentinel triggers `threadExitCleanup` when the OS pthread exits.
                _ = std.c.pthread_setspecific(tls_cleanup_key, @ptrFromInt(1));
            }
            tls_registered = true;
        }
    }
}

fn gcAllocImpl(atomic_mem: bool, len: usize, alignment: std.mem.Alignment) ?[*]u8 {
    ensureThreadRegistered();
    const align_bytes = alignment.toByteUnits();
    const request_len = if (align_bytes <= 16) len else len + align_bytes;
    const raw = if (atomic_mem) GC_malloc_atomic(request_len) else GC_malloc(request_len);
    const ptr = raw orelse return null;
    if (align_bytes <= 16) {
        return @ptrCast(ptr);
    }
    const addr = @intFromPtr(ptr);
    const aligned_addr = std.mem.alignForward(usize, addr, align_bytes);
    return @ptrFromInt(aligned_addr);
}

fn remainingBlockBytes(ptr: [*]u8) ?usize {
    const base = GC_base(ptr) orelse return null;
    const total = GC_size(base);
    const offset = @intFromPtr(ptr) - @intFromPtr(base);
    if (offset >= total) return null;
    return total - offset;
}

fn gcAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = ret_addr;
    return gcAllocImpl(false, len, alignment);
}

fn gcAllocAtomic(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = ret_addr;
    return gcAllocImpl(true, len, alignment);
}

fn gcResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = ctx;
    _ = alignment;
    _ = ret_addr;
    if (new_len <= memory.len) return true;
    const avail = remainingBlockBytes(memory.ptr) orelse return false;
    return new_len <= avail;
}

fn gcRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = alignment;
    _ = ret_addr;
    if (new_len <= memory.len) return memory.ptr;
    const avail = remainingBlockBytes(memory.ptr) orelse return null;
    if (new_len <= avail) return memory.ptr;
    // Returning null forces std.mem.Allocator.realloc to allocate a fresh GC block and copy,
    // leaving any slices still referencing the old block valid until collected.
    return null;
}

fn gcFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = ctx;
    _ = memory;
    _ = alignment;
    _ = ret_addr;
    // Intentional no-op: slices and shared views may continue aliasing GC memory.
}

const scannable_vtable: std.mem.Allocator.VTable = .{
    .alloc = gcAlloc,
    .resize = gcResize,
    .remap = gcRemap,
    .free = gcFree,
};

const atomic_vtable: std.mem.Allocator.VTable = .{
    .alloc = gcAllocAtomic,
    .resize = gcResize,
    .remap = gcRemap,
    .free = gcFree,
};

var dummy_state: u8 = 0;

/// Returns a Zig `Allocator` backed by `GC_malloc` (conservatively scanned for pointers).
pub fn allocator() std.mem.Allocator {
    return .{
        .ptr = @ptrCast(&dummy_state),
        .vtable = &scannable_vtable,
    };
}

/// Returns a Zig `Allocator` backed by `GC_malloc_atomic` (not scanned for pointers).
/// Use for strings, byte arrays, numeric SoA columns, and pointer-free structs.
pub fn atomicAllocator() std.mem.Allocator {
    return .{
        .ptr = @ptrCast(&dummy_state),
        .vtable = &atomic_vtable,
    };
}

/// Registers a Boehm GC finalizer on a GC-allocated object pointer.
pub fn registerFinalizer(obj: *anyopaque, func: FinalizerFn, client_data: ?*anyopaque) void {
    ensureThreadRegistered();
    GC_register_finalizer_no_order(obj, func, client_data, null, null);
}

/// Explicitly frees a GC-allocated base pointer (use only when you are certain no aliases exist).
pub fn freeExact(ptr: *anyopaque) void {
    ensureThreadRegistered();
    GC_free(ptr);
}

/// Triggers an immediate garbage collection cycle.
pub fn collect() void {
    ensureThreadRegistered();
    GC_gcollect();
}

pub fn enable() void {
    ensureInit();
    GC_enable();
}

pub fn disable() void {
    ensureInit();
    GC_disable();
}

pub const HeapStats = struct {
    heap_bytes: usize,
    free_bytes: usize,
    total_allocated_bytes: usize,
};

pub fn heapStats() HeapStats {
    ensureInit();
    return .{
        .heap_bytes = GC_get_heap_size(),
        .free_bytes = GC_get_free_bytes(),
        .total_allocated_bytes = GC_get_total_bytes(),
    };
}

var finalized_count: std.atomic.Value(usize) = .init(0);

test "Darwin GC accepts root ranges beyond the small native framework budget" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const roots_api = struct {
        extern "c" fn GC_add_roots(begin: *anyopaque, end: *anyopaque) void;
        extern "c" fn GC_remove_roots(begin: *anyopaque, end: *anyopaque) void;
    };
    // Keep ranges separated so Boehm cannot merge them into a single root set.
    const ranges = try std.testing.allocator.alloc(usize, 4096 * 2);
    defer std.testing.allocator.free(ranges);
    @memset(ranges, 0);
    ensureInit();
    defer roots_api.GC_remove_roots(@ptrCast(ranges.ptr), @ptrCast(ranges.ptr + ranges.len));
    for (0..4096) |i| roots_api.GC_add_roots(@ptrCast(&ranges[i * 2]), @ptrCast(&ranges[i * 2 + 1]));
    collect();
}

fn testFinalizer(obj: ?*anyopaque, cd: ?*anyopaque) callconv(.c) void {
    _ = obj;
    _ = cd;
    _ = finalized_count.fetchAdd(1, .monotonic);
}

test "bdwgc scannable, atomic, aligned, remap, and finalizer" {
    const a = allocator();
    const atomic = atomicAllocator();

    // Aligned 64-byte SIMD allocation
    const vec_buf = try atomic.alignedAlloc(f32, .@"64", 32);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(vec_buf.ptr) % 64);
    vec_buf[0] = 3.14;

    // Realloc copies to a larger GC block without invalidating live references to new block
    const slice_a = try a.alloc(u64, 4);
    slice_a[0] = 100;
    slice_a[3] = 400;
    const slice_b = try a.realloc(slice_a, 1024);
    try std.testing.expectEqual(@as(u64, 100), slice_b[0]);
    try std.testing.expectEqual(@as(u64, 400), slice_b[3]);

    // Stack-rooted slice survives GC collection
    const rooted = try a.alloc(u64, 8);
    rooted[0] = 777;
    collect();
    try std.testing.expectEqual(@as(u64, 777), rooted[0]);

    // Finalizer registration smoke check
    const obj = try a.create(u64);
    obj.* = 0xCAFE;
    registerFinalizer(obj, testFinalizer, null);

    collect();
    const stats = heapStats();
    try std.testing.expect(stats.heap_bytes > 0);
}
