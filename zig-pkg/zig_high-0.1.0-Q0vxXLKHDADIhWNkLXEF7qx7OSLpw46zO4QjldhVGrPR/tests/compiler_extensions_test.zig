//! Tests for `zig-high` compiler extensions (`0.17.0+zhigh`).

const std = @import("std");
const testing = std.testing;
const zhigh = @import("zhigh");
const op = zhigh.op;

const Profile = struct {
    email: ?[]const u8,
    score: u32,
};

const User = struct {
    name: []const u8,
    profile: ?Profile,
};

const FnI64 = zhigh.Fn(fn (i64) i64);

fn makeImplicitClosure(base: i64, factor: i64) FnI64 {
    return x => x * factor + base;
}

fn escapingClosure(base: i64, factor: i64) FnI64 {
    return zhigh.toFn(fn(x: i64) => x * factor + base);
}

fn escapingStringClosure(prefix: []const u8) zhigh.Fn(fn (i64) usize) {
    const owned = zhigh.String.from(prefix);
    return zhigh.toFn(fn(extra: i64) => owned.len() + @as(usize, @intCast(extra)));
}

fn parseDigit(ch: u8) !i64 {
    if (ch < '0' or ch > '9') return error.InvalidDigit;
    return @intCast(ch - '0');
}

test "compiler extension feature flag active" {
    try testing.expect(zhigh.has_compiler_extensions);
    try testing.expect(zhigh.config.has_compiler_extensions);
}

test "short arrow lambdas and List sequence pipelines with inferred fold" {
    var rt_k: i64 = 5;
    _ = &rt_k;
    const k = rt_k;

    var xs = zhigh.List(i64).of(&.{ 1, 2, 3, 4 });
    var out = xs
        .seq()
        .filter(x => x > 1)
        .map(x => x * k)
        .toList();

    try testing.expectEqual(@as(usize, 3), out.len());
    try testing.expectEqual(@as(i64, 10), out.get(0));
    try testing.expectEqual(@as(i64, 15), out.get(1));
    try testing.expectEqual(@as(i64, 20), out.get(2));
    try testing.expectEqual(@as(i64, 45), out.fold(0, (a, x) => a + x));

    var sum: i64 = 0;
    out.forEach(x => {
        sum += x;
    });
    try testing.expectEqual(@as(i64, 45), sum);

    // Zero-arg short lambda
    const getK = () => k * 2;
    try testing.expectEqual(@as(i64, 10), getK());
}

test "switch prongs coexist with short arrow lambdas in same function" {
    const Code = enum { a, b, c };
    const evalSwitch = (code: Code, v: i64) => switch (code) {
        .a => v + 1,
        .b => v + 2,
        .c => blk: {
            var list = zhigh.List(i64).of(&.{ v, v + 1 });
            break :blk list.seq().map(x => x * 10).sum();
        },
    };
    try testing.expectEqual(@as(i64, 11), evalSwitch(.a, 10));
    try testing.expectEqual(@as(i64, 12), evalSwitch(.b, 10));
    try testing.expectEqual(@as(i64, 210), evalSwitch(.c, 10));

    const num: u32 = 3;
    const low: u32 = 1;
    const high: u32 = 5;
    const bucket: u32 = switch (num) {
        low...high => 99,
        else => 0,
    };
    try testing.expectEqual(@as(u32, 99), bucket);

    const a: u32 = 2;
    const grouped: u32 = switch (a + 1) {
        (a) => 10,
        (a + 1) => 20,
        else => 30,
    };
    try testing.expectEqual(@as(u32, 20), grouped);

    // Switch item containing call with short arrow lambda inside parens
    const Tag = enum { yes, no };
    const matched = switch (zhigh.List(i64).of(&.{ 1, 2, 3 }).any(x => x == 2)) {
        true => Tag.yes,
        false => Tag.no,
    };
    try testing.expectEqual(Tag.yes, matched);
}

