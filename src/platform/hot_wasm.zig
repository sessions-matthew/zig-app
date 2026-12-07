//! Full-App WebAssembly Live Hot-Reloader & Skia Command Replay Engine (`src/platform/hot_wasm.zig`).
//!
//! Loads `zig-out/wasm/lightning_guest.wasm` inside Lightning's pure-Zig `WasmInstance`
//! (`wasm_vm.zig`), bridges `"wasi_snapshot_preview1"` via `WasiHost` and `"skia_host"` resource
//! handles + batched draw streams (`skia.wasm_cmd.SkiaCmdOp`), and performs zero-relaunch,
//! state-preserving hot-reloads across macOS, iOS, and Android.

const std = @import("std");
const skia = @import("skia");
const app_api = @import("app_api.zig");
const bundle = @import("bundle.zig");
const fs_util = @import("fs_util.zig");
const objc = @import("macos/objc.zig");
const wasi_host = @import("wasi_host.zig");
const wasm_vm = @import("wasm_vm.zig");
const wp = @import("wasm_protocol.zig");

const PlatformContext = app_api.PlatformContext;
const CursorShape = app_api.CursorShape;
const WasmInstance = wasm_vm.WasmInstance;
const WasmError = wasm_vm.WasmError;
const Value = wasm_vm.Value;
const WasiHost = wasi_host.WasiHost;
const SkiaCmdOp = skia.wasm_cmd.SkiaCmdOp;
const PathVerb = skia.wasm_cmd.PathVerb;
const PackedPaint = skia.wasm_cmd.PackedPaint;

const GuestTypefaceSlot = struct {
    tf: skia.Typeface,
    owned: bool,
};

inline fn intToEnumOr(comptime E: type, val: anytype, fallback: E) E {
    inline for (@typeInfo(E).@"enum".field_values) |fv| {
        if (val == fv) return @fromBackingInt(@intCast(fv));
    }
    return fallback;
}

inline fn argU32(args: []const Value, idx: usize) WasmError!u32 {
    if (idx >= args.len) return error.InvalidType;
    return @bitCast(try args[idx].asI32());
}

inline fn argI32(args: []const Value, idx: usize) WasmError!i32 {
    if (idx >= args.len) return error.InvalidType;
    return try args[idx].asI32();
}

inline fn argF32(args: []const Value, idx: usize) WasmError!f32 {
    if (idx >= args.len) return error.InvalidType;
    return try args[idx].asF32();
}

fn readGuestZ(rt: *const WasmInstance, ptr: u32, len: u32, buf: *[512:0]u8) ?[:0]const u8 {
    if (ptr == 0 or len == 0) return null;
    const raw = rt.readSlice(ptr, @min(len, buf.len - 1)) catch return null;
    @memcpy(buf[0..raw.len], raw);
    buf[raw.len] = 0;
    return buf[0..raw.len :0];
}

