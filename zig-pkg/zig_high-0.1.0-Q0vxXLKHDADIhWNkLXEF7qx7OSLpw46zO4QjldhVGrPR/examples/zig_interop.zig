//! Standard Zig executable (`b.addExecutable`) demonstrating seamless interop between
//! Zig's `std` library, a pure-Zig SIMD module (`@import("spatial")`), and `zhigh`
//! (`@import("zhigh")` + focused submodule `@import("dod")`) with zero explicit runtime init.
//!
//! Run with: `zig build run-interop`

const std = @import("std");
const spatial = @import("spatial");
const zhigh = @import("zhigh");
const zhigh_dod = @import("dod");

const TelemetryPacket = struct {
    label: []const u8,
    spec: []const u8,
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
};

const BodyRow = struct {
    id: zhigh_dod.Symbol,
    role: zhigh.String,
    tier: i64,
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
};

fn scoreWorker(out: zhigh.Chan(i64), pos: spatial.Vec2, tier: i64) void {
    const dist2 = spatial.distanceSq(pos, .{ .x = 0.0, .y = 0.0 });
    const bonus: i64 = @intFromFloat(@round(dist2));
    out.send(tier * 10 + bonus);
}

pub fn main() !void {
    // 1. Parse JSON input using Zig's `std.json` + `std.heap.ArenaAllocator`,
    //    then clean/intern/store records into `zhigh` Strings, Symbols, and SoA Table.
    const raw_json =
        \\[
        \\  {"label":"  drone.alpha  ","spec":"scout:3","x":1.0,"y":2.0,"vx":1.5,"vy":0.5},
        \\  {"label":"  drone.be\u0301ta ","spec":"relay:5","x":2.0,"y":1.0,"vx":0.5,"vy":1.0},
        \\  {"label":"  drone.gamma  ","spec":"heavy:8","x":10.0,"y":12.0,"vx":-1.0,"vy":-0.5},
        \\  {"label":"  drone.delta  ","spec":"scout:4","x":-1.0,"y":0.5,"vx":2.0,"vy":1.5},
        \\  {"label":"  drone.omega  ","spec":"boss:12","x":20.0,"y":20.0,"vx":-2.0,"vy":-2.0}
        \\]
    ;

    var json_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer json_arena.deinit();

    const parsed = try std.json.parseFromSlice([]const TelemetryPacket, json_arena.allocator(), raw_json, .{});
    const spec_re = zhigh.mustRe("([a-z]+):(\\d+)");

    var bodies: zhigh.Table(BodyRow) = .{};
    for (parsed.value) |pkt| {
        const clean_label = zhigh.str(pkt.label).trim().normalize(.nfc);
        const m = spec_re.find(pkt.spec).?;
        const tier = try std.fmt.parseInt(i64, m.group(2).?, 10);

        _ = bodies.insert(.{
            .id = zhigh_dod.sym(clean_label.bytes()),
            .role = zhigh.str(m.group(1).?).toUpper(),
            .tier = tier,
            .x = pkt.x,
            .y = pkt.y,
            .vx = pkt.vx,
            .vy = pkt.vy,
        });
    }

    // 2. Zero-copy slice handoff: pass `zhigh.Table` SoA columns straight into
    //    the pure-Zig `@import("spatial")` SIMD library (`[]f32` / `[]const f32`).
    spatial.integrateSimd(
        bodies.column(.x),
        bodies.column(.y),
        bodies.constColumn(.vx),
        bodies.constColumn(.vy),
        2.0,
    );
    const nearby = spatial.countWithinRadius(
        bodies.constColumn(.x),
        bodies.constColumn(.y),
        .{ .x = 0.0, .y = 0.0 },
        8.0,
    );
    zhigh.println(.{ "[interop/spatial] integrated", bodies.len(), "bodies via @Vector SIMD | within r=8:", nearby });

    // 3. Concurrent fan-out/fan-in combining `zhigh.WaitGroup` + `zhigh.Chan` with `spatial.distanceSq`,
    //    then aggregating with `zhigh.List` / `Sequence`.
    const ch = zhigh.chan(i64, 8);
    var wg: zhigh.WaitGroup = .{};
    for (bodies.constColumn(.x), bodies.constColumn(.y), bodies.constColumn(.tier)) |x, y, tier| {
        wg.go(scoreWorker, .{ ch, spatial.Vec2{ .x = x, .y = y }, tier });
    }
    wg.closeWhenDone(ch);

    var scores = zhigh.List(i64).init();
    while (ch.recv()) |sc| scores.append(sc);
    const high_score_sum = scores.seq().filter(zhigh.gt(50)).sum();
    zhigh.println(.{ "[interop/sync+seq] high-priority telemetry score sum =", high_score_sum });

    // 4. Pass `zhigh.String` UTF-8 bytes directly into Zig's `std.crypto.hash.Blake3` + `std.fmt.bytesToHex`.
    const first = bodies.get(1);
    const report = zhigh.fmt("entity={s}|role={s}|nearby={d}|sum={d}", .{
        first.id.slice(),
        first.role.bytes(),
        nearby,
        high_score_sum,
    });
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(report.bytes(), &digest, .{});
    const hex_prefix = std.fmt.bytesToHex(digest[0..8], .lower);
    zhigh.println(.{ "[interop/std.crypto] report:", report, "| blake3:", &hex_prefix });
}