test "block return-type inference and inferred error sets in short lambdas" {
    var rt_k: i64 = 5;
    _ = &rt_k;
    const k = rt_k;

    const clamped = (x: i64) => {
        if (x < 0) return -1;
        return x + k;
    };
    try testing.expectEqual(@as(i64, -1), clamped(-2));
    try testing.expectEqual(@as(i64, 9), clamped(4));

    const parseAndBoost = ch => {
        const d = try parseDigit(ch);
        if (d == 0) return error.ZeroNotAllowed;
        return d + k;
    };
    try testing.expectEqual(@as(i64, 12), try parseAndBoost(@as(u8, '7')));
    try testing.expectError(error.InvalidDigit, parseAndBoost(@as(u8, 'x')));
    try testing.expectError(error.ZeroNotAllowed, parseAndBoost(@as(u8, '0')));

    const justErr = () => error.Boom;
    try testing.expectError(error.Boom, justErr());
}

test "nested curried lambdas (short and legacy)" {
    var rt_base: i64 = 100;
    _ = &rt_base;
    const base = rt_base;

    const add3_short = (a: i64) => (b: i64) => a + b + base;
    try testing.expectEqual(@as(i64, 115), add3_short(7)(8));

    const add3_legacy = fn(a) => fn(b) => a + b + base;
    try testing.expectEqual(@as(i64, 130), add3_legacy(@as(i64, 12))(@as(i64, 18)));
}

test "direct and field functor calls f(args...) across zhigh combinators" {
    const f_bound = zhigh.bind(.{@as(i64, 3)}, (k: i64, x: i64) => x * k);
    try testing.expectEqual(@as(i64, 27), f_bound(9));

    const f_lam = zhigh.lam(fn(x: i64) {
        return x + 100;
    });
    try testing.expectEqual(@as(i64, 107), f_lam(7));

    const f_closure = zhigh.closure(.{@as(i64, 10)}, (n: *i64, x: i64) => {
        n.* += x;
        return n.*;
    });
    try testing.expectEqual(@as(i64, 15), f_closure(5));
    try testing.expectEqual(@as(i64, 18), f_closure(3));

    const f_op = op.add(@as(i64, 5)).then(op.mul(@as(i64, 2)));
    try testing.expectEqual(@as(i64, 24), f_op(@as(i64, 7)));

    const BoxedOps = struct {
        bump: FnI64,
    };
    const ops: BoxedOps = .{ .bump = x => x + 42 };
    try testing.expectEqual(@as(i64, 50), ops.bump(8));
}

fn makeVarCounter(start: i64) zhigh.Fn(fn () i64) {
    var n = start;
    return fn() {
        n += 1;
        return n;
    };
}

fn makeVarAccount(initial: i64) struct { deposit: FnI64, withdraw: FnI64 } {
    var bal = initial;
    return .{
        .deposit = fn(amt) {
            bal += amt;
            return bal;
        },
        .withdraw = fn(amt) {
            bal -= amt;
            return bal;
        },
    };
}

test "Zig-native fn () { ... } lambdas, auto GC var escape, raw fn ptrs, and coro lambdas" {
    const f_no_ret = fn(x) {
        return x * 2;
    };
    const f_with_ret = fn(x: i64) i64 {
        return x + 5;
    };
    const f_err = fn(ch: u8) !i64 {
        return try parseDigit(ch);
    };
    try testing.expectEqual(@as(i64, 14), f_no_ret(@as(i64, 7)));
    try testing.expectEqual(@as(i64, 12), f_with_ret(7));
    try testing.expectEqual(@as(i64, 9), try f_err('9'));
    try testing.expectError(error.InvalidDigit, f_err('a'));

    // Escaping mutable `var` closures survive GC collection
    const tick = makeVarCounter(100);
    const acct = makeVarAccount(500);
    try testing.expectEqual(@as(i64, 101), tick());
    try testing.expectEqual(@as(i64, 650), acct.deposit(150));

    zhigh.gc.collect();

    try testing.expectEqual(@as(i64, 102), tick());
    try testing.expectEqual(@as(i64, 600), acct.withdraw(50));

    // Stateless lambda coercion to raw Zig & C ABI function pointers
    const raw_cb: *const fn (i64) i64 = x => x * 10 + 3;
    const opt_cb: ?*const fn (i64) i64 = fn(x) i64 {
        return x + 4;
    };
    const c_cb: *const fn (c_int, c_int) callconv(.c) c_int = (a, b) => a - b;
    try testing.expectEqual(@as(i64, 43), raw_cb(4));
    try testing.expectEqual(@as(i64, 9), opt_cb.?(5));
    try testing.expectEqual(@as(c_int, 17), c_cb(25, 8));

    // Zero-struct generator and stackless scheduler lambdas
    var count_gen = zhigh.unfold(@as(i64, 0), s => {
        if (s.* >= 4) return @as(?i64, null);
        s.* += 1;
        return @as(?i64, s.* * 10);
    });
    try testing.expectEqual(@as(i64, 100), count_gen.seq().sum());

    var sched: zhigh.Scheduler = .{};
    defer sched.deinit();
    var step: i64 = 0;
    const h = sched.spawn(cx => {
        step += 1;
        if (step < 2) {
            cx.yieldNext(0);
            return @as(zhigh.TaskPoll(i64), .pending);
        }
        return @as(zhigh.TaskPoll(i64), .{ .ready = step * 21 });
    });
    sched.run();
    try testing.expectEqual(@as(i64, 42), sched.result(h));
}

