//! Lock-free SPSC Streaming Background Worker (`AsyncCommandStream(Context, Result)`).
//!
//! Enables non-blocking command, WASI, and embedded Zig compiler execution across
//! mobile (iOS/Android) and desktop targets without spawning OS child shells or
//! stalling the UI / CADisplayLink render thread.

const std = @import("std");
const builtin = @import("builtin");

const is_windows = (builtin.os.tag == .windows);
const is_wasm = builtin.cpu.arch.isWasm();

const win32_c = if (is_windows) struct {
    extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
} else struct {};

fn sleepShort() void {
    if (comptime is_wasm) {
        return;
    } else if (comptime is_windows) {
        win32_c.Sleep(1);
    } else {
        const ts = std.c.timespec{ .sec = 0, .nsec = 500_000 };
        _ = std.c.nanosleep(&ts, null);
    }
}

/// Callback interface handed to background worker routines to emit incremental
/// stdout/stderr chunks and poll for cooperative cancellation (`Ctrl+C` / Stop Task).
pub const StreamWriter = struct {
    ctx: ?*anyopaque = null,
    write_fn: ?*const fn (ctx: ?*anyopaque, bytes: []const u8) void = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,

    pub fn write(self: StreamWriter, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.write_fn) |wfn| {
            wfn(self.ctx, bytes);
        }
    }

    pub fn isCanceled(self: StreamWriter) bool {
        if (self.cancel_flag) |cf| {
            return cf.load(.acquire);
        }
        return false;
    }
};

