//! Cross-Platform Window Chrome, Safe Area Insets, Menu Bars & Titlebar Controls (`window_chrome.zig`).
//!
//! Provides reusable primitives for desktop and touch shells:
//!   - `SafeAreaInsets`: Device notch/home-indicator safe margins when `is_touch_mode` is active.
//!   - `effectiveTitlebarHeight` & `safeAreaBottomBar`: Touch/desktop chrome sizing and bottom home-indicator bar fill.
//!   - `windowsCaptionButtons` & `windowsCaptionButtonsIfNeeded`: Custom Windows Minimize / Maximize / Close caption strip.
//!   - `titlebarIconButton`: Consistent hover/active vector icon buttons inside titlebars.
//!   - `menuBar`: Declarative top-level menu bar (`File`, `Edit`, `View`, ...) with hover-switching when open.

const std = @import("std");
const builtin = @import("builtin");
const graphics = @import("graphics");
const skia = @import("skia");
const platform = @import("platform");

const root = @import("root.zig");
const Context = root.Context;
const PlatformContext = platform.PlatformContext;
const Color = skia.Color;
const Rect = skia.Rect;

/// Width in points of a single Windows caption button (`Minimize`, `Maximize`, `Close`).
pub const WindowsCaptionButtonWidth: f32 = 46.0;
/// Total horizontal space reserved for all 3 Windows caption buttons (`46 * 3`).
pub const WindowsCaptionTotalWidth: f32 = WindowsCaptionButtonWidth * 3.0;

/// Device safe area insets (e.g. notch and home indicator) extracted from `PlatformContext`.
pub const SafeAreaInsets = struct {
    top: f32 = 0.0,
    left: f32 = 0.0,
    right: f32 = 0.0,
    bottom: f32 = 0.0,

    /// Returns clamped safe area insets when `ctx.is_touch_mode` is true, or all zeros otherwise.
    pub fn fromContext(ctx_opt: ?*const PlatformContext) SafeAreaInsets {
        const ctx = ctx_opt orelse return .{};
        if (!ctx.is_touch_mode) return .{};
        return .{
            .top = @max(0.0, ctx.safe_area_top),
            .left = @max(0.0, ctx.safe_area_left),
            .right = @max(0.0, ctx.safe_area_right),
            .bottom = @max(0.0, ctx.safe_area_bottom),
        };
    }
};

/// Computes the total window titlebar height accounting for touch mode (`touch_h` vs `desktop_h`)
/// and positive top safe area insets (`ctx.safe_area_top`).
pub fn effectiveTitlebarHeight(ctx_opt: ?*const PlatformContext, desktop_h: f32, touch_h: f32) f32 {
    const is_touch = if (ctx_opt) |c| c.is_touch_mode else false;
    const top_safe = if (ctx_opt) |c| @max(0.0, c.safe_area_top) else 0.0;
    return (if (is_touch) touch_h else desktop_h) + top_safe;
}

/// Consumes and fills the bottom safe area inset strip (e.g. iOS/Android home indicator clearance)
/// using `bg_color` when `safe_bottom > 0`.
pub fn safeAreaBottomBar(uic: *Context, safe_bottom: f32, bg_color: u32) void {
    if (safe_bottom <= 0.0) return;
    const bot_r = uic.nextRect(0.0, safe_bottom);
    if (uic.shouldPaint(bot_r)) {
        uic.paint.setStyle(.fill);
        uic.paint.setColor(bg_color);
        uic.canvas.drawRect(bot_r, uic.paint);
    }
}

