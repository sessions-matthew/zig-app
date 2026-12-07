//! Standard Zig integration and interop tests (`test-ergonomics`) using `const zhigh = @import("zhigh");`.

const std = @import("std");
const zhigh = @import("zhigh");
const spatial = @import("spatial");

test "SSO strings, formatting, regex, and global symbols" {
    const s = zhigh.str("  café e\u{0301}clair  ").trim().normalize(.nfc).toUpper();
    try std.testing.expectEqualStrings("CAFÉ ÉCLAIR", s.bytes());

    const f = zhigh.fmt("item-{d}:{s}", .{ 7, "ok" });
    try std.testing.expectEqualStrings("item-7:ok", f.bytes());

    const pat = zhigh.mustRe("(?<k>[a-z]+)=(?<v>\\d+)");
    const m = pat.find("pre foo=42 post").?;
    try std.testing.expectEqualStrings("foo", m.named("k").?);
    try std.testing.expectEqualStrings("42", m.named("v").?);

    const a = zhigh.sym("entity.hero");
    const b = zhigh.sym("entity.hero");
    try std.testing.expectEqual(a, b);
    try std.testing.expectEqualStrings("entity.hero", a.slice());
}

test "Zero-init containers, combinators, closures, and DOD Table" {
    const nums = zhigh.listOf(.{ -5, 10, 25, -2, 40 });
    const boosted = nums.seq().filter(zhigh.gt(0)).map(zhigh.mul(2)).sum();
    try std.testing.expectEqual(@as(i64, 150), boosted);

    const m = zhigh.mapOf(.{ .alice = 10, .bob = 25 });
    try std.testing.expectEqual(@as(i64, 25), m.get("bob").?);

    const st = zhigh.setOf(.{ 1, 2, 2, 3 });
    try std.testing.expectEqual(@as(usize, 3), st.count());

    const Row = struct { name: zhigh.Symbol, x: f32, vx: f32 };
    var tbl: zhigh.Table(Row) = .{};
    _ = tbl.insert(.{ .name = zhigh.sym("p0"), .x = 1.0, .vx = 2.5 });
    for (tbl.column(.x), tbl.constColumn(.vx)) |*x, vx| x.* += vx;
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), tbl.get(0).x, 0.001);
}

test "WaitGroup, chan, select, and all" {
    const ch = zhigh.chan(i32, 4);
    var wg: zhigh.WaitGroup = .{};
    const sendTask = struct {
        fn run(c: zhigh.Chan(i32), v: i32) void {
            c.send(v);
        }
    }.run;
    wg.go(sendTask, .{ ch, 10 });
    wg.go(sendTask, .{ ch, 20 });
    wg.closeWhenDone(ch);

    var total: i32 = 0;
    while (ch.recv()) |v| total += v;
    zhigh.waitAll();
    try std.testing.expectEqual(@as(i32, 30), total);

    const Race = union(enum) { a: i32, b: i32 };
    const fnA = struct {
        fn run() i32 {
            return 1;
        }
    }.run;
    const fnB = struct {
        fn run() i32 {
            zhigh.sleepMs(25);
            return 2;
        }
    }.run;
    const win = zhigh.select(Race, .{ .a = fnA, .b = fnB });
    try std.testing.expect(win == .a or win == .b);

    const sq = struct {
        fn run(x: i32) i32 {
            return x * x;
        }
    }.run;
    const res = zhigh.all(.{ .{ sq, .{3} }, .{ sq, .{4} } });
    try std.testing.expectEqual([2]i32{ 9, 16 }, res);
}

test "External Zig library and std.crypto interop with zhigh" {
    const Row = struct { x: f32, y: f32, vx: f32, vy: f32 };
    var tbl: zhigh.Table(Row) = .{};
    _ = tbl.insert(.{ .x = 1.0, .y = 2.0, .vx = 2.0, .vy = 1.0 });
    _ = tbl.insert(.{ .x = 10.0, .y = 10.0, .vx = -1.0, .vy = -1.0 });

    spatial.integrateSimd(tbl.column(.x), tbl.column(.y), tbl.constColumn(.vx), tbl.constColumn(.vy), 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), tbl.get(0).x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), tbl.get(1).y, 0.001);

    const payload = zhigh.str("interop-check");
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(payload.bytes(), &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);
    try std.testing.expectEqual(@as(usize, 8), hex.len);
}

