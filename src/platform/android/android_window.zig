//! Native Android NativeActivity + ANativeWindow + EGL/GLES + Skia Window Host (`src/platform/android/android_window.zig`).
//!
//! Drives the Lightning lifecycle via Android's built-in `android.app.NativeActivity`:
//!   - Native window creation, resizing, and teardown (`ANativeWindow`)
//!   - Motion and touch input processing (`AInputQueue`, `AMotionEvent`)
//!   - GPU EGL/GLES presentation (`skia.DirectContext.initGl` + `skia.Surface.initRenderTargetGl`)
//!     with direct CPU raster fallback (`ANativeWindow_lock` + `skia.Surface.initRasterDirect`)
//!   - Automatic asset & documents path resolution for Android app storage

const std = @import("std");
const skia = @import("skia");
const app_api = @import("../app_api.zig");
const state_store = @import("../state_store.zig");
const bundle = @import("../bundle.zig");
const fs_util = @import("../fs_util.zig");
const profiler = @import("../profiler.zig");
const touch_gesture = @import("../touch_gesture.zig");
const wasm_sync = @import("../wasm_sync.zig");

// Android NDK Log Priority
pub const ANDROID_LOG_DEBUG: c_int = 3;
pub const ANDROID_LOG_INFO: c_int = 4;
pub const ANDROID_LOG_WARN: c_int = 5;
pub const ANDROID_LOG_ERROR: c_int = 6;

