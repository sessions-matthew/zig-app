//! Generational slot-map `Pool(T)` and pointer-free 64-bit copyable `Handle(T)`.
//! Zero-value ready (`= .{}`) in `.ambient` mode.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");

/// 64-bit copyable generational handle (`u32 index` + `u32 generation`).
/// Pointer-free, so arrays of `Handle(T)` never require GC pointer scanning.
pub fn Handle(comptime T: type) type {
    _ = T;
    return packed struct(u64) {
        index: u32,
        generation: u32,

        pub const invalid: @This() = .{
            .index = std.math.maxInt(u32),
            .generation = 0,
        };

        pub fn isNull(self: @This()) bool {
            return self.generation == 0;
        }
    };
}

pub fn Pool(comptime T: type) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            generation: u32 = 1, // 0 reserved for invalid handle
            occupied: bool = false,
            value: T = undefined,
        };

        slots: std.ArrayList(Slot) = .empty,
        free_list: std.ArrayList(u32) = .empty,
        active: usize = 0,
        allocator: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

        pub const init = if (config.is_ambient) struct {
            pub fn init() Self {
                return .{};
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator) Self {
                return .{ .slots = .empty, .free_list = .empty, .allocator = alloc };
            }
        }.init;

        inline fn slotAlloc(self: *const Self) std.mem.Allocator {
            return if (config.is_ambient) mem.allocFor(Slot) else self.allocator;
        }

        inline fn freeAlloc(self: *const Self) std.mem.Allocator {
            return if (config.is_ambient) mem.allocFor(u32) else self.allocator;
        }

        pub fn deinit(self: *Self) void {
            self.slots.deinit(self.slotAlloc());
            self.free_list.deinit(self.freeAlloc());
        }

        pub fn activeCount(self: *const Self) usize {
            return self.active;
        }

        pub fn insert(self: *Self, value: T) config.OomResult(Handle(T)) {
            return config.unwrapOom(self.insertFallible(value));
        }

        fn insertFallible(self: *Self, value: T) std.mem.Allocator.Error!Handle(T) {
            if (self.free_list.pop()) |idx| {
                var slot = &self.slots.items[idx];
                slot.occupied = true;
                slot.value = value;
                self.active += 1;
                return .{ .index = idx, .generation = slot.generation };
            }
            const idx: u32 = @intCast(self.slots.items.len);
            try self.slots.append(self.slotAlloc(), .{
                .generation = 1,
                .occupied = true,
                .value = value,
            });
            self.active += 1;
            return .{ .index = idx, .generation = 1 };
        }

        pub fn isValid(self: *const Self, handle: Handle(T)) bool {
            if (handle.generation == 0 or handle.index >= self.slots.items.len) return false;
            const slot = &self.slots.items[handle.index];
            return slot.occupied and slot.generation == handle.generation;
        }

        pub fn get(self: *Self, handle: Handle(T)) ?*T {
            if (!self.isValid(handle)) return null;
            return &self.slots.items[handle.index].value;
        }

        pub fn getConst(self: *const Self, handle: Handle(T)) ?T {
            if (!self.isValid(handle)) return null;
            return self.slots.items[handle.index].value;
        }

        pub fn remove(self: *Self, handle: Handle(T)) bool {
            if (!self.isValid(handle)) return false;
            var slot = &self.slots.items[handle.index];
            slot.occupied = false;
            slot.value = undefined;
            slot.generation +%= 1;
            if (slot.generation == 0) slot.generation = 1;
            self.free_list.append(self.freeAlloc(), handle.index) catch {};
            self.active -= 1;
            return true;
        }
    };
}
