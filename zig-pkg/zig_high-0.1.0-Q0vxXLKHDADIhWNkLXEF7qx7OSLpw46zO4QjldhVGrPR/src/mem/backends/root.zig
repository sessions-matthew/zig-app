//! Compile-time selected memory allocator backend dispatch.

const std = @import("std");
const config = @import("config");
const contracts = @import("contracts");

pub const std_alloc = @import("std_alloc.zig");
pub const bdwgc = if (config.has_gc) @import("bdwgc.zig") else struct {
    pub fn ensureInit() void {}
    pub fn ensureThreadRegistered() void {}
    pub fn allocator() std.mem.Allocator {
        @compileError("bdwgc backend is disabled; compile with -Dmem=gc");
    }
    pub fn atomicAllocator() std.mem.Allocator {
        @compileError("bdwgc backend is disabled; compile with -Dmem=gc");
    }
};
pub const mimalloc = if (config.has_mimalloc) @import("mimalloc.zig") else struct {
    pub fn ensureInit() void {}
    pub fn ensureThreadRegistered() void {}
    pub fn allocator() std.mem.Allocator {
        @compileError("mimalloc backend is disabled; compile with -Dmem=mimalloc");
    }
    pub fn atomicAllocator() std.mem.Allocator {
        @compileError("mimalloc backend is disabled; compile with -Dmem=mimalloc");
    }
};

pub const Active = switch (config.mem_backend) {
    .gc => bdwgc,
    .mimalloc => mimalloc,
    .std => std_alloc,
};

comptime {
    contracts.assertAllocatorBackend(Active);
}

pub fn ensureInit() void {
    Active.ensureInit();
}

pub fn ensureThreadRegistered() void {
    Active.ensureThreadRegistered();
}

pub fn allocator() std.mem.Allocator {
    return Active.allocator();
}

pub fn atomicAllocator() std.mem.Allocator {
    return Active.atomicAllocator();
}

test {
    _ = std_alloc;
    if (config.has_gc) _ = bdwgc;
    if (config.has_mimalloc) _ = mimalloc;
}
