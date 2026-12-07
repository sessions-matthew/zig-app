//! Host-side Native Widget Bridge & `HeadlessNativeBackend` (`src/platform/native_host.zig`).
//! Provides C-ABI trampolines for `PlatformContext` and a fully deterministic,
//! memory-safe headless native widget backend for testing without a GUI window server.

const std = @import("std");
const graphics = @import("graphics");
const app_api = @import("app_api.zig");

pub const NativeWidgetKind = graphics.NativeWidgetKind;
pub const NativeWidgetDesc = graphics.NativeWidgetDesc;
pub const NativeWidgetEventKind = graphics.NativeWidgetEventKind;
pub const NativeWidgetEvent = graphics.NativeWidgetEvent;
pub const NativeWidgetSelection = graphics.NativeWidgetSelection;
pub const NativeWidgetBackend = graphics.NativeWidgetBackend;
pub const ThemePalette = graphics.ThemePalette;
pub const FontRole = graphics.FontRole;

/// C-ABI host callback: synchronizes staged native widget descriptors into `*graphics.NativeWidgetBackend`
/// and drains any queued native widget events into `PlatformContext`.
pub fn hostSyncNativeWidgetsImpl(
    host_ptr: *anyopaque,
    descs_ptr: ?[*]const NativeWidgetDesc,
    descs_len: usize,
    theme: *const ThemePalette,
) callconv(.c) void {
    const backend_iface: *NativeWidgetBackend = @ptrCast(@alignCast(host_ptr));
    const descs: []const NativeWidgetDesc = if (descs_ptr != null and descs_len > 0)
        descs_ptr.?[0..descs_len]
    else
        &.{};
    backend_iface.syncWidgets(descs, theme);
}

pub fn hostReadNativeTextImpl(
    host_ptr: *anyopaque,
    wid: u64,
    out_ptr: [*]u8,
    out_cap: usize,
) callconv(.c) isize {
    const backend_iface: *const NativeWidgetBackend = @ptrCast(@alignCast(host_ptr));
    const slice = backend_iface.readWidgetText(wid, out_ptr[0..out_cap]) orelse return -1;
    return @intCast(slice.len);
}

pub fn hostReadNativeSelectionImpl(
    host_ptr: *anyopaque,
    wid: u64,
    cursor_out: *u32,
    anchor_out: *u32,
) callconv(.c) bool {
    const backend_iface: *const NativeWidgetBackend = @ptrCast(@alignCast(host_ptr));
    const sel = backend_iface.readWidgetSelection(wid) orelse return false;
    cursor_out.* = sel.cursor;
    anchor_out.* = sel.anchor;
    return true;
}

inline fn intToEnumOr(comptime E: type, val: anytype, fallback: E) E {
    inline for (@typeInfo(E).@"enum".field_values) |fv| {
        if (val == fv) return @fromBackingInt(@intCast(fv));
    }
    return fallback;
}

pub fn hostMeasureNativeTextImpl(
    host_ptr: *anyopaque,
    role_raw: u8,
    font_size: f32,
    text_ptr: ?[*]const u8,
    text_len: usize,
) callconv(.c) f32 {
    const backend_iface: *const NativeWidgetBackend = @ptrCast(@alignCast(host_ptr));
    const role = intToEnumOr(FontRole, role_raw, .body);
    const text: []const u8 = if (text_ptr != null and text_len > 0) text_ptr.?[0..text_len] else "";
    return backend_iface.measureText(role, font_size, text) orelse -1.0;
}

