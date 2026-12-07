//! WebAssembly / Emscripten HTML5 Canvas + WebGL2 + Skia Window Host (`src/platform/web/web_window.zig`).
//!
//! Runs Lightning directly in modern web browsers via `wasm32-emscripten`:
//!   - WebGL 2 GPU backend (`skia.DirectContext.initGl` + `skia.Surface.initRenderTargetGl`)
//!     with automatic CPU direct raster fallback (`skia.Surface.initRasterDirect`)
//!   - Pointer / wheel / pinch-zoom / keyboard / UTF-8 text input dispatching
//!   - Live drag-and-drop installation of `.wasm` (`wasm32-wasi`) editor plugins into `/documents/plugins`
//!   - C-ABI exports for JS `requestAnimationFrame` driver (`lightning_web_*`)

const std = @import("std");
const skia = @import("skia");
const app_api = @import("../app_api.zig");
const state_store = @import("../state_store.zig");
const bundle = @import("../bundle.zig");
const fs_util = @import("../fs_util.zig");

extern "c" fn app_init(ctx: *app_api.PlatformContext) void;
extern "c" fn app_tick(ctx: *app_api.PlatformContext) bool;
extern "c" fn app_deinit(ctx: *app_api.PlatformContext) void;

pub const Config = struct {
    title: [*:0]const u8 = "Lightning Web",
    width: f64 = 1280.0,
    height: f64 = 800.0,
    dylib_path: [*:0]const u8 = "",
    wasm_path: ?[*:0]const u8 = null,
    hot_wasm: bool = false,
    max_frames: ?usize = null,
    bench: bool = false,
    metrics_json_path: ?[]const u8 = null,
    trace_path: ?[]const u8 = null,
    scenario: ?[]const u8 = null,
    screenshot_path: ?[]const u8 = null,
    empty_workspace: bool = false,
    initial_workspace: ?[]const u8 = null,
    stall_panic_ms: ?u32 = null,
    stall_warn_ms: ?u32 = null,
};

pub const HostRuntimeState = struct {
    host_store: state_store.StateStore,
    host_snapshot: state_store.SnapshotBuffer,
    ctx: app_api.PlatformContext = .{},
    surface: ?skia.Surface = null,
    font_mgr: ?skia.FontMgr = null,
    gr_context: ?skia.DirectContext = null,
    gl_context: c_int = 0,
    is_gpu: bool = false,
    gl_attempted: bool = false,
    pixel_buffer: ?[*]u8 = null,
    pixel_buffer_len: usize = 0,
    phys_w: i32 = 0,
    phys_h: i32 = 0,
    logical_w: f32 = 1280.0,
    logical_h: f32 = 800.0,
    dpi_scale: f32 = 1.0,
    pointer_x: f32 = -10000.0,
    pointer_y: f32 = -10000.0,
    left_down: bool = false,
    left_pressed_pending: bool = false,
    left_released_pending: bool = false,
    right_down: bool = false,
    right_pressed_pending: bool = false,
    right_released_pending: bool = false,
    click_count: u8 = 1,
    mod_shift: bool = false,
    mod_ctrl: bool = false,
    mod_alt: bool = false,
    mod_cmd: bool = false,
    frames_rendered: usize = 0,
    running: bool = true,
    initialized: bool = false,
};

const c_emscripten = struct {
    pub const EmscriptenWebGLContextAttributes = extern struct {
        alpha: bool = false,
        depth: bool = false,
        stencil: bool = true,
        antialias: bool = false,
        premultipliedAlpha: bool = true,
        preserveDrawingBuffer: bool = true,
        _pad0: u16 = 0,
        powerPreference: c_int = 2,
        failIfMajorPerformanceCaveat: c_int = 0,
        majorVersion: c_int = 2,
        minorVersion: c_int = 0,
        enableExtensionsByDefault: bool = true,
        explicitSwapControl: bool = false,
        _pad1: u16 = 0,
        proxyContextToMainThread: c_int = 0,
        renderViaOffscreenBackBuffer: bool = false,
        desynchronized: bool = false,
        _pad2: u16 = 0,
    };

    pub extern "c" fn emscripten_webgl_init_context_attributes(attrs: *EmscriptenWebGLContextAttributes) void;
    pub extern "c" fn emscripten_webgl_create_context(target: [*:0]const u8, attrs: *const EmscriptenWebGLContextAttributes) c_int;
    pub extern "c" fn emscripten_webgl_make_context_current(context: c_int) c_int;
    pub extern "c" fn emscripten_webgl_destroy_context(context: c_int) c_int;
    pub extern "c" fn emscripten_webgl_enable_extension(context: c_int, extension: [*:0]const u8) bool;
};