test "implicit coercion to GC-managed Fn(Sig) and legacy toFn/toFnAs" {
    const f_implicit: FnI64 = makeImplicitClosure(10, 3);
    const opt_fn: ?FnI64 = x => x + 7;

    var fns = zhigh.List(FnI64).init();
    fns.append(f_implicit);
    fns.append(x => x * 2 + 1);
    fns.append(escapingClosure(1, 4));
    fns.append(zhigh.toFnAs(fn (i64) i64, fn(x) => x * 2 + 1));

    const f_str = escapingStringClosure("hello");

    zhigh.gc.collect();

    try testing.expectEqual(@as(i64, 25), fns.get(0).?(5));
    try testing.expectEqual(@as(i64, 11), fns.get(1).?(5));
    try testing.expectEqual(@as(i64, 21), fns.get(2).?(5));
    try testing.expectEqual(@as(i64, 11), fns.get(3).?(5));
    try testing.expectEqual(@as(i64, 12), opt_fn.?(5));
    try testing.expectEqual(@as(usize, 8), f_str(3));
}

test "null-safe optional chaining ?." {
    const u_full: ?User = User{
        .name = "ada",
        .profile = Profile{ .email = "ada@zhigh.dev", .score = 99 },
    };
    const u_no_email: ?User = User{
        .name = "linus",
        .profile = Profile{ .email = null, .score = 50 },
    };
    const u_no_profile: ?User = User{
        .name = "grace",
        .profile = null,
    };
    const u_null: ?User = null;

    try testing.expectEqualStrings("ada@zhigh.dev", (u_full?.profile?.email).?);
    try testing.expect(u_full?.profile?.email == "ada@zhigh.dev");
    try testing.expectEqual(@as(?u32, 99), u_full?.profile?.score);
    try testing.expectEqualStrings("none", u_no_email?.profile?.email orelse "none");
    try testing.expect(u_no_email?.profile?.email == null);
    try testing.expectEqualStrings("none", u_no_profile?.profile?.email orelse "none");
    try testing.expectEqualStrings("none", u_null?.profile?.email orelse "none");
    try testing.expectEqualStrings("grace", (u_no_profile?.name).?);
}

