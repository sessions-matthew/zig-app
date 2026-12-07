//! Compiler-Extension Flagship Showcase (`./compiler/out/bin/zig build run-extensions`):
//! Demonstrates zero-boilerplate lambdas and compiler-integrated closures (`0.17.0+zhigh`):
//! 1. Short arrow (`x => ...`) & Zig-native (`fn (x) { ... }`, `fn () { ... }`) lambdas + `fold`
//! 2. Mutable `var` capture (`x => { acc += x; }`) + inferred block return types
//! 3. Auto GC-promoted escaping `var` closures (`makeCounter`, `makeAccount`) & implicit `Fn(Sig)` coercion
//! 4. Nested curried closures (`(a: i64) => (b: i64) => ...`)
//! 5. Stateless lambdas as raw `*const fn (...)` pointers, zero-`struct` `bind`/`lam`, & `f(args...)`
//! 6. Null-safe optional chaining (`?.`) across structs & `Map.get(k)?.field`

const std = @import("std");
const zhigh = @import("zhigh");
const op = zhigh.op;

const FnI64 = zhigh.Fn(fn (i64) i64);

const Profile = struct {
    email: ?[]const u8,
    tier: u8,
};

const User = struct {
    name: []const u8,
    profile: ?Profile,
};

fn makeScaledAdder(base: i64, scale: i64) FnI64 {
    // Parameter type (`i64`) and return type infer from `FnI64` + implicit GC coercion!
    return x => x * scale + base;
}

fn makeCounter(start: i64) zhigh.Fn(fn () i64) {
    var n = start;
    return fn() {
        n += 1;
        return n;
    };
}

