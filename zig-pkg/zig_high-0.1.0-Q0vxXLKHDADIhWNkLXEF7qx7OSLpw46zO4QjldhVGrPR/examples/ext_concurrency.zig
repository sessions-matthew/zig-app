//! Extended-Compiler Lexical-Closure Concurrency (`./compiler/out/bin/zig build run-ext-concurrency`):
//! Demonstrates zero-boilerplate Go/Kotlin concurrency with short `() => ...` closures:
//! 1. `WaitGroup.spawn` + `Chan` + `closeWhenDone` worker pool
//! 2. Heterogeneous `zhigh.all(.{ () => ..., ... })` + `zhigh.future(() => ...)` + `zhigh.select`
//! 3. Structured `ErrGroup.spawn` with automatically inferred error unions

const std = @import("std");
const zhigh = @import("zhigh");

pub fn main() !void {
    std.debug.assert(zhigh.has_compiler_extensions);
    try runConcurrency(10, 12);
}

fn runConcurrency(weight: i64, base: i64) !void {
    // -------------------------------------------------------------------------
    // 1. Go-style channel worker pool via `wg.spawn(() => { ... })`
    // -------------------------------------------------------------------------
    const jobs = zhigh.chan(i64, 8);
    const results = zhigh.chan(i64, 8);
    const bias: i64 = 3;

    var processed = std.atomic.Value(usize).init(0);
    var worker_mask = std.atomic.Value(u8).init(0);

    var wg: zhigh.WaitGroup = .{};
    for (0..4) |worker_id| {
        const bit: u8 = @as(u8, 1) << @intCast(worker_id);
        wg.spawn(() => {
            while (jobs.recv()) |job| {
                _ = processed.fetchAdd(1, .monotonic);
                _ = worker_mask.fetchOr(bit, .monotonic);
                results.send(job * weight + bias);
            }
        });
    }
    wg.closeWhenDone(results);

    // Feed 8 jobs: 1..=8 -> sum(1..8)=36 -> 36*10 + 8*3 = 384
    for (1..9) |n| {
        jobs.send(@intCast(n));
    }
    jobs.close();

    var total: i64 = 0;
    while (results.recv()) |v| {
        total += v;
    }
    zhigh.waitAll();

    const done_count = processed.load(.monotonic);
    std.debug.assert(done_count == 8);
    std.debug.assert(total == 384);
    zhigh.println(.{ "[pool] jobs:", done_count, "| worker_mask:", worker_mask.load(.monotonic), "| total:", total });

    // -------------------------------------------------------------------------
    // 2. `zhigh.all`, `zhigh.future`, and `zhigh.select` with short `() =>` closures
    // -------------------------------------------------------------------------
    const label = "task";
    var fut = zhigh.future(() => base * base + 6);
    const parts = zhigh.all(.{
        () => base * 2,
        () => base + 50,
        () => zhigh.fmt("{s}:{d}", .{ label, base }),
    });
    const async_val = fut.await();

    const Race = union(enum) { fast: i64, slow: i64 };
    const winner = zhigh.select(Race, .{
        .fast = () => base * 4,
        .slow = () => {
            zhigh.sleepMs(20);
            return base * 100;
        },
    });
    std.debug.assert(winner == .fast and winner.fast == 48);

    std.debug.assert(parts[0] == 24);
    std.debug.assert(parts[1] == 62);
    std.debug.assert(parts[2] == "task:12");
    std.debug.assert(async_val == 150);

    // Typed `Chan(zhigh.String)` with literal coercion and `==` comparison
    const msg_ch = zhigh.chan(zhigh.String, 2);
    msg_ch.send("queued-literal");
    msg_ch.send(parts[2]);
    msg_ch.close();
    std.debug.assert(msg_ch.recv() == "queued-literal");
    std.debug.assert(msg_ch.recv() == "task:12");
    std.debug.assert(msg_ch.recv() == null);

    zhigh.println(.{ "[all+select] tuple:", parts[0], parts[1], parts[2], "| promise:", async_val, "| race:", winner.fast });

    // -------------------------------------------------------------------------
    // 3. Structured `ErrGroup.spawn` with inferred error sets (`() => error.UpstreamTimeout`)
    // -------------------------------------------------------------------------
    var checksum = std.atomic.Value(i64).init(0);
    var ok_eg: zhigh.ErrGroup = .{};
    for (1..4) |k| {
        const val: i64 = @intCast(k * 10);
        ok_eg.spawn(() => {
            _ = checksum.fetchAdd(val, .monotonic);
        });
    }
    try ok_eg.wait();
    std.debug.assert(checksum.load(.monotonic) == 60);

    var fail_eg: zhigh.ErrGroup = .{};
    fail_eg.spawn(() => error.UpstreamTimeout);
    fail_eg.spawn(() => {
        zhigh.sleepMs(5);
    });
    const err_res = fail_eg.wait();
    const caught_err = if (err_res) |_| unreachable else |err| err;
    std.debug.assert(caught_err == error.UpstreamTimeout);

    zhigh.println(.{ "[errgroup] ok_checksum:", checksum.load(.monotonic), "| caught:", @errorName(caught_err) });
}