test "implicit zhigh.String coercion and peer type resolution" {
    const takeStr = struct {
        fn run(s: zhigh.String) usize {
            return s.len();
        }
    }.run;

    const inline_lit: zhigh.String = "hello-sso";
    const long_lit: zhigh.String = "this-static-literal-exceeds-23-bytes-by-far";
    const opt_str: ?zhigh.String = "optional-lit";
    const null_str: ?zhigh.String = null;

    try testing.expect(inline_lit.isInline());
    try testing.expect(!long_lit.isInline());
    try testing.expectEqual(@as(usize, 9), inline_lit.len());
    try testing.expectEqual(@as(usize, 43), takeStr("this-static-literal-exceeds-23-bytes-by-far"));
    try testing.expect(opt_str == "optional-lit");
    try testing.expect(null_str == null);

    // Runtime slice coercion & peer type resolution (`orelse`, `if`, `listOf`)
    var rt_buf: [5]u8 = .{ 'r', 't', '-', 'o', 'k' };
    const rt_slice: []const u8 = &rt_buf;
    const rt_str: zhigh.String = rt_slice;
    try testing.expect(rt_str == "rt-ok");

    var rt_null_str: ?zhigh.String = null;
    _ = &rt_null_str;
    const from_orelse = rt_null_str orelse "fallback";
    try testing.expect(@TypeOf(from_orelse) == zhigh.String);
    try testing.expect(from_orelse == "fallback");
    try testing.expect((null_str orelse "fallback") == "fallback");

    var rt_cond = false;
    _ = &rt_cond;
    const branch_a = if (rt_cond) inline_lit else "else-branch";
    const branch_b = if (!rt_cond) "then-branch" else rt_str;
    try testing.expect(@TypeOf(branch_a) == zhigh.String);
    try testing.expect(@TypeOf(branch_b) == zhigh.String);
    try testing.expect(branch_a == "else-branch");
    try testing.expect(branch_b == "then-branch");

    const mixed_list = zhigh.listOf(.{ inline_lit, "literal-item", rt_slice });
    try testing.expect(@TypeOf(mixed_list) == zhigh.List(zhigh.String));
    try testing.expectEqual(@as(usize, 3), mixed_list.len());
    try testing.expect(mixed_list.get(0) == "hello-sso");
    try testing.expect(mixed_list.get(1) == "literal-item");
    try testing.expect(mixed_list.get(2) == "rt-ok");

    // Comptime coercion verification
    comptime {
        const ct_s: zhigh.String = "comptime-string";
        std.debug.assert(ct_s == "comptime-string");
    }
}

test "value equality == and != for String, slices, optionals, containers, arrays, unions, and structs" {
    const s = zhigh.str("task:12");
    var rt_buf = [_]u8{ 't', 'a', 's', 'k', ':', '1', '2' };
    const rt_slice: []const u8 = &rt_buf;
    const opt_rt: ?[]const u8 = rt_slice;
    const opt_none: ?[]const u8 = null;
    const opt_s: ?zhigh.String = s;
    const opt_s_none: ?zhigh.String = null;

    // Cross-type String <-> slice / literal & optionals
    try testing.expect(s == "task:12");
    try testing.expect("task:12" == s);
    try testing.expect(s == rt_slice);
    try testing.expect(rt_slice == s);
    try testing.expect(s != "other");
    try testing.expect("other" != s);
    try testing.expect(opt_s == "task:12");
    try testing.expect(opt_s_none != "task:12");
    try testing.expect(s == opt_rt);
    try testing.expect(opt_s_none == opt_none);

    // Slice / literal equality
    try testing.expect(rt_slice == "task:12");
    try testing.expect("task:12" == rt_slice);
    try testing.expect(opt_rt == "task:12");
    try testing.expect(opt_none != "task:12");
    try testing.expect(@as([]const u8, "yes") != "no");
    const i_a: []const i32 = &.{ 1, 2, 3 };
    const i_b: []const i32 = &.{ 1, 2, 3 };
    const i_c: []const i32 = &.{ 1, 2, 4 };
    try testing.expect(i_a == i_b);
    try testing.expect(i_a != i_c);

    // Collections & JsonValue via `.eql`
    const l1 = zhigh.listOf(.{ zhigh.str("a"), "b" });
    const l2 = zhigh.listOf(.{ zhigh.str("a"), zhigh.str("b") });
    const l3 = zhigh.listOf(.{ zhigh.str("a"), "c" });
    try testing.expect(l1 == l2);
    try testing.expect(l1 != l3);

    const st1 = zhigh.setOf(.{ 10, 20, 30 });
    const st2 = zhigh.setOf(.{ 30, 20, 10 });
    try testing.expect(st1 == st2);

    const m1 = zhigh.mapOf(.{ .x = 1, .y = 2 });
    const m2 = zhigh.mapOf(.{ .y = 2, .x = 1 });
    try testing.expect(m1 == m2);

    const j1 = zhigh.j(.{ .ok = true, .items = .{ 1, 2 } });
    const j2 = zhigh.j(.{ .ok = true, .items = .{ 1, 2 } });
    const j3 = zhigh.j(.{ .ok = false, .items = .{ 1, 2 } });
    try testing.expect(j1 == j2);
    try testing.expect(j1 != j3);

    // Arrays, tagged unions, and plain value structs (including nested String & slice fields)
    const arr_a = [3]i64{ 1, 2, 3 };
    const arr_b = [3]i64{ 1, 2, 3 };
    const arr_c = [3]i64{ 1, 2, 9 };
    try testing.expect(arr_a == arr_b);
    try testing.expect(arr_a != arr_c);

    const Outcome = union(enum) { ok: zhigh.String, err_code: i32 };
    const o1: Outcome = .{ .ok = "done" };
    const o2: Outcome = .{ .ok = zhigh.str("done") };
    const o3: Outcome = .{ .err_code = 404 };
    try testing.expect(o1 == o2);
    try testing.expect(o1 != o3);

    const Account = struct { owner: zhigh.String, tag: []const u8, tier: ?u8 };
    const ac1 = Account{ .owner = "ada", .tag = "vip", .tier = 2 };
    const ac2 = Account{ .owner = zhigh.str("ada"), .tag = rt_slice[0..0], .tier = 2 };
    const ac3 = Account{ .owner = "ada", .tag = "vip", .tier = 2 };
    try testing.expect(ac1 == ac3);
    try testing.expect(ac1 != ac2);

    // Comptime value equality verification
    comptime {
        std.debug.assert(@as([]const u8, "alpha") == "alpha");
        std.debug.assert(@as([]const u8, "alpha") != "beta");
        std.debug.assert([2]u8{ 'o', 'k' } == [2]u8{ 'o', 'k' });
    }
}