extern "c" fn glGetIntegerv(pname: c_uint, params: [*c]c_int) void;

var g_web_host: ?*HostRuntimeState = null;

fn getOrCreateHost() *HostRuntimeState {
    if (g_web_host) |host| return host;

    const host = std.heap.c_allocator.create(HostRuntimeState) catch @panic("Failed to allocate web HostRuntimeState");
    host.* = .{
        .host_store = state_store.StateStore.init(std.heap.c_allocator),
        .host_snapshot = state_store.SnapshotBuffer.init(std.heap.c_allocator),
    };
    host.font_mgr = skia.FontMgr.initDefault() catch null;
    if (host.font_mgr) |mgr| {
        host.ctx.font_mgr = mgr.ptr;
    }
    host.ctx.bindHostStores(&host.host_store, &host.host_snapshot);
    g_web_host = host;
    return host;
}

fn ensureWebVirtualDirs() void {
    _ = fs_util.mkdir("/documents", 0o755);
    _ = fs_util.mkdir("/documents/plugins", 0o755);
    _ = fs_util.mkdir("/workspace", 0o755);

    const welcome_path: [*:0]const u8 = "/workspace/README.md";
    if (fs_util.statMtimeHash(welcome_path) == 0) {
        const welcome =
            \\# Lightning Web Workspace
            \\
            \\Welcome to Lightning running in WebAssembly + Skia (WebGL 2 / Canvas2D).
            \\
            \\- Open Command Palette: `Ctrl+P` / `Cmd+P`
            \\- Drop any `.wasm` (`wasm32-wasi`) editor plugin onto the page to hot-load it live!
            \\
        ;
        _ = fs_util.writeSliceToDiskAtomic(welcome_path, welcome);
    }
}

fn recreateSurface(host: *HostRuntimeState, w_px: i32, h_px: i32) void {
    if (host.surface != null and host.phys_w == w_px and host.phys_h == h_px) return;

    if (host.surface) |s| {
        s.deinit();
        host.surface = null;
    }

    host.phys_w = w_px;
    host.phys_h = h_px;

    if (host.is_gpu and host.gr_context != null) {
        _ = c_emscripten.emscripten_webgl_make_context_current(host.gl_context);

        var fbo: c_int = 0;
        var samples: c_int = 0;
        var stencil: c_int = 0;
        glGetIntegerv(0x8CA6, &fbo);
        glGetIntegerv(0x80A9, &samples);
        glGetIntegerv(0x0D57, &stencil);

        const actual_fbo: u32 = @intCast(@max(0, fbo));
        const actual_samples: i32 = @max(0, samples);
        const actual_stencil: i32 = @max(0, stencil);

        const sample_attempts = [_]i32{ actual_samples, 0, 1 };
        const stencil_attempts = [_]i32{ actual_stencil, 8, 0 };
        const format_attempts = [_]u32{ 0x8058, 0x8F97, 0x1908, 0 };

        var created: ?skia.Surface = null;
        outer: for (sample_attempts) |s_cnt| {
            for (stencil_attempts) |st_cnt| {
                for (format_attempts) |fmt| {
                    if (skia.Surface.initRenderTargetGl(
                        host.gr_context.?,
                        w_px,
                        h_px,
                        s_cnt,
                        st_cnt,
                        actual_fbo,
                        fmt,
                    )) |surf| {
                        created = surf;
                        break :outer;
                    } else |_| {}
                }
            }
        }

        if (created) |surf| {
            host.surface = surf;
            return;
        }
        host.is_gpu = false;
        host.ctx.gr_context = null;
    }

    const needed_bytes: usize = @intCast(@as(u64, @intCast(w_px)) * @as(u64, @intCast(h_px)) * 4);
    if (host.pixel_buffer == null or host.pixel_buffer_len < needed_bytes) {
        if (host.pixel_buffer) |p| {
            std.heap.c_allocator.free(p[0..host.pixel_buffer_len]);
        }
        const slice = std.heap.c_allocator.alloc(u8, needed_bytes) catch return;
        host.pixel_buffer = slice.ptr;
        host.pixel_buffer_len = slice.len;
    }

    const info = skia.ImageInfo.initN32Premul(w_px, h_px);
    const row_bytes: usize = @intCast(w_px * 4);
    if (host.pixel_buffer) |buf_ptr| {
        host.surface = skia.Surface.initRasterDirect(info, buf_ptr, row_bytes) catch null;
    }
}

