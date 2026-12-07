//! C-ABI boundary shared between the Window Host executable and the hot-reloadable App `.dylib`.
//!
//! Includes host-owned callbacks for:
//!   1. **React-style `useState` KV Store** (`pushScope`, `popScope`, `useState`, `removeState`)
//!   2. **Reload-Boundary JSON Serialization** (`writeReloadSnapshot`, `readReloadSnapshot`)
//!   3. **Safe Host String Duplication** (`dupeHostBytes` / `freeHostBytes`) to avoid `.rodata`
//!      string literal segfaults after `dlclose`.

const std = @import("std");
const builtin = @import("builtin");
const graphics = @import("graphics");
const skia = @import("skia");
const c = skia.c;
const state_store = @import("state_store.zig");
const fs_util = @import("fs_util.zig");
const objc = @import("macos/objc.zig");
const native_host = @import("native_host.zig");

/// Decoded or encoded image payload read from the native OS clipboard (`NSPasteboard`).
pub const ClipboardImage = struct {
    /// Raw encoded image bytes (PNG, JPEG, WebP, GIF, BMP) allocated in caller's `allocator`.
    data: []const u8,
    /// Detected MIME type (e.g. `"image/png"`, `"image/jpeg"`, `"image/webp"`, `"image/gif"`).
    mime_type: []const u8,
    /// Original file path on disk when copied as a file in Finder, or `""` when copied as raw pixels/screenshot.
    source_path: []const u8 = "",
    /// Display filename (e.g. `"screenshot.png"` or the basename of `source_path`).
    filename: []const u8 = "screenshot.png",
};

var g_test_clipboard_image: ?ClipboardImage = null;
var g_test_picked_folder: ?[]const u8 = null;
var g_test_picked_file: ?[]const u8 = null;
var g_test_saved_file: ?[]const u8 = null;
var g_test_new_window_intercept: bool = false;
var g_test_new_window_count: usize = 0;
var g_test_new_window_ws_buf: [512]u8 = @splat(0);
var g_test_new_window_ws_len: usize = 0;

/// Allows headless unit tests to simulate a copied screenshot or image file on the system clipboard.
pub fn setTestClipboardImage(img: ?ClipboardImage) void {
    g_test_clipboard_image = img;
}

/// Allows headless unit tests to simulate selecting a folder in the native folder-picker dialog.
pub fn setTestPickedFolder(path: ?[]const u8) void {
    g_test_picked_folder = path;
}

/// Allows headless unit tests to simulate selecting a file in the native file-open dialog.
pub fn setTestPickedFile(path: ?[]const u8) void {
    g_test_picked_file = path;
}

/// Allows headless unit tests to simulate choosing a destination path in the native file-save dialog.
pub fn setTestSavedFile(path: ?[]const u8) void {
    g_test_saved_file = path;
}

/// Enables or disables headless interception of `PlatformContext.createNewWindow` calls and resets counters.
pub fn enableTestNewWindowCapture(enable: bool) void {
    g_test_new_window_intercept = enable;
    g_test_new_window_count = 0;
    g_test_new_window_ws_len = 0;
    g_test_new_window_ws_buf = @splat(0);
}

/// Returns the number of `PlatformContext.createNewWindow` calls captured while headless interception is enabled.
pub fn getTestNewWindowCount() usize {
    return g_test_new_window_count;
}

/// Returns the workspace path passed to the most recent captured `PlatformContext.createNewWindow` call.
pub fn getLastTestNewWindowWorkspace() []const u8 {
    return g_test_new_window_ws_buf[0..g_test_new_window_ws_len];
}

pub const StateStore = state_store.StateStore;
pub const SnapshotBuffer = state_store.SnapshotBuffer;
pub const computeTypeHash = state_store.computeTypeHash;

/// Virtual key codes normalized across the host platform boundary.
pub const KeyCode = enum(u8) {
    none = 0,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    backspace,
    delete_forward,
    enter,
    tab,
    escape,
    key_a,
    key_c,
    key_x,
    key_v,
    key_z,
    key_s,
    key_d,
    key_f,
    key_g,
    key_b,
    key_p,
    key_j,
    key_w,
    key_backslash,
    key_0,
    key_1,
    key_2,
    key_3,
    key_4,
    key_5,
    key_6,
    key_7,
    key_8,
    key_9,
    key_slash,
    key_e,
    key_h,
    key_i,
    key_k,
    key_l,
    key_m,
    key_n,
    key_o,
    key_q,
    key_r,
    key_t,
    key_u,
    key_y,
    key_lbracket,
    key_rbracket,
    key_minus,
    key_space,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,

    /// Maps `Ctrl+<key>` to its standard ASCII/POSIX terminal control byte (`0x00..0x1F`).
    pub fn toCtrlByte(self: KeyCode) ?u8 {
        return switch (self) {
            .key_space, .key_2 => 0x00, // Ctrl+Space / Ctrl+@
            .key_a => 0x01,
            .key_b => 0x02,
            .key_c => 0x03,
            .key_d => 0x04,
            .key_e => 0x05,
            .key_f => 0x06,
            .key_g => 0x07,
            .key_h => 0x08,
            .key_i => 0x09,
            .key_j => 0x0A,
            .key_k => 0x0B,
            .key_l => 0x0C,
            .key_m => 0x0D,
            .key_n => 0x0E,
            .key_o => 0x0F,
            .key_p => 0x10,
            .key_q => 0x11,
            .key_r => 0x12,
            .key_s => 0x13,
            .key_t => 0x14,
            .key_u => 0x15,
            .key_v => 0x16,
            .key_w => 0x17,
            .key_x => 0x18,
            .key_y => 0x19,
            .key_z => 0x1A,
            .key_lbracket, .escape => 0x1B, // Ctrl+[ -> ESC
            .key_backslash => 0x1C, // Ctrl+\ -> FS (SIGQUIT)
            .key_rbracket => 0x1D, // Ctrl+] -> GS (tag jump in vim)
            .key_6 => 0x1E, // Ctrl+^ / Ctrl+6 -> RS (alternate file in vim)
            .key_minus, .key_slash => 0x1F, // Ctrl+_ / Ctrl+/ -> US (undo in emacs/zsh)
            else => null,
        };
    }
};