test "zhigh.Symbol coercion (.tag and literal), static cache isolation, and cross-type ==" {
    const takeSym = struct {
        fn run(sym_v: zhigh.Symbol) []const u8 {
            return sym_v.slice();
        }
    }.run;

    const s_auth: zhigh.Symbol = .auth;
    const s_billing: zhigh.Symbol = "billing";
    const s_search: zhigh.Symbol = .search;
    const opt_pay: ?zhigh.Symbol = "payments";
    var rt_null_sym: ?zhigh.Symbol = null;
    _ = &rt_null_sym;

    try testing.expect(s_auth != s_billing);
    try testing.expect(s_auth != s_search);
    try testing.expect(s_auth == .auth);
    try testing.expect(.auth == s_auth);
    try testing.expect(s_billing == "billing");
    try testing.expect("billing" == s_billing);
    try testing.expect(s_billing != "auth");

    try testing.expectEqualStrings("payments", takeSym("payments"));
    try testing.expectEqualStrings("search", takeSym(.search));

    var dyn_buf = [_]u8{ 'b', 'i', 'l', 'l', 'i', 'n', 'g' };
    const dyn_slice: []const u8 = &dyn_buf;
    const as_str: zhigh.String = "billing";
    try testing.expect(s_billing == dyn_slice);
    try testing.expect(dyn_slice == s_billing);
    try testing.expect(s_billing == as_str);
    try testing.expect(as_str == s_billing);
    try testing.expect(opt_pay == .payments);
    try testing.expect(opt_pay == "payments");
    try testing.expect(rt_null_sym != .payments);
    try testing.expect(rt_null_sym == null);

    // Peer type resolution (`orelse` and `if`) with `.tag` and string literal
    const or_tag = rt_null_sym orelse .fallback;
    const or_lit = rt_null_sym orelse "lit-fallback";
    var rt_flag = false;
    _ = &rt_flag;
    const branch_sym = if (rt_flag) s_auth else .queued;
    try testing.expect(@TypeOf(or_tag) == zhigh.Symbol);
    try testing.expect(@TypeOf(or_lit) == zhigh.Symbol);
    try testing.expect(@TypeOf(branch_sym) == zhigh.Symbol);
    try testing.expect(or_tag == .fallback);
    try testing.expect(or_lit == "lit-fallback");
    try testing.expect(branch_sym == .queued);
}

