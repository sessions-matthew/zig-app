//! Retained Native Widget Descriptor, Event, and Backend Interface (`NativeWidgetBackend`).
//! Allows immediate-mode `ui.Context` widgets to synchronize retained native OS components
//! (`NSView`/`NSButton`/`NSTextField`/`NSSlider`, etc.) across the C-ABI plugin boundary.

const std = @import("std");
const geom = @import("geometry.zig");
const ux = @import("ux.zig");

pub const RectData = geom.RectData;
pub const FontRole = ux.FontRole;
pub const ThemePalette = ux.ThemePalette;

pub const NativeWidgetKind = enum(u8) {
    panel = 0,
    label = 1,
    button = 2,
    toggle = 3,
    slider = 4,
    dropdown = 5,
    text_field = 6,
    divider = 7,
    progress = 8,
    text_view = 9,
    pdf_view = 10,
    image_view = 11,
};

pub const NativeButtonVariant = enum(u8) {
    standard = 0,
    primary = 1,
    danger = 2,
    toolbar = 3,
    tab = 4,
};

pub const NativeWidgetFlags = packed struct(u16) {
    enabled: bool = true,
    selected: bool = false,
    focused: bool = false,
    borderless: bool = false,
    is_badge: bool = false,
    in_overlay: bool = false,
    is_sidebar: bool = false,
    is_search: bool = false,
    select_all_on_focus: bool = false,
    read_only: bool = false,
    word_wrap: bool = true,
    show_line_numbers: bool = false,
    apply_selection: bool = false,
    hidden: bool = false,
    _reserved: u2 = 0,
};

pub const NativeWidgetDesc = extern struct {
    wid: u64 = 0,
    kind: NativeWidgetKind = .panel,
    variant: u8 = 0,
    font_role: FontRole = .body,
    syntax_lang: u8 = 0,
    flags: NativeWidgetFlags = .{},
    icon_id: u8 = 0,
    _pad1: u8 = 0,

    bounds: RectData = .{},
    clip_rect: RectData = .{},

    font_size: f32 = 13.5,
    corner_radius: f32 = 0.0,
    border_width: f32 = 0.0,

    bg_color: u32 = 0,
    fg_color: u32 = 0,
    border_color: u32 = 0,
    accent_color: u32 = 0,

    bool_val: bool = false,
    _pad2: [3]u8 = @splat(0),
    float_val: f32 = 0.0,
    min_val: f32 = 0.0,
    max_val: f32 = 1.0,

    z_order: u32 = 0,
    sel_start: u32 = 0,
    sel_end: u32 = 0,
    visual_hash: u64 = 0,

    text_ptr: ?[*]const u8 = null,
    text_len: usize = 0,
    aux_text_ptr: ?[*]const u8 = null,
    aux_text_len: usize = 0,

    pub fn textSlice(self: NativeWidgetDesc) []const u8 {
        const ptr = self.text_ptr orelse return "";
        return ptr[0..self.text_len];
    }

    pub fn auxTextSlice(self: NativeWidgetDesc) []const u8 {
        const ptr = self.aux_text_ptr orelse return "";
        return ptr[0..self.aux_text_len];
    }

    pub fn withText(self: NativeWidgetDesc, text: []const u8) NativeWidgetDesc {
        var copy = self;
        copy.text_ptr = if (text.len > 0) text.ptr else null;
        copy.text_len = text.len;
        return copy;
    }

    pub fn withAuxText(self: NativeWidgetDesc, aux: []const u8) NativeWidgetDesc {
        var copy = self;
        copy.aux_text_ptr = if (aux.len > 0) aux.ptr else null;
        copy.aux_text_len = aux.len;
        return copy;
    }

    /// Computes a deterministic structural + content hash over a slice of descriptors
    /// (including string payload bytes) so unchanged frames skip host sync cleanly.
    pub fn computeDigest(descs: []const NativeWidgetDesc) u64 {
        var h = std.hash.Wyhash.init(0x5A17_A71E_0000_0001);
        const len_val: usize = descs.len;
        h.update(std.mem.asBytes(&len_val));
        for (descs) |d| {
            h.update(std.mem.asBytes(&d.wid));
            h.update(&.{ @backingInt(d.kind), d.variant, @backingInt(d.font_role), d.syntax_lang });
            const flags_bits: u16 = @bitCast(d.flags);
            h.update(std.mem.asBytes(&flags_bits));
            h.update(&.{d.icon_id});
            h.update(std.mem.asBytes(&d.bounds));
            h.update(std.mem.asBytes(&d.clip_rect));
            h.update(std.mem.asBytes(&d.font_size));
            h.update(std.mem.asBytes(&d.corner_radius));
            h.update(std.mem.asBytes(&d.border_width));
            h.update(std.mem.asBytes(&d.bg_color));
            h.update(std.mem.asBytes(&d.fg_color));
            h.update(std.mem.asBytes(&d.border_color));
            h.update(std.mem.asBytes(&d.accent_color));
            h.update(&.{@intFromBool(d.bool_val)});
            h.update(std.mem.asBytes(&d.float_val));
            h.update(std.mem.asBytes(&d.min_val));
            h.update(std.mem.asBytes(&d.max_val));
            h.update(std.mem.asBytes(&d.z_order));
            h.update(std.mem.asBytes(&d.sel_start));
            h.update(std.mem.asBytes(&d.sel_end));
            h.update(std.mem.asBytes(&d.visual_hash));
            const txt = d.textSlice();
            h.update(std.mem.asBytes(&txt.len));
            if (txt.len > 0) h.update(txt);
            const aux = d.auxTextSlice();
            h.update(std.mem.asBytes(&aux.len));
            if (aux.len > 0) h.update(aux);
        }
        const out = h.final();
        return if (out == 0) 1 else out;
    }
};

