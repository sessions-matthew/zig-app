//! macOS AppKit Retained Native Widget Backend (`src/platform/macos/native_widgets.zig`).
//! Reconciles `graphics.NativeWidgetDesc` slices into real `NSView`/`NSButton`/`NSTextField`/`NSSlider`
//! subviews hosted in a flipped `ZNativeOverlayView` above `CAMetalLayer`, while keeping all
//! target/delegate callbacks inside the host executable for `.dylib` hot-reload safety.

const std = @import("std");
const builtin = @import("builtin");
const graphics = @import("graphics");
const app_api = @import("../app_api.zig");
const objc = @import("objc.zig");

pub const NativeWidgetKind = graphics.NativeWidgetKind;
pub const NativeButtonVariant = graphics.NativeButtonVariant;
pub const NativeWidgetDesc = graphics.NativeWidgetDesc;
pub const NativeWidgetEventKind = graphics.NativeWidgetEventKind;
pub const NativeWidgetEvent = graphics.NativeWidgetEvent;
pub const NativeWidgetSelection = graphics.NativeWidgetSelection;
pub const NativeWidgetBackend = graphics.NativeWidgetBackend;
pub const ThemePalette = graphics.ThemePalette;
pub const FontRole = graphics.FontRole;

const StubBackend = struct {
    pub fn init(_: std.mem.Allocator, _: *bool) StubBackend {
        return .{};
    }
    pub fn deinit(_: *StubBackend) void {}
    pub fn bindParentView(_: *StubBackend, _: ?*anyopaque) void {}
    pub fn backend(self: *StubBackend) NativeWidgetBackend {
        return .{
            .ptr = self,
            .vtable = &.{
                .syncWidgets = struct {
                    fn f(_: *anyopaque, _: []const NativeWidgetDesc, _: *const ThemePalette) void {}
                }.f,
                .pollEvents = struct {
                    fn f(_: *anyopaque, _: []NativeWidgetEvent) usize {
                        return 0;
                    }
                }.f,
                .readWidgetText = struct {
                    fn f(_: *anyopaque, _: u64, _: []u8) ?[]const u8 {
                        return null;
                    }
                }.f,
                .measureText = struct {
                    fn f(_: *anyopaque, _: FontRole, _: f32, _: []const u8) ?f32 {
                        return null;
                    }
                }.f,
                .readWidgetSelection = struct {
                    fn f(_: *anyopaque, _: u64) ?NativeWidgetSelection {
                        return null;
                    }
                }.f,
            },
        };
    }
    pub fn hitTestControl(_: *const StubBackend, _: f32, _: f32) bool {
        return false;
    }
    pub fn hitTestScrollable(_: *const StubBackend, _: f32, _: f32) bool {
        return false;
    }
    pub fn isNativeResponderActive(_: *const StubBackend, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) bool {
        return false;
    }
    pub fn isNativeEditableResponderActive(_: *const StubBackend, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) bool {
        return false;
    }
    pub fn drainEventsToContext(_: *StubBackend, _: *app_api.PlatformContext) void {}
    pub fn captureOverlayPng(_: *const StubBackend, _: std.mem.Allocator) ?[]u8 {
        return null;
    }
};

const TargetEntry = struct {
    target_ptr: usize,
    backend: *MacNativeWidgetBackendImpl,
};

var g_targets: [128]TargetEntry = @splat(.{ .target_ptr = 0, .backend = undefined });
var g_classes_registered: bool = false;
var g_overlay_view_cls: objc.Class = null;
var g_passive_view_cls: objc.Class = null;
var g_blocking_panel_cls: objc.Class = null;
var g_passive_label_cls: objc.Class = null;
var g_visual_effect_cls: objc.Class = null;
var g_clip_view_cls: objc.Class = null;
var g_ruler_view_cls: objc.Class = null;
var g_metal_view_cls: objc.Class = null;
var g_action_target_cls: objc.Class = null;

fn registerTarget(target: objc.id, backend: *MacNativeWidgetBackendImpl) void {
    const key = @intFromPtr(target);
    for (&g_targets) |*slot| {
        if (slot.target_ptr == 0 or slot.target_ptr == key) {
            slot.* = .{ .target_ptr = key, .backend = backend };
            return;
        }
    }
}

fn unregisterTarget(target: objc.id) void {
    const key = @intFromPtr(target);
    for (&g_targets) |*slot| {
        if (slot.target_ptr == key) {
            slot.target_ptr = 0;
            return;
        }
    }
}

fn lookupBackendForTarget(target: objc.id) ?*MacNativeWidgetBackendImpl {
    const key = @intFromPtr(target);
    if (key == 0) return null;
    for (&g_targets) |slot| {
        if (slot.target_ptr == key) return slot.backend;
    }
    return null;
}

fn msgSendSuper1Point(sup: *const objc.objc_super, sel: objc.SEL, pt: objc.NSPoint) objc.id {
    const fn_ptr: *const fn (*const objc.objc_super, objc.SEL, objc.NSPoint) callconv(.c) objc.id = @ptrCast(&objc.objc_msgSendSuper);
    return fn_ptr(sup, sel, pt);
}

fn onPassiveHitTest(_: objc.id, _: objc.SEL, _: objc.NSPoint) callconv(.c) objc.id {
    return null;
}

fn onViewIsFlipped(_: objc.id, _: objc.SEL) callconv(.c) bool {
    return true;
}

fn onTransparentContainerHitTest(self: objc.id, sel: objc.SEL, pt: objc.NSPoint) callconv(.c) objc.id {
    const NSView = objc.objc_getClass("NSView");
    const sup = objc.objc_super{ .receiver = self, .super_class = NSView };
    const hit = msgSendSuper1Point(&sup, sel, pt);
    if (hit == self) return null;
    return hit;
}

fn onTargetControlAction(self: objc.id, _: objc.SEL, sender: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    backend.handleControlAction(sender);
}

fn onControlTextDidBeginEditing(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const obj = objc.msgSend0(notif, objc.id, "object");
    backend.handleTextNotification(obj, .focus_gained);
}

fn onControlTextDidChange(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const obj = objc.msgSend0(notif, objc.id, "object");
    backend.handleTextNotification(obj, .text_changed);
}

fn onControlTextDidEndEditing(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const obj = objc.msgSend0(notif, objc.id, "object");
    backend.handleTextNotification(obj, .focus_lost);

    // Check if editing ended via Return key (NSTextMovement == 16 = NSReturnTextMovement)
    const user_info = objc.msgSend0(notif, objc.id, "userInfo");
    if (user_info != null) {
        const mv_num = objc.msgSend1(user_info, objc.id, "objectForKey:", objc.nsString("NSTextMovement"));
        if (mv_num != null) {
            const mv_val = objc.msgSend0(mv_num, isize, "integerValue");
            if (mv_val == 16) {
                backend.handleTextNotification(obj, .text_submitted);
            }
        }
    }
}

fn onControlDoCommandBySelector(
    self: objc.id,
    _: objc.SEL,
    control: objc.id,
    _: objc.id,
    command_sel: objc.SEL,
) callconv(.c) bool {
    const backend = lookupBackendForTarget(self) orelse return false;
    if (command_sel == objc.sel_registerName("insertNewline:")) {
        backend.handleTextNotification(control, .text_submitted);
        return true;
    }
    if (command_sel == objc.sel_registerName("cancelOperation:")) {
        backend.handleTextNotification(control, .text_escaped);
        return true;
    }
    if (command_sel == objc.sel_registerName("moveUp:")) {
        backend.handleTextNotification(control, .arrow_up);
        return true;
    }
    if (command_sel == objc.sel_registerName("moveDown:")) {
        backend.handleTextNotification(control, .arrow_down);
        return true;
    }
    return false;
}

fn onTextViewDidBeginEditing(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const tv = objc.msgSend0(notif, objc.id, "object");
    backend.handleTextNotification(tv, .focus_gained);
}

fn onTextViewDidChange(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const tv = objc.msgSend0(notif, objc.id, "object");
    if (tv != null) {
        if (backend.control_to_wid.get(@intFromPtr(tv))) |wid| {
            if (backend.entries.getPtr(wid)) |entry| {
                if (entry.aux_label_1 != null) {
                    const ns_str = objc.msgSend0(tv, objc.id, "string");
                    const str_len = if (ns_str != null) objc.msgSend0(ns_str, usize, "length") else 0;
                    const hide_ph = !entry.has_placeholder or (str_len > 0);
                    if (objc.msgSend0(entry.aux_label_1, bool, "isHidden") != hide_ph) {
                        _ = objc.msgSend1(entry.aux_label_1, void, "setHidden:", hide_ph);
                    }
                }
                if (entry.syntax_lang != 0 and entry.syntax_lang != @backingInt(graphics.SyntaxLanguage.ansi_spans)) {
                    const ns_str = objc.msgSend0(tv, objc.id, "string");
                    if (ns_str != null) {
                        if (objc.msgSend0(ns_str, ?[*:0]const u8, "UTF8String")) |cstr| {
                            MacNativeWidgetBackendImpl.applyTextViewSyntaxHighlighting(tv, entry, std.mem.span(cstr), &.{});
                        }
                    }
                }
                if (entry.show_line_numbers and entry.view != null) {
                    if (objc.msgSend0(entry.view, objc.id, "verticalRulerView")) |ruler| {
                        _ = objc.msgSend1(ruler, void, "setNeedsDisplay:", true);
                    }
                }
            }
        }
    }
    backend.handleTextNotification(tv, .text_changed);
}

fn onTextViewDidEndEditing(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const tv = objc.msgSend0(notif, objc.id, "object");
    backend.handleTextNotification(tv, .focus_lost);
}

fn onTextViewDidChangeSelection(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    const backend = lookupBackendForTarget(self) orelse return;
    if (notif == null) return;
    const tv = objc.msgSend0(notif, objc.id, "object");
    if (tv != null) {
        if (backend.control_to_wid.get(@intFromPtr(tv))) |wid| {
            if (backend.entries.getPtr(wid)) |entry| {
                if (entry.show_line_numbers and entry.view != null) {
                    if (objc.msgSend0(entry.view, objc.id, "verticalRulerView")) |ruler| {
                        _ = objc.msgSend1(ruler, void, "setNeedsDisplay:", true);
                    }
                }
            }
        }
    }
    backend.handleTextNotification(tv, .selection_changed);
}

fn onScrollBoundsChanged(self: objc.id, _: objc.SEL, notif: objc.id) callconv(.c) void {
    _ = self;
    if (notif == null) return;
    const clip_view = objc.msgSend0(notif, objc.id, "object");
    if (clip_view == null) return;
    const sv = objc.msgSend0(clip_view, objc.id, "superview");
    if (sv == null) return;
    const NSScrollView = objc.objc_getClass("NSScrollView");
    if (NSScrollView == null or !objc.msgSend1(sv, bool, "isKindOfClass:", NSScrollView)) return;
    if (objc.msgSend0(sv, objc.id, "verticalRulerView")) |ruler| {
        _ = objc.msgSend1(ruler, void, "setNeedsDisplay:", true);
    }
}

fn onBlockingMouseNoOp(_: objc.id, _: objc.SEL, _: objc.id) callconv(.c) void {}

fn countUtf16Newlines(ns_str: objc.id, start_u16: usize, end_u16: usize) usize {
    if (ns_str == null or end_u16 <= start_u16) return 0;
    var count: usize = 0;
    var buf: [512]u16 = undefined;
    var pos = start_u16;
    while (pos < end_u16) {
        const chunk = @min(end_u16 - pos, buf.len);
        _ = objc.msgSend2(ns_str, void, "getCharacters:range:", @as([*]u16, &buf), objc.NSRange{ .location = pos, .length = chunk });
        for (buf[0..chunk]) |ch| {
            if (ch == 0x000A) count += 1;
        }
        pos += chunk;
    }
    return count;
}

fn onRulerDrawHashMarksAndLabels(self: objc.id, _: objc.SEL, rect: objc.NSRect) callconv(.c) void {
    _ = rect;
    const sv = objc.msgSend0(self, objc.id, "scrollView");
    if (sv == null) return;
    const tv = objc.msgSend0(sv, objc.id, "documentView");
    if (tv == null) return;
    const bounds = objc.msgSend0(self, objc.NSRect, "bounds");
    if (bounds.size.width <= 1.0 or bounds.size.height <= 1.0) return;

    const bg_col = objc.msgSend0(tv, objc.id, "backgroundColor");
    const fg_col = objc.msgSend0(tv, objc.id, "textColor");
    const NSBezierPath = objc.objc_getClass("NSBezierPath");
    if (NSBezierPath != null and bg_col != null) {
        _ = objc.msgSend0(bg_col, void, "setFill");
        _ = objc.msgSend1(NSBezierPath, void, "fillRect:", bounds);
    }
    if (NSBezierPath != null and fg_col != null) {
        const div_col = objc.msgSend1(fg_col, objc.id, "colorWithAlphaComponent:", @as(objc.CGFloat, 0.14));
        if (div_col != null) {
            _ = objc.msgSend0(div_col, void, "setFill");
            _ = objc.msgSend1(NSBezierPath, void, "fillRect:", objc.NSRect{
                .origin = .{ .x = bounds.size.width - 1.0, .y = 0.0 },
                .size = .{ .width = 1.0, .height = bounds.size.height },
            });
        }
    }

    const lm = objc.msgSend0(tv, objc.id, "layoutManager");
    const tc = objc.msgSend0(tv, objc.id, "textContainer");
    const ns_str = objc.msgSend0(tv, objc.id, "string");
    if (lm == null or tc == null or ns_str == null) return;

    const mono_font = nsFontForRole(.mono, 11.0) orelse return;
    const muted_fg = if (fg_col != null)
        objc.msgSend1(fg_col, objc.id, "colorWithAlphaComponent:", @as(objc.CGFloat, 0.45))
    else
        null;
    const NSMutableDictionary = objc.objc_getClass("NSMutableDictionary");
    const NSMutableParagraphStyle = objc.objc_getClass("NSMutableParagraphStyle");
    if (NSMutableDictionary == null or NSMutableParagraphStyle == null) return;
    const pstyle = objc.msgSend0(objc.msgSend0(NSMutableParagraphStyle, objc.id, "alloc"), objc.id, "init");
    if (pstyle != null) {
        _ = objc.msgSend0(pstyle, objc.id, "autorelease");
        _ = objc.msgSend1(pstyle, void, "setAlignment:", @as(isize, 2)); // NSTextAlignmentRight
    }
    const attrs = objc.msgSend1(NSMutableDictionary, objc.id, "dictionaryWithCapacity:", @as(usize, 3));
    if (attrs == null) return;
    _ = objc.msgSend2(attrs, void, "setObject:forKey:", mono_font, objc.nsString("NSFont"));
    if (muted_fg != null) _ = objc.msgSend2(attrs, void, "setObject:forKey:", muted_fg, objc.nsString("NSColor"));
    if (pstyle != null) _ = objc.msgSend2(attrs, void, "setObject:forKey:", pstyle, objc.nsString("NSParagraphStyle"));

    const tc_origin = objc.msgSend0(tv, objc.NSPoint, "textContainerOrigin");
    const str_len = objc.msgSend0(ns_str, usize, "length");
    if (str_len == 0) {
        const pt = objc.msgSend2(self, objc.NSPoint, "convertPoint:fromView:", objc.NSPoint{ .x = 0.0, .y = tc_origin.y }, tv);
        const one_ns = objc.nsString("1");
        if (one_ns != null) {
            _ = objc.msgSend2(one_ns, void, "drawInRect:withAttributes:", objc.NSRect{
                .origin = .{ .x = 2.0, .y = pt.y + 1.0 },
                .size = .{ .width = @max(10.0, bounds.size.width - 9.0), .height = 18.0 },
            }, attrs);
        }
        return;
    }

    const vis_rect = objc.msgSend0(tv, objc.NSRect, "visibleRect");
    const vis_tc = objc.NSRect{
        .origin = .{ .x = vis_rect.origin.x - tc_origin.x, .y = vis_rect.origin.y - tc_origin.y },
        .size = vis_rect.size,
    };
    const glyph_range = objc.msgSend2(lm, objc.NSRange, "glyphRangeForBoundingRect:inTextContainer:", vis_tc, tc);
    const char_range = objc.msgSend2(lm, objc.NSRange, "characterRangeForGlyphRange:actualGlyphRange:", glyph_range, @as(?*objc.NSRange, null));

    var counted_to: usize = @min(char_range.location, str_len);
    var line_num: usize = 1 + countUtf16Newlines(ns_str, 0, counted_to);

    var num_buf: [24]u8 = undefined;
    var num_scratch: [1024:0]u8 = undefined;
    var g_idx: usize = glyph_range.location;
    const g_end: usize = glyph_range.location +| glyph_range.length;
    while (g_idx < g_end) {
        var eff_range = objc.NSRange{ .location = 0, .length = 0 };
        const frag = objc.msgSend2(lm, objc.NSRect, "lineFragmentRectForGlyphAtIndex:effectiveRange:", g_idx, @as(?*objc.NSRange, &eff_range));
        const c_idx = @min(objc.msgSend1(lm, usize, "characterIndexForGlyphAtIndex:", g_idx), str_len);
        if (c_idx > counted_to) {
            line_num += countUtf16Newlines(ns_str, counted_to, c_idx);
            counted_to = c_idx;
        }
        const is_hard_start = (c_idx == 0) or (objc.msgSend1(ns_str, u16, "characterAtIndex:", c_idx - 1) == 0x000A);
        if (is_hard_start) {
            const pt = objc.msgSend2(self, objc.NSPoint, "convertPoint:fromView:", objc.NSPoint{ .x = 0.0, .y = frag.origin.y + tc_origin.y }, tv);
            const label_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_num}) catch "";
            if (label_str.len > 0) {
                const label_ns = nsStringFromSlice(label_str, &num_scratch);
                if (label_ns != null) {
                    _ = objc.msgSend2(label_ns, void, "drawInRect:withAttributes:", objc.NSRect{
                        .origin = .{ .x = 2.0, .y = pt.y + 1.0 },
                        .size = .{ .width = @max(10.0, bounds.size.width - 9.0), .height = @max(14.0, frag.size.height) },
                    }, attrs);
                }
            }
        }
        const step_end = eff_range.location +| eff_range.length;
        g_idx = if (step_end > g_idx) step_end else g_idx + 1;
    }

    if (str_len > 0 and objc.msgSend1(ns_str, u16, "characterAtIndex:", str_len - 1) == 0x000A) {
        if (objc.msgSend0(lm, objc.id, "extraLineFragmentTextContainer") != null) {
            line_num += countUtf16Newlines(ns_str, counted_to, str_len);
            const extra_rect = objc.msgSend0(lm, objc.NSRect, "extraLineFragmentRect");
            const pt = objc.msgSend2(self, objc.NSPoint, "convertPoint:fromView:", objc.NSPoint{ .x = 0.0, .y = extra_rect.origin.y + tc_origin.y }, tv);
            const label_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_num}) catch "";
            if (label_str.len > 0) {
                const label_ns = nsStringFromSlice(label_str, &num_scratch);
                if (label_ns != null) {
                    _ = objc.msgSend2(label_ns, void, "drawInRect:withAttributes:", objc.NSRect{
                        .origin = .{ .x = 2.0, .y = pt.y + 1.0 },
                        .size = .{ .width = @max(10.0, bounds.size.width - 9.0), .height = @max(14.0, extra_rect.size.height) },
                    }, attrs);
                }
            }
        }
    }
}

fn onTextViewDoCommandBySelector(
    self: objc.id,
    _: objc.SEL,
    text_view: objc.id,
    command_sel: objc.SEL,
) callconv(.c) bool {
    const backend = lookupBackendForTarget(self) orelse return false;
    if (command_sel == objc.sel_registerName("cancelOperation:")) {
        backend.handleTextNotification(text_view, .text_escaped);
        return true;
    }
    return false;
}

