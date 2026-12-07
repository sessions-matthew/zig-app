//! Native Host Runner for Portable `.wasm` (`wasm32-wasi`) Editor Plugins (`src/platform/wasm_plugin_host.zig`).
//!
//! Instantiates a `.wasm` plugin inside Lightning's pure-Zig `wasm_vm.WasmInstance` with a
//! sandboxed `WasiHost`, extracts its `WasmPluginManifest`, and bridges all `"lightning_plugin"`
//! imports to the active host's `EditorHostApiV1` + `PluginUiApiV1`.

const std = @import("std");
const abi = @import("plugin_abi.zig");
const wp = @import("wasm_protocol.zig");
const wasm_vm = @import("wasm_vm.zig");
const wasi_host = @import("wasi_host.zig");
const state_store = @import("state_store.zig");

const InlineString = state_store.InlineString;
const WasmInstance = wasm_vm.WasmInstance;
const WasmError = wasm_vm.WasmError;
const Value = wasm_vm.Value;
const WasiHost = wasi_host.WasiHost;

inline fn readSliceOpt(rt: *const WasmInstance, ptr: u32, len: u32) WasmError![]const u8 {
    if (ptr == 0 or len == 0) return &.{};
    return rt.readSlice(ptr, len);
}

inline fn argU32(args: []const Value, idx: usize) WasmError!u32 {
    if (idx >= args.len) return error.InvalidType;
    return @bitCast(try args[idx].asI32());
}

inline fn argU64(args: []const Value, idx: usize) WasmError!u64 {
    if (idx >= args.len) return error.InvalidType;
    return @bitCast(try args[idx].asI64());
}

inline fn argF32(args: []const Value, idx: usize) WasmError!f32 {
    if (idx >= args.len) return error.InvalidType;
    return try args[idx].asF32();
}

inline fn intToEnumOr(comptime E: type, val: anytype, fallback: E) E {
    inline for (@typeInfo(E).@"enum".field_values) |fv| {
        if (val == fv) return @fromBackingInt(@intCast(fv));
    }
    return fallback;
}

