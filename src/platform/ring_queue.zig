//! Generic Fixed-Capacity POD Ring Queue (`src/platform/ring_queue.zig`).
//!
//! Zero-allocation, overwrite-oldest-on-full circular buffer suitable for
//! host/guest event queues, sensor streams, and async IO dispatch.

const std = @import("std");

pub fn RingQueue(comptime T: type, comptime capacity: usize) type {
    comptime {
        if (capacity < 2) @compileError("RingQueue capacity must be >= 2");
    }
    return struct {
        const Self = @This();

        items: [capacity]T = undefined,
        head: usize = 0,
        tail: usize = 0,

        pub fn isEmpty(self: *const Self) bool {
            return self.head == self.tail;
        }

        pub fn isFull(self: *const Self) bool {
            return ((self.tail + 1) % capacity) == self.head;
        }

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.tail = 0;
        }

        pub fn len(self: *const Self) usize {
            return (self.tail + capacity - self.head) % capacity;
        }

        pub fn push(self: *Self, item: T) void {
            const next_tail = (self.tail + 1) % capacity;
            if (next_tail == self.head) {
                self.head = (self.head + 1) % capacity;
            }
            self.items[self.tail] = item;
            self.tail = next_tail;
        }

        pub fn peek(self: *const Self) ?T {
            if (self.head == self.tail) return null;
            return self.items[self.head];
        }

        pub fn pop(self: *Self) ?T {
            if (self.head == self.tail) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            return item;
        }

        pub fn sliceAt(self: *const Self, idx: usize) ?T {
            if (idx >= self.len()) return null;
            return self.items[(self.head + idx) % capacity];
        }
    };
}

test "RingQueue push, peek, pop, FIFO order, and wraparound overwrite" {
    var q = RingQueue(u32, 4){}; // holds up to 3 items
    try std.testing.expect(q.isEmpty());
    try std.testing.expect(!q.isFull());
    try std.testing.expectEqual(@as(?u32, null), q.pop());
    try std.testing.expectEqual(@as(?u32, null), q.peek());

    q.push(10);
    q.push(20);
    try std.testing.expectEqual(@as(usize, 2), q.len());
    try std.testing.expectEqual(@as(?u32, 10), q.peek());
    try std.testing.expectEqual(@as(?u32, 20), q.sliceAt(1));
    try std.testing.expectEqual(@as(?u32, 10), q.pop());
    try std.testing.expectEqual(@as(?u32, 20), q.pop());
    try std.testing.expect(q.isEmpty());

    // Overflow drops oldest (1) and retains newest 3 (2, 3, 4)
    q.push(1);
    q.push(2);
    q.push(3);
    try std.testing.expect(q.isFull());
    q.push(4);
    try std.testing.expectEqual(@as(usize, 3), q.len());
    try std.testing.expectEqual(@as(?u32, 2), q.pop());
    try std.testing.expectEqual(@as(?u32, 3), q.pop());
    try std.testing.expectEqual(@as(?u32, 4), q.pop());
    try std.testing.expect(q.isEmpty());
}