pub export fn lightning_web_init(width: c_int, height: c_int, dpi_scale: f32) c_int {
    const host = getOrCreateHost();
    if (host.initialized) return 1;

    bundle.setAssetsRoot("/assets");
    bundle.setDocumentsRoot("/documents");
    bundle.setWorkspacesRoot("/workspace");
    ensureWebVirtualDirs();
    host.ctx.setInitialWorkspace("/workspace");
    host.ctx.setActiveWorkspace("/workspace");
    host.ctx.start_empty_workspace = false;

    const logical_w: f32 = @floatFromInt(@max(1, width));
    const logical_h: f32 = @floatFromInt(@max(1, height));
    const scale: f32 = if (dpi_scale > 0.1) dpi_scale else 1.0;
    host.logical_w = logical_w;
    host.logical_h = logical_h;
    host.dpi_scale = scale;

    const phys_w: i32 = @max(1, @as(i32, @intFromFloat(@round(logical_w * scale))));
    const phys_h: i32 = @max(1, @as(i32, @intFromFloat(@round(logical_h * scale))));

    if (!host.gl_attempted) {
        host.gl_attempted = true;
        var attrs: c_emscripten.EmscriptenWebGLContextAttributes = undefined;
        c_emscripten.emscripten_webgl_init_context_attributes(&attrs);
        attrs.majorVersion = 2;
        attrs.minorVersion = 0;
        attrs.stencil = true;
        attrs.depth = false;
        attrs.antialias = false;
        attrs.premultipliedAlpha = true;
        attrs.preserveDrawingBuffer = true;
        attrs.powerPreference = 2;

        const gl_ctx = c_emscripten.emscripten_webgl_create_context("#lightning-canvas", &attrs);
        if (gl_ctx > 0) {
            _ = c_emscripten.emscripten_webgl_enable_extension(gl_ctx, "WEBGL_debug_renderer_info");
            if (c_emscripten.emscripten_webgl_make_context_current(gl_ctx) == 0) {
                host.gl_context = gl_ctx;
                if (skia.DirectContext.initGl()) |gr| {
                    host.gr_context = gr;
                    gr.setResourceCacheLimit(128 * 1024 * 1024);
                    host.ctx.gr_context = gr.ptr;
                    host.is_gpu = true;
                } else |_| {}
            }
        }
    }

    recreateSurface(host, phys_w, phys_h);

    host.ctx.width = logical_w;
    host.ctx.height = logical_h;
    host.ctx.dpi_scale = scale;
    host.ctx.force_full_redraw = true;

    app_init(&host.ctx);
    host.initialized = true;
    return 1;
}

pub export fn lightning_web_resize(width: c_int, height: c_int, dpi_scale: f32) void {
    const host = getOrCreateHost();
    if (!host.initialized) return;

    const logical_w: f32 = @floatFromInt(@max(1, width));
    const logical_h: f32 = @floatFromInt(@max(1, height));
    const scale: f32 = if (dpi_scale > 0.1) dpi_scale else 1.0;

    host.logical_w = logical_w;
    host.logical_h = logical_h;
    host.dpi_scale = scale;

    const phys_w: i32 = @max(1, @as(i32, @intFromFloat(@round(logical_w * scale))));
    const phys_h: i32 = @max(1, @as(i32, @intFromFloat(@round(logical_h * scale))));
    recreateSurface(host, phys_w, phys_h);

    host.ctx.width = logical_w;
    host.ctx.height = logical_h;
    host.ctx.dpi_scale = scale;
    host.ctx.force_full_redraw = true;
}

