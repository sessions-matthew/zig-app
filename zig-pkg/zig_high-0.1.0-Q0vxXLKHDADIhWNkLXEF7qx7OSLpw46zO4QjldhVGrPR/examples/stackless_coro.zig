//! Zero-init stackless coroutines & cooperative single-thread scheduler example (`zig build run-coro`).
//! Demonstrates:
//! 1. Zero-allocation stackless `unfold` generator pipelined into `Sequence`
//! 2. Asymmetric `makeCoro` state machine driven via `resumeWith(input)`
//! 3. 1,000 tiny stackless tasks scheduled on one thread with `AsyncQueue`, `sleepMs`, and `awaitTask`

const zhigh = @import("zhigh");

const FibGen = struct {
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

const FrameDecoder = struct {
    acc: u32 = 0,
    frames: usize = 0,

    pub fn step(self: *@This(), cx: *zhigh.StepCtx(u32, usize), chunk: []const u8) zhigh.Poll(u32, usize) {
        if (chunk.len == 0) return cx.finish(self.frames);
        for (chunk) |b| {
            self.acc += b;
        }
        self.frames += 1;
        return cx.yieldAt(0, self.acc);
    }
};

pub fn main() void {
    // 1. Lazy stackless infinite Fibonacci generator pipelined into Sequence (zero heap allocation)
    const fib = zhigh.unfold(FibGen{}, FibGen.nextFib);
    const fib_sum = fib.seq().take(10).filter(zhigh.gt(@as(u64, 0))).sum();
    zhigh.println(.{ "[coro/unfold] first 10 Fibonacci sum =", fib_sum });

    // 2. Asymmetric stackless coroutine driven with `.resumeWith(chunk)`
    var decoder = zhigh.makeCoro(FrameDecoder{});
    const r1 = decoder.resumeWith("abc");
    const r2 = decoder.resumeWith("xyz");
    const r3 = decoder.resumeWith("");
    zhigh.println(.{ "[coro/asymmetric] after frame1:", r1.yielded, "| frame2:", r2.yielded, "| frames:", r3.done });

    // 3. Cooperative single-thread Scheduler running 1,000 stackless tasks + AsyncQueue + sleepMs + awaitTask
    var sched: zhigh.Scheduler = .{};
    defer sched.deinit();

    const MicroWorker = struct {
        id: u64,
        step: u8 = 0,

        pub fn poll(self: *@This(), cx: *zhigh.CoroCtx) zhigh.TaskPoll(u64) {
            if (self.step < 2) {
                self.step += 1;
                cx.yieldNext(0);
                return .pending;
            }
            return .{ .ready = self.id + 1 };
        }
    };

    var handles: [1000]zhigh.TaskHandle(u64) = undefined;
    for (0..1000) |i| {
        handles[i] = sched.spawn(MicroWorker{ .id = @intCast(i) });
    }

    var q = zhigh.asyncQueue(i64, 4);
    defer q.deinit();

    const Producer = struct {
        queue: *zhigh.AsyncQueue(i64),
        cur: i64 = 1,

        pub fn poll(self: *@This(), cx: *zhigh.CoroCtx) zhigh.TaskPoll(void) {
            while (self.cur <= 5) {
                if (!self.queue.pollSend(cx, self.cur * 10)) {
                    return .pending;
                }
                self.cur += 1;
            }
            self.queue.close();
            return .{ .ready = {} };
        }
    };

    const TimedReducer = struct {
        queue: *zhigh.AsyncQueue(i64),
        acc: i64 = 0,

        pub fn poll(self: *@This(), cx: *zhigh.CoroCtx) zhigh.TaskPoll(i64) {
            switch (cx.stage) {
                0 => {
                    while (true) {
                        switch (self.queue.pollRecv(cx)) {
                            .item => |v| self.acc += v,
                            .pending => return .pending,
                            .closed => {
                                cx.sleepMs(1, 5);
                                return .pending;
                            },
                        }
                    }
                },
                else => return .{ .ready = self.acc },
            }
        }
    };

    const Supervisor = struct {
        child: zhigh.TaskHandle(i64),

        pub fn poll(self: *@This(), cx: *zhigh.CoroCtx) zhigh.TaskPoll(i64) {
            const total = cx.awaitTask(i64, 1, self.child) orelse return .pending;
            return .{ .ready = total * 2 };
        }
    };

    _ = sched.spawn(Producer{ .queue = &q });
    const reducer_h = sched.spawn(TimedReducer{ .queue = &q });
    const sup_h = sched.spawn(Supervisor{ .child = reducer_h });

    sched.run();

    var micro_sum: u64 = 0;
    for (handles) |h| micro_sum += sched.result(h);

    zhigh.println(.{
        "[coro/scheduler] 1000 tasks size:",
        @sizeOf(MicroWorker),
        "bytes each | sum:",
        micro_sum,
        "| awaited queue*2:",
        sched.result(sup_h),
    });
}