pub fn ensureClassesRegistered() void {
    if (g_classes_registered) return;
    g_classes_registered = true;

    const NSView = objc.objc_getClass("NSView");
    const NSObject = objc.objc_getClass("NSObject");

    // ZSkiaMetalLayerView: passive NSView holding CAMetalLayer, passes hit-testing through
    g_metal_view_cls = objc.objc_getClass("ZSkiaMetalLayerView");
    if (g_metal_view_cls == null) {
        g_metal_view_cls = objc.objc_allocateClassPair(NSView, "ZSkiaMetalLayerView", 0);
        if (g_metal_view_cls != null) {
            _ = objc.class_addMethod(g_metal_view_cls, objc.sel_registerName("hitTest:"), @ptrCast(&onPassiveHitTest), "@@:{CGPoint=dd}");
            objc.objc_registerClassPair(g_metal_view_cls);
        }
    }

    // ZNativeOverlayView: flipped container NSView that only intercepts clicks on interactive child controls
    g_overlay_view_cls = objc.objc_getClass("ZNativeOverlayView");
    if (g_overlay_view_cls == null) {
        g_overlay_view_cls = objc.objc_allocateClassPair(NSView, "ZNativeOverlayView", 0);
        if (g_overlay_view_cls != null) {
            _ = objc.class_addMethod(g_overlay_view_cls, objc.sel_registerName("isFlipped"), @ptrCast(&onViewIsFlipped), "B@:");
            _ = objc.class_addMethod(g_overlay_view_cls, objc.sel_registerName("hitTest:"), @ptrCast(&onTransparentContainerHitTest), "@@:{CGPoint=dd}");
            objc.objc_registerClassPair(g_overlay_view_cls);
        }
    }

    // ZNativePassiveView: flipped NSView used for panel / divider / slider host that ignores hitTest
    g_passive_view_cls = objc.objc_getClass("ZNativePassiveView");
    if (g_passive_view_cls == null) {
        g_passive_view_cls = objc.objc_allocateClassPair(NSView, "ZNativePassiveView", 0);
        if (g_passive_view_cls != null) {
            _ = objc.class_addMethod(g_passive_view_cls, objc.sel_registerName("isFlipped"), @ptrCast(&onViewIsFlipped), "B@:");
            _ = objc.class_addMethod(g_passive_view_cls, objc.sel_registerName("hitTest:"), @ptrCast(&onPassiveHitTest), "@@:{CGPoint=dd}");
            objc.objc_registerClassPair(g_passive_view_cls);
        }
    }

    // ZNativeBlockingPanelView: flipped container/card NSView for modal overlays that absorbs mouse clicks/scrolls
    g_blocking_panel_cls = objc.objc_getClass("ZNativeBlockingPanelView");
    if (g_blocking_panel_cls == null) {
        g_blocking_panel_cls = objc.objc_allocateClassPair(NSView, "ZNativeBlockingPanelView", 0);
        if (g_blocking_panel_cls != null) {
            _ = objc.class_addMethod(g_blocking_panel_cls, objc.sel_registerName("isFlipped"), @ptrCast(&onViewIsFlipped), "B@:");
            _ = objc.class_addMethod(g_blocking_panel_cls, objc.sel_registerName("mouseDown:"), @ptrCast(&onBlockingMouseNoOp), "v@:@");
            _ = objc.class_addMethod(g_blocking_panel_cls, objc.sel_registerName("mouseUp:"), @ptrCast(&onBlockingMouseNoOp), "v@:@");
            _ = objc.class_addMethod(g_blocking_panel_cls, objc.sel_registerName("rightMouseDown:"), @ptrCast(&onBlockingMouseNoOp), "v@:@");
            _ = objc.class_addMethod(g_blocking_panel_cls, objc.sel_registerName("scrollWheel:"), @ptrCast(&onBlockingMouseNoOp), "v@:@");
            objc.objc_registerClassPair(g_blocking_panel_cls);
        }
    }

    // ZNativePassiveLabel: NSTextField label that ignores hitTest (used as NSTextView placeholder overlay)
    g_passive_label_cls = objc.objc_getClass("ZNativePassiveLabel");
    if (g_passive_label_cls == null) {
        if (objc.objc_getClass("NSTextField")) |NSTextField| {
            g_passive_label_cls = objc.objc_allocateClassPair(NSTextField, "ZNativePassiveLabel", 0);
            if (g_passive_label_cls != null) {
                _ = objc.class_addMethod(g_passive_label_cls, objc.sel_registerName("hitTest:"), @ptrCast(&onPassiveHitTest), "@@:{CGPoint=dd}");
                objc.objc_registerClassPair(g_passive_label_cls);
            }
        }
    }

    // ZNativeVisualEffectView: flipped NSVisualEffectView for macOS source-list sidebar vibrancy
    g_visual_effect_cls = objc.objc_getClass("ZNativeVisualEffectView");
    if (g_visual_effect_cls == null) {
        if (objc.objc_getClass("NSVisualEffectView")) |NSVisualEffectView| {
            g_visual_effect_cls = objc.objc_allocateClassPair(NSVisualEffectView, "ZNativeVisualEffectView", 0);
            if (g_visual_effect_cls != null) {
                _ = objc.class_addMethod(g_visual_effect_cls, objc.sel_registerName("isFlipped"), @ptrCast(&onViewIsFlipped), "B@:");
                _ = objc.class_addMethod(g_visual_effect_cls, objc.sel_registerName("hitTest:"), @ptrCast(&onPassiveHitTest), "@@:{CGPoint=dd}");
                objc.objc_registerClassPair(g_visual_effect_cls);
            }
        }
    }

    // ZNativeClipView: flipped clipping NSView (masksToBounds=true) that passes hitTest through to interactive children
    g_clip_view_cls = objc.objc_getClass("ZNativeClipView");
    if (g_clip_view_cls == null) {
        g_clip_view_cls = objc.objc_allocateClassPair(NSView, "ZNativeClipView", 0);
        if (g_clip_view_cls != null) {
            _ = objc.class_addMethod(g_clip_view_cls, objc.sel_registerName("isFlipped"), @ptrCast(&onViewIsFlipped), "B@:");
            _ = objc.class_addMethod(g_clip_view_cls, objc.sel_registerName("hitTest:"), @ptrCast(&onTransparentContainerHitTest), "@@:{CGPoint=dd}");
            objc.objc_registerClassPair(g_clip_view_cls);
        }
    }

    // ZNativeLineNumberRulerView: NSRulerView subclass rendering code editor line numbers
    g_ruler_view_cls = objc.objc_getClass("ZNativeLineNumberRulerView");
    if (g_ruler_view_cls == null) {
        if (objc.objc_getClass("NSRulerView")) |NSRulerView| {
            g_ruler_view_cls = objc.objc_allocateClassPair(NSRulerView, "ZNativeLineNumberRulerView", 0);
            if (g_ruler_view_cls != null) {
                _ = objc.class_addMethod(g_ruler_view_cls, objc.sel_registerName("isFlipped"), @ptrCast(&onViewIsFlipped), "B@:");
                _ = objc.class_addMethod(
                    g_ruler_view_cls,
                    objc.sel_registerName("drawHashMarksAndLabelsInRect:"),
                    @ptrCast(&onRulerDrawHashMarksAndLabels),
                    "v@:{CGRect={CGPoint=dd}{CGSize=dd}}",
                );
                objc.objc_registerClassPair(g_ruler_view_cls);
            }
        }
    }

    // ZNativeActionTarget: host-owned target, NSTextFieldDelegate & NSTextViewDelegate
    g_action_target_cls = objc.objc_getClass("ZNativeActionTarget");
    if (g_action_target_cls == null) {
        g_action_target_cls = objc.objc_allocateClassPair(NSObject, "ZNativeActionTarget", 0);
        if (g_action_target_cls != null) {
            if (objc.objc_getProtocol("NSTextFieldDelegate")) |proto| {
                _ = objc.class_addProtocol(g_action_target_cls, proto);
            }
            if (objc.objc_getProtocol("NSTextViewDelegate")) |tv_proto| {
                _ = objc.class_addProtocol(g_action_target_cls, tv_proto);
            }
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("onControlAction:"), @ptrCast(&onTargetControlAction), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("controlTextDidBeginEditing:"), @ptrCast(&onControlTextDidBeginEditing), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("controlTextDidChange:"), @ptrCast(&onControlTextDidChange), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("controlTextDidEndEditing:"), @ptrCast(&onControlTextDidEndEditing), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("control:textView:doCommandBySelector:"), @ptrCast(&onControlDoCommandBySelector), "B@:@@:");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("textDidBeginEditing:"), @ptrCast(&onTextViewDidBeginEditing), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("textDidChange:"), @ptrCast(&onTextViewDidChange), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("textDidEndEditing:"), @ptrCast(&onTextViewDidEndEditing), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("textViewDidChangeSelection:"), @ptrCast(&onTextViewDidChangeSelection), "v@:@");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("textView:doCommandBySelector:"), @ptrCast(&onTextViewDoCommandBySelector), "B@:@:");
            _ = objc.class_addMethod(g_action_target_cls, objc.sel_registerName("onScrollBoundsChanged:"), @ptrCast(&onScrollBoundsChanged), "v@:@");
            objc.objc_registerClassPair(g_action_target_cls);
        }
    }
}

pub fn metalLayerViewClass() objc.Class {
    ensureClassesRegistered();
    return g_metal_view_cls;
}

fn nsColorFromArgb(argb: u32) objc.id {
    const NSColor = objc.objc_getClass("NSColor");
    const a: f64 = @as(f64, @floatFromInt(graphics.Color.getA(argb))) / 255.0;
    const r: f64 = @as(f64, @floatFromInt(graphics.Color.getR(argb))) / 255.0;
    const g: f64 = @as(f64, @floatFromInt(graphics.Color.getG(argb))) / 255.0;
    const b: f64 = @as(f64, @floatFromInt(graphics.Color.getB(argb))) / 255.0;
    return objc.msgSend4(NSColor, objc.id, "colorWithSRGBRed:green:blue:alpha:", r, g, b, a);
}

fn nsFontForRole(role: FontRole, size: f32) objc.id {
    const NSFont = objc.objc_getClass("NSFont");
    if (NSFont == null) return null;
    const sz: objc.CGFloat = @floatCast(@max(8.0, size));
    if (role.isMono()) {
        // NSFontWeightRegular = 0.0
        const mono = objc.msgSend2(NSFont, objc.id, "monospacedSystemFontOfSize:weight:", sz, @as(objc.CGFloat, 0.0));
        if (mono != null) return mono;
        const fixed = objc.msgSend1(NSFont, objc.id, "userFixedPitchFontOfSize:", sz);
        if (fixed != null) return fixed;
        const menlo = objc.msgSend2(NSFont, objc.id, "fontWithName:size:", objc.nsString("Menlo"), sz);
        if (menlo != null) return menlo;
    }
    if (role.isBold()) {
        const bold = objc.msgSend1(NSFont, objc.id, "boldSystemFontOfSize:", sz);
        if (bold != null) return bold;
    }
    const base = objc.msgSend1(NSFont, objc.id, "systemFontOfSize:", sz);
    if (base == null) return null;
    if (role.isItalic()) {
        const NSFontManager = objc.objc_getClass("NSFontManager");
        if (NSFontManager != null) {
            const mgr = objc.msgSend0(NSFontManager, objc.id, "sharedFontManager");
            // NSItalicFontMask = 1 << 1 = 2
            const italic = objc.msgSend2(mgr, objc.id, "convertFont:toHaveTrait:", base, @as(usize, 2));
            if (italic != null) return italic;
        }
    }
    return base;
}

fn nsMonoBoldFont(size: f32) objc.id {
    const NSFont = objc.objc_getClass("NSFont") orelse return null;
    const sz: objc.CGFloat = @floatCast(@max(8.0, size));
    // Match SF Mono glyph metrics using semibold weight (0.35) on monospacedSystemFont.
    const mono = objc.msgSend2(NSFont, objc.id, "monospacedSystemFontOfSize:weight:", sz, @as(objc.CGFloat, 0.35));
    if (mono != null) return mono;
    return nsFontForRole(.mono, size);
}

fn nsStringFromSlice(slice: []const u8, scratch: *[1024:0]u8) objc.id {
    if (slice.len == 0) return objc.nsString("");
    var n = @min(slice.len, scratch.len - 1);
    while (n > 0 and n < slice.len and (slice[n] & 0b1100_0000) == 0b1000_0000) : (n -= 1) {}
    if (n == 0) return objc.nsString("");
    @memcpy(scratch[0..n], slice[0..n]);
    for (scratch[0..n]) |*b| {
        if (b.* == 0) b.* = ' ';
    }
    scratch[n] = 0;
    return objc.nsString(scratch[0..n :0]) orelse objc.nsString("");
}

fn nsStringAllocFromSlice(slice: []const u8) objc.id {
    if (slice.len == 0) return objc.nsString("");
    const NSString = objc.objc_getClass("NSString");
    if (NSString == null) return objc.nsString("");
    if (std.mem.indexOfScalar(u8, slice, 0) == null) {
        const allocated = objc.msgSend0(NSString, objc.id, "alloc");
        // NSUTF8StringEncoding = 4
        const s = objc.msgSend3(allocated, objc.id, "initWithBytes:length:encoding:", @as(?*const anyopaque, slice.ptr), slice.len, @as(usize, 4));
        if (s != null) {
            _ = objc.msgSend0(s, objc.id, "autorelease");
            return s;
        }
    }
    const clean = std.heap.c_allocator.dupe(u8, slice) catch return objc.nsString("");
    defer std.heap.c_allocator.free(clean);
    for (clean) |*b| {
        if (b.* == 0) b.* = ' ';
    }
    const allocated = objc.msgSend0(NSString, objc.id, "alloc");
    const s = objc.msgSend3(allocated, objc.id, "initWithBytes:length:encoding:", @as(?*const anyopaque, clean.ptr), clean.len, @as(usize, 4));
    if (s != null) {
        _ = objc.msgSend0(s, objc.id, "autorelease");
        return s;
    }
    return objc.nsString("");
}

fn utf8ByteOffsetForUtf16Index(ns_str: objc.id, utf16_idx: usize) u32 {
    if (ns_str == null or utf16_idx == 0) return 0;
    const total_utf16 = objc.msgSend0(ns_str, usize, "length");
    const clamped = @min(utf16_idx, total_utf16);
    if (clamped == 0) return 0;
    const prefix = objc.msgSend1(ns_str, objc.id, "substringToIndex:", clamped);
    if (prefix == null) return 0;
    // NSUTF8StringEncoding = 4
    const bytes_len = objc.msgSend1(prefix, usize, "lengthOfBytesUsingEncoding:", @as(usize, 4));
    return @intCast(@min(bytes_len, std.math.maxInt(u32)));
}

fn utf16IndexForUtf8ByteOffset(slice: []const u8, byte_offset: usize) usize {
    const limit = @min(byte_offset, slice.len);
    var pos: usize = 0;
    var u16_idx: usize = 0;
    while (pos < limit) {
        const b = slice[pos];
        u16_idx += if (b >= 0xF0) @as(usize, 2) else 1;
        const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
        pos = @min(limit, pos + seq_len);
    }
    return u16_idx;
}

fn isDarkColorLuminance(argb: u32) bool {
    const r: u32 = graphics.Color.getR(argb);
    const g: u32 = graphics.Color.getG(argb);
    const b: u32 = graphics.Color.getB(argb);
    return (r * 299 + g * 587 + b * 114) < 128_000;
}

const g_sf_symbol_names = [_][*:0]const u8{
    "doc.on.doc", // files
    "magnifyingglass", // search
    "arrow.triangle.branch", // git
    "puzzlepiece.extension", // plugins
    "ladybug", // debug
    "cpu", // cpu
    "memorychip", // board
    "waveform.path.ecg", // waveform
    "doc.richtext", // pdf
    "play.fill", // play
    "play", // play_outline
    "pause.fill", // pause
    "arrow.uturn.right", // step_over
    "arrow.down.to.line", // step_into
    "arrow.up.to.line", // step_out
    "arrow.counterclockwise", // restart
    "stop.fill", // stop
    "gearshape", // gear
    "terminal", // debug_console
    "record.circle.fill", // breakpoint
    "arrow.clockwise", // refresh
    "bolt.fill", // bolt
    "terminal", // terminal
    "sparkles", // agent
    "rectangle.split.2x1", // split_horizontal
    "rectangle.split.1x2", // split_vertical
    "arrow.left", // arrow_left
    "arrow.right", // arrow_right
    "chevron.right", // chevron_right
    "chevron.down", // chevron_down
    "folder", // folder
    "folder.fill", // folder_open
    "xmark", // close
    "backward.frame.fill", // step_backward
    "forward.frame.fill", // step_forward
    "speaker.slash.fill", // volume_mute
    "speaker.wave.2.fill", // volume_high
    "sidebar.left", // layout_sidebar_left
    "rectangle.bottomthird.inset.filled", // layout_panel_bottom
    "sidebar.right", // layout_sidebar_right
    "doc.badge.plus", // new_file
    "folder.badge.plus", // new_folder
    "arrow.down.right.and.arrow.up.left", // collapse_all
    "plus", // plus
    "trash", // trash
    "ellipsis", // ellipsis
    "keyboard", // keyboard
    "arrow.up", // arrow_up
    "arrow.down", // arrow_down
    "arrow.uturn.backward", // undo
    "arrow.uturn.forward", // redo
    "clock.arrow.circlepath", // history
    "paperclip", // paperclip
    "doc.on.doc", // copy
    "checkmark", // check
    "chevron.left.forwardslash.chevron.right", // insert_code
    "paperplane.fill", // send
};

fn sfSymbolImage(icon_id: u8, point_size: f32) objc.id {
    if (icon_id == 0) return null;
    const idx: usize = icon_id - 1;
    if (idx >= g_sf_symbol_names.len) return null;
    const NSImage = objc.objc_getClass("NSImage") orelse return null;
    const sym_ns = objc.nsString(g_sf_symbol_names[idx]) orelse return null;
    var img = objc.msgSend2(NSImage, objc.id, "imageWithSystemSymbolName:accessibilityDescription:", sym_ns, @as(objc.id, null));
    if (img == null) return null;
    if (objc.objc_getClass("NSImageSymbolConfiguration")) |NSImgCfg| {
        const cfg = objc.msgSend2(NSImgCfg, objc.id, "configurationWithPointSize:weight:", @as(objc.CGFloat, @floatCast(@max(10.0, point_size))), @as(objc.CGFloat, 0.0));
        if (cfg != null) {
            const configured = objc.msgSend1(img, objc.id, "imageWithSymbolConfiguration:", cfg);
            if (configured != null) img = configured;
        }
    }
    return img;
}

fn applyButtonIconAndTitle(btn: objc.id, title_ns: objc.id, has_text: bool, font: objc.id, fg_color: u32, icon_id: u8, icon_pt: f32, alignment: isize) void {
    if (btn == null) return;
    if (sfSymbolImage(icon_id, icon_pt)) |sym_img| {
        _ = objc.msgSend1(btn, void, "setImage:", sym_img);
        // NSImageOnly = 1, NSImageLeft = 2
        _ = objc.msgSend1(btn, void, "setImagePosition:", @as(usize, if (has_text) 2 else 1));
    } else {
        _ = objc.msgSend1(btn, void, "setImage:", @as(objc.id, null));
        // NSNoImage = 0
        _ = objc.msgSend1(btn, void, "setImagePosition:", @as(usize, 0));
    }
    if (!has_text) {
        _ = objc.msgSend1(btn, void, "setTitle:", objc.nsString(""));
        return;
    }
    const fg_ns = nsColorFromArgb(fg_color);
    const NSAttributedString = objc.objc_getClass("NSAttributedString");
    const NSMutableDictionary = objc.objc_getClass("NSMutableDictionary");
    if (NSAttributedString != null and NSMutableDictionary != null and title_ns != null and font != null and fg_ns != null) {
        const attrs = objc.msgSend1(NSMutableDictionary, objc.id, "dictionaryWithCapacity:", @as(usize, 3));
        if (attrs != null) {
            if (objc.nsString("NSFont")) |k| _ = objc.msgSend2(attrs, void, "setObject:forKey:", font, k);
            if (objc.nsString("NSColor")) |k| _ = objc.msgSend2(attrs, void, "setObject:forKey:", fg_ns, k);
            if (objc.objc_getClass("NSMutableParagraphStyle")) |NSMutableParagraphStyle| {
                const ps = objc.msgSend0(objc.msgSend0(NSMutableParagraphStyle, objc.id, "alloc"), objc.id, "init");
                if (ps != null) {
                    _ = objc.msgSend1(ps, void, "setAlignment:", alignment);
                    // NSLineBreakByTruncatingTail = 4
                    _ = objc.msgSend1(ps, void, "setLineBreakMode:", @as(usize, 4));
                    if (objc.nsString("NSParagraphStyle")) |k| _ = objc.msgSend2(attrs, void, "setObject:forKey:", ps, k);
                    _ = objc.msgSend0(ps, void, "release");
                }
            }
            const attr_s = objc.msgSend2(objc.msgSend0(NSAttributedString, objc.id, "alloc"), objc.id, "initWithString:attributes:", title_ns, attrs);
            if (attr_s != null) {
                _ = objc.msgSend1(btn, void, "setAttributedTitle:", attr_s);
                _ = objc.msgSend0(attr_s, void, "release");
                return;
            }
        }
    }
    _ = objc.msgSend1(btn, void, "setTitle:", title_ns);
    _ = objc.msgSend1(btn, void, "setFont:", font);
}

fn readTextViewSelection(tv: objc.id) ?NativeWidgetSelection {
    if (tv == null) return null;
    const ns_str = objc.msgSend0(tv, objc.id, "string");
    if (ns_str == null) return .{ .cursor = 0, .anchor = 0 };
    const total_utf16 = objc.msgSend0(ns_str, usize, "length");
    const sel_range = objc.msgSend0(tv, objc.NSRange, "selectedRange");
    const sel_loc = @min(sel_range.location, total_utf16);
    const sel_end = @min(sel_loc +| sel_range.length, total_utf16);
    const anchor = utf8ByteOffsetForUtf16Index(ns_str, sel_loc);
    const cursor = if (sel_end == sel_loc) anchor else utf8ByteOffsetForUtf16Index(ns_str, sel_end);
    return .{ .cursor = cursor, .anchor = anchor };
}

inline fn intToEnumOr(comptime E: type, val: anytype, fallback: E) E {
    inline for (@typeInfo(E).@"enum".field_values) |fv| {
        if (val == fv) return @fromBackingInt(@intCast(fv));
    }
    return fallback;
}

