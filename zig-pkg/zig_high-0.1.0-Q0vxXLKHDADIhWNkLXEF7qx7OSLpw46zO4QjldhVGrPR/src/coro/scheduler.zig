//! Data-oriented cooperative single-thread scheduler for stackless coroutines.
//! Runs heterogeneous stackless tasks with zero OS threads and zero per-task stacks,
//! supporting generational task handles, `yieldNext`, min-heap timers (`sleepMs`),
//! `Waker` wakeups, and `awaitTask` parent/child dependencies.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const mem = @import("mem");

/// Generational task identifier referencing a slot in `Scheduler`.
pub const TaskId = packed struct(u64) {
    index: u32,
    generation: u32,

    pub const none: TaskId = .{
        .index = std.math.maxInt(u32),
        .generation = 0,
    };

    pub fn isNone(self: TaskId) bool {
        return self.index == std.math.maxInt(u32) and self.generation == 0;
    }

    pub fn eql(self: TaskId, other: TaskId) bool {
        return self.index == other.index and self.generation == other.generation;
    }
};

/// Typed handle to a scheduled stackless coroutine returning `T`.
pub fn TaskHandle(comptime T: type) type {
    return struct {
        pub const is_task_handle = true;
        pub const Output = T;

        id: TaskId,
    };
}

/// Poll return type for scheduled stackless tasks implementing `pub fn poll(self: *Self, cx: *CoroCtx) TaskPoll(Output)`.
pub fn TaskPoll(comptime T: type) type {
    return union(enum) {
        pub const is_task_poll = true;
        pub const OutputType = T;

        pending,
        ready: T,
    };
}

/// Non-blocking wakeup handle for re-scheduling a suspended stackless coroutine.
pub const Waker = struct {
    sched: *Scheduler,
    task_id: TaskId,

    pub fn wake(self: Waker) void {
        self.sched.wakeTask(self.task_id);
    }
};

/// Cooperative execution context passed into every `Task.poll(self: *State, cx: *CoroCtx)` call.
pub const CoroCtx = struct {
    sched: *Scheduler,
    id: TaskId,
    stage: u32,
    yield_requested: bool = false,

    pub inline fn taskId(self: *const CoroCtx) TaskId {
        return self.id;
    }

    pub inline fn waker(self: *CoroCtx) Waker {
        return .{ .sched = self.sched, .task_id = self.id };
    }

    /// Advances `stage` to `next_stage` and asks the scheduler to re-queue this task for the next tick.
    pub inline fn yieldNext(self: *CoroCtx, next_stage: u32) void {
        self.stage = next_stage;
        self.yield_requested = true;
    }

    /// Suspends this task until `ns` nanoseconds have elapsed on the scheduler clock.
    pub fn sleepNs(self: *CoroCtx, next_stage: u32, ns: i96) void {
        self.stage = next_stage;
        if (ns <= 0) {
            self.yield_requested = true;
            return;
        }
        self.sched.scheduleTimerNs(self.id, ns);
    }

    /// Suspends this task until `ms` milliseconds have elapsed on the scheduler clock.
    pub fn sleepMs(self: *CoroCtx, next_stage: u32, ms: i64) void {
        self.sleepNs(next_stage, @as(i96, ms) * std.time.ns_per_ms);
    }

    /// Checks whether `child` has finished. If complete, returns its output value immediately;
    /// otherwise sets `cx.stage = next_stage`, registers this task as a waiter on `child`, and returns `null`.
    pub fn awaitTask(self: *CoroCtx, comptime R: type, next_stage: u32, child: TaskHandle(R)) ?R {
        if (self.sched.tryResult(child)) |val| {
            return val;
        }
        self.stage = next_stage;
        self.sched.addWaiter(child.id, self.id);
        return null;
    }
};

const SlotStatus = enum(u8) {
    free,
    waiting,
    completed,
};

const TaskSlot = struct {
    generation: u32 = 1,
    status: SlotStatus = .free,
    queued: bool = false,
    stage: u32 = 0,
    body_ptr: ?*anyopaque = null,
    output_ptr: ?*anyopaque = null,
    poll_fn: ?*const fn (body: *anyopaque, cx: *CoroCtx) bool = null,
    destroy_fn: ?*const fn (alloc: std.mem.Allocator, body: *anyopaque) void = null,
    body_alloc: std.mem.Allocator = undefined,
    waiters: std.ArrayList(TaskId) = .empty,
};

