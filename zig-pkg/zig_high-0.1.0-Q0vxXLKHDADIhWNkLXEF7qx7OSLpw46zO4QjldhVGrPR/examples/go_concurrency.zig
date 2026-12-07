//! Standard Zig + zero-init Go/Kotlin concurrency example under Boehm GC (`zig build run-concurrency`).

const zhigh = @import("zhigh");

fn worker(out: zhigh.Chan(zhigh.String), worker_id: usize) void {
    for (0..3) |step| {
        out.send(zhigh.fmt("goroutine-{d} produced item-{d} (heap-gc-safe)", .{ worker_id, step }));
    }
}

fn fastBranch() i32 {
    return 42;
}

fn slowBranch() i32 {
    zhigh.sleepMs(20);
    return 99;
}

fn squareAsync(n: i64) i64 {
    return n * n;
}

pub fn main() void {
    // 1. Go-style WaitGroup.closeWhenDone + Chan(String) fan-out/fan-in
    const ch = zhigh.chan(zhigh.String, 8);
    var wg: zhigh.WaitGroup = .{};
    for (0..4) |id| {
        wg.go(worker, .{ ch, id });
    }
    wg.closeWhenDone(ch);

    var count: usize = 0;
    while (ch.recv()) |msg| {
        count += 1;
        if (count <= 2) {
            zhigh.println(.{ "[chan] received:", msg });
        }
    }
    zhigh.println(.{ "[chan] total messages processed across workers:", count });

    // 2. Expression-style Select
    const Race = union(enum) { fast: i32, slow: i32 };
    const winner = zhigh.select(Race, .{ .fast = fastBranch, .slow = slowBranch });
    zhigh.println(.{ "[select] first completed:", winner });

    // 3. One-liner tuple Promise all()
    const squares = zhigh.all(.{
        .{ squareAsync, .{3} },
        .{ squareAsync, .{4} },
        .{ squareAsync, .{5} },
    });
    zhigh.println(.{ "[all] squares =", squares });
}
