//! Go + Kotlin/JS-inspired structured concurrency (`WaitGroup`, `ErrGroup`, `Chan`, `Select`, `Promise`/`Future`)
//! powered by Zig 0.17 `std.Io` with automatic Boehm GC worker-thread registration.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str = if (config.enable_strings) @import("str") else struct {};
pub const coro = if (config.enable_coro) @import("coro") else struct {};

pub const chan = @import("chan.zig");
pub const go_mod = @import("go.zig");
pub const select_mod = @import("select.zig");
pub const promise = @import("promise.zig");

pub const Chan = chan.Chan;
pub const WaitGroup = go_mod.WaitGroup;
pub const ErrGroup = go_mod.ErrGroup;
pub const go = go_mod.go;
pub const goFn = go_mod.goFn;
pub const spawn = go_mod.spawn;
pub const waitAll = go_mod.waitAll;
pub const Select = select_mod.Select;
pub const select = select_mod.select;
pub const Future = promise.Future;
pub const Promise = promise.Promise;
pub const future = promise.future;
pub const all = promise.all;
pub const allFn = promise.allFn;

pub const sleepMs = if (config.is_ambient) struct {
    pub fn sleepMs(ms: i64) void {
        runtime.defaultIo().sleep(.fromMilliseconds(ms), .awake) catch {};
    }
}.sleepMs else struct {
    pub fn sleepMs(io: std.Io, ms: i64) std.Io.Cancelable!void {
        return io.sleep(.fromMilliseconds(ms), .awake);
    }
}.sleepMs;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

fn producerWorker(ch: Chan(u64), io_opt: ?std.Io, start: u64, count_n: u64) void {
    var i: u64 = 0;
    while (i < count_n) : (i += 1) {
        if (config.is_ambient) {
            if (comptime config.oom_panics) ch.send(start + i) else ch.send(start + i) catch return;
        } else {
            ch.send(io_opt.?, start + i) catch return;
        }
    }
}

test "WaitGroup.closeWhenDone and Chan(u64) fan-out/fan-in" {
    const ch = if (config.is_ambient)
        try config.asErrorUnion(Chan(u64).init(4))
    else
        try config.asErrorUnion(Chan(u64).init(std.testing.allocator, 4));
    defer ch.deinit();

    var wg = WaitGroup.init();
    const io_opt: ?std.Io = if (config.is_ambient) null else std.testing.io;

    for (0..4) |worker_idx| {
        const base = @as(u64, worker_idx) * 10 + 1;
        if (config.is_ambient) {
            if (comptime config.oom_panics)
                wg.go(producerWorker, .{ ch, io_opt, base, 5 })
            else
                try wg.go(producerWorker, .{ ch, io_opt, base, 5 });
        } else {
            try wg.go(std.testing.io, producerWorker, .{ ch, io_opt, base, 5 });
        }
    }

    if (config.is_ambient) {
        wg.closeWhenDone(ch);
    } else {
        try wg.closeWhenDone(std.testing.io, ch);
    }

    var total: u64 = 0;
    var received: usize = 0;
    while (blk: {
        if (config.is_ambient) {
            break :blk if (comptime config.oom_panics) ch.recv() else try ch.recv();
        } else {
            break :blk try ch.recv(std.testing.io);
        }
    }) |val| {
        total += val;
        received += 1;
    }

    waitAll();
    try std.testing.expectEqual(@as(usize, 20), received);
    try std.testing.expectEqual(@as(u64, 360), total);
}

test "Unbuffered rendezvous Chan(u32) + one-liner all() + expression select()" {
    const ch = if (config.is_ambient)
        try config.asErrorUnion(Chan(u32).init(0))
    else
        try config.asErrorUnion(Chan(u32).init(std.testing.allocator, 0));
    defer ch.deinit();

    var wg = WaitGroup.init();
    const sender = struct {
        fn run(c: Chan(u32)) void {
            if (config.is_ambient) {
                if (comptime config.oom_panics) c.send(99) else c.send(99) catch {};
                c.close();
            } else {
                c.send(std.testing.io, 99) catch {};
                c.close(std.testing.io);
            }
        }
    }.run;
    if (config.is_ambient) {
        if (comptime config.oom_panics) wg.go(sender, .{ch}) else try wg.go(sender, .{ch});
    } else {
        try wg.go(std.testing.io, sender, .{ch});
    }

    const got = if (config.is_ambient)
        (if (comptime config.oom_panics) ch.recv() else try ch.recv())
    else
        try ch.recv(std.testing.io);
    try std.testing.expectEqual(@as(?u32, 99), got);
    if (config.is_ambient) {
        if (comptime config.oom_panics) wg.wait() else try wg.wait();
    } else {
        try wg.wait(std.testing.io);
    }

    // One-liner tuple all()
    const compute = struct {
        fn run(x: i32) i32 {
            return x * 10;
        }
    }.run;
    const res = if (config.is_ambient)
        (if (comptime config.oom_panics)
            all(.{ .{ compute, .{1} }, .{ compute, .{2} }, .{ compute, .{3} } })
        else
            try all(.{ .{ compute, .{1} }, .{ compute, .{2} }, .{ compute, .{3} } }))
    else
        try all(std.testing.io, .{ .{ compute, .{1} }, .{ compute, .{2} }, .{ compute, .{3} } });
    try std.testing.expectEqual([3]i32{ 10, 20, 30 }, res);

    // Expression-based select()
    const Cases = union(enum) {
        fast: i32,
        slow: i32,
    };
    const fastFn = struct {
        fn run() i32 {
            return 7;
        }
    }.run;
    const slowFn = struct {
        fn run() i32 {
            if (config.is_ambient) {
                sleepMs(30);
            } else {
                sleepMs(std.testing.io, 30) catch {};
            }
            return 9;
        }
    }.run;
    const first = if (config.is_ambient)
        (if (comptime config.oom_panics)
            select(Cases, .{ .fast = fastFn, .slow = slowFn })
        else
            try select(Cases, .{ .fast = fastFn, .slow = slowFn }))
    else
        try select(std.testing.io, Cases, .{ .fast = fastFn, .slow = slowFn });
    try std.testing.expect(first == .fast or first == .slow);
}