test "Stackless coroutines, unfold + Sequence, and zero-init Scheduler" {
    const SeqGen = struct {
        cur: i64 = 1,
        fn nextVal(self: *@This()) ?i64 {
            const v = self.cur;
            self.cur += 1;
            return v;
        }
    };
    const total = zhigh.unfold(SeqGen{}, SeqGen.nextVal).seq().take(4).map(zhigh.mul(@as(i64, 10))).sum();
    try std.testing.expectEqual(@as(i64, 100), total);

    var sched: zhigh.Scheduler = .{};
    defer sched.deinit();

    var q = zhigh.asyncQueue(i64, 2);
    defer q.deinit();

    const Prod = struct {
        q: *zhigh.AsyncQueue(i64),
        i: i64 = 1,
        pub fn poll(self: *@This(), cx: *zhigh.CoroCtx) zhigh.TaskPoll(void) {
            while (self.i <= 4) {
                if (!self.q.pollSend(cx, self.i)) return .pending;
                self.i += 1;
            }
            self.q.close();
            return .{ .ready = {} };
        }
    };
    const Cons = struct {
        q: *zhigh.AsyncQueue(i64),
        sum: i64 = 0,
        pub fn poll(self: *@This(), cx: *zhigh.CoroCtx) zhigh.TaskPoll(i64) {
            while (true) {
                switch (self.q.pollRecv(cx)) {
                    .item => |v| self.sum += v,
                    .pending => return .pending,
                    .closed => return .{ .ready = self.sum },
                }
            }
        }
    };

    _ = sched.spawn(Prod{ .q = &q });
    const h = sched.spawn(Cons{ .q = &q });
    sched.run();
    try std.testing.expectEqual(@as(i64, 10), sched.result(h));
}

test "Ergonomic JSON literals (zhigh.j), path queries, JSONC, and camelCase binding" {
    var doc = zhigh.j(.{
        .users = .{
            .{ .email = "ada@zhigh.dev", .role = zhigh.sym("role.admin") },
        },
        .limits = .{ .rps = 500 },
    });
    doc.setPath("limits.burst", 1000);
    try std.testing.expectEqualStrings("ada@zhigh.dev", doc.query("users[0].email").strOr(""));
    try std.testing.expectEqual(@as(i64, 1000), doc.query("/limits/burst").intOr(0));

    const Cfg = struct { max_retries: u8, bind_host: zhigh.String };
    const cfg = try zhigh.parseJson(Cfg,
        \\{
        \\  // comment + trailing comma
        \\  "maxRetries": 7,
        \\  "bindHost": "127.0.0.1",
        \\}
    );
    try std.testing.expectEqual(@as(u8, 7), cfg.max_retries);
    try std.testing.expectEqualStrings("127.0.0.1", cfg.bind_host.bytes());
}

test "First-class closures (16B GC Fn, zhigh.box, inferred closure, partial app, fluent op, Router)" {
    if (comptime zhigh.config.has_gc and @sizeOf(usize) == 8) {
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(zhigh.Fn(fn (i64) i64)));
    }

    const linear_fn = struct {
        fn run(scale: i64, bias: i64, x: i64) i64 {
            return x * scale + bias;
        }
    }.run;

    const add25 = zhigh.closure(.{25}, struct {
        pub fn _(base: i64, x: i64) i64 {
            return base + x;
        }
    });
    const aff = zhigh.closure(.{ 2, 3 }, linear_fn);
    const bal = zhigh.box(100);
    const dep = zhigh.closure(.{bal}, struct {
        pub fn _(b: *i64, amt: i64) i64 {
            b.* += amt;
            return b.*;
        }
    });
    const wd = zhigh.closure(.{bal}, struct {
        pub fn _(b: *i64, amt: i64) i64 {
            b.* -= amt;
            return b.*;
        }
    });

    if (comptime zhigh.config.has_gc) zhigh.gc.collect();
    try std.testing.expectEqual(@as(i64, 40), add25.call(15));
    try std.testing.expectEqual(@as(i64, 23), aff.call(10));
    try std.testing.expectEqual(@as(i64, 150), dep.call(50));
    try std.testing.expectEqual(@as(i64, 120), wd.call(30));

    const nums = zhigh.listOf(.{ 1, 5, 10, 15, 20 });
    const min_v: i64 = 10;
    const total = nums.seq()
        .filter(zhigh.bind(.{min_v}, struct {
            pub fn _(min: i64, x: i64) bool {
                return x >= min;
            }
        }))
        .map(zhigh.op.mul(2).then(zhigh.op.add(1)))
        .filter(struct {
            pub fn _(x: anytype) bool {
                return x < 40;
            }
        }{})
        .sum();
    // (10*2+1)=21, (15*2+1)=31, (20*2+1)=41 (filtered out) -> 52
    try std.testing.expectEqual(@as(i64, 52), total);

    const fut_res = zhigh.allFn(.{
        zhigh.bind(.{ 3, 4 }, struct {
            pub fn _(a: i64, b: i64) i64 {
                return a * b;
            }
        }),
        zhigh.bind(.{9}, struct {
            pub fn _(x: i64) i64 {
                return x + 1;
            }
        }),
    });
    try std.testing.expectEqual([2]i64{ 12, 10 }, fut_res);

    const HandlerSvc = struct {
        ver: []const u8,
        pub fn getVer(self: *@This(), req: *zhigh.HttpRequest) !zhigh.HttpResponse {
            return req.jsonResp(.ok, .{ .ver = self.ver, .id = req.param("id").? });
        }
    };
    const svc = zhigh.box(HandlerSvc{ .ver = "v2" });
    var r = zhigh.Router.init();
    defer r.deinit();
    r.get("/ver/:id", zhigh.bind(svc, HandlerSvc.getVer));
    var res = r.dispatch(zhigh.mem.allocator(), .GET, "/ver/42", &.{}, "");
    defer res.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res.body.bytes(), "\"ver\":\"v2\"") != null);
}