/// Single-flight background command runner with a 64 KB lock-free SPSC ring buffer
/// for live output streaming and cooperative cancellation.
///
/// Heap-allocates its `Shared` state lazily via `std.heap.c_allocator` so parent
/// structs (`WasmShell`, `TaskRunner`) remain compact, movable value types.
pub fn AsyncCommandStream(comptime Context: type, comptime Result: type) type {
    return struct {
        const Self = @This();

        pub const RingCapacity: usize = 65536;
        pub const RingMask: usize = RingCapacity - 1;
        /// iOS secondary pthreads default to 512 KB and Android Bionic to 1 MB;
        /// 8 MB safely accommodates recursive WASM calls and compiler helpers.
        pub const DefaultWorkerStackSize: usize = 8 * 1024 * 1024;

        pub const State = enum(u8) {
            idle = 0,
            running = 1,
            ready = 2,
        };

        const Shared = struct {
            ring: [RingCapacity]u8 = undefined,
            write_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            read_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(State.idle)),
            ctx: Context = undefined,
            result: Result = undefined,

            fn writeBytes(self: *Shared, bytes: []const u8) void {
                var offset: usize = 0;
                while (offset < bytes.len) {
                    // Check cancel_flag before sleeping on a full ring to avoid deadlock on cancelAndWait().
                    if (self.cancel_flag.load(.acquire)) return;
                    const w = self.write_pos.load(.monotonic);
                    const r = self.read_pos.load(.acquire);
                    const used = w -% r;
                    if (used >= RingCapacity) {
                        if (comptime is_wasm) return;
                        sleepShort();
                        continue;
                    }
                    const avail = RingCapacity - used;
                    const to_write = @min(avail, bytes.len - offset);
                    const start = w & RingMask;
                    const first = @min(to_write, RingCapacity - start);
                    @memcpy(self.ring[start .. start + first], bytes[offset .. offset + first]);
                    if (to_write > first) {
                        const second = to_write - first;
                        @memcpy(self.ring[0..second], bytes[offset + first .. offset + to_write]);
                    }
                    self.write_pos.store(w +% to_write, .release);
                    offset += to_write;
                }
            }
        };

        shared: ?*Shared = null,
        thread: if (is_wasm) void else ?std.Thread = if (is_wasm) {} else null,

        pub fn init() Self {
            return .{};
        }

        fn ensureShared(self: *Self) ?*Shared {
            if (self.shared) |sh| return sh;
            const sh = std.heap.c_allocator.create(Shared) catch return null;
            sh.* = .{};
            self.shared = sh;
            return sh;
        }

        fn writeCallback(ctx_ptr: ?*anyopaque, bytes: []const u8) void {
            const ptr = ctx_ptr orelse return;
            const sh: *Shared = @ptrCast(@alignCast(ptr));
            sh.writeBytes(bytes);
        }

        pub fn isRunning(self: *const Self) bool {
            const sh = self.shared orelse return false;
            return sh.state.load(.acquire) == @backingInt(State.running);
        }

        pub fn isBusy(self: *const Self) bool {
            const sh = self.shared orelse return false;
            return sh.state.load(.acquire) != @backingInt(State.idle);
        }

        pub fn hasPendingOutput(self: *const Self) bool {
            const sh = self.shared orelse return false;
            return sh.write_pos.load(.acquire) != sh.read_pos.load(.monotonic);
        }

        pub fn requestCancel(self: *Self) void {
            if (self.shared) |sh| {
                sh.cancel_flag.store(true, .release);
            }
        }

        pub fn isCancelRequested(self: *const Self) bool {
            const sh = self.shared orelse return false;
            return sh.cancel_flag.load(.acquire);
        }

        pub fn spawn(
            self: *Self,
            ctx: Context,
            comptime workerFn: fn (*Context, StreamWriter) Result,
        ) bool {
            const sh = self.ensureShared() orelse return false;
            if (sh.state.load(.acquire) != @backingInt(State.idle)) {
                return false;
            }
            if (comptime !is_wasm) {
                if (self.thread) |t| {
                    t.join();
                    self.thread = null;
                }
            }

            sh.write_pos.store(0, .monotonic);
            sh.read_pos.store(0, .monotonic);
            sh.cancel_flag.store(false, .release);
            sh.ctx = ctx;
            sh.state.store(@backingInt(State.running), .release);

            const Runner = struct {
                fn run(shared_ptr: *Shared) void {
                    const writer = StreamWriter{
                        .ctx = shared_ptr,
                        .write_fn = &writeCallback,
                        .cancel_flag = &shared_ptr.cancel_flag,
                    };
                    shared_ptr.result = workerFn(&shared_ptr.ctx, writer);
                    shared_ptr.state.store(@backingInt(State.ready), .release);
                }
            };

            if (comptime is_wasm) {
                Runner.run(sh);
                return true;
            } else {
                self.thread = std.Thread.spawn(.{ .stack_size = DefaultWorkerStackSize }, Runner.run, .{sh}) catch {
                    sh.state.store(@backingInt(State.idle), .release);
                    return false;
                };
                return true;
            }
        }

        /// Drains up to `dst.len` streamed bytes from the SPSC ring buffer.
        pub fn readOutput(self: *Self, dst: []u8) usize {
            if (dst.len == 0) return 0;
            const sh = self.shared orelse return 0;
            const w = sh.write_pos.load(.acquire);
            const r = sh.read_pos.load(.monotonic);
            const avail = w -% r;
            if (avail == 0) return 0;
            const n = @min(avail, dst.len);
            const start = r & RingMask;
            const first = @min(n, RingCapacity - start);
            @memcpy(dst[0..first], sh.ring[start .. start + first]);
            if (n > first) {
                const second = n - first;
                @memcpy(dst[first..n], sh.ring[0..second]);
            }
            sh.read_pos.store(r +% n, .release);
            return n;
        }

        /// Returns the worker result once the worker has finished AND all buffered output
        /// has been drained via `readOutput`. Joins the thread and resets to `idle`.
        pub fn pollFinished(self: *Self) ?Result {
            const sh = self.shared orelse return null;
            if (sh.state.load(.acquire) != @backingInt(State.ready)) return null;
            if (sh.write_pos.load(.acquire) != sh.read_pos.load(.monotonic)) return null;
            if (comptime !is_wasm) {
                if (self.thread) |t| {
                    t.join();
                    self.thread = null;
                }
            }
            const res = sh.result;
            sh.state.store(@backingInt(State.idle), .release);
            return res;
        }

        pub fn cancelAndWait(self: *Self) void {
            if (self.shared) |sh| {
                sh.cancel_flag.store(true, .release);
            }
            if (comptime !is_wasm) {
                if (self.thread) |t| {
                    t.join();
                    self.thread = null;
                }
            }
            if (self.shared) |sh| {
                sh.write_pos.store(0, .monotonic);
                sh.read_pos.store(0, .monotonic);
                sh.cancel_flag.store(false, .release);
                sh.state.store(@backingInt(State.idle), .release);
            }
        }

        pub fn deinit(self: *Self) void {
            self.cancelAndWait();
            if (self.shared) |sh| {
                std.heap.c_allocator.destroy(sh);
                self.shared = null;
            }
        }

        /// Releases ownership of `shared` and `thread` without joining or destroying (for reload stashing).
        pub fn detach(self: *Self) void {
            self.shared = null;
            if (comptime !is_wasm) self.thread = null;
        }
    };
}

