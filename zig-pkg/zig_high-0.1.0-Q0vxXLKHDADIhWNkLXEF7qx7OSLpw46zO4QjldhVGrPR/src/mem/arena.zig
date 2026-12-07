//! Scoped bump arena allocator for frame-based / request-based Data-Oriented allocation.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");

/// Deterministic scoped bump arena wrapping `std.heap.ArenaAllocator`.
/// In `.ambient` mode, `enter()` can temporarily bind the arena as the thread-local
/// default allocator so all high-level calls inside the scope allocate from the arena.
pub const ScopedArena = struct {
    arena: std.heap.ArenaAllocator,

    pub const init = if (config.is_ambient) struct {
        pub fn init() ScopedArena {
            return .{ .arena = std.heap.ArenaAllocator.init(runtime.defaultAllocator()) };
        }
    }.init else struct {
        pub fn init(backing_allocator: std.mem.Allocator) ScopedArena {
            return .{ .arena = std.heap.ArenaAllocator.init(backing_allocator) };
        }
    }.init;

    pub fn deinit(self: *ScopedArena) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *ScopedArena) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn reset(self: *ScopedArena, mode: std.heap.ArenaAllocator.ResetMode) bool {
        return self.arena.reset(mode);
    }

    /// Binds this arena as the active thread-local ambient allocator until `scope.deinit()`.
    pub fn enter(self: *ScopedArena) runtime.AllocatorScope {
        config.assertAmbient("ScopedArena.enter");
        return runtime.withAllocator(self.allocator());
    }
};
