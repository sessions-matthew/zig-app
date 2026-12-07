//! Unified memory management module for `zig-high`.
//! Supports Boehm GC (`bdwgc`), `mimalloc`, or `std` allocators, plus deterministic
//! `Arc(T)` / `Rc(T)` reference counting and `ScopedArena` bump allocation.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const backends = @import("mem_backends");
pub const contracts = @import("contracts");
pub const arc = @import("arc.zig");
pub const arena = @import("arena.zig");

pub const Arc = arc.Arc;
pub const WeakArc = arc.WeakArc;
pub const Rc = arc.Rc;
pub const ScopedArena = arena.ScopedArena;

/// Returns the ambient default allocator (only valid in `-Dcontext=ambient`).
pub fn allocator() std.mem.Allocator {
    config.assertAmbient("mem.allocator");
    return runtime.defaultAllocator();
}

/// Returns the ambient pointer-free atomic allocator (only valid in `-Dcontext=ambient`).
pub fn atomicAllocator() std.mem.Allocator {
    config.assertAmbient("mem.atomicAllocator");
    return runtime.atomicAllocator();
}

/// Selects `atomicAllocator()` when `T` is pointer-free, else `allocator()`.
pub fn allocFor(comptime T: type) std.mem.Allocator {
    config.assertAmbient("mem.allocFor");
    return if (contracts.isPointerFree(T)) runtime.atomicAllocator() else runtime.defaultAllocator();
}

/// Package-internal helper preserving explicit allocator compatibility.
pub fn allocForExplicit(alloc: std.mem.Allocator, comptime T: type) std.mem.Allocator {
    _ = T;
    return alloc;
}

fn newFallible(alloc: std.mem.Allocator, comptime T: type, value: T) std.mem.Allocator.Error!*T {
    const ptr = try alloc.create(T);
    ptr.* = value;
    return ptr;
}

pub fn BoxType(comptime V: type) type {
    return switch (@typeInfo(V)) {
        .comptime_int => i64,
        .comptime_float => f64,
        .enum_literal => []const u8,
        .pointer => |p| blk: {
            if (p.size == .one and p.attrs.@"const") {
                switch (@typeInfo(p.child)) {
                    .array => |arr| if (arr.child == u8) break :blk []const u8,
                    else => {},
                }
            }
            break :blk V;
        },
        else => V,
    };
}

inline fn toBoxValue(value: anytype) BoxType(@TypeOf(value)) {
    const V = @TypeOf(value);
    const Out = BoxType(V);
    if (comptime V == Out) return value;
    return switch (@typeInfo(V)) {
        .comptime_int => @as(i64, value),
        .comptime_float => @as(f64, value),
        .enum_literal => @tagName(value),
        .pointer => @as([]const u8, value),
        else => value,
    };
}

/// Allocates a shared mutable heap cell `*T` using `alloc`, normalizing numeric/string literals.
pub fn boxWithAlloc(alloc: std.mem.Allocator, value: anytype) std.mem.Allocator.Error!*BoxType(@TypeOf(value)) {
    const Out = BoxType(@TypeOf(value));
    const ptr = try alloc.create(Out);
    ptr.* = toBoxValue(value);
    return ptr;
}

/// Allocates a shared mutable GC-tracked heap cell `*T` (routing scalar cells to `GC_malloc_atomic`
/// in `.ambient` + `-Dmem=gc` mode so multiple escaping closures can share mutable state safely).
pub const box = if (config.is_ambient) struct {
    pub fn box(value: anytype) config.OomResult(*BoxType(@TypeOf(value))) {
        const Out = BoxType(@TypeOf(value));
        return config.unwrapOom(boxWithAlloc(allocFor(Out), value));
    }
}.box else struct {
    pub fn box(alloc: std.mem.Allocator, value: anytype) config.OomResult(*BoxType(@TypeOf(value))) {
        return config.unwrapOom(boxWithAlloc(alloc, value));
    }
}.box;

/// Compiler hook used by `0.17.0+zhigh` to promote captured mutable `var` bindings onto the GC heap
/// while preserving their exact static type `T` (so `comptime_int` / slice / union / struct types match).
pub const __zhigh_gc_box = if (config.has_gc and config.is_ambient and config.oom_panics) struct {
    pub fn boxExact(value: anytype) *@TypeOf(value) {
        const T = @TypeOf(value);
        const ptr = allocFor(T).create(T) catch @panic("OOM");
        ptr.* = value;
        return ptr;
    }
}.boxExact else {};

/// Allocates and initializes a single `T` on the heap.
pub const new = if (config.is_ambient) struct {
    pub fn new(comptime T: type, value: T) config.OomResult(*T) {
        return config.unwrapOom(newFallible(allocFor(T), T, value));
    }
}.new else struct {
    pub fn new(alloc: std.mem.Allocator, comptime T: type, value: T) config.OomResult(*T) {
        return config.unwrapOom(newFallible(alloc, T, value));
    }
}.new;