pub const WasmPluginInstance = struct {
    allocator: std.mem.Allocator,
    owned_wasm_bytes: []u8 = &.{},
    wasi: WasiHost,
    vm: WasmInstance,
    manifest: wp.WasmPluginManifest = .{},

    // Value-copied manifest strings safe across guest linear memory growth / teardown
    id: InlineString(64) = .{},
    display_name: InlineString(64) = .{},
    version: InlineString(32) = .{},
    sidebar_title: InlineString(48) = .{},
    bottom_tab_title: InlineString(48) = .{},
    debug_extensions: InlineString(96) = .{},

    active_host: ?*anyopaque = null,
    active_api: ?*const abi.EditorHostApiV1 = null,
    cached_active_buf_text: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator, wasm_bytes: []const u8, workspace_root: []const u8) !*WasmPluginInstance {
        const self = try allocator.create(WasmPluginInstance);
        errdefer allocator.destroy(self);

        const wasm_copy = try allocator.dupe(u8, wasm_bytes);
        errdefer allocator.free(wasm_copy);

        self.* = .{
            .allocator = allocator,
            .owned_wasm_bytes = wasm_copy,
            .wasi = WasiHost.init(if (workspace_root.len > 0) workspace_root else ".", true),
            .vm = undefined,
        };
        errdefer self.wasi.deinit();

        const limits = wasm_vm.WasmLimits{
            .max_eval_stack = 32768,
            .max_ctrl_stack = 4096,
            .max_call_depth = 256,
            .steps_per_call = 25_000_000,
            .mem_max_pages = 512,
        };
        self.vm = try WasmInstance.initWithLimits(allocator, wasm_copy, self, &importDispatch, limits);
        errdefer self.vm.deinit();

        if (self.vm.findExport("_initialize") != null) {
            _ = try self.vm.callExport("_initialize", &.{});
        }

        const man_val = (try self.vm.callExport("wasm_plugin_manifest", &.{})) orelse return error.MissingExport;
        const man_ptr: u32 = @bitCast(try man_val.asI32());
        const raw_man = try self.vm.readSlice(man_ptr, @sizeOf(wp.WasmPluginManifest));
        @memcpy(std.mem.asBytes(&self.manifest), raw_man);
        if (self.manifest.api_version != wp.WASM_PLUGIN_MANIFEST_VERSION) {
            return error.UnsupportedFeature;
        }

        self.id.set(try readSliceOpt(&self.vm, self.manifest.id_ptr, self.manifest.id_len));
        self.display_name.set(try readSliceOpt(&self.vm, self.manifest.display_name_ptr, self.manifest.display_name_len));
        self.version.set(try readSliceOpt(&self.vm, self.manifest.version_ptr, self.manifest.version_len));
        self.sidebar_title.set(try readSliceOpt(&self.vm, self.manifest.sidebar_title_ptr, self.manifest.sidebar_title_len));
        self.bottom_tab_title.set(try readSliceOpt(&self.vm, self.manifest.bottom_tab_title_ptr, self.manifest.bottom_tab_title_len));
        self.debug_extensions.set(try readSliceOpt(&self.vm, self.manifest.debug_extensions_ptr, self.manifest.debug_extensions_len));

        return self;
    }

    pub fn deinit(self: *WasmPluginInstance) void {
        if (self.cached_active_buf_text.len > 0) {
            self.allocator.free(self.cached_active_buf_text);
            self.cached_active_buf_text = &.{};
        }
        self.vm.deinit();
        self.wasi.deinit();
        if (self.owned_wasm_bytes.len > 0) {
            self.allocator.free(self.owned_wasm_bytes);
            self.owned_wasm_bytes = &.{};
        }
        self.allocator.destroy(self);
    }

    pub fn descriptorTemplate(self: *const WasmPluginInstance) abi.EditorPluginV1 {
        const icon: abi.PluginSidebarIcon = intToEnumOr(abi.PluginSidebarIcon, self.manifest.sidebar_icon, .none);
        return .{
            .manifest = .{
                .abi_version = abi.EDITOR_PLUGIN_ABI_VERSION,
                .id = abi.AbiSlice.fromZig(self.id.slice()),
                .display_name = abi.AbiSlice.fromZig(self.display_name.slice()),
                .version = abi.AbiSlice.fromZig(self.version.slice()),
                .capabilities = @bitCast(self.manifest.capabilities),
                .sidebar_icon = icon,
                .sidebar_title = abi.AbiSlice.fromZig(self.sidebar_title.slice()),
                .bottom_tab_title = abi.AbiSlice.fromZig(self.bottom_tab_title.slice()),
                .debug_extensions = abi.AbiSlice.fromZig(self.debug_extensions.slice()),
            },
        };
    }

    fn enterCall(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1) void {
        self.active_host = host;
        self.active_api = api;
        const ws = api.get_workspace_root(host).toZig();
        self.wasi.setRootDir(if (ws.len > 0) ws else ".");
    }

    fn leaveCall(self: *WasmPluginInstance) void {
        self.active_host = null;
        self.active_api = null;
    }

    pub fn callHook(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1, export_name: []const u8) void {
        self.enterCall(host, api);
        defer self.leaveCall();
        _ = self.vm.callExport(export_name, &.{}) catch {};
    }

    fn allocInputBuf(self: *WasmPluginInstance, len: usize) WasmError!u32 {
        const v = (try self.vm.callExport("wasm_plugin_input_buf", &.{.{ .i32 = @bitCast(@as(u32, @intCast(@max(len, 1)))) }})) orelse return error.MissingExport;
        const ptr: u32 = @bitCast(try v.asI32());
        if (ptr == 0) return error.OutOfMemory;
        return ptr;
    }

    pub fn callCommand(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1, cmd_id: abi.AbiSlice) void {
        self.enterCall(host, api);
        defer self.leaveCall();
        const s = cmd_id.toZig();
        const ptr: u32 = if (s.len > 0) blk: {
            const p = self.allocInputBuf(s.len) catch return;
            self.vm.writeSlice(p, s) catch return;
            break :blk p;
        } else 0;
        _ = self.vm.callExport("wasm_plugin_on_command", &.{
            .{ .i32 = @bitCast(ptr) },
            .{ .i32 = @bitCast(@as(u32, @intCast(s.len))) },
        }) catch {};
    }

    pub fn callBufferInfo(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1, export_name: []const u8, info: *const abi.BufferInfoV1) void {
        self.enterCall(host, api);
        defer self.leaveCall();
        const path_s = info.file_path.toZig();
        const text_s = info.text.toZig();
        const hdr = wp.WasmBufferInfoHeader{
            .buffer_id = info.buffer_id,
            .line_count = info.line_count,
            .cursor_offset = @intCast(info.cursor_offset),
            .selection_anchor = @intCast(info.selection_anchor),
            .cursor_line = info.cursor_line,
            .cursor_col = info.cursor_col,
            .edit_version = info.edit_version,
            .is_dirty = @intFromBool(info.is_dirty),
            .file_path_len = @intCast(path_s.len),
            .text_len = @intCast(text_s.len),
        };
        const total = @sizeOf(wp.WasmBufferInfoHeader) + path_s.len + text_s.len;
        const pkt_ptr = self.allocInputBuf(total) catch return;
        self.vm.writeSlice(pkt_ptr, std.mem.asBytes(&hdr)) catch return;
        const path_ptr = pkt_ptr + @as(u32, @sizeOf(wp.WasmBufferInfoHeader));
        if (path_s.len > 0) self.vm.writeSlice(path_ptr, path_s) catch return;
        const text_ptr = path_ptr + @as(u32, @intCast(path_s.len));
        if (text_s.len > 0) self.vm.writeSlice(text_ptr, text_s) catch return;
        _ = self.vm.callExport(export_name, &.{.{ .i32 = @bitCast(pkt_ptr) }}) catch {};
    }

    pub fn callBufferEdit(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1, ev: *const abi.BufferEditEventV1) void {
        self.enterCall(host, api);
        defer self.leaveCall();
        _ = self.vm.callExport("wasm_plugin_on_buffer_edit", &.{
            .{ .i32 = @bitCast(ev.buffer_id) },
            .{ .i32 = @bitCast(@as(u32, @intCast(ev.start_offset))) },
            .{ .i32 = @bitCast(@as(u32, @intCast(ev.old_end_offset))) },
            .{ .i32 = @bitCast(@as(u32, @intCast(ev.new_end_offset))) },
            .{ .i32 = @bitCast(ev.edit_version) },
        }) catch {};
    }

    pub fn callRenderSpecialBuffer(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1, kind: u8, height: f32) void {
        self.enterCall(host, api);
        defer self.leaveCall();
        _ = self.vm.callExport("wasm_plugin_render_special_buffer", &.{
            .{ .i32 = kind },
            .{ .f32 = height },
        }) catch {};
    }

    pub fn callSpecialBufferModeInfo(self: *WasmPluginInstance, host: *anyopaque, api: *const abi.EditorHostApiV1, kind: u8, buf_ptr: [*]u8, buf_cap: usize) usize {
        self.enterCall(host, api);
        defer self.leaveCall();
        if (buf_cap == 0) return 0;
        const in_ptr = self.allocInputBuf(buf_cap) catch return 0;
        const v = (self.vm.callExport("wasm_plugin_special_buffer_mode_info", &.{
            .{ .i32 = kind },
            .{ .i32 = @bitCast(in_ptr) },
            .{ .i32 = @bitCast(@as(u32, @intCast(buf_cap))) },
        }) catch return 0) orelse return 0;
        const written_u32: u32 = @bitCast(v.asI32() catch return 0);
        const n = @min(@as(usize, written_u32), buf_cap);
        if (n > 0) {
            const guest_s = self.vm.readSlice(in_ptr, @intCast(n)) catch return 0;
            @memcpy(buf_ptr[0..n], guest_s);
        }
        return n;
    }

    fn importDispatch(
        host_ctx: ?*anyopaque,
        rt: *WasmInstance,
        module: []const u8,
        name: []const u8,
        args: []const Value,
    ) WasmError!?Value {
        const self: *WasmPluginInstance = @ptrCast(@alignCast(host_ctx orelse return error.UnknownImport));
        if (std.mem.eql(u8, module, "wasi_snapshot_preview1")) {
            return try self.wasi.handleImport(rt, name, args);
        }
        if (std.mem.eql(u8, module, "lightning_plugin")) {
            return self.handlePluginImport(rt, name, args);
        }
        return error.UnknownImport;
    }

    fn writeGitFileList(buf: []u8, pos: *usize, files: []const abi.GitFileStatusV1) void {
        for (files) |f| {
            const p = f.path.toZig();
            const plen: u16 = @intCast(@min(p.len, std.math.maxInt(u16)));
            const rec = wp.WasmGitFileRec{
                .status = f.status,
                .staged = @intFromBool(f.staged),
                .unstaged = @intFromBool(f.unstaged),
                .untracked = @intFromBool(f.untracked),
                .path_len = plen,
            };
            const cur = pos.*;
            pos.* += @sizeOf(wp.WasmGitFileRec) + plen;
            if (cur + @sizeOf(wp.WasmGitFileRec) <= buf.len) {
                @memcpy(buf[cur..][0..@sizeOf(wp.WasmGitFileRec)], std.mem.asBytes(&rec));
            }
            if (plen > 0 and cur + @sizeOf(wp.WasmGitFileRec) + plen <= buf.len) {
                @memcpy(buf[cur + @sizeOf(wp.WasmGitFileRec) ..][0..plen], p[0..plen]);
            }
        }
    }

    fn serializeGitStatus(self: *WasmPluginInstance, snap: *const abi.GitStatusSnapshotV1, rt: *WasmInstance, dst_ptr: u32, dst_cap: u32) WasmError!u32 {
        const branch = snap.branch.toZig();
        const br_len: u16 = @intCast(@min(branch.len, std.math.maxInt(u16)));
        const files = if (snap.files_ptr) |p| p[0..snap.file_count] else &[_]abi.GitFileStatusV1{};
        const commits = if (snap.commits_ptr) |p| p[0..snap.commit_count] else &[_]abi.GitCommitV1{};

        var total: usize = @sizeOf(wp.WasmGitStatusHdr) + br_len;
        for (files) |f| {
            total += @sizeOf(wp.WasmGitFileRec) + @min(f.path.len, std.math.maxInt(u16));
        }
        for (commits) |c| {
            total += @sizeOf(wp.WasmGitCommitRec) +
                @min(c.hash.len, std.math.maxInt(u16)) +
                @min(c.subject.len, std.math.maxInt(u16)) +
                @min(c.rel_time.len, std.math.maxInt(u16));
            const cfiles = if (c.files_ptr) |p| p[0..c.file_count] else &[_]abi.GitFileStatusV1{};
            for (cfiles) |cf| {
                total += @sizeOf(wp.WasmGitFileRec) + @min(cf.path.len, std.math.maxInt(u16));
            }
        }

        if (total > dst_cap or dst_ptr == 0) return @intCast(total);

        const tmp = try self.allocator.alloc(u8, total);
        defer self.allocator.free(tmp);

        const hdr = wp.WasmGitStatusHdr{
            .is_busy = @intFromBool(snap.is_busy),
            .flags = (@as(u8, @intFromBool(snap.has_more_commits))) | (@as(u8, @intFromBool(snap.loading_more_commits)) << 1),
            .branch_len = br_len,
            .file_count = @intCast(files.len),
            .commit_count = @intCast(commits.len),
        };
        var pos: usize = 0;
        @memcpy(tmp[0..@sizeOf(wp.WasmGitStatusHdr)], std.mem.asBytes(&hdr));
        pos += @sizeOf(wp.WasmGitStatusHdr);
        if (br_len > 0) {
            @memcpy(tmp[pos..][0..br_len], branch[0..br_len]);
            pos += br_len;
        }
        writeGitFileList(tmp, &pos, files);
        for (commits) |c| {
            const h_s = c.hash.toZig();
            const s_s = c.subject.toZig();
            const r_s = c.rel_time.toZig();
            const hl: u8 = @intCast(@min(h_s.len, std.math.maxInt(u8)));
            const sl: u16 = @intCast(@min(s_s.len, std.math.maxInt(u16)));
            const rl: u16 = @intCast(@min(r_s.len, std.math.maxInt(u16)));
            const crec = wp.WasmGitCommitRec{
                .files_changed = c.files_changed,
                .hash_len = hl,
                .flags = (@as(u8, @intFromBool(c.files_loaded))) | (@as(u8, @intFromBool(c.files_loading)) << 1),
                .subject_len = sl,
                .rel_time_len = rl,
                .file_count = @intCast(c.file_count),
            };
            @memcpy(tmp[pos..][0..@sizeOf(wp.WasmGitCommitRec)], std.mem.asBytes(&crec));
            pos += @sizeOf(wp.WasmGitCommitRec);
            if (hl > 0) {
                @memcpy(tmp[pos..][0..hl], h_s[0..hl]);
                pos += hl;
            }
            if (sl > 0) {
                @memcpy(tmp[pos..][0..sl], s_s[0..sl]);
                pos += sl;
            }
            if (rl > 0) {
                @memcpy(tmp[pos..][0..rl], r_s[0..rl]);
                pos += rl;
            }
            const cfiles = if (c.files_ptr) |p| p[0..c.file_count] else &[_]abi.GitFileStatusV1{};
            writeGitFileList(tmp, &pos, cfiles);
        }
        try rt.writeSlice(dst_ptr, tmp[0..pos]);
        return @intCast(pos);
    }

    fn handlePluginImport(self: *WasmPluginInstance, rt: *WasmInstance, name: []const u8, args: []const Value) WasmError!?Value {
        const host = self.active_host orelse return null;
        const api = self.active_api orelse return null;
        const ui = api.ui;

        // 1. UI VTable (`wp_ui_*`)
        if (std.mem.startsWith(u8, name, "wp_ui_")) {
            const sub = name["wp_ui_".len..];
            if (std.mem.eql(u8, sub, "get_pass")) {
                return .{ .i32 = ui.get_pass(host) };
            } else if (std.mem.eql(u8, sub, "begin_column")) {
                ui.begin_column(host, try argF32(args, 0), try argF32(args, 1), try argF32(args, 2), try argF32(args, 3));
                return null;
            } else if (std.mem.eql(u8, sub, "begin_row")) {
                ui.begin_row(host, try argF32(args, 0), try argF32(args, 1), try argF32(args, 2), try argF32(args, 3));
                return null;
            } else if (std.mem.eql(u8, sub, "end_box")) {
                ui.end_box(host);
                return null;
            } else if (std.mem.eql(u8, sub, "begin_scroll_panel")) {
                const id = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                ui.begin_scroll_panel(host, abi.AbiSlice.fromZig(id), try argF32(args, 2), try argF32(args, 3), try argF32(args, 4), try argF32(args, 5));
                return null;
            } else if (std.mem.eql(u8, sub, "end_scroll_panel")) {
                ui.end_scroll_panel(host);
                return null;
            } else if (std.mem.eql(u8, sub, "spacer")) {
                ui.spacer(host, try argF32(args, 0), try argF32(args, 1));
                return null;
            } else if (std.mem.eql(u8, sub, "divider")) {
                ui.divider(host);
                return null;
            } else if (std.mem.eql(u8, sub, "push_id")) {
                const id = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                ui.push_id(host, abi.AbiSlice.fromZig(id));
                return null;
            } else if (std.mem.eql(u8, sub, "pop_id")) {
                ui.pop_id(host);
                return null;
            } else if (std.mem.eql(u8, sub, "label")) {
                const text = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                ui.label(host, abi.AbiSlice.fromZig(text), @intCast(try argU32(args, 2)));
                return null;
            } else if (std.mem.eql(u8, sub, "button")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const ok = ui.button(host, abi.AbiSlice.fromZig(lbl), try argF32(args, 2), try argF32(args, 3));
                return .{ .i32 = @intFromBool(ok) };
            } else if (std.mem.eql(u8, sub, "toolbar_icon_btn")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const icon: abi.PluginToolbarIcon = intToEnumOr(abi.PluginToolbarIcon, try argU32(args, 2), .play);
                const ok = ui.toolbar_icon_btn(host, abi.AbiSlice.fromZig(lbl), icon, try argF32(args, 3), try argF32(args, 4), (try argU32(args, 5)) != 0);
                return .{ .i32 = @intFromBool(ok) };
            } else if (std.mem.eql(u8, sub, "dropdown_select")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const disp = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
                const ok = ui.dropdown_select(host, abi.AbiSlice.fromZig(lbl), abi.AbiSlice.fromZig(disp), try argF32(args, 4), try argF32(args, 5), (try argU32(args, 6)) != 0);
                return .{ .i32 = @intFromBool(ok) };
            } else if (std.mem.eql(u8, sub, "reserve_dropdown_overlay")) {
                return .{ .i32 = @intFromBool(ui.reserve_dropdown_overlay(host, try argF32(args, 0))) };
            } else if (std.mem.eql(u8, sub, "begin_dropdown_overlay")) {
                ui.begin_dropdown_overlay(host);
                return null;
            } else if (std.mem.eql(u8, sub, "end_dropdown_overlay")) {
                ui.end_dropdown_overlay(host);
                return null;
            } else if (std.mem.eql(u8, sub, "collapsible_section")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const exp_ptr = try argU32(args, 2);
                const badge = try readSliceOpt(rt, try argU32(args, 3), try argU32(args, 4));
                const exp_b = try rt.readSlice(exp_ptr, 1);
                var exp: bool = (exp_b[0] != 0);
                const ok = ui.collapsible_section(host, abi.AbiSlice.fromZig(lbl), &exp, abi.AbiSlice.fromZig(badge));
                try rt.writeSlice(exp_ptr, &.{@intFromBool(exp)});
                return .{ .i32 = @intFromBool(ok) };
            } else if (std.mem.eql(u8, sub, "collapsible_section_with_action")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const exp_ptr = try argU32(args, 2);
                const badge = try readSliceOpt(rt, try argU32(args, 3), try argU32(args, 4));
                const act = try readSliceOpt(rt, try argU32(args, 5), try argU32(args, 6));
                const exp_b = try rt.readSlice(exp_ptr, 1);
                var exp: bool = (exp_b[0] != 0);
                const res = ui.collapsible_section_with_action(host, abi.AbiSlice.fromZig(lbl), &exp, abi.AbiSlice.fromZig(badge), abi.AbiSlice.fromZig(act));
                try rt.writeSlice(exp_ptr, &.{@intFromBool(exp)});
                return .{ .i32 = res };
            } else if (std.mem.eql(u8, sub, "tree_folder_node")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const indent: u8 = @intCast(try argU32(args, 2));
                const exp_ptr = try argU32(args, 3);
                const meta = try readSliceOpt(rt, try argU32(args, 4), try argU32(args, 5));
                const exp_b = try rt.readSlice(exp_ptr, 1);
                var exp: bool = (exp_b[0] != 0);
                const ok = ui.tree_folder_node(host, abi.AbiSlice.fromZig(lbl), indent, &exp, abi.AbiSlice.fromZig(meta));
                try rt.writeSlice(exp_ptr, &.{@intFromBool(exp)});
                return .{ .i32 = @intFromBool(ok) };
            } else if (std.mem.eql(u8, sub, "chip")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                return .{ .i32 = @intFromBool(ui.chip(host, abi.AbiSlice.fromZig(lbl), (try argU32(args, 2)) != 0)) };
            } else if (std.mem.eql(u8, sub, "list_item")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const meta = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
                return .{ .i32 = @intFromBool(ui.list_item(host, abi.AbiSlice.fromZig(lbl), abi.AbiSlice.fromZig(meta), (try argU32(args, 4)) != 0)) };
            } else if (std.mem.eql(u8, sub, "list_item_ex")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const meta = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
                const icon = try readSliceOpt(rt, try argU32(args, 4), try argU32(args, 5));
                const act1 = try readSliceOpt(rt, try argU32(args, 6), try argU32(args, 7));
                const act2 = try readSliceOpt(rt, try argU32(args, 8), try argU32(args, 9));
                const res = ui.list_item_ex(
                    host,
                    abi.AbiSlice.fromZig(lbl),
                    abi.AbiSlice.fromZig(meta),
                    abi.AbiSlice.fromZig(icon),
                    abi.AbiSlice.fromZig(act1),
                    abi.AbiSlice.fromZig(act2),
                    @intCast(try argU32(args, 10)),
                    (try argU32(args, 11)) != 0,
                    @intCast(try argU32(args, 12)),
                );
                return .{ .i32 = res };
            } else if (std.mem.eql(u8, sub, "text_field") or std.mem.eql(u8, sub, "text_area")) {
                const id = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const buf_ptr = try argU32(args, 2);
                const len_ptr = try argU32(args, 3);
                const cap = try argU32(args, 4);
                const ph = try readSliceOpt(rt, try argU32(args, 5), try argU32(args, 6));
                if (cap == 0) return .{ .i32 = 0 };
                var cur_len: usize = @min(try rt.readU32(len_ptr), cap);
                const host_buf = try self.allocator.alloc(u8, cap);
                defer self.allocator.free(host_buf);
                if (cur_len > 0) {
                    const guest_bytes = try rt.readSlice(buf_ptr, @intCast(cur_len));
                    @memcpy(host_buf[0..cur_len], guest_bytes);
                }
                const flags = if (std.mem.eql(u8, sub, "text_field"))
                    ui.text_field(host, abi.AbiSlice.fromZig(id), host_buf.ptr, &cur_len, cap, abi.AbiSlice.fromZig(ph))
                else
                    ui.text_area(host, abi.AbiSlice.fromZig(id), host_buf.ptr, &cur_len, cap, abi.AbiSlice.fromZig(ph), try argF32(args, 7));
                const clamped = @min(cur_len, cap);
                if (clamped > 0) try rt.writeSlice(buf_ptr, host_buf[0..clamped]);
                try rt.writeU32(len_ptr, @intCast(clamped));
                return .{ .i32 = flags };
            } else if (std.mem.eql(u8, sub, "markdown")) {
                const src = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                ui.markdown(host, abi.AbiSlice.fromZig(src));
                return null;
            } else if (std.mem.eql(u8, sub, "waveform_view")) {
                const id = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const vcd = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
                ui.waveform_view(host, abi.AbiSlice.fromZig(id), abi.AbiSlice.fromZig(vcd), try argF32(args, 4));
                return null;
            } else if (std.mem.eql(u8, sub, "pdf_view")) {
                const id = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const path = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
                const bytes = try readSliceOpt(rt, try argU32(args, 4), try argU32(args, 5));
                ui.pdf_view(host, abi.AbiSlice.fromZig(id), abi.AbiSlice.fromZig(path), abi.AbiSlice.fromZig(bytes), try argF32(args, 6));
                return null;
            } else if (std.mem.eql(u8, sub, "compute_virtual_range")) {
                var vr: abi.VirtualRangeV1 = .{};
                ui.compute_virtual_range(host, try argU32(args, 0), try argF32(args, 1), try argU32(args, 2), &vr);
                const wr = wp.WasmVirtualRange{
                    .first = @intCast(vr.first),
                    .end = @intCast(vr.end),
                    .top_spacer_h = vr.top_spacer_h,
                    .bottom_spacer_h = vr.bottom_spacer_h,
                };
                try rt.writeSlice(try argU32(args, 3), std.mem.asBytes(&wr));
                return null;
            } else if (std.mem.eql(u8, sub, "ring_gauge")) {
                const lbl = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
                const val = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
                ui.ring_gauge(host, abi.AbiSlice.fromZig(lbl), abi.AbiSlice.fromZig(val), try argF32(args, 4), @intCast(try argU32(args, 5)), try argF32(args, 6));
                return null;
            } else if (std.mem.eql(u8, sub, "progress_bar")) {
                ui.progress_bar(host, try argF32(args, 0), @intCast(try argU32(args, 1)), try argF32(args, 2), try argF32(args, 3));
                return null;
            }
            return error.UnknownImport;
        }

        // 2. Host Services (`wp_*`)
        if (std.mem.eql(u8, name, "wp_use_state_load")) {
            const key = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const size = try argU32(args, 2);
            const align_log2: u8 = @intCast(try argU32(args, 3));
            const type_hash = try argU64(args, 4);
            const dst_ptr = try argU32(args, 5);
            var initialized: bool = false;
            const host_ptr = api.use_state_raw(host, abi.AbiSlice.fromZig(key), size, align_log2, type_hash, &initialized);
            if (initialized and size > 0) {
                try rt.writeSlice(dst_ptr, host_ptr[0..size]);
            }
            return .{ .i32 = @intFromBool(initialized) };
        } else if (std.mem.eql(u8, name, "wp_use_state_save")) {
            const key = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const size = try argU32(args, 2);
            const align_log2: u8 = @intCast(try argU32(args, 3));
            const type_hash = try argU64(args, 4);
            const src_ptr = try argU32(args, 5);
            var initialized: bool = false;
            const host_ptr = api.use_state_raw(host, abi.AbiSlice.fromZig(key), size, align_log2, type_hash, &initialized);
            if (size > 0) {
                const guest_bytes = try rt.readSlice(src_ptr, size);
                @memcpy(host_ptr[0..size], guest_bytes);
            }
            return null;
        } else if (std.mem.eql(u8, name, "wp_get_active_buffer")) {
            const hdr_ptr = try argU32(args, 0);
            const path_ptr = try argU32(args, 1);
            const path_cap = try argU32(args, 2);
            const text_ptr = try argU32(args, 3);
            const text_cap = try argU32(args, 4);
            var raw: abi.BufferInfoV1 = .{};
            if (!api.get_active_buffer(host, &raw)) return .{ .i32 = 0 };
            const path_s = raw.file_path.toZig();
            const text_s = raw.text.toZig();
            const hdr = wp.WasmBufferInfoHeader{
                .buffer_id = raw.buffer_id,
                .line_count = raw.line_count,
                .cursor_offset = @intCast(raw.cursor_offset),
                .selection_anchor = @intCast(raw.selection_anchor),
                .cursor_line = raw.cursor_line,
                .cursor_col = raw.cursor_col,
                .edit_version = raw.edit_version,
                .is_dirty = @intFromBool(raw.is_dirty),
                .file_path_len = @intCast(@min(path_s.len, path_cap)),
                .text_len = @intCast(text_s.len),
            };
            try rt.writeSlice(hdr_ptr, std.mem.asBytes(&hdr));
            if (hdr.file_path_len > 0) {
                try rt.writeSlice(path_ptr, path_s[0..hdr.file_path_len]);
            }
            if (text_s.len > 0) {
                if (text_s.len <= text_cap) {
                    try rt.writeSlice(text_ptr, text_s);
                } else {
                    if (self.cached_active_buf_text.len > 0) self.allocator.free(self.cached_active_buf_text);
                    self.cached_active_buf_text = try self.allocator.dupe(u8, text_s);
                }
            }
            return .{ .i32 = 1 };
        } else if (std.mem.eql(u8, name, "wp_read_active_buffer_text")) {
            const dst_ptr = try argU32(args, 0);
            const dst_cap = try argU32(args, 1);
            const n = @min(self.cached_active_buf_text.len, dst_cap);
            if (n > 0) try rt.writeSlice(dst_ptr, self.cached_active_buf_text[0..n]);
            return .{ .i32 = @bitCast(@as(u32, @intCast(n))) };
        } else if (std.mem.eql(u8, name, "wp_get_line_range")) {
            const lr = api.get_line_range(host, try argU32(args, 0), try argU32(args, 1));
            try rt.writeU32(try argU32(args, 2), @intCast(lr.start));
            try rt.writeU32(try argU32(args, 3), @intCast(lr.end));
            return null;
        } else if (std.mem.eql(u8, name, "wp_offset_to_line_col")) {
            var l: u32 = 0;
            var c: u32 = 0;
            api.offset_to_line_col(host, try argU32(args, 0), try argU32(args, 1), &l, &c);
            try rt.writeU32(try argU32(args, 2), l);
            try rt.writeU32(try argU32(args, 3), c);
            return null;
        } else if (std.mem.eql(u8, name, "wp_replace_buffer_range")) {
            const bid = try argU32(args, 0);
            const start = try argU32(args, 1);
            const end = try argU32(args, 2);
            const text = try readSliceOpt(rt, try argU32(args, 3), try argU32(args, 4));
            return .{ .i32 = @intFromBool(api.replace_buffer_range(host, bid, start, end, abi.AbiSlice.fromZig(text))) };
        } else if (std.mem.eql(u8, name, "wp_set_cursor_and_scroll")) {
            api.set_cursor_and_scroll(host, try argU32(args, 0), try argU32(args, 1), try argU32(args, 2));
            return null;
        } else if (std.mem.eql(u8, name, "wp_register_command")) {
            const id = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const title = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
            const cat = try readSliceOpt(rt, try argU32(args, 4), try argU32(args, 5));
            const hint = try readSliceOpt(rt, try argU32(args, 6), try argU32(args, 7));
            return .{ .i32 = @intFromBool(api.register_command(host, abi.AbiSlice.fromZig(id), abi.AbiSlice.fromZig(title), abi.AbiSlice.fromZig(cat), abi.AbiSlice.fromZig(hint))) };
        } else if (std.mem.eql(u8, name, "wp_set_completions")) {
            const bid = try argU32(args, 0);
            const off = try argU32(args, 1);
            const ptr = try argU32(args, 2);
            const count = try argU32(args, 3);
            if (count == 0 or ptr == 0) {
                api.set_completions(host, bid, off, null, 0);
                return null;
            }
            const items = try self.allocator.alloc(abi.CompletionItemV1, count);
            defer self.allocator.free(items);
            const wire_bytes = try rt.readSlice(ptr, count * @sizeOf(wp.WasmCompletionItem));
            for (0..count) |i| {
                var w: wp.WasmCompletionItem = undefined;
                @memcpy(std.mem.asBytes(&w), wire_bytes[i * @sizeOf(wp.WasmCompletionItem) ..][0..@sizeOf(wp.WasmCompletionItem)]);
                items[i] = .{
                    .label = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.label_ptr, w.label_len)),
                    .detail = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.detail_ptr, w.detail_len)),
                    .insert_text = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.insert_ptr, w.insert_len)),
                    .kind = w.kind,
                    .replace_prefix_len = w.replace_prefix_len,
                };
            }
            api.set_completions(host, bid, off, items.ptr, items.len);
            return null;
        } else if (std.mem.eql(u8, name, "wp_open_waveform_preview")) {
            const vcd = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            api.open_waveform_preview(host, abi.AbiSlice.fromZig(vcd), (try argU32(args, 2)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_open_pdf_preview")) {
            const path = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const bytes = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
            api.open_pdf_preview(host, abi.AbiSlice.fromZig(path), abi.AbiSlice.fromZig(bytes), (try argU32(args, 4)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_open_git_diff")) {
            const path = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const sha = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
            api.open_git_diff(host, abi.AbiSlice.fromZig(path), abi.AbiSlice.fromZig(sha), (try argU32(args, 4)) != 0, (try argU32(args, 5)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_open_file_path")) {
            const path = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            return .{ .i32 = @intFromBool(api.open_file_path(host, abi.AbiSlice.fromZig(path))) };
        } else if (std.mem.eql(u8, name, "wp_get_workspace_root")) {
            const dst_ptr = try argU32(args, 0);
            const dst_cap = try argU32(args, 1);
            const ws = api.get_workspace_root(host).toZig();
            const n = @min(ws.len, dst_cap);
            if (n > 0) try rt.writeSlice(dst_ptr, ws[0..n]);
            return .{ .i32 = @bitCast(@as(u32, @intCast(ws.len))) };
        } else if (std.mem.eql(u8, name, "wp_sync_workspace_git")) {
            api.sync_workspace_git(host, (try argU32(args, 0)) != 0, (try argU32(args, 1)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_get_git_status")) {
            var snap: abi.GitStatusSnapshotV1 = .{};
            if (!api.get_git_status(host, &snap)) return .{ .i32 = 0 };
            const dst_ptr = try argU32(args, 0);
            const dst_cap = try argU32(args, 1);
            const n = try self.serializeGitStatus(&snap, rt, dst_ptr, dst_cap);
            return .{ .i32 = @bitCast(n) };
        } else if (std.mem.eql(u8, name, "wp_git_action")) {
            const act: abi.GitActionV1 = intToEnumOr(abi.GitActionV1, try argU32(args, 0), .refresh);
            const str = try readSliceOpt(rt, try argU32(args, 1), try argU32(args, 2));
            return .{ .i32 = @intFromBool(api.git_action(host, act, abi.AbiSlice.fromZig(str))) };
        } else if (std.mem.eql(u8, name, "wp_run_terminal_command")) {
            const cmd = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            api.run_terminal_command(host, abi.AbiSlice.fromZig(cmd));
            return null;
        } else if (std.mem.eql(u8, name, "wp_toggle_bottom_panel")) {
            api.toggle_bottom_panel(host);
            return null;
        } else if (std.mem.eql(u8, name, "wp_set_status_notice")) {
            const msg = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            api.set_status_notice(host, abi.AbiSlice.fromZig(msg));
            return null;
        } else if (std.mem.eql(u8, name, "wp_request_continuous_redraw")) {
            api.request_continuous_redraw(host);
            return null;
        } else if (std.mem.eql(u8, name, "wp_toggle_breakpoint")) {
            const path = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            return .{ .i32 = @intFromBool(api.toggle_breakpoint(host, abi.AbiSlice.fromZig(path), try argU32(args, 2))) };
        } else if (std.mem.eql(u8, name, "wp_clear_breakpoints")) {
            api.clear_breakpoints(host);
            return null;
        } else if (std.mem.eql(u8, name, "wp_get_breakpoints")) {
            const dst_ptr = try argU32(args, 0);
            const dst_cap = try argU32(args, 1);
            var bp_buf: [128]abi.BreakpointV1 = undefined;
            const total_bps = api.get_breakpoints(host, &bp_buf, bp_buf.len);
            const cnt = @min(total_bps, bp_buf.len);
            var total_bytes: usize = 4;
            for (bp_buf[0..cnt]) |bp| {
                total_bytes += @sizeOf(wp.WasmBreakpointRec) + @min(bp.file_path.len, std.math.maxInt(u16));
            }
            if (total_bytes > dst_cap or dst_ptr == 0) {
                return .{ .i32 = @bitCast(@as(u32, @intCast(total_bytes))) };
            }
            const tmp = try self.allocator.alloc(u8, total_bytes);
            defer self.allocator.free(tmp);
            std.mem.writeInt(u32, tmp[0..4], @intCast(cnt), .little);
            var pos: usize = 4;
            for (bp_buf[0..cnt]) |bp| {
                const ps = bp.file_path.toZig();
                const pl: u16 = @intCast(@min(ps.len, std.math.maxInt(u16)));
                const rec = wp.WasmBreakpointRec{
                    .line = bp.line,
                    .hit_count = bp.hit_count,
                    .enabled = @intFromBool(bp.enabled),
                    .path_len = pl,
                };
                @memcpy(tmp[pos..][0..@sizeOf(wp.WasmBreakpointRec)], std.mem.asBytes(&rec));
                pos += @sizeOf(wp.WasmBreakpointRec);
                if (pl > 0) {
                    @memcpy(tmp[pos..][0..pl], ps[0..pl]);
                    pos += pl;
                }
            }
            try rt.writeSlice(dst_ptr, tmp[0..pos]);
            return .{ .i32 = @bitCast(@as(u32, @intCast(pos))) };
        } else if (std.mem.eql(u8, name, "wp_set_breakpoint_enabled")) {
            api.set_breakpoint_enabled(host, try argU32(args, 0), (try argU32(args, 1)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_remove_breakpoint_at")) {
            api.remove_breakpoint_at(host, try argU32(args, 0));
            return null;
        } else if (std.mem.eql(u8, name, "wp_set_debug_location")) {
            const path = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
            api.set_debug_location(host, (try argU32(args, 0)) != 0, (try argU32(args, 1)) != 0, abi.AbiSlice.fromZig(path), try argU32(args, 4), (try argU32(args, 5)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_open_special_buffer")) {
            api.open_special_buffer(host, @intCast(try argU32(args, 0)), (try argU32(args, 1)) != 0);
            return null;
        } else if (std.mem.eql(u8, name, "wp_set_debug_virtual_texts")) {
            const path = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const ptr = try argU32(args, 2);
            const cnt = try argU32(args, 3);
            if (cnt == 0 or ptr == 0) {
                api.set_debug_virtual_texts(host, abi.AbiSlice.fromZig(path), null, 0);
                return null;
            }
            const items = try self.allocator.alloc(abi.DebugVirtualTextV1, cnt);
            defer self.allocator.free(items);
            const raw = try rt.readSlice(ptr, cnt * @sizeOf(wp.WasmDebugVirtualText));
            for (0..cnt) |i| {
                var w: wp.WasmDebugVirtualText = undefined;
                @memcpy(std.mem.asBytes(&w), raw[i * @sizeOf(wp.WasmDebugVirtualText) ..][0..@sizeOf(wp.WasmDebugVirtualText)]);
                items[i] = .{
                    .line_1based = w.line_1based,
                    .text = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.text_ptr, w.text_len)),
                };
            }
            api.set_debug_virtual_texts(host, abi.AbiSlice.fromZig(path), items.ptr, items.len);
            return null;
        } else if (std.mem.eql(u8, name, "wp_set_debug_vars")) {
            const ptr = try argU32(args, 0);
            const cnt = try argU32(args, 1);
            if (cnt == 0 or ptr == 0) {
                api.set_debug_vars(host, null, 0);
                return null;
            }
            const items = try self.allocator.alloc(abi.DebugVarV1, cnt);
            defer self.allocator.free(items);
            const raw = try rt.readSlice(ptr, cnt * @sizeOf(wp.WasmDebugVar));
            for (0..cnt) |i| {
                var w: wp.WasmDebugVar = undefined;
                @memcpy(std.mem.asBytes(&w), raw[i * @sizeOf(wp.WasmDebugVar) ..][0..@sizeOf(wp.WasmDebugVar)]);
                items[i] = .{
                    .name = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.name_ptr, w.name_len)),
                    .value = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.value_ptr, w.value_len)),
                    .type_name = abi.AbiSlice.fromZig(try readSliceOpt(rt, w.type_name_ptr, w.type_name_len)),
                    .is_arg = (w.is_arg != 0),
                    .is_global = (w.is_global != 0),
                    .changed = (w.changed != 0),
                };
            }
            api.set_debug_vars(host, items.ptr, items.len);
            return null;
        } else if (std.mem.eql(u8, name, "wp_get_debug_hover_expr")) {
            const dst_ptr = try argU32(args, 0);
            const dst_cap = try argU32(args, 1);
            const s = api.get_debug_hover_expr(host).toZig();
            const n = @min(s.len, dst_cap);
            if (n > 0) try rt.writeSlice(dst_ptr, s[0..n]);
            return .{ .i32 = @bitCast(@as(u32, @intCast(s.len))) };
        } else if (std.mem.eql(u8, name, "wp_set_debug_hover_result")) {
            const e = try readSliceOpt(rt, try argU32(args, 0), try argU32(args, 1));
            const v = try readSliceOpt(rt, try argU32(args, 2), try argU32(args, 3));
            const t = try readSliceOpt(rt, try argU32(args, 4), try argU32(args, 5));
            api.set_debug_hover_result(host, abi.AbiSlice.fromZig(e), abi.AbiSlice.fromZig(v), abi.AbiSlice.fromZig(t));
            return null;
        }

        return error.UnknownImport;
    }
};
