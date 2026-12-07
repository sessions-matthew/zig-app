//! First-class closures, inline lambdas, value captures, and pipeline combinators (`zhigh.func`).
//! Pure Zig, zero C dependencies, 16-byte `Fn` under `-Dmem=gc` with atomic/scannable
//! Boehm GC heap dispatch and deterministic explicit-allocator / stack-borrowed modes otherwise.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");

pub const traits = @import("traits.zig");
pub const bind_mod = @import("bind.zig");
pub const closure_mod = @import("closure.zig");
pub const op = @import("op.zig");

pub const Lam = bind_mod.Lam;
pub const Bound = bind_mod.Bound;
pub const Fn = closure_mod.Fn;

pub const lam = bind_mod.lam;
pub const bind = bind_mod.bind;
pub const fnOf = closure_mod.fnOf;
pub const fnOfAs = closure_mod.fnOfAs;
pub const borrowFn = closure_mod.borrowFn;
pub const borrowFnAs = closure_mod.borrowFnAs;
pub const closure = closure_mod.closure;
pub const closureAs = closure_mod.closureAs;
pub const toFn = closure_mod.toFn;
pub const toFnAs = closure_mod.toFnAs;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

fn linear(scale: i64, bias: i64, x: i64) i64 {
    return x * scale + bias;
}

fn makeCounterAmbient(start: i64) config.OomResult(Fn(fn () i64)) {
    return closure(.{start}, struct {
        pub fn _(n: *i64) i64 {
            n.* += 1;
            return n.*;
        }
    });
}

fn makeAdderAmbient(base: i64) config.OomResult(Fn(fn (i64) i64)) {
    return closure(.{ base, "adder" }, struct {
        pub fn _(b: i64, tag: []const u8, x: i64) i64 {
            std.debug.assert(std.mem.eql(u8, tag, "adder"));
            return b + x;
        }
    });
}

test "16-byte GC Fn size and zero-boilerplate lam/bind/direct-struct lambdas" {
    if (comptime config.has_gc and @sizeOf(usize) == 8) {
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(Fn(fn (i64) i64)));
    }

    // 1. Direct `struct { pub fn _(...) ... }{}` (zero wrapper) + `lam(struct { pub fn _ })`
    const direct = struct {
        pub fn _(x: anytype) @TypeOf(x) {
            return x * 3;
        }
    }{};
    try std.testing.expectEqual(@as(i64, 21), traits.call1(direct, @as(i64, 7)));

    const double_lam = lam(struct {
        pub fn _(x: anytype) @TypeOf(x) {
            return x * 2;
        }
    });
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(double_lam)));
    try std.testing.expectEqual(@as(i64, 42), double_lam.call(@as(i64, 21)));
    try std.testing.expectEqual(@as(f64, 5.0), double_lam.call(@as(f64, 2.5)));

    // 2. Partial application + positional tuple bind + named struct bind
    const aff = bind(.{ 2, 3 }, linear);
    try std.testing.expectEqual(@as(i64, 23), aff.call(10));

    var acc: i64 = 10;
    const min_threshold: i64 = 5;
    const b = bind(.{ min_threshold, 100, "node", &acc }, struct {
        pub fn _(min: i64, bonus: i64, label: []const u8, sum_ptr: *i64, x: i64) bool {
            if (x < min) return false;
            std.debug.assert(std.mem.eql(u8, label, "node"));
            sum_ptr.* += x + bonus;
            return true;
        }
    });

    try std.testing.expect(!b.call(3));
    try std.testing.expect(b.call(7));
    try std.testing.expectEqual(@as(i64, 117), acc);
}

