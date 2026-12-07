//! Fixed-Width Pointer-Free Wire Protocol for Wasm Guest <-> Native Host Communication (`src/platform/wasm_protocol.zig`).
//!
//! All structs use explicit `u8`/`u16`/`u32`/`u64`/`f32` `extern struct` fields so
//! 64-bit native hosts (`aarch64-ios`, `aarch64-macos`, `aarch64-linux-android`, `x86_64`)
//! and 32-bit `wasm32-wasi` guests share exact binary layouts.

const std = @import("std");
const skia = @import("skia");

pub const SkiaCmdOp = skia.wasm_cmd.SkiaCmdOp;
pub const PathVerb = skia.wasm_cmd.PathVerb;
pub const PackedPaint = skia.wasm_cmd.PackedPaint;

pub const DEFAULT_SYNC_PORT: u16 = 4949;
pub const MAGIC_APP_WASM = "ZWHM".*;
pub const MAGIC_PLUGIN_WASM = "ZWPL".*;
pub const MAX_SYNC_PAYLOAD_BYTES: u32 = 32 * 1024 * 1024;

pub const WasmKeyEvent = extern struct {
    key: u8 = 0,
    shift: u8 = 0,
    cmd: u8 = 0,
    alt: u8 = 0,
    ctrl: u8 = 0,
    _pad: [3]u8 = @splat(0),
};

pub const WasmFramePacket = extern struct {
    width: f32 = 0,
    height: f32 = 0,
    dpi_scale: f32 = 1.0,
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    scroll_dx: f32 = 0,
    scroll_dy: f32 = 0,
    magnify_delta: f32 = 0,
    safe_area_top: f32 = 0,
    safe_area_bottom: f32 = 0,
    safe_area_left: f32 = 0,
    safe_area_right: f32 = 0,

    window_id: u32 = 0,
    reload_count: u32 = 0,

    is_fullscreen: u8 = 0,
    is_touch_mode: u8 = 0,
    soft_keyboard_visible: u8 = 0,
    start_empty_workspace: u8 = 0,
    force_full_redraw: u8 = 1,
    show_dirty_overlay: u8 = 0,
    mouse_down: u8 = 0,
    mouse_pressed: u8 = 0,
    mouse_released: u8 = 0,
    mouse_click_count: u8 = 0,
    mouse_shift: u8 = 0,
    mouse_alt: u8 = 0,
    mouse_cmd: u8 = 0,
    mouse_ctrl: u8 = 0,
    right_mouse_down: u8 = 0,
    right_mouse_pressed: u8 = 0,
    right_mouse_released: u8 = 0,
    touch_panning: u8 = 0,
    key_event_count: u8 = 0,
    text_input_len: u8 = 0,

    initial_workspace_len: u16 = 0,
    _pad0: u16 = 0,

    key_events: [16]WasmKeyEvent = @splat(.{}),
    text_input_buf: [128]u8 = @splat(0),
    initial_workspace_buf: [512]u8 = @splat(0),
};

pub const SoftKeyboardReq = enum(u8) {
    none = 0,
    show = 1,
    hide = 2,
    toggle = 3,
};

pub const WasmFrameOutput = extern struct {
    has_dirty_rect: u8 = 0,
    needs_continuous_redraw: u8 = 0,
    soft_keyboard_req: u8 = 0,
    cursor_shape: u8 = 0,
    damage_count: u8 = 0,
    _pad0: u8 = 0,
    active_workspace_len: u16 = 0,

    window_action: u32 = 0,
    cmd_buf_ptr: u32 = 0,
    cmd_buf_len: u32 = 0,
    phase_input_us: u32 = 0,
    phase_paint_us: u32 = 0,
    text_cache_lookups: u32 = 0,
    text_cache_hits: u32 = 0,
    text_cache_misses: u32 = 0,
    text_cache_evictions: u32 = 0,

    ime_cursor_x: f32 = 120.0,
    ime_cursor_y: f32 = 120.0,
    ime_cursor_h: f32 = 20.0,
    _pad1: f32 = 0,

    dirty_rect: [4]f32 = @splat(0),
    damage_rects: [8][4]f32 = @splat(@splat(0)),
    active_workspace_buf: [512]u8 = @splat(0),
};

pub const WASM_PLUGIN_MANIFEST_VERSION: u32 = 1;

