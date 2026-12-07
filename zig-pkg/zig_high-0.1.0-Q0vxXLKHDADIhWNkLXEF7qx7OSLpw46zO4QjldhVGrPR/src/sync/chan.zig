//! Go-style typed `Chan(T)` (both unbuffered rendezvous `capacity == 0` and buffered `capacity > 0`)
//! built atop Zig 0.17 `std.Io.Queue(T)`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const mem = @import("mem");

pub fn Chan(comptime T: type) type {
    return struct {
        const Self = @This();

        const Inner = struct {
            queue: std.Io.Queue(T),
            buffer: []T,
            allocator: std.mem.Allocator,
        };

        inner: *Inner,

        pub const init = if (config.is_ambient) struct {
            pub fn init(cap: usize) config.OomResult(Self) {
                return config.unwrapOom(initImpl(runtime.defaultAllocator(), mem.allocFor(T), cap));
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator, cap: usize) config.OomResult(Self) {
                return config.unwrapOom(initImpl(alloc, alloc, cap));
            }
        }.init;

        fn initImpl(ctrl_alloc: std.mem.Allocator, buf_alloc: std.mem.Allocator, cap: usize) std.mem.Allocator.Error!Self {
            const inner = try ctrl_alloc.create(Inner);
            errdefer ctrl_alloc.destroy(inner);

            const buffer: []T = if (cap > 0) try buf_alloc.alloc(T, cap) else &.{};
            inner.* = .{
                .queue = .init(buffer),
                .buffer = buffer,
                .allocator = ctrl_alloc,
            };
            return .{ .inner = inner };
        }

        pub fn deinit(self: Self) void {
            if (self.inner.buffer.len > 0) {
                const buf_alloc = if (config.is_ambient) mem.allocFor(T) else self.inner.allocator;
                buf_alloc.free(self.inner.buffer);
            }
            self.inner.allocator.destroy(self.inner);
        }

        pub fn capacity(self: Self) usize {
            return self.inner.queue.capacity();
        }

        pub const send = if (config.is_ambient) struct {
            pub fn send(self: Self, item: T) if (config.oom_panics) void else error{ Closed, Canceled }!void {
                const res = self.inner.queue.putOne(runtime.defaultIo(), item);
                if (comptime config.oom_panics) {
                    res catch {};
                } else {
                    return res;
                }
            }
        }.send else struct {
            pub fn send(self: Self, io: std.Io, item: T) error{ Closed, Canceled }!void {
                return self.inner.queue.putOne(io, item);
            }
        }.send;

        /// Receives the next item, blocking until available or closed.
        /// Returns `null` cleanly when the channel is closed and drained (for `while (ch.recv()) |v|` loops).
        pub const recv = if (config.is_ambient) struct {
            pub fn recv(self: Self) if (config.oom_panics) ?T else error{Canceled}!?T {
                const res = self.recvImpl(runtime.defaultIo());
                if (comptime config.oom_panics) {
                    return res catch null;
                } else {
                    return res;
                }
            }
        }.recv else struct {
            pub fn recv(self: Self, io: std.Io) error{Canceled}!?T {
                return self.recvImpl(io);
            }
        }.recv;

        fn recvImpl(self: Self, io: std.Io) error{Canceled}!?T {
            return self.inner.queue.getOne(io) catch |err| switch (err) {
                error.Closed => return null,
                error.Canceled => return error.Canceled,
            };
        }

        pub const trySend = if (config.is_ambient) struct {
            pub fn trySend(self: Self, item: T) error{ Closed, Canceled }!bool {
                return self.trySendImpl(runtime.defaultIo(), item);
            }
        }.trySend else struct {
            pub fn trySend(self: Self, io: std.Io, item: T) error{ Closed, Canceled }!bool {
                return self.trySendImpl(io, item);
            }
        }.trySend;

        fn trySendImpl(self: Self, io: std.Io, item: T) error{ Closed, Canceled }!bool {
            const items = [_]T{item};
            const n = try self.inner.queue.put(io, &items, 0);
            return n == 1;
        }

        pub const tryRecv = if (config.is_ambient) struct {
            pub fn tryRecv(self: Self) error{ Closed, Canceled }!?T {
                return self.tryRecvImpl(runtime.defaultIo());
            }
        }.tryRecv else struct {
            pub fn tryRecv(self: Self, io: std.Io) error{ Closed, Canceled }!?T {
                return self.tryRecvImpl(io);
            }
        }.tryRecv;

        fn tryRecvImpl(self: Self, io: std.Io) error{ Closed, Canceled }!?T {
            var buf: [1]T = undefined;
            const n = try self.inner.queue.get(io, &buf, 0);
            return if (n == 1) buf[0] else null;
        }

        pub const close = if (config.is_ambient) struct {
            pub fn close(self: Self) void {
                self.inner.queue.close(runtime.defaultIo());
            }
        }.close else struct {
            pub fn close(self: Self, io: std.Io) void {
                self.inner.queue.close(io);
            }
        }.close;
    };
}
