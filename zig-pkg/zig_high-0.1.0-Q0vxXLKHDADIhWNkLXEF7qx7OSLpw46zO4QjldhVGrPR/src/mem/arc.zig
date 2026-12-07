//! Atomic (`Arc`) and single-threaded (`Rc`) deterministic reference-counted smart pointers.
//! Enforces `config.context_mode` and `config.oom_mode` on `init`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");

/// Thread-safe atomically reference-counted handle to a heap-allocated `T`.
pub fn Arc(comptime T: type) type {
    return struct {
        const Self = @This();

        const Control = struct {
            strong: std.atomic.Value(usize),
            weak: std.atomic.Value(usize),
            allocator: std.mem.Allocator,
            value: T,
        };

        ctrl: ?*Control,

        /// Allocates and initializes an `Arc(T)` using the configured context and OOM modes.
        pub const init = if (config.is_ambient) struct {
            pub fn init(value: T) config.OomResult(Self) {
                return config.unwrapOom(initImpl(runtime.defaultAllocator(), value));
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator, value: T) config.OomResult(Self) {
                return config.unwrapOom(initImpl(alloc, value));
            }
        }.init;

        fn initImpl(alloc: std.mem.Allocator, value: T) std.mem.Allocator.Error!Self {
            const ctrl = try alloc.create(Control);
            ctrl.* = .{
                .strong = .init(1),
                .weak = .init(1), // +1 sentinel while strong > 0
                .allocator = alloc,
                .value = value,
            };
            return .{ .ctrl = ctrl };
        }

        /// Increments the strong reference count and returns a shared handle.
        pub fn clone(self: Self) Self {
            const ctrl = self.ctrl orelse return .{ .ctrl = null };
            const prev = ctrl.strong.fetchAdd(1, .monotonic);
            std.debug.assert(prev > 0);
            return .{ .ctrl = ctrl };
        }

        /// Returns a read-only pointer to the inner value (null if released).
        pub fn get(self: Self) ?*const T {
            const ctrl = self.ctrl orelse return null;
            return &ctrl.value;
        }

        /// Returns a mutable pointer only if this is the sole strong owner (`strongCount() == 1`).
        pub fn getMut(self: Self) ?*T {
            const ctrl = self.ctrl orelse return null;
            if (ctrl.strong.load(.acquire) != 1) return null;
            return &ctrl.value;
        }

        pub fn strongCount(self: Self) usize {
            const ctrl = self.ctrl orelse return 0;
            return ctrl.strong.load(.acquire);
        }

        /// Creates a non-owning weak reference to the allocation.
        pub fn downgrade(self: Self) WeakArc(T) {
            const ctrl = self.ctrl orelse return .{ .ctrl = null };
            _ = ctrl.weak.fetchAdd(1, .monotonic);
            return .{ .ctrl = ctrl };
        }

        /// Releases this strong reference and frees the control block when the last reference drops.
        pub fn release(self: *Self) void {
            const ctrl = self.ctrl orelse return;
            self.ctrl = null;
            if (ctrl.strong.fetchSub(1, .acq_rel) == 1) {
                if (ctrl.weak.fetchSub(1, .acq_rel) == 1) {
                    const alloc = ctrl.allocator;
                    alloc.destroy(ctrl);
                }
            }
        }
    };
}

/// Non-owning weak handle associated with an `Arc(T)`.
pub fn WeakArc(comptime T: type) type {
    return struct {
        const Self = @This();
        const Control = Arc(T).Control;

        ctrl: ?*Control,

        /// Attempts to upgrade to a strong `Arc(T)`, returning `null` if already dropped.
        pub fn upgrade(self: Self) ?Arc(T) {
            const ctrl = self.ctrl orelse return null;
            var cur = ctrl.strong.load(.acquire);
            while (cur != 0) {
                if (ctrl.strong.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire)) |actual| {
                    cur = actual;
                } else {
                    return .{ .ctrl = ctrl };
                }
            }
            return null;
        }

        pub fn release(self: *Self) void {
            const ctrl = self.ctrl orelse return;
            self.ctrl = null;
            if (ctrl.weak.fetchSub(1, .acq_rel) == 1) {
                const alloc = ctrl.allocator;
                alloc.destroy(ctrl);
            }
        }
    };
}

/// Single-threaded deterministic reference-counted handle to a heap-allocated `T`.
pub fn Rc(comptime T: type) type {
    return struct {
        const Self = @This();

        const Control = struct {
            strong: usize,
            allocator: std.mem.Allocator,
            value: T,
        };

        ctrl: ?*Control,

        pub const init = if (config.is_ambient) struct {
            pub fn init(value: T) config.OomResult(Self) {
                return config.unwrapOom(initImpl(runtime.defaultAllocator(), value));
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator, value: T) config.OomResult(Self) {
                return config.unwrapOom(initImpl(alloc, value));
            }
        }.init;

        fn initImpl(alloc: std.mem.Allocator, value: T) std.mem.Allocator.Error!Self {
            const ctrl = try alloc.create(Control);
            ctrl.* = .{
                .strong = 1,
                .allocator = alloc,
                .value = value,
            };
            return .{ .ctrl = ctrl };
        }

        pub fn clone(self: Self) Self {
            const ctrl = self.ctrl orelse return .{ .ctrl = null };
            ctrl.strong += 1;
            return .{ .ctrl = ctrl };
        }

        pub fn get(self: Self) ?*const T {
            const ctrl = self.ctrl orelse return null;
            return &ctrl.value;
        }

        pub fn getMut(self: Self) ?*T {
            const ctrl = self.ctrl orelse return null;
            if (ctrl.strong != 1) return null;
            return &ctrl.value;
        }

        pub fn strongCount(self: Self) usize {
            const ctrl = self.ctrl orelse return 0;
            return ctrl.strong;
        }

        pub fn release(self: *Self) void {
            const ctrl = self.ctrl orelse return;
            self.ctrl = null;
            ctrl.strong -= 1;
            if (ctrl.strong == 0) {
                const alloc = ctrl.allocator;
                alloc.destroy(ctrl);
            }
        }
    };
}