/// Renders Windows Minimize, Maximize/Restore, and Close caption buttons flush to the top-right of `bar_rect`,
/// dispatching `ActionMinimizeWindow`, `ActionMaximizeWindow`, and `ActionCloseWindow` on click.
pub fn windowsCaptionButtons(uic: *Context, bar_rect: skia.c.sk_rect_t, button_h: f32) void {
    const cap_w: f32 = WindowsCaptionButtonWidth;
    const cap_h: f32 = @max(1.0, button_h);
    const cap_actions = [_]u32{
        PlatformContext.ActionMinimizeWindow,
        PlatformContext.ActionMaximizeWindow,
        PlatformContext.ActionCloseWindow,
    };
    const cap_ids = [_][]const u8{ "win_cap_min", "win_cap_max", "win_cap_close" };

    for (cap_actions, 0..) |act, idx| {
        const cx = bar_rect.right - @as(f32, @floatFromInt(3 - idx)) * cap_w;
        const cr = Rect.xywh(cx, bar_rect.top, cap_w, cap_h);
        const wid = root.id(cap_ids[idx]);
        const clicked = uic.trackInteraction(wid, cr, bar_rect);
        const hovered = uic.isHovered(cr);
        if (uic.pass == .input) {
            if (clicked) {
                if (uic.platform_ctx) |pctx| {
                    pctx.triggerWindowAction(act, 0, 0);
                }
            }
        } else if (uic.shouldPaint(cr)) {
            if (hovered) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(if (act == PlatformContext.ActionCloseWindow)
                    Color.rgb(232, 17, 35)
                else
                    Color.argb(28, 255, 255, 255));
                uic.canvas.drawRect(cr, uic.paint);
            }
            const icon_col = if (hovered) Color.white else Color.rgb(190, 198, 210);
            const mid_x = cr.left + cap_w * 0.5;
            const mid_y = cr.top + cap_h * 0.5;
            uic.paint.setColor(icon_col);
            if (act == PlatformContext.ActionMinimizeWindow) {
                uic.paint.setStyle(.fill);
                uic.canvas.drawRect(Rect.xywh(mid_x - 5.0, mid_y, 10.0, 1.2), uic.paint);
            } else if (act == PlatformContext.ActionMaximizeWindow) {
                uic.paint.setStyle(.stroke);
                uic.paint.setStrokeWidth(1.2);
                uic.canvas.drawRect(Rect.xywh(mid_x - 4.5, mid_y - 4.5, 9.0, 9.0), uic.paint);
            } else {
                uic.paint.setStyle(.stroke);
                uic.paint.setStrokeWidth(1.3);
                uic.canvas.drawLine(mid_x - 4.5, mid_y - 4.5, mid_x + 4.5, mid_y + 4.5, uic.paint);
                uic.canvas.drawLine(mid_x + 4.5, mid_y - 4.5, mid_x - 4.5, mid_y + 4.5, uic.paint);
            }
        }
    }
}

/// Renders Windows caption buttons when running on Windows outside fullscreen, returning
/// `WindowsCaptionTotalWidth` if rendered or `0.0` otherwise.
pub fn windowsCaptionButtonsIfNeeded(uic: *Context, bar_rect: skia.c.sk_rect_t, button_h: f32) f32 {
    const is_fs = if (uic.platform_ctx) |pctx| pctx.is_fullscreen else false;
    if (builtin.os.tag == .windows and !is_fs) {
        windowsCaptionButtons(uic, bar_rect, button_h);
        return WindowsCaptionTotalWidth;
    }
    return 0.0;
}

/// Renders a compact titlebar icon toggle/action button inside exact rect `r`.
pub fn titlebarIconButton(
    uic: *Context,
    wid_label: []const u8,
    icon: root.Icon,
    r: skia.c.sk_rect_t,
    damage_r: skia.c.sk_rect_t,
    active: bool,
) bool {
    const wid = root.id(wid_label);
    const native_surface = uic.useNativeForSurface(r);
    const hovered = uic.isHovered(r);
    const clicked = uic.pollClickControl(wid, r, native_surface);
    const vhash = root.hashValueFields(.{ icon, active, hovered, uic.theme.control_hover, uic.theme.text_primary, uic.theme.text_muted });
    if (uic.pass == .input) {
        if (hovered) uic.setCursor(.pointing_hand);
        if (clicked and uic.reconciler != null) {
            uic.notifyStateChanged();
            uic.markDirty(damage_r);
        }
        uic.recordReconcilerWidget(wid, r, vhash);
        if (native_surface) {
            const bg_col = if (hovered)
                uic.theme.control_hover
            else if (active)
                Color.argb(65, 100, 116, 139)
            else
                Color.transparent;
            const icon_col = if (active or hovered) uic.theme.text_primary else uic.theme.text_muted;
            uic.emitNativeWidget(.{
                .wid = wid,
                .kind = .button,
                .variant = @backingInt(graphics.NativeButtonVariant.toolbar),
                .font_role = .body,
                .font_size = 13.0,
                .flags = .{
                    .selected = active,
                    .borderless = true,
                    .in_overlay = uic.in_overlay,
                },
                .icon_id = @backingInt(icon) + 1,
                .bounds = r,
                .clip_rect = uic.activeClipRect(),
                .corner_radius = 5.0,
                .bg_color = bg_col,
                .fg_color = icon_col,
                .z_order = if (uic.in_overlay) 1 else 0,
                .visual_hash = vhash,
            });
        }
    }
    if (!native_surface and uic.shouldPaint(r)) {
        if (active or hovered) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (hovered) uic.theme.control_hover else Color.argb(140, 55, 57, 60));
            uic.canvas.drawRoundRect(r, 4.0, 4.0, uic.paint);
        }
        const icon_col = if (active or hovered) uic.theme.text_primary else uic.theme.text_muted;
        const ir = Rect.xywh((r.left + r.right) * 0.5 - 7.0, (r.top + r.bottom) * 0.5 - 7.0, 14.0, 14.0);
        uic.drawIcon(icon, ir, icon_col);
    }
    return clicked;
}

