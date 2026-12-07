//! Contiguous Data-Oriented Collections & Kotlin-inspired Functional Pipelines.

const std = @import("std");
const config = @import("config");
const str = if (config.enable_strings) @import("str") else struct {};

pub const traits = @import("traits.zig");
pub const fn_traits = @import("fn_traits.zig");
pub const combinators = @import("combinators.zig");
pub const list = @import("list.zig");
pub const map = @import("map.zig");
pub const set = @import("set.zig");
pub const seq = @import("seq.zig");

pub const List = list.List;
pub const Map = map.Map;
pub const Set = set.Set;
pub const Sequence = seq.Sequence;
pub const groupBy = map.groupBy;
pub const associateBy = map.associateBy;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

fn isEven(x: i32) bool {
    return @mod(x, 2) == 0;
}

fn square(x: i32) i64 {
    return @as(i64, x) * @as(i64, x);
}

fn sumI64(acc: i64, x: i64) i64 {
    return acc + x;
}

fn ascI32(_: void, a: i32, b: i32) bool {
    return a < b;
}

test "List Kotlin-style pipelines (inferred map, closures, combinators, field sort)" {
    var nums = if (config.is_ambient)
        try config.asErrorUnion(List(i32).of(&.{ 5, 2, 8, 1, 4, 7, 6 }))
    else
        try config.asErrorUnion(List(i32).of(std.testing.allocator, &.{ 5, 2, 8, 1, 4, 7, 6 }));
    defer nums.deinit();

    var evens = try config.asErrorUnion(nums.filter(isEven));
    defer evens.deinit();
    try std.testing.expectEqualSlices(i32, &.{ 2, 8, 4, 6 }, evens.constItems());

    // 1-arg inferred map(square)
    var sq = try config.asErrorUnion(evens.map(square));
    defer sq.deinit();
    try std.testing.expectEqual(@as(i64, 4 + 64 + 16 + 36), sq.fold(@as(i64, 0), sumI64));
    try std.testing.expectEqual(@as(i64, 120), sq.sum());
    try std.testing.expectEqual(@as(?i64, 4), sq.min());
    try std.testing.expectEqual(@as(?i64, 64), sq.max());

    var sorted = try config.asErrorUnion(nums.sortedBy(ascI32));
    defer sorted.deinit();
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 4, 5, 6, 7, 8 }, sorted.constItems());

    var part = try config.asErrorUnion(sorted.partition(isEven));
    defer part.deinit();
    try std.testing.expectEqualSlices(i32, &.{ 2, 4, 6, 8 }, part.matching.constItems());
    try std.testing.expectEqualSlices(i32, &.{ 1, 5, 7 }, part.rest.constItems());

    var chunks = try config.asErrorUnion(sorted.chunked(3));
    defer chunks.deinit();
    try std.testing.expectEqual(@as(usize, 3), chunks.len());
    try std.testing.expectEqualSlices(i32, &.{8}, chunks.get(2).?);

    var wins = try config.asErrorUnion(evens.windowed(2, 1));
    defer wins.deinit();
    try std.testing.expectEqual(@as(usize, 3), wins.len());
    try std.testing.expectEqualSlices(i32, &.{ 8, 4 }, wins.get(1).?);

    // Stateful closure + combinators
    const Scale = struct {
        factor: i32,
        pub fn call(self: @This(), x: i32) i32 {
            return x * self.factor;
        }
    };
    const runtime_factor: i32 = 3;
    var gt4 = try config.asErrorUnion(evens.filter(combinators.gt(4)));
    defer gt4.deinit();
    var scaled = try config.asErrorUnion(gt4.map(Scale{ .factor = runtime_factor }));
    defer scaled.deinit();
    try std.testing.expectEqualSlices(i32, &.{ 24, 18 }, scaled.constItems());

    // Struct field sort & projection
    const Player = struct { hp: i32, lvl: u8 };
    var players = if (config.is_ambient)
        try config.asErrorUnion(List(Player).of(&.{ .{ .hp = 90, .lvl = 3 }, .{ .hp = 40, .lvl = 1 }, .{ .hp = 75, .lvl = 2 } }))
    else
        try config.asErrorUnion(List(Player).of(std.testing.allocator, &.{ .{ .hp = 90, .lvl = 3 }, .{ .hp = 40, .lvl = 1 }, .{ .hp = 75, .lvl = 2 } }));
    defer players.deinit();
    players.sortInPlaceByField(.hp);
    try std.testing.expectEqual(@as(i32, 40), players.get(0).?.hp);
    try std.testing.expectEqual(@as(i32, 205), players.seq().map(combinators.field(.hp)).sum());
}