pub export fn lightning_web_frame(timestamp_ms: f64) c_int {
    _ = timestamp_ms;
    const host = getOrCreateHost();
    if (!host.initialized) return 0;
    const surf = host.surface orelse return 0;

    if (host.is_gpu and host.gl_context > 0) {
        _ = c_emscripten.emscripten_webgl_make_context_current(host.gl_context);
    }

    const canvas = surf.canvas();
    const save_cnt = canvas.save();
    canvas.scale(host.dpi_scale, host.dpi_scale);

    host.ctx.canvas = canvas.ptr;
    host.ctx.mouse_x = host.pointer_x;
    host.ctx.mouse_y = host.pointer_y;
    host.ctx.mouse_down = host.left_down or host.left_pressed_pending;
    host.ctx.mouse_pressed = host.left_pressed_pending;
    host.ctx.mouse_released = host.left_released_pending;
    host.ctx.mouse_click_count = host.click_count;
    host.ctx.right_mouse_down = host.right_down or host.right_pressed_pending;
    host.ctx.right_mouse_pressed = host.right_pressed_pending;
    host.ctx.right_mouse_released = host.right_released_pending;
    host.ctx.mouse_shift = host.mod_shift;
    host.ctx.mouse_ctrl = host.mod_ctrl;
    host.ctx.mouse_alt = host.mod_alt;
    host.ctx.mouse_cmd = host.mod_cmd;

    host.left_pressed_pending = false;
    host.left_released_pending = false;
    host.right_pressed_pending = false;
    host.right_released_pending = false;

    host.ctx.frame_count += 1;
    const redrawn = app_tick(&host.ctx);

    canvas.restoreToCount(save_cnt);
    host.ctx.canvas = null;

    if (host.is_gpu and host.gr_context != null and redrawn) {
        host.gr_context.?.flushAndSubmit(false);
    }

    host.ctx.clearFrameInput();
    host.frames_rendered += 1;
    return if (redrawn) 1 else 0;
}

pub export fn lightning_web_is_gpu() c_int {
    const host = getOrCreateHost();
    return if (host.is_gpu) 1 else 0;
}

pub export fn lightning_web_get_buffer() ?[*]u8 {
    const host = getOrCreateHost();
    return host.pixel_buffer;
}

pub export fn lightning_web_get_buffer_size() usize {
    const host = getOrCreateHost();
    return host.pixel_buffer_len;
}

pub export fn lightning_web_get_phys_width() c_int {
    const host = getOrCreateHost();
    return host.phys_w;
}

pub export fn lightning_web_get_phys_height() c_int {
    const host = getOrCreateHost();
    return host.phys_h;
}

/// `kind`: 0 = move, 1 = down, 2 = up; `button`: 0 = left, 2 = right
pub export fn lightning_web_pointer(
    kind: c_int,
    x: f32,
    y: f32,
    button: c_int,
    clicks: c_int,
    shift: c_int,
    ctrl: c_int,
    alt: c_int,
    meta: c_int,
) void {
    const host = getOrCreateHost();
    host.pointer_x = x;
    host.pointer_y = y;
    host.mod_shift = (shift != 0);
    host.mod_ctrl = (ctrl != 0);
    host.mod_alt = (alt != 0);
    host.mod_cmd = (meta != 0);
    if (clicks >= 1) {
        host.click_count = @intCast(@min(clicks, 3));
    }

    if (kind == 1) {
        if (button == 2) {
            host.right_down = true;
            host.right_pressed_pending = true;
        } else {
            host.left_down = true;
            host.left_pressed_pending = true;
        }
    } else if (kind == 2) {
        if (button == 2) {
            host.right_down = false;
            host.right_released_pending = true;
        } else {
            host.left_down = false;
            host.left_released_pending = true;
        }
    }
}

pub export fn lightning_web_wheel(dx: f32, dy: f32, ctrl: c_int) void {
    const host = getOrCreateHost();
    if (ctrl != 0) {
        host.ctx.magnify_delta += -dy * 0.01;
    } else {
        host.ctx.scroll_dx += dx;
        host.ctx.scroll_dy += dy;
    }
}

pub export fn lightning_web_key(
    key_code: u8,
    is_down: c_int,
    shift: c_int,
    ctrl: c_int,
    alt: c_int,
    meta: c_int,
) void {
    const host = getOrCreateHost();
    host.mod_shift = (shift != 0);
    host.mod_ctrl = (ctrl != 0);
    host.mod_alt = (alt != 0);
    host.mod_cmd = (meta != 0);

    if (is_down != 0) {
        inline for (@typeInfo(app_api.KeyCode).@"enum".field_values) |fv| {
            if (fv == key_code) {
                host.ctx.pushKeyEvent(.{
                    .key = @fromBackingInt(@intCast(fv)),
                    .shift = host.mod_shift,
                    .cmd = host.mod_cmd,
                    .alt = host.mod_alt,
                    .ctrl = host.mod_ctrl,
                });
                break;
            }
        }
    }
}

