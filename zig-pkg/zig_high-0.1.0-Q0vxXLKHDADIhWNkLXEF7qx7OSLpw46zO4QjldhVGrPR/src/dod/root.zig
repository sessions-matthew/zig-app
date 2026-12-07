//! Data-Oriented Design (DOD) primitives:
//! - `Table(Row)`: Comptime Struct-of-Arrays container with contiguous column slices.
//! - `Pool(T)` & `Handle(T)`: Generational slot-map with 64-bit pointer-free handles.
//! - `InternPool`, `Symbol`, & global `sym(...)`: Contiguous string interning.

const std = @import("std");
const config = @import("config");

pub const table = @import("table.zig");
pub const pool = @import("pool.zig");
pub const intern = @import("intern.zig");
pub const ordered_ring = @import("ordered_ring.zig");

pub const Table = table.Table;
pub const Pool = pool.Pool;
pub const Handle = pool.Handle;
pub const InternPool = intern.InternPool;
pub const Symbol = intern.Symbol;
pub const sym = intern.sym;
pub const OrderedRing = ordered_ring.OrderedRing;

test "Table(Row) Struct-of-Arrays contiguous column updates and swapRemove" {
    const Particle = struct {
        x: f32,
        y: f32,
        vx: f32,
        vy: f32,
        active: bool,
    };

    var tbl = if (config.is_ambient)
        Table(Particle).init()
    else
        Table(Particle).init(std.testing.allocator);
    defer tbl.deinit();

    _ = try config.asErrorUnion(tbl.insert(.{ .x = 0, .y = 1, .vx = 2, .vy = 3, .active = true }));
    _ = try config.asErrorUnion(tbl.insert(.{ .x = 10, .y = 20, .vx = 1, .vy = -1, .active = false }));
    _ = try config.asErrorUnion(tbl.insert(.{ .x = 5, .y = 5, .vx = 0.5, .vy = 0.5, .active = true }));

    // Cache-linear column sweep
    const xs = tbl.column(.x);
    const vxs = tbl.constColumn(.vx);
    for (xs, vxs) |*x, vx| {
        x.* += vx;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), tbl.get(0).x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 11.0), tbl.get(1).x, 0.001);

    const isActive = struct {
        fn check(p: Particle) bool {
            return p.active;
        }
    }.check;
    var active_idx = try config.asErrorUnion(tbl.filterIndices(isActive));
    defer active_idx.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, active_idx.constItems());

    tbl.swapRemove(1);
    try std.testing.expectEqual(@as(usize, 2), tbl.len());
    try std.testing.expectApproxEqAbs(@as(f32, 5.5), tbl.get(1).x, 0.001);
}

test "Pool(T) generational Handle(T) rejects stale handles" {
    var entities = if (config.is_ambient)
        Pool(u64).init()
    else
        Pool(u64).init(std.testing.allocator);
    defer entities.deinit();

    const h1 = try config.asErrorUnion(entities.insert(100));
    const h2 = try config.asErrorUnion(entities.insert(200));
    try std.testing.expectEqual(@as(usize, 2), entities.activeCount());
    try std.testing.expectEqual(@as(u64, 100), entities.getConst(h1).?);

    try std.testing.expect(entities.remove(h1));
    try std.testing.expect(!entities.isValid(h1));
    try std.testing.expect(entities.get(h1) == null);

    // Slot 0 reused with incremented generation -> old handle h1 stays invalid!
    const h3 = try config.asErrorUnion(entities.insert(300));
    try std.testing.expectEqual(h1.index, h3.index);
    try std.testing.expect(h1.generation != h3.generation);
    try std.testing.expect(!entities.isValid(h1));
    try std.testing.expectEqual(@as(u64, 300), entities.getConst(h3).?);
    try std.testing.expectEqual(@as(u64, 200), entities.getConst(h2).?);
}

test "InternPool and global sym() deduplicate strings into O(1) Symbols" {
    var ip = if (config.is_ambient)
        InternPool.init()
    else
        InternPool.init(std.testing.allocator);
    defer ip.deinit();

    const s1 = try config.asErrorUnion(ip.intern("player.position"));
    const s2 = try config.asErrorUnion(ip.intern("enemy.health"));
    const s3 = try config.asErrorUnion(ip.intern("player.position"));

    try std.testing.expectEqual(s1, s3);
    try std.testing.expect(s1 != s2);
    try std.testing.expectEqual(@as(usize, 2), ip.count());
    try std.testing.expectEqualStrings("enemy.health", ip.resolve(s2));

    const g1 = sym("global.hero");
    const g2 = sym("global.hero");
    const g3 = sym("global.boss");
    try std.testing.expectEqual(g1, g2);
    try std.testing.expect(g1 != g3);
    try std.testing.expectEqualStrings("global.hero", g1.slice());
    try std.testing.expectEqualStrings("global.boss", g3.slice());
}

test "OrderedRing POD insert, deduplicate, remove, retain, and stepWrap" {
    var ring = OrderedRing(u16, 4){};
    try std.testing.expect(ring.isEmpty());
    try std.testing.expect(ring.insert(10));
    try std.testing.expect(ring.insert(20));
    try std.testing.expect(ring.insert(10));
    try std.testing.expect(ring.insert(30));
    try std.testing.expectEqual(@as(usize, 3), ring.len());
    try std.testing.expectEqualSlices(u16, &.{ 10, 20, 30 }, ring.slice());
    try std.testing.expectEqual(@as(?u16, 20), ring.stepWrap(10, 1));
    try std.testing.expectEqual(@as(?u16, 30), ring.stepWrap(10, -1));

    try std.testing.expect(ring.remove(20));
    try std.testing.expectEqualSlices(u16, &.{ 10, 30 }, ring.slice());
    try std.testing.expect(ring.insert(40));
    ring.retain(struct {
        fn keep(v: u16) bool {
            return v >= 30;
        }
    }.keep);
    try std.testing.expectEqualSlices(u16, &.{ 30, 40 }, ring.slice());
    try std.testing.expectEqual(@as(?u16, 40), ring.last());
    try std.testing.expectEqual(@as(u16, 70), ring.seq().sum());
}
