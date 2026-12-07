//! Wasm32-WASI Guest Bridge for `EditorPluginV1` (`src/platform/wasm_plugin_guest.zig`).
//!
//! When `plugin_sdk.exportEditorPlugin(spec)` is compiled for `wasm32-wasi`, this module
//! generates the flat `"wasm_plugin_*"` Wasm exports and routes `EditorHostApiV1` +
//! `PluginUiApiV1` calls through `"lightning_plugin"` host imports, backed by:
//!   - A 256 KB per-frame guest bump arena (plus C-allocator overflow slices freed per hook)
//!   - A 32-slot host-synced `useState` cache (`wp_use_state_load` / `wp_use_state_save`)
//!   - Fixed-width pointer-free wire marshaling across the 32-bit Wasm / 64-bit host boundary

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("plugin_abi.zig");
const wp = @import("wasm_protocol.zig");

const is_wasm = builtin.cpu.arch.isWasm();

const host_imp = if (is_wasm) struct {
    // Frame State Sync (`useState` slots synced to host `StateStore`)
    extern "lightning_plugin" fn wp_use_state_load(key_ptr: u32, key_len: u32, size: u32, align_log2: u32, type_hash: u64, dst_ptr: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_use_state_save(key_ptr: u32, key_len: u32, size: u32, align_log2: u32, type_hash: u64, src_ptr: u32) callconv(.c) void;

    // Buffer & Editor Host Services
    extern "lightning_plugin" fn wp_get_active_buffer(hdr_ptr: u32, path_ptr: u32, path_cap: u32, text_ptr: u32, text_cap: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_read_active_buffer_text(dst_ptr: u32, dst_cap: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_get_line_range(buffer_id: u32, line_idx: u32, out_start_ptr: u32, out_end_ptr: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_offset_to_line_col(buffer_id: u32, offset: u32, out_line_ptr: u32, out_col_ptr: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_replace_buffer_range(buffer_id: u32, start: u32, end: u32, text_ptr: u32, text_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_set_cursor_and_scroll(buffer_id: u32, cursor: u32, anchor: u32) callconv(.c) void;

    extern "lightning_plugin" fn wp_register_command(id_ptr: u32, id_len: u32, title_ptr: u32, title_len: u32, cat_ptr: u32, cat_len: u32, hint_ptr: u32, hint_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_set_completions(buffer_id: u32, cursor_offset: u32, items_ptr: u32, item_count: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_open_waveform_preview(vcd_ptr: u32, vcd_len: u32, split: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_open_pdf_preview(path_ptr: u32, path_len: u32, bytes_ptr: u32, bytes_len: u32, split: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_open_git_diff(path_ptr: u32, path_len: u32, sha_ptr: u32, sha_len: u32, staged: u32, split: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_open_file_path(path_ptr: u32, path_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_get_workspace_root(dst_ptr: u32, dst_cap: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_sync_workspace_git(save_dirty: u32, reload: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_get_git_status(buf_ptr: u32, buf_cap: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_git_action(action: u32, str_ptr: u32, str_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_run_terminal_command(cmd_ptr: u32, cmd_len: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_toggle_bottom_panel() callconv(.c) void;
    extern "lightning_plugin" fn wp_set_status_notice(msg_ptr: u32, msg_len: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_request_continuous_redraw() callconv(.c) void;

    extern "lightning_plugin" fn wp_toggle_breakpoint(path_ptr: u32, path_len: u32, line_1based: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_clear_breakpoints() callconv(.c) void;
    extern "lightning_plugin" fn wp_get_breakpoints(buf_ptr: u32, buf_cap: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_set_breakpoint_enabled(index: u32, enabled: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_remove_breakpoint_at(index: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_set_debug_location(active: u32, paused: u32, path_ptr: u32, path_len: u32, line_1based: u32, jump: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_open_special_buffer(kind: u32, split: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_set_debug_virtual_texts(path_ptr: u32, path_len: u32, items_ptr: u32, count: u32) callconv(.c) void;

    extern "lightning_plugin" fn wp_set_debug_vars(items_ptr: u32, count: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_get_debug_hover_expr(dst_ptr: u32, dst_cap: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_set_debug_hover_result(expr_ptr: u32, expr_len: u32, val_ptr: u32, val_len: u32, type_ptr: u32, type_len: u32) callconv(.c) void;

    // Two-Phase UI Toolkit (`PluginUiApiV1`)
    extern "lightning_plugin" fn wp_ui_get_pass() callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_begin_column(w: f32, h: f32, pad: f32, gap: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_begin_row(w: f32, h: f32, pad: f32, gap: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_end_box() callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_begin_scroll_panel(id_ptr: u32, id_len: u32, w: f32, h: f32, pad: f32, gap: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_end_scroll_panel() callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_spacer(w: f32, h: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_divider() callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_push_id(id_ptr: u32, id_len: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_pop_id() callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_label(text_ptr: u32, text_len: u32, style: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_button(lbl_ptr: u32, lbl_len: u32, w: f32, h: f32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_toolbar_icon_btn(lbl_ptr: u32, lbl_len: u32, icon: u32, w: f32, h: f32, enabled: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_dropdown_select(lbl_ptr: u32, lbl_len: u32, disp_ptr: u32, disp_len: u32, w: f32, h: f32, active_border: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_reserve_dropdown_overlay(height: f32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_begin_dropdown_overlay() callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_end_dropdown_overlay() callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_collapsible_section(lbl_ptr: u32, lbl_len: u32, expanded_ptr: u32, badge_ptr: u32, badge_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_collapsible_section_with_action(lbl_ptr: u32, lbl_len: u32, expanded_ptr: u32, badge_ptr: u32, badge_len: u32, act_ptr: u32, act_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_tree_folder_node(lbl_ptr: u32, lbl_len: u32, indent_level: u32, expanded_ptr: u32, meta_ptr: u32, meta_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_chip(lbl_ptr: u32, lbl_len: u32, active: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_list_item(lbl_ptr: u32, lbl_len: u32, meta_ptr: u32, meta_len: u32, selected: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_list_item_ex(lbl_ptr: u32, lbl_len: u32, meta_ptr: u32, meta_len: u32, icon_ptr: u32, icon_len: u32, act1_ptr: u32, act1_len: u32, act2_ptr: u32, act2_len: u32, indent_level: u32, selected: u32, accent_kind: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_text_field(id_ptr: u32, id_len: u32, buf_ptr: u32, len_ptr: u32, cap: u32, ph_ptr: u32, ph_len: u32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_text_area(id_ptr: u32, id_len: u32, buf_ptr: u32, len_ptr: u32, cap: u32, ph_ptr: u32, ph_len: u32, height: f32) callconv(.c) u32;
    extern "lightning_plugin" fn wp_ui_markdown(src_ptr: u32, src_len: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_waveform_view(id_ptr: u32, id_len: u32, vcd_ptr: u32, vcd_len: u32, height: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_pdf_view(id_ptr: u32, id_len: u32, path_ptr: u32, path_len: u32, bytes_ptr: u32, bytes_len: u32, height: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_compute_virtual_range(item_count: u32, item_step_y: f32, overscan: u32, out_ptr: u32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_ring_gauge(lbl_ptr: u32, lbl_len: u32, val_ptr: u32, val_len: u32, ratio: f32, accent_kind: u32, diameter: f32) callconv(.c) void;
    extern "lightning_plugin" fn wp_ui_progress_bar(ratio: f32, accent_kind: u32, width: f32, height: f32) callconv(.c) void;
} else struct {};

inline fn sPtr(s: abi.AbiSlice) u32 {
    return if (s.ptr) |p| @intCast(@intFromPtr(p)) else 0;
}

inline fn sLen(s: abi.AbiSlice) u32 {
    return @intCast(s.len);
}

inline fn pAddr(p: anytype) u32 {
    return @intCast(@intFromPtr(p));
}

const MaxOverflowAllocs = 32;
const OverflowSlice = struct {
    ptr: [*]u8,
    len: usize,
    alignment: u8,
};

var g_frame_arena_buf: [256 * 1024]u8 align(16) = undefined;
var g_frame_arena_used: usize = 0;
var g_overflow_allocs: [MaxOverflowAllocs]OverflowSlice = undefined;
var g_overflow_count: usize = 0;

var g_probe_path_buf: [1024]u8 = undefined;
var g_probe_text_buf: [65536]u8 = undefined;
var g_input_buf: ?[*]u8 = null;
var g_input_buf_cap: usize = 0;
var g_dummy_host: u8 = 0;

fn resetFrameArena() void {
    g_frame_arena_used = 0;
    for (g_overflow_allocs[0..g_overflow_count]) |ov| {
        std.heap.c_allocator.rawFree(ov.ptr[0..ov.len], @fromBackingInt(@intCast(ov.alignment)), @returnAddress());
    }
    g_overflow_count = 0;
}

fn frameAllocBytes(size: usize, alignment_log2: u8) ?[*]u8 {
    if (size == 0) return &g_frame_arena_buf;
    const align_log2: u8 = @min(alignment_log2, 4);
    const align_val: usize = @as(usize, 1) << @intCast(align_log2);
    const mask = align_val - 1;
    const aligned_off = (g_frame_arena_used + mask) & ~mask;
    if (aligned_off + size <= g_frame_arena_buf.len) {
        g_frame_arena_used = aligned_off + size;
        return @ptrCast(&g_frame_arena_buf[aligned_off]);
    }
    if (g_overflow_count < MaxOverflowAllocs) {
        const ptr = std.heap.c_allocator.rawAlloc(size, @fromBackingInt(@intCast(align_log2)), @returnAddress()) orelse return null;
        g_overflow_allocs[g_overflow_count] = .{ .ptr = ptr, .len = size, .alignment = align_log2 };
        g_overflow_count += 1;
        return ptr;
    }
    return null;
}

fn hostFrameAlloc(_: *anyopaque, size: usize, alignment_log2: u8) callconv(.c) ?[*]u8 {
    return frameAllocBytes(size, alignment_log2);
}

const MaxStateSlots = 32;
const StateSlot = struct {
    active: bool = false,
    key_buf: [64]u8 = @splat(0),
    key_len: u16 = 0,
    align_log2: u8 = 0,
    size: usize = 0,
    type_hash: u64 = 0,
    guest_ptr: ?[*]u8 = null,
};
var g_state_slots: [MaxStateSlots]StateSlot = @splat(.{});
var g_state_slot_count: usize = 0;

fn flushStateSlots() void {
    if (!comptime is_wasm) return;
    for (g_state_slots[0..g_state_slot_count]) |*slot| {
        if (!slot.active) continue;
        const gp = slot.guest_ptr orelse continue;
        host_imp.wp_use_state_save(
            pAddr(&slot.key_buf),
            slot.key_len,
            @intCast(slot.size),
            slot.align_log2,
            slot.type_hash,
            pAddr(gp),
        );
    }
}

fn hostUseStateRaw(
    _: *anyopaque,
    key: abi.AbiSlice,
    size: usize,
    alignment_log2: u8,
    type_hash: u64,
    initialized_out: *bool,
) callconv(.c) [*]u8 {
    if (!comptime is_wasm) unreachable;
    const key_slice = key.toZig();
    const klen: usize = @min(key_slice.len, 64);
    for (g_state_slots[0..g_state_slot_count]) |*slot| {
        if (slot.active and slot.key_len == klen and slot.type_hash == type_hash and slot.size == size and
            std.mem.eql(u8, slot.key_buf[0..slot.key_len], key_slice[0..klen]))
        {
            initialized_out.* = true;
            return slot.guest_ptr.?;
        }
    }
    const alloc_size = @max(size, 1);
    const raw_ptr = std.heap.c_allocator.rawAlloc(alloc_size, @fromBackingInt(@intCast(alignment_log2)), @returnAddress()) orelse
        @panic("wasm plugin useState OOM");
    @memset(raw_ptr[0..alloc_size], 0);

    const loaded = host_imp.wp_use_state_load(
        sPtr(key),
        sLen(key),
        @intCast(size),
        alignment_log2,
        type_hash,
        pAddr(raw_ptr),
    );
    initialized_out.* = (loaded != 0);

    if (g_state_slot_count < MaxStateSlots) {
        var slot = &g_state_slots[g_state_slot_count];
        g_state_slot_count += 1;
        slot.active = true;
        if (klen > 0) @memcpy(slot.key_buf[0..klen], key_slice[0..klen]);
        slot.key_len = @intCast(klen);
        slot.align_log2 = alignment_log2;
        slot.size = size;
        slot.type_hash = type_hash;
        slot.guest_ptr = raw_ptr;
    }
    return raw_ptr;
}

fn frameDupe(bytes: []const u8) []const u8 {
    if (bytes.len == 0) return "";
    const ptr = frameAllocBytes(bytes.len, 0) orelse return "";
    @memcpy(ptr[0..bytes.len], bytes);
    return ptr[0..bytes.len];
}

fn hostGetActiveBuffer(_: *anyopaque, out: *abi.BufferInfoV1) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    var hdr: wp.WasmBufferInfoHeader = .{};
    if (host_imp.wp_get_active_buffer(
        pAddr(&hdr),
        pAddr(&g_probe_path_buf),
        g_probe_path_buf.len,
        pAddr(&g_probe_text_buf),
        g_probe_text_buf.len,
    ) == 0) {
        return false;
    }

    const path_len = @min(@as(usize, hdr.file_path_len), g_probe_path_buf.len);
    const duped_path = frameDupe(g_probe_path_buf[0..path_len]);

    var duped_text: []const u8 = "";
    if (hdr.text_len > 0) {
        if (hdr.text_len <= g_probe_text_buf.len) {
            duped_text = frameDupe(g_probe_text_buf[0..hdr.text_len]);
        } else if (frameAllocBytes(hdr.text_len, 0)) |full_ptr| {
            const read_n = host_imp.wp_read_active_buffer_text(pAddr(full_ptr), hdr.text_len);
            duped_text = full_ptr[0..@min(@as(usize, read_n), @as(usize, hdr.text_len))];
        }
    }

    out.* = .{
        .buffer_id = hdr.buffer_id,
        .file_path = abi.AbiSlice.fromZig(duped_path),
        .text = abi.AbiSlice.fromZig(duped_text),
        .line_count = hdr.line_count,
        .cursor_offset = hdr.cursor_offset,
        .selection_anchor = hdr.selection_anchor,
        .cursor_line = hdr.cursor_line,
        .cursor_col = hdr.cursor_col,
        .edit_version = hdr.edit_version,
        .is_dirty = (hdr.is_dirty != 0),
    };
    return true;
}

fn hostGetLineRange(_: *anyopaque, buffer_id: u32, line_idx: u32) callconv(.c) abi.LineRangeV1 {
    if (!comptime is_wasm) unreachable;
    var start: u32 = 0;
    var end: u32 = 0;
    host_imp.wp_get_line_range(buffer_id, line_idx, pAddr(&start), pAddr(&end));
    return .{ .start = start, .end = end };
}

fn hostOffsetToLineCol(_: *anyopaque, buffer_id: u32, offset: usize, line_out: *u32, col_out: *u32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_offset_to_line_col(buffer_id, @intCast(offset), pAddr(line_out), pAddr(col_out));
}

fn hostReplaceBufferRange(_: *anyopaque, buffer_id: u32, start: usize, end: usize, new_text: abi.AbiSlice) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_replace_buffer_range(buffer_id, @intCast(start), @intCast(end), sPtr(new_text), sLen(new_text)) != 0;
}

fn hostSetCursorAndScroll(_: *anyopaque, buffer_id: u32, cursor: usize, anchor: usize) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_set_cursor_and_scroll(buffer_id, @intCast(cursor), @intCast(anchor));
}

fn hostRegisterCommand(_: *anyopaque, cmd_id: abi.AbiSlice, title: abi.AbiSlice, category: abi.AbiSlice, shortcut_hint: abi.AbiSlice) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_register_command(
        sPtr(cmd_id),
        sLen(cmd_id),
        sPtr(title),
        sLen(title),
        sPtr(category),
        sLen(category),
        sPtr(shortcut_hint),
        sLen(shortcut_hint),
    ) != 0;
}

fn hostSetCompletions(_: *anyopaque, buffer_id: u32, cursor_offset: usize, items_ptr: ?[*]const abi.CompletionItemV1, item_count: usize) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    if (item_count == 0 or items_ptr == null) {
        host_imp.wp_set_completions(buffer_id, @intCast(cursor_offset), 0, 0);
        return;
    }
    const raw_buf = frameAllocBytes(item_count * @sizeOf(wp.WasmCompletionItem), 2) orelse return;
    const wire: [*]wp.WasmCompletionItem = @ptrCast(@alignCast(raw_buf));
    const src = items_ptr.?[0..item_count];
    for (src, 0..) |it, i| {
        wire[i] = .{
            .label_ptr = sPtr(it.label),
            .label_len = sLen(it.label),
            .detail_ptr = sPtr(it.detail),
            .detail_len = sLen(it.detail),
            .insert_ptr = sPtr(it.insert_text),
            .insert_len = sLen(it.insert_text),
            .kind = it.kind,
            .replace_prefix_len = it.replace_prefix_len,
        };
    }
    host_imp.wp_set_completions(buffer_id, @intCast(cursor_offset), pAddr(raw_buf), @intCast(item_count));
}

fn hostOpenWaveformPreview(_: *anyopaque, vcd_source: abi.AbiSlice, split_to_side: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_open_waveform_preview(sPtr(vcd_source), sLen(vcd_source), @intFromBool(split_to_side));
}

fn hostOpenPdfPreview(_: *anyopaque, file_path: abi.AbiSlice, raw_bytes: abi.AbiSlice, split_to_side: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_open_pdf_preview(sPtr(file_path), sLen(file_path), sPtr(raw_bytes), sLen(raw_bytes), @intFromBool(split_to_side));
}

fn hostOpenGitDiff(_: *anyopaque, file_path: abi.AbiSlice, commit_sha: abi.AbiSlice, staged: bool, split_to_side: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_open_git_diff(sPtr(file_path), sLen(file_path), sPtr(commit_sha), sLen(commit_sha), @intFromBool(staged), @intFromBool(split_to_side));
}

fn hostOpenFilePath(_: *anyopaque, path: abi.AbiSlice) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_open_file_path(sPtr(path), sLen(path)) != 0;
}

fn hostGetWorkspaceRoot(_: *anyopaque) callconv(.c) abi.AbiSlice {
    if (!comptime is_wasm) unreachable;
    const len = host_imp.wp_get_workspace_root(pAddr(&g_probe_path_buf), g_probe_path_buf.len);
    if (len == 0) return .{};
    if (len <= g_probe_path_buf.len) {
        return abi.AbiSlice.fromZig(frameDupe(g_probe_path_buf[0..len]));
    }
    const ptr = frameAllocBytes(len, 0) orelse return .{};
    const n = host_imp.wp_get_workspace_root(pAddr(ptr), len);
    return abi.AbiSlice.fromZig(ptr[0..@min(n, len)]);
}

fn hostSyncWorkspaceGit(_: *anyopaque, save_dirty: bool, reload_from_disk: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_sync_workspace_git(@intFromBool(save_dirty), @intFromBool(reload_from_disk));
}

fn decodeWireGitFiles(payload: []const u8, off_inout: *usize, count: usize) ?[]abi.GitFileStatusV1 {
    if (count == 0) return &.{};
    const arr_raw = frameAllocBytes(count * @sizeOf(abi.GitFileStatusV1), 2) orelse return null;
    const arr: [*]abi.GitFileStatusV1 = @ptrCast(@alignCast(arr_raw));
    var off = off_inout.*;
    for (0..count) |i| {
        if (off + @sizeOf(wp.WasmGitFileRec) > payload.len) return null;
        var rec: wp.WasmGitFileRec = undefined;
        @memcpy(std.mem.asBytes(&rec), payload[off..][0..@sizeOf(wp.WasmGitFileRec)]);
        off += @sizeOf(wp.WasmGitFileRec);
        if (off + rec.path_len > payload.len) return null;
        const path_s = frameDupe(payload[off..][0..rec.path_len]);
        off += rec.path_len;
        arr[i] = .{
            .path = abi.AbiSlice.fromZig(path_s),
            .status = rec.status,
            .staged = (rec.staged != 0),
            .unstaged = (rec.unstaged != 0),
            .untracked = (rec.untracked != 0),
        };
    }
    off_inout.* = off;
    return arr[0..count];
}

fn hostGetGitStatus(_: *anyopaque, out: *abi.GitStatusSnapshotV1) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    var payload_buf: []const u8 = &g_probe_text_buf;
    var used = host_imp.wp_get_git_status(pAddr(&g_probe_text_buf), g_probe_text_buf.len);
    if (used == 0) return false;
    if (used > g_probe_text_buf.len) {
        const big = frameAllocBytes(used, 2) orelse return false;
        used = host_imp.wp_get_git_status(pAddr(big), used);
        if (used == 0) return false;
        payload_buf = big[0..used];
    } else {
        payload_buf = g_probe_text_buf[0..used];
    }

    if (payload_buf.len < @sizeOf(wp.WasmGitStatusHdr)) return false;
    var hdr: wp.WasmGitStatusHdr = undefined;
    @memcpy(std.mem.asBytes(&hdr), payload_buf[0..@sizeOf(wp.WasmGitStatusHdr)]);
    var off: usize = @sizeOf(wp.WasmGitStatusHdr);
    if (off + hdr.branch_len > payload_buf.len) return false;
    const branch_s = frameDupe(payload_buf[off..][0..hdr.branch_len]);
    off += hdr.branch_len;

    const files = decodeWireGitFiles(payload_buf, &off, hdr.file_count) orelse return false;
    var commits_slice: []abi.GitCommitV1 = &.{};
    if (hdr.commit_count > 0) {
        const craw = frameAllocBytes(hdr.commit_count * @sizeOf(abi.GitCommitV1), 2) orelse return false;
        const carr: [*]abi.GitCommitV1 = @ptrCast(@alignCast(craw));
        for (0..hdr.commit_count) |ci| {
            if (off + @sizeOf(wp.WasmGitCommitRec) > payload_buf.len) return false;
            var crec: wp.WasmGitCommitRec = undefined;
            @memcpy(std.mem.asBytes(&crec), payload_buf[off..][0..@sizeOf(wp.WasmGitCommitRec)]);
            off += @sizeOf(wp.WasmGitCommitRec);
            if (off + crec.hash_len + crec.subject_len + crec.rel_time_len > payload_buf.len) return false;
            const hash_s = frameDupe(payload_buf[off..][0..crec.hash_len]);
            off += crec.hash_len;
            const subj_s = frameDupe(payload_buf[off..][0..crec.subject_len]);
            off += crec.subject_len;
            const rel_s = frameDupe(payload_buf[off..][0..crec.rel_time_len]);
            off += crec.rel_time_len;
            const cfiles = decodeWireGitFiles(payload_buf, &off, crec.file_count) orelse return false;
            carr[ci] = .{
                .hash = abi.AbiSlice.fromZig(hash_s),
                .subject = abi.AbiSlice.fromZig(subj_s),
                .rel_time = abi.AbiSlice.fromZig(rel_s),
                .files_changed = crec.files_changed,
                .files_loaded = (crec.flags & 0x01) != 0,
                .files_loading = (crec.flags & 0x02) != 0,
                .files_ptr = if (cfiles.len > 0) cfiles.ptr else null,
                .file_count = cfiles.len,
            };
        }
        commits_slice = carr[0..hdr.commit_count];
    }

    out.* = .{
        .branch = abi.AbiSlice.fromZig(branch_s),
        .is_busy = (hdr.is_busy != 0),
        .has_more_commits = (hdr.flags & 0x01) != 0,
        .loading_more_commits = (hdr.flags & 0x02) != 0,
        .files_ptr = if (files.len > 0) files.ptr else null,
        .file_count = files.len,
        .commits_ptr = if (commits_slice.len > 0) commits_slice.ptr else null,
        .commit_count = commits_slice.len,
    };
    return true;
}

fn hostGitAction(_: *anyopaque, action: abi.GitActionV1, path_or_msg: abi.AbiSlice) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_git_action(@backingInt(action), sPtr(path_or_msg), sLen(path_or_msg)) != 0;
}

fn hostRunTerminalCommand(_: *anyopaque, cmd: abi.AbiSlice) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_run_terminal_command(sPtr(cmd), sLen(cmd));
}

fn hostToggleBottomPanel(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_toggle_bottom_panel();
}

fn hostSetStatusNotice(_: *anyopaque, msg: abi.AbiSlice) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_set_status_notice(sPtr(msg), sLen(msg));
}

fn hostRequestContinuousRedraw(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_request_continuous_redraw();
}

fn hostToggleBreakpoint(_: *anyopaque, file_path: abi.AbiSlice, line_1based: u32) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_toggle_breakpoint(sPtr(file_path), sLen(file_path), line_1based) != 0;
}

fn hostClearBreakpoints(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_clear_breakpoints();
}

fn hostGetBreakpoints(_: *anyopaque, out_ptr: ?[*]abi.BreakpointV1, max_count: usize) callconv(.c) usize {
    if (!comptime is_wasm) unreachable;
    var payload_buf: []const u8 = &g_probe_text_buf;
    var used = host_imp.wp_get_breakpoints(pAddr(&g_probe_text_buf), g_probe_text_buf.len);
    if (used < 4) return 0;
    if (used > g_probe_text_buf.len) {
        const big = frameAllocBytes(used, 2) orelse return 0;
        used = host_imp.wp_get_breakpoints(pAddr(big), used);
        if (used < 4) return 0;
        payload_buf = big[0..used];
    } else {
        payload_buf = g_probe_text_buf[0..used];
    }
    const total_count = std.mem.readInt(u32, payload_buf[0..4], .little);
    var off: usize = 4;
    if (out_ptr) |dst| {
        const limit = @min(@as(usize, total_count), max_count);
        for (0..limit) |i| {
            if (off + @sizeOf(wp.WasmBreakpointRec) > payload_buf.len) break;
            var rec: wp.WasmBreakpointRec = undefined;
            @memcpy(std.mem.asBytes(&rec), payload_buf[off..][0..@sizeOf(wp.WasmBreakpointRec)]);
            off += @sizeOf(wp.WasmBreakpointRec);
            if (off + rec.path_len > payload_buf.len) break;
            const path_s = frameDupe(payload_buf[off..][0..rec.path_len]);
            off += rec.path_len;
            dst[i] = .{
                .file_path = abi.AbiSlice.fromZig(path_s),
                .line = rec.line,
                .enabled = (rec.enabled != 0),
                .hit_count = rec.hit_count,
            };
        }
    }
    return total_count;
}

fn hostSetBreakpointEnabled(_: *anyopaque, index: usize, enabled: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_set_breakpoint_enabled(@intCast(index), @intFromBool(enabled));
}

fn hostRemoveBreakpointAt(_: *anyopaque, index: usize) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_remove_breakpoint_at(@intCast(index));
}

fn hostSetDebugLocation(_: *anyopaque, active: bool, paused: bool, file_path: abi.AbiSlice, line_1based: u32, jump_to_line: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_set_debug_location(@intFromBool(active), @intFromBool(paused), sPtr(file_path), sLen(file_path), line_1based, @intFromBool(jump_to_line));
}

fn hostOpenSpecialBuffer(_: *anyopaque, kind: u8, split_to_side: bool) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_open_special_buffer(kind, @intFromBool(split_to_side));
}

fn hostSetDebugVirtualTexts(_: *anyopaque, file_path: abi.AbiSlice, items_ptr: ?[*]const abi.DebugVirtualTextV1, count: usize) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    if (count == 0 or items_ptr == null) {
        host_imp.wp_set_debug_virtual_texts(sPtr(file_path), sLen(file_path), 0, 0);
        return;
    }
    const raw_buf = frameAllocBytes(count * @sizeOf(wp.WasmDebugVirtualText), 2) orelse return;
    const wire: [*]wp.WasmDebugVirtualText = @ptrCast(@alignCast(raw_buf));
    for (items_ptr.?[0..count], 0..) |it, i| {
        wire[i] = .{
            .line_1based = it.line_1based,
            .text_ptr = sPtr(it.text),
            .text_len = sLen(it.text),
        };
    }
    host_imp.wp_set_debug_virtual_texts(sPtr(file_path), sLen(file_path), pAddr(raw_buf), @intCast(count));
}

fn hostSetDebugVars(_: *anyopaque, items_ptr: ?[*]const abi.DebugVarV1, count: usize) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    if (count == 0 or items_ptr == null) {
        host_imp.wp_set_debug_vars(0, 0);
        return;
    }
    const raw_buf = frameAllocBytes(count * @sizeOf(wp.WasmDebugVar), 2) orelse return;
    const wire: [*]wp.WasmDebugVar = @ptrCast(@alignCast(raw_buf));
    for (items_ptr.?[0..count], 0..) |it, i| {
        wire[i] = .{
            .name_ptr = sPtr(it.name),
            .name_len = sLen(it.name),
            .value_ptr = sPtr(it.value),
            .value_len = sLen(it.value),
            .type_name_ptr = sPtr(it.type_name),
            .type_name_len = sLen(it.type_name),
            .is_arg = @intFromBool(it.is_arg),
            .is_global = @intFromBool(it.is_global),
            .changed = @intFromBool(it.changed),
        };
    }
    host_imp.wp_set_debug_vars(pAddr(raw_buf), @intCast(count));
}

fn hostGetDebugHoverExpr(_: *anyopaque) callconv(.c) abi.AbiSlice {
    if (!comptime is_wasm) unreachable;
    const len = host_imp.wp_get_debug_hover_expr(pAddr(&g_probe_path_buf), g_probe_path_buf.len);
    if (len == 0) return .{};
    return abi.AbiSlice.fromZig(frameDupe(g_probe_path_buf[0..@min(@as(usize, len), g_probe_path_buf.len)]));
}

fn hostSetDebugHoverResult(_: *anyopaque, expr: abi.AbiSlice, value: abi.AbiSlice, type_name: abi.AbiSlice) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_set_debug_hover_result(sPtr(expr), sLen(expr), sPtr(value), sLen(value), sPtr(type_name), sLen(type_name));
}

// ============================================================================
// UI VTable Trampolines (`abi.PluginUiApiV1`)
// ============================================================================

fn uiGetPass(_: *anyopaque) callconv(.c) u8 {
    if (!comptime is_wasm) unreachable;
    return @intCast(host_imp.wp_ui_get_pass());
}
fn uiBeginColumn(_: *anyopaque, w: f32, h: f32, pad: f32, gap: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_begin_column(w, h, pad, gap);
}
fn uiBeginRow(_: *anyopaque, w: f32, h: f32, pad: f32, gap: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_begin_row(w, h, pad, gap);
}
fn uiEndBox(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_end_box();
}
fn uiBeginScrollPanel(_: *anyopaque, id: abi.AbiSlice, w: f32, h: f32, pad: f32, gap: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_begin_scroll_panel(sPtr(id), sLen(id), w, h, pad, gap);
}
fn uiEndScrollPanel(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_end_scroll_panel();
}
fn uiSpacer(_: *anyopaque, w: f32, h: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_spacer(w, h);
}
fn uiDivider(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_divider();
}
fn uiPushId(_: *anyopaque, id: abi.AbiSlice) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_push_id(sPtr(id), sLen(id));
}
fn uiPopId(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_pop_id();
}
fn uiLabel(_: *anyopaque, text: abi.AbiSlice, style: u8) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_label(sPtr(text), sLen(text), style);
}
fn uiButton(_: *anyopaque, lbl: abi.AbiSlice, w: f32, h: f32) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_ui_button(sPtr(lbl), sLen(lbl), w, h) != 0;
}
fn uiToolbarIconBtn(_: *anyopaque, lbl: abi.AbiSlice, icon: abi.PluginToolbarIcon, w: f32, h: f32, enabled: bool) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_ui_toolbar_icon_btn(sPtr(lbl), sLen(lbl), @backingInt(icon), w, h, @intFromBool(enabled)) != 0;
}
fn uiDropdownSelect(_: *anyopaque, lbl: abi.AbiSlice, disp: abi.AbiSlice, w: f32, h: f32, active_border: bool) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_ui_dropdown_select(sPtr(lbl), sLen(lbl), sPtr(disp), sLen(disp), w, h, @intFromBool(active_border)) != 0;
}
fn uiReserveDropdownOverlay(_: *anyopaque, height: f32) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_ui_reserve_dropdown_overlay(height) != 0;
}
fn uiBeginDropdownOverlay(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_begin_dropdown_overlay();
}
fn uiEndDropdownOverlay(_: *anyopaque) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_end_dropdown_overlay();
}
fn uiCollapsibleSection(_: *anyopaque, lbl: abi.AbiSlice, expanded: *bool, badge: abi.AbiSlice) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    var exp_u8: u8 = @intFromBool(expanded.*);
    const res = host_imp.wp_ui_collapsible_section(sPtr(lbl), sLen(lbl), pAddr(&exp_u8), sPtr(badge), sLen(badge)) != 0;
    expanded.* = (exp_u8 != 0);
    return res;
}
fn uiCollapsibleSectionWithAction(_: *anyopaque, lbl: abi.AbiSlice, expanded: *bool, badge: abi.AbiSlice, act: abi.AbiSlice) callconv(.c) u8 {
    if (!comptime is_wasm) unreachable;
    var exp_u8: u8 = @intFromBool(expanded.*);
    const res = host_imp.wp_ui_collapsible_section_with_action(sPtr(lbl), sLen(lbl), pAddr(&exp_u8), sPtr(badge), sLen(badge), sPtr(act), sLen(act));
    expanded.* = (exp_u8 != 0);
    return @intCast(res);
}
fn uiTreeFolderNode(_: *anyopaque, lbl: abi.AbiSlice, indent_level: u8, expanded: *bool, meta: abi.AbiSlice) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    var exp_u8: u8 = @intFromBool(expanded.*);
    const res = host_imp.wp_ui_tree_folder_node(sPtr(lbl), sLen(lbl), indent_level, pAddr(&exp_u8), sPtr(meta), sLen(meta)) != 0;
    expanded.* = (exp_u8 != 0);
    return res;
}
fn uiChip(_: *anyopaque, lbl: abi.AbiSlice, active: bool) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_ui_chip(sPtr(lbl), sLen(lbl), @intFromBool(active)) != 0;
}
fn uiListItem(_: *anyopaque, lbl: abi.AbiSlice, meta: abi.AbiSlice, selected: bool) callconv(.c) bool {
    if (!comptime is_wasm) unreachable;
    return host_imp.wp_ui_list_item(sPtr(lbl), sLen(lbl), sPtr(meta), sLen(meta), @intFromBool(selected)) != 0;
}
fn uiListItemEx(_: *anyopaque, lbl: abi.AbiSlice, meta: abi.AbiSlice, icon: abi.AbiSlice, act1: abi.AbiSlice, act2: abi.AbiSlice, indent_level: u8, selected: bool, accent_kind: u8) callconv(.c) u8 {
    if (!comptime is_wasm) unreachable;
    return @intCast(host_imp.wp_ui_list_item_ex(
        sPtr(lbl),
        sLen(lbl),
        sPtr(meta),
        sLen(meta),
        sPtr(icon),
        sLen(icon),
        sPtr(act1),
        sLen(act1),
        sPtr(act2),
        sLen(act2),
        indent_level,
        @intFromBool(selected),
        accent_kind,
    ));
}
fn uiTextField(_: *anyopaque, id: abi.AbiSlice, buf_ptr: [*]u8, len_ptr: *usize, cap: usize, ph: abi.AbiSlice) callconv(.c) u8 {
    if (!comptime is_wasm) unreachable;
    var len_u32: u32 = @intCast(len_ptr.*);
    const res = host_imp.wp_ui_text_field(sPtr(id), sLen(id), pAddr(buf_ptr), pAddr(&len_u32), @intCast(cap), sPtr(ph), sLen(ph));
    len_ptr.* = @min(@as(usize, len_u32), cap);
    return @intCast(res);
}
fn uiTextArea(_: *anyopaque, id: abi.AbiSlice, buf_ptr: [*]u8, len_ptr: *usize, cap: usize, ph: abi.AbiSlice, height: f32) callconv(.c) u8 {
    if (!comptime is_wasm) unreachable;
    var len_u32: u32 = @intCast(len_ptr.*);
    const res = host_imp.wp_ui_text_area(sPtr(id), sLen(id), pAddr(buf_ptr), pAddr(&len_u32), @intCast(cap), sPtr(ph), sLen(ph), height);
    len_ptr.* = @min(@as(usize, len_u32), cap);
    return @intCast(res);
}
fn uiMarkdown(_: *anyopaque, src: abi.AbiSlice) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_markdown(sPtr(src), sLen(src));
}
fn uiWaveformView(_: *anyopaque, id: abi.AbiSlice, vcd: abi.AbiSlice, height: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_waveform_view(sPtr(id), sLen(id), sPtr(vcd), sLen(vcd), height);
}
fn uiPdfView(_: *anyopaque, id: abi.AbiSlice, path: abi.AbiSlice, bytes: abi.AbiSlice, height: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_pdf_view(sPtr(id), sLen(id), sPtr(path), sLen(path), sPtr(bytes), sLen(bytes), height);
}
fn uiComputeVirtualRange(_: *anyopaque, item_count: usize, item_step_y: f32, overscan: usize, out: *abi.VirtualRangeV1) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    var wr: wp.WasmVirtualRange = .{};
    host_imp.wp_ui_compute_virtual_range(@intCast(item_count), item_step_y, @intCast(overscan), pAddr(&wr));
    out.* = .{
        .first = wr.first,
        .end = wr.end,
        .top_spacer_h = wr.top_spacer_h,
        .bottom_spacer_h = wr.bottom_spacer_h,
    };
}
fn uiRingGauge(_: *anyopaque, lbl: abi.AbiSlice, val: abi.AbiSlice, ratio: f32, accent_kind: u8, diameter: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_ring_gauge(sPtr(lbl), sLen(lbl), sPtr(val), sLen(val), ratio, accent_kind, diameter);
}
fn uiProgressBar(_: *anyopaque, ratio: f32, accent_kind: u8, width: f32, height: f32) callconv(.c) void {
    if (!comptime is_wasm) unreachable;
    host_imp.wp_ui_progress_bar(ratio, accent_kind, width, height);
}

const WASM_UI_API = abi.PluginUiApiV1{
    .get_pass = &uiGetPass,
    .begin_column = &uiBeginColumn,
    .begin_row = &uiBeginRow,
    .end_box = &uiEndBox,
    .begin_scroll_panel = &uiBeginScrollPanel,
    .end_scroll_panel = &uiEndScrollPanel,
    .spacer = &uiSpacer,
    .divider = &uiDivider,
    .push_id = &uiPushId,
    .pop_id = &uiPopId,
    .label = &uiLabel,
    .button = &uiButton,
    .toolbar_icon_btn = &uiToolbarIconBtn,
    .dropdown_select = &uiDropdownSelect,
    .reserve_dropdown_overlay = &uiReserveDropdownOverlay,
    .begin_dropdown_overlay = &uiBeginDropdownOverlay,
    .end_dropdown_overlay = &uiEndDropdownOverlay,
    .collapsible_section = &uiCollapsibleSection,
    .collapsible_section_with_action = &uiCollapsibleSectionWithAction,
    .tree_folder_node = &uiTreeFolderNode,
    .chip = &uiChip,
    .list_item = &uiListItem,
    .list_item_ex = &uiListItemEx,
    .text_field = &uiTextField,
    .text_area = &uiTextArea,
    .markdown = &uiMarkdown,
    .waveform_view = &uiWaveformView,
    .pdf_view = &uiPdfView,
    .compute_virtual_range = &uiComputeVirtualRange,
    .ring_gauge = &uiRingGauge,
    .progress_bar = &uiProgressBar,
};

const WASM_HOST_API = abi.EditorHostApiV1{
    .abi_version = abi.EDITOR_PLUGIN_ABI_VERSION,
    .frame_alloc = &hostFrameAlloc,
    .use_state_raw = &hostUseStateRaw,
    .get_active_buffer = &hostGetActiveBuffer,
    .get_line_range = &hostGetLineRange,
    .offset_to_line_col = &hostOffsetToLineCol,
    .replace_buffer_range = &hostReplaceBufferRange,
    .set_cursor_and_scroll = &hostSetCursorAndScroll,
    .register_command = &hostRegisterCommand,
    .set_completions = &hostSetCompletions,
    .open_waveform_preview = &hostOpenWaveformPreview,
    .open_pdf_preview = &hostOpenPdfPreview,
    .open_git_diff = &hostOpenGitDiff,
    .open_file_path = &hostOpenFilePath,
    .get_workspace_root = &hostGetWorkspaceRoot,
    .sync_workspace_git = &hostSyncWorkspaceGit,
    .get_git_status = &hostGetGitStatus,
    .git_action = &hostGitAction,
    .run_terminal_command = &hostRunTerminalCommand,
    .toggle_bottom_panel = &hostToggleBottomPanel,
    .set_status_notice = &hostSetStatusNotice,
    .request_continuous_redraw = &hostRequestContinuousRedraw,
    .toggle_breakpoint = &hostToggleBreakpoint,
    .clear_breakpoints = &hostClearBreakpoints,
    .get_breakpoints = &hostGetBreakpoints,
    .set_breakpoint_enabled = &hostSetBreakpointEnabled,
    .remove_breakpoint_at = &hostRemoveBreakpointAt,
    .set_debug_location = &hostSetDebugLocation,
    .open_special_buffer = &hostOpenSpecialBuffer,
    .set_debug_virtual_texts = &hostSetDebugVirtualTexts,
    .ui = &WASM_UI_API,
    .set_debug_vars = &hostSetDebugVars,
    .get_debug_hover_expr = &hostGetDebugHoverExpr,
    .set_debug_hover_result = &hostSetDebugHoverResult,
};

/// Generates flat `wasm_plugin_*` exports for `wasm32-wasi` plugins from `desc`.
pub fn exportWasmPlugin(comptime desc: abi.EditorPluginV1) void {
    if (!comptime is_wasm) return;

    const Exported = struct {
        var wire_manifest: wp.WasmPluginManifest = .{
            .api_version = wp.WASM_PLUGIN_MANIFEST_VERSION,
            .capabilities = @bitCast(desc.manifest.capabilities),
            .sidebar_icon = @backingInt(desc.manifest.sidebar_icon),
            .has_init = @intFromBool(desc.init != null),
            .has_before_reload = @intFromBool(desc.before_reload != null),
            .has_on_reload = @intFromBool(desc.on_reload != null),
            .has_deinit = @intFromBool(desc.deinit != null),
            .has_on_poll_io = @intFromBool(desc.on_poll_io != null),
            .has_on_command = @intFromBool(desc.on_command != null),
            .has_on_buffer_open = @intFromBool(desc.on_buffer_open != null),
            .has_on_buffer_edit = @intFromBool(desc.on_buffer_edit != null),
            .has_on_buffer_save = @intFromBool(desc.on_buffer_save != null),
            .has_render_sidebar = @intFromBool(desc.render_sidebar != null),
            .has_render_bottom_panel = @intFromBool(desc.render_bottom_panel != null),
            .has_render_bottom_panel_header = @intFromBool(desc.render_bottom_panel_header != null),
            .has_render_status_bar = @intFromBool(desc.render_status_bar != null),
            .has_render_special_buffer = @intFromBool(desc.render_special_buffer != null),
            .has_special_buffer_mode_info = @intFromBool(desc.get_special_buffer_mode_info != null),
        };

        pub fn wasm_plugin_manifest() callconv(.c) u32 {
            wire_manifest.id_ptr = sPtr(desc.manifest.id);
            wire_manifest.id_len = sLen(desc.manifest.id);
            wire_manifest.display_name_ptr = sPtr(desc.manifest.display_name);
            wire_manifest.display_name_len = sLen(desc.manifest.display_name);
            wire_manifest.version_ptr = sPtr(desc.manifest.version);
            wire_manifest.version_len = sLen(desc.manifest.version);
            wire_manifest.sidebar_title_ptr = sPtr(desc.manifest.sidebar_title);
            wire_manifest.sidebar_title_len = sLen(desc.manifest.sidebar_title);
            wire_manifest.bottom_tab_title_ptr = sPtr(desc.manifest.bottom_tab_title);
            wire_manifest.bottom_tab_title_len = sLen(desc.manifest.bottom_tab_title);
            wire_manifest.debug_extensions_ptr = sPtr(desc.manifest.debug_extensions);
            wire_manifest.debug_extensions_len = sLen(desc.manifest.debug_extensions);
            return pAddr(&wire_manifest);
        }

        pub fn wasm_plugin_input_buf(req_len: u32) callconv(.c) u32 {
            const need: usize = @max(@as(usize, req_len), 1);
            if (need > g_input_buf_cap or g_input_buf == null) {
                if (g_input_buf) |old_p| {
                    std.heap.c_allocator.free(old_p[0..g_input_buf_cap]);
                    g_input_buf = null;
                    g_input_buf_cap = 0;
                }
                const alloc_cap = std.mem.alignForward(usize, need, 4096);
                const slice = std.heap.c_allocator.alloc(u8, alloc_cap) catch return 0;
                g_input_buf = slice.ptr;
                g_input_buf_cap = slice.len;
            }
            return pAddr(g_input_buf.?);
        }

        fn runHook(comptime f_opt: ?abi.PluginHookFn) void {
            const f = f_opt orelse return;
            resetFrameArena();
            defer flushStateSlots();
            f(&g_dummy_host, &WASM_HOST_API);
        }

        pub fn wasm_plugin_init() callconv(.c) void {
            runHook(desc.init);
        }
        pub fn wasm_plugin_before_reload() callconv(.c) void {
            runHook(desc.before_reload);
        }
        pub fn wasm_plugin_on_reload() callconv(.c) void {
            runHook(desc.on_reload);
        }
        pub fn wasm_plugin_deinit() callconv(.c) void {
            runHook(desc.deinit);
        }
        pub fn wasm_plugin_on_poll_io() callconv(.c) void {
            runHook(desc.on_poll_io);
        }
        pub fn wasm_plugin_render_sidebar() callconv(.c) void {
            runHook(desc.render_sidebar);
        }
        pub fn wasm_plugin_render_bottom_panel() callconv(.c) void {
            runHook(desc.render_bottom_panel);
        }
        pub fn wasm_plugin_render_bottom_panel_header() callconv(.c) void {
            runHook(desc.render_bottom_panel_header);
        }
        pub fn wasm_plugin_render_status_bar() callconv(.c) void {
            runHook(desc.render_status_bar);
        }

        pub fn wasm_plugin_on_command(cmd_ptr: u32, cmd_len: u32) callconv(.c) void {
            const f = desc.on_command orelse return;
            resetFrameArena();
            defer flushStateSlots();
            const cmd_s: abi.AbiSlice = .{
                .ptr = if (cmd_len > 0 and cmd_ptr != 0) @ptrFromInt(cmd_ptr) else null,
                .len = cmd_len,
            };
            f(&g_dummy_host, &WASM_HOST_API, cmd_s);
        }

        fn decodeAndRunBufferInfo(comptime f_opt: ?abi.PluginBufferInfoFn, pkt_ptr: u32) void {
            const f = f_opt orelse return;
            if (pkt_ptr == 0) return;
            resetFrameArena();
            defer flushStateSlots();
            const hdr_p: *const wp.WasmBufferInfoHeader = @ptrFromInt(pkt_ptr);
            const path_addr = pkt_ptr + @sizeOf(wp.WasmBufferInfoHeader);
            const text_addr = path_addr + hdr_p.file_path_len;
            var info: abi.BufferInfoV1 = .{
                .buffer_id = hdr_p.buffer_id,
                .file_path = .{
                    .ptr = if (hdr_p.file_path_len > 0) @ptrFromInt(path_addr) else null,
                    .len = hdr_p.file_path_len,
                },
                .text = .{
                    .ptr = if (hdr_p.text_len > 0) @ptrFromInt(text_addr) else null,
                    .len = hdr_p.text_len,
                },
                .line_count = hdr_p.line_count,
                .cursor_offset = hdr_p.cursor_offset,
                .selection_anchor = hdr_p.selection_anchor,
                .cursor_line = hdr_p.cursor_line,
                .cursor_col = hdr_p.cursor_col,
                .edit_version = hdr_p.edit_version,
                .is_dirty = (hdr_p.is_dirty != 0),
            };
            f(&g_dummy_host, &WASM_HOST_API, &info);
        }

        pub fn wasm_plugin_on_buffer_open(pkt_ptr: u32) callconv(.c) void {
            decodeAndRunBufferInfo(desc.on_buffer_open, pkt_ptr);
        }

        pub fn wasm_plugin_on_buffer_edit(buffer_id: u32, start_off: u32, old_end: u32, new_end: u32, edit_ver: u32) callconv(.c) void {
            const f = desc.on_buffer_edit orelse return;
            resetFrameArena();
            defer flushStateSlots();
            var ev: abi.BufferEditEventV1 = .{
                .buffer_id = buffer_id,
                .start_offset = start_off,
                .old_end_offset = old_end,
                .new_end_offset = new_end,
                .edit_version = edit_ver,
            };
            f(&g_dummy_host, &WASM_HOST_API, &ev);
        }

        pub fn wasm_plugin_on_buffer_save(pkt_ptr: u32) callconv(.c) void {
            decodeAndRunBufferInfo(desc.on_buffer_save, pkt_ptr);
        }

        pub fn wasm_plugin_render_special_buffer(kind: u32, height: f32) callconv(.c) void {
            const f = desc.render_special_buffer orelse return;
            resetFrameArena();
            defer flushStateSlots();
            f(&g_dummy_host, &WASM_HOST_API, @intCast(kind), height);
        }

        pub fn wasm_plugin_special_buffer_mode_info(kind: u32, out_ptr: u32, out_cap: u32) callconv(.c) u32 {
            const f = desc.get_special_buffer_mode_info orelse return 0;
            if (out_ptr == 0 or out_cap == 0) return 0;
            resetFrameArena();
            defer flushStateSlots();
            const dst: [*]u8 = @ptrFromInt(out_ptr);
            return @intCast(f(&g_dummy_host, &WASM_HOST_API, @intCast(kind), dst, out_cap));
        }
    };

    @export(&Exported.wasm_plugin_manifest, .{ .name = "wasm_plugin_manifest", .linkage = .strong });
    @export(&Exported.wasm_plugin_input_buf, .{ .name = "wasm_plugin_input_buf", .linkage = .strong });
    @export(&Exported.wasm_plugin_init, .{ .name = "wasm_plugin_init", .linkage = .strong });
    @export(&Exported.wasm_plugin_before_reload, .{ .name = "wasm_plugin_before_reload", .linkage = .strong });
    @export(&Exported.wasm_plugin_on_reload, .{ .name = "wasm_plugin_on_reload", .linkage = .strong });
    @export(&Exported.wasm_plugin_deinit, .{ .name = "wasm_plugin_deinit", .linkage = .strong });
    @export(&Exported.wasm_plugin_on_poll_io, .{ .name = "wasm_plugin_on_poll_io", .linkage = .strong });
    @export(&Exported.wasm_plugin_on_command, .{ .name = "wasm_plugin_on_command", .linkage = .strong });
    @export(&Exported.wasm_plugin_on_buffer_open, .{ .name = "wasm_plugin_on_buffer_open", .linkage = .strong });
    @export(&Exported.wasm_plugin_on_buffer_edit, .{ .name = "wasm_plugin_on_buffer_edit", .linkage = .strong });
    @export(&Exported.wasm_plugin_on_buffer_save, .{ .name = "wasm_plugin_on_buffer_save", .linkage = .strong });
    @export(&Exported.wasm_plugin_render_sidebar, .{ .name = "wasm_plugin_render_sidebar", .linkage = .strong });
    @export(&Exported.wasm_plugin_render_bottom_panel, .{ .name = "wasm_plugin_render_bottom_panel", .linkage = .strong });
    @export(&Exported.wasm_plugin_render_bottom_panel_header, .{ .name = "wasm_plugin_render_bottom_panel_header", .linkage = .strong });
    @export(&Exported.wasm_plugin_render_status_bar, .{ .name = "wasm_plugin_render_status_bar", .linkage = .strong });
    @export(&Exported.wasm_plugin_render_special_buffer, .{ .name = "wasm_plugin_render_special_buffer", .linkage = .strong });
    @export(&Exported.wasm_plugin_special_buffer_mode_info, .{ .name = "wasm_plugin_special_buffer_mode_info", .linkage = .strong });
}
