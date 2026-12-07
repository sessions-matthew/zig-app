//! Stackless Coroutines & Cooperative Micro-Task Scheduler for `zig-high`.
//! Provides:
//! - Zero-allocation stackless state-machine coroutines & generators (`Coro`, `Generator`, `unfold`, `gen`, `makeCoro`)
//! - Cooperative single-thread `Scheduler` for running 1,000s of tiny stackless tasks without OS thread stacks
//! - Cooperative waker synchronization primitives (`Oneshot`, `AsyncQueue`)

const std = @import("std");
const config = @import("config");
const collections = if (config.enable_collections) @import("collections") else struct {};

pub const generator = @import("generator.zig");
pub const scheduler = @import("scheduler.zig");
pub const sync = @import("sync.zig");

pub const CoroStatus = generator.CoroStatus;
pub const Poll = generator.Poll;
pub const StepCtx = generator.StepCtx;
pub const Coro = generator.Coro;
pub const Generator = generator.Generator;
pub const makeCoro = generator.makeCoro;
pub const unfold = generator.unfold;
pub const gen = generator.gen;

pub const TaskId = scheduler.TaskId;
pub const TaskHandle = scheduler.TaskHandle;
pub const TaskPoll = scheduler.TaskPoll;
pub const Waker = scheduler.Waker;
pub const CoroCtx = scheduler.CoroCtx;
pub const Scheduler = scheduler.Scheduler;

pub const RecvPoll = sync.RecvPoll;
pub const Oneshot = sync.Oneshot;
pub const AsyncQueue = sync.AsyncQueue;

/// Constructs a bounded cooperative `AsyncQueue(T)` (zero allocator arg in `.ambient` mode).
pub const asyncQueue = if (config.is_ambient) struct {
    pub fn asyncQueue(comptime T: type, capacity: usize) config.OomResult(AsyncQueue(T)) {
        return AsyncQueue(T).init(capacity);
    }
}.asyncQueue else struct {
    pub fn asyncQueue(alloc: std.mem.Allocator, comptime T: type, capacity: usize) config.OomResult(AsyncQueue(T)) {
        return AsyncQueue(T).init(alloc, capacity);
    }
}.asyncQueue;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Zero-alloc unfold generator and stage-driven StepCtx + Sequence" {
    const FibState = struct {
        a: u64 = 0,
        b: u64 = 1,

        fn nextFib(self: *@This()) ?u64 {
            const cur = self.a;
            const nxt = self.a + self.b;
            self.a = self.b;
            self.b = nxt;
            return cur;
        }
    };

    var fib = unfold(FibState{}, FibState.nextFib);
    try std.testing.expectEqual(@as(?u64, 0), fib.next());
    try std.testing.expectEqual(@as(?u64, 1), fib.next());
    try std.testing.expectEqual(@as(?u64, 1), fib.next());
    try std.testing.expectEqual(@as(?u64, 2), fib.next());

    if (comptime config.enable_collections) {
        const fresh_fib = unfold(FibState{}, FibState.nextFib);
        const total = fresh_fib.seq().take(7).filter(collections.combinators.gt(@as(u64, 0))).sum();
        // 1 + 1 + 2 + 3 + 5 + 8 = 20
        try std.testing.expectEqual(@as(u64, 20), total);
    }

    const RangeMachine = struct {
        cur: i32,
        end: i32,
        emitted: usize = 0,

        pub fn step(self: *@This(), cx: *StepCtx(i32, usize)) Poll(i32, usize) {
            switch (cx.stage) {
                0 => {
                    if (self.cur >= self.end) return cx.finish(self.emitted);
                    const v = self.cur;
                    self.cur += 1;
                    self.emitted += 1;
                    return cx.yieldAt(0, v * 10);
                },
                else => unreachable,
            }
        }
    };

    var co = makeCoro(RangeMachine{ .cur = 1, .end = 4 });
    try std.testing.expectEqual(CoroStatus.initial, co.status());
    try std.testing.expectEqual(@as(?i32, 10), co.next());
    try std.testing.expectEqual(CoroStatus.suspended, co.status());
    try std.testing.expectEqual(@as(?i32, 20), co.next());
    try std.testing.expectEqual(@as(?i32, 30), co.next());
    try std.testing.expectEqual(@as(?i32, null), co.next());
    try std.testing.expect(co.isDone());
    try std.testing.expectEqual(@as(?usize, 3), co.returnValue());
}

test "Asymmetric resumeWith(input) and fallible stackless coroutine" {
    const ParserErr = error{NegativeInput};

    const AccumMachine = struct {
        total: i32 = 0,

        pub fn step(self: *@This(), cx: *StepCtx(i32, i32), input: i32) ParserErr!Poll(i32, i32) {
            if (input < 0) return error.NegativeInput;
            switch (cx.stage) {
                0 => {
                    if (input == 0) return cx.finish(self.total);
                    self.total += input;
                    return cx.yieldAt(0, self.total);
                },
                else => unreachable,
            }
        }
    };

    var ok = makeCoro(AccumMachine{});
    try std.testing.expectEqual(Poll(i32, i32){ .yielded = 10 }, try ok.resumeWith(10));
    try std.testing.expectEqual(Poll(i32, i32){ .yielded = 25 }, try ok.resumeWith(15));
    try std.testing.expectEqual(Poll(i32, i32){ .done = 25 }, try ok.resumeWith(0));
    try std.testing.expectEqual(@as(?i32, 25), ok.returnValue());

    var bad = makeCoro(AccumMachine{});
    try std.testing.expectError(error.NegativeInput, bad.resumeWith(-5));
    try std.testing.expect(bad.isDone());
}

