//! WebAssembly Guest & Portable Plugin Performance Benchmark (`src/platform/wasm_bench.zig`).
//!
//! Run via `zig build bench-wasm -Doptimize=ReleaseFast`.
//! Measures:
//!   1. Cold load latency (`lightning_guest.wasm`)
//!   2. State-preserving hot-reload latency (avg across 10 reloads)
//!   3. Idle two-phase frame (`Pass.input` early-exit, P50/P95)
//!   4. Active paint + Skia command stream replay frame on 1080x700 raster Surface (P50/P95)
//!   5. Portable `.wasm` plugin load + hook latency (`doc_metrics.wasm`)

const std = @import("std");
const skia = @import("skia");
const platform = @import("platform");

const app_api = platform.app_api;
const bundle = platform.bundle;
const state_store = platform.state_store;
const hot_wasm = platform.hot_wasm;
const wasm_plugin_host = platform.wasm_plugin_host;
const profiler = platform.profiler;
const fs_util = platform.fs_util;

pub fn main() !void {
    const alloc = std.heap.c_allocator;

    const app_bytes = try bundle.readFileAllocZ(alloc, "zig-out/wasm/lightning_guest.wasm");
    defer alloc.free(app_bytes);
    const plugin_bytes = try bundle.readFileAllocZ(alloc, "zig-out/wasm-plugins/doc_metrics.wasm");
    defer alloc.free(plugin_bytes);

    var store = state_store.StateStore.init(alloc);
    defer store.deinit();
    var snap = state_store.SnapshotBuffer.init(alloc);
    defer snap.deinit();

    const width: i32 = 1080;
    const height: i32 = 700;
    const surface = try skia.Surface.initRasterN32Premul(width, height);
    defer surface.deinit();

    var ctx = app_api.PlatformContext{
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
        .dpi_scale = 1.0,
        .start_empty_workspace = true,
    };
    ctx.bindHostStores(&store, &snap);

    var hot = hot_wasm.HotWasm.init(alloc, ".");
    defer hot.deinit();

    // 1. Cold load
    const t_cold_0 = profiler.nowNs();
    try hot.loadFromBytes(app_bytes, &ctx);
    const t_cold_1 = profiler.nowNs();
    const cold_ms = @as(f64, @floatFromInt(t_cold_1 - t_cold_0)) / 1_000_000.0;

    // Warm first frame
    ctx.force_full_redraw = true;
    ctx.canvas = surface.canvas().ptr;
    _ = hot.tick(&ctx);
    ctx.canvas = null;
    ctx.clearFrameInput();

    // 2. State-preserving hot-reload (10 iterations)
    const reload_iters: usize = 10;
    const t_rel_0 = profiler.nowNs();
    for (0..reload_iters) |_| {
        try hot.loadFromBytes(app_bytes, &ctx);
    }
    const t_rel_1 = profiler.nowNs();
    const reload_ms = @as(f64, @floatFromInt(t_rel_1 - t_rel_0)) / @as(f64, reload_iters) / 1_000_000.0;

    // Settle initial transition frame
    ctx.force_full_redraw = true;
    ctx.canvas = surface.canvas().ptr;
    _ = hot.tick(&ctx);
    ctx.canvas = null;
    ctx.clearFrameInput();

    // 3. Idle two-phase frames (200 iterations)
    const idle_iters: usize = 200;
    const idle_ns = try alloc.alloc(u64, idle_iters);
    defer alloc.free(idle_ns);
    for (0..idle_iters) |i| {
        const t0 = profiler.nowNs();
        ctx.canvas = surface.canvas().ptr;
        _ = hot.tick(&ctx);
        ctx.canvas = null;
        ctx.clearFrameInput();
        idle_ns[i] = profiler.nowNs() - t0;
    }
    std.mem.sort(u64, idle_ns, {}, std.sort.asc(u64));
    const idle_p50_us = @as(f64, @floatFromInt(idle_ns[idle_iters / 2])) / 1000.0;
    const idle_p95_us = @as(f64, @floatFromInt(idle_ns[(idle_iters * 95) / 100])) / 1000.0;

    // 4. Active paint + Skia command replay (50 iterations)
    const paint_iters: usize = 50;
    const paint_ns = try alloc.alloc(u64, paint_iters);
    defer alloc.free(paint_ns);
    for (0..paint_iters) |i| {
        ctx.force_full_redraw = true;
        ctx.canvas = surface.canvas().ptr;
        const t0 = profiler.nowNs();
        _ = hot.tick(&ctx);
        paint_ns[i] = profiler.nowNs() - t0;
        ctx.canvas = null;
        ctx.clearFrameInput();
    }
    std.mem.sort(u64, paint_ns, {}, std.sort.asc(u64));
    const paint_p50_us = @as(f64, @floatFromInt(paint_ns[paint_iters / 2])) / 1000.0;
    const paint_p95_us = @as(f64, @floatFromInt(paint_ns[(paint_iters * 95) / 100])) / 1000.0;

    // 5. Portable .wasm plugin load latency (20 iterations)
    const plug_iters: usize = 20;
    const t_plug_0 = profiler.nowNs();
    for (0..plug_iters) |_| {
        const pinst = try wasm_plugin_host.WasmPluginInstance.init(alloc, plugin_bytes, ".");
        pinst.deinit();
    }
    const t_plug_1 = profiler.nowNs();
    const plug_ms = @as(f64, @floatFromInt(t_plug_1 - t_plug_0)) / @as(f64, plug_iters) / 1_000_000.0;

    var out: [768]u8 = undefined;
    const report = try std.fmt.bufPrint(
        &out,
        \\=== Lightning WebAssembly Benchmark ===
        \\  Guest binary size               : {d} KB
        \\  Cold load (lightning_guest)     : {d:.2} ms
        \\  Hot-reload (state-preserving)   : {d:.2} ms (avg/{d})
        \\  Idle Pass.input (P50 / P95)     : {d:.1} us / {d:.1} us
        \\  Full paint + Skia replay P50/95 : {d:.1} us ({d:.2} ms) / {d:.1} us ({d:.2} ms)
        \\  .wasm plugin load (doc_metrics) : {d:.2} ms (avg/{d})
        \\
    ,
        .{
            app_bytes.len / 1024,
            cold_ms,
            reload_ms,
            reload_iters,
            idle_p50_us,
            idle_p95_us,
            paint_p50_us,
            paint_p50_us / 1000.0,
            paint_p95_us,
            paint_p95_us / 1000.0,
            plug_ms,
            plug_iters,
        },
    );
    _ = fs_util.writeAllRaw(1, report);
}