/// Discrete keyboard event with modifier flags captured during the frame.
pub const KeyEvent = extern struct {
    key: KeyCode = .none,
    shift: bool = false,
    cmd: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

// Host-side C-ABI callback signatures (always point to the Host executable's `.text` segment)
pub const HostPushScopeFn = *const fn (store: *anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) void;
pub const HostPopScopeFn = *const fn (store: *anyopaque) callconv(.c) void;
pub const HostResetScopesFn = *const fn (store: *anyopaque) callconv(.c) void;
pub const HostUseStateRawFn = *const fn (
    store: *anyopaque,
    key_ptr: [*]const u8,
    key_len: usize,
    size: usize,
    alignment_log2: u8,
    type_hash: u64,
    initialized_out: *bool,
) callconv(.c) [*]u8;
pub const HostRemoveStateFn = *const fn (store: *anyopaque, key_ptr: [*]const u8, key_len: usize) callconv(.c) bool;
pub const HostStateCountFn = *const fn (store: *const anyopaque) callconv(.c) usize;
pub const HostStateDigestFn = *const fn (store: *const anyopaque, excluded_type_hash: u64) callconv(.c) u64;

pub const HostWriteSnapshotFn = *const fn (snap: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void;
pub const HostReadSnapshotFn = *const fn (snap: *const anyopaque, len_out: *usize) callconv(.c) ?[*]const u8;

pub const HostGetClipboardFn = *const fn (buf_ptr: ?[*]u8, buf_cap: usize) callconv(.c) usize;
pub const HostSetClipboardFn = *const fn (ptr: [*]const u8, len: usize) callconv(.c) void;
pub const HostPickFolderFn = *const fn (buf_ptr: [*]u8, buf_cap: usize) callconv(.c) usize;
pub const HostWindowActionFn = *const fn (action: u32, x: f32, y: f32) callconv(.c) void;
pub const HostNewWindowFn = *const fn (workspace_ptr: ?[*]const u8, workspace_len: usize) callconv(.c) bool;
pub const HostWatchdogCtlFn = *const fn (action: u32, panic_ms: u32, warn_ms: u32, out_ptr: ?[*]u8, out_cap: usize) callconv(.c) usize;
pub const HostSyncNativeWidgetsFn = *const fn (
    host_ptr: *anyopaque,
    descs_ptr: ?[*]const graphics.NativeWidgetDesc,
    descs_len: usize,
    theme: *const graphics.ThemePalette,
) callconv(.c) void;
pub const HostReadNativeTextFn = *const fn (
    host_ptr: *anyopaque,
    wid: u64,
    out_ptr: [*]u8,
    out_cap: usize,
) callconv(.c) isize;
pub const HostReadNativeSelectionFn = *const fn (
    host_ptr: *anyopaque,
    wid: u64,
    cursor_out: *u32,
    anchor_out: *u32,
) callconv(.c) bool;
pub const HostMeasureNativeTextFn = *const fn (
    host_ptr: *anyopaque,
    role: u8,
    font_size: f32,
    text_ptr: ?[*]const u8,
    text_len: usize,
) callconv(.c) f32;
pub const AppDumpCrashRecoveryFn = *const fn (ctx: *PlatformContext, dir_ptr: [*]const u8, dir_len: usize) callconv(.c) usize;

/// Coarse render pipeline phase monitored by the background stall watchdog.
pub const WatchdogPhase = enum(u32) {
    idle = 0,
    events = 1,
    pass_input = 2,
    pass_paint = 3,
    next_drawable = 4,
    gpu_flush = 5,
    metal_present = 6,
    live_resize_tick = 7,

    pub fn name(self: WatchdogPhase) []const u8 {
        return switch (self) {
            .idle => "idle",
            .events => "events",
            .pass_input => "pass_input",
            .pass_paint => "pass_paint",
            .next_drawable => "next_drawable",
            .gpu_flush => "gpu_flush",
            .metal_present => "metal_present",
            .live_resize_tick => "live_resize_tick",
        };
    }

    pub fn fromRaw(raw: u32) WatchdogPhase {
        return switch (raw) {
            0 => .idle,
            1 => .events,
            2 => .pass_input,
            3 => .pass_paint,
            4 => .next_drawable,
            5 => .gpu_flush,
            6 => .metal_present,
            7 => .live_resize_tick,
            else => .idle,
        };
    }
};

/// Zero-allocation flight-recorder breadcrumbs updated in-place during UI/app execution
/// so a watchdog thread can capture rich app context mid-stall without allocating.
pub const CrashBreadcrumbs = extern struct {
    pub const FlagShowSidebar: u16 = 1 << 0;
    pub const FlagShowBottomPanel: u16 = 1 << 1;
    pub const FlagShowAgentPanel: u16 = 1 << 2;
    pub const FlagShowMinimap: u16 = 1 << 3;
    pub const FlagShowCommandPalette: u16 = 1 << 4;
    pub const FlagContextMenuOpen: u16 = 1 << 5;
    pub const FlagAgyActive: u16 = 1 << 6;
    pub const FlagGitBusy: u16 = 1 << 7;
    pub const FlagTaskRunning: u16 = 1 << 8;
    pub const FlagSupercompleteActive: u16 = 1 << 9;

    subphase_buf: [64]u8 = @splat(0),
    subphase_len: u8 = 0,
    ui_pass: u8 = 0,
    ui_id_depth: u8 = 0,
    ui_scope_depth: u8 = 0,
    ui_rect_count: u32 = 0,
    ui_top_widget_id: u64 = 0,
    ui_scope_prev_lens: [32]u8 = @splat(0),
    ui_scope_buf: [128]u8 = @splat(0),
    ui_scope_len: u8 = 0,
    ui_last_widget_buf: [64]u8 = @splat(0),
    ui_last_widget_len: u8 = 0,
    active_file_buf: [256]u8 = @splat(0),
    active_file_len: u16 = 0,
    active_buffer_bytes: u32 = 0,
    active_buffer_lines: u32 = 0,
    active_cursor_offset: u32 = 0,
    open_file_count: u16 = 0,
    dirty_buffer_count: u16 = 0,
    workspace_file_count: u32 = 0,
    active_pane: u8 = 0,
    pane_count: u8 = 1,
    active_sidebar_view: u8 = 0,
    _pad0: u8 = 0,
    app_flags: u16 = 0,
    subphase_enter_ns: u64 = 0,
    slowest_subphase_us: u32 = 0,
    slowest_subphase_len: u8 = 0,
    slowest_subphase_buf: [64]u8 = @splat(0),

    pub fn subphase(self: *const CrashBreadcrumbs) []const u8 {
        const n = @min(@as(usize, self.subphase_len), self.subphase_buf.len);
        return self.subphase_buf[0..n];
    }

    pub fn slowestSubphase(self: *const CrashBreadcrumbs) []const u8 {
        const n = @min(@as(usize, self.slowest_subphase_len), self.slowest_subphase_buf.len);
        return self.slowest_subphase_buf[0..n];
    }

    pub fn uiScope(self: *const CrashBreadcrumbs) []const u8 {
        const n = @min(@as(usize, self.ui_scope_len), self.ui_scope_buf.len);
        return self.ui_scope_buf[0..n];
    }

    pub fn uiLastWidget(self: *const CrashBreadcrumbs) []const u8 {
        const n = @min(@as(usize, self.ui_last_widget_len), self.ui_last_widget_buf.len);
        return self.ui_last_widget_buf[0..n];
    }

    pub fn activeFile(self: *const CrashBreadcrumbs) []const u8 {
        const n = @min(@as(usize, self.active_file_len), self.active_file_buf.len);
        return self.active_file_buf[0..n];
    }
};

/// Normalized mouse cursor shapes across the host platform boundary.
pub const CursorShape = enum(u8) {
    arrow = 0,
    pointing_hand,
    ibeam,
    resize_ew,
    resize_ns,
    crosshair,
    grab,
    grabbing,
    not_allowed,
};

pub const PlatformContext = extern struct {
    /// Opaque pointer to `.dylib`-owned runtime state (Skia fonts, GPU surfaces, caches, and active structs).
    state: ?*anyopaque = null,
    state_size: usize = 0,
    state_version: u64 = 0,

    /// Host-owned persistent `StateStore` (`*StateStore`) and `SnapshotBuffer` (`*SnapshotBuffer`).
    /// Survive across all `.dylib` reloads regardless of struct layout changes!
    state_store: ?*anyopaque = null,
    snapshot_buffer: ?*anyopaque = null,

    /// Host-provided C-ABI functions for `useState` hooks & JSON boundary snapshots
    host_push_scope: ?HostPushScopeFn = null,
    host_pop_scope: ?HostPopScopeFn = null,
    host_reset_scopes: ?HostResetScopesFn = null,
    host_use_state_raw: ?HostUseStateRawFn = null,
    host_remove_state: ?HostRemoveStateFn = null,
    host_state_count: ?HostStateCountFn = null,
    host_state_digest: ?HostStateDigestFn = null,
    host_write_snapshot: ?HostWriteSnapshotFn = null,
    host_read_snapshot: ?HostReadSnapshotFn = null,
    host_get_clipboard: ?HostGetClipboardFn = null,
    host_set_clipboard: ?HostSetClipboardFn = null,
    host_pick_folder: ?HostPickFolderFn = null,
    host_pick_file: ?HostPickFolderFn = null,
    host_save_file: ?HostPickFolderFn = null,
    host_window_action: ?HostWindowActionFn = null,
    host_new_window: ?HostNewWindowFn = null,
    host_watchdog_ctl: ?HostWatchdogCtlFn = null,

    /// Stable per-window identifier assigned by the native host (0 for primary window).
    window_id: u32 = 0,

    /// When true (e.g. a fresh `Cmd+N` window), the app opens without a folder rather than inheriting process CWD.
    start_empty_workspace: bool = false,

    /// Optional workspace path requested for this specific window instance on startup.
    initial_workspace_len: u16 = 0,
    initial_workspace_buf: [512]u8 = @splat(0),

    /// Authoritative workspace directory path currently open in this window (synced by EditorState).
    active_workspace_len: u16 = 0,
    active_workspace_buf: [512]u8 = @splat(0),

    /// Incremented every time the host reloads `libeditor_app.dylib`.
    reload_count: u32 = 0,

    /// Desired cursor shape set by widgets during `.input` pass
    cursor_shape: CursorShape = .arrow,

    /// Window dimensions and Retina scale factor
    width: f32 = 0,
    height: f32 = 0,
    dpi_scale: f32 = 1.0,
    is_fullscreen: bool = false,

    /// Mouse input state in logical window coordinates
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    scroll_dx: f32 = 0,
    scroll_dy: f32 = 0,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
    mouse_released: bool = false,
    mouse_click_count: u8 = 0,
    mouse_shift: bool = false,
    mouse_alt: bool = false,
    mouse_cmd: bool = false,
    mouse_ctrl: bool = false,
    right_mouse_down: bool = false,
    right_mouse_pressed: bool = false,
    right_mouse_released: bool = false,

    /// Per-frame keyboard events and UTF-8 typed text buffer
    key_events: [16]KeyEvent = @splat(.{}),
    key_event_count: u8 = 0,
    text_input_buf: [128]u8 = @splat(0),
    text_input_len: u8 = 0,

    /// Active text caret coordinates in logical window points (for macOS inline Emoji/IME popover positioning)
    ime_cursor_x: f32 = 120.0,
    ime_cursor_y: f32 = 120.0,
    ime_cursor_h: f32 = 20.0,
    editor_caret_x: f32 = 0.0,
    editor_caret_y: f32 = 0.0,
    has_editor_caret: bool = false,
    suppress_editor_nav_keys: bool = false,

    /// Counter of actual GPU paints performed
    frame_count: u64 = 0,

    /// Set to true by the host on first frame, window resize, or hot-reload.
    force_full_redraw: bool = true,

    /// Set to true by `app_tick` when an animation is active and continuous 60fps redraws are needed.
    needs_continuous_redraw: bool = false,

    /// Optional debug paint-flashing overlay drawn on the swapchain drawable (not baked into backbuffer)
    show_dirty_overlay: bool = false,
    last_dirty_rect: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },

    /// Skia handles for the current frame (persistent GPU backbuffer canvas)
    canvas: ?*c.sk_canvas_t = null,
    gr_context: ?*c.gr_direct_context_t = null,
    font_mgr: ?*c.sk_fontmgr_t = null,

    /// Dual-backend rendering mode and host-owned native widget bridge
    backend_mode: graphics.BackendMode = .skia,
    is_dark_mode: bool = true,
    native_widgets_active: bool = false,
    native_mouse_captured: bool = false,
    native_event_count: u8 = 0,
    native_host: ?*anyopaque = null,
    host_sync_native_widgets: ?HostSyncNativeWidgetsFn = null,
    host_read_native_text: ?HostReadNativeTextFn = null,
    host_read_native_selection: ?HostReadNativeSelectionFn = null,
    host_measure_native_text: ?HostMeasureNativeTextFn = null,
    native_events: [32]graphics.NativeWidgetEvent = @splat(.{}),
    sash_hit_rects: [16]graphics.RectData = @splat(.{}),
    sash_hit_count: u8 = 0,

    /// Microsecond phase profiling timings recorded for the current frame
    phase_input_us: u32 = 0,
    phase_paint_us: u32 = 0,

    /// TextCache telemetry updated at end of frame
    text_cache_lookups: usize = 0,
    text_cache_hits: usize = 0,
    text_cache_misses: usize = 0,
    text_cache_evictions: usize = 0,

    /// Trackpad or touch pinch-to-zoom magnification delta (`NSEventTypeMagnify`) for the current frame
    magnify_delta: f32 = 0,

    /// Touch & Mobile Safe-Area State (automatically enabled on iOS/Android; may be toggled for testing)
    is_touch_mode: bool = (builtin.os.tag == .ios or (builtin.os.tag == .linux and (builtin.abi == .android or builtin.abi == .androideabi))),
    touch_panning: bool = false,
    soft_keyboard_visible: bool = false,
    safe_area_top: f32 = 0,
    safe_area_bottom: f32 = 0,
    safe_area_left: f32 = 0,
    safe_area_right: f32 = 0,

    /// Render stall watchdog state (C-ABI `extern` fields accessed via `@atomicLoad`/`@atomicStore`)
    watchdog_phase: u32 = 0,
    watchdog_start_ms: u32 = 0,
    watchdog_heartbeat_seq: u32 = 0,
    watchdog_pause_depth: u32 = 0,
    watchdog_phase_start_ns: u64 = 0,
    watchdog_pause_start_ns: u64 = 0,
    watchdog_paused_ns: u64 = 0,
    watchdog_panic_ms: u32 = 1000,
    watchdog_warn_ms: u32 = 250,
    watchdog_slow_dumps: u32 = 0,
    breadcrumbs: CrashBreadcrumbs = .{},

    // Optional WASM Guest Bridge Hooks (used when hot-reloading a Wasm guest module)
    wasm_guest_active: bool = false,
    wasm_bridge_ctx: ?*anyopaque = null,
    wasm_on_command: ?*const fn (?*anyopaque, ?*anyopaque, u32, [*]const u8, usize, u64) callconv(.c) void = null,
    wasm_on_post_render: ?*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, u64) callconv(.c) void = null,
    wasm_push_event_ctx: ?*anyopaque = null,
    wasm_push_event: ?*const fn (?*anyopaque, u32, [*]const u8, usize) callconv(.c) void = null,
    wasm_render_transition: ?*const fn (?*anyopaque, ?*anyopaque, f32, f32, f32, u64) callconv(.c) bool = null,
    wasm_pad_sync_hash: u64 = 0,

    pub const ActionMinimizeWindow: u32 = 10;
    pub const ActionMaximizeWindow: u32 = 11;
    pub const ActionCloseWindow: u32 = 12;
    pub const ActionNewWindow: u32 = 20;
    pub const ActionShowSoftKeyboard: u32 = 100;
    pub const ActionHideSoftKeyboard: u32 = 101;
    pub const ActionToggleSoftKeyboard: u32 = 102;

    pub fn pushWasmEvent(self: *const PlatformContext, kind: u32, payload: []const u8) void {
        if (self.wasm_push_event) |fn_ptr| {
            fn_ptr(self.wasm_push_event_ctx, kind, payload.ptr, payload.len);
        }
    }

    // ========================================================================
    // Ergonomic Zig Methods for `.dylib` Plugin Code
    // ========================================================================

    pub fn clearFrameInput(self: *PlatformContext) void {
        self.scroll_dx = 0;
        self.scroll_dy = 0;
        self.magnify_delta = 0;
        self.mouse_click_count = 0;
        self.mouse_shift = false;
        self.mouse_alt = false;
        self.mouse_cmd = false;
        self.mouse_ctrl = false;
        self.key_event_count = 0;
        self.text_input_len = 0;
        self.mouse_pressed = false;
        self.mouse_released = false;
        self.right_mouse_pressed = false;
        self.right_mouse_released = false;
        self.native_event_count = 0;
        self.native_mouse_captured = false;
        if (!self.mouse_down) {
            self.touch_panning = false;
        }
    }

    pub fn bindNativeBackend(self: *PlatformContext, backend_ptr: *graphics.NativeWidgetBackend) void {
        self.native_host = backend_ptr;
        self.host_sync_native_widgets = &native_host.hostSyncNativeWidgetsImpl;
        self.host_read_native_text = &native_host.hostReadNativeTextImpl;
        self.host_read_native_selection = &native_host.hostReadNativeSelectionImpl;
        self.host_measure_native_text = &native_host.hostMeasureNativeTextImpl;
    }

    pub fn syncNativeWidgets(self: *PlatformContext, descs: []const graphics.NativeWidgetDesc, theme: graphics.ThemePalette) void {
        self.native_widgets_active = (descs.len > 0);
        const host_ptr = self.native_host orelse return;
        const sync_fn = self.host_sync_native_widgets orelse return;
        const ptr: ?[*]const graphics.NativeWidgetDesc = if (descs.len > 0) descs.ptr else null;
        var theme_copy = theme;
        sync_fn(host_ptr, ptr, descs.len, &theme_copy);
    }

    pub fn readNativeWidgetText(self: *const PlatformContext, wid: u64, out_buf: []u8) ?[]const u8 {
        const host_ptr = self.native_host orelse return null;
        const read_fn = self.host_read_native_text orelse return null;
        const n = read_fn(host_ptr, wid, out_buf.ptr, out_buf.len);
        if (n < 0) return null;
        return out_buf[0..@min(@as(usize, @intCast(n)), out_buf.len)];
    }

    pub fn readNativeWidgetSelection(self: *const PlatformContext, wid: u64) ?graphics.NativeWidgetSelection {
        const host_ptr = self.native_host orelse return null;
        const sel_fn = self.host_read_native_selection orelse return null;
        var cursor: u32 = 0;
        var anchor: u32 = 0;
        if (!sel_fn(host_ptr, wid, &cursor, &anchor)) return null;
        return .{ .cursor = cursor, .anchor = anchor };
    }

    pub fn measureNativeText(self: *const PlatformContext, role: graphics.FontRole, font_size: f32, text: []const u8) ?f32 {
        const host_ptr = self.native_host orelse return null;
        const measure_fn = self.host_measure_native_text orelse return null;
        const t_ptr: ?[*]const u8 = if (text.len > 0) text.ptr else null;
        const w = measure_fn(host_ptr, @backingInt(role), font_size, t_ptr, text.len);
        return if (w >= 0.0) w else null;
    }

    pub fn resetSashHitRects(self: *PlatformContext) void {
        self.sash_hit_count = 0;
    }

    pub fn registerSashHitRect(self: *PlatformContext, r: graphics.RectData) void {
        if (self.sash_hit_count < self.sash_hit_rects.len) {
            self.sash_hit_rects[self.sash_hit_count] = r;
            self.sash_hit_count += 1;
        }
    }

    pub fn hitTestSplitterSash(self: *const PlatformContext, x: f32, y: f32) bool {
        const n = @min(@as(usize, self.sash_hit_count), self.sash_hit_rects.len);
        for (self.sash_hit_rects[0..n]) |r| {
            if (x >= r.left and x <= r.right and y >= r.top and y <= r.bottom) return true;
        }
        return false;
    }

    pub fn pushNativeEvent(self: *PlatformContext, ev: graphics.NativeWidgetEvent) void {
        if (self.native_event_count < self.native_events.len) {
            self.native_events[self.native_event_count] = ev;
            self.native_event_count += 1;
        }
    }

    /// Consumes and removes the first queued native event matching `(wid, kind)` so
    /// multi-pass settle loops never double-fire a native widget event in the same frame.
    pub fn consumeNativeEvent(self: *PlatformContext, wid: u64, kind: graphics.NativeWidgetEventKind) ?graphics.NativeWidgetEvent {
        const count: usize = self.native_event_count;
        for (0..count) |i| {
            const ev = self.native_events[i];
            if (ev.wid == wid and ev.kind == kind) {
                var j = i;
                while (j + 1 < count) : (j += 1) {
                    self.native_events[j] = self.native_events[j + 1];
                }
                self.native_event_count -= 1;
                self.native_events[self.native_event_count] = .{};
                return ev;
            }
        }
        return null;
    }

    pub fn pushKeyEvent(self: *PlatformContext, ev: KeyEvent) void {
        if (self.key_event_count < self.key_events.len) {
            self.key_events[self.key_event_count] = ev;
            self.key_event_count += 1;
        }
    }

    pub fn pushTextInput(self: *PlatformContext, text: []const u8) void {
        for (text) |b| {
            // Ignore ASCII control chars (< 0x20) and DEL (0x7F); handled via KeyEvent
            if (b < 0x20 or b == 0x7f) continue;
            if (self.text_input_len < self.text_input_buf.len) {
                self.text_input_buf[self.text_input_len] = b;
                self.text_input_len += 1;
            }
        }
    }

    pub fn keyEvents(self: *const PlatformContext) []const KeyEvent {
        return self.key_events[0..self.key_event_count];
    }

    pub fn textInput(self: *const PlatformContext) []const u8 {
        return self.text_input_buf[0..self.text_input_len];
    }

    /// Bind a host-owned `StateStore` and `SnapshotBuffer` to this `PlatformContext`.
    pub fn bindHostStores(self: *PlatformContext, store: *StateStore, snap: *SnapshotBuffer) void {
        self.state_store = store;
        self.snapshot_buffer = snap;
        self.host_push_scope = &hostPushScopeImpl;
        self.host_pop_scope = &hostPopScopeImpl;
        self.host_reset_scopes = &hostResetScopesImpl;
        self.host_use_state_raw = &hostUseStateRawImpl;
        self.host_remove_state = &hostRemoveStateImpl;
        self.host_state_count = &hostStateCountImpl;
        self.host_state_digest = &hostStateDigestImpl;
        self.host_write_snapshot = &hostWriteSnapshotImpl;
        self.host_read_snapshot = &hostReadSnapshotImpl;
    }

    pub const WatchdogCtlQueryCrashDir: u32 = 0;
    pub const WatchdogCtlUpdateConfig: u32 = 1;
    pub const WatchdogCtlManualDump: u32 = 2;

    pub inline fn monotonicMs() u32 {
        return @truncate(objc.getMonotonicNs() / 1_000_000);
    }

    pub fn beginWatchdogPhase(self: *PlatformContext, phase: WatchdogPhase) void {
        @atomicStore(u32, &self.watchdog_phase, 0, .release);
        const now_ns = objc.getMonotonicNs();
        self.watchdog_phase_start_ns = now_ns;
        @atomicStore(u32, &self.watchdog_start_ms, @truncate(now_ns / 1_000_000), .release);
        _ = @atomicRmw(u32, &self.watchdog_heartbeat_seq, .Add, 1, .acq_rel);
        @atomicStore(u32, &self.watchdog_phase, @backingInt(phase), .release);
    }

    pub fn resetFrameSubphaseStats(self: *PlatformContext) void {
        self.breadcrumbs.slowest_subphase_us = 0;
        self.breadcrumbs.slowest_subphase_len = 0;
        self.breadcrumbs.subphase_enter_ns = 0;
    }

    fn recordCompletedSubphase(self: *PlatformContext, now_ns: u64) void {
        if (self.breadcrumbs.subphase_len == 0 or self.breadcrumbs.subphase_enter_ns == 0) return;
        if (@atomicLoad(u32, &self.watchdog_pause_depth, .acquire) > 0) return;
        const elapsed_us: u32 = @intCast(@min(@as(u64, std.math.maxInt(u32)), (now_ns -| self.breadcrumbs.subphase_enter_ns) / 1000));
        if (elapsed_us >= self.breadcrumbs.slowest_subphase_us) {
            const n = @min(@as(usize, self.breadcrumbs.subphase_len), self.breadcrumbs.subphase_buf.len);
            if (n > 0) {
                @memcpy(self.breadcrumbs.slowest_subphase_buf[0..n], self.breadcrumbs.subphase_buf[0..n]);
            }
            self.breadcrumbs.slowest_subphase_len = @intCast(n);
            self.breadcrumbs.slowest_subphase_us = elapsed_us;
        }
    }

    pub fn endWatchdogPhase(self: *PlatformContext) u64 {
        const now_ns = objc.getMonotonicNs();
        self.recordCompletedSubphase(now_ns);
        const elapsed_ns = now_ns -| self.watchdog_phase_start_ns;
        @atomicStore(u32, &self.watchdog_phase, 0, .release);
        _ = @atomicRmw(u32, &self.watchdog_heartbeat_seq, .Add, 1, .acq_rel);
        self.breadcrumbs.subphase_len = 0;
        self.breadcrumbs.subphase_enter_ns = 0;
        return elapsed_ns;
    }

    pub fn pauseWatchdog(self: *PlatformContext) void {
        const prev = @atomicRmw(u32, &self.watchdog_pause_depth, .Add, 1, .acq_rel);
        if (prev == 0) {
            self.watchdog_pause_start_ns = objc.getMonotonicNs();
        }
    }

    pub fn resumeWatchdog(self: *PlatformContext) void {
        const cur = @atomicLoad(u32, &self.watchdog_pause_depth, .acquire);
        if (cur == 0) return;
        const now_ns = objc.getMonotonicNs();
        if (cur == 1) {
            self.watchdog_paused_ns +%= (now_ns -| self.watchdog_pause_start_ns);
            if (self.breadcrumbs.subphase_enter_ns != 0) {
                self.breadcrumbs.subphase_enter_ns = now_ns;
            }
        }
        self.watchdog_phase_start_ns = now_ns;
        @atomicStore(u32, &self.watchdog_start_ms, @truncate(now_ns / 1_000_000), .release);
        _ = @atomicRmw(u32, &self.watchdog_heartbeat_seq, .Add, 1, .acq_rel);
        _ = @atomicRmw(u32, &self.watchdog_pause_depth, .Sub, 1, .acq_rel);
    }

    pub fn setWatchdogSubphase(self: *PlatformContext, label: []const u8) void {
        const now_ns = objc.getMonotonicNs();
        self.recordCompletedSubphase(now_ns);
        const n = @min(label.len, self.breadcrumbs.subphase_buf.len);
        if (n > 0) @memcpy(self.breadcrumbs.subphase_buf[0..n], label[0..n]);
        self.breadcrumbs.subphase_len = @intCast(n);
        self.breadcrumbs.subphase_enter_ns = if (n > 0) now_ns else 0;
    }

    pub fn recordUiWidget(self: *PlatformContext, wid: u64, raw_label: []const u8, id_depth: u8) void {
        self.breadcrumbs.ui_top_widget_id = wid;
        self.breadcrumbs.ui_id_depth = id_depth;
        const n = @min(raw_label.len, self.breadcrumbs.ui_last_widget_buf.len);
        if (n > 0) @memcpy(self.breadcrumbs.ui_last_widget_buf[0..n], raw_label[0..n]);
        self.breadcrumbs.ui_last_widget_len = @intCast(n);
    }

    pub fn setBreadcrumbActiveFile(self: *PlatformContext, path: []const u8) void {
        const n = @min(path.len, self.breadcrumbs.active_file_buf.len);
        if (n > 0) @memcpy(self.breadcrumbs.active_file_buf[0..n], path[0..n]);
        self.breadcrumbs.active_file_len = @intCast(n);
    }

    /// Push a hierarchical component scope (like a React component key or Dear ImGui `PushID`).
    pub fn pushScope(self: *PlatformContext, scope_name: []const u8) void {
        const depth = self.breadcrumbs.ui_scope_depth;
        const prev_len = self.breadcrumbs.ui_scope_len;
        if (depth < self.breadcrumbs.ui_scope_prev_lens.len) {
            self.breadcrumbs.ui_scope_prev_lens[depth] = prev_len;
        }
        self.breadcrumbs.ui_scope_depth +|= 1;

        var cur: usize = @min(@as(usize, prev_len), self.breadcrumbs.ui_scope_buf.len);
        if (cur > 0 and cur < self.breadcrumbs.ui_scope_buf.len and scope_name.len > 0) {
            self.breadcrumbs.ui_scope_buf[cur] = '/';
            cur += 1;
        }
        const avail = self.breadcrumbs.ui_scope_buf.len - cur;
        const n = @min(scope_name.len, avail);
        if (n > 0) {
            @memcpy(self.breadcrumbs.ui_scope_buf[cur .. cur + n], scope_name[0..n]);
            cur += n;
        }
        self.breadcrumbs.ui_scope_len = @intCast(cur);

        if (self.state_store) |store| {
            if (self.host_push_scope) |f| {
                f(store, scope_name.ptr, scope_name.len);
            }
        }
    }

    /// Pop the most recently pushed component scope.
    pub fn popScope(self: *PlatformContext) void {
        if (self.breadcrumbs.ui_scope_depth > 0) {
            self.breadcrumbs.ui_scope_depth -= 1;
            const depth = self.breadcrumbs.ui_scope_depth;
            if (depth < self.breadcrumbs.ui_scope_prev_lens.len) {
                self.breadcrumbs.ui_scope_len = self.breadcrumbs.ui_scope_prev_lens[depth];
            }
        }
        if (self.state_store) |store| {
            if (self.host_pop_scope) |f| {
                f(store);
            }
        }
    }

    /// Reset all component scopes (automatically called at the start of each pass).
    pub fn resetScopes(self: *PlatformContext) void {
        self.breadcrumbs.ui_scope_depth = 0;
        self.breadcrumbs.ui_scope_len = 0;
        if (self.state_store) |store| {
            if (self.host_reset_scopes) |f| {
                f(store);
            }
        }
    }

    /// React Fast Refresh-style `useState`: returns a zero-overhead `*T` pointer allocated in Host memory.
    /// - Survives `.dylib` hot-reloads.
    /// - If `T`'s type or struct fields change, automatically frees the old value and initializes `default`.
    pub fn useState(self: *PlatformContext, comptime T: type, key: []const u8, default: T) *T {
        comptime {
            if (T == []const u8 or T == []u8) {
                @compileError("Do not store raw []const u8 slices in useState (causes .rodata segfault on dlclose). Use platform.InlineString(N) instead.");
            }
        }
        const store = self.state_store orelse @panic("PlatformContext.state_store is not bound");
        const use_fn = self.host_use_state_raw orelse @panic("PlatformContext.host_use_state_raw is not bound");

        var initialized = false;
        const raw_ptr = use_fn(
            store,
            key.ptr,
            key.len,
            @sizeOf(T),
            @ctz(@as(usize, @alignOf(T))),
            comptime computeTypeHash(T),
            &initialized,
        );
        const typed_ptr: *T = @ptrCast(@alignCast(raw_ptr));
        if (!initialized) {
            typed_ptr.* = default;
        }
        return typed_ptr;
    }

    /// Removes a state key in the current scope from the Host KV map if present.
    pub fn removeState(self: *PlatformContext, key: []const u8) bool {
        if (self.state_store) |store| {
            if (self.host_remove_state) |f| {
                return f(store, key.ptr, key.len);
            }
        }
        return false;
    }

    /// Returns the number of live `useState` entries currently stored in the Host KV map.
    pub fn stateEntryCount(self: *const PlatformContext) usize {
        if (self.state_store) |store| {
            if (self.host_state_count) |f| {
                return f(store);
            }
        }
        return 0;
    }

    /// Computes a deterministic digest of all `StateStore` entries excluding `excluded_type_hash`.
    pub fn stateStoreDigestExcluding(self: *const PlatformContext, excluded_type_hash: u64) u64 {
        if (self.state_store) |store| {
            if (self.host_state_digest) |f| {
                return f(store, excluded_type_hash);
            }
        }
        return 0;
    }

    /// Triggers a native window host action (e.g. popup menu `1..3` or minimize/maximize/close `10..12` on Windows).
    pub fn triggerWindowAction(self: *const PlatformContext, action: u32, x: f32, y: f32) void {
        if (self.host_window_action) |fn_ptr| {
            fn_ptr(action, x, y);
        }
    }

    pub fn setInitialWorkspace(self: *PlatformContext, path: []const u8) void {
        const n = @min(path.len, self.initial_workspace_buf.len);
        if (n > 0) @memcpy(self.initial_workspace_buf[0..n], path[0..n]);
        self.initial_workspace_len = @intCast(n);
    }

    pub fn initialWorkspace(self: *const PlatformContext) []const u8 {
        const n = @min(@as(usize, self.initial_workspace_len), self.initial_workspace_buf.len);
        return self.initial_workspace_buf[0..n];
    }

    pub fn setActiveWorkspace(self: *PlatformContext, path: []const u8) void {
        const n = @min(path.len, self.active_workspace_buf.len);
        if (n > 0) @memcpy(self.active_workspace_buf[0..n], path[0..n]);
        self.active_workspace_len = @intCast(n);
    }

    pub fn activeWorkspace(self: *const PlatformContext) []const u8 {
        const n = @min(@as(usize, self.active_workspace_len), self.active_workspace_buf.len);
        return self.active_workspace_buf[0..n];
    }

    /// Requests the host to spawn a new independent window, optionally opening `workspace_path`.
    pub fn createNewWindow(self: *const PlatformContext, workspace_path: []const u8) bool {
        if (g_test_new_window_intercept) {
            g_test_new_window_count += 1;
            const n = @min(workspace_path.len, g_test_new_window_ws_buf.len);
            if (n > 0) @memcpy(g_test_new_window_ws_buf[0..n], workspace_path[0..n]);
            g_test_new_window_ws_len = n;
            return true;
        }
        if (self.host_new_window) |fn_ptr| {
            return fn_ptr(if (workspace_path.len > 0) workspace_path.ptr else null, workspace_path.len);
        }
        if (workspace_path.len == 0 and self.host_window_action != null) {
            self.triggerWindowAction(ActionNewWindow, 0, 0);
            return true;
        }
        return false;
    }

    /// Requests the host to close the current window.
    pub fn closeWindow(self: *const PlatformContext) void {
        self.triggerWindowAction(ActionCloseWindow, 0, 0);
    }

    /// Reads UTF-8 text from the native system clipboard into `buf`, returning the copied slice.
    pub fn getClipboardText(self: *const PlatformContext, buf: []u8) ?[]const u8 {
        const get_fn = self.host_get_clipboard orelse return null;
        if (buf.len == 0) return null;
        const n = get_fn(buf.ptr, buf.len);
        if (n == 0) return null;
        return buf[0..@min(n, buf.len)];
    }

    /// Reads arbitrarily large UTF-8 text from the native system clipboard by querying the exact
    /// byte length from the host and allocating the slice in `allocator` (e.g. `uic.arena`).
    pub fn getClipboardTextAlloc(self: *const PlatformContext, allocator: std.mem.Allocator) ?[]const u8 {
        const get_fn = self.host_get_clipboard orelse return null;
        const total_len = get_fn(null, 0);
        if (total_len == 0) return null;
        const buf = allocator.alloc(u8, total_len) catch return null;
        const copied = get_fn(buf.ptr, buf.len);
        if (copied == 0) return null;
        return buf[0..@min(copied, buf.len)];
    }

    /// Writes UTF-8 text to the native system clipboard.
    pub fn setClipboardText(self: *const PlatformContext, text: []const u8) bool {
        const set_fn = self.host_set_clipboard orelse return false;
        set_fn(text.ptr, text.len);
        return true;
    }

    /// Reads an image (screenshot `public.png` / `public.tiff` or copied image file `public.file-url`)
    /// from the native system clipboard (`NSPasteboard`) and allocates its bytes in `allocator`.
    pub fn getClipboardImageAlloc(self: *const PlatformContext, allocator: std.mem.Allocator) ?ClipboardImage {
        if (g_test_clipboard_image) |mock| {
            return .{
                .data = allocator.dupe(u8, mock.data) catch return null,
                .mime_type = allocator.dupe(u8, mock.mime_type) catch return null,
                .source_path = if (mock.source_path.len > 0) (allocator.dupe(u8, mock.source_path) catch return null) else "",
                .filename = allocator.dupe(u8, mock.filename) catch return null,
            };
        }
        if (self.host_get_clipboard == null) return null;
        if (comptime builtin.os.tag == .macos) {
            return readMacPasteboardImageAlloc(allocator);
        }
        if (comptime builtin.os.tag == .ios) {
            return readIosPasteboardImageAlloc(allocator);
        }
        return null;
    }

    /// Opens a native OS folder-picker modal dialog (e.g. `NSOpenPanel` on macOS) and copies
    /// the selected directory's UTF-8 path into `out_buf`. Returns `null` if cancelled or unsupported.
    pub fn pickFolder(self: *const PlatformContext, out_buf: []u8) ?[]const u8 {
        if (g_test_picked_folder) |mock_path| {
            if (out_buf.len == 0 or mock_path.len == 0) return null;
            const n = @min(mock_path.len, out_buf.len);
            @memcpy(out_buf[0..n], mock_path[0..n]);
            return out_buf[0..n];
        }
        const pick_fn = self.host_pick_folder orelse return null;
        if (out_buf.len == 0) return null;
        const n = pick_fn(out_buf.ptr, out_buf.len);
        if (n == 0) return null;
        return out_buf[0..@min(n, out_buf.len)];
    }

    /// Alias for `pickFolder`.
    pub fn pickFolderDialog(self: *const PlatformContext, buf: []u8) ?[]const u8 {
        return self.pickFolder(buf);
    }

    /// Opens a native OS file-open modal dialog (e.g. `NSOpenPanel` on macOS) and copies
    /// the selected file's UTF-8 path into `out_buf`. Returns `null` if cancelled or unsupported.
    pub fn pickFile(self: *const PlatformContext, out_buf: []u8) ?[]const u8 {
        if (g_test_picked_file) |mock_path| {
            if (out_buf.len == 0 or mock_path.len == 0) return null;
            const n = @min(mock_path.len, out_buf.len);
            @memcpy(out_buf[0..n], mock_path[0..n]);
            return out_buf[0..n];
        }
        const pick_fn = self.host_pick_file orelse return null;
        if (out_buf.len == 0) return null;
        const n = pick_fn(out_buf.ptr, out_buf.len);
        if (n == 0) return null;
        return out_buf[0..@min(n, out_buf.len)];
    }

    /// Alias for `pickFile`.
    pub fn pickFileDialog(self: *const PlatformContext, buf: []u8) ?[]const u8 {
        return self.pickFile(buf);
    }

    /// Opens a native OS file-save modal dialog (e.g. `NSSavePanel` on macOS) and copies
    /// the chosen destination UTF-8 path into `out_buf`. Returns `null` if cancelled or unsupported.
    pub fn saveFile(self: *const PlatformContext, out_buf: []u8) ?[]const u8 {
        if (g_test_saved_file) |mock_path| {
            if (out_buf.len == 0 or mock_path.len == 0) return null;
            const n = @min(mock_path.len, out_buf.len);
            @memcpy(out_buf[0..n], mock_path[0..n]);
            return out_buf[0..n];
        }
        const save_fn = self.host_save_file orelse return null;
        if (out_buf.len == 0) return null;
        const n = save_fn(out_buf.ptr, out_buf.len);
        if (n == 0) return null;
        return out_buf[0..@min(n, out_buf.len)];
    }

    /// Alias for `saveFile`.
    pub fn saveFileDialog(self: *const PlatformContext, buf: []u8) ?[]const u8 {
        return self.saveFile(buf);
    }

    /// Runs `pickFolder` while flushing queued input events before and after the blocking modal
    /// runloop and forcing a full redraw when dismissed.
    pub fn pickFolderModal(self: *PlatformContext, out_buf: []u8) ?[]const u8 {
        self.clearFrameInput();
        const res = self.pickFolder(out_buf);
        self.clearFrameInput();
        self.force_full_redraw = true;
        return res;
    }

    /// Runs `pickFile` while flushing queued input events before and after the blocking modal
    /// runloop and forcing a full redraw when dismissed.
    pub fn pickFileModal(self: *PlatformContext, out_buf: []u8) ?[]const u8 {
        self.clearFrameInput();
        const res = self.pickFile(out_buf);
        self.clearFrameInput();
        self.force_full_redraw = true;
        return res;
    }

    /// Runs `saveFile` while flushing queued input events before and after the blocking modal
    /// runloop and forcing a full redraw when dismissed.
    pub fn saveFileModal(self: *PlatformContext, out_buf: []u8) ?[]const u8 {
        self.clearFrameInput();
        const res = self.saveFile(out_buf);
        self.clearFrameInput();
        self.force_full_redraw = true;
        return res;
    }

    /// Serialize any Zig value `T` as JSON into the Host's reload-boundary snapshot buffer.
    /// Call this inside `app_before_reload` before the old `.dylib` is unloaded.
    pub fn saveSnapshotJson(self: *PlatformContext, allocator: std.mem.Allocator, value: anytype) !void {
        const snap = self.snapshot_buffer orelse return;
        const write_fn = self.host_write_snapshot orelse return;

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        try std.json.Stringify.value(value, .{}, &out.writer);
        const written = out.written();
        write_fn(snap, written.ptr, written.len);
    }

    /// Deserialize a Zig struct `T` from the Host's reload-boundary JSON buffer with
    /// `.ignore_unknown_fields = true` so added fields use their defaults and removed fields are ignored.
    pub fn loadSnapshotJson(self: *const PlatformContext, comptime T: type, allocator: std.mem.Allocator) ?T {
        const snap = self.snapshot_buffer orelse return null;
        const read_fn = self.host_read_snapshot orelse return null;

        var len: usize = 0;
        const ptr = read_fn(snap, &len) orelse return null;
        if (len == 0) return null;

        const parsed = std.json.parseFromSlice(
            T,
            allocator,
            ptr[0..len],
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch return null;
        defer parsed.deinit();
        return parsed.value;
    }
};

// ============================================================================
// Host-Side Callback Implementations
// ============================================================================

fn hostPushScopeImpl(store_opaque: *anyopaque, name_ptr: [*]const u8, name_len: usize) callconv(.c) void {
    const store: *StateStore = @ptrCast(@alignCast(store_opaque));
    store.pushScope(name_ptr[0..name_len]);
}

fn hostPopScopeImpl(store_opaque: *anyopaque) callconv(.c) void {
    const store: *StateStore = @ptrCast(@alignCast(store_opaque));
    store.popScope();
}

fn hostResetScopesImpl(store_opaque: *anyopaque) callconv(.c) void {
    const store: *StateStore = @ptrCast(@alignCast(store_opaque));
    store.resetScopes();
}

fn hostUseStateRawImpl(
    store_opaque: *anyopaque,
    key_ptr: [*]const u8,
    key_len: usize,
    size: usize,
    alignment_log2: u8,
    type_hash: u64,
    initialized_out: *bool,
) callconv(.c) [*]u8 {
    const store: *StateStore = @ptrCast(@alignCast(store_opaque));
    return store.getOrAllocRaw(key_ptr[0..key_len], size, alignment_log2, type_hash, initialized_out);
}

fn hostRemoveStateImpl(store_opaque: *anyopaque, key_ptr: [*]const u8, key_len: usize) callconv(.c) bool {
    const store: *StateStore = @ptrCast(@alignCast(store_opaque));
    return store.remove(key_ptr[0..key_len]);
}

fn hostStateCountImpl(store_opaque: *const anyopaque) callconv(.c) usize {
    const store: *const StateStore = @ptrCast(@alignCast(store_opaque));
    return store.count();
}

fn hostStateDigestImpl(store_opaque: *const anyopaque, excluded_type_hash: u64) callconv(.c) u64 {
    const store: *const StateStore = @ptrCast(@alignCast(store_opaque));
    return store.contentDigestExcludingType(excluded_type_hash);
}

fn hostWriteSnapshotImpl(snap_opaque: *anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
    const snap: *SnapshotBuffer = @ptrCast(@alignCast(snap_opaque));
    snap.write(ptr[0..len]);
}

fn hostReadSnapshotImpl(snap_opaque: *const anyopaque, len_out: *usize) callconv(.c) ?[*]const u8 {
    const snap: *const SnapshotBuffer = @ptrCast(@alignCast(snap_opaque));
    const s = snap.slice();
    len_out.* = s.len;
    return if (s.len > 0) s.ptr else null;
}

fn endsWithIgnoreCaseAscii(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

pub fn detectImageMimeFromPath(path: []const u8) ?[]const u8 {
    if (endsWithIgnoreCaseAscii(path, ".png")) return "image/png";
    if (endsWithIgnoreCaseAscii(path, ".jpg") or endsWithIgnoreCaseAscii(path, ".jpeg")) return "image/jpeg";
    if (endsWithIgnoreCaseAscii(path, ".webp")) return "image/webp";
    if (endsWithIgnoreCaseAscii(path, ".gif")) return "image/gif";
    if (endsWithIgnoreCaseAscii(path, ".bmp")) return "image/bmp";
    return null;
}

fn readDiskFileBytesAlloc(allocator: std.mem.Allocator, file_path: []const u8, max_bytes: usize) ?[]const u8 {
    if (file_path.len == 0 or file_path.len >= 500) return null;
    var path_z: [512:0]u8 = @splat(0);
    @memcpy(path_z[0..file_path.len], file_path);
    path_z[file_path.len] = 0;

    const sz = fs_util.regularFileSizeOnDisk(&path_z) orelse return null;
    if (sz == 0 or sz > max_bytes) return null;

    const fp = std.c.fopen(&path_z, "rb") orelse return null;
    defer _ = std.c.fclose(fp);

    const buf = allocator.alloc(u8, sz) catch return null;
    const n = std.c.fread(buf.ptr, 1, sz, fp);
    if (n == 0) return null;
    return buf[0..n];
}

fn readMacPasteboardImageAlloc(allocator: std.mem.Allocator) ?ClipboardImage {
    const max_image_bytes: usize = 20 * 1024 * 1024;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const NSPasteboard = objc.objc_getClass("NSPasteboard");
    if (NSPasteboard == null) return null;
    const pb = objc.msgSend0(NSPasteboard, objc.id, "generalPasteboard");
    if (pb == null) return null;

    // 1. Check if a file URL was copied in Finder (`public.file-url`).
    //    When any file is copied in Finder, macOS also places the file's generic Finder icon into
    //    `public.tiff`. Checking `public.file-url` first ensures we read the actual image file when
    //    an image file is copied, and return `null` (falling back to text paste) when a non-image
    //    file is copied in Finder.
    const file_url_str = objc.msgSend1(pb, objc.id, "stringForType:", objc.nsString("public.file-url"));
    if (file_url_str != null) {
        const NSURL = objc.objc_getClass("NSURL");
        if (NSURL != null) {
            const ns_url = objc.msgSend1(NSURL, objc.id, "URLFromPasteboard:", pb);
            if (ns_url != null) {
                const path_ns = objc.msgSend0(ns_url, objc.id, "path");
                if (path_ns != null) {
                    if (objc.msgSend0(path_ns, ?[*:0]const u8, "UTF8String")) |c_path| {
                        const path_slice = std.mem.span(c_path);
                        if (detectImageMimeFromPath(path_slice)) |mime| {
                            if (readDiskFileBytesAlloc(allocator, path_slice, max_image_bytes)) |file_bytes| {
                                const src_copy = allocator.dupe(u8, path_slice) catch return null;
                                const base = std.fs.path.basename(src_copy);
                                return .{
                                    .data = file_bytes,
                                    .mime_type = mime,
                                    .source_path = src_copy,
                                    .filename = if (base.len > 0) base else "image.png",
                                };
                            }
                        }
                    }
                }
            }
        }
        return null;
    }

    // 2. Direct PNG image data on `NSPasteboard` (`public.png` — macOS screenshots, browsers, Preview)
    const png_data = objc.msgSend1(pb, objc.id, "dataForType:", objc.nsString("public.png"));
    if (png_data != null) {
        const len = objc.msgSend0(png_data, usize, "length");
        const ptr = objc.msgSend0(png_data, ?[*]const u8, "bytes");
        if (len > 0 and len <= max_image_bytes and ptr != null) {
            const duped = allocator.dupe(u8, ptr.?[0..len]) catch return null;
            return .{
                .data = duped,
                .mime_type = "image/png",
                .source_path = "",
                .filename = "screenshot.png",
            };
        }
    }

    // 3. Direct JPEG image data on `NSPasteboard` (`public.jpeg`)
    const jpeg_data = objc.msgSend1(pb, objc.id, "dataForType:", objc.nsString("public.jpeg"));
    if (jpeg_data != null) {
        const len = objc.msgSend0(jpeg_data, usize, "length");
        const ptr = objc.msgSend0(jpeg_data, ?[*]const u8, "bytes");
        if (len > 0 and len <= max_image_bytes and ptr != null) {
            const duped = allocator.dupe(u8, ptr.?[0..len]) catch return null;
            return .{
                .data = duped,
                .mime_type = "image/jpeg",
                .source_path = "",
                .filename = "clipboard.jpg",
            };
        }
    }

    // 4. TIFF image data on `NSPasteboard` (`public.tiff`), converted to PNG via `NSBitmapImageRep`
    const tiff_data = objc.msgSend1(pb, objc.id, "dataForType:", objc.nsString("public.tiff"));
    if (tiff_data != null) {
        const NSBitmapImageRep = objc.objc_getClass("NSBitmapImageRep");
        const NSDictionary = objc.objc_getClass("NSDictionary");
        if (NSBitmapImageRep != null and NSDictionary != null) {
            const rep = objc.msgSend1(NSBitmapImageRep, objc.id, "imageRepWithData:", tiff_data);
            if (rep != null) {
                const empty_dict = objc.msgSend0(NSDictionary, objc.id, "dictionary");
                // NSBitmapImageFileTypePNG = 4
                const converted_png = objc.msgSend2(
                    rep,
                    objc.id,
                    "representationUsingType:properties:",
                    @as(usize, 4),
                    empty_dict,
                );
                if (converted_png != null) {
                    const len = objc.msgSend0(converted_png, usize, "length");
                    const ptr = objc.msgSend0(converted_png, ?[*]const u8, "bytes");
                    if (len > 0 and len <= max_image_bytes and ptr != null) {
                        const duped = allocator.dupe(u8, ptr.?[0..len]) catch return null;
                        return .{
                            .data = duped,
                            .mime_type = "image/png",
                            .source_path = "",
                            .filename = "screenshot.png",
                        };
                    }
                }
            }
        }
    }

    return null;
}

const ios_uikit = if (builtin.os.tag == .ios) struct {
    extern "c" fn UIImagePNGRepresentation(image: objc.id) objc.id;
} else struct {};

fn readIosPasteboardImageAlloc(allocator: std.mem.Allocator) ?ClipboardImage {
    if (comptime builtin.os.tag != .ios) return null;
    const max_image_bytes: usize = 20 * 1024 * 1024;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const UIPasteboard = objc.objc_getClass("UIPasteboard");
    if (UIPasteboard == null) return null;
    const pb = objc.msgSend0(UIPasteboard, objc.id, "generalPasteboard");
    if (pb == null) return null;
    if (!objc.msgSend0(pb, bool, "hasImages")) return null;

    const png_data = objc.msgSend1(pb, objc.id, "dataForPasteboardType:", objc.nsString("public.png"));
    if (png_data != null) {
        const len = objc.msgSend0(png_data, usize, "length");
        const ptr = objc.msgSend0(png_data, ?[*]const u8, "bytes");
        if (len > 0 and len <= max_image_bytes and ptr != null) {
            const duped = allocator.dupe(u8, ptr.?[0..len]) catch return null;
            return .{
                .data = duped,
                .mime_type = "image/png",
                .source_path = "",
                .filename = "screenshot.png",
            };
        }
    }

    const jpeg_data = objc.msgSend1(pb, objc.id, "dataForPasteboardType:", objc.nsString("public.jpeg"));
    if (jpeg_data != null) {
        const len = objc.msgSend0(jpeg_data, usize, "length");
        const ptr = objc.msgSend0(jpeg_data, ?[*]const u8, "bytes");
        if (len > 0 and len <= max_image_bytes and ptr != null) {
            const duped = allocator.dupe(u8, ptr.?[0..len]) catch return null;
            return .{
                .data = duped,
                .mime_type = "image/jpeg",
                .source_path = "",
                .filename = "clipboard.jpg",
            };
        }
    }

    const ui_img = objc.msgSend0(pb, objc.id, "image");
    if (ui_img != null) {
        const converted_png = ios_uikit.UIImagePNGRepresentation(ui_img);
        if (converted_png != null) {
            const len = objc.msgSend0(converted_png, usize, "length");
            const ptr = objc.msgSend0(converted_png, ?[*]const u8, "bytes");
            if (len > 0 and len <= max_image_bytes and ptr != null) {
                const duped = allocator.dupe(u8, ptr.?[0..len]) catch return null;
                return .{
                    .data = duped,
                    .mime_type = "image/png",
                    .source_path = "",
                    .filename = "screenshot.png",
                };
            }
        }
    }

    return null;
}

// ============================================================================
// Plugin `.dylib` Exported Lifecycle Signatures
// ============================================================================

pub const AppInitFn = *const fn (ctx: *PlatformContext) callconv(.c) void;
/// Optional hook called on the old `.dylib` right before `dlclose` to serialize global state to JSON
/// and release `.dylib`-owned Skia resources.
pub const AppBeforeReloadFn = *const fn (ctx: *PlatformContext) callconv(.c) void;
/// Hook called on the newly loaded `.dylib` right after `dlopen` to restore global state from JSON.
pub const AppOnReloadFn = *const fn (ctx: *PlatformContext) callconv(.c) void;
/// Returns `true` if any dirty region was painted into `ctx.canvas`, or `false` if the frame was a no-op.
pub const AppTickFn = *const fn (ctx: *PlatformContext) callconv(.c) bool;
pub const AppDeinitFn = *const fn (ctx: *PlatformContext) callconv(.c) void;

test "PlatformContext JSON boundary serialization tolerates added and removed struct fields" {
    var store = StateStore.init(std.testing.allocator);
    defer store.deinit();

    var snap = SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var ctx = PlatformContext{};
    ctx.bindHostStores(&store, &snap);

    const DocumentV1 = struct {
        zoom: f32 = 1.0,
        show_grid: bool = true,
        obsolete_flag: i32 = 99,
    };

    const DocumentV2 = struct {
        zoom: f32 = 1.0,
        show_grid: bool = true,
        // `obsolete_flag` removed, `author_tag` added with default value!
        new_feature_enabled: bool = true,
        default_rings: u32 = 6,
    };

    // Simulate app_before_reload saving DocumentV1
    const doc_v1 = DocumentV1{ .zoom = 1.75, .show_grid = false, .obsolete_flag = 123 };
    try ctx.saveSnapshotJson(std.testing.allocator, doc_v1);

    // Simulate app_on_reload loading into DocumentV2
    const doc_v2 = ctx.loadSnapshotJson(DocumentV2, std.testing.allocator).?;
    try std.testing.expectEqual(@as(f32, 1.75), doc_v2.zoom);
    try std.testing.expectEqual(false, doc_v2.show_grid);
    try std.testing.expectEqual(true, doc_v2.new_feature_enabled);
    try std.testing.expectEqual(@as(u32, 6), doc_v2.default_rings);
}

test "PlatformContext pickFolder, pickFile, saveFile headless hooks and CursorShape variants" {
    const ctx = PlatformContext{};
    var buf: [256]u8 = undefined;

    // Without hooks or test overrides, dialogs return null
    try std.testing.expect(ctx.pickFolder(&buf) == null);
    try std.testing.expect(ctx.pickFile(&buf) == null);
    try std.testing.expect(ctx.saveFile(&buf) == null);

    // Test setTestPickedFolder
    setTestPickedFolder("/tmp/workspace_dir");
    defer setTestPickedFolder(null);
    try std.testing.expectEqualStrings("/tmp/workspace_dir", ctx.pickFolder(&buf).?);
    try std.testing.expectEqualStrings("/tmp/workspace_dir", ctx.pickFolderDialog(&buf).?);

    // Test setTestPickedFile
    setTestPickedFile("/tmp/workspace_dir/board.kicad_pcb");
    defer setTestPickedFile(null);
    try std.testing.expectEqualStrings("/tmp/workspace_dir/board.kicad_pcb", ctx.pickFile(&buf).?);
    try std.testing.expectEqualStrings("/tmp/workspace_dir/board.kicad_pcb", ctx.pickFileDialog(&buf).?);

    // Test setTestSavedFile
    setTestSavedFile("/tmp/workspace_dir/export.dsn");
    defer setTestSavedFile(null);
    try std.testing.expectEqualStrings("/tmp/workspace_dir/export.dsn", ctx.saveFile(&buf).?);
    try std.testing.expectEqualStrings("/tmp/workspace_dir/export.dsn", ctx.saveFileDialog(&buf).?);

    // Verify all CursorShape enum variants
    const shapes = [_]CursorShape{
        .arrow,
        .pointing_hand,
        .ibeam,
        .resize_ew,
        .resize_ns,
        .crosshair,
        .grab,
        .grabbing,
        .not_allowed,
    };
    try std.testing.expectEqual(@as(usize, 9), shapes.len);
}

test "PlatformContext workspace metadata and createNewWindow capture" {
    var ctx = PlatformContext{ .window_id = 3, .start_empty_workspace = true };
    try std.testing.expectEqual(@as(u32, 3), ctx.window_id);
    try std.testing.expect(ctx.start_empty_workspace);
    try std.testing.expectEqualStrings("", ctx.initialWorkspace());
    try std.testing.expectEqualStrings("", ctx.activeWorkspace());

    ctx.setInitialWorkspace("/tmp/ws_init");
    ctx.setActiveWorkspace("/tmp/ws_active");
    try std.testing.expectEqualStrings("/tmp/ws_init", ctx.initialWorkspace());
    try std.testing.expectEqualStrings("/tmp/ws_active", ctx.activeWorkspace());

    ctx.setActiveWorkspace("");
    try std.testing.expectEqualStrings("", ctx.activeWorkspace());

    // Without host callback or test capture, createNewWindow returns false
    try std.testing.expect(!ctx.createNewWindow("/tmp/ws_new"));

    enableTestNewWindowCapture(true);
    defer enableTestNewWindowCapture(false);

    try std.testing.expect(ctx.createNewWindow(""));
    try std.testing.expectEqual(@as(usize, 1), getTestNewWindowCount());
    try std.testing.expectEqualStrings("", getLastTestNewWindowWorkspace());

    try std.testing.expect(ctx.createNewWindow("/tmp/another_ws"));
    try std.testing.expectEqual(@as(usize, 2), getTestNewWindowCount());
    try std.testing.expectEqualStrings("/tmp/another_ws", getLastTestNewWindowWorkspace());
}

test "PlatformContext watchdog phases, seqlock pause/resume, and scope breadcrumbs" {
    var store = StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var ctx = PlatformContext{};
    ctx.bindHostStores(&store, &snap);

    // 1. Hierarchical scope breadcrumbs push/pop/reset
    ctx.pushScope("workbench");
    try std.testing.expectEqualStrings("workbench", ctx.breadcrumbs.uiScope());
    ctx.pushScope("editor_pane");
    try std.testing.expectEqualStrings("workbench/editor_pane", ctx.breadcrumbs.uiScope());
    ctx.recordUiWidget(0x1234, "Save##toolbar", 2);
    try std.testing.expectEqualStrings("Save##toolbar", ctx.breadcrumbs.uiLastWidget());
    try std.testing.expectEqual(@as(u64, 0x1234), ctx.breadcrumbs.ui_top_widget_id);
    try std.testing.expectEqual(@as(u8, 2), ctx.breadcrumbs.ui_id_depth);
    ctx.popScope();
    try std.testing.expectEqualStrings("workbench", ctx.breadcrumbs.uiScope());
    ctx.resetScopes();
    try std.testing.expectEqualStrings("", ctx.breadcrumbs.uiScope());
    try std.testing.expectEqual(@as(u8, 0), ctx.breadcrumbs.ui_scope_depth);

    // 2. Watchdog phase transitions & heartbeat seqlock
    try std.testing.expectEqual(@as(u32, 0), ctx.watchdog_phase);
    const seq0 = ctx.watchdog_heartbeat_seq;
    ctx.beginWatchdogPhase(.pass_input);
    ctx.setWatchdogSubphase("poll:git");
    try std.testing.expectEqual(@backingInt(WatchdogPhase.pass_input), ctx.watchdog_phase);
    try std.testing.expectEqualStrings("pass_input", WatchdogPhase.fromRaw(ctx.watchdog_phase).name());
    try std.testing.expectEqualStrings("poll:git", ctx.breadcrumbs.subphase());
    try std.testing.expectEqual(seq0 + 1, ctx.watchdog_heartbeat_seq);

    // 3. Pause / resume updates heartbeat and refreshes start timestamp before clearing pause depth
    ctx.watchdog_start_ms -%= 5000;
    const stale_start = ctx.watchdog_start_ms;
    ctx.pauseWatchdog();
    try std.testing.expectEqual(@as(u32, 1), ctx.watchdog_pause_depth);
    ctx.resumeWatchdog();
    try std.testing.expectEqual(@as(u32, 0), ctx.watchdog_pause_depth);
    try std.testing.expect(ctx.watchdog_start_ms != stale_start);
    try std.testing.expectEqual(seq0 + 2, ctx.watchdog_heartbeat_seq);

    // Underflow guard when resume called at 0
    ctx.resumeWatchdog();
    try std.testing.expectEqual(@as(u32, 0), ctx.watchdog_pause_depth);

    _ = ctx.endWatchdogPhase();
    try std.testing.expectEqual(@as(u32, 0), ctx.watchdog_phase);
    try std.testing.expectEqualStrings("", ctx.breadcrumbs.subphase());
}