extern "c" fn __android_log_print(prio: c_int, tag: [*:0]const u8, fmt: [*:0]const u8, ...) c_int;

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ?[:0]u8 {
    if (buf.len == 0) return null;
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch return null;
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

pub fn logInfo(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    if (bufPrintZ(&buf, fmt, args)) |z| {
        _ = __android_log_print(ANDROID_LOG_INFO, "Lightning", "%s", z.ptr);
    }
}

pub fn logError(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    if (bufPrintZ(&buf, fmt, args)) |z| {
        _ = __android_log_print(ANDROID_LOG_ERROR, "Lightning", "%s", z.ptr);
    }
}

extern "c" fn usleep(usec: c_uint) c_int;

// EGL 1.4 API primitives
pub const egl = struct {
    pub const EGLDisplay = ?*anyopaque;
    pub const EGLConfig = ?*anyopaque;
    pub const EGLSurface = ?*anyopaque;
    pub const EGLContext = ?*anyopaque;
    pub const EGLNativeWindowType = *ANativeWindow;
    pub const EGLint = i32;
    pub const EGLBoolean = c_uint;

    pub const EGL_DEFAULT_DISPLAY: EGLDisplay = null;
    pub const EGL_NO_CONTEXT: EGLContext = null;
    pub const EGL_NO_SURFACE: EGLSurface = null;
    pub const EGL_NO_DISPLAY: EGLDisplay = null;
    pub const EGL_FALSE: EGLBoolean = 0;
    pub const EGL_TRUE: EGLBoolean = 1;

    pub const EGL_SUCCESS: EGLint = 0x3000;
    pub const EGL_BUFFER_SIZE: EGLint = 0x3020;
    pub const EGL_ALPHA_SIZE: EGLint = 0x3021;
    pub const EGL_BLUE_SIZE: EGLint = 0x3022;
    pub const EGL_GREEN_SIZE: EGLint = 0x3023;
    pub const EGL_RED_SIZE: EGLint = 0x3024;
    pub const EGL_DEPTH_SIZE: EGLint = 0x3025;
    pub const EGL_STENCIL_SIZE: EGLint = 0x3026;
    pub const EGL_NATIVE_VISUAL_ID: EGLint = 0x302E;
    pub const EGL_SAMPLES: EGLint = 0x3031;
    pub const EGL_SURFACE_TYPE: EGLint = 0x3033;
    pub const EGL_NONE: EGLint = 0x3038;
    pub const EGL_RENDERABLE_TYPE: EGLint = 0x3040;
    pub const EGL_WINDOW_BIT: EGLint = 0x0004;
    pub const EGL_OPENGL_ES2_BIT: EGLint = 0x0004;
    pub const EGL_OPENGL_ES3_BIT: EGLint = 0x0040;
    pub const EGL_CONTEXT_CLIENT_VERSION: EGLint = 0x3098;
    pub const EGL_HEIGHT: EGLint = 0x3056;
    pub const EGL_WIDTH: EGLint = 0x3057;

    pub extern "c" fn eglGetDisplay(display_id: ?*anyopaque) EGLDisplay;
    pub extern "c" fn eglInitialize(dpy: EGLDisplay, major: ?*EGLint, minor: ?*EGLint) EGLBoolean;
    pub extern "c" fn eglChooseConfig(dpy: EGLDisplay, attrib_list: [*]const EGLint, configs: ?*EGLConfig, config_size: EGLint, num_config: *EGLint) EGLBoolean;
    pub extern "c" fn eglGetConfigAttrib(dpy: EGLDisplay, config: EGLConfig, attribute: EGLint, value: *EGLint) EGLBoolean;
    pub extern "c" fn eglCreateWindowSurface(dpy: EGLDisplay, config: EGLConfig, win: EGLNativeWindowType, attrib_list: ?[*]const EGLint) EGLSurface;
    pub extern "c" fn eglQuerySurface(dpy: EGLDisplay, surface: EGLSurface, attribute: EGLint, value: *EGLint) EGLBoolean;
    pub extern "c" fn eglCreateContext(dpy: EGLDisplay, config: EGLConfig, share_context: EGLContext, attrib_list: [*]const EGLint) EGLContext;
    pub extern "c" fn eglMakeCurrent(dpy: EGLDisplay, draw: EGLSurface, read: EGLSurface, ctx: EGLContext) EGLBoolean;
    pub extern "c" fn eglSwapBuffers(dpy: EGLDisplay, surface: EGLSurface) EGLBoolean;
    pub extern "c" fn eglDestroySurface(dpy: EGLDisplay, surface: EGLSurface) EGLBoolean;
    pub extern "c" fn eglDestroyContext(dpy: EGLDisplay, ctx: EGLContext) EGLBoolean;
    pub extern "c" fn eglTerminate(dpy: EGLDisplay) EGLBoolean;
    pub extern "c" fn eglGetError() EGLint;
};

const EglState = struct {
    display: egl.EGLDisplay = egl.EGL_NO_DISPLAY,
    surface: egl.EGLSurface = egl.EGL_NO_SURFACE,
    context: egl.EGLContext = egl.EGL_NO_CONTEXT,
    config: egl.EGLConfig = null,
    stencil_bits: i32 = 8,
    is_active: bool = false,

    pub fn initDisplayAndContext(self: *EglState) bool {
        if (self.display != egl.EGL_NO_DISPLAY and self.context != egl.EGL_NO_CONTEXT) {
            return true;
        }

        const dpy = egl.eglGetDisplay(egl.EGL_DEFAULT_DISPLAY);
        if (dpy == egl.EGL_NO_DISPLAY) {
            logError("eglGetDisplay failed: 0x{x}", .{egl.eglGetError()});
            return false;
        }

        var major: egl.EGLint = 0;
        var minor: egl.EGLint = 0;
        if (egl.eglInitialize(dpy, &major, &minor) == egl.EGL_FALSE) {
            logError("eglInitialize failed: 0x{x}", .{egl.eglGetError()});
            return false;
        }
        logInfo("EGL initialized: version {d}.{d}", .{ major, minor });

        // Prefer 8-bit RGBA with 8-bit Stencil
        const attribs_stencil = [_]egl.EGLint{
            egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_ES2_BIT,
            egl.EGL_SURFACE_TYPE,    egl.EGL_WINDOW_BIT,
            egl.EGL_RED_SIZE,        8,
            egl.EGL_GREEN_SIZE,      8,
            egl.EGL_BLUE_SIZE,       8,
            egl.EGL_ALPHA_SIZE,      8,
            egl.EGL_STENCIL_SIZE,    8,
            egl.EGL_NONE,
        };
        var num_configs: egl.EGLint = 0;
        var chosen_config: egl.EGLConfig = null;
        if (egl.eglChooseConfig(dpy, &attribs_stencil, &chosen_config, 1, &num_configs) == egl.EGL_TRUE and num_configs > 0) {
            self.stencil_bits = 8;
        } else {
            const attribs_basic = [_]egl.EGLint{
                egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_ES2_BIT,
                egl.EGL_SURFACE_TYPE,    egl.EGL_WINDOW_BIT,
                egl.EGL_RED_SIZE,        8,
                egl.EGL_GREEN_SIZE,      8,
                egl.EGL_BLUE_SIZE,       8,
                egl.EGL_ALPHA_SIZE,      8,
                egl.EGL_NONE,
            };
            if (egl.eglChooseConfig(dpy, &attribs_basic, &chosen_config, 1, &num_configs) == egl.EGL_FALSE or num_configs <= 0) {
                logError("eglChooseConfig failed: 0x{x}", .{egl.eglGetError()});
                _ = egl.eglTerminate(dpy);
                return false;
            }
            self.stencil_bits = 0;
        }

        // Try GLES 3 context first, fallback to GLES 2
        const ctx_attribs_v3 = [_]egl.EGLint{ egl.EGL_CONTEXT_CLIENT_VERSION, 3, egl.EGL_NONE };
        var ctx = egl.eglCreateContext(dpy, chosen_config, egl.EGL_NO_CONTEXT, &ctx_attribs_v3);
        if (ctx == egl.EGL_NO_CONTEXT) {
            const ctx_attribs_v2 = [_]egl.EGLint{ egl.EGL_CONTEXT_CLIENT_VERSION, 2, egl.EGL_NONE };
            ctx = egl.eglCreateContext(dpy, chosen_config, egl.EGL_NO_CONTEXT, &ctx_attribs_v2);
        }

        if (ctx == egl.EGL_NO_CONTEXT) {
            logError("eglCreateContext failed: 0x{x}", .{egl.eglGetError()});
            _ = egl.eglTerminate(dpy);
            return false;
        }

        self.display = dpy;
        self.config = chosen_config;
        self.context = ctx;
        return true;
    }

    pub fn attachWindow(self: *EglState, window: *ANativeWindow) bool {
        if (!self.initDisplayAndContext()) return false;

        var visual_id: egl.EGLint = 0;
        if (egl.eglGetConfigAttrib(self.display, self.config, egl.EGL_NATIVE_VISUAL_ID, &visual_id) == egl.EGL_TRUE and visual_id > 0) {
            _ = ANativeWindow_setBuffersGeometry(window, 0, 0, visual_id);
        }

        var r_size: egl.EGLint = 0;
        var a_size: egl.EGLint = 0;
        var s_size: egl.EGLint = 0;
        var smp_size: egl.EGLint = 0;
        _ = egl.eglGetConfigAttrib(self.display, self.config, egl.EGL_RED_SIZE, &r_size);
        _ = egl.eglGetConfigAttrib(self.display, self.config, egl.EGL_ALPHA_SIZE, &a_size);
        _ = egl.eglGetConfigAttrib(self.display, self.config, egl.EGL_STENCIL_SIZE, &s_size);
        _ = egl.eglGetConfigAttrib(self.display, self.config, egl.EGL_SAMPLES, &smp_size);
        self.stencil_bits = s_size;
        logInfo("EGL Config Attribs: R={d} A={d} Stencil={d} Samples={d} VisualID={d}", .{ r_size, a_size, s_size, smp_size, visual_id });

        const surface = egl.eglCreateWindowSurface(self.display, self.config, window, null);
        if (surface == egl.EGL_NO_SURFACE) {
            logError("eglCreateWindowSurface failed: 0x{x}", .{egl.eglGetError()});
            return false;
        }

        if (egl.eglMakeCurrent(self.display, surface, surface, self.context) == egl.EGL_FALSE) {
            logError("eglMakeCurrent failed: 0x{x}", .{egl.eglGetError()});
            _ = egl.eglDestroySurface(self.display, surface);
            return false;
        }

        self.surface = surface;
        self.is_active = true;
        logInfo("EGL attached window successfully (stencil_bits={d})", .{self.stencil_bits});
        return true;
    }

    pub fn detachWindow(self: *EglState) void {
        if (self.display != egl.EGL_NO_DISPLAY) {
            _ = egl.eglMakeCurrent(self.display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, egl.EGL_NO_CONTEXT);
            if (self.surface != egl.EGL_NO_SURFACE) {
                _ = egl.eglDestroySurface(self.display, self.surface);
                self.surface = egl.EGL_NO_SURFACE;
            }
        }
        self.is_active = false;
    }

    pub fn swap(self: *EglState) bool {
        if (!self.is_active or self.display == egl.EGL_NO_DISPLAY or self.surface == egl.EGL_NO_SURFACE) return false;
        return (egl.eglSwapBuffers(self.display, self.surface) == egl.EGL_TRUE);
    }

    pub fn getSurfaceDimensions(self: *const EglState, width: *i32, height: *i32) bool {
        if (!self.is_active or self.display == egl.EGL_NO_DISPLAY or self.surface == egl.EGL_NO_SURFACE) {
            return false;
        }
        var w: egl.EGLint = 0;
        var h: egl.EGLint = 0;
        if (egl.eglQuerySurface(self.display, self.surface, egl.EGL_WIDTH, &w) == egl.EGL_TRUE and
            egl.eglQuerySurface(self.display, self.surface, egl.EGL_HEIGHT, &h) == egl.EGL_TRUE and
            w > 0 and h > 0)
        {
            width.* = w;
            height.* = h;
            return true;
        }
        return false;
    }

    pub fn deinit(self: *EglState) void {
        self.detachWindow();
        if (self.display != egl.EGL_NO_DISPLAY) {
            if (self.context != egl.EGL_NO_CONTEXT) {
                _ = egl.eglDestroyContext(self.display, self.context);
                self.context = egl.EGL_NO_CONTEXT;
            }
            _ = egl.eglTerminate(self.display);
            self.display = egl.EGL_NO_DISPLAY;
        }
        self.config = null;
    }
};

// POSIX pthread primitives (Bionic libc)
const pthread = struct {
    pub const pthread_t = usize;
    pub const Mutex = extern struct {
        opaque_data: [64]u8 align(8) = @splat(0),

        pub fn lock(self: *Mutex) void {
            _ = pthread_mutex_lock(@ptrCast(self));
        }

        pub fn unlock(self: *Mutex) void {
            _ = pthread_mutex_unlock(@ptrCast(self));
        }
    };

    extern "c" fn pthread_mutex_lock(mutex: *anyopaque) c_int;
    extern "c" fn pthread_mutex_unlock(mutex: *anyopaque) c_int;
    extern "c" fn pthread_create(thread: *pthread_t, attr: ?*anyopaque, start_routine: *const fn (?*anyopaque) callconv(.c) ?*anyopaque, arg: ?*anyopaque) c_int;
    extern "c" fn pthread_join(thread: pthread_t, retval: ?*?*anyopaque) c_int;
};

// Android NDK Opaque Handles & Structs
pub const ANativeWindow = opaque {};
pub const AInputQueue = opaque {};
pub const AInputEvent = opaque {};
pub const AAssetManager = opaque {};
pub const AAsset = opaque {};
pub const JavaVM = opaque {};
pub const JNIEnv = opaque {};
pub const jobject = ?*anyopaque;

pub const ARect = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const ANativeWindow_Buffer = extern struct {
    width: i32,
    height: i32,
    stride: i32,
    format: i32,
    bits: ?*anyopaque,
    reserved: [6]u32,
};

pub const WINDOW_FORMAT_RGBA_8888: i32 = 1;

pub const AINPUT_EVENT_TYPE_KEY: i32 = 1;
pub const AINPUT_EVENT_TYPE_MOTION: i32 = 2;

pub const AMOTION_EVENT_ACTION_MASK: i32 = 0xff;
pub const AMOTION_EVENT_ACTION_DOWN: i32 = 0;
pub const AMOTION_EVENT_ACTION_UP: i32 = 1;
pub const AMOTION_EVENT_ACTION_MOVE: i32 = 2;
pub const AMOTION_EVENT_ACTION_CANCEL: i32 = 3;

pub const AKEY_EVENT_ACTION_DOWN: i32 = 0;
pub const AMETA_ALT_ON: i32 = 0x02;
pub const AMETA_SHIFT_ON: i32 = 0x01;
pub const AMETA_CTRL_ON: i32 = 0x1000;
pub const AMETA_META_ON: i32 = 0x10000;

pub const ANativeActivityCallbacks = extern struct {
    onStart: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
    onResume: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
    onSaveInstanceState: ?*const fn (activity: *ANativeActivity, outSize: *usize) callconv(.c) ?*anyopaque = null,
    onPause: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
    onStop: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
    onDestroy: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
    onWindowFocusChanged: ?*const fn (activity: *ANativeActivity, hasFocus: c_int) callconv(.c) void = null,
    onNativeWindowCreated: ?*const fn (activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void = null,
    onNativeWindowResized: ?*const fn (activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void = null,
    onNativeWindowRedrawNeeded: ?*const fn (activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void = null,
    onNativeWindowDestroyed: ?*const fn (activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void = null,
    onInputQueueCreated: ?*const fn (activity: *ANativeActivity, queue: *AInputQueue) callconv(.c) void = null,
    onInputQueueDestroyed: ?*const fn (activity: *ANativeActivity, queue: *AInputQueue) callconv(.c) void = null,
    onContentRectChanged: ?*const fn (activity: *ANativeActivity, rect: *const ARect) callconv(.c) void = null,
    onConfigurationChanged: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
    onLowMemory: ?*const fn (activity: *ANativeActivity) callconv(.c) void = null,
};

pub const ANativeActivity = extern struct {
    callbacks: *ANativeActivityCallbacks,
    vm: ?*JavaVM,
    env: ?*JNIEnv,
    clazz: jobject,
    internalDataPath: [*:0]const u8,
    externalDataPath: ?[*:0]const u8,
    sdkVersion: i32,
    instance: ?*anyopaque,
    assetManager: ?*AAssetManager,
    obbPath: ?[*:0]const u8,
};

// Android NDK Functions
extern "c" fn ANativeWindow_acquire(window: *ANativeWindow) void;
extern "c" fn ANativeWindow_release(window: *ANativeWindow) void;
extern "c" fn ANativeWindow_getWidth(window: *ANativeWindow) i32;
extern "c" fn ANativeWindow_getHeight(window: *ANativeWindow) i32;
extern "c" fn ANativeWindow_setBuffersGeometry(window: *ANativeWindow, width: i32, height: i32, format: i32) i32;
extern "c" fn ANativeWindow_lock(window: *ANativeWindow, outBuffer: *ANativeWindow_Buffer, inOutDirtyBounds: ?*ARect) i32;
extern "c" fn ANativeWindow_unlockAndPost(window: *ANativeWindow) i32;

extern "c" fn AInputQueue_getEvent(queue: *AInputQueue, outEvent: **AInputEvent) i32;
extern "c" fn AInputQueue_hasEvents(queue: *AInputQueue) i32;
extern "c" fn AInputQueue_preDispatchEvent(queue: *AInputQueue, event: *AInputEvent) i32;
extern "c" fn AInputQueue_finishEvent(queue: *AInputQueue, event: *AInputEvent, handled: c_int) void;

extern "c" fn AInputEvent_getType(event: *const AInputEvent) i32;
extern "c" fn AMotionEvent_getAction(event: *const AInputEvent) i32;
extern "c" fn AMotionEvent_getX(event: *const AInputEvent, pointer_index: usize) f32;
extern "c" fn AMotionEvent_getY(event: *const AInputEvent, pointer_index: usize) f32;
extern "c" fn AMotionEvent_getPointerCount(event: *const AInputEvent) usize;
extern "c" fn AKeyEvent_getAction(event: *const AInputEvent) i32;
extern "c" fn AKeyEvent_getKeyCode(event: *const AInputEvent) i32;
extern "c" fn AKeyEvent_getMetaState(event: *const AInputEvent) i32;

extern "c" fn ANativeActivity_finish(activity: *ANativeActivity) void;

// Statically linked application hooks
extern "c" fn app_init(ctx: *app_api.PlatformContext) void;
extern "c" fn app_tick(ctx: *app_api.PlatformContext) bool;
extern "c" fn app_deinit(ctx: *app_api.PlatformContext) void;

pub const Config = struct {
    title: [*:0]const u8 = "Lightning",
    width: f64 = 1280.0,
    height: f64 = 720.0,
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
    activity: ?*ANativeActivity = null,
    window: ?*ANativeWindow = null,
    input_queue: ?*AInputQueue = null,
    mutex: pthread.Mutex = .{},
    render_thread: ?pthread.pthread_t = null,
    running: bool = false,
    paused: bool = false,
    redraw_needed: bool = true,
    window_destroyed_pending: bool = false,
    window_destroyed_ack: bool = false,

    egl_state: EglState = .{},
    gr_context: ?skia.DirectContext = null,
    backbuffer_surface: ?skia.Surface = null,
    onscreen_surface: ?skia.Surface = null,
    font_mgr: ?skia.FontMgr = null,
    host_store: state_store.StateStore,
    host_snapshot: state_store.SnapshotBuffer,
    ctx: app_api.PlatformContext = .{},

    cached_win_w: i32 = 0,
    cached_win_h: i32 = 0,
    prev_buf_w: i32 = 0,
    prev_buf_h: i32 = 0,

    redraw_frames_remaining: u8 = 4,
    present_frames_remaining: u8 = 4,

    last_metrics_log_ns: u64 = 0,
    metrics_frames_rendered: usize = 0,
    total_tick_ns: u64 = 0,
    total_present_ns: u64 = 0,
    max_tick_ns: u64 = 0,
    max_present_ns: u64 = 0,

    touch: touch_gesture.TouchGestureRecognizer = .{},

    max_frames: ?usize = null,
    frames_rendered: usize = 0,
    mobile_wasm: ?wasm_sync.MobileWasmRuntime = null,
};

var g_android_host: ?*HostRuntimeState = null;

fn logicalScaleForWidth(win_w: i32) f32 {
    if (win_w <= 0) return 1.0;
    return @max(1.0, @as(f32, @floatFromInt(win_w)) / 1280.0);
}

fn dispatchAndroidKeyEvent(ctx: *app_api.PlatformContext, key_code: i32, meta_state: i32) bool {
    const shift = (meta_state & AMETA_SHIFT_ON) != 0;
    const alt = (meta_state & AMETA_ALT_ON) != 0;
    const ctrl = (meta_state & AMETA_CTRL_ON) != 0;
    const cmd = (meta_state & AMETA_META_ON) != 0;
    const no_text_mod = !ctrl and !cmd and !alt;

    // Letters A..Z (Android keycodes 29..54)
    if (key_code >= 29 and key_code <= 54) {
        const idx: usize = @intCast(key_code - 29);
        const mapped_key: ?app_api.KeyCode = switch (idx) {
            0 => .key_a,
            1 => .key_b,
            2 => .key_c,
            3 => .key_d,
            4 => .key_e,
            5 => .key_f,
            6 => .key_g,
            7 => .key_h,
            8 => .key_i,
            9 => .key_j,
            10 => .key_k,
            11 => .key_l,
            12 => .key_m,
            13 => .key_n,
            14 => .key_o,
            15 => .key_p,
            16 => .key_q,
            17 => .key_r,
            18 => .key_s,
            19 => .key_t,
            20 => .key_u,
            21 => .key_v,
            22 => .key_w,
            23 => .key_x,
            24 => .key_y,
            25 => .key_z,
            else => null,
        };
        if (mapped_key) |k| {
            ctx.pushKeyEvent(.{ .key = k, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
        }
        if (no_text_mod) {
            const base_ch: u8 = if (shift) 'A' else 'a';
            const ch = [1]u8{base_ch + @as(u8, @intCast(idx))};
            ctx.pushTextInput(&ch);
        }
        return true;
    }

    // Digits 0..9 (Android keycodes 7..16)
    if (key_code >= 7 and key_code <= 16) {
        const idx: usize = @intCast(key_code - 7);
        const digit_keys = [10]app_api.KeyCode{
            .key_0, .key_1, .key_2, .key_3, .key_4,
            .key_5, .key_6, .key_7, .key_8, .key_9,
        };
        ctx.pushKeyEvent(.{ .key = digit_keys[idx], .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
        if (no_text_mod) {
            const shifted = ")!@#$%^&*("[idx];
            const unshifted: u8 = '0' + @as(u8, @intCast(idx));
            const ch = [1]u8{if (shift) shifted else unshifted};
            ctx.pushTextInput(&ch);
        }
        return true;
    }

    switch (key_code) {
        4 => { // AKEYCODE_BACK
            ctx.pushKeyEvent(.{ .key = .escape });
            return true;
        },
        19 => ctx.pushKeyEvent(.{ .key = .up, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        20 => ctx.pushKeyEvent(.{ .key = .down, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        21 => ctx.pushKeyEvent(.{ .key = .left, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        22 => ctx.pushKeyEvent(.{ .key = .right, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        61 => ctx.pushKeyEvent(.{ .key = .tab, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        62 => {
            ctx.pushKeyEvent(.{ .key = .key_space, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
            if (no_text_mod) ctx.pushTextInput(" ");
        },
        66, 160 => ctx.pushKeyEvent(.{ .key = .enter, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        67 => ctx.pushKeyEvent(.{ .key = .backspace, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        92 => ctx.pushKeyEvent(.{ .key = .page_up, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        93 => ctx.pushKeyEvent(.{ .key = .page_down, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        111 => ctx.pushKeyEvent(.{ .key = .escape, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        112 => ctx.pushKeyEvent(.{ .key = .delete_forward, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        122 => ctx.pushKeyEvent(.{ .key = .home, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        123 => ctx.pushKeyEvent(.{ .key = .end, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl }),
        55 => if (no_text_mod) ctx.pushTextInput(if (shift) "<" else ","),
        56 => if (no_text_mod) ctx.pushTextInput(if (shift) ">" else "."),
        68 => if (no_text_mod) ctx.pushTextInput(if (shift) "~" else "`"),
        69 => {
            ctx.pushKeyEvent(.{ .key = .key_minus, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
            if (no_text_mod) ctx.pushTextInput(if (shift) "_" else "-");
        },
        70 => if (no_text_mod) ctx.pushTextInput(if (shift) "+" else "="),
        71 => {
            ctx.pushKeyEvent(.{ .key = .key_lbracket, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
            if (no_text_mod) ctx.pushTextInput(if (shift) "{" else "[");
        },
        72 => {
            ctx.pushKeyEvent(.{ .key = .key_rbracket, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
            if (no_text_mod) ctx.pushTextInput(if (shift) "}" else "]");
        },
        73 => {
            ctx.pushKeyEvent(.{ .key = .key_backslash, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
            if (no_text_mod) ctx.pushTextInput(if (shift) "|" else "\\");
        },
        74 => if (no_text_mod) ctx.pushTextInput(if (shift) ":" else ";"),
        75 => if (no_text_mod) ctx.pushTextInput(if (shift) "\"" else "'"),
        76 => {
            ctx.pushKeyEvent(.{ .key = .key_slash, .shift = shift, .cmd = cmd, .alt = alt, .ctrl = ctrl });
            if (no_text_mod) ctx.pushTextInput(if (shift) "?" else "/");
        },
        77 => if (no_text_mod) ctx.pushTextInput("@"),
        else => return false,
    }
    return true;
}

fn renderThreadFn(host: *HostRuntimeState) void {
    logInfo("Lightning Android render thread started", .{});

    host.mutex.lock();
    const initial_win = host.window;
    host.mutex.unlock();

    if (initial_win) |win| {
        if (host.egl_state.attachWindow(win)) {
            if (skia.DirectContext.initGl()) |gr_ctx| {
                host.gr_context = gr_ctx;
                gr_ctx.setResourceCacheLimit(256 * 1024 * 1024);
                host.ctx.gr_context = gr_ctx.ptr;
                logInfo("Skia Ganesh GL DirectContext initialized successfully!", .{});
            } else |err| {
                logError("skia.DirectContext.initGl failed ({any}), falling back to CPU raster", .{err});
            }
        } else {
            logError("EGL attachWindow failed, falling back to CPU raster", .{});
        }
    }

    const init_ws = bundle.ensureActiveMobileWorkspaceDir();
    host.mobile_wasm = wasm_sync.MobileWasmRuntime.init(std.heap.c_allocator, init_ws);
    host.mobile_wasm.?.loadInitial(&host.ctx);
    if (!host.mobile_wasm.?.use_wasm) {
        app_init(&host.ctx);
        host.mobile_wasm.?.native_app_initialized = true;
    }

    while (true) {
        {
            host.mutex.lock();
            const should_run = host.running;
            host.mutex.unlock();
            if (!should_run) break;
        }

        // Handle window detachment on destroy
        {
            host.mutex.lock();
            const win_destroyed = host.window_destroyed_pending;
            host.mutex.unlock();

            if (win_destroyed) {
                if (host.onscreen_surface) |old| {
                    old.deinit();
                    host.onscreen_surface = null;
                }
                host.egl_state.detachWindow();
                host.mutex.lock();
                host.window_destroyed_pending = false;
                host.window_destroyed_ack = true;
                host.mutex.unlock();
            }
        }

        // 1. Drain Input Events
        var had_input = false;
        host.mutex.lock();
        const cur_queue = host.input_queue;
        const known_win_w = host.cached_win_w;
        host.mutex.unlock();

        const eff_scale = logicalScaleForWidth(known_win_w);
        if (cur_queue) |queue| {
            var event: *AInputEvent = undefined;
            while (AInputQueue_getEvent(queue, &event) >= 0) {
                if (AInputQueue_preDispatchEvent(queue, event) != 0) {
                    continue;
                }

                var handled: c_int = 0;
                const event_type = AInputEvent_getType(event);
                const now_ns = profiler.nowNs();
                if (event_type == AINPUT_EVENT_TYPE_MOTION) {
                    const ptr_count = AMotionEvent_getPointerCount(event);
                    const action = AMotionEvent_getAction(event) & AMOTION_EVENT_ACTION_MASK;
                    if (ptr_count >= 2) {
                        const x0 = AMotionEvent_getX(event, 0) / eff_scale;
                        const y0 = AMotionEvent_getY(event, 0) / eff_scale;
                        const x1 = AMotionEvent_getX(event, 1) / eff_scale;
                        const y1 = AMotionEvent_getY(event, 1) / eff_scale;
                        host.touch.onPinchUpdate(x0, y0, x1, y1, &host.ctx);
                    } else {
                        const lx = AMotionEvent_getX(event, 0) / eff_scale;
                        const ly = AMotionEvent_getY(event, 0) / eff_scale;
                        switch (action) {
                            AMOTION_EVENT_ACTION_DOWN => host.touch.onTouchDown(lx, ly, now_ns, &host.ctx),
                            AMOTION_EVENT_ACTION_MOVE => host.touch.onTouchMove(lx, ly, now_ns, &host.ctx),
                            AMOTION_EVENT_ACTION_UP, AMOTION_EVENT_ACTION_CANCEL => host.touch.onTouchUp(lx, ly, now_ns, &host.ctx),
                            else => {},
                        }
                    }
                    host.mutex.lock();
                    host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
                    host.mutex.unlock();
                    had_input = true;
                    handled = 1;
                } else if (event_type == AINPUT_EVENT_TYPE_KEY) {
                    if (AKeyEvent_getAction(event) == AKEY_EVENT_ACTION_DOWN) {
                        const key_code = AKeyEvent_getKeyCode(event);
                        const meta_state = AKeyEvent_getMetaState(event);
                        if (dispatchAndroidKeyEvent(&host.ctx, key_code, meta_state)) {
                            host.mutex.lock();
                            host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 3);
                            host.mutex.unlock();
                            had_input = true;
                            handled = 1;
                        }
                    }
                }
                AInputQueue_finishEvent(queue, event, handled);
            }
        }

        host.touch.stepFrame(profiler.nowNs(), &host.ctx);
        const waiting_for_long_press = host.touch.touch_active and !host.touch.moved_past_slop and !host.touch.multi_touch and !host.touch.long_press_fired;

        if (host.mobile_wasm) |*mw| {
            const wres = mw.pollAndCheckReload(&host.ctx);
            if (wres.deinit_native) app_deinit(&host.ctx);
            if (wres.app_reloaded or wres.plugin_updated) {
                host.mutex.lock();
                host.redraw_needed = true;
                host.redraw_frames_remaining = @max(host.redraw_frames_remaining, 4);
                host.present_frames_remaining = @max(host.present_frames_remaining, 4);
                host.mutex.unlock();
            }
        }

        // 2. Lock Window & Render Frame
        host.mutex.lock();
        const active_win = host.window;
        const is_paused = host.paused;
        const needs_continuous = host.ctx.needs_continuous_redraw or host.touch.fling_active or waiting_for_long_press;
        const needs_redraw = host.redraw_needed or (host.redraw_frames_remaining > 0) or had_input or needs_continuous;
        host.mutex.unlock();

        var did_swap = false;

        if (active_win != null and !is_paused) {
            const win = active_win.?;

            // Re-attach EGL if window changed or restored
            if (!host.egl_state.is_active) {
                if (host.egl_state.attachWindow(win)) {
                    if (host.gr_context) |gr_ctx| {
                        gr_ctx.resetContext();
                        logInfo("EGL re-attached to new window; Skia GL context reset", .{});
                    } else {
                        if (skia.DirectContext.initGl()) |gr_ctx| {
                            host.gr_context = gr_ctx;
                            gr_ctx.setResourceCacheLimit(256 * 1024 * 1024);
                            host.ctx.gr_context = gr_ctx.ptr;
                            logInfo("Skia Ganesh GL DirectContext re-initialized!", .{});
                        } else |err| {
                            logError("skia.DirectContext.initGl failed ({any})", .{err});
                        }
                    }
                }
            }

            var win_w = host.cached_win_w;
            var win_h = host.cached_win_h;

            if (win_w <= 0 or win_h <= 0) {
                if (host.egl_state.is_active) {
                    _ = host.egl_state.getSurfaceDimensions(&win_w, &win_h);
                }
                if (win_w <= 0 or win_h <= 0) {
                    win_w = ANativeWindow_getWidth(win);
                    win_h = ANativeWindow_getHeight(win);
                }
                if ((win_w <= 0 or win_h <= 0) and !host.egl_state.is_active) {
                    var probe: ANativeWindow_Buffer = undefined;
                    if (ANativeWindow_lock(win, &probe, null) == 0) {
                        win_w = probe.width;
                        win_h = probe.height;
                        _ = ANativeWindow_unlockAndPost(win);
                    }
                }
                host.cached_win_w = win_w;
                host.cached_win_h = win_h;
            }

            if (win_w > 0 and win_h > 0) {
                // Ensure persistent backbuffer and onscreen surfaces match window and EGL state
                const need_surface_recreate = (host.backbuffer_surface == null) or
                    (host.gr_context != null and host.onscreen_surface == null) or
                    (host.prev_buf_w != win_w) or
                    (host.prev_buf_h != win_h);

                if (need_surface_recreate) {
                    if (host.prev_buf_w != win_w or host.prev_buf_h != win_h) {
                        if (host.backbuffer_surface) |old| old.deinit();
                        host.backbuffer_surface = null;
                    }
                    if (host.onscreen_surface) |old| old.deinit();
                    host.onscreen_surface = null;

                    if (host.gr_context) |gr_ctx| {
                        if (host.backbuffer_surface == null) {
                            host.backbuffer_surface = skia.Surface.initRenderTarget(
                                gr_ctx,
                                skia.ImageInfo.initN32Premul(win_w, win_h),
                                1,
                            ) catch |err| blk: {
                                logError("Failed to init GPU backbuffer surface: {any}", .{err});
                                break :blk null;
                            };
                        }

                        host.onscreen_surface = skia.Surface.initRenderTargetGl(
                            gr_ctx,
                            win_w,
                            win_h,
                            1,
                            host.egl_state.stencil_bits,
                            0,
                            0x8058, // GL_RGBA8
                        ) catch |err| blk: {
                            logError("Failed to init onscreen GL surface: {any}", .{err});
                            break :blk null;
                        };
                    }

                    if (host.backbuffer_surface == null) {
                        host.backbuffer_surface = skia.Surface.initRasterN32Premul(win_w, win_h) catch |err| blk: {
                            logError("Failed to init raster backbuffer: {any}", .{err});
                            break :blk null;
                        };
                    }

                    host.prev_buf_w = win_w;
                    host.prev_buf_h = win_h;
                    host.redraw_needed = true;
                    host.redraw_frames_remaining = 6;
                    host.present_frames_remaining = 6;
                }

                if (host.backbuffer_surface) |backbuffer| {
                    var tick_ns: u64 = 0;
                    if (needs_redraw) {
                        // Reference width ~1280.0 logical points
                        const scale: f32 = @max(1.0, @as(f32, @floatFromInt(win_w)) / 1280.0);
                        const logical_w: f32 = @as(f32, @floatFromInt(win_w)) / scale;
                        const logical_h: f32 = @as(f32, @floatFromInt(win_h)) / scale;

                        const bb_canvas = backbuffer.canvas();
                        const save_cnt = bb_canvas.save();
                        bb_canvas.scale(scale, scale);

                        host.mutex.lock();
                        host.ctx.width = logical_w;
                        host.ctx.height = logical_h;
                        host.ctx.dpi_scale = scale;
                        host.ctx.is_touch_mode = true;
                        host.ctx.force_full_redraw = host.redraw_needed;
                        host.ctx.needs_continuous_redraw = host.touch.fling_active or waiting_for_long_press;
                        host.ctx.canvas = bb_canvas.ptr;

                        host.redraw_needed = false;
                        if (host.redraw_frames_remaining > 0) host.redraw_frames_remaining -= 1;
                        host.mutex.unlock();

                        const t_tick_start = profiler.nowNs();
                        const did_paint = if (host.mobile_wasm) |*mw|
                            (if (mw.use_wasm) mw.hot.tick(&host.ctx) else app_tick(&host.ctx))
                        else
                            app_tick(&host.ctx);
                        const t_tick_end = profiler.nowNs();
                        tick_ns = t_tick_end - t_tick_start;

                        if (host.touch.fling_active or waiting_for_long_press) {
                            host.ctx.needs_continuous_redraw = true;
                        }
                        host.ctx.clearFrameInput();
                        bb_canvas.restoreToCount(save_cnt);

                        if (did_paint) {
                            host.present_frames_remaining = 3;
                            host.frames_rendered += 1;
                        }

                        if (host.max_frames) |max_f| {
                            if (host.frames_rendered >= max_f) {
                                logInfo("[LIGHTNING_ANDROID_SMOKE_OK] frames={d} width={d} height={d}", .{
                                    host.frames_rendered,
                                    win_w,
                                    win_h,
                                });
                                host.mutex.lock();
                                host.running = false;
                                host.mutex.unlock();
                                if (host.activity) |act| {
                                    ANativeActivity_finish(act);
                                }
                            }
                        }
                    }

                    // Present to native window swapchain if content changed
                    if (host.present_frames_remaining > 0) {
                        const t_pres_start = profiler.nowNs();

                        if (host.egl_state.is_active) {
                            if (host.gr_context != null and host.onscreen_surface != null) {
                                // GPU hardware-accelerated presentation path
                                const onscreen = host.onscreen_surface.?;
                                backbuffer.draw(onscreen.canvas(), 0, 0, null);
                                host.gr_context.?.flushAndSubmit(false);
                                if (host.egl_state.swap()) {
                                    did_swap = true;
                                    host.present_frames_remaining -= 1;
                                }
                            } else {
                                logError("EGL active but gr_context or onscreen_surface is null; skipping present", .{});
                            }
                        } else {
                            // CPU software raster fallback path (only when EGL is not active)
                            var buffer: ANativeWindow_Buffer = undefined;
                            if (ANativeWindow_lock(win, &buffer, null) == 0) {
                                if (buffer.bits != null and buffer.width > 0 and buffer.height > 0) {
                                    const row_bytes: usize = @intCast(buffer.stride * 4);
                                    const info = skia.ImageInfo.initN32Premul(buffer.width, buffer.height);
                                    if (skia.Surface.initRasterDirect(info, buffer.bits.?, row_bytes)) |win_surface| {
                                        defer win_surface.deinit();
                                        backbuffer.draw(win_surface.canvas(), 0, 0, null);
                                    } else |err| {
                                        logError("Failed to initRasterDirect: {any}", .{err});
                                    }
                                }
                                _ = ANativeWindow_unlockAndPost(win);
                                host.present_frames_remaining -= 1;
                            }
                        }

                        const t_pres_end = profiler.nowNs();
                        const pres_ns = t_pres_end - t_pres_start;

                        if (tick_ns > 0) {
                            host.total_tick_ns += tick_ns;
                            host.total_present_ns += pres_ns;
                            if (tick_ns > host.max_tick_ns) host.max_tick_ns = tick_ns;
                            if (pres_ns > host.max_present_ns) host.max_present_ns = pres_ns;
                            host.metrics_frames_rendered += 1;

                            const now = profiler.nowNs();
                            if (host.last_metrics_log_ns == 0) host.last_metrics_log_ns = now;
                            if (host.metrics_frames_rendered >= 30 or (now - host.last_metrics_log_ns) >= 2_000_000_000) {
                                const elapsed_ms = @as(f64, @floatFromInt(now - host.last_metrics_log_ns)) / 1_000_000.0;
                                const fps = (@as(f64, @floatFromInt(host.metrics_frames_rendered)) / elapsed_ms) * 1000.0;
                                const count_f64 = @as(f64, @floatFromInt(host.metrics_frames_rendered));
                                const avg_tick_ms = (@as(f64, @floatFromInt(host.total_tick_ns)) / count_f64) / 1_000_000.0;
                                const max_tick_ms = @as(f64, @floatFromInt(host.max_tick_ns)) / 1_000_000.0;
                                const avg_pres_ms = (@as(f64, @floatFromInt(host.total_present_ns)) / count_f64) / 1_000_000.0;
                                const max_pres_ms = @as(f64, @floatFromInt(host.max_present_ns)) / 1_000_000.0;

                                logInfo("[PERF] fps={d:.1} tick_avg={d:.2}ms (max={d:.2}ms, input={d}us paint={d}us) present_avg={d:.2}ms (max={d:.2}ms)", .{
                                    fps,
                                    avg_tick_ms,
                                    max_tick_ms,
                                    host.ctx.phase_input_us,
                                    host.ctx.phase_paint_us,
                                    avg_pres_ms,
                                    max_pres_ms,
                                });

                                host.last_metrics_log_ns = now;
                                host.metrics_frames_rendered = 0;
                                host.total_tick_ns = 0;
                                host.total_present_ns = 0;
                                host.max_tick_ns = 0;
                                host.max_present_ns = 0;
                            }
                        }
                    }
                }
            }
        }

        // Frame throttling: eglSwapBuffers handles VSYNC when rendering;
        // sleep on idle frames or raster path to yield CPU.
        if (!did_swap) {
            _ = usleep(16000);
        }
    }

    if (host.onscreen_surface) |onscreen| {
        onscreen.deinit();
        host.onscreen_surface = null;
    }
    if (host.backbuffer_surface) |bb| {
        bb.deinit();
        host.backbuffer_surface = null;
    }
    if (host.gr_context) |gr_ctx| {
        gr_ctx.deinit();
        host.gr_context = null;
        host.ctx.gr_context = null;
    }
    host.egl_state.deinit();
    if (host.mobile_wasm) |*mw| {
        const deinit_native = mw.native_app_initialized;
        mw.deinit();
        host.mobile_wasm = null;
        if (deinit_native) app_deinit(&host.ctx);
    } else {
        app_deinit(&host.ctx);
    }
    logInfo("Lightning Android render thread exited", .{});
}

// NativeActivity Lifecycle Callbacks
fn onStart(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onStart", .{});
}

fn onResume(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onResume", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        host.paused = false;
        host.redraw_needed = true;
        host.redraw_frames_remaining = 6;
        host.present_frames_remaining = 6;
        host.mutex.unlock();
    }
}

fn onPause(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onPause", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        host.paused = true;
        host.mutex.unlock();
    }
}

fn onStop(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onStop", .{});
}

fn renderThreadEntry(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    if (arg) |p| {
        const host: *HostRuntimeState = @ptrCast(@alignCast(p));
        renderThreadFn(host);
    }
    return null;
}

fn onDestroy(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onDestroy", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        host.running = false;
        host.mutex.unlock();
        if (host.render_thread) |thread| {
            _ = pthread.pthread_join(thread, null);
            host.render_thread = null;
        }
        if (host.font_mgr) |fm| {
            fm.deinit();
            host.font_mgr = null;
        }
        std.heap.c_allocator.destroy(host);
        g_android_host = null;
    }
}

fn onNativeWindowCreated(activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void {
    _ = activity;
    const w = ANativeWindow_getWidth(window);
    const h = ANativeWindow_getHeight(window);
    logInfo("ANativeActivity onNativeWindowCreated (w={d}, h={d})", .{ w, h });
    ANativeWindow_acquire(window);
    _ = ANativeWindow_setBuffersGeometry(window, 0, 0, WINDOW_FORMAT_RGBA_8888);

    if (g_android_host) |host| {
        host.mutex.lock();
        host.window = window;
        host.cached_win_w = w;
        host.cached_win_h = h;
        host.redraw_needed = true;
        host.redraw_frames_remaining = 4;
        host.present_frames_remaining = 4;
        host.mutex.unlock();

        if (host.render_thread == null) {
            host.running = true;
            var t: pthread.pthread_t = 0;
            if (pthread.pthread_create(&t, null, renderThreadEntry, host) == 0) {
                host.render_thread = t;
            } else {
                logError("Failed to spawn render thread with pthread_create", .{});
            }
        }
    }
}

fn onNativeWindowResized(activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void {
    _ = activity;
    const w = ANativeWindow_getWidth(window);
    const h = ANativeWindow_getHeight(window);
    logInfo("ANativeActivity onNativeWindowResized (w={d}, h={d})", .{ w, h });
    if (g_android_host) |host| {
        host.mutex.lock();
        host.cached_win_w = w;
        host.cached_win_h = h;
        host.redraw_needed = true;
        host.redraw_frames_remaining = 4;
        host.present_frames_remaining = 4;
        host.mutex.unlock();
    }
}

fn onNativeWindowDestroyed(activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onNativeWindowDestroyed", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        if (host.window == window) {
            host.window = null;
            host.cached_win_w = 0;
            host.cached_win_h = 0;
            host.window_destroyed_pending = true;
            host.window_destroyed_ack = false;
        }
        host.mutex.unlock();

        var spins: usize = 0;
        while (spins < 1000) : (spins += 1) {
            host.mutex.lock();
            const ack = host.window_destroyed_ack;
            host.mutex.unlock();
            if (ack) break;
            _ = usleep(100);
        }
    }
    ANativeWindow_release(window);
}

fn onNativeWindowRedrawNeeded(activity: *ANativeActivity, window: *ANativeWindow) callconv(.c) void {
    _ = activity;
    _ = window;
    if (g_android_host) |host| {
        host.mutex.lock();
        host.redraw_needed = true;
        host.redraw_frames_remaining = 4;
        host.present_frames_remaining = 4;
        host.mutex.unlock();
    }
}

fn onInputQueueCreated(activity: *ANativeActivity, queue: *AInputQueue) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onInputQueueCreated", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        host.input_queue = queue;
        host.mutex.unlock();
    }
}

fn onInputQueueDestroyed(activity: *ANativeActivity, queue: *AInputQueue) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onInputQueueDestroyed", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        if (host.input_queue == queue) {
            host.input_queue = null;
        }
        host.mutex.unlock();
    }
}

fn onConfigurationChanged(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onConfigurationChanged", .{});
    if (g_android_host) |host| {
        host.mutex.lock();
        host.redraw_needed = true;
        host.redraw_frames_remaining = 4;
        host.present_frames_remaining = 4;
        host.mutex.unlock();
    }
}

fn onLowMemory(activity: *ANativeActivity) callconv(.c) void {
    _ = activity;
    logInfo("ANativeActivity onLowMemory", .{});
}

// ============================================================================
// JNI Bridge for LightningNativeActivity
// ============================================================================

pub const jvalue = extern union {
    z: u8,
    b: i8,
    c: u16,
    s: i16,
    i: i32,
    j: i64,
    f: f32,
    d: f64,
    l: jobject,
};

const JNI_VERSION_1_6: i32 = 0x00010006;

var g_jvm: ?*JavaVM = null;
var g_activity_obj_global: jobject = null;
var g_activity_cls_global: jobject = null;
var g_mid_open_browser: ?*anyopaque = null;
var g_mid_set_soft_keyboard: ?*anyopaque = null;
var g_mid_poll_link: ?*anyopaque = null;
var g_mid_poll_error: ?*anyopaque = null;
var g_mid_http_request: ?*anyopaque = null;

fn jniEnvFunctions(env: *JNIEnv) [*]const ?*const anyopaque {
    const ptr: *const [*]const ?*const anyopaque = @ptrCast(@alignCast(env));
    return ptr.*;
}

fn jniVmFunctions(vm: *JavaVM) [*]const ?*const anyopaque {
    const ptr: *const [*]const ?*const anyopaque = @ptrCast(@alignCast(vm));
    return ptr.*;
}

fn jniCast(comptime T: type, ptr: ?*const anyopaque) T {
    return @ptrCast(@alignCast(ptr.?));
}

fn jniAttachThread() ?*JNIEnv {
    const vm = g_jvm orelse return null;
    const fns = jniVmFunctions(vm);
    const GetEnvFn = *const fn (*JavaVM, *?*JNIEnv, i32) callconv(.c) i32;
    const AttachFn = *const fn (*JavaVM, *?*JNIEnv, ?*anyopaque) callconv(.c) i32;
    var env: ?*JNIEnv = null;
    const get_env = jniCast(GetEnvFn, fns[6]);
    if (get_env(vm, &env, JNI_VERSION_1_6) == 0 and env != null) {
        return env;
    }
    const attach = jniCast(AttachFn, fns[4]);
    if (attach(vm, &env, null) == 0) {
        return env;
    }
    return null;
}

fn jniCheckAndClearException(env: *JNIEnv) bool {
    const fns = jniEnvFunctions(env);
    const ExceptionCheckFn = *const fn (*JNIEnv) callconv(.c) u8;
    const ExceptionClearFn = *const fn (*JNIEnv) callconv(.c) void;
    const check_fn = jniCast(ExceptionCheckFn, fns[228]);
    if (check_fn(env) != 0) {
        const clear_fn = jniCast(ExceptionClearFn, fns[17]);
        clear_fn(env);
        return true;
    }
    return false;
}

fn initJniBridge(activity: *ANativeActivity) void {
    g_jvm = activity.vm;
    const env = activity.env orelse return;
    const clazz_inst = activity.clazz orelse return;
    const fns = jniEnvFunctions(env);

    const NewGlobalRefFn = *const fn (*JNIEnv, jobject) callconv(.c) jobject;
    const DeleteGlobalRefFn = *const fn (*JNIEnv, jobject) callconv(.c) void;
    const DeleteLocalRefFn = *const fn (*JNIEnv, jobject) callconv(.c) void;
    const GetObjectClassFn = *const fn (*JNIEnv, jobject) callconv(.c) jobject;
    const GetStaticMethodIDFn = *const fn (*JNIEnv, jobject, [*:0]const u8, [*:0]const u8) callconv(.c) ?*anyopaque;

    const new_global_ref = jniCast(NewGlobalRefFn, fns[21]);
    const del_global_ref = jniCast(DeleteGlobalRefFn, fns[22]);
    const del_local_ref = jniCast(DeleteLocalRefFn, fns[23]);
    const get_obj_cls = jniCast(GetObjectClassFn, fns[31]);
    const get_static_mid = jniCast(GetStaticMethodIDFn, fns[113]);

    if (g_activity_obj_global) |old_obj| {
        del_global_ref(env, old_obj);
        g_activity_obj_global = null;
    }
    if (g_activity_cls_global) |old_cls| {
        del_global_ref(env, old_cls);
        g_activity_cls_global = null;
    }

    g_activity_obj_global = new_global_ref(env, clazz_inst);
    const local_cls = get_obj_cls(env, clazz_inst) orelse return;
    g_activity_cls_global = new_global_ref(env, local_cls);
    del_local_ref(env, local_cls);

    const cls = g_activity_cls_global orelse return;

    g_mid_open_browser = get_static_mid(env, cls, "openBrowserUrl", "(Landroid/app/Activity;Ljava/lang/String;)Z");
    _ = jniCheckAndClearException(env);

    g_mid_set_soft_keyboard = get_static_mid(env, cls, "setSoftKeyboardVisible", "(Landroid/app/Activity;Z)V");
    _ = jniCheckAndClearException(env);

    g_mid_poll_link = get_static_mid(env, cls, "pollPendingOAuthLink", "()Ljava/lang/String;");
    _ = jniCheckAndClearException(env);

    g_mid_poll_error = get_static_mid(env, cls, "pollPendingOAuthError", "()Ljava/lang/String;");
    _ = jniCheckAndClearException(env);

    g_mid_http_request = get_static_mid(
        env,
        cls,
        "httpRequest",
        "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;[BI)[B",
    );
    _ = jniCheckAndClearException(env);

    logInfo("JNI Bridge initialized (openBrowser={any}, softKb={any}, pollLink={any}, http={any})", .{
        g_mid_open_browser != null,
        g_mid_set_soft_keyboard != null,
        g_mid_poll_link != null,
        g_mid_http_request != null,
    });
}

/// Shows or hides the Android soft keyboard via `LightningNativeActivity.setSoftKeyboardVisible`.
pub fn setSoftKeyboardVisible(visible: bool) void {
    const env = jniAttachThread() orelse return;
    const cls = g_activity_cls_global orelse return;
    const act = g_activity_obj_global orelse return;
    const mid = g_mid_set_soft_keyboard orelse return;

    const fns = jniEnvFunctions(env);
    const CallStaticVoidMethodAFn = *const fn (*JNIEnv, jobject, *anyopaque, [*]const jvalue) callconv(.c) void;
    const call_void = jniCast(CallStaticVoidMethodAFn, fns[143]);

    const args = [_]jvalue{
        .{ .l = act },
        .{ .z = if (visible) 1 else 0 },
    };
    call_void(env, cls, mid, &args);
    _ = jniCheckAndClearException(env);
}

fn androidWindowActionImpl(action: u32, _: f32, _: f32) callconv(.c) void {
    const host = g_android_host orelse return;
    if (action == app_api.PlatformContext.ActionShowSoftKeyboard) {
        host.ctx.soft_keyboard_visible = true;
        setSoftKeyboardVisible(true);
    } else if (action == app_api.PlatformContext.ActionHideSoftKeyboard) {
        host.ctx.soft_keyboard_visible = false;
        setSoftKeyboardVisible(false);
    } else if (action == app_api.PlatformContext.ActionToggleSoftKeyboard) {
        host.ctx.soft_keyboard_visible = !host.ctx.soft_keyboard_visible;
        setSoftKeyboardVisible(host.ctx.soft_keyboard_visible);
    }
}

/// Opens an external browser URL via `LightningNativeActivity.openBrowserUrl(activity, url)`.
pub fn openBrowserUrl(url_z: [*:0]const u8) bool {
    const env = jniAttachThread() orelse return false;
    const cls = g_activity_cls_global orelse return false;
    const act = g_activity_obj_global orelse return false;
    const mid = g_mid_open_browser orelse return false;

    const fns = jniEnvFunctions(env);
    const NewStringUTFFn = *const fn (*JNIEnv, [*:0]const u8) callconv(.c) jobject;
    const DeleteLocalRefFn = *const fn (*JNIEnv, jobject) callconv(.c) void;
    const CallStaticBooleanMethodAFn = *const fn (*JNIEnv, jobject, *anyopaque, [*]const jvalue) callconv(.c) u8;

    const new_str = jniCast(NewStringUTFFn, fns[167]);
    const del_local = jniCast(DeleteLocalRefFn, fns[23]);
    const call_bool = jniCast(CallStaticBooleanMethodAFn, fns[119]);

    const j_url = new_str(env, url_z) orelse return false;
    defer del_local(env, j_url);

    const args = [_]jvalue{
        .{ .l = act },
        .{ .l = j_url },
    };
    const ok = call_bool(env, cls, mid, &args);
    if (jniCheckAndClearException(env)) return false;
    return ok != 0;
}

fn pollJavaStringMethod(mid_opt: ?*anyopaque, out_buf: []u8) ?[]const u8 {
    const mid = mid_opt orelse return null;
    const env = jniAttachThread() orelse return null;
    const cls = g_activity_cls_global orelse return null;

    const fns = jniEnvFunctions(env);
    const CallStaticObjectMethodAFn = *const fn (*JNIEnv, jobject, *anyopaque, ?[*]const jvalue) callconv(.c) jobject;
    const GetStringUTFCharsFn = *const fn (*JNIEnv, jobject, ?*u8) callconv(.c) ?[*:0]const u8;
    const ReleaseStringUTFCharsFn = *const fn (*JNIEnv, jobject, [*:0]const u8) callconv(.c) void;
    const DeleteLocalRefFn = *const fn (*JNIEnv, jobject) callconv(.c) void;

    const call_obj = jniCast(CallStaticObjectMethodAFn, fns[116]);
    const get_utf = jniCast(GetStringUTFCharsFn, fns[169]);
    const rel_utf = jniCast(ReleaseStringUTFCharsFn, fns[170]);
    const del_local = jniCast(DeleteLocalRefFn, fns[23]);

    const j_str = call_obj(env, cls, mid, null);
    if (jniCheckAndClearException(env) or j_str == null) return null;
    defer del_local(env, j_str);

    const c_str = get_utf(env, j_str, null) orelse return null;
    defer rel_utf(env, j_str, c_str);

    const slice = std.mem.sliceTo(c_str, 0);
    if (slice.len == 0) return null;
    const n = @min(slice.len, out_buf.len);
    @memcpy(out_buf[0..n], slice[0..n]);
    return out_buf[0..n];
}

pub fn pollPendingOAuthLink(out_buf: []u8) ?[]const u8 {
    return pollJavaStringMethod(g_mid_poll_link, out_buf);
}

pub fn pollPendingOAuthError(out_buf: []u8) ?[]const u8 {
    return pollJavaStringMethod(g_mid_poll_error, out_buf);
}

pub export fn lightning_android_http_request(
    method_z: [*:0]const u8,
    url_z: [*:0]const u8,
    hdr_names_z: [*:0]const u8,
    hdr_vals_z: [*:0]const u8,
    body_ptr: ?[*]const u8,
    body_len: usize,
    timeout_ms: i32,
    out_status: *u16,
    out_buf_ptr: *[*]u8,
    out_buf_len: *usize,
) c_int {
    const env = jniAttachThread() orelse return -1;
    const cls = g_activity_cls_global orelse return -2;
    const mid = g_mid_http_request orelse return -3;

    const fns = jniEnvFunctions(env);
    const NewStringUTFFn = *const fn (*JNIEnv, [*:0]const u8) callconv(.c) jobject;
    const NewByteArrayFn = *const fn (*JNIEnv, i32) callconv(.c) jobject;
    const SetByteArrayRegionFn = *const fn (*JNIEnv, jobject, i32, i32, [*]const u8) callconv(.c) void;
    const GetArrayLengthFn = *const fn (*JNIEnv, jobject) callconv(.c) i32;
    const GetByteArrayRegionFn = *const fn (*JNIEnv, jobject, i32, i32, [*]u8) callconv(.c) void;
    const CallStaticObjectMethodAFn = *const fn (*JNIEnv, jobject, *anyopaque, [*]const jvalue) callconv(.c) jobject;
    const DeleteLocalRefFn = *const fn (*JNIEnv, jobject) callconv(.c) void;

    const new_str = jniCast(NewStringUTFFn, fns[167]);
    const new_byte_arr = jniCast(NewByteArrayFn, fns[176]);
    const set_byte_region = jniCast(SetByteArrayRegionFn, fns[208]);
    const get_arr_len = jniCast(GetArrayLengthFn, fns[171]);
    const get_byte_region = jniCast(GetByteArrayRegionFn, fns[200]);
    const call_obj = jniCast(CallStaticObjectMethodAFn, fns[116]);
    const del_local = jniCast(DeleteLocalRefFn, fns[23]);

    const j_method = new_str(env, method_z) orelse return -4;
    defer del_local(env, j_method);
    const j_url = new_str(env, url_z) orelse return -4;
    defer del_local(env, j_url);
    const j_hnames = new_str(env, hdr_names_z) orelse return -4;
    defer del_local(env, j_hnames);
    const j_hvals = new_str(env, hdr_vals_z) orelse return -4;
    defer del_local(env, j_hvals);

    var j_body: jobject = null;
    if (body_ptr != null and body_len > 0) {
        const b_len_i32: i32 = @intCast(body_len);
        j_body = new_byte_arr(env, b_len_i32);
        if (j_body != null) {
            set_byte_region(env, j_body, 0, b_len_i32, body_ptr.?);
        }
    }
    defer if (j_body != null) del_local(env, j_body);

    const args = [_]jvalue{
        .{ .l = j_method },
        .{ .l = j_url },
        .{ .l = j_hnames },
        .{ .l = j_hvals },
        .{ .l = j_body },
        .{ .i = timeout_ms },
    };

    const j_resp_arr = call_obj(env, cls, mid, &args);
    if (jniCheckAndClearException(env) or j_resp_arr == null) return -5;
    defer del_local(env, j_resp_arr);

    const total_len_i32 = get_arr_len(env, j_resp_arr);
    if (total_len_i32 < 4) return -6;

    var status_bytes: [4]u8 = undefined;
    get_byte_region(env, j_resp_arr, 0, 4, &status_bytes);
    const status_u32 = (@as(u32, status_bytes[0]) << 24) |
        (@as(u32, status_bytes[1]) << 16) |
        (@as(u32, status_bytes[2]) << 8) |
        @as(u32, status_bytes[3]);
    if (status_u32 == 0) return -7;
    out_status.* = @intCast(@min(status_u32, 65535));

    const payload_len: usize = @intCast(total_len_i32 - 4);
    const buf = std.heap.c_allocator.alloc(u8, @max(payload_len, 1)) catch return -8;
    if (payload_len > 0) {
        get_byte_region(env, j_resp_arr, 4, @intCast(payload_len), buf.ptr);
    }
    out_buf_ptr.* = buf.ptr;
    out_buf_len.* = payload_len;
    return 0;
}

/// Core entry point called by Android OS runtime when loading NativeActivity.
pub fn onCreate(activity: *ANativeActivity, savedState: ?*anyopaque, savedStateSize: usize) void {
    _ = savedState;
    _ = savedStateSize;
    logInfo("Lightning ANativeActivity_onCreate started", .{});

    initJniBridge(activity);

    // Configure internal paths
    const data_path = std.mem.span(activity.internalDataPath);
    bundle.setDocumentsRoot(data_path);
    const ws_dir = bundle.ensureActiveMobileWorkspaceDir();
    var ws_z: [1024:0]u8 = @splat(0);
    const wlen = @min(ws_dir.len, ws_z.len - 1);
    @memcpy(ws_z[0..wlen], ws_dir[0..wlen]);
    ws_z[wlen] = 0;
    _ = fs_util.chdir(&ws_z);

    var assets_buf: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&assets_buf, "{s}/assets", .{data_path})) |assets_path| {
        bundle.setAssetsRoot(assets_path);
    } else |_| {}

    if (g_android_host) |old_host| {
        logInfo("Previous HostRuntimeState detected in onCreate; cleaning up old instance", .{});
        old_host.mutex.lock();
        old_host.running = false;
        old_host.mutex.unlock();
        if (old_host.render_thread) |thread| {
            _ = pthread.pthread_join(thread, null);
            old_host.render_thread = null;
        }
        if (old_host.onscreen_surface) |os| os.deinit();
        if (old_host.backbuffer_surface) |bb| bb.deinit();
        if (old_host.gr_context) |gr| gr.deinit();
        old_host.egl_state.deinit();
        if (old_host.font_mgr) |fm| fm.deinit();
        std.heap.c_allocator.destroy(old_host);
        g_android_host = null;
    }

    const state = std.heap.c_allocator.create(HostRuntimeState) catch |err| {
        logError("Failed to allocate HostRuntimeState: {any}", .{err});
        return;
    };
    state.* = .{
        .activity = activity,
        .host_store = state_store.StateStore.init(std.heap.c_allocator),
        .host_snapshot = state_store.SnapshotBuffer.init(std.heap.c_allocator),
    };
    state.font_mgr = skia.FontMgr.initDefault() catch |err| blk: {
        logError("Failed to init default FontMgr: {any}", .{err});
        break :blk null;
    };
    state.ctx.font_mgr = if (state.font_mgr) |fm| fm.ptr else null;
    state.ctx.host_window_action = &androidWindowActionImpl;
    state.ctx.is_touch_mode = true;
    state.ctx.bindHostStores(&state.host_store, &state.host_snapshot);
    g_android_host = state;
    activity.instance = state;

    // Register Activity Callbacks
    activity.callbacks.onStart = onStart;
    activity.callbacks.onResume = onResume;
    activity.callbacks.onPause = onPause;
    activity.callbacks.onStop = onStop;
    activity.callbacks.onDestroy = onDestroy;
    activity.callbacks.onNativeWindowCreated = onNativeWindowCreated;
    activity.callbacks.onNativeWindowResized = onNativeWindowResized;
    activity.callbacks.onNativeWindowDestroyed = onNativeWindowDestroyed;
    activity.callbacks.onNativeWindowRedrawNeeded = onNativeWindowRedrawNeeded;
    activity.callbacks.onInputQueueCreated = onInputQueueCreated;
    activity.callbacks.onInputQueueDestroyed = onInputQueueDestroyed;
    activity.callbacks.onConfigurationChanged = onConfigurationChanged;
    activity.callbacks.onLowMemory = onLowMemory;

    logInfo("Lightning ANativeActivity callbacks registered successfully", .{});
}

/// Fallback run implementation for testing or non-activity execution.
pub fn run(cfg: Config) !void {
    logInfo("Running Android headless/smoke host (frames: {?d})", .{cfg.max_frames});
    var ctx = app_api.PlatformContext{
        .width = @floatCast(cfg.width),
        .height = @floatCast(cfg.height),
        .dpi_scale = 1.0,
    };
    app_init(&ctx);
    defer app_deinit(&ctx);

    const max_f = cfg.max_frames orelse 5;
    var f: usize = 0;
    while (f < max_f) : (f += 1) {
        _ = app_tick(&ctx);
        ctx.clearFrameInput();
    }
    logInfo("[LIGHTNING_ANDROID_SMOKE_OK] rendered {d} frames headless", .{f});
}