/// Deterministic, allocator-owned native widget backend for headless tests.
/// Duplicates all incoming text/aux strings so caller memory can be freed or unloaded safely.
pub const HeadlessNativeBackend = struct {
    pub const Entry = struct {
        desc: NativeWidgetDesc,
        text_buf: []const u8 = &.{},
        aux_buf: []const u8 = &.{},
        cursor: u32 = 0,
        anchor: u32 = 0,
        last_seen_epoch: u64 = 0,
    };

    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    events: std.ArrayListUnmanaged(NativeWidgetEvent) = .empty,
    epoch: u64 = 0,
    font_sizes: graphics.FontSizes = .{},

    sync_calls: usize = 0,
    mounted_count: usize = 0,
    updated_count: usize = 0,
    moved_count: usize = 0,
    removed_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) HeadlessNativeBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HeadlessNativeBackend) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (entry.text_buf.len > 0) self.allocator.free(entry.text_buf);
            if (entry.aux_buf.len > 0) self.allocator.free(entry.aux_buf);
        }
        self.entries.deinit(self.allocator);
        self.events.deinit(self.allocator);
    }

    pub fn backend(self: *HeadlessNativeBackend) NativeWidgetBackend {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn findWidget(self: *const HeadlessNativeBackend, wid: u64) ?*const Entry {
        return self.entries.getPtr(wid);
    }

    pub fn widgetCount(self: *const HeadlessNativeBackend) usize {
        return self.entries.count();
    }

    pub fn countByKind(self: *const HeadlessNativeBackend, kind: NativeWidgetKind) usize {
        var n: usize = 0;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (entry.desc.kind == kind) n += 1;
        }
        return n;
    }

    pub fn simulateClick(self: *HeadlessNativeBackend, wid: u64) void {
        self.events.append(self.allocator, .{ .wid = wid, .kind = .clicked }) catch {};
    }

    pub fn simulateToggle(self: *HeadlessNativeBackend, wid: u64, val: bool) void {
        if (self.entries.getPtr(wid)) |entry| {
            entry.desc.bool_val = val;
        }
        self.events.append(self.allocator, .{ .wid = wid, .kind = .toggled, .bool_val = val }) catch {};
    }

    pub fn simulateSlider(self: *HeadlessNativeBackend, wid: u64, val: f32) void {
        if (self.entries.getPtr(wid)) |entry| {
            entry.desc.float_val = val;
        }
        self.events.append(self.allocator, .{ .wid = wid, .kind = .value_changed, .float_val = val }) catch {};
    }

    pub fn simulateTextEdit(self: *HeadlessNativeBackend, wid: u64, new_text: []const u8) void {
        if (self.entries.getPtr(wid)) |entry| {
            if (entry.text_buf.len > 0) self.allocator.free(entry.text_buf);
            entry.text_buf = if (new_text.len > 0) (self.allocator.dupe(u8, new_text) catch &.{}) else &.{};
            entry.desc = entry.desc.withText(entry.text_buf);
            entry.cursor = @intCast(entry.text_buf.len);
            entry.anchor = entry.cursor;
        }
        self.events.append(self.allocator, .{ .wid = wid, .kind = .text_changed }) catch {};
    }

    pub fn simulateSelection(self: *HeadlessNativeBackend, wid: u64, anchor: u32, cursor: u32) void {
        if (self.entries.getPtr(wid)) |entry| {
            const max_len: u32 = @intCast(entry.text_buf.len);
            entry.anchor = @min(anchor, max_len);
            entry.cursor = @min(cursor, max_len);
        }
        self.events.append(self.allocator, .{ .wid = wid, .kind = .selection_changed }) catch {};
    }

    pub fn simulateTextSubmit(self: *HeadlessNativeBackend, wid: u64) void {
        self.events.append(self.allocator, .{ .wid = wid, .kind = .text_submitted }) catch {};
    }

    pub fn simulateTextEscape(self: *HeadlessNativeBackend, wid: u64) void {
        self.events.append(self.allocator, .{ .wid = wid, .kind = .text_escaped }) catch {};
    }

    pub fn simulateTextArrowUp(self: *HeadlessNativeBackend, wid: u64) void {
        self.events.append(self.allocator, .{ .wid = wid, .kind = .arrow_up }) catch {};
    }

    pub fn simulateTextArrowDown(self: *HeadlessNativeBackend, wid: u64) void {
        self.events.append(self.allocator, .{ .wid = wid, .kind = .arrow_down }) catch {};
    }

    pub fn flushEventsToContext(self: *HeadlessNativeBackend, ctx: *app_api.PlatformContext) void {
        var buf: [32]NativeWidgetEvent = undefined;
        const n = pollEventsImpl(self, &buf);
        for (buf[0..n]) |ev| {
            ctx.pushNativeEvent(ev);
        }
    }

    const vtable = NativeWidgetBackend.VTable{
        .syncWidgets = syncWidgetsImpl,
        .pollEvents = pollEventsImpl,
        .readWidgetText = readWidgetTextImpl,
        .measureText = measureTextImpl,
        .readWidgetSelection = readWidgetSelectionImpl,
    };

    fn syncWidgetsImpl(ptr: *anyopaque, descs: []const NativeWidgetDesc, _: *const ThemePalette) void {
        const self: *HeadlessNativeBackend = @ptrCast(@alignCast(ptr));
        self.sync_calls += 1;
        self.epoch += 1;
        const epoch = self.epoch;

        for (descs) |raw_d| {
            const txt = raw_d.textSlice();
            const aux = raw_d.auxTextSlice();
            if (self.entries.getPtr(raw_d.wid)) |entry| {
                if (entry.desc.kind != raw_d.kind) {
                    self.removed_count += 1;
                    self.mounted_count += 1;
                    if (entry.text_buf.len > 0) self.allocator.free(entry.text_buf);
                    if (entry.aux_buf.len > 0) self.allocator.free(entry.aux_buf);
                    entry.text_buf = if (txt.len > 0) (self.allocator.dupe(u8, txt) catch &.{}) else &.{};
                    entry.aux_buf = if (aux.len > 0) (self.allocator.dupe(u8, aux) catch &.{}) else &.{};
                    entry.desc = raw_d.withText(entry.text_buf).withAuxText(entry.aux_buf);
                    entry.last_seen_epoch = epoch;
                    continue;
                }

                const moved = !std.meta.eql(entry.desc.bounds, raw_d.bounds) or !std.meta.eql(entry.desc.clip_rect, raw_d.clip_rect);
                if (moved) self.moved_count += 1;

                const text_changed = !std.mem.eql(u8, entry.text_buf, txt);
                const aux_changed = !std.mem.eql(u8, entry.aux_buf, aux);
                const visual_changed = (entry.desc.visual_hash != raw_d.visual_hash) or text_changed or aux_changed;
                if (visual_changed) self.updated_count += 1;

                if (text_changed) {
                    if (entry.text_buf.len > 0) self.allocator.free(entry.text_buf);
                    entry.text_buf = if (txt.len > 0) (self.allocator.dupe(u8, txt) catch &.{}) else &.{};
                }
                if (aux_changed) {
                    if (entry.aux_buf.len > 0) self.allocator.free(entry.aux_buf);
                    entry.aux_buf = if (aux.len > 0) (self.allocator.dupe(u8, aux) catch &.{}) else &.{};
                }
                entry.desc = raw_d.withText(entry.text_buf).withAuxText(entry.aux_buf);
                if (raw_d.flags.apply_selection) {
                    const max_len: u32 = @intCast(entry.text_buf.len);
                    entry.anchor = @min(raw_d.sel_start, max_len);
                    entry.cursor = @min(raw_d.sel_end, max_len);
                }
                entry.last_seen_epoch = epoch;
            } else {
                const owned_txt: []const u8 = if (txt.len > 0) (self.allocator.dupe(u8, txt) catch &.{}) else &.{};
                const owned_aux: []const u8 = if (aux.len > 0) (self.allocator.dupe(u8, aux) catch &.{}) else &.{};
                const max_len: u32 = @intCast(owned_txt.len);
                const entry = Entry{
                    .desc = raw_d.withText(owned_txt).withAuxText(owned_aux),
                    .text_buf = owned_txt,
                    .aux_buf = owned_aux,
                    .cursor = if (raw_d.flags.apply_selection) @min(raw_d.sel_end, max_len) else 0,
                    .anchor = if (raw_d.flags.apply_selection) @min(raw_d.sel_start, max_len) else 0,
                    .last_seen_epoch = epoch,
                };
                self.entries.put(self.allocator, raw_d.wid, entry) catch {
                    if (owned_txt.len > 0) self.allocator.free(owned_txt);
                    if (owned_aux.len > 0) self.allocator.free(owned_aux);
                    continue;
                };
                self.mounted_count += 1;
            }
        }

        var to_remove: std.ArrayListUnmanaged(u64) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.last_seen_epoch != epoch) {
                to_remove.append(self.allocator, kv.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |wid| {
            if (self.entries.fetchRemove(wid)) |removed| {
                if (removed.value.text_buf.len > 0) self.allocator.free(removed.value.text_buf);
                if (removed.value.aux_buf.len > 0) self.allocator.free(removed.value.aux_buf);
                self.removed_count += 1;
            }
        }
    }

    fn pollEventsImpl(ptr: *anyopaque, out_events: []NativeWidgetEvent) usize {
        const self: *HeadlessNativeBackend = @ptrCast(@alignCast(ptr));
        const n = @min(out_events.len, self.events.items.len);
        if (n == 0) return 0;
        @memcpy(out_events[0..n], self.events.items[0..n]);
        const rem = self.events.items.len - n;
        if (rem > 0) {
            std.mem.copyForwards(NativeWidgetEvent, self.events.items[0..rem], self.events.items[n..]);
        }
        self.events.items.len = rem;
        return n;
    }

    fn readWidgetTextImpl(ptr: *anyopaque, wid: u64, out_buf: []u8) ?[]const u8 {
        const self: *const HeadlessNativeBackend = @ptrCast(@alignCast(ptr));
        const entry = self.entries.getPtr(wid) orelse return null;
        var n = @min(out_buf.len, entry.text_buf.len);
        if (n < entry.text_buf.len) {
            while (n > 0 and (entry.text_buf[n] & 0b1100_0000) == 0b1000_0000) : (n -= 1) {}
        }
        if (n > 0) @memcpy(out_buf[0..n], entry.text_buf[0..n]);
        return out_buf[0..n];
    }

    fn readWidgetSelectionImpl(ptr: *anyopaque, wid: u64) ?NativeWidgetSelection {
        const self: *const HeadlessNativeBackend = @ptrCast(@alignCast(ptr));
        const entry = self.entries.getPtr(wid) orelse return null;
        return .{
            .cursor = @min(entry.cursor, @as(u32, @intCast(entry.text_buf.len))),
            .anchor = @min(entry.anchor, @as(u32, @intCast(entry.text_buf.len))),
        };
    }

    fn measureTextImpl(ptr: *anyopaque, role: FontRole, font_size: f32, text: []const u8) ?f32 {
        const self: *const HeadlessNativeBackend = @ptrCast(@alignCast(ptr));
        var sizes = self.font_sizes;
        switch (role) {
            .h1 => sizes.h1 = font_size,
            .h2 => sizes.h2 = font_size,
            .h3 => sizes.h3 = font_size,
            .title => sizes.title = font_size,
            .body, .body_bold, .body_italic, .body_bold_italic => sizes.body = font_size,
            .mono => sizes.mono = font_size,
            .code => sizes.code = font_size,
        }
        return sizes.estimateTextWidth(role, text);
    }
};