pub export fn lightning_web_text(utf8_ptr: [*]const u8, utf8_len: usize) void {
    const host = getOrCreateHost();
    if (utf8_len == 0) return;
    host.ctx.pushTextInput(utf8_ptr[0..utf8_len]);
}

pub export fn lightning_web_alloc(size: usize) ?[*]u8 {
    if (size == 0) return null;
    const s = std.heap.c_allocator.alloc(u8, size) catch return null;
    return s.ptr;
}

pub export fn lightning_web_free(ptr: ?[*]u8, size: usize) void {
    const p = ptr orelse return;
    if (size == 0) return;
    std.heap.c_allocator.free(p[0..size]);
}

/// Installs or updates a `.wasm` (`wasm32-wasi`) plugin inside `/documents/plugins` at runtime.
pub export fn lightning_web_install_wasm_plugin(
    name_ptr: [*]const u8,
    name_len: usize,
    bytes_ptr: [*]const u8,
    bytes_len: usize,
) c_int {
    const host = getOrCreateHost();
    if (name_len == 0 or bytes_len == 0) return 0;

    _ = fs_util.mkdir("/documents", 0o755);
    _ = fs_util.mkdir("/documents/plugins", 0o755);

    const raw_name = name_ptr[0..name_len];
    const base = std.fs.path.basename(raw_name);
    if (base.len == 0 or base.len > 96) return 0;

    var clean: [128]u8 = undefined;
    var clen: usize = 0;
    for (base) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '_' or ch == '-' or ch == '.';
        if (!ok) return 0;
        clean[clen] = ch;
        clen += 1;
    }
    const clean_name = clean[0..clen];
    const need_ext = !std.mem.endsWith(u8, clean_name, ".wasm");

    var dest_buf: [256:0]u8 = @splat(0);
    const dest = (if (need_ext)
        std.fmt.bufPrint(dest_buf[0 .. dest_buf.len - 1], "/documents/plugins/{s}.wasm", .{clean_name})
    else
        std.fmt.bufPrint(dest_buf[0 .. dest_buf.len - 1], "/documents/plugins/{s}", .{clean_name})) catch return 0;
    dest_buf[dest.len] = 0;

    if (!fs_util.writeSliceToDiskAtomic(dest_buf[0..dest.len :0].ptr, bytes_ptr[0..bytes_len])) {
        return 0;
    }

    host.ctx.force_full_redraw = true;
    return 1;
}

pub export fn lightning_web_deinit() void {
    if (g_web_host) |host| {
        if (host.initialized) {
            app_deinit(&host.ctx);
            host.initialized = false;
        }
        if (host.surface) |s| {
            s.deinit();
            host.surface = null;
        }
        if (host.gr_context) |gr| {
            gr.deinit();
            host.gr_context = null;
        }
        if (host.gl_context > 0) {
            _ = c_emscripten.emscripten_webgl_destroy_context(host.gl_context);
            host.gl_context = 0;
        }
        if (host.font_mgr) |mgr| {
            mgr.deinit();
            host.font_mgr = null;
        }
        if (host.pixel_buffer) |p| {
            std.heap.c_allocator.free(p[0..host.pixel_buffer_len]);
            host.pixel_buffer = null;
        }
        host.host_snapshot.deinit();
        host.host_store.deinit();
        std.heap.c_allocator.destroy(host);
        g_web_host = null;
    }
}

/// Headless/fallback runner when invoked via `window_host.run(config)`.
pub fn run(cfg: Config) !void {
    const host = getOrCreateHost();
    const w: i32 = @intFromFloat(cfg.width);
    const h: i32 = @intFromFloat(cfg.height);

    _ = lightning_web_init(w, h, 1.0);
    defer lightning_web_deinit();

    const max_f = cfg.max_frames orelse 5;
    var f: usize = 0;
    while (f < max_f and host.running) : (f += 1) {
        _ = lightning_web_frame(@floatFromInt(f * 16));
    }
}