test "Lazy Sequence pipeline with combinators performs zero intermediate heap allocations" {
    const raw = [_]i32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    const total = seq.fromSlice(i32, &raw)
        .drop(1)
        .filter(isEven)
        .map(square)
        .take(3)
        .sum();
    try std.testing.expectEqual(@as(i64, 56), total);

    const comb_sum = seq.range(i32, 1, 6)
        .filter(combinators.gt(2))
        .map(combinators.mul(10))
        .sum();
    // 30 + 40 + 50 = 120
    try std.testing.expectEqual(@as(i32, 120), comb_sum);

    var collected = if (config.is_ambient)
        try config.asErrorUnion(seq.range(i32, 1, 6).filter(isEven).toList())
    else
        try config.asErrorUnion(seq.range(i32, 1, 6).filter(isEven).toList(std.testing.allocator));
    defer collected.deinit();
    try std.testing.expectEqualSlices(i32, &.{ 2, 4 }, collected.constItems());
}

test "Map and Set with String, slice, and groupBy" {
    if (comptime config.enable_strings) {
        var scores = if (config.is_ambient)
            Map(str.String, i32).init()
        else
            Map(str.String, i32).init(std.testing.allocator);
        defer scores.deinit();

        try config.asErrorUnion(scores.put(str.String.fromLiteral("alice"), 10));
        try config.asErrorUnion(scores.put(str.String.fromLiteral("bob"), 25));
        try std.testing.expectEqual(@as(i32, 25), scores.get(str.String.fromLiteral("bob")).?);
        try std.testing.expect(scores.remove(str.String.fromLiteral("alice")));
        try std.testing.expectEqual(@as(usize, 1), scores.count());
    }

    var a = if (config.is_ambient)
        try config.asErrorUnion(Set(i32).of(&.{ 1, 2, 3 }))
    else
        try config.asErrorUnion(Set(i32).of(std.testing.allocator, &.{ 1, 2, 3 }));
    defer a.deinit();

    var b = if (config.is_ambient)
        try config.asErrorUnion(Set(i32).of(&.{ 2, 3, 4 }))
    else
        try config.asErrorUnion(Set(i32).of(std.testing.allocator, &.{ 2, 3, 4 }));
    defer b.deinit();

    var u = try config.asErrorUnion(a.unionWith(&b));
    defer u.deinit();
    try std.testing.expectEqual(@as(usize, 4), u.count());

    var inter = try config.asErrorUnion(a.intersect(&b));
    defer inter.deinit();
    try std.testing.expectEqual(@as(usize, 2), inter.count());
    try std.testing.expect(inter.isSubsetOf(&a));

    const Item = struct { group: u8, val: i32 };
    const items = [_]Item{
        .{ .group = 1, .val = 10 },
        .{ .group = 2, .val = 20 },
        .{ .group = 1, .val = 30 },
    };
    var grouped = if (config.is_ambient)
        try config.asErrorUnion(groupBy(Item, u8, &items, combinators.field(.group)))
    else
        try config.asErrorUnion(groupBy(std.testing.allocator, Item, u8, &items, combinators.field(.group)));
    defer {
        for (grouped.values()) |*lst| lst.deinit();
        grouped.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), grouped.get(1).?.len());
}

test "List and Sequence with func.lam, func.bind, func.Fn, retain, forEach, and sortWith" {
    const func = @import("func");
    const op = func.op;

    const Hero = struct { name: []const u8, hp: i32, active: bool };
    var heroes = if (config.is_ambient)
        try config.asErrorUnion(List(Hero).of(&.{
            .{ .name = "aria", .hp = 85, .active = true },
            .{ .name = "bram", .hp = 30, .active = false },
            .{ .name = "cora", .hp = 120, .active = true },
            .{ .name = "dax", .hp = 60, .active = true },
        }))
    else
        try config.asErrorUnion(List(Hero).of(std.testing.allocator, &.{
            .{ .name = "aria", .hp = 85, .active = true },
            .{ .name = "bram", .hp = 30, .active = false },
            .{ .name = "cora", .hp = 120, .active = true },
            .{ .name = "dax", .hp = 60, .active = true },
        }));
    defer heroes.deinit();

    const min_hp: i32 = 50;
    var bonus_total: i32 = 0;

    // 1. bind captures both `min_hp` and `&bonus_total` in Sequence pipeline
    const active_high_hp = heroes.seq()
        .filter(op.fieldEq(.active, true))
        .map(op.field(.hp))
        .filter(func.bind(.{ .min = min_hp }, struct {
            fn f(c: anytype, hp: i32) bool {
                return hp >= c.min;
            }
        }.f))
        .map(func.lam(struct {
            fn f(hp: anytype) @TypeOf(hp) {
                return hp + 10;
            }
        }.f))
        .sum();
    // (85+10) + (120+10) + (60+10) = 95 + 130 + 70 = 295
    try std.testing.expectEqual(@as(i32, 295), active_high_hp);

    // 2. retain + sortWith(op.descBy(.hp)) + forEach with mutable bind
    heroes.retain(op.and_(op.fieldEq(.active, true), op.fieldGt(.hp, 50)));
    heroes.sortWith(op.descBy(.hp));
    try std.testing.expectEqual(@as(usize, 3), heroes.len());
    try std.testing.expectEqualStrings("cora", heroes.get(0).?.name);
    try std.testing.expectEqualStrings("dax", heroes.get(2).?.name);

    heroes.forEach(func.bind(.{ .sum = &bonus_total }, struct {
        fn addHp(c: anytype, h: Hero) void {
            c.sum.* += h.hp;
        }
    }.addHp));
    try std.testing.expectEqual(@as(i32, 265), bonus_total);

    // 3. First-class Fn(Sig) passed into List.map
    var nums = if (config.is_ambient)
        try config.asErrorUnion(List(i64).of(&.{ 1, 2, 3 }))
    else
        try config.asErrorUnion(List(i64).of(std.testing.allocator, &.{ 1, 2, 3 }));
    defer nums.deinit();

    const offset: i64 = 100;
    var mapper = if (config.is_ambient)
        try config.asErrorUnion(func.closure(.{offset}, struct {
            pub fn _(off: i64, x: i64) i64 {
                return x + off;
            }
        }))
    else
        try config.asErrorUnion(func.closure(std.testing.allocator, .{offset}, struct {
            pub fn _(off: i64, x: i64) i64 {
                return x + off;
            }
        }));
    defer if (!config.is_ambient) mapper.deinit(std.testing.allocator);

    var mapped = try config.asErrorUnion(nums.map(mapper));
    defer mapped.deinit();
    try std.testing.expectEqualSlices(i64, &.{ 101, 102, 103 }, mapped.constItems());
}