test "custom user type implementing unified coercion and equality protocol" {
    const SemVer = struct {
        major: u16,
        minor: u16,
        patch: u16,

        fn parse(s: []const u8) !@This() {
            var it = std.mem.splitScalar(u8, s, '.');
            const maj = std.fmt.parseInt(u16, it.next() orelse return error.InvalidSemVer, 10) catch return error.InvalidSemVer;
            const min = std.fmt.parseInt(u16, it.next() orelse return error.InvalidSemVer, 10) catch return error.InvalidSemVer;
            const pat = std.fmt.parseInt(u16, it.next() orelse return error.InvalidSemVer, 10) catch return error.InvalidSemVer;
            if (it.next() != null) return error.InvalidSemVer;
            return .{ .major = maj, .minor = min, .patch = pat };
        }

        fn isByteLitOrSlice(comptime T: type) bool {
            return switch (@typeInfo(T)) {
                .pointer => |p| switch (p.size) {
                    .slice => p.child == u8,
                    .one => switch (@typeInfo(p.child)) {
                        .array => |arr| arr.child == u8,
                        else => false,
                    },
                    else => false,
                },
                else => false,
            };
        }

        pub fn __zhigh_can_coerce(comptime Src: type, comptime is_ct: bool) bool {
            return is_ct and isByteLitOrSlice(Src);
        }

        pub fn __zhigh_from_comptime(comptime lit: []const u8) @This() {
            return comptime parse(lit) catch @compileError("invalid SemVer literal: " ++ lit);
        }

        pub fn __zhigh_can_eql(comptime Rhs: type) bool {
            return Rhs == @This() or isByteLitOrSlice(Rhs);
        }

        pub fn eql(self: @This(), other: anytype) bool {
            if (comptime @TypeOf(other) == @This()) return std.meta.eql(self, other);
            const parsed = parse(@as([]const u8, other)) catch return false;
            return std.meta.eql(self, parsed);
        }
    };

    const min_ver: SemVer = "1.4.2";
    try testing.expectEqual(@as(u16, 1), min_ver.major);
    try testing.expectEqual(@as(u16, 4), min_ver.minor);
    try testing.expectEqual(@as(u16, 2), min_ver.patch);

    try testing.expect(min_ver == "1.4.2");
    try testing.expect("1.4.2" == min_ver);
    try testing.expect(min_ver != "2.0.0");

    var dyn_ver = [_]u8{ '1', '.', '4', '.', '2' };
    const dyn_slice: []const u8 = &dyn_ver;
    try testing.expect(min_ver == dyn_slice);

    var rt_null_ver: ?SemVer = null;
    _ = &rt_null_ver;
    const resolved_ver = rt_null_ver orelse "0.1.0";
    try testing.expect(@TypeOf(resolved_ver) == SemVer);
    try testing.expect(resolved_ver == "0.1.0");

    // Regression: synthesized `valueEql` calls inside single-expression arrow lambdas
    // must carry valid DWARF `!dbg` locations when debug symbols are enabled.
    const keywords = [_][]const u8{ "struct", "enum", "union" };
    var probe_buf = [_]u8{ 'e', 'n', 'u', 'm' };
    const probe: []const u8 = &probe_buf;
    try testing.expect(zhigh.seq.fromSlice([]const u8, &keywords).any(tok => tok == probe));
    try testing.expectEqual(@as(usize, 2), zhigh.seq.fromSlice([]const u8, &keywords).filter(tok => tok != probe).count());
}