test "Multithreaded GC string allocation across concurrent workers" {
    if (comptime !config.enable_strings or !config.is_ambient) return;

    const ch = try config.asErrorUnion(Chan(str.String).init(16));
    defer ch.deinit();

    var wg = WaitGroup.init();
    const strWorker = struct {
        fn run(c: Chan(str.String), id: usize) void {
            for (0..50) |j| {
                const s = str.String.fmtWithAlloc(
                    runtime.atomicAllocator(),
                    "worker-{d}-message-payload-{d}-exceeding-sso",
                    .{ id, j },
                ) catch return;
                if (comptime config.oom_panics) c.send(s) else c.send(s) catch return;
            }
        }
    }.run;

    for (0..8) |w| {
        if (comptime config.oom_panics) wg.go(strWorker, .{ ch, w }) else try wg.go(strWorker, .{ ch, w });
    }
    wg.closeWhenDone(ch);

    var count: usize = 0;
    while (if (comptime config.oom_panics) ch.recv() else try ch.recv()) |s| {
        var owned = s;
        defer owned.deinit();
        try std.testing.expect(owned.startsWith("worker-"));
        count += 1;
    }
    waitAll();
    try std.testing.expectEqual(@as(usize, 400), count);
}

test "ErrGroup captures first worker error" {
    var eg = ErrGroup.init();
    const okTask = struct {
        fn run() !void {}
    }.run;
    const failTask = struct {
        fn run() !void {
            return error.WorkerBoom;
        }
    }.run;

    if (config.is_ambient) {
        if (comptime config.oom_panics) {
            eg.go(okTask, .{});
            eg.go(failTask, .{});
        } else {
            try eg.go(okTask, .{});
            try eg.go(failTask, .{});
        }
        try std.testing.expectError(error.WorkerBoom, eg.wait());
    } else {
        try eg.go(std.testing.io, okTask, .{});
        try eg.go(std.testing.io, failTask, .{});
        try std.testing.expectError(error.WorkerBoom, eg.wait(std.testing.io));
    }
}

test "Closure concurrency: WaitGroup.goFn, Promise.spawnFn, and allFn with func.bind & func.closure" {
    const func = @import("func");

    const base: i32 = 100;
    if (config.is_ambient) {
        var hits = std.atomic.Value(i32).init(0);
        var wg = WaitGroup.init();
        const task = func.bind(.{ .hits = &hits, .delta = base }, struct {
            fn run(c: anytype) void {
                _ = c.hits.fetchAdd(@intCast(c.delta), .monotonic);
            }
        }.run);

        if (comptime config.oom_panics) wg.goFn(task) else try wg.goFn(task);
        if (comptime config.oom_panics) wg.wait() else try wg.wait();
        try std.testing.expectEqual(@as(i32, 100), hits.load(.monotonic));

        const f1 = func.bind(.{ .v = 7 }, struct {
            fn run(c: anytype) i64 {
                return c.v * 2;
            }
        }.run);
        const f2 = try config.asErrorUnion(func.closure(.{9}, struct {
            pub fn _(v: i64) i64 {
                return v * 3;
            }
        }));

        const res = if (comptime config.oom_panics) allFn(.{ f1, f2 }) else try allFn(.{ f1, f2 });
        try std.testing.expectEqual([2]i64{ 14, 27 }, res);
    } else {
        var hits = std.atomic.Value(i32).init(0);
        var wg = WaitGroup.init();
        const task = func.bind(.{ .hits = &hits, .delta = base }, struct {
            fn run(c: anytype) void {
                _ = c.hits.fetchAdd(@intCast(c.delta), .monotonic);
            }
        }.run);
        try wg.goFn(std.testing.io, task);
        try wg.wait(std.testing.io);
        try std.testing.expectEqual(@as(i32, 100), hits.load(.monotonic));

        var f2 = try config.asErrorUnion(func.closure(std.testing.allocator, .{9}, struct {
            pub fn _(v: i64) i64 {
                return v * 3;
            }
        }));
        defer f2.deinit(std.testing.allocator);

        var fut = try Promise.spawnFn(std.testing.io, f2);
        try std.testing.expectEqual(@as(i64, 27), fut.await(std.testing.io));

        const res = try allFn(std.testing.io, .{ task, f2 });
        _ = res;
        try std.testing.expectEqual(@as(i32, 200), hits.load(.monotonic));
    }
}