test "Polymorphic String.eql, collection .eql, and zhigh.eql value equality" {
    const s = zhigh.str("hello-zhigh");
    try std.testing.expect(s.eql("hello-zhigh"));
    try std.testing.expect(s.eql(zhigh.str("hello-zhigh")));
    try std.testing.expect(!s.eql("other"));
    try std.testing.expect(s.eqlIgnoreCase("HELLO-ZHIGH"));

    const dyn_slice: []const u8 = s.bytes();
    const opt_slice: ?[]const u8 = dyn_slice;
    const opt_none: ?[]const u8 = null;
    const opt_str: ?zhigh.String = s;
    const opt_str_none: ?zhigh.String = null;

    try std.testing.expect(zhigh.eql(s, "hello-zhigh"));
    try std.testing.expect(zhigh.eql("hello-zhigh", s));
    try std.testing.expect(zhigh.eql(dyn_slice, "hello-zhigh"));
    try std.testing.expect(zhigh.eql(opt_slice, "hello-zhigh"));
    try std.testing.expect(!zhigh.eql(opt_none, "hello-zhigh"));
    try std.testing.expect(zhigh.eql(opt_str, dyn_slice));
    try std.testing.expect(zhigh.eql(opt_str_none, null));

    const l1 = zhigh.listOf(.{ zhigh.str("a"), zhigh.str("b") });
    const l2 = zhigh.listOf(.{ zhigh.str("a"), zhigh.str("b") });
    const l3 = zhigh.listOf(.{ zhigh.str("a"), zhigh.str("c") });
    try std.testing.expect(l1.eql(l2));
    try std.testing.expect(!l1.eql(l3));
    try std.testing.expect(zhigh.eql(l1, l2));

    const st1 = zhigh.setOf(.{ 1, 2, 3 });
    const st2 = zhigh.setOf(.{ 3, 2, 1 });
    try std.testing.expect(st1.eql(st2));

    const m1 = zhigh.mapOf(.{ .a = 10, .b = 20 });
    const m2 = zhigh.mapOf(.{ .b = 20, .a = 10 });
    try std.testing.expect(m1.eql(m2));

    const j1 = zhigh.j(.{ .name = "ada", .tags = .{ "zig", "dod" } });
    const j2 = zhigh.j(.{ .name = "ada", .tags = .{ "zig", "dod" } });
    try std.testing.expect(j1.eql(j2));
    try std.testing.expect(zhigh.eql(j1, j2));

    const Pair = struct { id: u32, label: []const u8 };
    var ok_buf: [2]u8 = .{ 'o', 'k' };
    try std.testing.expect(zhigh.eql(
        Pair{ .id = 7, .label = "ok" },
        Pair{ .id = 7, .label = &ok_buf },
    ));

    const sym_auth = zhigh.Symbol.fromLiteral(.auth);
    const sym_billing = zhigh.sym(.billing);
    try std.testing.expect(sym_auth != sym_billing);
    try std.testing.expect(sym_auth.eql(.auth));
    try std.testing.expect(sym_billing.eql("billing"));
    try std.testing.expect(sym_billing.eql(zhigh.str("billing")));
    try std.testing.expect(zhigh.eql(sym_billing, .billing));
    try std.testing.expect(zhigh.eql("billing", sym_billing));
    try std.testing.expect(!zhigh.eql(sym_auth, .billing));
}
