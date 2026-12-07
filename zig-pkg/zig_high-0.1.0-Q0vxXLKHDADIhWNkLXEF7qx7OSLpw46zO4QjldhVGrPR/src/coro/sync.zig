//! Cooperative synchronization primitives for stackless coroutines (`Oneshot`, `AsyncQueue`).
//! Suspends and wakes waiting tasks via `Waker` with zero mutex blocking or OS threads.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const mem = @import("mem");
const sched = @import("scheduler.zig");

pub const CoroCtx = sched.CoroCtx;
pub const Waker = sched.Waker;

pub fn RecvPoll(comptime T: type) type {
    return union(enum) {
        pending,
        item: T,
        closed,
    };
}

/// Zero-allocation single-value cooperative channel between stackless tasks.
pub fn Oneshot(comptime T: type) type {
    return struct {
        const Self = @This();

        value: ?T = null,
        has_value: bool = false,
        closed: bool = false,
        waiter: ?Waker = null,

        pub fn resolve(self: *Self, val: T) void {
            if (self.has_value or self.closed) return;
            self.value = val;
            self.has_value = true;
            if (self.waiter) |w| {
                self.waiter = null;
                w.wake();
            }
        }

        pub fn close(self: *Self) void {
            if (self.closed) return;
            self.closed = true;
            if (self.waiter) |w| {
                self.waiter = null;
                w.wake();
            }
        }

        pub fn pollRecv(self: *Self, cx: *CoroCtx) RecvPoll(T) {
            if (self.has_value) {
                const v = self.value.?;
                self.has_value = false;
                self.value = null;
                self.closed = true;
                return .{ .item = v };
            }
            if (self.closed) return .closed;
            self.waiter = cx.waker();
            return .pending;
        }
    };
}

/// Bounded cooperative FIFO ring-buffer channel with `Waker` backpressure for stackless coroutines.
pub fn AsyncQueue(comptime T: type) type {
    return struct {
        const Self = @This();

        explicit_alloc: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},
        buf: []T,
        head: usize = 0,
        count: usize = 0,
        closed: bool = false,
        send_waiters: std.ArrayList(Waker) = .empty,
        recv_waiters: std.ArrayList(Waker) = .empty,

        pub fn initWithAlloc(alloc: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!Self {
            const cap = @max(@as(usize, 1), capacity);
            const buf_alloc = if (comptime config.is_ambient) mem.allocFor(T) else alloc;
            const buf = try buf_alloc.alloc(T, cap);
            return .{
                .explicit_alloc = if (comptime config.is_explicit) alloc else {},
                .buf = buf,
            };
        }

        pub const init = if (config.is_ambient) struct {
            pub fn init(capacity: usize) config.OomResult(Self) {
                return config.unwrapOom(initWithAlloc(runtime.defaultAllocator(), capacity));
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator, capacity: usize) config.OomResult(Self) {
                return config.unwrapOom(initWithAlloc(alloc, capacity));
            }
        }.init;

        inline fn bufAlloc(self: *const Self) std.mem.Allocator {
            return if (comptime config.is_ambient) mem.allocFor(T) else self.explicit_alloc;
        }

        inline fn waiterAlloc(self: *const Self) std.mem.Allocator {
            return if (comptime config.is_ambient) runtime.defaultAllocator() else self.explicit_alloc;
        }

        pub fn deinit(self: *Self) void {
            const w_alloc = self.waiterAlloc();
            self.send_waiters.deinit(w_alloc);
            self.recv_waiters.deinit(w_alloc);
            self.bufAlloc().free(self.buf);
            self.buf = &.{};
            self.head = 0;
            self.count = 0;
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn isClosed(self: *const Self) bool {
            return self.closed;
        }

        fn wakeOne(list: *std.ArrayList(Waker)) void {
            if (list.items.len == 0) return;
            const w = list.orderedRemove(0);
            w.wake();
        }

        fn registerWaiter(list: *std.ArrayList(Waker), alloc: std.mem.Allocator, w: Waker) void {
            for (list.items) |existing| {
                if (existing.task_id.eql(w.task_id)) return;
            }
            list.append(alloc, w) catch @panic("OOM");
        }

        pub fn trySend(self: *Self, value: T) bool {
            if (self.closed or self.count == self.buf.len) return false;
            const tail = (self.head + self.count) % self.buf.len;
            self.buf[tail] = value;
            self.count += 1;
            wakeOne(&self.recv_waiters);
            return true;
        }

        /// Attempts to send `value`. If full, parks `cx.waker()` and returns `false`
        /// (`true` when accepted or if queue is closed). Callers check `!q.isClosed()`.
        pub fn pollSend(self: *Self, cx: *CoroCtx, value: T) bool {
            if (self.closed) return true;
            if (self.trySend(value)) return true;
            registerWaiter(&self.send_waiters, self.waiterAlloc(), cx.waker());
            return false;
        }

        pub fn tryRecv(self: *Self) ?T {
            if (self.count == 0) return null;
            const item = self.buf[self.head];
            self.head = (self.head + 1) % self.buf.len;
            self.count -= 1;
            wakeOne(&self.send_waiters);
            return item;
        }

        /// Polls the next queued value. Registers `cx.waker()` and returns `.pending` if empty and open.
        pub fn pollRecv(self: *Self, cx: *CoroCtx) RecvPoll(T) {
            if (self.tryRecv()) |item| return .{ .item = item };
            if (self.closed) return .closed;
            registerWaiter(&self.recv_waiters, self.waiterAlloc(), cx.waker());
            return .pending;
        }

        pub fn close(self: *Self) void {
            if (self.closed) return;
            self.closed = true;
            for (self.recv_waiters.items) |w| w.wake();
            self.recv_waiters.clearRetainingCapacity();
            for (self.send_waiters.items) |w| w.wake();
            self.send_waiters.clearRetainingCapacity();
        }
    };
}
