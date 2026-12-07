//! Low-Boilerplate Closures, 16-Byte GC `Fn`, Shared `zhigh.box` Cells & Fluent `op` Chains (`zig build run-closures`):
//! Demonstrates zero-init functional Zig with `const zhigh = @import("zhigh");`:
//! 1. Fluent left-to-right `zhigh.op` chains (`.and_()`, `.then()`, `.descBy()`)
//! 2. Direct `struct { pub fn _(...) ... }{}` lambdas, unpacked tuple `bind(.{a, b}, ...)`,
//!    and partial application `bind(.{ 10, 30 }, inRange)`
//! 3. 16-byte escaping GC `Fn` (`zhigh.closure(.{start}, ...)`), `zhigh.box` shared mutable cells
//!    across multiple returned closures (`makeAccount`), `Bound.toFn()`, and `zhigh.gc.collect()`
//! 4. Concurrent closures (`WaitGroup.goFn`, `Promise.spawnFn`, `zhigh.allFn`)
//! 5. Go-style bound method routes on `zhigh.Router` (`zhigh.bind(api, ApiService.health)`)

const std = @import("std");
const zhigh = @import("zhigh");
const op = zhigh.op;

const FnI64 = zhigh.Fn(fn (i64) i64);

fn linear(scale: i64, bias: i64, x: i64) i64 {
    return x * scale + bias;
}

fn inRange(lo: i64, hi: i64, x: i64) bool {
    return x >= lo and x <= hi;
}

fn square(x: i64) i64 {
    return x * x;
}

fn makeCounter(start: i64) zhigh.Fn(fn () i64) {
    return zhigh.closure(.{start}, struct {
        pub fn _(n: *i64) i64 {
            n.* += 1;
            return n.*;
        }
    });
}

fn makeAccount(initial_balance: i64) struct { deposit: FnI64, withdraw: FnI64 } {
    // Escaping mutable GC cell shared across both closures (`GC_malloc_atomic` when -Dmem=gc)
    const bal = zhigh.box(initial_balance);
    return .{
        .deposit = zhigh.closure(.{bal}, struct {
            pub fn _(b: *i64, amt: i64) i64 {
                b.* += amt;
                return b.*;
            }
        }),
        .withdraw = zhigh.closure(.{bal}, struct {
            pub fn _(b: *i64, amt: i64) i64 {
                b.* -= amt;
                return b.*;
            }
        }),
    };
}

fn compose(f: FnI64, g: FnI64) FnI64 {
    return zhigh.closure(.{ f, g }, struct {
        pub fn _(outer: FnI64, inner: FnI64, x: i64) i64 {
            return outer.call(inner.call(x));
        }
    });
}

const ApiService = struct {
    region: []const u8,
    hits: std.atomic.Value(usize) = .init(0),

    pub fn health(self: *ApiService, req: *zhigh.HttpRequest) !zhigh.HttpResponse {
        const n = self.hits.fetchAdd(1, .monotonic) + 1;
        return req.jsonResp(.ok, .{ .status = "ok", .region = self.region, .hits = n });
    }
};