test "Inferred closure(), shared mem.box cells, Bound.toFn(), borrowFn, and GC survival" {
    // 1. Stateless auto-inferred fnOf + stack-inferred borrowFn
    const sq_fn = fnOf(struct {
        pub fn _(x: i64) i64 {
            return x * x;
        }
    }{});
    try std.testing.expect(sq_fn.isStateless());
    try std.testing.expectEqual(@as(i64, 49), sq_fn.call(7));

    var local_bias: i64 = 100;
    const borrowed = borrowFn(&local_bias, struct {
        pub fn _(bias: *i64, x: i64) i64 {
            bias.* += 1;
            return bias.* + x;
        }
    });
    try std.testing.expectEqual(@as(i64, 106), borrowed.call(5));
    try std.testing.expectEqual(@as(i64, 101), local_bias);

    // 2. Partial application via closure() + shared mutable mem.box across multiple closures
    if (comptime config.is_ambient) {
        var counter = try config.asErrorUnion(makeCounterAmbient(0));
        try std.testing.expectEqual(@as(i64, 1), counter.call());
        try std.testing.expectEqual(@as(i64, 2), counter.call());

        const add10 = try config.asErrorUnion(makeAdderAmbient(10));
        const aff = try config.asErrorUnion(closure(.{ 2, 5 }, linear));
        const promoted = try config.asErrorUnion(bind(.{ 3, 1 }, linear).toFn());
        try std.testing.expectEqual(@as(i64, 25), aff.call(10));
        try std.testing.expectEqual(@as(i64, 31), promoted.call(10));

        const bal = try config.asErrorUnion(mem.box(100));
        const deposit = try config.asErrorUnion(closure(.{bal}, struct {
            pub fn _(b: *i64, amt: i64) i64 {
                b.* += amt;
                return b.*;
            }
        }));
        const withdraw = try config.asErrorUnion(closure(.{bal}, struct {
            pub fn _(b: *i64, amt: i64) i64 {
                b.* -= amt;
                return b.*;
            }
        }));
        try std.testing.expectEqual(@as(i64, 140), deposit.call(40));
        try std.testing.expectEqual(@as(i64, 115), withdraw.call(25));

        const handlers = [_]Fn(fn (i64) i64){ sq_fn, add10, aff };
        var sum: i64 = 0;
        for (handlers) |h| sum += h.call(5);
        try std.testing.expectEqual(@as(i64, 25 + 15 + 15), sum);

        if (comptime config.has_gc) {
            mem.gc.collect();
            try std.testing.expectEqual(@as(i64, 3), counter.call());
            try std.testing.expectEqual(@as(i64, 19), add10.call(9));
            try std.testing.expectEqual(@as(i64, 120), deposit.call(5));
        }
    } else {
        var counter = try config.asErrorUnion(closure(std.testing.allocator, .{10}, struct {
            pub fn _(n: *i64) i64 {
                n.* += 1;
                return n.*;
            }
        }));
        defer counter.deinit(std.testing.allocator);

        var add10 = try config.asErrorUnion(closure(std.testing.allocator, .{10}, struct {
            pub fn _(b: i64, x: i64) i64 {
                return b + x;
            }
        }));
        defer add10.deinit(std.testing.allocator);

        var promoted = try config.asErrorUnion(bind(.{ 2, 5 }, linear).toFn(std.testing.allocator));
        defer promoted.deinit(std.testing.allocator);

        const bal = try config.asErrorUnion(mem.box(std.testing.allocator, 100));
        defer std.testing.allocator.destroy(bal);

        var deposit = try config.asErrorUnion(closure(std.testing.allocator, .{bal}, struct {
            pub fn _(b: *i64, amt: i64) i64 {
                b.* += amt;
                return b.*;
            }
        }));
        defer deposit.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(i64, 11), counter.call());
        try std.testing.expectEqual(@as(i64, 12), counter.call());
        try std.testing.expectEqual(@as(i64, 25), add10.call(15));
        try std.testing.expectEqual(@as(i64, 25), promoted.call(10));
        try std.testing.expectEqual(@as(i64, 130), deposit.call(30));
    }
}

test "op combinators: fluent .and_/.or_/.then chains, fieldEq, string predicates, ascBy/descBy" {
    const in_band = op.gte(10).and_(op.lt(20));
    try std.testing.expect(in_band.call(@as(i32, 10)));
    try std.testing.expect(!in_band.call(@as(i32, 20)));

    const edge = op.lt(0).or_(op.eq(100));
    try std.testing.expect(edge.call(@as(i32, -1)));
    try std.testing.expect(edge.call(@as(i32, 100)));
    try std.testing.expect(!edge.call(@as(i32, 50)));

    const affine = op.mul(2).then(op.add(3));
    try std.testing.expectEqual(@as(i64, 13), affine.call(@as(i64, 5)));

    const Row = struct { name: []const u8, hp: i32, active: bool };
    const r1: Row = .{ .name = "svc-alpha", .hp = 90, .active = true };
    const r2: Row = .{ .name = "web-beta", .hp = 40, .active = false };

    try std.testing.expect(op.fieldEq(.active, true).and_(op.fieldGt(.hp, 50)).call(r1));
    try std.testing.expect(!op.fieldEq(.active, true).and_(op.fieldGt(.hp, 50)).call(r2));
    try std.testing.expectEqual(@as(i32, 190), op.field(.hp).then(op.mul(2)).then(op.add(10)).call(r1));
    try std.testing.expect(op.fieldEq(.name, "svc-alpha").call(r1));
    try std.testing.expect(op.startsWith("svc-").call(r1.name));
    try std.testing.expect(op.endsWith("beta").call(r2.name));
    try std.testing.expect(op.containsStr("alp").call(r1.name));
    try std.testing.expect(op.nonEmpty().call(r1.name));
    try std.testing.expect(!op.nonEmpty().call(@as([]const u8, "")));
    try std.testing.expect(op.descBy(.hp).call(r1, r2));
    try std.testing.expect(op.ascBy(.hp).call(r2, r1));
}