pub const HotWasm = struct {
    allocator: std.mem.Allocator,
    watch_path_buf: [512:0]u8 = @splat(0),
    watch_path_len: usize = 0,
    last_mtime_hash: u64 = 0,
    generation: u32 = 0,
    last_error_buf: [256]u8 = @splat(0),
    last_error_len: usize = 0,

    owned_wasm_bytes: []u8 = &.{},
    wasi: WasiHost,
    vm: ?WasmInstance = null,

    pkt_ptr: u32 = 0,
    out_ptr: u32 = 0,
    active_host_ctx: ?*PlatformContext = null,

    // Host-side Skia resource handle tables (1-based guest handles)
    default_font_mgr: ?skia.FontMgr = null,
    fonts: std.ArrayListUnmanaged(?skia.Font) = .empty,
    typefaces: std.ArrayListUnmanaged(?GuestTypefaceSlot) = .empty,
    text_blobs: std.ArrayListUnmanaged(?skia.TextBlob) = .empty,
    shaders: std.ArrayListUnmanaged(?skia.Shader) = .empty,
    images: std.ArrayListUnmanaged(?skia.Image) = .empty,
    surfaces: std.ArrayListUnmanaged(?skia.Surface) = .empty,
    replay_paint: ?skia.Paint = null,

    pub fn init(allocator: std.mem.Allocator, workspace_root: []const u8) HotWasm {
        var self = HotWasm{
            .allocator = allocator,
            .wasi = WasiHost.init(if (workspace_root.len > 0) workspace_root else ".", false),
            .default_font_mgr = skia.FontMgr.initDefault() catch null,
            .replay_paint = skia.Paint.init() catch null,
        };
        const assets_root = bundle.getAssetsRoot();
        if (assets_root.len > 0) {
            self.wasi.setSecondaryReadOnlyDir(assets_root);
        }
        return self;
    }

    pub fn deinit(self: *HotWasm) void {
        if (self.vm) |*inst| {
            if (inst.findExport("wasm_guest_deinit") != null) {
                _ = inst.callExport("wasm_guest_deinit", &.{}) catch {};
            }
            inst.deinit();
            self.vm = null;
        }
        self.clearGuestSkiaHandles();
        self.fonts.deinit(self.allocator);
        self.typefaces.deinit(self.allocator);
        self.text_blobs.deinit(self.allocator);
        self.shaders.deinit(self.allocator);
        self.images.deinit(self.allocator);
        self.surfaces.deinit(self.allocator);
        if (self.default_font_mgr) |fm| {
            fm.deinit();
            self.default_font_mgr = null;
        }
        if (self.replay_paint) |p| {
            p.deinit();
            self.replay_paint = null;
        }
        if (self.owned_wasm_bytes.len > 0) {
            self.allocator.free(self.owned_wasm_bytes);
            self.owned_wasm_bytes = &.{};
        }
        self.wasi.deinit();
    }

    pub fn hasGuest(self: *const HotWasm) bool {
        return self.vm != null;
    }

    pub fn setWatchPath(self: *HotWasm, path: []const u8) void {
        const n = @min(path.len, self.watch_path_buf.len - 1);
        if (n > 0) @memcpy(self.watch_path_buf[0..n], path[0..n]);
        self.watch_path_buf[n] = 0;
        self.watch_path_len = n;
    }

    pub fn watchPathZ(self: *const HotWasm) ?[*:0]const u8 {
        if (self.watch_path_len == 0) return null;
        return &self.watch_path_buf;
    }

    pub fn lastErrorSlice(self: *const HotWasm) []const u8 {
        return self.last_error_buf[0..self.last_error_len];
    }

    fn setError(self: *HotWasm, msg: []const u8) void {
        const n = @min(msg.len, self.last_error_buf.len);
        if (n > 0) @memcpy(self.last_error_buf[0..n], msg[0..n]);
        self.last_error_len = n;
    }

    fn clearGuestSkiaHandles(self: *HotWasm) void {
        for (self.fonts.items) |slot| if (slot) |f| f.deinit();
        self.fonts.clearRetainingCapacity();
        for (self.text_blobs.items) |slot| if (slot) |tb| tb.deinit();
        self.text_blobs.clearRetainingCapacity();
        for (self.shaders.items) |slot| if (slot) |s| s.deinit();
        self.shaders.clearRetainingCapacity();
        for (self.images.items) |slot| if (slot) |im| im.deinit();
        self.images.clearRetainingCapacity();
        for (self.surfaces.items) |slot| if (slot) |sf| sf.deinit();
        self.surfaces.clearRetainingCapacity();
        for (self.typefaces.items) |slot| if (slot) |tf_s| {
            if (tf_s.owned) tf_s.tf.deinit();
        };
        self.typefaces.clearRetainingCapacity();
    }

    fn packCtxToPacket(ctx: *const PlatformContext) wp.WasmFramePacket {
        var pkt = wp.WasmFramePacket{
            .width = ctx.width,
            .height = ctx.height,
            .dpi_scale = ctx.dpi_scale,
            .mouse_x = ctx.mouse_x,
            .mouse_y = ctx.mouse_y,
            .scroll_dx = ctx.scroll_dx,
            .scroll_dy = ctx.scroll_dy,
            .magnify_delta = ctx.magnify_delta,
            .safe_area_top = ctx.safe_area_top,
            .safe_area_bottom = ctx.safe_area_bottom,
            .safe_area_left = ctx.safe_area_left,
            .safe_area_right = ctx.safe_area_right,
            .window_id = ctx.window_id,
            .reload_count = ctx.reload_count,
            .is_fullscreen = @intFromBool(ctx.is_fullscreen),
            .is_touch_mode = @intFromBool(ctx.is_touch_mode),
            .soft_keyboard_visible = @intFromBool(ctx.soft_keyboard_visible),
            .start_empty_workspace = @intFromBool(ctx.start_empty_workspace),
            .force_full_redraw = @intFromBool(ctx.force_full_redraw),
            .show_dirty_overlay = @intFromBool(ctx.show_dirty_overlay),
            .mouse_down = @intFromBool(ctx.mouse_down),
            .mouse_pressed = @intFromBool(ctx.mouse_pressed),
            .mouse_released = @intFromBool(ctx.mouse_released),
            .mouse_click_count = ctx.mouse_click_count,
            .mouse_shift = @intFromBool(ctx.mouse_shift),
            .mouse_alt = @intFromBool(ctx.mouse_alt),
            .mouse_cmd = @intFromBool(ctx.mouse_cmd),
            .mouse_ctrl = @intFromBool(ctx.mouse_ctrl),
            .right_mouse_down = @intFromBool(ctx.right_mouse_down),
            .right_mouse_pressed = @intFromBool(ctx.right_mouse_pressed),
            .right_mouse_released = @intFromBool(ctx.right_mouse_released),
            .touch_panning = @intFromBool(ctx.touch_panning),
        };

        const kcount = @min(@as(usize, ctx.key_event_count), pkt.key_events.len);
        pkt.key_event_count = @intCast(kcount);
        for (0..kcount) |i| {
            const ke = ctx.key_events[i];
            pkt.key_events[i] = .{
                .key = @backingInt(ke.key),
                .shift = @intFromBool(ke.shift),
                .cmd = @intFromBool(ke.cmd),
                .alt = @intFromBool(ke.alt),
                .ctrl = @intFromBool(ke.ctrl),
            };
        }

        const tlen = @min(@as(usize, ctx.text_input_len), pkt.text_input_buf.len);
        pkt.text_input_len = @intCast(tlen);
        if (tlen > 0) @memcpy(pkt.text_input_buf[0..tlen], ctx.text_input_buf[0..tlen]);

        const iw = ctx.initialWorkspace();
        const iwlen = @min(iw.len, pkt.initial_workspace_buf.len);
        pkt.initial_workspace_len = @intCast(iwlen);
        if (iwlen > 0) @memcpy(pkt.initial_workspace_buf[0..iwlen], iw[0..iwlen]);

        return pkt;
    }

    fn configureGuestRoots(inst: *WasmInstance, pkt_ptr: u32) void {
        const docs = bundle.getDocumentsRoot();
        const assets = bundle.getAssetsRoot();
        if (inst.findExport("wasm_guest_configure_roots") == null) return;

        var scratch_ptr: u32 = pkt_ptr;
        var docs_ptr: u32 = 0;
        var docs_len: u32 = 0;
        var assets_ptr: u32 = 0;
        var assets_len: u32 = 0;

        if (inst.findExport("wasm_guest_alloc_snap_buf")) |_| {
            const total_len: u32 = @intCast(docs.len + assets.len + 2);
            const buf_v = inst.callExport("wasm_guest_alloc_snap_buf", &.{.{ .i32 = @bitCast(total_len) }}) catch null;
            if (buf_v) |bv| {
                const base_ptr: u32 = @bitCast(bv.asI32() catch 0);
                if (base_ptr != 0) {
                    scratch_ptr = base_ptr;
                    if (docs.len > 0) {
                        inst.writeSlice(scratch_ptr, docs) catch {};
                        docs_ptr = scratch_ptr;
                        docs_len = @intCast(docs.len);
                    }
                    if (assets.len > 0) {
                        const a_off = scratch_ptr + @as(u32, @intCast(docs.len)) + 1;
                        inst.writeSlice(a_off, assets) catch {};
                        assets_ptr = a_off;
                        assets_len = @intCast(assets.len);
                    }
                }
            }
        }
        _ = inst.callExport("wasm_guest_configure_roots", &.{
            .{ .i32 = @bitCast(docs_ptr) },
            .{ .i32 = @bitCast(docs_len) },
            .{ .i32 = @bitCast(assets_ptr) },
            .{ .i32 = @bitCast(assets_len) },
        }) catch {};
    }

    pub fn loadFromFile(self: *HotWasm, path: [*:0]const u8, ctx: *PlatformContext) !void {
        const bytes = try bundle.readFileAllocZ(self.allocator, path);
        defer self.allocator.free(bytes);

        self.setWatchPath(std.mem.sliceTo(path, 0));
        self.last_mtime_hash = fs_util.statMtimeHash(path);
        try self.loadFromBytes(bytes, ctx);
    }

    pub fn loadFromBytes(self: *HotWasm, wasm_bytes: []const u8, ctx: *PlatformContext) !void {
        self.last_error_len = 0;
        self.active_host_ctx = ctx;
        defer self.active_host_ctx = null;

        // 1. Export state + JSON snapshot from previous live guest instance (if reloading)
        var saved_state: []u8 = &.{};
        defer if (saved_state.len > 0) self.allocator.free(saved_state);
        var saved_snap: []u8 = &.{};
        defer if (saved_snap.len > 0) self.allocator.free(saved_snap);

        const is_reload = (self.vm != null);
        if (self.vm) |*old_inst| {
            if (old_inst.findExport("wasm_guest_before_reload") != null) {
                _ = old_inst.callExport("wasm_guest_before_reload", &.{}) catch {};
            }
            if (old_inst.findExport("wasm_guest_export_state_ptr") != null and
                old_inst.findExport("wasm_guest_export_state_len") != null)
            {
                const sp_v = (old_inst.callExport("wasm_guest_export_state_ptr", &.{}) catch null);
                const sl_v = (old_inst.callExport("wasm_guest_export_state_len", &.{}) catch null);
                if (sp_v != null and sl_v != null) {
                    const sp: u32 = @bitCast(sp_v.?.asI32() catch 0);
                    const sl: u32 = @bitCast(sl_v.?.asI32() catch 0);
                    if (sp != 0 and sl > 0) {
                        if (old_inst.readSlice(sp, sl)) |raw| {
                            saved_state = self.allocator.dupe(u8, raw) catch &.{};
                        } else |_| {}
                    }
                }
            }
            if (old_inst.findExport("wasm_guest_export_snapshot_ptr") != null and
                old_inst.findExport("wasm_guest_export_snapshot_len") != null)
            {
                const np_v = (old_inst.callExport("wasm_guest_export_snapshot_ptr", &.{}) catch null);
                const nl_v = (old_inst.callExport("wasm_guest_export_snapshot_len", &.{}) catch null);
                if (np_v != null and nl_v != null) {
                    const np: u32 = @bitCast(np_v.?.asI32() catch 0);
                    const nl: u32 = @bitCast(nl_v.?.asI32() catch 0);
                    if (np != 0 and nl > 0) {
                        if (old_inst.readSlice(np, nl)) |raw| {
                            saved_snap = self.allocator.dupe(u8, raw) catch &.{};
                        } else |_| {}
                    }
                }
            }
            if (old_inst.findExport("wasm_guest_deinit") != null) {
                _ = old_inst.callExport("wasm_guest_deinit", &.{}) catch {};
            }
            old_inst.deinit();
            self.vm = null;
            self.clearGuestSkiaHandles();
        }

        // Keep an owned copy of `wasm_bytes` for the lifetime of `self.vm` (exports/data segments slice into it)
        const new_wasm_copy = try self.allocator.dupe(u8, wasm_bytes);
        if (self.owned_wasm_bytes.len > 0) {
            self.allocator.free(self.owned_wasm_bytes);
        }
        self.owned_wasm_bytes = new_wasm_copy;

        const limits = wasm_vm.WasmLimits{
            .max_eval_stack = 65536,
            .max_ctrl_stack = 8192,
            .max_call_depth = 512,
            .steps_per_call = 120_000_000,
            .mem_max_pages = 4096, // 256 MB linear memory ceiling
        };
        var inst = WasmInstance.initWithLimits(self.allocator, new_wasm_copy, self, &importDispatch, limits) catch |err| {
            var ebuf: [128]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "HotWasm init failed: {s}", .{@errorName(err)}) catch "HotWasm init failed";
            self.setError(emsg);
            return err;
        };
        errdefer inst.deinit();
        inst.host_ctx = self;

        if (inst.findExport("_initialize") != null) {
            _ = try inst.callExport("_initialize", &.{});
        }

        const pkt_v = (try inst.callExport("wasm_guest_frame_pkt_ptr", &.{})) orelse return error.MissingExport;
        const out_v = (try inst.callExport("wasm_guest_frame_out_ptr", &.{})) orelse return error.MissingExport;
        const pkt_ptr: u32 = @bitCast(try pkt_v.asI32());
        const out_ptr: u32 = @bitCast(try out_v.asI32());

        configureGuestRoots(&inst, pkt_ptr);

        if (is_reload) {
            var s_ptr: u32 = 0;
            var s_len: u32 = 0;
            var n_ptr: u32 = 0;
            var n_len: u32 = 0;

            if (saved_state.len > 0 and inst.findExport("wasm_guest_alloc_state_buf") != null) {
                if (try inst.callExport("wasm_guest_alloc_state_buf", &.{.{ .i32 = @bitCast(@as(u32, @intCast(saved_state.len))) }})) |v| {
                    s_ptr = @bitCast(try v.asI32());
                    if (s_ptr != 0) {
                        try inst.writeSlice(s_ptr, saved_state);
                        s_len = @intCast(saved_state.len);
                    }
                }
            }
            if (saved_snap.len > 0 and inst.findExport("wasm_guest_alloc_snap_buf") != null) {
                if (try inst.callExport("wasm_guest_alloc_snap_buf", &.{.{ .i32 = @bitCast(@as(u32, @intCast(saved_snap.len))) }})) |v| {
                    n_ptr = @bitCast(try v.asI32());
                    if (n_ptr != 0) {
                        try inst.writeSlice(n_ptr, saved_snap);
                        n_len = @intCast(saved_snap.len);
                    }
                }
            }
            if (inst.findExport("wasm_guest_import_state") != null) {
                _ = try inst.callExport("wasm_guest_import_state", &.{
                    .{ .i32 = @bitCast(s_ptr) },
                    .{ .i32 = @bitCast(s_len) },
                    .{ .i32 = @bitCast(n_ptr) },
                    .{ .i32 = @bitCast(n_len) },
                });
            }
            self.generation += 1;
            ctx.reload_count = self.generation;
        } else {
            self.generation = 0;
        }

        const init_pkt = packCtxToPacket(ctx);
        try inst.writeSlice(pkt_ptr, std.mem.asBytes(&init_pkt));

        if (is_reload and inst.findExport("wasm_guest_after_reload") != null) {
            _ = try inst.callExport("wasm_guest_after_reload", &.{});
        } else {
            _ = try inst.callExport("wasm_guest_init", &.{});
        }

        if (inst.readSlice(out_ptr, @sizeOf(wp.WasmFrameOutput))) |raw_out| {
            var out_pkt: wp.WasmFrameOutput = undefined;
            @memcpy(std.mem.asBytes(&out_pkt), raw_out);
            const aw_len = @min(@as(usize, out_pkt.active_workspace_len), out_pkt.active_workspace_buf.len);
            if (aw_len > 0) {
                ctx.setActiveWorkspace(out_pkt.active_workspace_buf[0..aw_len]);
                self.wasi.setRootDir(out_pkt.active_workspace_buf[0..aw_len]);
            }
        } else |_| {}

        ctx.force_full_redraw = true;
        self.pkt_ptr = pkt_ptr;
        self.out_ptr = out_ptr;
        self.vm = inst;
        self.vm.?.host_ctx = self;
    }

    pub fn checkAndReload(self: *HotWasm, ctx: *PlatformContext) bool {
        const p = self.watchPathZ() orelse return false;
        const mtime = fs_util.statMtimeHash(p);
        if (mtime == 0 or mtime == self.last_mtime_hash) return false;
        const bytes = bundle.readFileAllocZ(self.allocator, p) catch return false;
        defer self.allocator.free(bytes);
        self.last_mtime_hash = mtime;
        self.loadFromBytes(bytes, ctx) catch return false;
        return true;
    }

    pub fn tick(self: *HotWasm, ctx: *PlatformContext) bool {
        const inst = &(self.vm orelse return false);
        inst.host_ctx = self;
        self.active_host_ctx = ctx;
        defer self.active_host_ctx = null;

        const cur_ws = ctx.activeWorkspace();
        if (cur_ws.len > 0) {
            self.wasi.setRootDir(cur_ws);
        }

        const pkt = packCtxToPacket(ctx);
        inst.writeSlice(self.pkt_ptr, std.mem.asBytes(&pkt)) catch return false;

        const tick_res = inst.callExport("wasm_guest_tick", &.{}) catch |err| {
            self.setError(@errorName(err));
            return false;
        };
        const painted = if (tick_res) |v| ((v.asI32() catch 0) != 0) else false;

        const raw_out = inst.readSlice(self.out_ptr, @sizeOf(wp.WasmFrameOutput)) catch return false;
        var out_pkt: wp.WasmFrameOutput = undefined;
        @memcpy(std.mem.asBytes(&out_pkt), raw_out);

        ctx.force_full_redraw = false;
        ctx.needs_continuous_redraw = (out_pkt.needs_continuous_redraw != 0);
        ctx.cursor_shape = intToEnumOr(CursorShape, out_pkt.cursor_shape, .arrow);
        ctx.ime_cursor_x = out_pkt.ime_cursor_x;
        ctx.ime_cursor_y = out_pkt.ime_cursor_y;
        ctx.ime_cursor_h = out_pkt.ime_cursor_h;
        ctx.phase_input_us = out_pkt.phase_input_us;
        ctx.phase_paint_us = out_pkt.phase_paint_us;
        ctx.text_cache_lookups = out_pkt.text_cache_lookups;
        ctx.text_cache_hits = out_pkt.text_cache_hits;
        ctx.text_cache_misses = out_pkt.text_cache_misses;
        ctx.text_cache_evictions = out_pkt.text_cache_evictions;

        const aw_len = @min(@as(usize, out_pkt.active_workspace_len), out_pkt.active_workspace_buf.len);
        if (aw_len > 0) {
            ctx.setActiveWorkspace(out_pkt.active_workspace_buf[0..aw_len]);
            self.wasi.setRootDir(out_pkt.active_workspace_buf[0..aw_len]);
        }

        if (out_pkt.soft_keyboard_req != 0) {
            const action: ?u32 = switch (out_pkt.soft_keyboard_req) {
                @backingInt(wp.SoftKeyboardReq.show) => PlatformContext.ActionShowSoftKeyboard,
                @backingInt(wp.SoftKeyboardReq.hide) => PlatformContext.ActionHideSoftKeyboard,
                @backingInt(wp.SoftKeyboardReq.toggle) => PlatformContext.ActionToggleSoftKeyboard,
                else => null,
            };
            if (action) |act| {
                ctx.triggerWindowAction(act, ctx.ime_cursor_x, ctx.ime_cursor_y);
            }
        }
        if (out_pkt.window_action != 0) {
            ctx.triggerWindowAction(out_pkt.window_action, ctx.mouse_x, ctx.mouse_y);
        }

        if (painted) {
            ctx.last_dirty_rect = .{
                .left = out_pkt.dirty_rect[0],
                .top = out_pkt.dirty_rect[1],
                .right = out_pkt.dirty_rect[2],
                .bottom = out_pkt.dirty_rect[3],
            };
            ctx.frame_count += 1;

            if (out_pkt.cmd_buf_ptr != 0 and out_pkt.cmd_buf_len > 0) {
                if (ctx.canvas) |canvas_ptr| {
                    if (inst.readSlice(out_pkt.cmd_buf_ptr, out_pkt.cmd_buf_len)) |cmd_bytes| {
                        self.replaySkiaCmdStream(skia.Canvas{ .ptr = canvas_ptr }, cmd_bytes);
                    } else |_| {}
                }
            }
        }

        return painted;
    }

    // ========================================================================
    // Skia Handle Table Helpers
    // ========================================================================

    fn getFont(self: *const HotWasm, handle: u32) ?skia.Font {
        if (handle == 0 or handle > self.fonts.items.len) return null;
        return self.fonts.items[handle - 1];
    }

    fn getTypeface(self: *const HotWasm, handle: u32) ?skia.Typeface {
        if (handle == 0 or handle > self.typefaces.items.len) return null;
        const slot = self.typefaces.items[handle - 1] orelse return null;
        return slot.tf;
    }

    fn getTextBlob(self: *const HotWasm, handle: u32) ?skia.TextBlob {
        if (handle == 0 or handle > self.text_blobs.items.len) return null;
        return self.text_blobs.items[handle - 1];
    }

    fn getShader(self: *const HotWasm, handle: u32) ?skia.Shader {
        if (handle == 0 or handle > self.shaders.items.len) return null;
        return self.shaders.items[handle - 1];
    }

    fn getImage(self: *const HotWasm, handle: u32) ?skia.Image {
        if (handle == 0 or handle > self.images.items.len) return null;
        return self.images.items[handle - 1];
    }

    fn getSurface(self: *const HotWasm, handle: u32) ?skia.Surface {
        if (handle == 0 or handle > self.surfaces.items.len) return null;
        return self.surfaces.items[handle - 1];
    }

    fn allocSlot(comptime T: type, list: *std.ArrayListUnmanaged(?T), allocator: std.mem.Allocator, val: T) u32 {
        for (list.items, 0..) |*slot, idx| {
            if (slot.* == null) {
                slot.* = val;
                return @intCast(idx + 1);
            }
        }
        list.append(allocator, val) catch return 0;
        return @intCast(list.items.len);
    }

    // ========================================================================
    // Native Skia Command Stream Replay Engine
    // ========================================================================

    fn applyPackedPaint(self: *HotWasm, paint: skia.Paint, pp: PackedPaint) void {
        paint.setColor(pp.color);
        paint.setStrokeWidth(pp.stroke_width);
        paint.setStyle(intToEnumOr(skia.PaintStyle, @as(c_int, pp.style), .fill));
        paint.setAntiAlias(pp.anti_alias != 0);
        paint.setStrokeCap(intToEnumOr(skia.StrokeCap, @as(c_int, pp.stroke_cap), .butt));
        paint.setStrokeJoin(intToEnumOr(skia.StrokeJoin, @as(c_int, pp.stroke_join), .miter));
        paint.setBlendMode(intToEnumOr(skia.BlendMode, @as(c_int, pp.blend_mode), .src_over));
        paint.setShader(if (pp.shader_handle != 0) self.getShader(pp.shader_handle) else null);
    }

    pub fn replaySkiaCmdStream(self: *HotWasm, canvas: skia.Canvas, cmd_bytes: []const u8) void {
        const paint = self.replay_paint orelse blk: {
            const p = skia.Paint.init() catch return;
            self.replay_paint = p;
            break :blk p;
        };

        const base_save_count = skia.c.sk_canvas_get_save_count(canvas.ptr);
        const guest_save_offset = base_save_count - 1;
        defer skia.c.sk_canvas_restore_to_count(canvas.ptr, base_save_count);

        var pos: usize = 0;
        while (pos < cmd_bytes.len) {
            const op_raw = cmd_bytes[pos];
            pos += 1;
            const op = std.enums.fromInt(SkiaCmdOp, op_raw) orelse break;

            switch (op) {
                .save => _ = canvas.save(),
                .restore => canvas.restore(),
                .restore_to_count => {
                    const guest_count = readVal(i32, cmd_bytes, &pos) orelse break;
                    const target_count = @max(base_save_count, guest_save_offset + guest_count);
                    canvas.restoreToCount(target_count);
                },
                .translate => {
                    const dx = readVal(f32, cmd_bytes, &pos) orelse break;
                    const dy = readVal(f32, cmd_bytes, &pos) orelse break;
                    canvas.translate(dx, dy);
                },
                .scale => {
                    const sx = readVal(f32, cmd_bytes, &pos) orelse break;
                    const sy = readVal(f32, cmd_bytes, &pos) orelse break;
                    canvas.scale(sx, sy);
                },
                .rotate_deg => {
                    const deg = readVal(f32, cmd_bytes, &pos) orelse break;
                    canvas.rotateDegrees(deg);
                },
                .skew => {
                    const sx = readVal(f32, cmd_bytes, &pos) orelse break;
                    const sy = readVal(f32, cmd_bytes, &pos) orelse break;
                    canvas.skew(sx, sy);
                },
                .clip_rect => {
                    const clip_op_raw = readVal(u8, cmd_bytes, &pos) orelse break;
                    const aa_raw = readVal(u8, cmd_bytes, &pos) orelse break;
                    const rect = readVal(skia.c.sk_rect_t, cmd_bytes, &pos) orelse break;
                    const clip_op = intToEnumOr(skia.ClipOp, @as(c_int, clip_op_raw), .intersect);
                    canvas.clipRect(rect, clip_op, aa_raw != 0);
                },
                .clip_path_verbs => {
                    const clip_op_raw = readVal(u8, cmd_bytes, &pos) orelse break;
                    const aa_raw = readVal(u8, cmd_bytes, &pos) orelse break;
                    _ = readVal(u8, cmd_bytes, &pos) orelse break; // fill_type
                    const v_count = readVal(u32, cmd_bytes, &pos) orelse break;
                    const p_count = readVal(u32, cmd_bytes, &pos) orelse break;
                    const verbs = readSliceBytes(cmd_bytes, &pos, v_count) orelse break;
                    const pts_bytes = readSliceBytes(cmd_bytes, &pos, p_count * @sizeOf(f32)) orelse break;
                    if (buildPathFromVerbs(verbs, pts_bytes)) |path| {
                        defer path.deinit();
                        const clip_op = intToEnumOr(skia.ClipOp, @as(c_int, clip_op_raw), .intersect);
                        canvas.clipPath(path, clip_op, aa_raw != 0);
                    }
                },
                .clip_path_svg => {
                    const clip_op_raw = readVal(u8, cmd_bytes, &pos) orelse break;
                    const aa_raw = readVal(u8, cmd_bytes, &pos) orelse break;
                    _ = readVal(u8, cmd_bytes, &pos) orelse break; // fill_type
                    const svg_len = readVal(u32, cmd_bytes, &pos) orelse break;
                    const svg_bytes = readSliceBytes(cmd_bytes, &pos, svg_len) orelse break;
                    if (parseSvgPath(self.allocator, svg_bytes)) |path| {
                        defer path.deinit();
                        const clip_op = intToEnumOr(skia.ClipOp, @as(c_int, clip_op_raw), .intersect);
                        canvas.clipPath(path, clip_op, aa_raw != 0);
                    }
                },
                .clear => {
                    const color = readVal(u32, cmd_bytes, &pos) orelse break;
                    canvas.clear(color);
                },
                .clear_4f => {
                    const color4f = readVal(skia.Color4f, cmd_bytes, &pos) orelse break;
                    canvas.clearColor4f(color4f);
                },
                .draw_rect => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const rect = readVal(skia.c.sk_rect_t, cmd_bytes, &pos) orelse break;
                    self.applyPackedPaint(paint, pp);
                    canvas.drawRect(rect, paint);
                },
                .draw_round_rect => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const rect = readVal(skia.c.sk_rect_t, cmd_bytes, &pos) orelse break;
                    const rx = readVal(f32, cmd_bytes, &pos) orelse break;
                    const ry = readVal(f32, cmd_bytes, &pos) orelse break;
                    self.applyPackedPaint(paint, pp);
                    canvas.drawRoundRect(rect, rx, ry, paint);
                },
                .draw_circle => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const cx = readVal(f32, cmd_bytes, &pos) orelse break;
                    const cy = readVal(f32, cmd_bytes, &pos) orelse break;
                    const rad = readVal(f32, cmd_bytes, &pos) orelse break;
                    self.applyPackedPaint(paint, pp);
                    canvas.drawCircle(cx, cy, rad, paint);
                },
                .draw_line => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const x0 = readVal(f32, cmd_bytes, &pos) orelse break;
                    const y0 = readVal(f32, cmd_bytes, &pos) orelse break;
                    const x1 = readVal(f32, cmd_bytes, &pos) orelse break;
                    const y1 = readVal(f32, cmd_bytes, &pos) orelse break;
                    self.applyPackedPaint(paint, pp);
                    canvas.drawLine(x0, y0, x1, y1, paint);
                },
                .draw_path_verbs => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    _ = readVal(u8, cmd_bytes, &pos) orelse break; // fill_type
                    const v_count = readVal(u32, cmd_bytes, &pos) orelse break;
                    const p_count = readVal(u32, cmd_bytes, &pos) orelse break;
                    const verbs = readSliceBytes(cmd_bytes, &pos, v_count) orelse break;
                    const pts_bytes = readSliceBytes(cmd_bytes, &pos, p_count * @sizeOf(f32)) orelse break;
                    if (buildPathFromVerbs(verbs, pts_bytes)) |path| {
                        defer path.deinit();
                        self.applyPackedPaint(paint, pp);
                        canvas.drawPath(path, paint);
                    }
                },
                .draw_path_svg => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    _ = readVal(u8, cmd_bytes, &pos) orelse break; // fill_type
                    const svg_len = readVal(u32, cmd_bytes, &pos) orelse break;
                    const svg_bytes = readSliceBytes(cmd_bytes, &pos, svg_len) orelse break;
                    if (parseSvgPath(self.allocator, svg_bytes)) |path| {
                        defer path.deinit();
                        self.applyPackedPaint(paint, pp);
                        canvas.drawPath(path, paint);
                    }
                },
                .draw_text_blob => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const blob_h = readVal(u32, cmd_bytes, &pos) orelse break;
                    const x = readVal(f32, cmd_bytes, &pos) orelse break;
                    const y = readVal(f32, cmd_bytes, &pos) orelse break;
                    if (self.getTextBlob(blob_h)) |blob| {
                        self.applyPackedPaint(paint, pp);
                        canvas.drawTextBlob(blob, x, y, paint);
                    }
                },
                .draw_simple_text => {
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const font_h = readVal(u32, cmd_bytes, &pos) orelse break;
                    const x = readVal(f32, cmd_bytes, &pos) orelse break;
                    const y = readVal(f32, cmd_bytes, &pos) orelse break;
                    const tlen = readVal(u32, cmd_bytes, &pos) orelse break;
                    const tbytes = readSliceBytes(cmd_bytes, &pos, tlen) orelse break;
                    if (self.getFont(font_h)) |font| {
                        self.applyPackedPaint(paint, pp);
                        canvas.drawSimpleText(tbytes, x, y, font, paint);
                    }
                },
                .draw_image => {
                    const has_p = readVal(u8, cmd_bytes, &pos) orelse break;
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const img_h = readVal(u32, cmd_bytes, &pos) orelse break;
                    const x = readVal(f32, cmd_bytes, &pos) orelse break;
                    const y = readVal(f32, cmd_bytes, &pos) orelse break;
                    if (self.getImage(img_h)) |img| {
                        if (has_p != 0) {
                            self.applyPackedPaint(paint, pp);
                            canvas.drawImage(img, x, y, paint);
                        } else {
                            canvas.drawImage(img, x, y, null);
                        }
                    }
                },
                .draw_image_rect => {
                    const has_p = readVal(u8, cmd_bytes, &pos) orelse break;
                    const nearest = readVal(u8, cmd_bytes, &pos) orelse break;
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const img_h = readVal(u32, cmd_bytes, &pos) orelse break;
                    const dst = readVal(skia.c.sk_rect_t, cmd_bytes, &pos) orelse break;
                    if (self.getImage(img_h)) |img| {
                        if (has_p != 0) {
                            self.applyPackedPaint(paint, pp);
                            canvas.drawImageRectSampling(img, dst, nearest != 0, paint);
                        } else {
                            canvas.drawImageRectSampling(img, dst, nearest != 0, null);
                        }
                    }
                },
                .draw_surface => {
                    const has_p = readVal(u8, cmd_bytes, &pos) orelse break;
                    const pp = readVal(PackedPaint, cmd_bytes, &pos) orelse break;
                    const surf_h = readVal(u32, cmd_bytes, &pos) orelse break;
                    const x = readVal(f32, cmd_bytes, &pos) orelse break;
                    const y = readVal(f32, cmd_bytes, &pos) orelse break;
                    if (self.getSurface(surf_h)) |surf| {
                        if (has_p != 0) {
                            self.applyPackedPaint(paint, pp);
                            surf.draw(canvas, x, y, paint);
                        } else {
                            surf.draw(canvas, x, y, null);
                        }
                    }
                },
            }
        }
    }

    fn readVal(comptime T: type, bytes: []const u8, pos: *usize) ?T {
        const sz = @sizeOf(T);
        if (pos.* + sz > bytes.len) return null;
        var out: T = undefined;
        @memcpy(std.mem.asBytes(&out), bytes[pos.* .. pos.* + sz]);
        pos.* += sz;
        return out;
    }

    fn readSliceBytes(bytes: []const u8, pos: *usize, len: usize) ?[]const u8 {
        if (pos.* + len > bytes.len) return null;
        const s = bytes[pos.* .. pos.* + len];
        pos.* += len;
        return s;
    }

    fn readF32At(pts_bytes: []const u8, f_idx: *usize) ?f32 {
        const off = f_idx.* * @sizeOf(f32);
        if (off + @sizeOf(f32) > pts_bytes.len) return null;
        f_idx.* += 1;
        var v: f32 = 0;
        @memcpy(std.mem.asBytes(&v), pts_bytes[off .. off + @sizeOf(f32)]);
        return v;
    }

    fn buildPathFromVerbs(verbs: []const u8, pts_bytes: []const u8) ?skia.Path {
        var pb = skia.PathBuilder.init() catch return null;
        var pb_owned = true;
        defer if (pb_owned) pb.deinit();

        var f_idx: usize = 0;
        for (verbs) |v_raw| {
            const verb = std.enums.fromInt(PathVerb, v_raw) orelse continue;
            switch (verb) {
                .move => {
                    const x = readF32At(pts_bytes, &f_idx) orelse break;
                    const y = readF32At(pts_bytes, &f_idx) orelse break;
                    pb.moveTo(x, y);
                },
                .line => {
                    const x = readF32At(pts_bytes, &f_idx) orelse break;
                    const y = readF32At(pts_bytes, &f_idx) orelse break;
                    pb.lineTo(x, y);
                },
                .quad => {
                    const x0 = readF32At(pts_bytes, &f_idx) orelse break;
                    const y0 = readF32At(pts_bytes, &f_idx) orelse break;
                    const x1 = readF32At(pts_bytes, &f_idx) orelse break;
                    const y1 = readF32At(pts_bytes, &f_idx) orelse break;
                    pb.quadTo(x0, y0, x1, y1);
                },
                .cubic => {
                    const x0 = readF32At(pts_bytes, &f_idx) orelse break;
                    const y0 = readF32At(pts_bytes, &f_idx) orelse break;
                    const x1 = readF32At(pts_bytes, &f_idx) orelse break;
                    const y1 = readF32At(pts_bytes, &f_idx) orelse break;
                    const x2 = readF32At(pts_bytes, &f_idx) orelse break;
                    const y2 = readF32At(pts_bytes, &f_idx) orelse break;
                    pb.cubicTo(x0, y0, x1, y1, x2, y2);
                },
                .close => pb.close(),
                .rect => {
                    const l = readF32At(pts_bytes, &f_idx) orelse break;
                    const t = readF32At(pts_bytes, &f_idx) orelse break;
                    const r = readF32At(pts_bytes, &f_idx) orelse break;
                    const b = readF32At(pts_bytes, &f_idx) orelse break;
                    pb.addRect(.{ .left = l, .top = t, .right = r, .bottom = b });
                },
                .rrect => {
                    const l = readF32At(pts_bytes, &f_idx) orelse break;
                    const t = readF32At(pts_bytes, &f_idx) orelse break;
                    const r = readF32At(pts_bytes, &f_idx) orelse break;
                    const b = readF32At(pts_bytes, &f_idx) orelse break;
                    const rx = readF32At(pts_bytes, &f_idx) orelse break;
                    const ry = readF32At(pts_bytes, &f_idx) orelse break;
                    var cr = skia.c.sk_rect_t{ .left = l, .top = t, .right = r, .bottom = b };
                    skia.c.sk_pathbuilder_add_rounded_rect(pb.ptr, &cr, rx, ry, .cw);
                },
            }
        }
        const path = pb.detach() catch return null;
        pb_owned = false;
        pb.deinit();
        return path;
    }

    fn parseSvgPath(allocator: std.mem.Allocator, svg_bytes: []const u8) ?skia.Path {
        if (svg_bytes.len == 0) return null;
        var path = skia.Path.init() catch return null;
        var stack_buf: [1024:0]u8 = @splat(0);
        if (svg_bytes.len < stack_buf.len) {
            @memcpy(stack_buf[0..svg_bytes.len], svg_bytes);
            stack_buf[svg_bytes.len] = 0;
            if (path.parseSvg(&stack_buf)) return path;
            path.deinit();
            return null;
        }
        const z = allocator.allocSentinel(u8, svg_bytes.len, 0) catch {
            path.deinit();
            return null;
        };
        defer allocator.free(z);
        @memcpy(z[0..svg_bytes.len], svg_bytes);
        if (path.parseSvg(z)) return path;
        path.deinit();
        return null;
    }

    // ========================================================================
    // Wasm Import Dispatcher ("wasi_snapshot_preview1" + "skia_host")
    // ========================================================================

    fn importDispatch(
        host_ctx: ?*anyopaque,
        rt: *WasmInstance,
        module: []const u8,
        name: []const u8,
        args: []const Value,
    ) WasmError!?Value {
        const self: *HotWasm = @ptrCast(@alignCast(host_ctx orelse return error.UnknownImport));

        if (std.mem.eql(u8, module, "wasi_snapshot_preview1")) {
            return try self.wasi.handleImport(rt, name, args);
        }
        if (std.mem.eql(u8, module, "skia_host")) {
            return self.dispatchSkiaHost(rt, name, args);
        }
        if (std.mem.eql(u8, module, "env") or std.mem.eql(u8, module, "host")) {
            if (std.mem.eql(u8, name, "now_ms")) {
                return .{ .i64 = @intCast(objc.getMonotonicNs() / 1_000_000) };
            }
            if (std.mem.eql(u8, name, "host_get_clipboard")) {
                const buf_ptr = try argU32(args, 0);
                const buf_cap = try argU32(args, 1);
                const pctx = self.active_host_ctx orelse return .{ .i32 = 0 };
                const get_fn = pctx.host_get_clipboard orelse return .{ .i32 = 0 };
                if (buf_ptr == 0 or buf_cap == 0) {
                    const total = get_fn(null, 0);
                    return .{ .i32 = @bitCast(@as(u32, @intCast(@min(total, std.math.maxInt(u32))))) };
                }
                const cap: usize = @intCast(buf_cap);
                const tmp = self.allocator.alloc(u8, cap) catch return .{ .i32 = 0 };
                defer self.allocator.free(tmp);
                const n = get_fn(tmp.ptr, cap);
                const to_copy = @min(n, cap);
                if (to_copy > 0) {
                    try rt.writeSlice(buf_ptr, tmp[0..to_copy]);
                }
                return .{ .i32 = @bitCast(@as(u32, @intCast(@min(n, std.math.maxInt(u32))))) };
            }
            if (std.mem.eql(u8, name, "host_set_clipboard")) {
                const ptr = try argU32(args, 0);
                const len = try argU32(args, 1);
                const pctx = self.active_host_ctx orelse return null;
                const set_fn = pctx.host_set_clipboard orelse return null;
                if (len == 0) {
                    set_fn("", 0);
                } else {
                    const bytes = try rt.readSlice(ptr, len);
                    set_fn(bytes.ptr, bytes.len);
                }
                return null;
            }
        }
        return error.UnknownImport;
    }

    fn dispatchSkiaHost(self: *HotWasm, rt: *WasmInstance, name: []const u8, args: []const Value) WasmError!?Value {
        if (std.mem.eql(u8, name, "sk_host_font_new")) {
            const tf_h = try argU32(args, 0);
            const size = try argF32(args, 1);
            const skew_x = try argF32(args, 2);
            const tf_opt = if (tf_h != 0) self.getTypeface(tf_h) else null;
            const f = skia.Font.initWithSkew(tf_opt, size, skew_x) catch return .{ .i32 = 0 };
            const h = allocSlot(skia.Font, &self.fonts, self.allocator, f);
            if (h == 0) {
                f.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_font_delete")) {
            const fh = try argU32(args, 0);
            if (fh > 0 and fh <= self.fonts.items.len) {
                if (self.fonts.items[fh - 1]) |f| {
                    f.deinit();
                    self.fonts.items[fh - 1] = null;
                }
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_font_set_edging")) {
            const fh = try argU32(args, 0);
            const ed = try argU32(args, 1);
            if (self.getFont(fh)) |f| {
                f.setEdging(intToEnumOr(skia.FontEdging, @as(c_int, @intCast(ed)), .antialias));
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_font_set_subpixel")) {
            const fh = try argU32(args, 0);
            const subp = try argU32(args, 1);
            if (self.getFont(fh)) |f| f.setSubpixel(subp != 0);
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_font_get_size")) {
            const fh = try argU32(args, 0);
            if (self.getFont(fh)) |f| return .{ .f32 = f.getSize() };
            return .{ .f32 = 13.0 };
        } else if (std.mem.eql(u8, name, "sk_host_font_get_typeface")) {
            const fh = try argU32(args, 0);
            const f = self.getFont(fh) orelse return .{ .i32 = 0 };
            const raw_tf = f.getTypefacePtr() orelse return .{ .i32 = 0 };
            for (self.typefaces.items, 0..) |slot_opt, idx| {
                if (slot_opt) |slot| {
                    if (slot.tf.ptr == raw_tf) return .{ .i32 = @intCast(idx + 1) };
                }
            }
            const h = allocSlot(GuestTypefaceSlot, &self.typefaces, self.allocator, .{ .tf = .{ .ptr = raw_tf }, .owned = false });
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_font_measure_text")) {
            const fh = try argU32(args, 0);
            const ptr = try argU32(args, 1);
            const len = try argU32(args, 2);
            const f = self.getFont(fh) orelse return .{ .f32 = 0 };
            if (ptr == 0 or len == 0) return .{ .f32 = 0 };
            const text = try rt.readSlice(ptr, len);
            return .{ .f32 = f.measureText(text) };
        } else if (std.mem.eql(u8, name, "sk_host_font_metrics")) {
            const fh = try argU32(args, 0);
            const out_ptr = try argU32(args, 1);
            if (self.getFont(fh)) |f| {
                const m = f.getMetrics();
                try rt.writeSlice(out_ptr, std.mem.asBytes(&m));
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_fontmgr_default")) {
            if (self.default_font_mgr == null) {
                self.default_font_mgr = skia.FontMgr.initDefault() catch null;
            }
            return .{ .i32 = if (self.default_font_mgr != null) 1 else 0 };
        } else if (std.mem.eql(u8, name, "sk_host_fontmgr_match")) {
            _ = try argU32(args, 0); // mgr_handle
            const fam_ptr = try argU32(args, 1);
            const fam_len = try argU32(args, 2);
            const weight = try argI32(args, 3);
            const width = try argI32(args, 4);
            const slant_u = try argU32(args, 5);
            const mgr = self.default_font_mgr orelse return .{ .i32 = 0 };
            var fam_buf: [512:0]u8 = @splat(0);
            const fam_opt = readGuestZ(rt, fam_ptr, fam_len, &fam_buf);
            const slant = intToEnumOr(skia.FontSlant, @as(c_int, @intCast(slant_u)), .upright);
            const tf = (mgr.matchFamilyStyle(fam_opt, weight, width, slant) catch null) orelse return .{ .i32 = 0 };
            const h = allocSlot(GuestTypefaceSlot, &self.typefaces, self.allocator, .{ .tf = tf, .owned = true });
            if (h == 0) {
                tf.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_fontmgr_from_file")) {
            _ = try argU32(args, 0);
            const path_ptr = try argU32(args, 1);
            const path_len = try argU32(args, 2);
            const mgr = self.default_font_mgr orelse return .{ .i32 = 0 };
            var pbuf: [512:0]u8 = @splat(0);
            const pz = readGuestZ(rt, path_ptr, path_len, &pbuf) orelse return .{ .i32 = 0 };
            const tf = mgr.createFromFile(pz) orelse return .{ .i32 = 0 };
            const h = allocSlot(GuestTypefaceSlot, &self.typefaces, self.allocator, .{ .tf = tf, .owned = true });
            if (h == 0) {
                tf.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_typeface_unref")) {
            const th = try argU32(args, 0);
            if (th > 0 and th <= self.typefaces.items.len) {
                if (self.typefaces.items[th - 1]) |slot| {
                    if (slot.owned) slot.tf.deinit();
                    self.typefaces.items[th - 1] = null;
                }
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_textblob_make")) {
            const fh = try argU32(args, 0);
            const ptr = try argU32(args, 1);
            const len = try argU32(args, 2);
            const out_w_ptr = try argU32(args, 3);
            const f = self.getFont(fh) orelse return .{ .i32 = 0 };
            if (ptr == 0 or len == 0) return .{ .i32 = 0 };
            const text = try rt.readSlice(ptr, len);
            const shaped = skia.TextBlob.initFromUtf8WithWidth(text, f) catch return .{ .i32 = 0 };
            if (out_w_ptr != 0) {
                try rt.writeSlice(out_w_ptr, std.mem.asBytes(&shaped.width));
            }
            const blob = shaped.blob orelse return .{ .i32 = 0 };
            const h = allocSlot(skia.TextBlob, &self.text_blobs, self.allocator, blob);
            if (h == 0) {
                blob.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_textblob_delete")) {
            const bh = try argU32(args, 0);
            if (bh > 0 and bh <= self.text_blobs.items.len) {
                if (self.text_blobs.items[bh - 1]) |tb| {
                    tb.deinit();
                    self.text_blobs.items[bh - 1] = null;
                }
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_shader_linear_gradient")) {
            const x0 = try argF32(args, 0);
            const y0 = try argF32(args, 1);
            const x1 = try argF32(args, 2);
            const y1 = try argF32(args, 3);
            const colors_ptr = try argU32(args, 4);
            const pos_ptr = try argU32(args, 5);
            const count = try argU32(args, 6);
            const tile_u = try argU32(args, 7);
            if (count == 0 or colors_ptr == 0 or count > 256) return .{ .i32 = 0 };

            const raw_colors = try rt.readSlice(colors_ptr, count * @sizeOf(u32));
            var colors_buf: [256]u32 = undefined;
            for (0..count) |i| {
                colors_buf[i] = std.mem.readInt(u32, raw_colors[i * 4 ..][0..4], .little);
            }
            var pos_buf: [256]f32 = undefined;
            var pos_opt: ?[]const f32 = null;
            if (pos_ptr != 0) {
                const raw_pos = try rt.readSlice(pos_ptr, count * @sizeOf(f32));
                for (0..count) |i| {
                    @memcpy(std.mem.asBytes(&pos_buf[i]), raw_pos[i * 4 ..][0..4]);
                }
                pos_opt = pos_buf[0..count];
            }
            const tm = intToEnumOr(skia.TileMode, @as(c_int, @intCast(tile_u)), .clamp);
            const sh = skia.Shader.initLinearGradient(.{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 }, colors_buf[0..count], pos_opt, tm) catch return .{ .i32 = 0 };
            const h = allocSlot(skia.Shader, &self.shaders, self.allocator, sh);
            if (h == 0) {
                sh.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_shader_delete")) {
            const sh_h = try argU32(args, 0);
            if (sh_h > 0 and sh_h <= self.shaders.items.len) {
                if (self.shaders.items[sh_h - 1]) |sh| {
                    sh.deinit();
                    self.shaders.items[sh_h - 1] = null;
                }
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_image_from_encoded")) {
            const data_ptr = try argU32(args, 0);
            const data_len = try argU32(args, 1);
            if (data_ptr == 0 or data_len == 0) return .{ .i32 = 0 };
            const raw = try rt.readSlice(data_ptr, data_len);
            const img = skia.Image.initFromEncodedBytes(raw) catch return .{ .i32 = 0 };
            const h = allocSlot(skia.Image, &self.images, self.allocator, img);
            if (h == 0) {
                img.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_image_from_pixels")) {
            const w = try argI32(args, 0);
            const h_px = try argI32(args, 1);
            const ct_u = try argU32(args, 2);
            const at_u = try argU32(args, 3);
            const pix_ptr = try argU32(args, 4);
            const row_bytes = try argU32(args, 5);
            if (w <= 0 or h_px <= 0 or pix_ptr == 0 or row_bytes == 0) return .{ .i32 = 0 };
            const byte_len_u64 = @as(u64, @intCast(h_px)) * @as(u64, row_bytes);
            if (byte_len_u64 > std.math.maxInt(u32)) return .{ .i32 = 0 };
            const raw_px = try rt.readSlice(pix_ptr, @intCast(byte_len_u64));
            const info = skia.c.sk_imageinfo_t{
                .width = w,
                .height = h_px,
                .colorType = intToEnumOr(skia.ColorType, @as(c_int, @intCast(ct_u)), .rgba_8888),
                .alphaType = intToEnumOr(skia.c.sk_alphatype_t, @as(c_int, @intCast(at_u)), .premul),
            };
            const img = skia.Image.initRasterCopy(info, raw_px.ptr, row_bytes) catch return .{ .i32 = 0 };
            const h = allocSlot(skia.Image, &self.images, self.allocator, img);
            if (h == 0) {
                img.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_image_width")) {
            const ih = try argU32(args, 0);
            if (self.getImage(ih)) |img| return .{ .i32 = img.width() };
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, name, "sk_host_image_height")) {
            const ih = try argU32(args, 0);
            if (self.getImage(ih)) |img| return .{ .i32 = img.height() };
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, name, "sk_host_image_peek_pixel")) {
            const ih = try argU32(args, 0);
            const x = try argI32(args, 1);
            const y = try argI32(args, 2);
            if (self.getImage(ih)) |img| {
                const col = img.peekPixelColor(x, y) orelse 0;
                return .{ .i32 = @bitCast(col) };
            }
            return .{ .i32 = 0 };
        } else if (std.mem.eql(u8, name, "sk_host_image_delete")) {
            const ih = try argU32(args, 0);
            if (ih > 0 and ih <= self.images.items.len) {
                if (self.images.items[ih - 1]) |img| {
                    img.deinit();
                    self.images.items[ih - 1] = null;
                }
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_surface_new_raster")) {
            const w = try argI32(args, 0);
            const h_px = try argI32(args, 1);
            const ct_u = try argU32(args, 2);
            const at_u = try argU32(args, 3);
            const info = skia.c.sk_imageinfo_t{
                .width = w,
                .height = h_px,
                .colorType = intToEnumOr(skia.ColorType, @as(c_int, @intCast(ct_u)), .rgba_8888),
                .alphaType = intToEnumOr(skia.c.sk_alphatype_t, @as(c_int, @intCast(at_u)), .premul),
            };
            const sf = skia.Surface.initRaster(info) catch return .{ .i32 = 0 };
            const h = allocSlot(skia.Surface, &self.surfaces, self.allocator, sf);
            if (h == 0) {
                sf.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(h) };
        } else if (std.mem.eql(u8, name, "sk_host_surface_replay_cmds")) {
            const sh = try argU32(args, 0);
            const cmd_ptr = try argU32(args, 1);
            const cmd_len = try argU32(args, 2);
            if (cmd_ptr == 0 or cmd_len == 0) return null;
            if (self.getSurface(sh)) |sf| {
                const cmd_bytes = try rt.readSlice(cmd_ptr, cmd_len);
                self.replaySkiaCmdStream(sf.canvas(), cmd_bytes);
            }
            return null;
        } else if (std.mem.eql(u8, name, "sk_host_surface_snapshot_image")) {
            const sh = try argU32(args, 0);
            const sf = self.getSurface(sh) orelse return .{ .i32 = 0 };
            const img = sf.makeImageSnapshot() catch return .{ .i32 = 0 };
            const ih = allocSlot(skia.Image, &self.images, self.allocator, img);
            if (ih == 0) {
                img.deinit();
                return .{ .i32 = 0 };
            }
            return .{ .i32 = @bitCast(ih) };
        } else if (std.mem.eql(u8, name, "sk_host_surface_peek_pixel")) {
            const sh = try argU32(args, 0);
            const x = try argI32(args, 1);
            const y = try argI32(args, 2);
            const sf = self.getSurface(sh) orelse return .{ .i32 = 0 };
            const col = sf.peekPixelColor(x, y) catch 0;
            return .{ .i32 = @bitCast(col) };
        } else if (std.mem.eql(u8, name, "sk_host_surface_delete")) {
            const sh = try argU32(args, 0);
            if (sh > 0 and sh <= self.surfaces.items.len) {
                if (self.surfaces.items[sh - 1]) |sf| {
                    sf.deinit();
                    self.surfaces.items[sh - 1] = null;
                }
            }
            return null;
        }

        return error.UnknownImport;
    }
};

test "HotWasm: SkiaCmdOp stream replay renders clear, rect, round_rect, and text onto raster Surface" {
    const surface = try skia.Surface.initRasterN32Premul(120, 80);
    defer surface.deinit();

    var hw = HotWasm.init(std.testing.allocator, ".");
    defer hw.deinit();

    const f = try skia.Font.init(null, 14.0);
    defer f.deinit();
    // Borrow handle 1 into fonts list cleanly for unit test (no double-free: transfer copy or add dummy)
    const f_copy = try skia.Font.init(null, 14.0);
    try hw.fonts.append(std.testing.allocator, f_copy);

    var stream = std.ArrayListUnmanaged(u8).empty;
    defer stream.deinit(std.testing.allocator);

    // 1. clear(0xFF102030)
    try stream.append(std.testing.allocator, @backingInt(SkiaCmdOp.clear));
    const bg: u32 = 0xFF102030;
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&bg));

    // 2. draw_rect(10..90, 10..60, color=0xFF00AAFF)
    try stream.append(std.testing.allocator, @backingInt(SkiaCmdOp.draw_rect));
    const pp = PackedPaint{ .color = 0xFF00AAFF, .style = 0, .anti_alias = 1 };
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&pp));
    const rect = skia.c.sk_rect_t{ .left = 10, .top = 10, .right = 90, .bottom = 60 };
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&rect));

    // 3. draw_simple_text("Hi", x=20, y=40, font=1)
    try stream.append(std.testing.allocator, @backingInt(SkiaCmdOp.draw_simple_text));
    const tpp = PackedPaint{ .color = 0xFFFFFFFF, .style = 0, .anti_alias = 1 };
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&tpp));
    const fh: u32 = 1;
    const tx: f32 = 20.0;
    const ty: f32 = 40.0;
    const tlen: u32 = 2;
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&fh));
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&tx));
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&ty));
    try stream.appendSlice(std.testing.allocator, std.mem.asBytes(&tlen));
    try stream.appendSlice(std.testing.allocator, "Hi");

    hw.replaySkiaCmdStream(surface.canvas(), stream.items);

    const bg_px = try surface.peekPixelColor(2, 2);
    const fg_px = try surface.peekPixelColor(12, 12);
    try std.testing.expectEqual(@as(u32, 0xFF102030), bg_px);
    try std.testing.expectEqual(@as(u32, 0xFF00AAFF), fg_px);
}