const MacNativeWidgetBackendImpl = struct {
    const Entry = struct {
        kind: NativeWidgetKind,
        variant: u8 = 0,
        is_sidebar: bool = false,
        is_search: bool = false,
        in_overlay: bool = false,
        clip_view: objc.id,
        view: objc.id,
        control_view: objc.id = null, // interactive NSControl (NSSlider inside slider container, or same as view)
        aux_label_1: objc.id = null, // slider title NSTextField
        aux_label_2: objc.id = null, // slider value NSTextField
        bounds: graphics.RectData = .{},
        clip_rect: graphics.RectData = .{},
        visual_hash: u64 = 0,
        style_hash: u64 = 0,
        syntax_hash: u64 = 0,
        syntax_lang: u8 = 0,
        font_role: FontRole = .body,
        font_size: f32 = 13.5,
        fg_color: u32 = 0,
        bg_color: u32 = 0,
        show_line_numbers: bool = false,
        was_focused: bool = false,
        has_placeholder: bool = false,
        word_wrap: bool = true,
        last_seen_epoch: u64 = 0,
    };

    allocator: std.mem.Allocator,
    parent_content_view: objc.id = null,
    overlay_view: objc.id = null,
    action_target: objc.id = null,
    had_activity: *bool,
    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    control_to_wid: std.AutoHashMapUnmanaged(usize, u64) = .empty,
    events: std.ArrayListUnmanaged(NativeWidgetEvent) = .empty,
    epoch: u64 = 0,
    ordered_wids: std.ArrayListUnmanaged(u64) = .empty,
    active_editor_wid: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, had_activity: *bool) MacNativeWidgetBackendImpl {
        ensureClassesRegistered();
        const target = objc.msgSend0(objc.msgSend0(g_action_target_cls, objc.id, "alloc"), objc.id, "init");
        return .{
            .allocator = allocator,
            .action_target = target,
            .had_activity = had_activity,
        };
    }

    pub fn bindParentView(self: *MacNativeWidgetBackendImpl, parent_view: objc.id) void {
        self.parent_content_view = parent_view;
        if (self.action_target != null) {
            registerTarget(self.action_target, self);
        }
    }

    pub fn deinit(self: *MacNativeWidgetBackendImpl) void {
        if (self.action_target != null) {
            unregisterTarget(self.action_target);
            if (objc.objc_getClass("NSNotificationCenter")) |NC| {
                const center = objc.msgSend0(NC, objc.id, "defaultCenter");
                if (center != null) {
                    _ = objc.msgSend1(center, void, "removeObserver:", self.action_target);
                }
            }
        }
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            destroyEntryViews(self.action_target, entry);
        }
        self.entries.deinit(self.allocator);
        self.control_to_wid.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.ordered_wids.deinit(self.allocator);
        if (self.overlay_view != null) {
            _ = objc.msgSend0(self.overlay_view, void, "removeFromSuperview");
            _ = objc.msgSend0(self.overlay_view, void, "release");
            self.overlay_view = null;
        }
        if (self.action_target != null) {
            _ = objc.msgSend0(self.action_target, void, "release");
            self.action_target = null;
        }
    }

    pub fn backend(self: *MacNativeWidgetBackendImpl) NativeWidgetBackend {
        if (self.action_target != null) {
            registerTarget(self.action_target, self);
        }
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = NativeWidgetBackend.VTable{
        .syncWidgets = syncWidgetsImpl,
        .pollEvents = pollEventsImpl,
        .readWidgetText = readWidgetTextImpl,
        .measureText = measureTextImpl,
        .readWidgetSelection = readWidgetSelectionImpl,
    };

    fn ensureOverlayView(self: *MacNativeWidgetBackendImpl) ?objc.id {
        if (self.overlay_view != null) return self.overlay_view;
        const parent = self.parent_content_view orelse return null;
        const bounds = objc.msgSend0(parent, objc.NSRect, "bounds");
        const ov_alloc = objc.msgSend0(g_overlay_view_cls, objc.id, "alloc");
        const ov = objc.msgSend1(ov_alloc, objc.id, "initWithFrame:", bounds);
        _ = objc.msgSend1(ov, void, "setWantsLayer:", true);
        _ = objc.msgSend1(ov, void, "setAutoresizingMask:", @as(usize, (1 << 1) | (1 << 4)));
        _ = objc.msgSend1(parent, void, "addSubview:", ov);
        self.overlay_view = ov;
        return ov;
    }

    fn destroyEntryViews(action_target: objc.id, entry: *const Entry) void {
        if (entry.kind == .text_view and entry.view != null and action_target != null) {
            if (objc.objc_getClass("NSNotificationCenter")) |NC| {
                const center = objc.msgSend0(NC, objc.id, "defaultCenter");
                const clip = objc.msgSend0(entry.view, objc.id, "contentView");
                if (center != null and clip != null) {
                    _ = objc.msgSend3(center, void, "removeObserver:name:object:", action_target, objc.nsString("NSViewBoundsDidChangeNotification"), clip);
                }
            }
        }
        if (entry.clip_view != null) {
            _ = objc.msgSend0(entry.clip_view, void, "removeFromSuperview");
            _ = objc.msgSend0(entry.clip_view, void, "release");
        }
        if (entry.view != null) _ = objc.msgSend0(entry.view, void, "release");
        if (entry.aux_label_1 != null) _ = objc.msgSend0(entry.aux_label_1, void, "release");
        if (entry.aux_label_2 != null) _ = objc.msgSend0(entry.aux_label_2, void, "release");
        if (entry.control_view != null and entry.control_view != entry.view) {
            _ = objc.msgSend0(entry.control_view, void, "release");
        }
    }

    fn hasQueuedEvent(self: *const MacNativeWidgetBackendImpl, wid: u64, kind: NativeWidgetEventKind) bool {
        for (self.events.items) |ev| {
            if (ev.wid == wid and ev.kind == kind) return true;
        }
        return false;
    }

    fn pushEvent(self: *MacNativeWidgetBackendImpl, ev: NativeWidgetEvent) void {
        if ((ev.kind == .text_changed or ev.kind == .selection_changed or ev.kind == .focus_gained or ev.kind == .focus_lost) and
            self.hasQueuedEvent(ev.wid, ev.kind))
        {
            self.had_activity.* = true;
            return;
        }
        self.events.append(self.allocator, ev) catch return;
        self.had_activity.* = true;
    }

    fn isEntryActivelyEditing(entry: *const Entry) bool {
        return switch (entry.kind) {
            .text_field => entry.view != null and objc.msgSend0(entry.view, objc.id, "currentEditor") != null,
            .text_view => blk: {
                if (entry.control_view == null) break :blk false;
                const win = objc.msgSend0(entry.control_view, objc.id, "window");
                if (win == null) break :blk false;
                break :blk objc.msgSend0(win, objc.id, "firstResponder") == entry.control_view;
            },
            else => false,
        };
    }

    fn syncResponderFocusEvents(self: *MacNativeWidgetBackendImpl) void {
        var found_wid: u64 = 0;
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (isEntryActivelyEditing(kv.value_ptr)) {
                found_wid = kv.key_ptr.*;
                break;
            }
        }

        if (found_wid != 0 and self.active_editor_wid != found_wid) {
            if (self.active_editor_wid != 0) {
                if (self.entries.getPtr(self.active_editor_wid)) |old_entry| {
                    old_entry.was_focused = false;
                }
                self.pushEvent(.{ .wid = self.active_editor_wid, .kind = .focus_lost });
            }
            self.active_editor_wid = found_wid;
            if (self.entries.getPtr(found_wid)) |new_entry| {
                new_entry.was_focused = true;
            }
            self.pushEvent(.{ .wid = found_wid, .kind = .focus_gained });
        } else if (found_wid == 0 and self.active_editor_wid != 0) {
            const old_wid = self.active_editor_wid;
            self.active_editor_wid = 0;
            if (self.entries.getPtr(old_wid)) |old_entry| {
                old_entry.was_focused = false;
            }
            self.pushEvent(.{ .wid = old_wid, .kind = .focus_lost });
        }
    }

    fn handleControlAction(self: *MacNativeWidgetBackendImpl, sender: objc.id) void {
        const wid = self.control_to_wid.get(@intFromPtr(sender)) orelse return;
        const entry = self.entries.getPtr(wid) orelse return;
        switch (entry.kind) {
            .button, .dropdown => {
                self.pushEvent(.{ .wid = wid, .kind = .clicked });
            },
            .toggle => {
                const state_val = objc.msgSend0(sender, isize, "state");
                self.pushEvent(.{ .wid = wid, .kind = .toggled, .bool_val = (state_val != 0) });
            },
            .slider => {
                const v: f32 = @floatCast(objc.msgSend0(sender, f64, "doubleValue"));
                self.pushEvent(.{ .wid = wid, .kind = .value_changed, .float_val = v });
            },
            .text_field => {
                self.pushEvent(.{ .wid = wid, .kind = .text_changed });
            },
            else => {},
        }
    }

    fn handleTextNotification(self: *MacNativeWidgetBackendImpl, sender: objc.id, kind: NativeWidgetEventKind) void {
        const wid = self.control_to_wid.get(@intFromPtr(sender)) orelse return;
        switch (kind) {
            .focus_gained => {
                if (self.active_editor_wid == wid) return;
                if (self.entries.getPtr(wid)) |entry| {
                    if (isEntryActivelyEditing(entry)) {
                        self.active_editor_wid = wid;
                        entry.was_focused = true;
                    }
                }
            },
            .focus_lost => {
                if (self.active_editor_wid == wid) {
                    self.active_editor_wid = 0;
                }
                if (self.entries.getPtr(wid)) |entry| {
                    entry.was_focused = false;
                }
            },
            else => {},
        }
        self.pushEvent(.{ .wid = wid, .kind = kind });
    }

    fn updateActiveEditorCaret(self: *const MacNativeWidgetBackendImpl, ctx: *app_api.PlatformContext) void {
        ctx.has_editor_caret = false;
        if (self.active_editor_wid == 0) return;
        const entry = self.entries.getPtr(self.active_editor_wid) orelse return;
        if (entry.kind != .text_view or entry.control_view == null or entry.view == null) return;

        const tv = entry.control_view;
        const sv = entry.view;
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);

        const vis_r = objc.msgSend0(sv, objc.NSRect, "documentVisibleRect");
        const sel_r = objc.msgSend0(tv, objc.NSRange, "selectedRange");
        const lm = objc.msgSend0(tv, objc.id, "layoutManager");
        const tc = objc.msgSend0(tv, objc.id, "textContainer");
        const ns_str = objc.msgSend0(tv, objc.id, "string");
        if (lm == null or tc == null or ns_str == null) return;

        const str_len = objc.msgSend0(ns_str, usize, "length");
        const inset = objc.msgSend0(tv, objc.NSSize, "textContainerInset");
        const ruler_w: f64 = if (entry.show_line_numbers) 44.0 else 0.0;

        var local_x: f64 = 0.0;
        var local_y: f64 = 17.0;
        if (str_len == 0) {
            local_x = 0.0;
            local_y = 17.0;
        } else if (sel_r.location >= str_len) {
            const extra = objc.msgSend0(lm, objc.NSRect, "extraLineFragmentRect");
            if (extra.size.height > 0.0) {
                local_x = extra.origin.x;
                local_y = extra.origin.y + extra.size.height;
            } else {
                const g_idx = objc.msgSend1(lm, usize, "glyphIndexForCharacterAtIndex:", str_len - 1);
                const gr = objc.msgSend2(lm, objc.NSRect, "boundingRectForGlyphRange:inTextContainer:", objc.NSRange{ .location = g_idx, .length = 1 }, tc);
                local_x = gr.origin.x + gr.size.width;
                local_y = gr.origin.y + gr.size.height;
            }
        } else {
            const g_idx = objc.msgSend1(lm, usize, "glyphIndexForCharacterAtIndex:", sel_r.location);
            const gr = objc.msgSend2(lm, objc.NSRect, "boundingRectForGlyphRange:inTextContainer:", objc.NSRange{ .location = g_idx, .length = 1 }, tc);
            local_x = gr.origin.x;
            local_y = gr.origin.y + gr.size.height;
        }

        ctx.editor_caret_x = @floatCast(@as(f64, @floatCast(entry.bounds.left)) + ruler_w + inset.width + (local_x - vis_r.origin.x));
        ctx.editor_caret_y = @floatCast(@as(f64, @floatCast(entry.bounds.top)) + inset.height + (local_y - vis_r.origin.y));
        ctx.has_editor_caret = true;
    }

    pub fn drainEventsToContext(self: *MacNativeWidgetBackendImpl, ctx: *app_api.PlatformContext) void {
        self.updateActiveEditorCaret(ctx);
        var buf: [32]NativeWidgetEvent = undefined;
        const n = pollEventsImpl(self, &buf);
        for (buf[0..n]) |ev| {
            ctx.pushNativeEvent(ev);
        }
    }

    pub fn hitTestControl(self: *const MacNativeWidgetBackendImpl, logical_x: f32, logical_y: f32) bool {
        const ov = self.overlay_view orelse return false;
        const parent = self.parent_content_view orelse return false;
        if (objc.msgSend0(ov, bool, "isHidden")) return false;
        const bounds = objc.msgSend0(parent, objc.NSRect, "bounds");
        const pt = objc.NSPoint{
            .x = @floatCast(logical_x),
            .y = bounds.size.height - @as(f64, @floatCast(logical_y)),
        };
        const hit = objc.msgSend1(ov, objc.id, "hitTest:", pt);
        return hit != null and hit != ov;
    }

    pub fn hitTestScrollable(self: *const MacNativeWidgetBackendImpl, logical_x: f32, logical_y: f32) bool {
        const ov = self.overlay_view orelse return false;
        const parent = self.parent_content_view orelse return false;
        if (objc.msgSend0(ov, bool, "isHidden")) return false;
        const bounds = objc.msgSend0(parent, objc.NSRect, "bounds");
        const pt = objc.NSPoint{
            .x = @floatCast(logical_x),
            .y = bounds.size.height - @as(f64, @floatCast(logical_y)),
        };
        var cur = objc.msgSend1(ov, objc.id, "hitTest:", pt);
        const NSScrollView = objc.objc_getClass("NSScrollView");
        if (NSScrollView == null) return false;
        while (cur != null and cur != ov) {
            if (objc.msgSend1(cur, bool, "isKindOfClass:", NSScrollView)) {
                return true;
            }
            cur = objc.msgSend0(cur, objc.id, "superview");
        }
        return false;
    }

    pub fn isNativeResponderActive(
        self: *const MacNativeWidgetBackendImpl,
        window: objc.id,
        content_view: objc.id,
        metal_view: objc.id,
    ) bool {
        if (window == null or self.overlay_view == null) return false;
        const resp = objc.msgSend0(window, objc.id, "firstResponder");
        if (resp == null or resp == window or resp == content_view or resp == metal_view or resp == self.overlay_view) {
            return false;
        }
        return true;
    }

    pub fn isNativeEditableResponderActive(
        self: *const MacNativeWidgetBackendImpl,
        window: objc.id,
        content_view: objc.id,
        metal_view: objc.id,
    ) bool {
        if (!self.isNativeResponderActive(window, content_view, metal_view)) return false;
        const resp = objc.msgSend0(window, objc.id, "firstResponder");
        if (objc.objc_getClass("NSTextView")) |NSTextView| {
            if (objc.msgSend1(resp, bool, "isKindOfClass:", NSTextView)) {
                if (!objc.msgSend0(resp, bool, "isEditable")) {
                    return false;
                }
            }
        }
        return true;
    }

    pub fn captureOverlayPng(self: *const MacNativeWidgetBackendImpl, allocator: std.mem.Allocator) ?[]u8 {
        const ov = self.overlay_view orelse return null;
        if (objc.msgSend0(ov, bool, "isHidden")) return null;
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);

        const bounds = objc.msgSend0(ov, objc.NSRect, "bounds");
        if (bounds.size.width <= 0 or bounds.size.height <= 0) return null;
        const rep = objc.msgSend1(ov, objc.id, "bitmapImageRepForCachingDisplayInRect:", bounds);
        if (rep == null) return null;
        _ = objc.msgSend2(ov, void, "cacheDisplayInRect:toBitmapImageRep:", bounds, rep);

        const NSDictionary = objc.objc_getClass("NSDictionary");
        const empty_dict = objc.msgSend0(NSDictionary, objc.id, "dictionary");
        // NSBitmapImageFileTypePNG = 4
        const png_data = objc.msgSend2(rep, objc.id, "representationUsingType:properties:", @as(usize, 4), empty_dict);
        if (png_data == null) return null;
        const len = objc.msgSend0(png_data, usize, "length");
        const ptr = objc.msgSend0(png_data, ?[*]const u8, "bytes");
        if (len == 0 or ptr == null) return null;
        return allocator.dupe(u8, ptr.?[0..len]) catch null;
    }

    fn createViewsForDesc(self: *MacNativeWidgetBackendImpl, desc: NativeWidgetDesc, ov: objc.id) ?Entry {
        const clip_alloc = objc.msgSend0(g_clip_view_cls, objc.id, "alloc");
        const clip_view = objc.msgSend1(clip_alloc, objc.id, "initWithFrame:", objc.NSRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = 10, .height = 10 },
        });
        _ = objc.msgSend1(clip_view, void, "setWantsLayer:", true);
        const clip_layer = objc.msgSend0(clip_view, objc.id, "layer");
        if (clip_layer != null) {
            _ = objc.msgSend1(clip_layer, void, "setMasksToBounds:", true);
        }
        _ = objc.msgSend1(ov, void, "addSubview:", clip_view);

        var entry = Entry{
            .kind = desc.kind,
            .variant = desc.variant,
            .is_sidebar = desc.flags.is_sidebar,
            .is_search = desc.flags.is_search,
            .in_overlay = desc.flags.in_overlay,
            .clip_view = clip_view,
            .view = null,
        };

        const zero_rect = objc.NSRect{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{
                .width = @floatCast(@max(1.0, graphics.Rect.width(desc.bounds))),
                .height = @floatCast(@max(1.0, graphics.Rect.height(desc.bounds))),
            },
        };

        switch (desc.kind) {
            .panel => {
                if (desc.flags.is_sidebar and g_visual_effect_cls != null) {
                    const ve = objc.msgSend1(objc.msgSend0(g_visual_effect_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(ve, void, "setMaterial:", @as(isize, 7)); // NSVisualEffectMaterialSidebar
                    _ = objc.msgSend1(ve, void, "setBlendingMode:", @as(isize, 0)); // NSVisualEffectBlendingModeBehindWindow
                    _ = objc.msgSend1(ve, void, "setState:", @as(isize, 1)); // NSVisualEffectStateActive
                    _ = objc.msgSend1(ve, void, "setWantsLayer:", true);
                    _ = objc.msgSend1(clip_view, void, "addSubview:", ve);
                    entry.view = ve;
                } else {
                    const panel_cls = if (desc.flags.in_overlay and g_blocking_panel_cls != null)
                        g_blocking_panel_cls
                    else
                        g_passive_view_cls;
                    const v = objc.msgSend1(objc.msgSend0(panel_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(v, void, "setWantsLayer:", true);
                    _ = objc.msgSend1(clip_view, void, "addSubview:", v);
                    entry.view = v;
                }
            },
            .divider => {
                const v = objc.msgSend1(objc.msgSend0(g_passive_view_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(v, void, "setWantsLayer:", true);
                _ = objc.msgSend1(clip_view, void, "addSubview:", v);
                entry.view = v;
            },
            .label => {
                const label_cls = g_passive_label_cls orelse objc.objc_getClass("NSTextField");
                const tf = objc.msgSend1(objc.msgSend0(label_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(tf, void, "setBezeled:", false);
                _ = objc.msgSend1(tf, void, "setDrawsBackground:", false);
                _ = objc.msgSend1(tf, void, "setEditable:", false);
                _ = objc.msgSend1(tf, void, "setSelectable:", false);
                _ = objc.msgSend1(tf, void, "setWantsLayer:", true);
                const cell = objc.msgSend0(tf, objc.id, "cell");
                if (cell != null) {
                    _ = objc.msgSend1(cell, void, "setLineBreakMode:", @as(usize, 4)); // NSLineBreakByTruncatingTail
                }
                _ = objc.msgSend1(clip_view, void, "addSubview:", tf);
                entry.view = tf;
            },
            .button, .dropdown => {
                const variant = intToEnumOr(NativeButtonVariant, desc.variant, .standard);
                if (desc.kind == .button and variant == .tab) {
                    const container = objc.msgSend1(objc.msgSend0(g_overlay_view_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(container, void, "setWantsLayer:", true);
                    if (objc.msgSend0(container, objc.id, "layer")) |layer| {
                        _ = objc.msgSend1(layer, void, "setCornerRadius:", @as(objc.CGFloat, 6.0));
                    }

                    const NSButton = objc.objc_getClass("NSButton");
                    const btn = objc.msgSend1(objc.msgSend0(NSButton, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(btn, void, "setButtonType:", @as(usize, 0)); // NSButtonTypeMomentaryPushIn
                    _ = objc.msgSend1(btn, void, "setBordered:", false);
                    _ = objc.msgSend1(btn, void, "setAlignment:", @as(isize, 0)); // NSTextAlignmentLeft
                    _ = objc.msgSend1(btn, void, "setLineBreakMode:", @as(usize, 4)); // NSLineBreakByTruncatingTail
                    _ = objc.msgSend1(btn, void, "setTarget:", self.action_target);
                    _ = objc.msgSend1(btn, void, "setAction:", objc.sel_registerName("onControlAction:"));

                    const NSTextField = objc.objc_getClass("NSTextField");
                    const count_lbl = objc.msgSend1(objc.msgSend0(NSTextField, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(count_lbl, void, "setBezeled:", false);
                    _ = objc.msgSend1(count_lbl, void, "setDrawsBackground:", false);
                    _ = objc.msgSend1(count_lbl, void, "setEditable:", false);
                    _ = objc.msgSend1(count_lbl, void, "setSelectable:", false);
                    _ = objc.msgSend1(count_lbl, void, "setAlignment:", @as(isize, 2)); // NSTextAlignmentRight

                    _ = objc.msgSend1(container, void, "addSubview:", btn);
                    _ = objc.msgSend1(container, void, "addSubview:", count_lbl);
                    _ = objc.msgSend1(clip_view, void, "addSubview:", container);

                    entry.view = container;
                    entry.control_view = btn;
                    entry.aux_label_2 = count_lbl;
                    self.control_to_wid.put(self.allocator, @intFromPtr(btn), desc.wid) catch {};
                } else {
                    const NSButton = objc.objc_getClass("NSButton");
                    const btn = objc.msgSend1(objc.msgSend0(NSButton, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(btn, void, "setButtonType:", @as(usize, 0)); // NSButtonTypeMomentaryPushIn
                    const bezel: usize = if (desc.kind == .button and variant == .toolbar) 11 else 1; // NSBezelStyleTexturedRounded vs NSBezelStyleRounded
                    _ = objc.msgSend1(btn, void, "setBezelStyle:", bezel);
                    _ = objc.msgSend1(btn, void, "setTarget:", self.action_target);
                    _ = objc.msgSend1(btn, void, "setAction:", objc.sel_registerName("onControlAction:"));
                    _ = objc.msgSend1(clip_view, void, "addSubview:", btn);
                    entry.view = btn;
                    entry.control_view = btn;
                    self.control_to_wid.put(self.allocator, @intFromPtr(btn), desc.wid) catch {};
                }
            },
            .toggle => {
                const NSButton = objc.objc_getClass("NSButton");
                const chk = objc.msgSend1(objc.msgSend0(NSButton, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(chk, void, "setButtonType:", @as(usize, 3)); // NSButtonTypeSwitch
                _ = objc.msgSend1(chk, void, "setTarget:", self.action_target);
                _ = objc.msgSend1(chk, void, "setAction:", objc.sel_registerName("onControlAction:"));
                _ = objc.msgSend1(clip_view, void, "addSubview:", chk);
                entry.view = chk;
                entry.control_view = chk;
                self.control_to_wid.put(self.allocator, @intFromPtr(chk), desc.wid) catch {};
            },
            .slider => {
                const container = objc.msgSend1(objc.msgSend0(g_overlay_view_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                const NSTextField = objc.objc_getClass("NSTextField");
                const title_lbl = objc.msgSend1(objc.msgSend0(NSTextField, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(title_lbl, void, "setBezeled:", false);
                _ = objc.msgSend1(title_lbl, void, "setDrawsBackground:", false);
                _ = objc.msgSend1(title_lbl, void, "setEditable:", false);
                _ = objc.msgSend1(title_lbl, void, "setSelectable:", false);

                const val_lbl = objc.msgSend1(objc.msgSend0(NSTextField, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(val_lbl, void, "setBezeled:", false);
                _ = objc.msgSend1(val_lbl, void, "setDrawsBackground:", false);
                _ = objc.msgSend1(val_lbl, void, "setEditable:", false);
                _ = objc.msgSend1(val_lbl, void, "setSelectable:", false);
                _ = objc.msgSend1(val_lbl, void, "setAlignment:", @as(isize, 2)); // NSTextAlignmentRight

                const NSSlider = objc.objc_getClass("NSSlider");
                const sl = objc.msgSend1(objc.msgSend0(NSSlider, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(sl, void, "setContinuous:", true);
                _ = objc.msgSend1(sl, void, "setTarget:", self.action_target);
                _ = objc.msgSend1(sl, void, "setAction:", objc.sel_registerName("onControlAction:"));

                _ = objc.msgSend1(container, void, "addSubview:", title_lbl);
                _ = objc.msgSend1(container, void, "addSubview:", val_lbl);
                _ = objc.msgSend1(container, void, "addSubview:", sl);
                _ = objc.msgSend1(clip_view, void, "addSubview:", container);

                entry.view = container;
                entry.aux_label_1 = title_lbl;
                entry.aux_label_2 = val_lbl;
                entry.control_view = sl;
                self.control_to_wid.put(self.allocator, @intFromPtr(sl), desc.wid) catch {};
            },
            .text_field => {
                const cls = if (desc.flags.is_search)
                    (objc.objc_getClass("NSSearchField") orelse objc.objc_getClass("NSTextField"))
                else
                    objc.objc_getClass("NSTextField");
                const tf = objc.msgSend1(objc.msgSend0(cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(tf, void, "setWantsLayer:", true);
                if (!desc.flags.is_search) {
                    _ = objc.msgSend1(tf, void, "setBezelStyle:", @as(usize, 1)); // NSTextFieldRoundedBezel
                } else {
                    _ = objc.msgSend1(tf, void, "setTarget:", self.action_target);
                    _ = objc.msgSend1(tf, void, "setAction:", objc.sel_registerName("onControlAction:"));
                }
                _ = objc.msgSend1(tf, void, "setEditable:", true);
                _ = objc.msgSend1(tf, void, "setSelectable:", true);
                _ = objc.msgSend1(tf, void, "setDelegate:", self.action_target);
                const cell = objc.msgSend0(tf, objc.id, "cell");
                if (cell != null) {
                    _ = objc.msgSend1(cell, void, "setScrollable:", true);
                    _ = objc.msgSend1(cell, void, "setWraps:", false);
                    if (desc.flags.is_search and useCustomDarkFieldBox(desc)) {
                        _ = objc.msgSend1(cell, void, "setSearchButtonCell:", @as(objc.id, null));
                    }
                }
                const bg_box = objc.msgSend1(objc.msgSend0(g_passive_view_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(bg_box, void, "setWantsLayer:", true);
                _ = objc.msgSend1(bg_box, void, "setHidden:", true);
                _ = objc.msgSend1(clip_view, void, "addSubview:", bg_box);
                _ = objc.msgSend1(clip_view, void, "addSubview:", tf);
                if (desc.flags.is_search) {
                    if (objc.objc_getClass("NSImageView")) |NSImageView| {
                        const iv = objc.msgSend1(objc.msgSend0(NSImageView, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                        _ = objc.msgSend1(iv, void, "setImageScaling:", @as(usize, 3));
                        _ = objc.msgSend1(iv, void, "setEditable:", false);
                        if (sfSymbolImage(2, 12.0)) |sym_img| {
                            _ = objc.msgSend1(iv, void, "setImage:", sym_img);
                        }
                        _ = objc.msgSend1(iv, void, "setHidden:", !useCustomDarkFieldBox(desc));
                        _ = objc.msgSend1(clip_view, void, "addSubview:", iv);
                        entry.aux_label_2 = iv;
                    }
                }
                entry.view = tf;
                entry.aux_label_1 = bg_box;
                entry.control_view = tf;
                self.control_to_wid.put(self.allocator, @intFromPtr(tf), desc.wid) catch {};
            },
            .progress => {
                const NSProgressIndicator = objc.objc_getClass("NSProgressIndicator");
                const pi = objc.msgSend1(objc.msgSend0(NSProgressIndicator, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(pi, void, "setStyle:", @as(usize, 0)); // NSProgressIndicatorStyleBar
                _ = objc.msgSend1(pi, void, "setIndeterminate:", false);
                _ = objc.msgSend1(pi, void, "setMinValue:", @as(f64, 0.0));
                _ = objc.msgSend1(pi, void, "setMaxValue:", @as(f64, 1.0));
                _ = objc.msgSend1(clip_view, void, "addSubview:", pi);
                entry.view = pi;
            },
            .text_view => {
                const NSScrollView = objc.objc_getClass("NSScrollView");
                const sv = objc.msgSend1(objc.msgSend0(NSScrollView, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(sv, void, "setHasVerticalScroller:", true);
                _ = objc.msgSend1(sv, void, "setHasHorizontalScroller:", !desc.flags.word_wrap);
                _ = objc.msgSend1(sv, void, "setAutohidesScrollers:", true);
                _ = objc.msgSend1(sv, void, "setBorderType:", @as(usize, 0)); // NSNoBorder
                _ = objc.msgSend1(sv, void, "setDrawsBackground:", !desc.flags.borderless);
                _ = objc.msgSend1(sv, void, "setWantsLayer:", true);

                const content_sz = objc.msgSend0(sv, objc.NSSize, "contentSize");
                const tv_w = @max(1.0, content_sz.width);
                const tv_h = @max(1.0, content_sz.height);
                const tv_rect = objc.NSRect{
                    .origin = .{ .x = 0, .y = 0 },
                    .size = .{ .width = tv_w, .height = tv_h },
                };
                const NSTextView = objc.objc_getClass("NSTextView");
                const tv = objc.msgSend1(objc.msgSend0(NSTextView, objc.id, "alloc"), objc.id, "initWithFrame:", tv_rect);
                _ = objc.msgSend1(tv, void, "setMinSize:", objc.NSSize{ .width = tv_w, .height = tv_h });
                _ = objc.msgSend1(tv, void, "setMaxSize:", objc.NSSize{ .width = 1.0e7, .height = 1.0e7 });
                _ = objc.msgSend1(tv, void, "setVerticallyResizable:", true);
                _ = objc.msgSend1(tv, void, "setHorizontallyResizable:", !desc.flags.word_wrap);
                const resize_mask: usize = if (desc.flags.word_wrap) (1 << 1) else ((1 << 1) | (1 << 4));
                _ = objc.msgSend1(tv, void, "setAutoresizingMask:", resize_mask);
                _ = objc.msgSend1(tv, void, "setRichText:", false);
                _ = objc.msgSend1(tv, void, "setImportsGraphics:", false);
                _ = objc.msgSend1(tv, void, "setUsesFontPanel:", false);
                _ = objc.msgSend1(tv, void, "setUsesFindBar:", true);
                _ = objc.msgSend1(tv, void, "setAllowsUndo:", true);
                _ = objc.msgSend1(tv, void, "setAutomaticQuoteSubstitutionEnabled:", false);
                _ = objc.msgSend1(tv, void, "setAutomaticDashSubstitutionEnabled:", false);
                _ = objc.msgSend1(tv, void, "setAutomaticTextReplacementEnabled:", false);
                _ = objc.msgSend1(tv, void, "setTextContainerInset:", objc.NSSize{ .width = 8.0, .height = 8.0 });
                _ = objc.msgSend1(tv, void, "setDelegate:", self.action_target);

                if (objc.msgSend0(tv, objc.id, "layoutManager")) |lm| {
                    _ = objc.msgSend1(lm, void, "setAllowsNonContiguousLayout:", false);
                }
                if (objc.msgSend0(tv, objc.id, "textContainer")) |tc| {
                    _ = objc.msgSend1(tc, void, "setWidthTracksTextView:", desc.flags.word_wrap);
                    _ = objc.msgSend1(tc, void, "setContainerSize:", objc.NSSize{
                        .width = if (desc.flags.word_wrap) tv_w else 1.0e7,
                        .height = 1.0e7,
                    });
                }

                _ = objc.msgSend1(sv, void, "setDocumentView:", tv);
                _ = objc.msgSend1(clip_view, void, "addSubview:", sv);

                const label_cls = g_passive_label_cls orelse objc.objc_getClass("NSTextField");
                const ph = objc.msgSend1(objc.msgSend0(label_cls, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                _ = objc.msgSend1(ph, void, "setBezeled:", false);
                _ = objc.msgSend1(ph, void, "setDrawsBackground:", false);
                _ = objc.msgSend1(ph, void, "setEditable:", false);
                _ = objc.msgSend1(ph, void, "setSelectable:", false);
                _ = objc.msgSend1(clip_view, void, "addSubview:", ph);

                entry.view = sv;
                entry.control_view = tv;
                entry.aux_label_1 = ph;
                entry.word_wrap = desc.flags.word_wrap;
                entry.has_placeholder = (desc.syntax_lang != @backingInt(graphics.SyntaxLanguage.ansi_spans)) and (desc.aux_text_len > 0);
                entry.show_line_numbers = desc.flags.show_line_numbers;
                entry.syntax_lang = desc.syntax_lang;
                entry.font_role = desc.font_role;
                entry.font_size = desc.font_size;
                entry.fg_color = desc.fg_color;
                entry.bg_color = desc.bg_color;
                if (desc.flags.show_line_numbers) {
                    ensureLineNumberRuler(sv, tv, self.action_target, true);
                }
                self.control_to_wid.put(self.allocator, @intFromPtr(tv), desc.wid) catch {};
            },
            .pdf_view => {
                if (objc.objc_getClass("PDFView")) |PDFView| {
                    const pdfv = objc.msgSend1(objc.msgSend0(PDFView, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(pdfv, void, "setAutoScales:", true);
                    _ = objc.msgSend1(pdfv, void, "setDisplaysPageBreaks:", true);
                    _ = objc.msgSend1(pdfv, void, "setAutoresizingMask:", @as(usize, (1 << 1) | (1 << 4)));
                    _ = objc.msgSend1(clip_view, void, "addSubview:", pdfv);
                    entry.view = pdfv;
                    entry.control_view = pdfv;
                }
            },
            .image_view => {
                if (objc.objc_getClass("NSImageView")) |NSImageView| {
                    const iv = objc.msgSend1(objc.msgSend0(NSImageView, objc.id, "alloc"), objc.id, "initWithFrame:", zero_rect);
                    _ = objc.msgSend1(iv, void, "setImageScaling:", @as(usize, 3)); // NSImageScaleProportionallyUpOrDown
                    _ = objc.msgSend1(iv, void, "setEditable:", false);
                    _ = objc.msgSend1(iv, void, "setWantsLayer:", true);
                    _ = objc.msgSend1(clip_view, void, "addSubview:", iv);
                    entry.view = iv;
                }
            },
        }
        return entry;
    }

    fn layoutTabSubviews(entry: *const Entry, desc: NativeWidgetDesc) void {
        const w: f64 = @floatCast(@max(1.0, graphics.Rect.width(desc.bounds)));
        const h: f64 = @floatCast(@max(1.0, graphics.Rect.height(desc.bounds)));
        const left_pad: f64 = if (desc.float_val > 0.0) @floatCast(desc.float_val) else 8.0;
        const est_aux: f64 = @as(f64, @floatFromInt(desc.aux_text_len)) * 7.5 + 12.0;
        const badge_w: f64 = if (desc.aux_text_len > 0) @max(24.0, @min(w * 0.45, est_aux)) else 0.0;
        const btn_w = @max(20.0, w - left_pad - (if (desc.aux_text_len > 0) badge_w + 12.0 else 8.0));
        const btn_r = objc.NSRect{
            .origin = .{ .x = left_pad, .y = 0 },
            .size = .{ .width = btn_w, .height = h },
        };
        const badge_r = objc.NSRect{
            .origin = .{ .x = @max(left_pad, w - badge_w - 8.0), .y = @max(0.0, (h - 17.0) * 0.5) },
            .size = .{ .width = badge_w, .height = 17.0 },
        };
        if (entry.control_view != null) _ = objc.msgSend1(entry.control_view, void, "setFrame:", btn_r);
        if (entry.aux_label_2 != null) _ = objc.msgSend1(entry.aux_label_2, void, "setFrame:", badge_r);
    }

    fn useCustomDarkFieldBox(desc: NativeWidgetDesc) bool {
        return !desc.flags.borderless and (desc.bg_color >> 24) > 0 and isDarkColorLuminance(desc.bg_color);
    }

    fn layoutTextFieldSubviews(entry: *const Entry, desc: NativeWidgetDesc, eff_clip: graphics.RectData) void {
        const w: f64 = @floatCast(@max(1.0, graphics.Rect.width(desc.bounds)));
        const h: f64 = @floatCast(@max(1.0, graphics.Rect.height(desc.bounds)));
        const lx: f64 = @floatCast(desc.bounds.left - eff_clip.left);
        const ly: f64 = @floatCast(desc.bounds.top - eff_clip.top);
        const full_r = objc.NSRect{
            .origin = .{ .x = lx, .y = ly },
            .size = .{ .width = w, .height = h },
        };
        if (entry.aux_label_1 != null) {
            _ = objc.msgSend1(entry.aux_label_1, void, "setFrame:", full_r);
        }
        if (entry.view == null) return;
        if (useCustomDarkFieldBox(desc)) {
            if (desc.flags.is_search) {
                if (entry.aux_label_2 != null) {
                    const icon_r = objc.NSRect{
                        .origin = .{ .x = lx + 7.0, .y = ly + @max(0.0, @floor((h - 13.0) * 0.5)) },
                        .size = .{ .width = 13.0, .height = 13.0 },
                    };
                    _ = objc.msgSend1(entry.aux_label_2, void, "setFrame:", icon_r);
                }
                const sf_h: f64 = @min(h, @as(f64, @floatCast(@max(15.0, desc.font_size + 4.0))));
                const sf_x: f64 = if (entry.aux_label_2 != null) lx + 23.0 else lx + 4.0;
                const sf_pad: f64 = if (entry.aux_label_2 != null) 27.0 else 8.0;
                const sf_r = objc.NSRect{
                    .origin = .{ .x = sf_x, .y = ly + @max(0.0, @floor((h - sf_h) * 0.5)) },
                    .size = .{ .width = @max(12.0, w - sf_pad), .height = sf_h },
                };
                _ = objc.msgSend1(entry.view, void, "setFrame:", sf_r);
            } else {
                const tf_h: f64 = @min(h, @as(f64, @floatCast(@max(15.0, desc.font_size + 5.0))));
                const tf_r = objc.NSRect{
                    .origin = .{ .x = lx + 8.0, .y = ly + @max(0.0, @floor((h - tf_h) * 0.5)) },
                    .size = .{ .width = @max(12.0, w - 16.0), .height = tf_h },
                };
                _ = objc.msgSend1(entry.view, void, "setFrame:", tf_r);
            }
        } else {
            _ = objc.msgSend1(entry.view, void, "setFrame:", full_r);
        }
    }

    fn updateEntryGeometry(entry: *Entry, desc: NativeWidgetDesc, win_bounds: objc.NSRect) void {
        const win_rect = graphics.Rect.xywh(0, 0, @floatCast(win_bounds.size.width), @floatCast(win_bounds.size.height));
        const eff_clip = graphics.Rect.intersect(desc.clip_rect, win_rect);
        const clip_w = graphics.Rect.width(eff_clip);
        const clip_h = graphics.Rect.height(eff_clip);

        const should_hide = desc.flags.hidden or clip_w <= 0.5 or clip_h <= 0.5 or
            graphics.Rect.width(desc.bounds) <= 0.5 or graphics.Rect.height(desc.bounds) <= 0.5;
        if (objc.msgSend0(entry.clip_view, bool, "isHidden") != should_hide) {
            _ = objc.msgSend1(entry.clip_view, void, "setHidden:", should_hide);
        }
        if (should_hide) {
            entry.bounds = desc.bounds;
            entry.clip_rect = desc.clip_rect;
            return;
        }

        const clip_ns = objc.NSRect{
            .origin = .{ .x = @floatCast(eff_clip.left), .y = @floatCast(eff_clip.top) },
            .size = .{ .width = @floatCast(clip_w), .height = @floatCast(clip_h) },
        };
        _ = objc.msgSend1(entry.clip_view, void, "setFrame:", clip_ns);

        const w: f64 = @floatCast(graphics.Rect.width(desc.bounds));
        const h: f64 = @floatCast(graphics.Rect.height(desc.bounds));
        const local_frame = objc.NSRect{
            .origin = .{
                .x = @floatCast(desc.bounds.left - eff_clip.left),
                .y = @floatCast(desc.bounds.top - eff_clip.top),
            },
            .size = .{ .width = w, .height = h },
        };
        _ = objc.msgSend1(entry.view, void, "setFrame:", local_frame);

        if (entry.kind == .slider) {
            const half_w = @max(20.0, w * 0.65);
            const title_r = objc.NSRect{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = half_w, .height = 18.0 },
            };
            const val_r = objc.NSRect{
                .origin = .{ .x = half_w, .y = 0 },
                .size = .{ .width = @max(10.0, w - half_w), .height = 18.0 },
            };
            const slider_r = objc.NSRect{
                .origin = .{ .x = 0, .y = 20.0 },
                .size = .{ .width = w, .height = @max(18.0, h - 20.0) },
            };
            if (entry.aux_label_1 != null) _ = objc.msgSend1(entry.aux_label_1, void, "setFrame:", title_r);
            if (entry.aux_label_2 != null) _ = objc.msgSend1(entry.aux_label_2, void, "setFrame:", val_r);
            if (entry.control_view != null) _ = objc.msgSend1(entry.control_view, void, "setFrame:", slider_r);
        } else if (entry.kind == .button and intToEnumOr(NativeButtonVariant, entry.variant, .standard) == .tab) {
            layoutTabSubviews(entry, desc);
        } else if (entry.kind == .text_field) {
            layoutTextFieldSubviews(entry, desc, eff_clip);
        } else if (entry.kind == .text_view and entry.control_view != null) {
            const tv = entry.control_view;
            _ = objc.msgSend0(entry.view, void, "tile");
            const content_sz = objc.msgSend0(entry.view, objc.NSSize, "contentSize");
            const clip_v = objc.msgSend0(entry.view, objc.id, "contentView");
            const clip_x: f64 = if (clip_v != null) objc.msgSend0(clip_v, objc.NSRect, "frame").origin.x else 0.0;
            const ruler_pending: f64 = if (desc.flags.show_line_numbers and clip_x < 1.0) 44.0 else 0.0;
            const min_w = @max(1.0, content_sz.width - ruler_pending);
            const min_h = @max(1.0, content_sz.height);
            _ = objc.msgSend1(tv, void, "setMinSize:", objc.NSSize{ .width = min_w, .height = min_h });
            _ = objc.msgSend1(tv, void, "setMaxSize:", objc.NSSize{
                .width = if (desc.flags.word_wrap) min_w else 1.0e7,
                .height = 1.0e7,
            });
            var cur_tv_frame = objc.msgSend0(tv, objc.NSRect, "frame");
            if (desc.flags.word_wrap or cur_tv_frame.size.width < min_w) {
                cur_tv_frame.size.width = min_w;
            }
            if (cur_tv_frame.size.height < min_h) {
                cur_tv_frame.size.height = min_h;
            }
            _ = objc.msgSend1(tv, void, "setFrame:", cur_tv_frame);
            if (objc.msgSend0(tv, objc.id, "textContainer")) |tc| {
                const tc_w = @max(1.0, min_w - 20.0);
                _ = objc.msgSend1(tc, void, "setContainerSize:", objc.NSSize{
                    .width = if (desc.flags.word_wrap) tc_w else 1.0e7,
                    .height = 1.0e7,
                });
            }
            if (entry.aux_label_1 != null) {
                const ph_rect = objc.NSRect{
                    .origin = .{
                        .x = @floatCast((desc.bounds.left - eff_clip.left) + 13.0),
                        .y = @floatCast((desc.bounds.top - eff_clip.top) + 8.0),
                    },
                    .size = .{ .width = @max(20.0, w - 26.0), .height = 22.0 },
                };
                _ = objc.msgSend1(entry.aux_label_1, void, "setFrame:", ph_rect);
            }
        }

        entry.bounds = desc.bounds;
        entry.clip_rect = desc.clip_rect;
    }

    fn textFieldStyleHash(desc: NativeWidgetDesc) u64 {
        var h = std.hash.Wyhash.init(0x7E87_5771_0000_0001);
        const aux = desc.auxTextSlice();
        h.update(std.mem.asBytes(&aux.len));
        if (aux.len > 0) h.update(aux);
        const role: u8 = @backingInt(desc.font_role);
        h.update(&.{
            role,
            @intFromBool(desc.flags.borderless),
            @intFromBool(desc.flags.is_search),
            @intFromBool(desc.flags.enabled),
        });
        h.update(std.mem.asBytes(&desc.font_size));
        h.update(std.mem.asBytes(&desc.bg_color));
        h.update(std.mem.asBytes(&desc.fg_color));
        h.update(std.mem.asBytes(&desc.border_color));
        const out = h.final();
        return if (out == 0) 1 else out;
    }

    fn textViewStyleHash(desc: NativeWidgetDesc) u64 {
        var h = std.hash.Wyhash.init(0x7E87_7E10_0000_0001);
        const aux = if (desc.syntax_lang == @backingInt(graphics.SyntaxLanguage.ansi_spans)) "" else desc.auxTextSlice();
        h.update(std.mem.asBytes(&aux.len));
        if (aux.len > 0) h.update(aux);
        const role: u8 = @backingInt(desc.font_role);
        h.update(&.{
            role,
            desc.syntax_lang,
            @intFromBool(desc.flags.borderless),
            @intFromBool(desc.flags.enabled),
            @intFromBool(desc.flags.read_only),
            @intFromBool(desc.flags.word_wrap),
            @intFromBool(desc.flags.show_line_numbers),
        });
        h.update(std.mem.asBytes(&desc.font_size));
        h.update(std.mem.asBytes(&desc.corner_radius));
        h.update(std.mem.asBytes(&desc.bg_color));
        h.update(std.mem.asBytes(&desc.fg_color));
        h.update(std.mem.asBytes(&desc.border_color));
        h.update(std.mem.asBytes(&desc.accent_color));
        const out = h.final();
        return if (out == 0) 1 else out;
    }

    fn ensureLineNumberRuler(sv: objc.id, tv: objc.id, action_target: objc.id, visible: bool) void {
        if (sv == null or tv == null) return;
        var ruler = objc.msgSend0(sv, objc.id, "verticalRulerView");
        if (ruler == null and visible and g_ruler_view_cls != null) {
            const alloc_r = objc.msgSend0(g_ruler_view_cls, objc.id, "alloc");
            // NSVerticalRuler = 1
            ruler = objc.msgSend2(alloc_r, objc.id, "initWithScrollView:orientation:", sv, @as(usize, 1));
            if (ruler != null) {
                _ = objc.msgSend1(ruler, void, "setClientView:", tv);
                _ = objc.msgSend1(ruler, void, "setRuleThickness:", @as(objc.CGFloat, 44.0));
                _ = objc.msgSend1(sv, void, "setVerticalRulerView:", ruler);
                _ = objc.msgSend1(sv, void, "setHasVerticalRuler:", true);
                _ = objc.msgSend0(ruler, void, "release");
            }
            if (objc.msgSend0(sv, objc.id, "contentView")) |clip_view| {
                _ = objc.msgSend1(clip_view, void, "setPostsBoundsChangedNotifications:", true);
                if (action_target != null) {
                    if (objc.objc_getClass("NSNotificationCenter")) |NC| {
                        const center = objc.msgSend0(NC, objc.id, "defaultCenter");
                        if (center != null) {
                            const msg_fn: *const fn (objc.id, objc.SEL, objc.id, objc.SEL, objc.id, objc.id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
                            msg_fn(
                                center,
                                objc.sel_registerName("addObserver:selector:name:object:"),
                                action_target,
                                objc.sel_registerName("onScrollBoundsChanged:"),
                                objc.nsString("NSViewBoundsDidChangeNotification"),
                                clip_view,
                            );
                        }
                    }
                }
            }
        }
        if (objc.msgSend0(sv, objc.id, "verticalRulerView")) |r| {
            if (objc.msgSend0(sv, bool, "rulersVisible") != visible) {
                _ = objc.msgSend1(sv, void, "setRulersVisible:", visible);
            }
            if (visible) {
                _ = objc.msgSend1(r, void, "setNeedsDisplay:", true);
            }
        }
    }

    fn applyTextViewSyntaxHighlighting(tv: objc.id, entry: *Entry, text: []const u8, aux_bytes: []const u8) void {
        if (tv == null) return;
        if (objc.msgSend0(tv, bool, "hasMarkedText")) return;

        var h = std.hash.Wyhash.init(0x5747_7A78_0000_0001);
        h.update(&.{ entry.syntax_lang, @backingInt(entry.font_role) });
        h.update(std.mem.asBytes(&entry.font_size));
        h.update(std.mem.asBytes(&entry.fg_color));
        h.update(std.mem.asBytes(&entry.bg_color));
        h.update(std.mem.asBytes(&text.len));
        if (text.len > 0) h.update(text);
        if (entry.syntax_lang == @backingInt(graphics.SyntaxLanguage.ansi_spans)) {
            h.update(std.mem.asBytes(&aux_bytes.len));
            if (aux_bytes.len > 0) h.update(aux_bytes);
        }
        const raw_hash = h.final();
        const new_hash = if (raw_hash == 0) 1 else raw_hash;
        if (entry.syntax_hash == new_hash) return;
        entry.syntax_hash = new_hash;

        const font = nsFontForRole(entry.font_role, entry.font_size) orelse return;
        const base_fg = nsColorFromArgb(entry.fg_color);
        const font_key = objc.nsString("NSFont");
        const color_key = objc.nsString("NSColor");
        if (font_key == null or color_key == null or base_fg == null) return;

        if (objc.objc_getClass("NSMutableDictionary")) |NSMutableDictionary| {
            const typing_attrs = objc.msgSend1(NSMutableDictionary, objc.id, "dictionaryWithCapacity:", @as(usize, 2));
            if (typing_attrs != null) {
                _ = objc.msgSend2(typing_attrs, void, "setObject:forKey:", font, font_key);
                _ = objc.msgSend2(typing_attrs, void, "setObject:forKey:", base_fg, color_key);
                _ = objc.msgSend1(tv, void, "setTypingAttributes:", typing_attrs);
            }
        }

        const ts = objc.msgSend0(tv, objc.id, "textStorage");
        if (ts == null) return;
        const utf16_len = objc.msgSend0(ts, usize, "length");
        if (utf16_len == 0) return;

        const full_range = objc.NSRange{ .location = 0, .length = utf16_len };
        _ = objc.msgSend0(ts, void, "beginEditing");
        defer _ = objc.msgSend0(ts, void, "endEditing");

        if (objc.nsString("NSBackgroundColor")) |bg_key| {
            _ = objc.msgSend2(ts, void, "removeAttribute:range:", bg_key, full_range);
        }
        _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, font, full_range);
        _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, base_fg, full_range);

        const lang = intToEnumOr(graphics.SyntaxLanguage, entry.syntax_lang, .plain);
        if (lang == .plain or text.len == 0 or text.len > 128 * 1024) return;

        const is_dark = isDarkColorLuminance(entry.bg_color);
        if (lang == .ansi_spans) {
            applyAnsiSpansTextStorageStyling(ts, text, aux_bytes, font_key, color_key, entry.font_size, utf16_len, is_dark);
            return;
        }
        if (lang == .diff) {
            applyDiffTextStorageStyling(ts, text, font_key, color_key, entry.font_size, utf16_len, is_dark);
            return;
        }
        if (lang == .markdown_rich) {
            applyMarkdownTextStorageStyling(ts, text, font_key, color_key, entry.font_size, utf16_len, is_dark);
            return;
        }

        const pal = graphics.SyntaxPalette.forTheme(is_dark);
        const kind_colors = [_]objc.id{
            null,
            nsColorFromArgb(pal.keyword),
            nsColorFromArgb(pal.type_or_builtin),
            nsColorFromArgb(pal.func_call),
            nsColorFromArgb(pal.string),
            nsColorFromArgb(pal.number),
            nsColorFromArgb(pal.comment),
            nsColorFromArgb(pal.heading),
        };

        var cur_byte: usize = 0;
        var cur_u16: usize = 0;
        var tok = graphics.SyntaxTokenizer.init(text, lang);
        while (tok.next()) |sp| {
            const s_b = @min(@as(usize, sp.start), text.len);
            const e_b = @min(@as(usize, sp.end), text.len);
            if (s_b >= e_b) continue;

            while (cur_byte < s_b) {
                const b = text[cur_byte];
                cur_u16 += if (b >= 0xF0) @as(usize, 2) else 1;
                const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
                cur_byte = @min(text.len, cur_byte + seq_len);
            }
            const s_u16 = @min(cur_u16, utf16_len);

            while (cur_byte < e_b) {
                const b = text[cur_byte];
                cur_u16 += if (b >= 0xF0) @as(usize, 2) else 1;
                const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
                cur_byte = @min(text.len, cur_byte + seq_len);
            }
            const e_u16 = @min(cur_u16, utf16_len);
            if (e_u16 > s_u16) {
                if (kind_colors[@backingInt(sp.kind)]) |col| {
                    _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, col, objc.NSRange{
                        .location = s_u16,
                        .length = e_u16 - s_u16,
                    });
                }
            }
        }
    }

    fn applyAnsiSpansTextStorageStyling(
        ts: objc.id,
        text: []const u8,
        aux_bytes: []const u8,
        font_key: objc.id,
        color_key: objc.id,
        font_size: f32,
        utf16_len: usize,
        is_dark: bool,
    ) void {
        const span_size = @sizeOf(graphics.AnsiStyleSpan);
        const span_count = aux_bytes.len / span_size;
        if (span_count == 0) return;

        const bg_key = objc.nsString("NSBackgroundColor");
        const bold_mono = nsMonoBoldFont(font_size);

        var cur_byte: usize = 0;
        var cur_u16: usize = 0;
        for (0..span_count) |si| {
            const off = si * span_size;
            const sp = std.mem.bytesToValue(graphics.AnsiStyleSpan, aux_bytes[off..][0..span_size]);
            const s_b = @min(@as(usize, sp.start), text.len);
            const e_b = @min(@as(usize, sp.end), text.len);
            if (s_b >= e_b or s_b < cur_byte) continue;

            while (cur_byte < s_b) {
                const b = text[cur_byte];
                cur_u16 += if (b >= 0xF0) @as(usize, 2) else 1;
                const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
                cur_byte = @min(text.len, cur_byte + seq_len);
            }
            const s_u16 = @min(cur_u16, utf16_len);

            while (cur_byte < e_b) {
                const b = text[cur_byte];
                cur_u16 += if (b >= 0xF0) @as(usize, 2) else 1;
                const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
                cur_byte = @min(text.len, cur_byte + seq_len);
            }
            const e_u16 = @min(cur_u16, utf16_len);
            if (e_u16 <= s_u16) continue;

            const r = objc.NSRange{ .location = s_u16, .length = e_u16 - s_u16 };
            const has_bg = (sp.bg >> 24) > 0;
            if ((sp.fg >> 24) > 0) {
                const eff_fg = graphics.adaptAnsiFgForTheme(sp.fg, has_bg, is_dark);
                if (nsColorFromArgb(eff_fg)) |col| {
                    _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, col, r);
                }
            }
            if (has_bg and bg_key != null) {
                if (nsColorFromArgb(sp.bg)) |bg_col| {
                    _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, bg_col, r);
                }
            }
            if ((sp.flags & graphics.AnsiStyleSpan.FlagBold) != 0 and bold_mono != null) {
                _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, bold_mono, r);
            }
        }
    }

    fn countLineUtf16Len(line: []const u8) usize {
        var pos: usize = 0;
        var u16_count: usize = 0;
        while (pos < line.len) {
            const b = line[pos];
            u16_count += if (b >= 0xF0) @as(usize, 2) else 1;
            const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
            pos = @min(line.len, pos + seq_len);
        }
        return u16_count;
    }

    fn applyDiffTextStorageStyling(
        ts: objc.id,
        text: []const u8,
        font_key: objc.id,
        color_key: objc.id,
        font_size: f32,
        utf16_len: usize,
        is_dark: bool,
    ) void {
        const bg_key = objc.nsString("NSBackgroundColor");
        const add_fg = nsColorFromArgb(if (is_dark) 0xFF56D364 else 0xFF1A7F37);
        const add_bg = nsColorFromArgb(if (is_dark) 0x262EA043 else 0x1E2DA44E);
        const del_fg = nsColorFromArgb(if (is_dark) 0xFFFF7B72 else 0xFFCF222E);
        const del_bg = nsColorFromArgb(if (is_dark) 0x26F85149 else 0x1CCF222E);
        const hunk_fg = nsColorFromArgb(if (is_dark) 0xFF79C0FF else 0xFF0969DA);
        const hunk_bg = nsColorFromArgb(if (is_dark) 0x24388BFD else 0x180969DA);
        const hdr_fg = nsColorFromArgb(if (is_dark) 0xFFE2E8F0 else 0xFF1E293B);
        const bold_mono = nsFontForRole(.body_bold, @max(11.0, font_size));

        var pos: usize = 0;
        var u16_pos: usize = 0;
        while (pos < text.len and u16_pos < utf16_len) {
            const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
            const line = text[pos..nl];
            const line_u16 = countLineUtf16Len(line);
            const step_u16 = line_u16 + @as(usize, if (nl < text.len) 1 else 0);
            const r_len = @min(line_u16, utf16_len - u16_pos);
            if (r_len > 0) {
                const line_range = objc.NSRange{ .location = u16_pos, .length = r_len };
                if (std.mem.startsWith(u8, line, "@@")) {
                    if (hunk_fg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, hunk_fg, line_range);
                    if (bg_key != null and hunk_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, hunk_bg, line_range);
                } else if (std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "index ") or
                    std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "+++"))
                {
                    if (hdr_fg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, hdr_fg, line_range);
                    if (bold_mono != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, bold_mono, line_range);
                } else if (line[0] == '+') {
                    if (add_fg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, add_fg, line_range);
                    if (bg_key != null and add_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, add_bg, line_range);
                } else if (line[0] == '-') {
                    if (del_fg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, del_fg, line_range);
                    if (bg_key != null and del_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, del_bg, line_range);
                }
            }
            pos = if (nl < text.len) nl + 1 else text.len;
            u16_pos += step_u16;
        }
    }

    fn applyMarkdownTextStorageStyling(
        ts: objc.id,
        text: []const u8,
        font_key: objc.id,
        color_key: objc.id,
        font_size: f32,
        utf16_len: usize,
        is_dark: bool,
    ) void {
        const bg_key = objc.nsString("NSBackgroundColor");
        const base_sz = @max(13.0, font_size);
        const h1_font = nsFontForRole(.body_bold, base_sz + 7.0);
        const h2_font = nsFontForRole(.body_bold, base_sz + 4.0);
        const h3_font = nsFontForRole(.body_bold, base_sz + 1.5);
        const bold_font = nsFontForRole(.body_bold, base_sz);
        const mono_font = nsFontForRole(.mono, @max(11.5, base_sz - 1.0));
        const h_col = nsColorFromArgb(if (is_dark) 0xFF79C0FF else 0xFF0969DA);
        const quote_col = nsColorFromArgb(if (is_dark) 0xFF94A3B8 else 0xFF475569);
        const quote_bg = nsColorFromArgb(if (is_dark) 0x20334155 else 0x16CBD5E1);
        const code_fg = nsColorFromArgb(if (is_dark) 0xFFA5F3FC else 0xFF0F766E);
        const code_bg = nsColorFromArgb(if (is_dark) 0x3A334155 else 0x24CBD5E1);
        const fence_delim_col = nsColorFromArgb(if (is_dark) 0xFF64748B else 0xFF64748B);

        var in_fence = false;
        var pos: usize = 0;
        var u16_pos: usize = 0;
        while (pos < text.len and u16_pos < utf16_len) {
            const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
            const line = text[pos..nl];
            const line_u16 = countLineUtf16Len(line);
            const step_u16 = line_u16 + @as(usize, if (nl < text.len) 1 else 0);
            const r_len = @min(line_u16, utf16_len - u16_pos);
            if (r_len > 0) {
                const line_range = objc.NSRange{ .location = u16_pos, .length = r_len };
                const trimmed = std.mem.trimStart(u8, line, " \t");
                if (std.mem.startsWith(u8, trimmed, "```")) {
                    in_fence = !in_fence;
                    if (mono_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, mono_font, line_range);
                    if (fence_delim_col != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, fence_delim_col, line_range);
                    if (bg_key != null and code_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, code_bg, line_range);
                } else if (in_fence) {
                    if (mono_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, mono_font, line_range);
                    if (code_fg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, code_fg, line_range);
                    if (bg_key != null and code_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, code_bg, line_range);
                } else if (std.mem.startsWith(u8, trimmed, "### ")) {
                    if (h3_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, h3_font, line_range);
                    if (h_col != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, h_col, line_range);
                } else if (std.mem.startsWith(u8, trimmed, "## ")) {
                    if (h2_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, h2_font, line_range);
                    if (h_col != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, h_col, line_range);
                } else if (std.mem.startsWith(u8, trimmed, "# ")) {
                    if (h1_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, h1_font, line_range);
                    if (h_col != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, h_col, line_range);
                } else if (std.mem.startsWith(u8, trimmed, "> ")) {
                    if (quote_col != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, quote_col, line_range);
                    if (bg_key != null and quote_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, quote_bg, line_range);
                } else if (std.mem.startsWith(u8, trimmed, "|")) {
                    if (mono_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, mono_font, line_range);
                } else {
                    // Inline `code` spans and **bold** spans
                    var idx: usize = 0;
                    var u16_idx: usize = 0;
                    while (idx < line.len) {
                        if (line[idx] == '`') {
                            if (std.mem.indexOfScalarPos(u8, line, idx + 1, '`')) |end_i| {
                                const span_u16 = countLineUtf16Len(line[idx .. end_i + 1]);
                                if (u16_pos + u16_idx + span_u16 <= utf16_len) {
                                    const r = objc.NSRange{ .location = u16_pos + u16_idx, .length = span_u16 };
                                    if (mono_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, mono_font, r);
                                    if (code_fg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", color_key, code_fg, r);
                                    if (bg_key != null and code_bg != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", bg_key, code_bg, r);
                                }
                                u16_idx += span_u16;
                                idx = end_i + 1;
                                continue;
                            }
                        } else if (idx + 3 < line.len and line[idx] == '*' and line[idx + 1] == '*') {
                            if (std.mem.indexOfPos(u8, line, idx + 2, "**")) |end_i| {
                                const span_u16 = countLineUtf16Len(line[idx .. end_i + 2]);
                                if (u16_pos + u16_idx + span_u16 <= utf16_len) {
                                    const r = objc.NSRange{ .location = u16_pos + u16_idx, .length = span_u16 };
                                    if (bold_font != null) _ = objc.msgSend3(ts, void, "addAttribute:value:range:", font_key, bold_font, r);
                                }
                                u16_idx += span_u16;
                                idx = end_i + 2;
                                continue;
                            }
                        }
                        const b = line[idx];
                        u16_idx += if (b >= 0xF0) @as(usize, 2) else 1;
                        const seq_len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
                        idx = @min(line.len, idx + seq_len);
                    }
                }
            }
            pos = if (nl < text.len) nl + 1 else text.len;
            u16_pos += step_u16;
        }
    }

    fn updateEntryAppearance(entry: *Entry, desc: NativeWidgetDesc, action_target: objc.id) void {
        var scratch_a: [1024:0]u8 = undefined;
        var scratch_b: [1024:0]u8 = undefined;
        const txt_ns = if (desc.kind == .text_view)
            nsStringAllocFromSlice(desc.textSlice())
        else
            nsStringFromSlice(desc.textSlice(), &scratch_a);

        switch (desc.kind) {
            .panel => {
                if (entry.is_sidebar) {
                    const layer = objc.msgSend0(entry.view, objc.id, "layer");
                    if (layer != null) {
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", @as(objc.id, null));
                        _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, 0.0));
                    }
                } else {
                    const layer = objc.msgSend0(entry.view, objc.id, "layer");
                    if (layer != null) {
                        const bg_col = nsColorFromArgb(desc.bg_color);
                        const cg_bg = objc.msgSend0(bg_col, objc.id, "CGColor");
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", cg_bg);
                        _ = objc.msgSend1(layer, void, "setCornerRadius:", @as(objc.CGFloat, @floatCast(desc.corner_radius)));
                        _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, @floatCast(desc.border_width)));
                        if (desc.border_width > 0) {
                            const br_col = nsColorFromArgb(desc.border_color);
                            const cg_br = objc.msgSend0(br_col, objc.id, "CGColor");
                            _ = objc.msgSend1(layer, void, "setBorderColor:", cg_br);
                        }
                        if (desc.flags.in_overlay and desc.corner_radius > 0.0) {
                            const sh_col = nsColorFromArgb(graphics.Color.argb(255, 0, 0, 0));
                            const cg_sh = objc.msgSend0(sh_col, objc.id, "CGColor");
                            _ = objc.msgSend1(layer, void, "setMasksToBounds:", false);
                            _ = objc.msgSend1(layer, void, "setShadowColor:", cg_sh);
                            _ = objc.msgSend1(layer, void, "setShadowOpacity:", @as(f32, 0.36));
                            _ = objc.msgSend1(layer, void, "setShadowRadius:", @as(objc.CGFloat, 14.0));
                            _ = objc.msgSend1(layer, void, "setShadowOffset:", objc.NSSize{ .width = 0.0, .height = -4.0 });
                        } else {
                            _ = objc.msgSend1(layer, void, "setShadowOpacity:", @as(f32, 0.0));
                        }
                    }
                }
            },
            .divider => {
                const layer = objc.msgSend0(entry.view, objc.id, "layer");
                if (layer != null) {
                    const bg_col = nsColorFromArgb(desc.bg_color);
                    const cg_bg = objc.msgSend0(bg_col, objc.id, "CGColor");
                    _ = objc.msgSend1(layer, void, "setBackgroundColor:", cg_bg);
                }
            },
            .label => {
                _ = objc.msgSend1(entry.view, void, "setStringValue:", txt_ns);
                _ = objc.msgSend1(entry.view, void, "setFont:", nsFontForRole(desc.font_role, desc.font_size));
                _ = objc.msgSend1(entry.view, void, "setTextColor:", nsColorFromArgb(desc.fg_color));
                const layer = objc.msgSend0(entry.view, objc.id, "layer");
                if (desc.flags.is_badge) {
                    _ = objc.msgSend1(entry.view, void, "setAlignment:", @as(isize, 1)); // NSTextAlignmentCenter
                    if (layer != null) {
                        const bg_col = nsColorFromArgb(desc.bg_color);
                        const cg_bg = objc.msgSend0(bg_col, objc.id, "CGColor");
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", cg_bg);
                        _ = objc.msgSend1(layer, void, "setCornerRadius:", @as(objc.CGFloat, @floatCast(desc.corner_radius)));
                    }
                } else {
                    _ = objc.msgSend1(entry.view, void, "setAlignment:", @as(isize, 0)); // NSTextAlignmentLeft
                    if (layer != null) {
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", @as(objc.id, null));
                    }
                }
            },
            .button => {
                const variant = intToEnumOr(NativeButtonVariant, desc.variant, .standard);
                if (variant == .tab) {
                    layoutTabSubviews(entry, desc);
                    if (entry.control_view != null) {
                        const tab_font = nsFontForRole(if (desc.flags.selected) .body_bold else desc.font_role, desc.font_size);
                        _ = objc.msgSend1(entry.control_view, void, "setEnabled:", desc.flags.enabled);
                        _ = objc.msgSend1(entry.control_view, void, "setContentTintColor:", nsColorFromArgb(desc.fg_color));
                        applyButtonIconAndTitle(
                            entry.control_view,
                            txt_ns,
                            desc.text_len > 0,
                            tab_font,
                            desc.fg_color,
                            desc.icon_id,
                            @max(11.0, desc.font_size),
                            0,
                        );
                    }
                    const layer = objc.msgSend0(entry.view, objc.id, "layer");
                    if (layer != null) {
                        const cr: objc.CGFloat = if (desc.corner_radius > 0.0) @floatCast(desc.corner_radius) else 6.0;
                        _ = objc.msgSend1(layer, void, "setCornerRadius:", cr);
                        if (desc.flags.selected or (desc.bg_color >> 24) > 0) {
                            const bg_col = nsColorFromArgb(desc.bg_color);
                            const cg_bg = objc.msgSend0(bg_col, objc.id, "CGColor");
                            _ = objc.msgSend1(layer, void, "setBackgroundColor:", cg_bg);
                        } else {
                            _ = objc.msgSend1(layer, void, "setBackgroundColor:", @as(objc.id, null));
                        }
                        if (desc.border_width > 0.0 and ((desc.accent_color >> 24) > 0 or (desc.border_color >> 24) > 0)) {
                            const stroke_argb = if ((desc.accent_color >> 24) > 0) desc.accent_color else desc.border_color;
                            const cg_br = objc.msgSend0(nsColorFromArgb(stroke_argb), objc.id, "CGColor");
                            _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, @floatCast(desc.border_width)));
                            _ = objc.msgSend1(layer, void, "setBorderColor:", cg_br);
                        } else {
                            _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, 0.0));
                        }
                    }
                    if (entry.aux_label_2 != null) {
                        const has_aux = (desc.aux_text_len > 0);
                        _ = objc.msgSend1(entry.aux_label_2, void, "setHidden:", !has_aux);
                        if (has_aux) {
                            const aux_ns = nsStringFromSlice(desc.auxTextSlice(), &scratch_b);
                            _ = objc.msgSend1(entry.aux_label_2, void, "setStringValue:", aux_ns);
                            _ = objc.msgSend1(entry.aux_label_2, void, "setFont:", nsFontForRole(.mono, @max(10.5, desc.font_size - 1.5)));
                            _ = objc.msgSend1(entry.aux_label_2, void, "setTextColor:", nsColorFromArgb(desc.border_color));
                        }
                    }
                } else if (desc.flags.borderless) {
                    const aux = desc.auxTextSlice();
                    var combined: [1024]u8 = undefined;
                    const eff_txt_ns = if (aux.len > 0) blk: {
                        const formatted = std.fmt.bufPrint(&combined, "{s} ({s})", .{ desc.textSlice(), aux }) catch desc.textSlice();
                        break :blk nsStringFromSlice(formatted, &scratch_b);
                    } else txt_ns;
                    const has_text = (desc.text_len > 0 or aux.len > 0);
                    const font = nsFontForRole(desc.font_role, desc.font_size);
                    _ = objc.msgSend1(entry.view, void, "setBordered:", false);
                    _ = objc.msgSend1(entry.view, void, "setWantsLayer:", true);
                    _ = objc.msgSend1(entry.view, void, "setEnabled:", desc.flags.enabled);
                    _ = objc.msgSend1(entry.view, void, "setContentTintColor:", nsColorFromArgb(desc.fg_color));
                    _ = objc.msgSend1(entry.view, void, "setImageHugsTitle:", (desc.icon_id != 0 and has_text));
                    applyButtonIconAndTitle(
                        entry.view,
                        eff_txt_ns,
                        has_text,
                        font,
                        desc.fg_color,
                        desc.icon_id,
                        @max(11.0, desc.font_size),
                        1, // NSTextAlignmentCenter
                    );
                    if (objc.msgSend0(entry.view, objc.id, "layer")) |layer| {
                        _ = objc.msgSend1(layer, void, "setCornerRadius:", @as(objc.CGFloat, @floatCast(desc.corner_radius)));
                        if ((desc.bg_color >> 24) > 0) {
                            const cg_bg = objc.msgSend0(nsColorFromArgb(desc.bg_color), objc.id, "CGColor");
                            _ = objc.msgSend1(layer, void, "setBackgroundColor:", cg_bg);
                        } else {
                            _ = objc.msgSend1(layer, void, "setBackgroundColor:", @as(objc.id, null));
                        }
                        if (desc.border_width > 0.0 and (desc.border_color >> 24) > 0) {
                            const cg_br = objc.msgSend0(nsColorFromArgb(desc.border_color), objc.id, "CGColor");
                            _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, @floatCast(desc.border_width)));
                            _ = objc.msgSend1(layer, void, "setBorderColor:", cg_br);
                        } else {
                            _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, 0.0));
                        }
                    }
                } else {
                    const aux = desc.auxTextSlice();
                    _ = objc.msgSend1(entry.view, void, "setBordered:", true);
                    if (aux.len > 0) {
                        var combined: [1024]u8 = undefined;
                        const formatted = std.fmt.bufPrint(&combined, "{s} ({s})", .{ desc.textSlice(), aux }) catch desc.textSlice();
                        _ = objc.msgSend1(entry.view, void, "setTitle:", nsStringFromSlice(formatted, &scratch_b));
                    } else {
                        _ = objc.msgSend1(entry.view, void, "setTitle:", txt_ns);
                    }
                    if (sfSymbolImage(desc.icon_id, @max(11.0, desc.font_size))) |sym_img| {
                        _ = objc.msgSend1(entry.view, void, "setImage:", sym_img);
                        _ = objc.msgSend1(entry.view, void, "setImagePosition:", @as(usize, if (desc.text_len > 0 or aux.len > 0) 2 else 1));
                    } else {
                        _ = objc.msgSend1(entry.view, void, "setImage:", @as(objc.id, null));
                        _ = objc.msgSend1(entry.view, void, "setImagePosition:", @as(usize, 0));
                    }
                    _ = objc.msgSend1(entry.view, void, "setFont:", nsFontForRole(desc.font_role, desc.font_size));
                    _ = objc.msgSend1(entry.view, void, "setEnabled:", desc.flags.enabled);
                    if (objc.msgSend0(entry.view, objc.id, "layer")) |layer| {
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", @as(objc.id, null));
                        _ = objc.msgSend1(layer, void, "setBorderWidth:", @as(objc.CGFloat, 0.0));
                    }
                    switch (variant) {
                        .primary, .danger => {
                            _ = objc.msgSend1(entry.view, void, "setBezelColor:", nsColorFromArgb(desc.bg_color));
                            _ = objc.msgSend1(entry.view, void, "setContentTintColor:", nsColorFromArgb(desc.fg_color));
                        },
                        .standard, .toolbar, .tab => {
                            _ = objc.msgSend1(entry.view, void, "setBezelColor:", @as(objc.id, null));
                            _ = objc.msgSend1(entry.view, void, "setContentTintColor:", if (desc.icon_id != 0) nsColorFromArgb(desc.fg_color) else @as(objc.id, null));
                        },
                    }
                }
            },
            .dropdown => {
                var combined: [1024]u8 = undefined;
                const formatted = std.fmt.bufPrint(&combined, "{s} ▾", .{desc.textSlice()}) catch desc.textSlice();
                _ = objc.msgSend1(entry.view, void, "setTitle:", nsStringFromSlice(formatted, &scratch_b));
                _ = objc.msgSend1(entry.view, void, "setFont:", nsFontForRole(desc.font_role, desc.font_size));
                _ = objc.msgSend1(entry.view, void, "setBezelColor:", nsColorFromArgb(desc.bg_color));
                _ = objc.msgSend1(entry.view, void, "setContentTintColor:", nsColorFromArgb(desc.fg_color));
            },
            .toggle => {
                _ = objc.msgSend1(entry.view, void, "setTitle:", txt_ns);
                _ = objc.msgSend1(entry.view, void, "setFont:", nsFontForRole(desc.font_role, desc.font_size));
                _ = objc.msgSend1(entry.view, void, "setState:", @as(isize, if (desc.bool_val) 1 else 0));
                _ = objc.msgSend1(entry.view, void, "setContentTintColor:", nsColorFromArgb(desc.fg_color));
            },
            .slider => {
                if (entry.aux_label_1 != null) {
                    _ = objc.msgSend1(entry.aux_label_1, void, "setStringValue:", txt_ns);
                    _ = objc.msgSend1(entry.aux_label_1, void, "setFont:", nsFontForRole(.body, desc.font_size));
                    _ = objc.msgSend1(entry.aux_label_1, void, "setTextColor:", nsColorFromArgb(desc.fg_color));
                }
                if (entry.aux_label_2 != null) {
                    const aux_ns = nsStringFromSlice(desc.auxTextSlice(), &scratch_b);
                    _ = objc.msgSend1(entry.aux_label_2, void, "setStringValue:", aux_ns);
                    _ = objc.msgSend1(entry.aux_label_2, void, "setFont:", nsFontForRole(.mono, @max(10.0, desc.font_size - 1.5)));
                    _ = objc.msgSend1(entry.aux_label_2, void, "setTextColor:", nsColorFromArgb(desc.border_color));
                }
                if (entry.control_view != null) {
                    _ = objc.msgSend1(entry.control_view, void, "setMinValue:", @as(f64, @floatCast(desc.min_val)));
                    _ = objc.msgSend1(entry.control_view, void, "setMaxValue:", @as(f64, @floatCast(desc.max_val)));
                    _ = objc.msgSend1(entry.control_view, void, "setDoubleValue:", @as(f64, @floatCast(desc.float_val)));
                }
            },
            .text_field => {
                const editor = objc.msgSend0(entry.view, objc.id, "currentEditor");
                const is_editing = (editor != null);
                const has_marked = if (editor != null) objc.msgSend0(editor, bool, "hasMarkedText") else false;
                const utf16_len = if (txt_ns != null) objc.msgSend0(txt_ns, usize, "length") else 0;

                const cur_ns = if (editor != null)
                    objc.msgSend0(editor, objc.id, "string")
                else
                    objc.msgSend0(entry.view, objc.id, "stringValue");
                var cur_slice: []const u8 = "";
                if (cur_ns != null) {
                    if (objc.msgSend0(cur_ns, ?[*:0]const u8, "UTF8String")) |cstr| {
                        cur_slice = std.mem.span(cstr);
                    }
                }
                if (!has_marked and !std.mem.eql(u8, cur_slice, desc.textSlice())) {
                    _ = objc.msgSend1(entry.view, void, "setStringValue:", txt_ns);
                    if (objc.msgSend0(entry.view, objc.id, "currentEditor")) |ed_after| {
                        const sel = if (desc.flags.select_all_on_focus)
                            objc.NSRange{ .location = 0, .length = utf16_len }
                        else
                            objc.NSRange{ .location = utf16_len, .length = 0 };
                        _ = objc.msgSend1(ed_after, void, "setSelectedRange:", sel);
                    }
                }

                const dark_box = useCustomDarkFieldBox(desc);
                if (entry.aux_label_2 != null) {
                    _ = objc.msgSend1(entry.aux_label_2, void, "setHidden:", !dark_box);
                    if (dark_box) {
                        _ = objc.msgSend1(entry.aux_label_2, void, "setContentTintColor:", nsColorFromArgb(graphics.Color.withAlpha(desc.fg_color, 175)));
                    }
                }
                if (entry.aux_label_1 != null) {
                    _ = objc.msgSend1(entry.aux_label_1, void, "setHidden:", !dark_box);
                    if (dark_box) {
                        if (objc.msgSend0(entry.aux_label_1, objc.id, "layer")) |bg_layer| {
                            _ = objc.msgSend1(bg_layer, void, "setMasksToBounds:", true);
                            _ = objc.msgSend1(bg_layer, void, "setCornerRadius:", @as(objc.CGFloat, if (desc.flags.is_search) 7.0 else 6.0));
                            const cg_bg = objc.msgSend0(nsColorFromArgb(desc.bg_color), objc.id, "CGColor");
                            _ = objc.msgSend1(bg_layer, void, "setBackgroundColor:", cg_bg);
                            _ = objc.msgSend1(bg_layer, void, "setBorderWidth:", @as(objc.CGFloat, 1.0));
                            const stroke_col = if (desc.flags.focused and (desc.accent_color >> 24) > 0) desc.accent_color else desc.border_color;
                            const cg_br = objc.msgSend0(nsColorFromArgb(stroke_col), objc.id, "CGColor");
                            _ = objc.msgSend1(bg_layer, void, "setBorderColor:", cg_br);
                        }
                    }
                }

                const new_style_hash = textFieldStyleHash(desc);
                if (entry.style_hash != new_style_hash) {
                    const ph_ns = nsStringFromSlice(desc.auxTextSlice(), &scratch_b);
                    _ = objc.msgSend1(entry.view, void, "setPlaceholderString:", ph_ns);
                    _ = objc.msgSend1(entry.view, void, "setFont:", nsFontForRole(desc.font_role, desc.font_size));
                    _ = objc.msgSend1(entry.view, void, "setTextColor:", nsColorFromArgb(desc.fg_color));
                    _ = objc.msgSend1(entry.view, void, "setEnabled:", desc.flags.enabled);
                    if (!is_editing) {
                        _ = objc.msgSend1(entry.view, void, "setFocusRingType:", @as(usize, if (dark_box or desc.flags.borderless) 1 else 0));
                        _ = objc.msgSend1(entry.view, void, "setBezeled:", !desc.flags.borderless and !dark_box);
                        _ = objc.msgSend1(entry.view, void, "setDrawsBackground:", false);
                        if (!dark_box and !desc.flags.borderless and !desc.flags.is_search) {
                            _ = objc.msgSend1(entry.view, void, "setBezelStyle:", @as(usize, 1));
                        }
                        if (entry.clip_view != null) {
                            const cf = objc.msgSend0(entry.clip_view, objc.NSRect, "frame");
                            const eff_clip = graphics.Rect.xywh(
                                @floatCast(cf.origin.x),
                                @floatCast(cf.origin.y),
                                @floatCast(cf.size.width),
                                @floatCast(cf.size.height),
                            );
                            layoutTextFieldSubviews(entry, desc, eff_clip);
                        }
                        entry.style_hash = new_style_hash;
                    }
                }

                if (is_editing) {
                    if (!desc.flags.focused and entry.was_focused) {
                        const win = objc.msgSend0(entry.view, objc.id, "window");
                        if (win != null) {
                            const cv = objc.msgSend0(win, objc.id, "contentView");
                            if (cv != null) _ = objc.msgSend1(win, bool, "makeFirstResponder:", cv);
                        }
                        entry.was_focused = false;
                    } else {
                        if (desc.flags.select_all_on_focus) {
                            _ = objc.msgSend1(editor, void, "setSelectedRange:", objc.NSRange{
                                .location = 0,
                                .length = utf16_len,
                            });
                        }
                        entry.was_focused = true;
                    }
                } else if (desc.flags.focused and !entry.was_focused) {
                    const win = objc.msgSend0(entry.view, objc.id, "window");
                    if (win != null) {
                        _ = objc.msgSend1(win, bool, "makeFirstResponder:", entry.view);
                        if (!desc.flags.select_all_on_focus) {
                            if (objc.msgSend0(entry.view, objc.id, "currentEditor")) |new_ed| {
                                _ = objc.msgSend1(new_ed, void, "setSelectedRange:", objc.NSRange{
                                    .location = utf16_len,
                                    .length = 0,
                                });
                            }
                        }
                    }
                    entry.was_focused = true;
                } else {
                    entry.was_focused = desc.flags.focused;
                }
            },
            .progress => {
                const clamped: f64 = @floatCast(std.math.clamp(desc.float_val, 0.0, 1.0));
                _ = objc.msgSend1(entry.view, void, "setMinValue:", @as(f64, 0.0));
                _ = objc.msgSend1(entry.view, void, "setMaxValue:", @as(f64, 1.0));
                _ = objc.msgSend1(entry.view, void, "setDoubleValue:", clamped);
            },
            .text_view => blk: {
                const tv = entry.control_view;
                if (tv == null) break :blk;
                const sv = entry.view;
                const is_editing = isEntryActivelyEditing(entry);
                const has_marked = objc.msgSend0(tv, bool, "hasMarkedText");
                const utf16_len = if (txt_ns != null) objc.msgSend0(txt_ns, usize, "length") else 0;

                const cur_ns = objc.msgSend0(tv, objc.id, "string");
                var cur_slice: []const u8 = "";
                if (cur_ns != null) {
                    if (objc.msgSend0(cur_ns, ?[*:0]const u8, "UTF8String")) |cstr| {
                        cur_slice = std.mem.span(cstr);
                    }
                }
                const clip_view = objc.msgSend0(sv, objc.id, "contentView");
                const prev_bounds = if (clip_view != null)
                    objc.msgSend0(clip_view, objc.NSRect, "bounds")
                else
                    std.mem.zeroes(objc.NSRect);
                const prev_tv_frame = objc.msgSend0(tv, objc.NSRect, "frame");
                const prev_max_y = @max(0.0, prev_tv_frame.size.height - prev_bounds.size.height);
                const was_at_bottom = (prev_max_y <= 2.0) or (prev_bounds.origin.y >= prev_max_y - 8.0);
                const host_text_changed = !has_marked and !std.mem.eql(u8, cur_slice, desc.textSlice());

                if (host_text_changed) {
                    const prev_sel = objc.msgSend0(tv, objc.NSRange, "selectedRange");
                    _ = objc.msgSend1(tv, void, "setString:", txt_ns);
                    const sel = if (desc.flags.select_all_on_focus)
                        objc.NSRange{ .location = 0, .length = utf16_len }
                    else blk_sel: {
                        const loc = @min(prev_sel.location, utf16_len);
                        const len = @min(prev_sel.length, utf16_len - loc);
                        break :blk_sel objc.NSRange{ .location = loc, .length = len };
                    };
                    _ = objc.msgSend1(tv, void, "setSelectedRange:", sel);
                }

                entry.has_placeholder = (desc.syntax_lang != @backingInt(graphics.SyntaxLanguage.ansi_spans)) and (desc.aux_text_len > 0);
                if (entry.aux_label_1 != null) {
                    const hide_ph = !entry.has_placeholder or (desc.text_len > 0);
                    if (objc.msgSend0(entry.aux_label_1, bool, "isHidden") != hide_ph) {
                        _ = objc.msgSend1(entry.aux_label_1, void, "setHidden:", hide_ph);
                    }
                }

                const new_style_hash = textViewStyleHash(desc);
                if (entry.style_hash != new_style_hash) {
                    const font = nsFontForRole(desc.font_role, desc.font_size);
                    _ = objc.msgSend1(tv, void, "setFont:", font);
                    _ = objc.msgSend1(tv, void, "setTextColor:", nsColorFromArgb(desc.fg_color));
                    _ = objc.msgSend1(tv, void, "setInsertionPointColor:", nsColorFromArgb(desc.accent_color));
                    const can_edit = desc.flags.enabled and !desc.flags.read_only;
                    _ = objc.msgSend1(tv, void, "setEditable:", can_edit);
                    _ = objc.msgSend1(tv, void, "setSelectable:", desc.flags.enabled);
                    if (desc.font_role.isMono()) {
                        _ = objc.msgSend1(tv, void, "setContinuousSpellCheckingEnabled:", false);
                        _ = objc.msgSend1(tv, void, "setGrammarCheckingEnabled:", false);
                    }

                    entry.show_line_numbers = desc.flags.show_line_numbers;
                    ensureLineNumberRuler(sv, tv, action_target, desc.flags.show_line_numbers);

                    entry.word_wrap = desc.flags.word_wrap;
                    _ = objc.msgSend1(sv, void, "setHasHorizontalScroller:", !desc.flags.word_wrap);
                    _ = objc.msgSend1(tv, void, "setHorizontallyResizable:", !desc.flags.word_wrap);
                    const resize_mask: usize = if (desc.flags.word_wrap) (1 << 1) else ((1 << 1) | (1 << 4));
                    _ = objc.msgSend1(tv, void, "setAutoresizingMask:", resize_mask);
                    _ = objc.msgSend0(sv, void, "tile");
                    const content_sz = objc.msgSend0(sv, objc.NSSize, "contentSize");
                    const clip_v = objc.msgSend0(sv, objc.id, "contentView");
                    const clip_x: f64 = if (clip_v != null) objc.msgSend0(clip_v, objc.NSRect, "frame").origin.x else 0.0;
                    const ruler_pending: f64 = if (desc.flags.show_line_numbers and clip_x < 1.0) 44.0 else 0.0;
                    const wrap_w = @max(1.0, content_sz.width - ruler_pending);
                    const wrap_h = @max(1.0, content_sz.height);
                    _ = objc.msgSend1(tv, void, "setMinSize:", objc.NSSize{ .width = wrap_w, .height = wrap_h });
                    _ = objc.msgSend1(tv, void, "setMaxSize:", objc.NSSize{
                        .width = if (desc.flags.word_wrap) wrap_w else 1.0e7,
                        .height = 1.0e7,
                    });
                    if (desc.flags.word_wrap) {
                        var cur_tv_frame = objc.msgSend0(tv, objc.NSRect, "frame");
                        cur_tv_frame.size.width = wrap_w;
                        _ = objc.msgSend1(tv, void, "setFrame:", cur_tv_frame);
                    }
                    if (objc.msgSend0(tv, objc.id, "textContainer")) |tc| {
                        const tc_w = @max(1.0, wrap_w - 20.0);
                        _ = objc.msgSend1(tc, void, "setWidthTracksTextView:", desc.flags.word_wrap);
                        _ = objc.msgSend1(tc, void, "setContainerSize:", objc.NSSize{
                            .width = if (desc.flags.word_wrap) tc_w else 1.0e7,
                            .height = 1.0e7,
                        });
                        if (objc.msgSend0(tv, objc.id, "layoutManager")) |lm| {
                            _ = objc.msgSend1(lm, void, "ensureLayoutForTextContainer:", tc);
                        }
                    }

                    const bg_col = nsColorFromArgb(desc.bg_color);
                    _ = objc.msgSend1(sv, void, "setDrawsBackground:", !desc.flags.borderless);
                    _ = objc.msgSend1(sv, void, "setBackgroundColor:", bg_col);
                    _ = objc.msgSend1(tv, void, "setDrawsBackground:", !desc.flags.borderless);
                    _ = objc.msgSend1(tv, void, "setBackgroundColor:", bg_col);
                    if (objc.msgSend0(sv, objc.id, "layer")) |layer| {
                        _ = objc.msgSend1(layer, void, "setCornerRadius:", @as(objc.CGFloat, @floatCast(desc.corner_radius)));
                        const bw: objc.CGFloat = if (desc.flags.borderless) 0.0 else 1.0;
                        _ = objc.msgSend1(layer, void, "setBorderWidth:", bw);
                        const cg_br = objc.msgSend0(nsColorFromArgb(desc.border_color), objc.id, "CGColor");
                        _ = objc.msgSend1(layer, void, "setBorderColor:", cg_br);
                    }
                    const aux_ph = if (desc.syntax_lang == @backingInt(graphics.SyntaxLanguage.ansi_spans)) "" else desc.auxTextSlice();
                    if (entry.aux_label_1 != null) {
                        const ph_ns = nsStringFromSlice(aux_ph, &scratch_b);
                        _ = objc.msgSend1(entry.aux_label_1, void, "setStringValue:", ph_ns);
                        _ = objc.msgSend1(entry.aux_label_1, void, "setFont:", font);
                        _ = objc.msgSend1(entry.aux_label_1, void, "setTextColor:", nsColorFromArgb(desc.border_color));
                    }
                    entry.style_hash = new_style_hash;
                    entry.syntax_hash = 0;
                    entry.syntax_lang = desc.syntax_lang;
                    entry.font_role = desc.font_role;
                    entry.font_size = desc.font_size;
                    entry.fg_color = desc.fg_color;
                    entry.bg_color = desc.bg_color;
                }

                applyTextViewSyntaxHighlighting(tv, entry, desc.textSlice(), desc.auxTextSlice());
                if (desc.flags.show_line_numbers) {
                    if (objc.msgSend0(sv, objc.id, "verticalRulerView")) |ruler| {
                        _ = objc.msgSend1(ruler, void, "setNeedsDisplay:", true);
                    }
                }

                if (is_editing) {
                    if (!desc.flags.focused and entry.was_focused) {
                        const win = objc.msgSend0(tv, objc.id, "window");
                        if (win != null) {
                            const cv = objc.msgSend0(win, objc.id, "contentView");
                            if (cv != null) _ = objc.msgSend1(win, bool, "makeFirstResponder:", cv);
                        }
                        entry.was_focused = false;
                    } else {
                        if (desc.flags.select_all_on_focus) {
                            _ = objc.msgSend1(tv, void, "setSelectedRange:", objc.NSRange{
                                .location = 0,
                                .length = utf16_len,
                            });
                        }
                        entry.was_focused = true;
                    }
                } else if (desc.flags.focused and !entry.was_focused) {
                    const win = objc.msgSend0(tv, objc.id, "window");
                    if (win != null) {
                        _ = objc.msgSend1(win, bool, "makeFirstResponder:", tv);
                        if (desc.flags.select_all_on_focus) {
                            _ = objc.msgSend1(tv, void, "setSelectedRange:", objc.NSRange{ .location = 0, .length = utf16_len });
                        } else if (!desc.flags.apply_selection) {
                            const cur_sel = objc.msgSend0(tv, objc.NSRange, "selectedRange");
                            const loc = @min(cur_sel.location, utf16_len);
                            const len = @min(cur_sel.length, utf16_len - loc);
                            _ = objc.msgSend1(tv, void, "setSelectedRange:", objc.NSRange{ .location = loc, .length = len });
                        }
                    }
                    entry.was_focused = true;
                } else {
                    entry.was_focused = desc.flags.focused;
                }

                if (host_text_changed or desc.flags.apply_selection) {
                    if (objc.msgSend0(tv, objc.id, "layoutManager")) |lm| {
                        if (objc.msgSend0(tv, objc.id, "textContainer")) |tc| {
                            _ = objc.msgSend1(lm, void, "ensureLayoutForTextContainer:", tc);
                        }
                    }
                    _ = objc.msgSend0(tv, void, "sizeToFit");

                    const cur_clip_bounds = if (clip_view != null)
                        objc.msgSend0(clip_view, objc.NSRect, "bounds")
                    else
                        std.mem.zeroes(objc.NSRect);
                    const new_tv_frame = objc.msgSend0(tv, objc.NSRect, "frame");
                    const new_max_y = @max(0.0, new_tv_frame.size.height - cur_clip_bounds.size.height);

                    if (desc.flags.apply_selection) {
                        const txt_slice = desc.textSlice();
                        const s_raw = @min(@as(usize, desc.sel_start), txt_slice.len);
                        const e_raw = @min(@as(usize, desc.sel_end), txt_slice.len);
                        const lo_b = @min(s_raw, e_raw);
                        const hi_b = @max(s_raw, e_raw);
                        const lo_u16 = @min(utf16IndexForUtf8ByteOffset(txt_slice, lo_b), utf16_len);
                        const hi_u16 = @min(utf16IndexForUtf8ByteOffset(txt_slice, hi_b), utf16_len);
                        const target_range = objc.NSRange{ .location = lo_u16, .length = hi_u16 -| lo_u16 };
                        _ = objc.msgSend1(tv, void, "setSelectedRange:", target_range);

                        const on_last_line = (std.mem.indexOfScalarPos(u8, txt_slice, hi_b, '\n') == null);
                        if (desc.flags.read_only and on_last_line) {
                            if (clip_view != null) {
                                _ = objc.msgSend1(clip_view, void, "scrollToPoint:", objc.NSPoint{
                                    .x = 0.0,
                                    .y = new_max_y,
                                });
                                _ = objc.msgSend1(sv, void, "reflectScrolledClipView:", clip_view);
                            }
                        } else {
                            if (host_text_changed and clip_view != null) {
                                const restore_y = if (desc.flags.read_only and was_at_bottom)
                                    new_max_y
                                else
                                    @min(prev_bounds.origin.y, new_max_y);
                                _ = objc.msgSend1(clip_view, void, "scrollToPoint:", objc.NSPoint{
                                    .x = prev_bounds.origin.x,
                                    .y = restore_y,
                                });
                                _ = objc.msgSend1(sv, void, "reflectScrolledClipView:", clip_view);
                            }
                            _ = objc.msgSend1(tv, void, "scrollRangeToVisible:", target_range);
                        }
                    } else if (!desc.flags.select_all_on_focus and host_text_changed and clip_view != null) {
                        const restore_y = if (desc.flags.read_only and was_at_bottom)
                            new_max_y
                        else
                            @min(prev_bounds.origin.y, new_max_y);
                        _ = objc.msgSend1(clip_view, void, "scrollToPoint:", objc.NSPoint{
                            .x = prev_bounds.origin.x,
                            .y = restore_y,
                        });
                        _ = objc.msgSend1(sv, void, "reflectScrolledClipView:", clip_view);
                    }
                }
            },
            .pdf_view => blk: {
                if (entry.view == null) break :blk;
                if ((desc.bg_color >> 24) > 0) {
                    _ = objc.msgSend1(entry.view, void, "setBackgroundColor:", nsColorFromArgb(desc.bg_color));
                }
                const PDFDocument = objc.objc_getClass("PDFDocument") orelse break :blk;
                var doc: objc.id = null;
                const file_path = desc.textSlice();
                if (file_path.len > 0) {
                    if (objc.objc_getClass("NSURL")) |NSURL| {
                        const path_ns = nsStringFromSlice(file_path, &scratch_a);
                        const url = objc.msgSend1(NSURL, objc.id, "fileURLWithPath:", path_ns);
                        if (url != null) {
                            doc = objc.msgSend1(objc.msgSend0(PDFDocument, objc.id, "alloc"), objc.id, "initWithURL:", url);
                        }
                    }
                }
                if (doc == null and desc.aux_text_len > 0) {
                    const aux_bytes = desc.auxTextSlice();
                    if (objc.objc_getClass("NSData")) |NSData| {
                        const data = objc.msgSend2(NSData, objc.id, "dataWithBytes:length:", @as(?*const anyopaque, aux_bytes.ptr), aux_bytes.len);
                        if (data != null) {
                            doc = objc.msgSend1(objc.msgSend0(PDFDocument, objc.id, "alloc"), objc.id, "initWithData:", data);
                        }
                    }
                }
                _ = objc.msgSend1(entry.view, void, "setDocument:", doc);
                if (doc != null) _ = objc.msgSend0(doc, void, "release");
            },
            .image_view => blk: {
                if (entry.view == null) break :blk;
                if (objc.msgSend0(entry.view, objc.id, "layer")) |layer| {
                    if ((desc.bg_color >> 24) > 0) {
                        const cg_bg = objc.msgSend0(nsColorFromArgb(desc.bg_color), objc.id, "CGColor");
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", cg_bg);
                    } else {
                        _ = objc.msgSend1(layer, void, "setBackgroundColor:", @as(objc.id, null));
                    }
                }
                const NSImage = objc.objc_getClass("NSImage") orelse break :blk;
                var img: objc.id = null;
                const file_path = desc.textSlice();
                if (file_path.len > 0) {
                    const path_ns = nsStringFromSlice(file_path, &scratch_a);
                    img = objc.msgSend1(objc.msgSend0(NSImage, objc.id, "alloc"), objc.id, "initWithContentsOfFile:", path_ns);
                }
                if (img == null and desc.aux_text_len > 0) {
                    const aux_bytes = desc.auxTextSlice();
                    if (objc.objc_getClass("NSData")) |NSData| {
                        const data = objc.msgSend2(NSData, objc.id, "dataWithBytes:length:", @as(?*const anyopaque, aux_bytes.ptr), aux_bytes.len);
                        if (data != null) {
                            img = objc.msgSend1(objc.msgSend0(NSImage, objc.id, "alloc"), objc.id, "initWithData:", data);
                        }
                    }
                }
                _ = objc.msgSend1(entry.view, void, "setImage:", img);
                if (img != null) _ = objc.msgSend0(img, void, "release");
            },
        }
        entry.visual_hash = desc.visual_hash;
    }

    fn syncWidgetsImpl(ptr: *anyopaque, descs: []const NativeWidgetDesc, _: *const ThemePalette) void {
        const self: *MacNativeWidgetBackendImpl = @ptrCast(@alignCast(ptr));
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);

        self.epoch += 1;
        const epoch = self.epoch;

        if (descs.len == 0) {
            self.active_editor_wid = 0;
            var it = self.entries.valueIterator();
            while (it.next()) |entry| {
                if (entry.control_view != null) {
                    _ = self.control_to_wid.remove(@intFromPtr(entry.control_view));
                }
                destroyEntryViews(self.action_target, entry);
            }
            self.entries.clearRetainingCapacity();
            if (self.overlay_view != null) {
                _ = objc.msgSend1(self.overlay_view, void, "setHidden:", true);
            }
            return;
        }

        const ov = self.ensureOverlayView() orelse return;
        _ = objc.msgSend1(ov, void, "setHidden:", false);
        const win_bounds = objc.msgSend0(ov, objc.NSRect, "bounds");

        self.ordered_wids.clearRetainingCapacity();
        for (descs) |desc| {
            self.ordered_wids.append(self.allocator, desc.wid) catch {};
            if (self.entries.getPtr(desc.wid)) |existing| {
                if (existing.kind != desc.kind or existing.variant != desc.variant or existing.is_sidebar != desc.flags.is_sidebar or existing.is_search != desc.flags.is_search or existing.in_overlay != desc.flags.in_overlay) {
                    if (existing.control_view != null) {
                        _ = self.control_to_wid.remove(@intFromPtr(existing.control_view));
                    }
                    destroyEntryViews(self.action_target, existing);
                    if (self.createViewsForDesc(desc, ov)) |created| {
                        existing.* = created;
                        updateEntryGeometry(existing, desc, win_bounds);
                        updateEntryAppearance(existing, desc, self.action_target);
                        existing.last_seen_epoch = epoch;
                    }
                    continue;
                }
                const was_hidden = objc.msgSend0(existing.clip_view, bool, "isHidden");
                const geom_changed = !std.meta.eql(existing.bounds, desc.bounds) or !std.meta.eql(existing.clip_rect, desc.clip_rect);
                if (geom_changed or was_hidden != desc.flags.hidden) {
                    updateEntryGeometry(existing, desc, win_bounds);
                }
                if (desc.flags.hidden) {
                    if (existing.was_focused) {
                        if (isEntryActivelyEditing(existing)) {
                            const win = objc.msgSend0(existing.clip_view, objc.id, "window");
                            if (win != null) {
                                const cv = objc.msgSend0(win, objc.id, "contentView");
                                if (cv != null) _ = objc.msgSend1(win, bool, "makeFirstResponder:", cv);
                            }
                        }
                        existing.was_focused = false;
                    }
                    existing.visual_hash = desc.visual_hash;
                    existing.last_seen_epoch = epoch;
                    continue;
                }
                if (was_hidden or existing.visual_hash != desc.visual_hash) {
                    updateEntryAppearance(existing, desc, self.action_target);
                }
                existing.last_seen_epoch = epoch;
            } else {
                var created = self.createViewsForDesc(desc, ov) orelse continue;
                updateEntryGeometry(&created, desc, win_bounds);
                if (!desc.flags.hidden) {
                    updateEntryAppearance(&created, desc, self.action_target);
                }
                created.last_seen_epoch = epoch;
                self.entries.put(self.allocator, desc.wid, created) catch {
                    destroyEntryViews(self.action_target, &created);
                    continue;
                };
            }
        }

        // Remove stale entries no longer emitted this frame
        var to_remove: std.ArrayListUnmanaged(u64) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.last_seen_epoch != epoch) {
                to_remove.append(self.allocator, kv.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |wid| {
            if (self.active_editor_wid == wid) self.active_editor_wid = 0;
            if (self.entries.fetchRemove(wid)) |removed| {
                if (removed.value.control_view != null) {
                    _ = self.control_to_wid.remove(@intFromPtr(removed.value.control_view));
                }
                destroyEntryViews(self.action_target, &removed.value);
            }
        }

        // Keep sibling stacking consistent with emission order without detaching an active editor's clip_view.
        self.reconcileSubviewOrder(ov);
    }

    fn reconcileSubviewOrder(self: *MacNativeWidgetBackendImpl, ov: objc.id) void {
        const wids = self.ordered_wids.items;
        if (wids.len == 0) return;

        var clips_buf: [512]objc.id = undefined;
        var clips_dyn: std.ArrayListUnmanaged(objc.id) = .empty;
        defer clips_dyn.deinit(self.allocator);

        var clips: []objc.id = undefined;
        var clip_count: usize = 0;
        var active_idx: ?usize = null;

        if (wids.len <= clips_buf.len) {
            for (wids) |wid| {
                if (self.entries.getPtr(wid)) |entry| {
                    if (entry.clip_view != null) {
                        if (active_idx == null and isEntryActivelyEditing(entry)) {
                            active_idx = clip_count;
                        }
                        clips_buf[clip_count] = entry.clip_view;
                        clip_count += 1;
                    }
                }
            }
            clips = clips_buf[0..clip_count];
        } else {
            clips_dyn.ensureTotalCapacity(self.allocator, wids.len) catch return;
            for (wids) |wid| {
                if (self.entries.getPtr(wid)) |entry| {
                    if (entry.clip_view != null) {
                        if (active_idx == null and isEntryActivelyEditing(entry)) {
                            active_idx = clips_dyn.items.len;
                        }
                        clips_dyn.appendAssumeCapacity(entry.clip_view);
                    }
                }
            }
            clips = clips_dyn.items;
        }

        if (clips.len <= 1) return;

        const subviews = objc.msgSend0(ov, objc.id, "subviews");
        if (subviews != null) {
            const sub_count = objc.msgSend0(subviews, usize, "count");
            if (sub_count == clips.len) {
                var all_match = true;
                for (clips, 0..) |clip, idx| {
                    const existing_sv = objc.msgSend1(subviews, objc.id, "objectAtIndex:", idx);
                    if (existing_sv != clip) {
                        all_match = false;
                        break;
                    }
                }
                if (all_match) return;
            }
        }

        if (active_idx) |anchor| {
            var k = anchor;
            while (k > 0) {
                k -= 1;
                _ = objc.msgSend3(ov, void, "addSubview:positioned:relativeTo:", clips[k], @as(isize, -1), clips[k + 1]);
            }
            var m = anchor + 1;
            while (m < clips.len) : (m += 1) {
                _ = objc.msgSend3(ov, void, "addSubview:positioned:relativeTo:", clips[m], @as(isize, 1), clips[m - 1]);
            }
        } else {
            if (subviews != null and objc.msgSend0(subviews, usize, "count") > 0) {
                const first_sv = objc.msgSend1(subviews, objc.id, "objectAtIndex:", @as(usize, 0));
                if (first_sv != clips[0]) {
                    _ = objc.msgSend3(ov, void, "addSubview:positioned:relativeTo:", clips[0], @as(isize, -1), first_sv);
                }
            }
            var m: usize = 1;
            while (m < clips.len) : (m += 1) {
                _ = objc.msgSend3(ov, void, "addSubview:positioned:relativeTo:", clips[m], @as(isize, 1), clips[m - 1]);
            }
        }
    }

    fn pollEventsImpl(ptr: *anyopaque, out_events: []NativeWidgetEvent) usize {
        const self: *MacNativeWidgetBackendImpl = @ptrCast(@alignCast(ptr));
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);
        self.syncResponderFocusEvents();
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
        const self: *const MacNativeWidgetBackendImpl = @ptrCast(@alignCast(ptr));
        const entry = self.entries.getPtr(wid) orelse return null;
        if (entry.kind != .text_field and entry.kind != .text_view) return null;
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);
        const ns_str = if (entry.kind == .text_field) blk: {
            if (entry.view == null) break :blk null;
            if (objc.msgSend0(entry.view, objc.id, "currentEditor")) |ed| {
                break :blk objc.msgSend0(ed, objc.id, "string");
            }
            break :blk objc.msgSend0(entry.view, objc.id, "stringValue");
        } else (if (entry.control_view != null) objc.msgSend0(entry.control_view, objc.id, "string") else null);
        if (ns_str == null) return out_buf[0..0];
        if (objc.msgSend0(ns_str, ?[*:0]const u8, "UTF8String")) |c_str| {
            const slice = std.mem.span(c_str);
            var n = @min(out_buf.len, slice.len);
            if (n < slice.len) {
                while (n > 0 and (slice[n] & 0b1100_0000) == 0b1000_0000) : (n -= 1) {}
            }
            if (n > 0) @memcpy(out_buf[0..n], slice[0..n]);
            return out_buf[0..n];
        }
        return out_buf[0..0];
    }

    fn readWidgetSelectionImpl(ptr: *anyopaque, wid: u64) ?NativeWidgetSelection {
        const self: *const MacNativeWidgetBackendImpl = @ptrCast(@alignCast(ptr));
        const entry = self.entries.getPtr(wid) orelse return null;
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);
        return switch (entry.kind) {
            .text_field => blk: {
                if (entry.view == null) break :blk null;
                const editor = objc.msgSend0(entry.view, objc.id, "currentEditor");
                break :blk readTextViewSelection(editor);
            },
            .text_view => readTextViewSelection(entry.control_view),
            else => null,
        };
    }

    fn measureTextImpl(_: *anyopaque, role: FontRole, font_size: f32, text: []const u8) ?f32 {
        if (text.len == 0) return 0.0;
        const pool = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(pool);

        var scratch: [1024:0]u8 = undefined;
        const ns_str = nsStringFromSlice(text, &scratch);
        if (ns_str == null) return null;
        const NSDictionary = objc.objc_getClass("NSDictionary");
        if (NSDictionary == null) return null;
        const font = nsFontForRole(role, font_size);
        if (font == null) return null;
        const font_key = objc.nsString("NSFont");
        if (font_key == null) return null;
        const attrs = objc.msgSend2(NSDictionary, objc.id, "dictionaryWithObject:forKey:", font, font_key);
        if (attrs == null) return null;
        const sz = objc.msgSend1(ns_str, objc.NSSize, "sizeWithAttributes:", attrs);
        return @floatCast(@ceil(sz.width));
    }
};

pub const MacNativeWidgetBackend = if (builtin.os.tag == .macos) MacNativeWidgetBackendImpl else StubBackend;

test "MacNativeWidgetBackend mounts, updates, fires control action, and captures overlay PNG on macOS" {
    if (comptime builtin.os.tag != .macos) return;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const NSApplication = objc.objc_getClass("NSApplication");
    _ = objc.msgSend0(NSApplication, objc.id, "sharedApplication");

    const NSView = objc.objc_getClass("NSView");
    const root_view = objc.msgSend1(
        objc.msgSend0(NSView, objc.id, "alloc"),
        objc.id,
        "initWithFrame:",
        objc.NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 320, .height = 240 } },
    );
    defer _ = objc.msgSend0(root_view, void, "release");

    var activity = false;
    var nb = MacNativeWidgetBackend.init(std.testing.allocator, &activity);
    defer nb.deinit();
    nb.bindParentView(root_view);
    var iface = nb.backend();

    const full_clip = graphics.Rect.xywh(0, 0, 320, 240);
    const btn_desc = (NativeWidgetDesc{
        .wid = 1,
        .kind = .button,
        .bounds = graphics.Rect.xywh(20, 20, 120, 36),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.dark.accent,
        .fg_color = ThemePalette.dark.text_primary,
        .visual_hash = 100,
    }).withText("Increment");
    const tf_desc = (NativeWidgetDesc{
        .wid = 2,
        .kind = .text_field,
        .bounds = graphics.Rect.xywh(20, 70, 180, 30),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.dark.control_bg,
        .fg_color = ThemePalette.dark.text_primary,
        .visual_hash = 200,
    }).withText("hello").withAuxText("placeholder");

    iface.syncWidgets(&.{ btn_desc, tf_desc }, &ThemePalette.dark);
    try std.testing.expectEqual(@as(usize, 2), nb.entries.count());

    // Simulate clicking the NSButton target directly
    const btn_entry = nb.entries.getPtr(1).?;
    _ = objc.msgSend1(nb.action_target, void, "onControlAction:", btn_entry.control_view);
    try std.testing.expect(activity);

    var evs: [8]NativeWidgetEvent = undefined;
    const ev_count = iface.pollEvents(&evs);
    try std.testing.expectEqual(@as(usize, 1), ev_count);
    try std.testing.expectEqual(@as(u64, 1), evs[0].wid);
    try std.testing.expectEqual(NativeWidgetEventKind.clicked, evs[0].kind);

    var text_buf: [64]u8 = undefined;
    const read_txt = iface.readWidgetText(2, &text_buf).?;
    try std.testing.expectEqualStrings("hello", read_txt);

    // Hit-test over the button (top-left y=20..56) vs empty area (y=200)
    try std.testing.expect(nb.hitTestControl(60, 35));
    try std.testing.expect(!nb.hitTestControl(250, 200));

    // Verify overlay bitmap capture produces valid PNG bytes
    if (nb.captureOverlayPng(std.testing.allocator)) |png| {
        defer std.testing.allocator.free(png);
        try std.testing.expect(png.len > 8);
        try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
    }
}

test "MacNativeWidgetBackend preserves NSTextField and NSSearchField caret selection while typing and filtering siblings" {
    if (comptime builtin.os.tag != .macos) return;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const NSApplication = objc.objc_getClass("NSApplication");
    _ = objc.msgSend0(NSApplication, objc.id, "sharedApplication");

    const NSWindow = objc.objc_getClass("NSWindow");
    const NSNotification = objc.objc_getClass("NSNotification");
    const win_rect = objc.NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 480, .height = 360 } };
    const win = objc.msgSend4(
        objc.msgSend0(NSWindow, objc.id, "alloc"),
        objc.id,
        "initWithContentRect:styleMask:backing:defer:",
        win_rect,
        objc.NSWindowStyleMaskTitled,
        @as(usize, 2),
        false,
    );
    _ = objc.msgSend1(win, void, "setReleasedWhenClosed:", false);
    defer _ = objc.msgSend0(win, void, "close");

    const content_view = objc.msgSend0(win, objc.id, "contentView");
    var activity = false;
    var nb = MacNativeWidgetBackend.init(std.testing.allocator, &activity);
    defer nb.deinit();
    nb.bindParentView(content_view);
    var iface = nb.backend();

    const full_clip = graphics.Rect.xywh(0, 0, 480, 360);
    const panel_desc = NativeWidgetDesc{
        .wid = 10,
        .kind = .panel,
        .bounds = graphics.Rect.xywh(0, 0, 200, 360),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.bg_panel,
        .visual_hash = 10,
    };
    const search_desc = (NativeWidgetDesc{
        .wid = 11,
        .kind = .text_field,
        .flags = .{ .is_search = true },
        .bounds = graphics.Rect.xywh(14, 20, 172, 28),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.bg_canvas,
        .fg_color = ThemePalette.light.text_primary,
        .visual_hash = 11,
    }).withText("zig").withAuxText("Search titles");
    var tf_desc = (NativeWidgetDesc{
        .wid = 12,
        .kind = .text_field,
        .bounds = graphics.Rect.xywh(220, 40, 220, 28),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.bg_canvas,
        .fg_color = ThemePalette.light.text_primary,
        .visual_hash = 12,
    }).withText("Helo").withAuxText("New task title");
    const btn_desc = (NativeWidgetDesc{
        .wid = 13,
        .kind = .button,
        .bounds = graphics.Rect.xywh(220, 90, 100, 28),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.accent,
        .fg_color = ThemePalette.light.bg_card,
        .visual_hash = 13,
    }).withText("Add task");

    iface.syncWidgets(&.{ panel_desc, search_desc, tf_desc, btn_desc }, &ThemePalette.light);
    const tf_view = nb.entries.getPtr(12).?.view;
    try std.testing.expect(objc.msgSend1(win, bool, "makeFirstResponder:", tf_view));

    const tf_editor = objc.msgSend0(tf_view, objc.id, "currentEditor");
    try std.testing.expect(tf_editor != null);
    _ = objc.msgSend1(tf_editor, void, "setSelectedRange:", objc.NSRange{ .location = 3, .length = 0 });

    var evs: [8]NativeWidgetEvent = undefined;
    const focus_ev_count = iface.pollEvents(&evs);
    try std.testing.expectEqual(@as(usize, 1), focus_ev_count);
    try std.testing.expectEqual(@as(u64, 12), evs[0].wid);
    try std.testing.expectEqual(NativeWidgetEventKind.focus_gained, evs[0].kind);

    // Simulate typing 'l' at caret 3 -> "Hello" with caret at 4, then AppKit delegate notifications
    _ = objc.msgSend1(tf_editor, void, "setString:", objc.nsString("Hello"));
    _ = objc.msgSend1(tf_editor, void, "setSelectedRange:", objc.NSRange{ .location = 4, .length = 0 });
    const begin_notif = objc.msgSend2(NSNotification, objc.id, "notificationWithName:object:", objc.nsString("NSControlTextDidBeginEditingNotification"), tf_view);
    const change_notif = objc.msgSend2(NSNotification, objc.id, "notificationWithName:object:", objc.nsString("NSControlTextDidChangeNotification"), tf_view);
    _ = objc.msgSend1(nb.action_target, void, "controlTextDidBeginEditing:", begin_notif);
    _ = objc.msgSend1(nb.action_target, void, "controlTextDidChange:", change_notif);

    const typed_ev_count = iface.pollEvents(&evs);
    try std.testing.expectEqual(@as(usize, 1), typed_ev_count);
    try std.testing.expectEqual(NativeWidgetEventKind.text_changed, evs[0].kind);

    // Sync with new text hash AND mutated sibling order around the active text field
    const extra_card = NativeWidgetDesc{
        .wid = 14,
        .kind = .panel,
        .bounds = graphics.Rect.xywh(220, 140, 220, 48),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.bg_card,
        .visual_hash = 14,
    };
    tf_desc = tf_desc.withText("Hello");
    tf_desc.flags.focused = true;
    tf_desc.visual_hash = 112;
    iface.syncWidgets(&.{ panel_desc, search_desc, extra_card, tf_desc }, &ThemePalette.light);

    try std.testing.expectEqual(tf_editor, objc.msgSend0(tf_view, objc.id, "currentEditor"));
    const tf_range_after = objc.msgSend0(tf_editor, objc.NSRange, "selectedRange");
    try std.testing.expectEqual(@as(usize, 4), tf_range_after.location);
    try std.testing.expectEqual(@as(usize, 0), tf_range_after.length);

    // Programmatic clear while focused updates text and keeps selection collapsed at 0 (not highlighted)
    tf_desc = tf_desc.withText("");
    tf_desc.visual_hash = 212;
    iface.syncWidgets(&.{ panel_desc, search_desc, extra_card, tf_desc }, &ThemePalette.light);
    var read_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", iface.readWidgetText(12, &read_buf).?);
    const tf_editor_cleared = objc.msgSend0(tf_view, objc.id, "currentEditor");
    if (tf_editor_cleared != null) {
        const cleared_range = objc.msgSend0(tf_editor_cleared, objc.NSRange, "selectedRange");
        try std.testing.expectEqual(@as(usize, 0), cleared_range.location);
        try std.testing.expectEqual(@as(usize, 0), cleared_range.length);
    }

    // Verify NSSearchField preserves mid-string caret across coalesced action + delegate notifications and sibling reorder
    const search_view = nb.entries.getPtr(11).?.view;
    try std.testing.expect(objc.msgSend1(win, bool, "makeFirstResponder:", search_view));
    const search_editor = objc.msgSend0(search_view, objc.id, "currentEditor");
    try std.testing.expect(search_editor != null);
    _ = objc.msgSend1(search_editor, void, "setSelectedRange:", objc.NSRange{ .location = 2, .length = 0 });
    _ = iface.pollEvents(&evs); // drain focus switch events

    const search_change_notif = objc.msgSend2(NSNotification, objc.id, "notificationWithName:object:", objc.nsString("NSControlTextDidChangeNotification"), search_view);
    _ = objc.msgSend1(nb.action_target, void, "controlTextDidChange:", search_change_notif);
    _ = objc.msgSend1(nb.action_target, void, "onControlAction:", search_view);
    const search_ev_count = iface.pollEvents(&evs);
    try std.testing.expectEqual(@as(usize, 1), search_ev_count);
    try std.testing.expectEqual(@as(u64, 11), evs[0].wid);
    try std.testing.expectEqual(NativeWidgetEventKind.text_changed, evs[0].kind);

    var search_desc2 = search_desc;
    search_desc2.flags.focused = true;
    search_desc2.visual_hash = 111;
    iface.syncWidgets(&.{ panel_desc, extra_card, search_desc2, btn_desc, tf_desc }, &ThemePalette.light);
    try std.testing.expectEqual(search_editor, objc.msgSend0(search_view, objc.id, "currentEditor"));
    const search_range_after = objc.msgSend0(search_editor, objc.NSRange, "selectedRange");
    try std.testing.expectEqual(@as(usize, 2), search_range_after.location);
    try std.testing.expectEqual(@as(usize, 0), search_range_after.length);
}

test "MacNativeWidgetBackend mounts NSTextView, preserves multi-line caret and selection, and toggles word wrap" {
    if (comptime builtin.os.tag != .macos) return;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const NSApplication = objc.objc_getClass("NSApplication");
    _ = objc.msgSend0(NSApplication, objc.id, "sharedApplication");

    const NSWindow = objc.objc_getClass("NSWindow");
    const NSNotification = objc.objc_getClass("NSNotification");
    const win_rect = objc.NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 520, .height = 380 } };
    const win = objc.msgSend4(
        objc.msgSend0(NSWindow, objc.id, "alloc"),
        objc.id,
        "initWithContentRect:styleMask:backing:defer:",
        win_rect,
        objc.NSWindowStyleMaskTitled,
        @as(usize, 2),
        false,
    );
    _ = objc.msgSend1(win, void, "setReleasedWhenClosed:", false);
    defer _ = objc.msgSend0(win, void, "close");

    const content_view = objc.msgSend0(win, objc.id, "contentView");
    var activity = false;
    var nb = MacNativeWidgetBackend.init(std.testing.allocator, &activity);
    defer nb.deinit();
    nb.bindParentView(content_view);
    var iface = nb.backend();

    const full_clip = graphics.Rect.xywh(0, 0, 520, 380);
    const btn_desc = (NativeWidgetDesc{
        .wid = 20,
        .kind = .button,
        .bounds = graphics.Rect.xywh(20, 20, 100, 28),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.accent,
        .fg_color = ThemePalette.light.bg_card,
        .visual_hash = 20,
    }).withText("Save");
    var tv_desc = (NativeWidgetDesc{
        .wid = 21,
        .kind = .text_view,
        .font_role = .body,
        .flags = .{ .word_wrap = true },
        .bounds = graphics.Rect.xywh(20, 64, 460, 220),
        .clip_rect = full_clip,
        .corner_radius = 6.0,
        .bg_color = ThemePalette.light.bg_card,
        .fg_color = ThemePalette.light.text_primary,
        .border_color = ThemePalette.light.border_subtle,
        .accent_color = ThemePalette.light.accent,
        .visual_hash = 21,
    }).withText("Line 1\nLine 2").withAuxText("Notes...");

    iface.syncWidgets(&.{ btn_desc, tv_desc }, &ThemePalette.light);
    const tv_entry = nb.entries.getPtr(21).?;
    const sv = tv_entry.view;
    const tv = tv_entry.control_view;
    try std.testing.expect(sv != null and tv != null);

    // Hit-test scrollable vs non-scrollable control
    try std.testing.expect(nb.hitTestScrollable(120, 140));
    try std.testing.expect(!nb.hitTestScrollable(50, 34));

    // Focus NSTextView and place caret mid-document ("Line 1\nLi|ne 2" -> utf16 9)
    try std.testing.expect(objc.msgSend1(win, bool, "makeFirstResponder:", tv));
    _ = objc.msgSend1(tv, void, "setSelectedRange:", objc.NSRange{ .location = 9, .length = 0 });

    var evs: [8]NativeWidgetEvent = undefined;
    const focus_evs = iface.pollEvents(&evs);
    var saw_focus_gained = false;
    for (evs[0..focus_evs]) |ev| {
        if (ev.wid == 21 and ev.kind == .focus_gained) saw_focus_gained = true;
    }
    try std.testing.expect(saw_focus_gained);

    // Edit text and fire NSTextViewDelegate notifications with selection change + multi-byte UTF-8
    _ = objc.msgSend1(tv, void, "setString:", objc.nsString("Line 1\ncafé note"));
    _ = objc.msgSend1(tv, void, "setSelectedRange:", objc.NSRange{ .location = 7, .length = 4 });
    const change_notif = objc.msgSend2(NSNotification, objc.id, "notificationWithName:object:", objc.nsString("NSTextDidChangeNotification"), tv);
    const sel_notif = objc.msgSend2(NSNotification, objc.id, "notificationWithName:object:", objc.nsString("NSTextViewDidChangeSelectionNotification"), tv);
    _ = objc.msgSend1(nb.action_target, void, "textDidChange:", change_notif);
    _ = objc.msgSend1(nb.action_target, void, "textViewDidChangeSelection:", sel_notif);

    const edit_evs = iface.pollEvents(&evs);
    try std.testing.expectEqual(@as(usize, 2), edit_evs);

    var text_buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Line 1\ncafé note", iface.readWidgetText(21, &text_buf).?);
    const sel_bytes = iface.readWidgetSelection(21).?;
    // "Line 1\n" = 7 bytes; "café" = 5 UTF-8 bytes (4 UTF-16 units) -> anchor=7, cursor=12
    try std.testing.expectEqual(@as(u32, 7), sel_bytes.anchor);
    try std.testing.expectEqual(@as(u32, 12), sel_bytes.cursor);

    // Sync with updated text, sibling reorder, and word_wrap = false (monospace) -> preserves responder & selection
    const extra_panel = NativeWidgetDesc{
        .wid = 22,
        .kind = .panel,
        .bounds = graphics.Rect.xywh(20, 300, 460, 40),
        .clip_rect = full_clip,
        .bg_color = ThemePalette.light.bg_card,
        .visual_hash = 22,
    };
    tv_desc = tv_desc.withText("Line 1\ncafé note");
    tv_desc.font_role = .mono;
    tv_desc.flags.focused = true;
    tv_desc.flags.word_wrap = false;
    tv_desc.visual_hash = 121;
    iface.syncWidgets(&.{ extra_panel, tv_desc, btn_desc }, &ThemePalette.light);

    try std.testing.expectEqual(tv, objc.msgSend0(win, objc.id, "firstResponder"));
    const range_after = objc.msgSend0(tv, objc.NSRange, "selectedRange");
    try std.testing.expectEqual(@as(usize, 7), range_after.location);
    try std.testing.expectEqual(@as(usize, 4), range_after.length);
    try std.testing.expect(objc.msgSend0(sv, bool, "hasHorizontalScroller"));
}

test "MacNativeWidgetBackend attaches NSRulerView line numbers, highlights syntax tokens, and applies UTF-16 selection" {
    if (comptime builtin.os.tag != .macos) return;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const NSApplication = objc.objc_getClass("NSApplication");
    _ = objc.msgSend0(NSApplication, objc.id, "sharedApplication");

    const NSWindow = objc.objc_getClass("NSWindow");
    const win_rect = objc.NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 560, .height = 380 } };
    const win = objc.msgSend4(
        objc.msgSend0(NSWindow, objc.id, "alloc"),
        objc.id,
        "initWithContentRect:styleMask:backing:defer:",
        win_rect,
        objc.NSWindowStyleMaskTitled,
        @as(usize, 2),
        false,
    );
    _ = objc.msgSend1(win, void, "setReleasedWhenClosed:", false);
    defer _ = objc.msgSend0(win, void, "close");

    const content_view = objc.msgSend0(win, objc.id, "contentView");
    var activity = false;
    var nb = MacNativeWidgetBackend.init(std.testing.allocator, &activity);
    defer nb.deinit();
    nb.bindParentView(content_view);
    var iface = nb.backend();

    const code = "pub fn main() void {\n    const x: u32 = 42;\n}";
    const needle = "x: u32";
    const sel_start: u32 = @intCast(std.mem.indexOf(u8, code, needle).?);
    const sel_end: u32 = sel_start + @as(u32, needle.len);

    const tv_desc = (NativeWidgetDesc{
        .wid = 31,
        .kind = .text_view,
        .font_role = .mono,
        .syntax_lang = @backingInt(graphics.SyntaxLanguage.zig),
        .flags = .{
            .word_wrap = false,
            .show_line_numbers = true,
            .apply_selection = true,
        },
        .bounds = graphics.Rect.xywh(16, 16, 520, 320),
        .clip_rect = graphics.Rect.xywh(0, 0, 560, 380),
        .bg_color = ThemePalette.dark.bg_canvas,
        .fg_color = ThemePalette.dark.text_primary,
        .border_color = ThemePalette.dark.border_subtle,
        .accent_color = ThemePalette.dark.accent,
        .sel_start = sel_start,
        .sel_end = sel_end,
        .visual_hash = 301,
    }).withText(code);

    iface.syncWidgets(&.{tv_desc}, &ThemePalette.dark);
    const entry = nb.entries.getPtr(31).?;
    const sv = entry.view;
    const tv = entry.control_view;
    try std.testing.expect(sv != null and tv != null);

    // Line-number NSRulerView attached and visible
    try std.testing.expect(objc.msgSend0(sv, bool, "hasVerticalRuler"));
    try std.testing.expect(objc.msgSend0(sv, bool, "rulersVisible"));
    try std.testing.expect(objc.msgSend0(sv, objc.id, "verticalRulerView") != null);

    // Programmatic selection applied
    const sel_range = objc.msgSend0(tv, objc.NSRange, "selectedRange");
    try std.testing.expectEqual(@as(usize, sel_start), sel_range.location);
    try std.testing.expectEqual(@as(usize, needle.len), sel_range.length);

    // Syntax attributes applied to "pub" keyword in NSTextStorage
    const ts = objc.msgSend0(tv, objc.id, "textStorage");
    const attr_fn: *const fn (objc.id, objc.SEL, objc.id, usize, ?*objc.NSRange) callconv(.c) objc.id = @ptrCast(&objc.objc_msgSend);
    const kw_col = attr_fn(ts, objc.sel_registerName("attribute:atIndex:effectiveRange:"), objc.nsString("NSColor"), 0, null);
    try std.testing.expect(kw_col != null);
    const expected_kw = nsColorFromArgb(graphics.SyntaxPalette.forTheme(true).keyword);
    try std.testing.expect(objc.msgSend1(kw_col, bool, "isEqual:", expected_kw));

    // Toggle word_wrap = true on a long line and verify tv width <= contentView width (no horizontal scroll)
    var wrap_desc = tv_desc;
    wrap_desc.flags.word_wrap = true;
    wrap_desc.visual_hash = 302;
    wrap_desc = wrap_desc.withText("const long_line = \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\";\n");
    iface.syncWidgets(&.{wrap_desc}, &ThemePalette.dark);

    const clip_v = objc.msgSend0(sv, objc.id, "contentView");
    const clip_f = objc.msgSend0(clip_v, objc.NSRect, "frame");
    const tv_f = objc.msgSend0(tv, objc.NSRect, "frame");
    const tc = objc.msgSend0(tv, objc.id, "textContainer");
    const tc_sz = objc.msgSend0(tc, objc.NSSize, "containerSize");
    try std.testing.expect(tv_f.size.width <= clip_f.size.width + 0.5);
    try std.testing.expect(tc_sz.width < tv_f.size.width);

    // Overlay bitmap capture renders both text view and ruler cleanly without crashing
    if (nb.captureOverlayPng(std.testing.allocator)) |png| {
        defer std.testing.allocator.free(png);
        try std.testing.expect(png.len > 8);
        try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
    }
}