/// Menu bar entry paired with a typed menu `Target` identifier.
pub fn MenuBarItem(comptime Target: type) type {
    return struct {
        label: []const u8,
        target: Target,
        width: f32 = 0.0,
    };
}

/// Interaction action emitted by `menuBar`.
pub fn MenuBarAction(comptime Target: type) type {
    return union(enum) {
        none,
        open: struct {
            target: Target,
            x: f32,
            y: f32,
        },
        close,
    };
}

/// Renders an integrated top-level menu bar (e.g. `File`, `Edit`, `View`) inside the titlebar,
/// supporting click toggling and seamless hover-switching while a menu is already open.
pub fn menuBar(
    uic: *Context,
    comptime Target: type,
    items: []const MenuBarItem(Target),
    active_open_target: ?Target,
    start_x: f32,
    inner_top: f32,
    inner_h: f32,
    bar_rect: skia.c.sk_rect_t,
    out_end_x: ?*f32,
) MenuBarAction(Target) {
    const is_touch = uic.isTouchMode();
    const menu_h: f32 = if (is_touch) 28.0 else 24.0;
    const menu_y = inner_top + (inner_h - menu_h) * 0.5;
    const any_open = (active_open_target != null);

    var mx: f32 = start_x;
    var result: MenuBarAction(Target) = .none;

    for (items) |m| {
        const w = if (m.width > 0.0)
            m.width
        else
            @max(if (is_touch) @as(f32, 44.0) else @as(f32, 38.0), uic.measureTextCached(uic.font_body, m.label) + 20.0);
        const mr = Rect.xywh(mx, menu_y, w, menu_h);
        const wid = root.id(m.label);
        _ = uic.trackInteraction(wid, mr, bar_rect);
        const hovered = uic.isHovered(mr);
        const is_open = if (active_open_target) |open_t| open_t == m.target else false;

        if (uic.pass == .input) {
            if (hovered) uic.setCursor(.pointing_hand);
            if (hovered and uic.mouse_pressed) {
                result = if (is_open)
                    .close
                else
                    .{ .open = .{ .target = m.target, .x = mr.left, .y = bar_rect.bottom } };
            } else if (hovered and any_open and !is_open) {
                result = .{ .open = .{ .target = m.target, .x = mr.left, .y = bar_rect.bottom } };
            }
            if (result != .none and uic.reconciler != null) {
                uic.notifyStateChanged();
                uic.markDirty(bar_rect);
            }
            uic.recordReconcilerWidget(wid, mr, root.hashValueFields(.{ m.label, is_open, hovered, is_touch }));
        } else if (uic.shouldPaint(mr)) {
            if (hovered or is_open) {
                uic.paint.setStyle(.fill);
                uic.paint.setColor(if (is_open) uic.theme.control_bg else Color.rgb(30, 36, 48));
                uic.canvas.drawRoundRect(mr, 4.0, 4.0, uic.paint);
            }
            uic.paint.setStyle(.fill);
            uic.paint.setColor(if (hovered or is_open) Color.white else Color.rgb(190, 198, 210));
            const tw = uic.measureTextCached(uic.font_body, m.label);
            uic.drawTextCached(uic.font_body, m.label, mr.left + (w - tw) * 0.5, mr.top + menu_h * 0.68);
        }

        mx += w + 2.0;
    }

    if (out_end_x) |end_ptr| {
        end_ptr.* = mx;
    }
    return result;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "window_chrome: SafeAreaInsets, effectiveTitlebarHeight, safeAreaBottomBar, and caption actions" {
    const surface = try skia.Surface.initRasterN32Premul(800, 120);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try skia.Font.init(null, 13.0);
    defer font.deinit();

    // 1. SafeAreaInsets & effectiveTitlebarHeight (desktop vs touch)
    const desktop_pctx = PlatformContext{
        .width = 800,
        .height = 120,
        .is_touch_mode = false,
        .safe_area_top = 0.0,
        .safe_area_bottom = 24.0,
    };
    const d_insets = SafeAreaInsets.fromContext(&desktop_pctx);
    try std.testing.expectEqual(@as(f32, 0.0), d_insets.bottom);
    try std.testing.expectEqual(@as(f32, 36.0), effectiveTitlebarHeight(&desktop_pctx, 36.0, 44.0));

    const Stub = struct {
        var last_action: u32 = 0;
        fn onWinAction(action: u32, _: f32, _: f32) callconv(.c) void {
            last_action = action;
        }
    };
    Stub.last_action = 0;

    var touch_pctx = PlatformContext{
        .width = 800,
        .height = 120,
        .is_touch_mode = true,
        .safe_area_top = 24.0,
        .safe_area_left = -4.0,
        .safe_area_right = 8.0,
        .safe_area_bottom = 20.0,
        .host_window_action = Stub.onWinAction,
    };
    const t_insets = SafeAreaInsets.fromContext(&touch_pctx);
    try std.testing.expectEqual(@as(f32, 24.0), t_insets.top);
    try std.testing.expectEqual(@as(f32, 0.0), t_insets.left);
    try std.testing.expectEqual(@as(f32, 8.0), t_insets.right);
    try std.testing.expectEqual(@as(f32, 20.0), t_insets.bottom);
    try std.testing.expectEqual(@as(f32, 68.0), effectiveTitlebarHeight(&touch_pctx, 36.0, 44.0));

    // 2. Two-phase layout determinism for safeAreaBottomBar, windowsCaptionButtons, titlebarIconButton, and menuBar
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
        .platform_ctx = &touch_pctx,
    };
    defer uic.deinit();

    const MenuTarget = enum { file, edit };
    const menu_items = [_]MenuBarItem(MenuTarget){
        .{ .label = "File", .target = .file, .width = 40.0 },
        .{ .label = "Edit", .target = .edit, .width = 40.0 },
    };

    const win_rect = Rect.xywh(0, 0, 800, 120);
    const bar_rect = Rect.xywh(0, 0, 800, 36);

    // Click Close caption button (rightmost 46pt of 800pt width -> x in [754, 800]): press then release
    const click_x: f32 = 780.0;
    const click_y: f32 = 18.0;

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_rect, click_x, click_y, true, true, false);
    var end_x: f32 = 0.0;
    const ma = menuBar(&uic, MenuTarget, &menu_items, null, 8.0, 0.0, 36.0, bar_rect, &end_x);
    try std.testing.expectEqual(MenuBarAction(MenuTarget).none, ma);
    try std.testing.expect(end_x > 80.0);
    windowsCaptionButtons(&uic, bar_rect, 35.0);
    _ = titlebarIconButton(&uic, "tb_test_icon", .refresh, Rect.xywh(120, 6, 24, 24), bar_rect, false);
    safeAreaBottomBar(&uic, 20.0, uic.theme.bg_panel);
    uic.endPass();

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_rect, click_x, click_y, false, false, true);
    _ = menuBar(&uic, MenuTarget, &menu_items, null, 8.0, 0.0, 36.0, bar_rect, null);
    windowsCaptionButtons(&uic, bar_rect, 35.0);
    _ = titlebarIconButton(&uic, "tb_test_icon", .refresh, Rect.xywh(120, 6, 24, 24), bar_rect, false);
    safeAreaBottomBar(&uic, 20.0, uic.theme.bg_panel);
    uic.endPass();
    try std.testing.expectEqual(PlatformContext.ActionCloseWindow, Stub.last_action);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_rect, click_x, click_y, true, false, false);
    _ = menuBar(&uic, MenuTarget, &menu_items, .file, 8.0, 0.0, 36.0, bar_rect, null);
    windowsCaptionButtons(&uic, bar_rect, 35.0);
    _ = titlebarIconButton(&uic, "tb_test_icon", .refresh, Rect.xywh(120, 6, 24, 24), bar_rect, true);
    safeAreaBottomBar(&uic, 20.0, uic.theme.bg_panel);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 3. menuBar hover-switch while open + click-to-open
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_rect, 20.0, 18.0, true, true, false);
    const click_open = menuBar(&uic, MenuTarget, &menu_items, null, 8.0, 0.0, 36.0, bar_rect, null);
    uic.endPass();
    try std.testing.expect(click_open == .open);
    try std.testing.expectEqual(MenuTarget.file, click_open.open.target);

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_rect, 62.0, 18.0, false, false, false);
    const hover_switch = menuBar(&uic, MenuTarget, &menu_items, .file, 8.0, 0.0, 36.0, bar_rect, null);
    uic.endPass();
    try std.testing.expect(hover_switch == .open);
    try std.testing.expectEqual(MenuTarget.edit, hover_switch.open.target);
}