test "Scheduler 1,000 tiny stackless tasks, yieldNext, timers, and awaitTask" {
    const WorkerTask = struct {
        val: u64,
        step: u8 = 0,

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(u64) {
            if (self.step < 2) {
                self.step += 1;
                self.val += 1;
                cx.yieldNext(0);
                return .pending;
            }
            return .{ .ready = self.val };
        }
    };

    try std.testing.expect(@sizeOf(WorkerTask) <= 32);

    var sched = if (config.is_ambient)
        Scheduler.init()
    else
        Scheduler.init(std.testing.allocator, std.testing.io);
    defer sched.deinit();

    var handles: [1000]TaskHandle(u64) = undefined;
    for (0..1000) |i| {
        const h = try config.asErrorUnion(sched.spawn(WorkerTask{ .val = @intCast(i) }));
        handles[i] = h;
    }

    const ChildTask = struct {
        base: u64,

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(u64) {
            switch (cx.stage) {
                0 => {
                    cx.sleepMs(1, 5);
                    return .pending;
                },
                else => return .{ .ready = self.base * 2 },
            }
        }
    };

    const ParentTask = struct {
        child: ?TaskHandle(u64) = null,

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(u64) {
            switch (cx.stage) {
                0 => {
                    self.child = cx.sched.spawn(ChildTask{ .base = 21 }) catch |err| @panic(@errorName(err));
                    if (cx.awaitTask(u64, 1, self.child.?)) |v| return .{ .ready = v + 8 };
                    return .pending;
                },
                else => {
                    if (cx.awaitTask(u64, 1, self.child.?)) |v| return .{ .ready = v + 8 };
                    return .pending;
                },
            }
        }
    };

    // Wait: use spawnFallible in ParentTask so explicit+error mode compiles identically too!
    _ = ParentTask;
    const SafeParentTask = struct {
        child: ?TaskHandle(u64) = null,

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(u64) {
            switch (cx.stage) {
                0 => {
                    self.child = cx.sched.spawnFallible(ChildTask{ .base = 21 }) catch |err| @panic(@errorName(err));
                    if (cx.awaitTask(u64, 1, self.child.?)) |v| return .{ .ready = v + 8 };
                    return .pending;
                },
                else => {
                    if (cx.awaitTask(u64, 1, self.child.?)) |v| return .{ .ready = v + 8 };
                    return .pending;
                },
            }
        }
    };

    const parent_h = try config.asErrorUnion(sched.spawn(SafeParentTask{}));

    if (comptime config.oom_panics) sched.run() else try sched.run();

    try std.testing.expectEqual(@as(usize, 0), sched.activeCount());
    try std.testing.expectEqual(@as(?u64, 50), sched.tryResult(parent_h));

    var sum_last: u64 = 0;
    for (handles) |h| {
        sum_last += sched.result(h);
    }
    // sum_{i=0..999} (i + 2) = 999*1000/2 + 2000 = 501500
    try std.testing.expectEqual(@as(u64, 501500), sum_last);
}

test "Cooperative AsyncQueue(i64) backpressure and Oneshot(u64)" {
    var sched = if (config.is_ambient)
        Scheduler.init()
    else
        Scheduler.init(std.testing.allocator, std.testing.io);
    defer sched.deinit();

    var q = if (config.is_ambient)
        try config.asErrorUnion(asyncQueue(i64, 2))
    else
        try config.asErrorUnion(asyncQueue(std.testing.allocator, i64, 2));
    defer q.deinit();

    var done_sig: Oneshot(u64) = .{};

    const Producer = struct {
        q: *AsyncQueue(i64),
        sent: i64 = 1,

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(void) {
            while (self.sent <= 6) {
                if (!self.q.pollSend(cx, self.sent)) {
                    return .pending;
                }
                self.sent += 1;
            }
            self.q.close();
            return .{ .ready = {} };
        }
    };

    const Consumer = struct {
        q: *AsyncQueue(i64),
        sig: *Oneshot(u64),
        acc: u64 = 0,

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(u64) {
            while (true) {
                switch (self.q.pollRecv(cx)) {
                    .item => |v| self.acc += @intCast(v),
                    .pending => return .pending,
                    .closed => {
                        self.sig.resolve(self.acc);
                        return .{ .ready = self.acc };
                    },
                }
            }
        }
    };

    const Observer = struct {
        sig: *Oneshot(u64),

        pub fn poll(self: *@This(), cx: *CoroCtx) TaskPoll(u64) {
            switch (self.sig.pollRecv(cx)) {
                .item => |v| return .{ .ready = v * 10 },
                .pending => return .pending,
                .closed => return .{ .ready = 0 },
            }
        }
    };

    _ = try config.asErrorUnion(sched.spawn(Producer{ .q = &q }));
    const cons_h = try config.asErrorUnion(sched.spawn(Consumer{ .q = &q, .sig = &done_sig }));
    const obs_h = try config.asErrorUnion(sched.spawn(Observer{ .sig = &done_sig }));

    if (comptime config.oom_panics) sched.run() else try sched.run();

    try std.testing.expectEqual(@as(?u64, 21), sched.tryResult(cons_h));
    try std.testing.expectEqual(@as(?u64, 210), sched.tryResult(obs_h));
}