test "findIndex, findMap, forEachMut, enumerated, toSet, and slice-wrapper Set/Map" {
    var items_list = if (config.is_ambient)
        try config.asErrorUnion(List(i32).of(&.{ 10, 25, 30, 45 }))
    else
        try config.asErrorUnion(List(i32).of(std.testing.allocator, &.{ 10, 25, 30, 45 }));
    defer items_list.deinit();

    try std.testing.expectEqual(@as(?usize, 1), items_list.indexOf(25));
    try std.testing.expectEqual(@as(?usize, 2), items_list.findIndex(struct {
        fn gt28(v: i32) bool {
            return v > 28;
        }
    }.gt28));
    try std.testing.expectEqual(@as(?i32, 300), items_list.findMap(struct {
        fn pickEvenAbove20(v: i32) ?i32 {
            return if (v > 20 and @mod(v, 2) == 0) v * 10 else null;
        }
    }.pickEvenAbove20));

    items_list.forEachMut(struct {
        fn inc(p: *i32) void {
            p.* += 1;
        }
    }.inc);
    try std.testing.expectEqualSlices(i32, &.{ 11, 26, 31, 46 }, items_list.constItems());

    var seq_list = seq.fromSlice(i32, items_list.constItems());
    try std.testing.expectEqual(@as(?i32, 31), seq_list.find(struct {
        fn eq31(v: i32) bool {
            return v == 31;
        }
    }.eq31));

    var sum_idx_plus_val: usize = 0;
    seq.fromSlice(i32, items_list.constItems()).enumerated().forEach(@import("func").bind(.{ .acc = &sum_idx_plus_val }, struct {
        fn add(c: anytype, item: seq.Enumerated(i32)) void {
            c.acc.* += item.index + @as(usize, @intCast(item.value));
        }
    }.add));
    try std.testing.expectEqual(@as(usize, (0 + 11) + (1 + 26) + (2 + 31) + (3 + 46)), sum_idx_plus_val);

    var s = if (config.is_ambient)
        try config.asErrorUnion(seq.fromSlice(i32, &.{ 3, 1, 3, 2 }).toSet())
    else
        try config.asErrorUnion(seq.fromSlice(i32, &.{ 3, 1, 3, 2 }).toSet(std.testing.allocator));
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 3), s.count());
    try std.testing.expect(s.contains(2));

    const InlineBuf = struct {
        buf: [32]u8 = @splat(0),
        len: usize = 0,
        pub fn init(v: []const u8) @This() {
            var out = @This(){};
            @memcpy(out.buf[0..v.len], v);
            out.len = v.len;
            return out;
        }
        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
        pub fn eql(self: *const @This(), other: []const u8) bool {
            return std.mem.eql(u8, self.slice(), other);
        }
    };
    var str_set = if (config.is_ambient)
        Set(InlineBuf).init()
    else
        Set(InlineBuf).init(std.testing.allocator);
    defer str_set.deinit();
    try config.asErrorUnion(str_set.add(InlineBuf.init("src/main.zig")));
    try std.testing.expect(str_set.contains(InlineBuf.init("src/main.zig")));
    try std.testing.expect(!str_set.contains(InlineBuf.init("other.zig")));
}