fn makeAccount(initial_balance: i64) struct { deposit: FnI64, withdraw: FnI64 } {
    // Captured mutable `var` automatically promotes to the GC heap so multiple closures share it!
    var bal = initial_balance;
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

fn compose(f: FnI64, g: FnI64) FnI64 {
    return x => f(g(x));
}

pub fn main() !void {
    std.debug.assert(zhigh.has_compiler_extensions);
    try runShowcase(3);
}

fn runShowcase(scale: i64) !void {
    // -------------------------------------------------------------------------
    // 1. Short arrow lambdas + inferred `fold` inside `List` / `Sequence` pipelines
    // -------------------------------------------------------------------------
    var nums = zhigh.List(i64).of(&.{ 1, 2, 3, 4, 5, 6 });
    var transformed = nums
        .seq()
        .filter(x => @mod(x, 2) == 0)
        .map(x => x * scale + 1)
        .toList();
    // [2, 4, 6] -> [7, 13, 19]
    std.debug.assert(transformed.len() == 3);
    std.debug.assert(transformed.get(0) == 7);
    std.debug.assert(transformed.get(1) == 13);
    std.debug.assert(transformed.get(2) == 19);

    const folded = transformed.fold(0, (a, x) => a + x);
    std.debug.assert(folded == 39);
    std.debug.assert(transformed.any(x => x > 15));

    transformed.sortWith((a, b) => a > b);
    std.debug.assert(transformed.get(0) == 19 and transformed.get(2) == 7);
    zhigh.println(.{ "[1/6] seq+sort:", transformed.constItems(), "| fold:", folded });

    // -------------------------------------------------------------------------
    // 2. Mutable `var` capture + inferred-return block closures
    // -------------------------------------------------------------------------
    var acc: i64 = 0;
    const add_into_acc = x => {
        acc += x;
    };
    add_into_acc(@as(i64, 10));
    add_into_acc(@as(i64, 15));
    transformed.forEach(add_into_acc); // += 19 + 13 + 7 = 64
    std.debug.assert(acc == 64);

    const clamped_step = (x: i64) => {
        if (x < 0) return 0;
        return x * scale;
    };
    std.debug.assert(clamped_step(-5) == 0);
    std.debug.assert(clamped_step(7) == 21);
    zhigh.println(.{ "[2/6] mut_capture acc:", acc, "| clamped_step(7):", clamped_step(7) });

    // -------------------------------------------------------------------------
    // 3. Auto GC-promoted escaping `var` closures + implicit `Fn(Sig)` coercion
    // -------------------------------------------------------------------------
    const tick = makeCounter(10);
    std.debug.assert(tick() == 11);

    const acct = makeAccount(100);
    std.debug.assert(acct.deposit(50) == 150);
    std.debug.assert(acct.withdraw(20) == 130);

    var pipeline = zhigh.List(FnI64).init();
    pipeline.append(makeScaledAdder(1, 2)); // x * 2 + 1
    pipeline.append(x => x + scale * 10); // implicitly coerced to `FnI64`
    pipeline.append(clamped_step); // block closure implicitly promoted to `FnI64`

    const composed = compose(pipeline.get(1).?, pipeline.get(0).?);
    std.debug.assert(composed(4) == 39); // (4*2 + 1) + 30

    zhigh.gc.collect();

    var value: i64 = 4; // (4*2 + 1)=9 -> (9 + 30)=39 -> (39 * 3)=117
    for (pipeline.items()) |f| {
        value = f(value);
    }
    std.debug.assert(value == 117);
    zhigh.println(.{ "[3/6] tick:", tick(), "| acct:", acct.deposit(0), "| composed(4):", composed(4), "| pipeline:", value });

    // -------------------------------------------------------------------------
    // 4. Nested curried closures capturing outer frames
    // -------------------------------------------------------------------------
    const affine = (a: i64) => (b: i64) => a * b + scale;
    const times4 = affine(4);
    std.debug.assert(times4(5) == 23);
    std.debug.assert(affine(4)(6) == 27);
    zhigh.println(.{ "[4/6] curried affine(4)(5):", times4(5), "| affine(4)(6):", affine(4)(6) });

    // -------------------------------------------------------------------------
    // 5. Stateless fn ptrs, zero-`struct` `bind`/`lam`, & `f(args...)` combinators
    // -------------------------------------------------------------------------
    const raw_cb: *const fn (i64) i64 = x => x * 3 + 1;
    const mul2 = op.mul(@as(i64, 2));
    const piped = op.add(@as(i64, 5)).then(mul2);
    const bound_fn = zhigh.bind(.{scale}, (s, x) => x + s);
    const double_lam = zhigh.lam(fn(x: i64) {
        return x * 2;
    });

    std.debug.assert(raw_cb(7) == 22);
    std.debug.assert(mul2(@as(i64, 21)) == 42);
    std.debug.assert(piped(@as(i64, 7)) == 24);
    std.debug.assert(bound_fn(9) == 12);
    std.debug.assert(double_lam(11) == 22);
    zhigh.println(.{ "[5/6] functors:", raw_cb(7), mul2(@as(i64, 21)), piped(@as(i64, 7)), bound_fn(9), double_lam(11) });

    // -------------------------------------------------------------------------
    // 6. Null-safe optional chaining (`?.`) on structs and `Map.get(k)?.field`
    // -------------------------------------------------------------------------
    const alice = User{ .name = "alice", .profile = Profile{ .email = "alice@zhigh.dev", .tier = 3 } };
    const bob = User{ .name = "bob", .profile = null };

    var users = zhigh.Map([]const u8, User).init();
    users.put("alice", alice);
    users.put("bob", bob);

    const opt_alice: ?User = alice;
    const opt_bob: ?User = bob;
    const nobody: ?User = null;

    const alice_email = opt_alice?.profile?.email orelse "none";
    const bob_email = opt_bob?.profile?.email orelse "none";
    const nobody_email = nobody?.profile?.email orelse "none";
    const map_alice_tier = users.get("alice")?.profile?.tier orelse 0;
    const map_missing_email = users.get("charlie")?.profile?.email orelse "unregistered";

    const alice_tag: zhigh.String = "alice-zhigh";
    const opt_name: ?zhigh.String = opt_alice?.name orelse "anon";

    std.debug.assert(alice_email == "alice@zhigh.dev");
    std.debug.assert(bob_email == "none");
    std.debug.assert(nobody_email == "none");
    std.debug.assert(map_alice_tier == 3);
    std.debug.assert(map_missing_email == "unregistered");
    std.debug.assert(alice_tag == "alice-zhigh" and opt_name == "alice");

    zhigh.printfln("[6/6] opt-chain+eq: alice={s} (tier={d}) bob={s} nobody={s} map_missing={s} tag={f}", .{
        alice_email,
        map_alice_tier,
        bob_email,
        nobody_email,
        map_missing_email,
        alice_tag,
    });
}
