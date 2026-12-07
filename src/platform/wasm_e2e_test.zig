//! End-to-End Integration Tests for Lightning WebAssembly Runtime (`src/platform/wasm_e2e_test.zig`).
//!
//! Run via `zig build test-wasm`. Exercises real compiled `.wasm` artifacts:
//!   1. `zig-out/wasm/lightning_guest.wasm` cold load + Skia offscreen raster render
//!   2. `Cmd+P` input injection + zero-relaunch state-preserving hot-reload
//!   3. `zig-out/wasm-plugins/doc_metrics.wasm` sandboxed plugin loading & manifest check
//!   4. Loopback TCP `WasmSyncServer` live push (`"ZWPL"` plugin + `"ZWHM"` app)

const std = @import("std");
const builtin = @import("builtin");
const skia = @import("skia");
const platform = @import("platform");

const app_api = platform.app_api;
const bundle = platform.bundle;
const state_store = platform.state_store;
const hot_wasm = platform.hot_wasm;
const wasm_sync = platform.wasm_sync;
const wasm_plugin_host = platform.wasm_plugin_host;
const wp = platform.wasm_protocol;

fn readArtifactAlloc(allocator: std.mem.Allocator, rel_path: [*:0]const u8) ![]u8 {
    return bundle.readFileAllocZ(allocator, rel_path);
}

fn surfaceHasNonUniformPixels(surface: skia.Surface, w: i32, h: i32) !bool {
    const first = try surface.peekPixelColor(8, 8);
    var y: i32 = 16;
    while (y < h) : (y += 48) {
        var x: i32 = 16;
        while (x < w) : (x += 64) {
            const c = try surface.peekPixelColor(x, y);
            if (c != first and (c >> 24) > 0) return true;
        }
    }
    return false;
}

test "wasm-e2e: full-app lightning_guest.wasm boots, renders Skia UI, handles Cmd+P, and preserves StateStore across reload" {
    const alloc = std.testing.allocator;
    const wasm_bytes = try readArtifactAlloc(alloc, "zig-out/wasm/lightning_guest.wasm");
    defer alloc.free(wasm_bytes);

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
        .force_full_redraw = true,
        .start_empty_workspace = true,
    };
    ctx.bindHostStores(&store, &snap);

    var hot = hot_wasm.HotWasm.init(alloc, ".");
    defer hot.deinit();

    // 1. Cold load + initial frame render
    try hot.loadFromBytes(wasm_bytes, &ctx);
    try std.testing.expect(hot.hasGuest());
    try std.testing.expectEqual(@as(u32, 0), hot.generation);

    ctx.canvas = surface.canvas().ptr;
    const painted_1 = hot.tick(&ctx);
    ctx.canvas = null;
    ctx.clearFrameInput();

    try std.testing.expect(painted_1);
    try std.testing.expect(ctx.frame_count >= 1);
    try std.testing.expect(ctx.text_cache_misses > 0);
    try std.testing.expect(try surfaceHasNonUniformPixels(surface, width, height));

    // 2. Inject Cmd+P + tick frame before reload
    ctx.pushKeyEvent(.{ .key = .key_p, .cmd = true });
    ctx.canvas = surface.canvas().ptr;
    _ = hot.tick(&ctx);
    ctx.canvas = null;
    ctx.clearFrameInput();

    _ = try hot.vm.?.callExport("wasm_guest_before_reload", &.{});
    const pre_state_len: u32 = @bitCast(try (try hot.vm.?.callExport("wasm_guest_export_state_len", &.{})).?.asI32());
    const pre_snap_len: u32 = @bitCast(try (try hot.vm.?.callExport("wasm_guest_export_snapshot_len", &.{})).?.asI32());
    try std.testing.expect(pre_state_len > 0);
    try std.testing.expect(pre_snap_len > 0);

    // 3. Hot-reload the live guest module and verify generation + StateStore/Snapshot preservation
    try hot.loadFromBytes(wasm_bytes, &ctx);
    try std.testing.expectEqual(@as(u32, 1), hot.generation);
    try std.testing.expectEqual(@as(u32, 1), ctx.reload_count);

    ctx.canvas = surface.canvas().ptr;
    const painted_after = hot.tick(&ctx);
    ctx.canvas = null;
    ctx.clearFrameInput();

    try std.testing.expect(painted_after);
    _ = try hot.vm.?.callExport("wasm_guest_before_reload", &.{});
    const post_state_len: u32 = @bitCast(try (try hot.vm.?.callExport("wasm_guest_export_state_len", &.{})).?.asI32());
    const post_snap_len: u32 = @bitCast(try (try hot.vm.?.callExport("wasm_guest_export_snapshot_len", &.{})).?.asI32());
    try std.testing.expect(post_state_len >= pre_state_len);
    try std.testing.expect(post_snap_len > 0);
}