const TimerEntry = struct {
    deadline_ns: i96,
    task_id: TaskId,
};

fn StoredTask(comptime TaskType: type) type {
    return switch (@typeInfo(TaskType)) {
        .@"fn" => *const TaskType,
        else => TaskType,
    };
}

inline fn toStoredTask(task: anytype) StoredTask(@TypeOf(task)) {
    return switch (@typeInfo(@TypeOf(task))) {
        .@"fn" => &task,
        else => task,
    };
}

fn validateTaskPollType(comptime TaskType: type, comptime Ret: type) type {
    if (@typeInfo(Ret) != .@"union" or !@hasDecl(Ret, "is_task_poll")) {
        @compileError(@typeName(TaskType) ++ " task must return coro.TaskPoll(Output), found " ++ @typeName(Ret));
    }
    return Ret.OutputType;
}

fn TaskOutputType(comptime TaskType: type) type {
    switch (@typeInfo(TaskType)) {
        .@"fn" => |f| return validateTaskPollType(TaskType, f.return_type orelse @TypeOf(@as(*const TaskType, undefined)(@as(*CoroCtx, undefined)))),
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| return validateTaskPollType(TaskType, f.return_type orelse @TypeOf(@as(TaskType, undefined)(@as(*CoroCtx, undefined)))),
            else => @compileError(@typeName(TaskType) ++ " must declare `pub fn poll` or be a task callable"),
        },
        .@"struct" => {
            if (@hasDecl(TaskType, "poll")) {
                const fn_info = @typeInfo(@TypeOf(TaskType.poll)).@"fn";
                if (fn_info.param_types.len != 2) {
                    @compileError(@typeName(TaskType) ++ ".poll must take exactly (self: *" ++ @typeName(TaskType) ++ ", cx: *coro.CoroCtx)");
                }
                if ((fn_info.param_types[0] orelse void) != *TaskType) {
                    @compileError(@typeName(TaskType) ++ ".poll first parameter must be *" ++ @typeName(TaskType));
                }
                if ((fn_info.param_types[1] orelse void) != *CoroCtx) {
                    @compileError(@typeName(TaskType) ++ ".poll second parameter must be *coro.CoroCtx");
                }
                const Ret = fn_info.return_type orelse @compileError("poll return type must be concrete");
                return validateTaskPollType(TaskType, Ret);
            }
            if (@hasDecl(TaskType, "call")) {
                const fn_info = @typeInfo(@TypeOf(TaskType.call)).@"fn";
                const p0 = fn_info.param_types[0];
                const SelfArg = if (p0 != null and @typeInfo(p0.?) == .pointer) *const TaskType else TaskType;
                const Ret = fn_info.return_type orelse @TypeOf(@call(.auto, TaskType.call, .{ @as(SelfArg, undefined), @as(*CoroCtx, undefined) }));
                return validateTaskPollType(TaskType, Ret);
            }
            if (@hasDecl(TaskType, "_")) {
                const fn_info = @typeInfo(@TypeOf(TaskType._)).@"fn";
                const Ret = fn_info.return_type orelse @TypeOf(@call(.auto, TaskType._, .{@as(*CoroCtx, undefined)}));
                return validateTaskPollType(TaskType, Ret);
            }
            @compileError(@typeName(TaskType) ++ " must declare `pub fn poll(self: *Self, cx: *coro.CoroCtx)` or `pub fn call`");
        },
        else => @compileError(@typeName(TaskType) ++ " must declare `pub fn poll` or be a task lambda"),
    }
}

inline fn pollTaskState(state: anytype, cx: *CoroCtx) TaskPoll(TaskOutputType(@typeInfo(@TypeOf(state)).pointer.child)) {
    const S = @typeInfo(@TypeOf(state)).pointer.child;
    switch (@typeInfo(S)) {
        .pointer => return state.*(cx),
        .@"struct" => {
            if (comptime @hasDecl(S, "poll")) return state.poll(cx);
            if (comptime @hasDecl(S, "call")) {
                const finfo = @typeInfo(@TypeOf(S.call)).@"fn";
                const p0 = finfo.param_types[0];
                if (comptime p0 != null and @typeInfo(p0.?) == .pointer) {
                    return @call(.auto, S.call, .{ state, cx });
                }
                return @call(.auto, S.call, .{ state.*, cx });
            }
            return @call(.auto, S._, .{cx});
        },
        else => unreachable,
    }
}