pub fn main() !void {
    // -------------------------------------------------------------------------
    // 1. Fluent left-to-right `zhigh.op` combinator chains
    // -------------------------------------------------------------------------
    const Service = struct {
        name: []const u8,
        rps: i32,
        healthy: bool,
    };

    var services = zhigh.listOf(.{
        Service{ .name = "edge-auth", .rps = 1200, .healthy = true },
        Service{ .name = "edge-billing", .rps = 450, .healthy = false },
        Service{ .name = "edge-stream", .rps = 3400, .healthy = true },
        Service{ .name = "internal-cron", .rps = 900, .healthy = true },
    });

    const edge_rps = services.seq()
        .filter(op.fieldEq(.healthy, true).and_(op.fieldGt(.rps, 500)))
        .map(op.field(.rps).then(op.add(100)).then(op.mul(2)))
        .sum();

    services.retain(op.fieldEq(.healthy, true));
    services.sortWith(op.descBy(.rps));
    zhigh.println(.{
        "[op] healthy:", services.len(),
        "| top:", services.get(0).?.name,
        "| boosted_sum:", edge_rps,
    });

    // -------------------------------------------------------------------------
    // 2. Direct `struct { pub fn _ }` lambdas, tuple unpacking & partial application
    // -------------------------------------------------------------------------
    const threshold: i64 = 10;
    var accepted_sum: i64 = 0;

    const batch = zhigh.listOf(.{ @as(i64, 4), 12, 7, 25, 18, 42 });
    const transformed_sum = batch.seq()
        .filter(zhigh.bind(.{ 10, 30 }, inRange)) // partial application (zero struct!)
        .map(struct {
            pub fn _(x: anytype) @TypeOf(x) {
                return x * 3;
            }
        }{})
        .sum();

    batch.forEach(zhigh.bind(.{ threshold, &accepted_sum }, struct {
        pub fn _(min: i64, acc: *i64, x: i64) void {
            if (x >= min) acc.* += x;
        }
    }));
    zhigh.println(.{ "[lam+bind] range_x3_sum:", transformed_sum, "| accepted_sum:", accepted_sum });

    // -------------------------------------------------------------------------
    // 3. 16B GC `Fn`, shared `zhigh.box` cells, partial `closure`, & GC survival
    // -------------------------------------------------------------------------
    const tick = makeCounter(100);
    const scale_then_shift = zhigh.closure(.{ 2, 3 }, linear); // partial application -> Fn(fn (i64) i64)
    const sq_fn = zhigh.fnOf(square);
    const affine_after_sq = compose(scale_then_shift, sq_fn); // 2*(x^2) + 3
    const promoted = zhigh.bind(.{ 10, 1 }, linear).toFn(); // promoted from stack Bound -> heap Fn

    var stack_bias: i64 = 10;
    const borrowed = zhigh.borrowFn(&stack_bias, struct {
        pub fn _(bias: *i64, x: i64) i64 {
            const out = x + bias.*;
            bias.* += 1;
            return out;
        }
    });

    const acct = makeAccount(500);
    _ = acct.deposit.call(250); // 750
    const bal_after_wd = acct.withdraw.call(100); // 650

    if (comptime zhigh.config.has_gc) {
        // Trigger GC collection while `tick`, `acct`, and `pipeline` closures live on GC heap
        zhigh.gc.collect();
    }

    var pipeline = zhigh.List(FnI64).init();
    pipeline.append(sq_fn); // 3 -> 9
    pipeline.append(scale_then_shift); // 9 -> 21
    pipeline.append(borrowed); // 21 -> 31 (bumps stack_bias to 11)
    pipeline.append(affine_after_sq); // 31 -> 2*(961)+3 = 1925
    pipeline.append(promoted); // 1925 -> 19251

    var value: i64 = 3;
    for (pipeline.constItems()) |step| {
        value = step.call(value);
    }
    zhigh.println(.{
        "[closure+gc] Fn_size:", @sizeOf(FnI64),
        "| ticks:", tick.call(), tick.call(),
        "| acct_bal:", bal_after_wd, acct.deposit.call(50),
        "| pipeline(3):", value,
        "| stack_bias:", stack_bias,
    });

    // -------------------------------------------------------------------------
    // 4. Concurrent closures with `WaitGroup.goFn`, `Promise.spawnFn`, `allFn`
    // -------------------------------------------------------------------------
    var completed = std.atomic.Value(usize).init(0);
    var wg = zhigh.WaitGroup.init();
    for (0..4) |_| {
        wg.goFn(zhigh.bind(.{&completed}, struct {
            pub fn _(done: *std.atomic.Value(usize)) void {
                _ = done.fetchAdd(1, .monotonic);
            }
        }));
    }
    wg.wait();

    var fut = zhigh.sync.Promise.spawnFn(zhigh.bind(.{6}, struct {
        pub fn _(x: i64) i64 {
            return x * x;
        }
    }));

    const all_vals = zhigh.allFn(.{
        zhigh.bind(.{ 10, 20 }, struct {
            pub fn _(a: i64, b: i64) i64 {
                return a + b;
            }
        }),
        zhigh.bind(.{ scale_then_shift, 8 }, struct {
            pub fn _(f: FnI64, x: i64) i64 {
                return f.call(x);
            }
        }),
        tick,
    });
    zhigh.println(.{
        "[sync/closures] wg_done:", completed.load(.monotonic),
        "| future:", fut.await(),
        "| allFn:", all_vals,
    });

    // -------------------------------------------------------------------------
    // 5. Go-style bound method & inline closure routes on `zhigh.Router`
    //    (Zero manual `defer deinit()` needed in GC mode!)
    // -------------------------------------------------------------------------
    const api = zhigh.box(ApiService{ .region = "us-west-2" });
    var router = zhigh.Router.init();

    router.get("/health", zhigh.bind(api, ApiService.health));
    router.get("/items/:id", zhigh.bind(.{ "item", 10 }, struct {
        pub fn _(prefix: []const u8, mult: i64, req: *zhigh.HttpRequest) !zhigh.HttpResponse {
            const raw_id = req.param("id").?;
            const parsed = std.fmt.parseInt(i64, raw_id, 10) catch 0;
            return req.jsonResp(.ok, .{ .kind = prefix, .scaled = parsed * mult });
        }
    }));

    const r1 = router.dispatch(zhigh.mem.allocator(), .GET, "/health", &.{}, "");
    const r2 = router.dispatch(zhigh.mem.allocator(), .GET, "/items/7", &.{}, "");
    zhigh.println(.{ "[http/closures] health:", r1.body, "| item:", r2.body });
}