test "wasm-e2e: doc_metrics.wasm plugin loads inside WasmPluginInstance and exports manifest" {
    const alloc = std.testing.allocator;
    const plugin_bytes = try readArtifactAlloc(alloc, "zig-out/wasm-plugins/doc_metrics.wasm");
    defer alloc.free(plugin_bytes);

    const inst = try wasm_plugin_host.WasmPluginInstance.init(alloc, plugin_bytes, ".");
    defer inst.deinit();

    const desc = inst.descriptorTemplate();
    try std.testing.expect(desc.manifest.id.toZig().len > 0);
    try std.testing.expect(desc.manifest.display_name.toZig().len > 0);
}

test "wasm-e2e: WasmSyncServer receives ZWPL plugin and ZWHM app over loopback TCP" {
    const alloc = std.testing.allocator;
    const wasm_bytes = try readArtifactAlloc(alloc, "zig-out/wasm/lightning_guest.wasm");
    defer alloc.free(wasm_bytes);
    const plugin_bytes = try readArtifactAlloc(alloc, "zig-out/wasm-plugins/doc_metrics.wasm");
    defer alloc.free(plugin_bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(tmp_root);

    const app_dest = try std.fmt.allocPrint(alloc, "{s}/synced_guest.wasm", .{tmp_root});
    defer alloc.free(app_dest);
    const plug_dir = try std.fmt.allocPrint(alloc, "{s}/plugins", .{tmp_root});
    defer alloc.free(plug_dir);

    var srv = wasm_sync.WasmSyncServer.init(alloc, 0, app_dest, plug_dir);
    defer srv.deinit();
    const port = srv.ephemeralBoundPort();
    try std.testing.expect(port > 0);

    var store = state_store.StateStore.init(alloc);
    defer store.deinit();
    var snap = state_store.SnapshotBuffer.init(alloc);
    defer snap.deinit();
    var ctx = app_api.PlatformContext{
        .width = 960,
        .height = 640,
        .dpi_scale = 1.0,
        .start_empty_workspace = true,
    };
    ctx.bindHostStores(&store, &snap);

    var hot = hot_wasm.HotWasm.init(alloc, ".");
    defer hot.deinit();

    const sock = struct {
        const sockaddr_in = extern struct {
            sin_len: u8 = @sizeOf(sockaddr_in),
            sin_family: u8 = 2,
            sin_port: u16 = 0,
            sin_addr: u32 = 0,
            sin_zero: [8]u8 = @splat(0),
        };
        extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
        extern "c" fn connect(sockfd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
        extern "c" fn send(sockfd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;
        extern "c" fn recv(sockfd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
        extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
        extern "c" fn close(fd: c_int) c_int;
        extern "c" fn sched_yield() c_int;

        fn setNonBlocking(fd: c_int) void {
            const flags = fcntl(fd, 3, @as(c_int, 0));
            if (flags >= 0) {
                const o_nonblock: c_int = if (builtin.os.tag == .linux) 0x0800 else 0x0004;
                _ = fcntl(fd, 4, flags | o_nonblock);
            }
        }

        fn pumpSendAndPoll(
            fd: c_int,
            srv_ptr: *wasm_sync.WasmSyncServer,
            hot_inst: *hot_wasm.HotWasm,
            ctx_ptr: *app_api.PlatformContext,
            chunks: []const []const u8,
            want_plugin: bool,
            want_app: bool,
        ) !void {
            var chunk_idx: usize = 0;
            var offset: usize = 0;
            var got_plugin = false;
            var got_app = false;

            for (0..200_000) |_| {
                while (chunk_idx < chunks.len) {
                    const cur = chunks[chunk_idx];
                    if (offset >= cur.len) {
                        chunk_idx += 1;
                        offset = 0;
                        continue;
                    }
                    const n = send(fd, cur[offset..].ptr, cur.len - offset, 0);
                    if (n > 0) {
                        offset += @intCast(n);
                    } else {
                        break;
                    }
                }

                const res = srv_ptr.poll(hot_inst, ctx_ptr);
                if (res.plugin_updated) got_plugin = true;
                if (res.app_reloaded) got_app = true;

                if (chunk_idx >= chunks.len and (!want_plugin or got_plugin) and (!want_app or got_app)) {
                    return;
                }
                _ = sched_yield();
            }
            return error.Timeout;
        }

        fn recvAll(fd: c_int, buf: []u8) !void {
            var off: usize = 0;
            for (0..50_000) |_| {
                if (off >= buf.len) return;
                const n = recv(fd, buf[off..].ptr, buf.len - off, 0);
                if (n > 0) {
                    off += @intCast(n);
                    continue;
                }
                if (n == 0) return error.ConnectionClosed;
                _ = sched_yield();
            }
            return error.Timeout;
        }
    };

    const cfd = sock.socket(2, 1, 0);
    try std.testing.expect(cfd >= 0);
    defer _ = sock.close(cfd);

    var addr = sock.sockaddr_in{
        .sin_port = std.mem.nativeToBig(u16, port),
        .sin_addr = std.mem.nativeToBig(u32, 0x7F000001),
    };
    try std.testing.expectEqual(@as(c_int, 0), sock.connect(cfd, &addr, @sizeOf(sock.sockaddr_in)));
    sock.setNonBlocking(cfd);

    // 1. Push "ZWPL" plugin packet (interleaved non-blocking send + srv.poll)
    const plug_name = "doc_metrics.wasm";
    var p_hdr: [6]u8 = undefined;
    @memcpy(p_hdr[0..4], &wp.MAGIC_PLUGIN_WASM);
    std.mem.writeInt(u16, p_hdr[4..6], plug_name.len, .little);
    var p_len: [4]u8 = undefined;
    std.mem.writeInt(u32, &p_len, @intCast(plugin_bytes.len), .little);
    try sock.pumpSendAndPoll(
        cfd,
        &srv,
        &hot,
        &ctx,
        &.{ &p_hdr, plug_name, &p_len, plugin_bytes },
        true,
        false,
    );

    var ack1: [5]u8 = undefined;
    try sock.recvAll(cfd, &ack1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 0, 'o', 'k' }, &ack1);

    // Check plugin file written to disk
    const synced_plug_z = try std.fmt.allocPrintSentinel(alloc, "{s}/doc_metrics.wasm", .{plug_dir}, 0);
    defer alloc.free(synced_plug_z);
    try std.testing.expect(platform.fs_util.pathExistsOnDisk(synced_plug_z));

    // 2. Push "ZWHM" full-app packet (interleaved non-blocking send + srv.poll)
    var a_hdr: [8]u8 = undefined;
    @memcpy(a_hdr[0..4], &wp.MAGIC_APP_WASM);
    std.mem.writeInt(u32, a_hdr[4..8], @intCast(wasm_bytes.len), .little);
    try sock.pumpSendAndPoll(
        cfd,
        &srv,
        &hot,
        &ctx,
        &.{ &a_hdr, wasm_bytes },
        false,
        true,
    );
    try std.testing.expect(hot.hasGuest());

    var ack2: [5]u8 = undefined;
    try sock.recvAll(cfd, &ack2);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 0, 'o', 'k' }, &ack2);
}
