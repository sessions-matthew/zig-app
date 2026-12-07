//! Pure-Zig SIMD 2D spatial library (`@import("spatial")`).
//! Has zero dependency on `zig-high` and operates directly on plain Zig structs and `[]f32` slices.

const std = @import("std");

pub const Vec2 = struct {
    x: f32,
    y: f32,
};

/// Integrates contiguous X/Y position slices in-place using 4-wide `@Vector(4, f32)` SIMD.
pub fn integrateSimd(
    xs: []f32,
    ys: []f32,
    vxs: []const f32,
    vys: []const f32,
    dt: f32,
) void {
    std.debug.assert(xs.len == ys.len and xs.len == vxs.len and xs.len == vys.len);
    const dt_vec: @Vector(4, f32) = @splat(dt);

    var i: usize = 0;
    while (i + 4 <= xs.len) : (i += 4) {
        const vx: @Vector(4, f32) = vxs[i..][0..4].*;
        const vy: @Vector(4, f32) = vys[i..][0..4].*;
        var px: @Vector(4, f32) = xs[i..][0..4].*;
        var py: @Vector(4, f32) = ys[i..][0..4].*;
        px += vx * dt_vec;
        py += vy * dt_vec;
        xs[i..][0..4].* = px;
        ys[i..][0..4].* = py;
    }
    while (i < xs.len) : (i += 1) {
        xs[i] += vxs[i] * dt;
        ys[i] += vys[i] * dt;
    }
}

pub fn distanceSq(a: Vec2, b: Vec2) f32 {
    const dx = a.x - b.x;
    const dy = a.y - b.y;
    return @mulAdd(f32, dx, dx, dy * dy);
}

pub fn countWithinRadius(xs: []const f32, ys: []const f32, origin: Vec2, radius: f32) usize {
    std.debug.assert(xs.len == ys.len);
    const r2 = radius * radius;
    var hits: usize = 0;
    for (xs, ys) |x, y| {
        if (distanceSq(.{ .x = x, .y = y }, origin) <= r2) {
            hits += 1;
        }
    }
    return hits;
}

test "spatial SIMD integration and radius query" {
    var xs = [_]f32{ 0, 1, 2, 3, 10 };
    var ys = [_]f32{ 0, 1, 2, 3, 10 };
    const vxs = [_]f32{ 1, 1, 1, 1, -2 };
    const vys = [_]f32{ 0.5, 0.5, 0.5, 0.5, -1 };

    integrateSimd(&xs, &ys, &vxs, &vys, 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), xs[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), xs[4], 0.001);
    try std.testing.expectEqual(@as(usize, 3), countWithinRadius(&xs, &ys, .{ .x = 0, .y = 0 }, 5.0));
}