/// Single-threaded cooperative scheduler for stackless coroutines.
/// Supports `var sched: Scheduler = .{};` zero-init in `.ambient` mode and
/// explicit `Scheduler.init(alloc, io)` in `.explicit` mode.
pub const Scheduler = struct {
    explicit_alloc: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},
    explicit_io: if (config.is_explicit) std.Io else void = if (config.is_explicit) undefined else {},
    slots: std.ArrayList(TaskSlot) = .empty,
    free_indices: std.ArrayList(u32) = .empty,
    ready_queue: std.ArrayList(TaskId) = .empty,
    ready_head: usize = 0,
    timers: std.ArrayList(TimerEntry) = .empty,
    active_tasks: usize = 0,

    pub const init = if (config.is_ambient) struct {
        pub fn init() Scheduler {
            return .{};
        }
    }.init else struct {
        pub fn init(alloc: std.mem.Allocator, io: std.Io) Scheduler {
            return .{
                .explicit_alloc = alloc,
                .explicit_io = io,
            };
        }
    }.init;

    inline fn pointerFreeAlloc(self: *const Scheduler) std.mem.Allocator {
        return if (comptime config.is_ambient) runtime.atomicAllocator() else self.explicit_alloc;
    }

    inline fn scannableAlloc(self: *const Scheduler) std.mem.Allocator {
        return if (comptime config.is_ambient) runtime.defaultAllocator() else self.explicit_alloc;
    }

    inline fn activeIo(self: *const Scheduler) std.Io {
        return if (comptime config.is_ambient) runtime.defaultIo() else self.explicit_io;
    }

    inline fn readyCount(self: *const Scheduler) usize {
        return self.ready_queue.items.len - self.ready_head;
    }

    pub fn deinit(self: *Scheduler) void {
        const pf_alloc = self.pointerFreeAlloc();
        const sc_alloc = self.scannableAlloc();

        for (self.slots.items) |*slot| {
            if (slot.body_ptr) |body| {
                if (slot.destroy_fn) |destroy| {
                    destroy(slot.body_alloc, body);
                }
                slot.body_ptr = null;
            }
            slot.waiters.deinit(pf_alloc);
        }
        self.slots.deinit(sc_alloc);
        self.free_indices.deinit(pf_alloc);
        self.ready_queue.deinit(pf_alloc);
        self.timers.deinit(pf_alloc);
        self.ready_head = 0;
        self.active_tasks = 0;
    }

    pub fn activeCount(self: *const Scheduler) usize {
        return self.active_tasks;
    }

    /// Spawns a stackless coroutine task without panicking on OOM.
    pub fn spawnFallible(self: *Scheduler, task: anytype) std.mem.Allocator.Error!TaskHandle(TaskOutputType(@TypeOf(task))) {
        const TaskType = StoredTask(@TypeOf(task));
        const Output = TaskOutputType(TaskType);
        const Body = struct {
            state: TaskType,
            output: ?Output = null,
        };

        const body_alloc = if (comptime config.is_ambient) mem.allocFor(Body) else self.explicit_alloc;
        const body = try body_alloc.create(Body);
        errdefer body_alloc.destroy(body);
        body.* = .{ .state = toStoredTask(task) };

        const callbacks = struct {
            fn pollFn(raw: *anyopaque, cx: *CoroCtx) bool {
                const b: *Body = @ptrCast(@alignCast(raw));
                switch (pollTaskState(&b.state, cx)) {
                    .pending => return false,
                    .ready => |val| {
                        b.output = val;
                        return true;
                    },
                }
            }

            fn destroyFn(alloc: std.mem.Allocator, raw: *anyopaque) void {
                const b: *Body = @ptrCast(@alignCast(raw));
                alloc.destroy(b);
            }
        };

        const pf_alloc = self.pointerFreeAlloc();
        const sc_alloc = self.scannableAlloc();

        try self.ready_queue.ensureUnusedCapacity(pf_alloc, 1);

        var idx: u32 = undefined;
        var gen_num: u32 = 1;
        if (self.free_indices.items.len > 0) {
            idx = self.free_indices.pop().?;
            gen_num = self.slots.items[idx].generation;
            self.slots.items[idx] = .{
                .generation = gen_num,
                .status = .waiting,
                .queued = true,
                .stage = 0,
                .body_ptr = body,
                .output_ptr = @ptrCast(&body.output),
                .poll_fn = callbacks.pollFn,
                .destroy_fn = callbacks.destroyFn,
                .body_alloc = body_alloc,
                .waiters = .empty,
            };
        } else {
            idx = @intCast(self.slots.items.len);
            try self.slots.append(sc_alloc, .{
                .generation = 1,
                .status = .waiting,
                .queued = true,
                .stage = 0,
                .body_ptr = body,
                .output_ptr = @ptrCast(&body.output),
                .poll_fn = callbacks.pollFn,
                .destroy_fn = callbacks.destroyFn,
                .body_alloc = body_alloc,
                .waiters = .empty,
            });
        }

        const id: TaskId = .{ .index = idx, .generation = gen_num };
        self.ready_queue.appendAssumeCapacity(id);
        self.active_tasks += 1;
        return .{ .id = id };
    }

    pub const spawn = struct {
        pub fn spawn(self: *Scheduler, task: anytype) config.OomResult(TaskHandle(TaskOutputType(@TypeOf(task)))) {
            return config.unwrapOom(self.spawnFallible(task));
        }
    }.spawn;

    /// Schedules `id` onto the ready queue if the handle is still active and not already queued.
    pub fn wakeTask(self: *Scheduler, id: TaskId) void {
        if (id.isNone() or id.index >= self.slots.items.len) return;
        const slot = &self.slots.items[id.index];
        if (slot.generation != id.generation or slot.status != .waiting or slot.queued) return;
        slot.queued = true;
        self.ready_queue.append(self.pointerFreeAlloc(), id) catch @panic("OOM");
    }

    fn addWaiter(self: *Scheduler, target: TaskId, waiter: TaskId) void {
        if (target.index >= self.slots.items.len) return;
        const slot = &self.slots.items[target.index];
        if (slot.generation != target.generation or slot.status != .waiting) return;
        for (slot.waiters.items) |existing| {
            if (existing.eql(waiter)) return;
        }
        slot.waiters.append(self.pointerFreeAlloc(), waiter) catch @panic("OOM");
    }

    fn scheduleTimerNs(self: *Scheduler, id: TaskId, delay_ns: i96) void {
        const now_ns = std.Io.Timestamp.now(self.activeIo(), .awake).toNanoseconds();
        const deadline = now_ns + delay_ns;
        self.pushTimer(.{ .deadline_ns = deadline, .task_id = id });
    }

    fn pushTimer(self: *Scheduler, entry: TimerEntry) void {
        const pf_alloc = self.pointerFreeAlloc();
        self.timers.append(pf_alloc, entry) catch @panic("OOM");
        var i = self.timers.items.len - 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (self.timers.items[parent].deadline_ns <= self.timers.items[i].deadline_ns) break;
            std.mem.swap(TimerEntry, &self.timers.items[parent], &self.timers.items[i]);
            i = parent;
        }
    }

    fn popTimer(self: *Scheduler) ?TimerEntry {
        if (self.timers.items.len == 0) return null;
        const top = self.timers.items[0];
        const last = self.timers.pop().?;
        if (self.timers.items.len > 0) {
            self.timers.items[0] = last;
            var i: usize = 0;
            const n = self.timers.items.len;
            while (true) {
                const left = 2 * i + 1;
                const right = left + 1;
                var smallest = i;
                if (left < n and self.timers.items[left].deadline_ns < self.timers.items[smallest].deadline_ns) {
                    smallest = left;
                }
                if (right < n and self.timers.items[right].deadline_ns < self.timers.items[smallest].deadline_ns) {
                    smallest = right;
                }
                if (smallest == i) break;
                std.mem.swap(TimerEntry, &self.timers.items[i], &self.timers.items[smallest]);
                i = smallest;
            }
        }
        return top;
    }

    fn wakeExpiredTimers(self: *Scheduler) void {
        if (self.timers.items.len == 0) return;
        const now_ns = std.Io.Timestamp.now(self.activeIo(), .awake).toNanoseconds();
        while (self.timers.items.len > 0 and self.timers.items[0].deadline_ns <= now_ns) {
            const expired = self.popTimer().?;
            self.wakeTask(expired.task_id);
        }
    }

    fn compactReadyQueue(self: *Scheduler) void {
        if (self.ready_head == 0) return;
        const remaining = self.ready_queue.items.len - self.ready_head;
        if (remaining == 0) {
            self.ready_queue.clearRetainingCapacity();
            self.ready_head = 0;
            return;
        }
        if (self.ready_head >= 64 and self.ready_head * 2 >= self.ready_queue.items.len) {
            std.mem.copyForwards(TaskId, self.ready_queue.items[0..remaining], self.ready_queue.items[self.ready_head..]);
            self.ready_queue.shrinkRetainingCapacity(remaining);
            self.ready_head = 0;
        }
    }

    /// Wakes expired timers and polls one snapshot turn of all currently ready tasks.
    /// Returns the number of task polls executed during this tick.
    pub fn tick(self: *Scheduler) usize {
        self.wakeExpiredTimers();

        const turn_end = self.ready_queue.items.len;
        var polled: usize = 0;

        while (self.ready_head < turn_end) {
            const id = self.ready_queue.items[self.ready_head];
            self.ready_head += 1;

            if (id.index >= self.slots.items.len) continue;
            var slot = &self.slots.items[id.index];
            if (slot.generation != id.generation or slot.status != .waiting) continue;

            slot.queued = false;
            const body = slot.body_ptr orelse continue;
            const poll_fn = slot.poll_fn orelse continue;

            var cx: CoroCtx = .{
                .sched = self,
                .id = id,
                .stage = slot.stage,
            };

            const finished = poll_fn(body, &cx);
            polled += 1;

            // Re-index `slots` after `poll_fn` in case user code spawned child tasks.
            slot = &self.slots.items[id.index];
            slot.stage = cx.stage;

            if (finished) {
                slot.status = .completed;
                self.active_tasks -= 1;

                var i: usize = 0;
                while (i < self.slots.items[id.index].waiters.items.len) : (i += 1) {
                    const waiter_id = self.slots.items[id.index].waiters.items[i];
                    self.wakeTask(waiter_id);
                }
                self.slots.items[id.index].waiters.deinit(self.pointerFreeAlloc());
                self.slots.items[id.index].waiters = .empty;
            } else if (cx.yield_requested) {
                self.wakeTask(id);
            }
        }

        self.compactReadyQueue();
        return polled;
    }

    fn runImpl(self: *Scheduler) std.Io.Cancelable!void {
        const io = self.activeIo();
        while (self.active_tasks > 0) {
            _ = self.tick();
            if (self.readyCount() == 0) {
                self.wakeExpiredTimers();
                if (self.readyCount() > 0) continue;
                if (self.timers.items.len == 0) break;

                const now_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds();
                const next_deadline = self.timers.items[0].deadline_ns;
                if (next_deadline > now_ns) {
                    try io.sleep(.fromNanoseconds(next_deadline - now_ns), .awake);
                }
            }
        }
    }

    /// Drives scheduled stackless coroutines until completion (or until parked with no timers).
    pub const run = if (config.oom_panics) struct {
        pub fn run(self: *Scheduler) void {
            self.runImpl() catch |err| @panic(@errorName(err));
        }
    }.run else struct {
        pub fn run(self: *Scheduler) std.Io.Cancelable!void {
            return self.runImpl();
        }
    }.run;

    /// Returns the output of `handle` if the task has completed, else `null`.
    pub fn tryResult(self: *const Scheduler, handle: anytype) ?@TypeOf(handle).Output {
        const HandleT = @TypeOf(handle);
        comptime {
            if (!@hasDecl(HandleT, "is_task_handle")) {
                @compileError("Expected TaskHandle(T), found " ++ @typeName(HandleT));
            }
        }
        const Output = HandleT.Output;
        const id = handle.id;
        if (id.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[id.index];
        if (slot.generation != id.generation or slot.status != .completed) return null;
        if (comptime Output == void) return {};
        const opt_ptr: *const ?Output = @ptrCast(@alignCast(slot.output_ptr.?));
        return opt_ptr.*;
    }

    /// Returns the output of a completed `handle` (asserts task completion).
    pub fn result(self: *const Scheduler, handle: anytype) @TypeOf(handle).Output {
        return self.tryResult(handle).?;
    }
};