pub const NativeWidgetEventKind = enum(u8) {
    none = 0,
    clicked = 1,
    toggled = 2,
    value_changed = 3,
    text_changed = 4,
    text_submitted = 5,
    text_escaped = 6,
    focus_gained = 7,
    focus_lost = 8,
    selection_changed = 9,
    arrow_up = 10,
    arrow_down = 11,
};

pub const NativeWidgetSelection = extern struct {
    cursor: u32 = 0,
    anchor: u32 = 0,
};

pub const NativeWidgetEvent = extern struct {
    wid: u64 = 0,
    kind: NativeWidgetEventKind = .none,
    bool_val: bool = false,
    _pad: [2]u8 = @splat(0),
    float_val: f32 = 0.0,
};

pub const NativeWidgetBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        syncWidgets: *const fn (ptr: *anyopaque, descs: []const NativeWidgetDesc, theme: *const ThemePalette) void,
        pollEvents: *const fn (ptr: *anyopaque, out_events: []NativeWidgetEvent) usize,
        readWidgetText: *const fn (ptr: *anyopaque, wid: u64, out_buf: []u8) ?[]const u8,
        measureText: *const fn (ptr: *anyopaque, role: FontRole, font_size: f32, text: []const u8) ?f32,
        readWidgetSelection: ?*const fn (ptr: *anyopaque, wid: u64) ?NativeWidgetSelection = null,
    };

    pub inline fn syncWidgets(self: NativeWidgetBackend, descs: []const NativeWidgetDesc, theme: *const ThemePalette) void {
        self.vtable.syncWidgets(self.ptr, descs, theme);
    }

    pub inline fn pollEvents(self: NativeWidgetBackend, out_events: []NativeWidgetEvent) usize {
        return self.vtable.pollEvents(self.ptr, out_events);
    }

    pub inline fn readWidgetText(self: NativeWidgetBackend, wid: u64, out_buf: []u8) ?[]const u8 {
        return self.vtable.readWidgetText(self.ptr, wid, out_buf);
    }

    pub inline fn measureText(self: NativeWidgetBackend, role: FontRole, font_size: f32, text: []const u8) ?f32 {
        return self.vtable.measureText(self.ptr, role, font_size, text);
    }

    pub inline fn readWidgetSelection(self: NativeWidgetBackend, wid: u64) ?NativeWidgetSelection {
        const read_fn = self.vtable.readWidgetSelection orelse return null;
        return read_fn(self.ptr, wid);
    }
};