test "HeadlessNativeBackend owns string bytes safely across caller mutation and tracks mount/move/update/remove" {
    var hb = HeadlessNativeBackend.init(std.testing.allocator);
    defer hb.deinit();
    var iface = hb.backend();

    var pctx = app_api.PlatformContext{ .width = 400, .height = 300 };
    pctx.bindNativeBackend(&iface);

    var label_buf = "Initial Button".*;
    const desc1 = (NativeWidgetDesc{
        .wid = 101,
        .kind = .button,
        .bounds = graphics.Rect.xywh(10, 10, 120, 36),
        .clip_rect = graphics.Rect.xywh(0, 0, 400, 300),
        .visual_hash = 11,
    }).withText(&label_buf);

    pctx.syncNativeWidgets(&.{desc1}, ThemePalette.dark);
    // Simulate plugin dlclose / buffer overwrite after sync
    @memset(&label_buf, 'X');

    const mounted = hb.findWidget(101).?;
    try std.testing.expectEqualStrings("Initial Button", mounted.desc.textSlice());
    try std.testing.expectEqual(@as(usize, 1), hb.mounted_count);

    // Move + update
    const desc2 = (NativeWidgetDesc{
        .wid = 101,
        .kind = .button,
        .bounds = graphics.Rect.xywh(20, 30, 120, 36),
        .clip_rect = graphics.Rect.xywh(0, 0, 400, 300),
        .visual_hash = 22,
    }).withText("Updated");
    pctx.syncNativeWidgets(&.{desc2}, ThemePalette.dark);
    try std.testing.expectEqual(@as(usize, 1), hb.moved_count);
    try std.testing.expectEqual(@as(usize, 1), hb.updated_count);
    try std.testing.expectEqualStrings("Updated", hb.findWidget(101).?.desc.textSlice());

    // Simulate click & edit event delivery + consumption
    hb.simulateClick(101);
    hb.flushEventsToContext(&pctx);
    try std.testing.expect(pctx.consumeNativeEvent(101, .clicked) != null);
    try std.testing.expect(pctx.consumeNativeEvent(101, .clicked) == null);

    // Remove by syncing empty list
    pctx.syncNativeWidgets(&.{}, ThemePalette.dark);
    try std.testing.expectEqual(@as(usize, 0), hb.widgetCount());
    try std.testing.expectEqual(@as(usize, 1), hb.removed_count);
}