pub const WasmPluginManifest = extern struct {
    api_version: u32 = WASM_PLUGIN_MANIFEST_VERSION,
    capabilities: u32 = 0,
    id_ptr: u32 = 0,
    id_len: u32 = 0,
    display_name_ptr: u32 = 0,
    display_name_len: u32 = 0,
    version_ptr: u32 = 0,
    version_len: u32 = 0,
    sidebar_title_ptr: u32 = 0,
    sidebar_title_len: u32 = 0,
    bottom_tab_title_ptr: u32 = 0,
    bottom_tab_title_len: u32 = 0,
    debug_extensions_ptr: u32 = 0,
    debug_extensions_len: u32 = 0,

    sidebar_icon: u8 = 0,
    has_init: u8 = 0,
    has_before_reload: u8 = 0,
    has_on_reload: u8 = 0,
    has_deinit: u8 = 0,
    has_on_poll_io: u8 = 0,
    has_on_command: u8 = 0,
    has_on_buffer_open: u8 = 0,
    has_on_buffer_edit: u8 = 0,
    has_on_buffer_save: u8 = 0,
    has_render_sidebar: u8 = 0,
    has_render_bottom_panel: u8 = 0,
    has_render_bottom_panel_header: u8 = 0,
    has_render_status_bar: u8 = 0,
    has_render_special_buffer: u8 = 0,
    has_special_buffer_mode_info: u8 = 0,
};

pub const WasmBufferInfoHeader = extern struct {
    buffer_id: u32 = 0,
    line_count: u32 = 1,
    cursor_offset: u32 = 0,
    selection_anchor: u32 = 0,
    cursor_line: u32 = 0,
    cursor_col: u32 = 0,
    edit_version: u32 = 0,
    is_dirty: u8 = 0,
    _pad: [3]u8 = @splat(0),
    file_path_len: u32 = 0,
    text_len: u32 = 0,
};

pub const WasmVirtualRange = extern struct {
    first: u32 = 0,
    end: u32 = 0,
    top_spacer_h: f32 = 0,
    bottom_spacer_h: f32 = 0,
};

pub const WasmCompletionItem = extern struct {
    label_ptr: u32 = 0,
    label_len: u32 = 0,
    detail_ptr: u32 = 0,
    detail_len: u32 = 0,
    insert_ptr: u32 = 0,
    insert_len: u32 = 0,
    kind: u8 = 0,
    _pad: u8 = 0,
    replace_prefix_len: u16 = 0,
};

pub const WasmDebugVirtualText = extern struct {
    line_1based: u32 = 0,
    text_ptr: u32 = 0,
    text_len: u32 = 0,
};

pub const WasmDebugVar = extern struct {
    name_ptr: u32 = 0,
    name_len: u32 = 0,
    value_ptr: u32 = 0,
    value_len: u32 = 0,
    type_name_ptr: u32 = 0,
    type_name_len: u32 = 0,
    is_arg: u8 = 0,
    is_global: u8 = 0,
    changed: u8 = 0,
    _pad: u8 = 0,
};

pub const WasmBreakpointRec = extern struct {
    line: u32 = 1,
    hit_count: u32 = 0,
    enabled: u8 = 1,
    _pad: u8 = 0,
    path_len: u16 = 0,
};

pub const WasmGitStatusHdr = extern struct {
    is_busy: u8 = 0,
    flags: u8 = 0, // bit 0: has_more_commits, bit 1: loading_more_commits
    branch_len: u16 = 0,
    file_count: u32 = 0,
    commit_count: u32 = 0,
};

pub const WasmGitFileRec = extern struct {
    status: u8 = 'M',
    staged: u8 = 0,
    unstaged: u8 = 0,
    untracked: u8 = 0,
    path_len: u16 = 0,
    _pad: u16 = 0,
};

pub const WasmGitCommitRec = extern struct {
    files_changed: u16 = 0,
    hash_len: u8 = 0,
    flags: u8 = 0, // bit 0: files_loaded, bit 1: files_loading
    subject_len: u16 = 0,
    rel_time_len: u16 = 0,
    file_count: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(WasmKeyEvent) == 8);
    std.debug.assert(@sizeOf(WasmFramePacket) == 848);
    std.debug.assert(@sizeOf(WasmFrameOutput) == 716);
    std.debug.assert(@sizeOf(WasmPluginManifest) == 72);
    std.debug.assert(@sizeOf(WasmBufferInfoHeader) == 40);
    std.debug.assert(@sizeOf(WasmVirtualRange) == 16);
    std.debug.assert(@sizeOf(WasmCompletionItem) == 28);
    std.debug.assert(@sizeOf(WasmDebugVirtualText) == 12);
    std.debug.assert(@sizeOf(WasmDebugVar) == 28);
    std.debug.assert(@sizeOf(WasmBreakpointRec) == 12);
    std.debug.assert(@sizeOf(WasmGitStatusHdr) == 12);
    std.debug.assert(@sizeOf(WasmGitFileRec) == 8);
    std.debug.assert(@sizeOf(WasmGitCommitRec) == 12);
}