test "universal for loops over iterators, containers, OrderedRing, and zipped ranges" {
    // 1. Direct iteration over zhigh iterators + index/bound ranges
    var line_count: usize = 0;
    var first_line_num: u32 = 0;
    for (zhigh.scan.lineSpans("one\ntwo\nthree\n"), 0..) |sp, idx| {
        if (idx == 0) first_line_num = sp.line_num;
        line_count += 1;
    }
    try testing.expectEqual(@as(u32, 1), first_line_num);
    try testing.expectEqual(@as(usize, 3), line_count);

    // Bounded zipping via `&it` stops at 2 without over-consuming remaining items.
    var raw_lines = zhigh.fs.lines("a\nb\nc\nd");
    var first_two = zhigh.List([]const u8).init();
    for (&raw_lines, 0..2) |line, _| {
        first_two.append(line);
    }
    try testing.expectEqual(@as(usize, 2), first_two.len());
    try testing.expectEqualStrings("a", first_two.get(0).?);
    try testing.expectEqualStrings("b", first_two.get(1).?);
    try testing.expectEqualStrings("c", raw_lines.next().?);

    // 2. Direct iteration over List (value and `&list` mutable pointer) and OrderedRing
    var xs = zhigh.List(i64).of(&.{ 1, 2, 3 });
    for (&xs) |*x| x.* *= 10;
    var list_sum: i64 = 0;
    for (xs) |x| list_sum += x;
    try testing.expectEqual(@as(i64, 60), list_sum);

    var ring: zhigh.OrderedRing(u16, 4) = .{};
    _ = ring.insert(3);
    _ = ring.insert(7);
    for (&ring) |*v| v.* += 1;
    var ring_sum: u16 = 0;
    for (ring) |v| ring_sum += v;
    try testing.expectEqual(@as(u16, 12), ring_sum);

    // 3. Direct iteration over Set, Map (Entry), and std.mem.tokenizeAny
    const s = zhigh.Set(u32).of(&.{ 4, 8 });
    var set_sum: u32 = 0;
    for (s) |item| set_sum += item;
    try testing.expectEqual(@as(u32, 12), set_sum);

    var m = zhigh.Map([]const u8, i64).init();
    m.put("a", 5);
    m.put("b", 9);
    var map_sum: i64 = 0;
    for (m) |entry| map_sum += entry.value;
    try testing.expectEqual(@as(i64, 14), map_sum);

    var tok_parts: usize = 0;
    for (std.mem.tokenizeAny(u8, "src/views/modals.zig", "/\\")) |_| tok_parts += 1;
    try testing.expectEqual(@as(usize, 3), tok_parts);

    // 4. Lazy filterMap + extendSeq + fromIter + lambda with iterator `for`
    var positives = zhigh.List(i64).init();
    positives.extendSeq(
        zhigh.seq.fromIter(zhigh.fs.lines("1\nskip\n4\n"))
            .filterMap(raw => std.fmt.parseInt(i64, raw, 10) catch null)
            .map(n => n * 2),
    );
    try testing.expectEqualSlices(i64, &.{ 2, 8 }, positives.constItems());

    const sumTokens = (src: []const u8) => {
        var total: usize = 0;
        for (zhigh.fs.lines(src)) |l| total += l.len;
        return total;
    };
    try testing.expectEqual(@as(usize, 5), sumTokens("hi\nzig"));

    // 5. Comptime iterator `for`
    const ct_sum = comptime blk: {
        var acc: usize = 0;
        for (zhigh.fs.lines("ab\ncde")) |l| acc += l.len;
        break :blk acc;
    };
    try testing.expectEqual(@as(usize, 5), ct_sum);
}

test "null-safe optional method calls x?.method(args...)" {
    const Box = struct {
        v: i64,
        side: ?*i64 = null,

        pub fn add(self: *const @This(), d: i64) i64 {
            return self.v + d;
        }
        pub fn maybeHalf(self: *const @This()) ?i64 {
            return if (@mod(self.v, 2) == 0) @divExact(self.v, 2) else null;
        }
        pub fn bumpAndRead(self: *@This(), d: i64) i64 {
            self.v += d;
            return self.v;
        }
        pub fn countSideEffect(self: *const @This(), p: *i64) i64 {
            p.* += 1;
            return self.v;
        }
    };

    const some_box: ?Box = Box{ .v = 10 };
    const none_box: ?Box = null;
    try testing.expectEqual(@as(?i64, 15), some_box?.add(5));
    try testing.expectEqual(@as(?i64, null), none_box?.add(5));
    try testing.expectEqual(@as(?i64, 5), some_box?.maybeHalf());
    try testing.expectEqual(@as(?i64, null), none_box?.maybeHalf());

    var mut_target: Box = .{ .v = 4 };
    const some_ptr: ?*Box = &mut_target;
    const none_ptr: ?*Box = null;
    try testing.expectEqual(@as(?i64, 7), some_ptr?.bumpAndRead(3));
    try testing.expectEqual(@as(i64, 7), mut_target.v);
    try testing.expectEqual(@as(?i64, null), none_ptr?.bumpAndRead(3));

    // Arguments must NOT be evaluated when receiver is null.
    var calls: i64 = 0;
    try testing.expectEqual(@as(?i64, null), none_box?.countSideEffect(&calls));
    try testing.expectEqual(@as(i64, 0), calls);
    try testing.expectEqual(@as(?i64, 10), some_box?.countSideEffect(&calls));
    try testing.expectEqual(@as(i64, 1), calls);
}