/// Allocates a slice of `len` elements of `T`.
pub const allocSlice = if (config.is_ambient) struct {
    pub fn allocSlice(comptime T: type, len: usize) config.OomResult([]T) {
        return config.unwrapOom(allocFor(T).alloc(T, len));
    }
}.allocSlice else struct {
    pub fn allocSlice(alloc: std.mem.Allocator, comptime T: type, len: usize) config.OomResult([]T) {
        return config.unwrapOom(alloc.alloc(T, len));
    }
}.allocSlice;

/// Garbage collector controls and finalizer utilities (active when `-Dmem=gc`).
pub const gc = struct {
    pub const is_enabled: bool = config.has_gc;
    pub const FinalizerFn = if (config.has_gc) backends.bdwgc.FinalizerFn else *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void;

    pub fn collect() void {
        if (comptime !config.has_gc) return;
        backends.bdwgc.collect();
    }

    pub fn enable() void {
        if (comptime !config.has_gc) return;
        backends.bdwgc.enable();
    }

    pub fn disable() void {
        if (comptime !config.has_gc) return;
        backends.bdwgc.disable();
    }

    pub fn heapStats() if (config.has_gc) backends.bdwgc.HeapStats else struct {
        heap_bytes: usize = 0,
        free_bytes: usize = 0,
        total_allocated_bytes: usize = 0,
    } {
        if (comptime !config.has_gc) return .{};
        return backends.bdwgc.heapStats();
    }

    pub fn registerFinalizer(obj: *anyopaque, func: FinalizerFn, client_data: ?*anyopaque) void {
        if (comptime !config.has_gc) @compileError("mem.gc.registerFinalizer requires -Dmem=gc");
        backends.bdwgc.registerFinalizer(obj, func, client_data);
    }

    pub fn freeExact(ptr: *anyopaque) void {
        if (comptime !config.has_gc) @compileError("mem.gc.freeExact requires -Dmem=gc");
        backends.bdwgc.freeExact(ptr);
    }
};

test "Arc and WeakArc lifecycle" {
    var a = if (config.is_ambient)
        try config.asErrorUnion(Arc(u64).init(123))
    else
        try config.asErrorUnion(Arc(u64).init(std.testing.allocator, 123));
    defer a.release();

    try std.testing.expectEqual(@as(usize, 1), a.strongCount());
    try std.testing.expectEqual(@as(u64, 123), a.get().?.*);

    a.getMut().?.* = 456;
    var b = a.clone();
    try std.testing.expectEqual(@as(usize, 2), a.strongCount());
    try std.testing.expect(a.getMut() == null);

    var w = a.downgrade();
    defer w.release();
    var upgraded = w.upgrade().?;
    try std.testing.expectEqual(@as(u64, 456), upgraded.get().?.*);
    upgraded.release();

    b.release();
    try std.testing.expectEqual(@as(usize, 1), a.strongCount());
    try std.testing.expectEqual(@as(u64, 456), a.getMut().?.*);
}

test "WeakArc observes strong drop" {
    var w: WeakArc(u32) = blk: {
        var a = if (config.is_ambient)
            try config.asErrorUnion(Arc(u32).init(99))
        else
            try config.asErrorUnion(Arc(u32).init(std.testing.allocator, 99));
        defer a.release();
        break :blk a.downgrade();
    };
    defer w.release();
    try std.testing.expect(w.upgrade() == null);
}

test "Rc single-threaded refcounting" {
    var r1 = if (config.is_ambient)
        try config.asErrorUnion(Rc(i32).init(77))
    else
        try config.asErrorUnion(Rc(i32).init(std.testing.allocator, 77));
    defer r1.release();

    var r2 = r1.clone();
    try std.testing.expectEqual(@as(usize, 2), r1.strongCount());
    try std.testing.expect(r1.getMut() == null);
    r2.release();
    try std.testing.expectEqual(@as(usize, 1), r1.strongCount());
    r1.getMut().?.* = 88;
    try std.testing.expectEqual(@as(i32, 88), r1.get().?.*);
}

test "ScopedArena reset and ambient override" {
    var sa = if (config.is_ambient)
        ScopedArena.init()
    else
        ScopedArena.init(std.testing.allocator);
    defer sa.deinit();

    if (config.is_ambient) {
        const scope = sa.enter();
        defer scope.deinit();
        const s = try config.asErrorUnion(allocSlice(u8, 64));
        s[0] = 'z';
        try std.testing.expectEqual(@as(u8, 'z'), s[0]);
    } else {
        const s = try config.asErrorUnion(allocSlice(sa.allocator(), u8, 64));
        s[0] = 'z';
        try std.testing.expectEqual(@as(u8, 'z'), s[0]);
    }
    _ = sa.reset(.retain_capacity);
}

test "mem.box allocates GC-tracked or explicit mutable heap cells" {
    const cell = if (config.is_ambient)
        try config.asErrorUnion(box(42))
    else
        try config.asErrorUnion(box(std.testing.allocator, 42));
    defer if (!config.is_ambient) std.testing.allocator.destroy(cell);

    try std.testing.expectEqual(@as(i64, 42), cell.*);
    cell.* += 8;
    try std.testing.expectEqual(@as(i64, 50), cell.*);
}