test "AsyncCommandStream incremental streaming, wraparound backpressure, and reuse" {
    const Ctx = struct {
        total_bytes: usize,
        chunk_size: usize,
        ret_code: i32,
    };

    const Worker = struct {
        fn run(ctx: *Ctx, stream: StreamWriter) i32 {
            var pattern: [4096]u8 = undefined;
            for (&pattern, 0..) |*b, idx| {
                b.* = @intCast('A' + (idx % 26));
            }
            var sent: usize = 0;
            while (sent < ctx.total_bytes and !stream.isCanceled()) {
                const n = @min(ctx.chunk_size, @min(pattern.len, ctx.total_bytes - sent));
                stream.write(pattern[0..n]);
                sent += n;
            }
            return ctx.ret_code;
        }
    };

    var stream_runner = AsyncCommandStream(Ctx, i32).init();
    defer stream_runner.deinit();

    // 1. Stream > 64 KB (140 KB) to exercise ring wraparound and producer backpressure
    const total: usize = 140 * 1024;
    try std.testing.expect(stream_runner.spawn(.{
        .total_bytes = total,
        .chunk_size = 1500,
        .ret_code = 42,
    }, Worker.run));
    try std.testing.expect(stream_runner.isBusy());

    var collected = std.ArrayListUnmanaged(u8).empty;
    defer collected.deinit(std.testing.allocator);

    var buf: [1024]u8 = undefined;
    var final_res: ?i32 = null;
    while (final_res == null) {
        const n = stream_runner.readOutput(&buf);
        if (n > 0) {
            try collected.appendSlice(std.testing.allocator, buf[0..n]);
        } else {
            final_res = stream_runner.pollFinished();
            if (final_res == null) sleepShort();
        }
    }

    try std.testing.expectEqual(@as(i32, 42), final_res.?);
    try std.testing.expectEqual(total, collected.items.len);
    try std.testing.expect(!stream_runner.isBusy());

    // 2. Verify reuse on a second job
    collected.clearRetainingCapacity();
    try std.testing.expect(stream_runner.spawn(.{
        .total_bytes = 512,
        .chunk_size = 64,
        .ret_code = 7,
    }, Worker.run));
    var res2: ?i32 = null;
    while (res2 == null) {
        const n = stream_runner.readOutput(&buf);
        if (n > 0) {
            try collected.appendSlice(std.testing.allocator, buf[0..n]);
        } else {
            res2 = stream_runner.pollFinished();
            if (res2 == null) sleepShort();
        }
    }
    try std.testing.expectEqual(@as(i32, 7), res2.?);
    try std.testing.expectEqual(@as(usize, 512), collected.items.len);
}

test "AsyncCommandStream cancelAndWait breaks full-buffer backpressure without deadlock" {
    const Ctx = struct {
        started: *std.atomic.Value(bool),
    };

    const Worker = struct {
        fn run(ctx: *Ctx, stream: StreamWriter) i32 {
            ctx.started.store(true, .release);
            var chunk: [4096]u8 = @splat('X');
            // Continuously write >64 KB without reader draining so the ring fills up.
            while (!stream.isCanceled()) {
                stream.write(&chunk);
            }
            return 130;
        }
    };

    var started = std.atomic.Value(bool).init(false);
    var stream_runner = AsyncCommandStream(Ctx, i32).init();
    defer stream_runner.deinit();

    try std.testing.expect(stream_runner.spawn(.{ .started = &started }, Worker.run));
    while (!started.load(.acquire)) {
        std.atomic.spinLoopHint();
    }
    // Let producer fill the 64 KB ring and enter backpressure sleep
    for (0..20) |_| {
        if (stream_runner.hasPendingOutput()) break;
        sleepShort();
    }
    sleepShort();
    sleepShort();

    // Must cancel and join cleanly even though readOutput() was never called
    stream_runner.cancelAndWait();
    try std.testing.expect(!stream_runner.isBusy());
    try std.testing.expect(!stream_runner.hasPendingOutput());
}
