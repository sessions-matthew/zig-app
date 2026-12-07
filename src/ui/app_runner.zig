//! Ergonomic typography setup (`FontSet`) and 2-phase hardware scissor frame runner (`runTwoPhaseFrame`).
//! Eliminates repetitive font initialization and `Pass.input` / `Pass.paint` boilerplate across plugins.

const std = @import("std");
const graphics = @import("graphics");
const skia = @import("skia");
const platform = @import("platform");
const root = @import("root.zig");
const PlatformContext = platform.PlatformContext;
const Context = root.Context;

pub const FontSizes = graphics.FontSizes;

/// Manages standard Sans, Bold, Italic, Bold-Italic, and Monospace typefaces + pre-configured
/// subpixel anti-aliased `skia.Font`s and a shared anti-aliased `skia.Paint`.
pub const FontSet = struct {
    sizes: FontSizes = .{},
    paint: skia.Paint,
    typeface_sans: ?skia.Typeface = null,
    typeface_bold: ?skia.Typeface = null,
    typeface_italic: ?skia.Typeface = null,
    typeface_bold_italic: ?skia.Typeface = null,
    typeface_mono: ?skia.Typeface = null,
    h1: skia.Font,
    h2: skia.Font,
    h3: skia.Font,
    title: skia.Font,
    body: skia.Font,
    body_bold: skia.Font,
    body_italic: skia.Font,
    body_bold_italic: skia.Font,
    mono: skia.Font,
    code: skia.Font,

    fn matchFirstFamily(font_mgr: skia.FontMgr, families: []const [:0]const u8, weight: i32) ?skia.Typeface {
        return matchFirstFamilySlant(font_mgr, families, weight, .upright);
    }

    fn matchFirstFamilySlant(font_mgr: skia.FontMgr, families: []const [:0]const u8, weight: i32, slant: skia.FontSlant) ?skia.Typeface {
        for (families) |fam| {
            if (font_mgr.matchFamilyStyle(fam, weight, 5, slant) catch null) |tf| {
                return tf;
            }
        }
        return null;
    }

    fn matchFirstFile(font_mgr: skia.FontMgr, paths: []const [:0]const u8) ?skia.Typeface {
        for (paths) |p| {
            if (font_mgr.createFromFile(p)) |tf| {
                return tf;
            }
        }
        return null;
    }

    pub fn init(ctx: *const PlatformContext, sizes: FontSizes) FontSet {
        var tf_sans: ?skia.Typeface = null;
        var tf_bold: ?skia.Typeface = null;
        var tf_italic: ?skia.Typeface = null;
        var tf_bold_italic: ?skia.Typeface = null;
        var tf_mono: ?skia.Typeface = null;

        const os_tag = @import("builtin").os.tag;
        const sans_families = if (comptime os_tag == .windows)
            &[_][:0]const u8{ "Segoe UI", "Arial", "Helvetica Neue" }
        else if (comptime os_tag == .linux)
            &[_][:0]const u8{ "Roboto", "Ubuntu", "Noto Sans", "DejaVu Sans", "Liberation Sans", "Cantarell", "Arial", "sans-serif" }
        else
            &[_][:0]const u8{ "Helvetica Neue", "Segoe UI", "Arial" };
        const mono_families = if (comptime os_tag == .windows)
            &[_][:0]const u8{ "Cascadia Mono", "Consolas", "Courier New", "Menlo" }
        else if (comptime os_tag == .linux)
            &[_][:0]const u8{ "Droid Sans Mono", "JetBrains Mono", "Ubuntu Mono", "DejaVu Sans Mono", "Liberation Mono", "Noto Sans Mono", "monospace" }
        else
            &[_][:0]const u8{ "Menlo", "SF Mono", "Monaco", "Consolas" };

        const linux_sans_files = [_][:0]const u8{
            "/system/fonts/Roboto-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/noto/NotoSans-Regular.ttf",
        };
        const linux_bold_files = [_][:0]const u8{
            "/system/fonts/Roboto-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
            "/usr/share/fonts/noto/NotoSans-Bold.ttf",
        };
        const linux_italic_files = [_][:0]const u8{
            "/system/fonts/Roboto-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Oblique.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Italic.ttf",
            "/usr/share/fonts/noto/NotoSans-Italic.ttf",
        };
        const linux_bold_italic_files = [_][:0]const u8{
            "/system/fonts/Roboto-BoldItalic.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-BoldOblique.ttf",
            "/usr/share/fonts/liberation/LiberationSans-BoldItalic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-BoldOblique.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-BoldItalic.ttf",
            "/usr/share/fonts/noto/NotoSans-BoldItalic.ttf",
        };
        const linux_mono_files = [_][:0]const u8{
            "/system/fonts/DroidSansMono.ttf",
            "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
            "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
        };

        if (ctx.font_mgr) |font_mgr_ptr| {
            const font_mgr = skia.FontMgr{ .ptr = font_mgr_ptr };
            tf_sans = matchFirstFamily(font_mgr, sans_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_sans_files) else null;
            tf_bold = matchFirstFamily(font_mgr, sans_families, 700) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_bold_files) else null;
            tf_italic = matchFirstFamilySlant(font_mgr, sans_families, 400, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_italic_files) else null;
            tf_bold_italic = matchFirstFamilySlant(font_mgr, sans_families, 700, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_bold_italic_files) else null;
            tf_mono = matchFirstFamily(font_mgr, mono_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(font_mgr, &linux_mono_files) else null;
        } else if (skia.FontMgr.initDefault() catch null) |owned_mgr| {
            defer owned_mgr.deinit();
            tf_sans = matchFirstFamily(owned_mgr, sans_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_sans_files) else null;
            tf_bold = matchFirstFamily(owned_mgr, sans_families, 700) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_bold_files) else null;
            tf_italic = matchFirstFamilySlant(owned_mgr, sans_families, 400, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_italic_files) else null;
            tf_bold_italic = matchFirstFamilySlant(owned_mgr, sans_families, 700, .italic) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_bold_italic_files) else null;
            tf_mono = matchFirstFamily(owned_mgr, mono_families, 400) orelse
                if (comptime os_tag == .linux) matchFirstFile(owned_mgr, &linux_mono_files) else null;
        }

        const paint = skia.Paint.init() catch unreachable;
        paint.setAntiAlias(true);

        const eff_bold_tf = tf_bold orelse tf_sans;
        const eff_italic_tf = tf_italic orelse tf_sans;
        const italic_skew: f32 = if (tf_italic != null) 0.0 else -0.20;
        const eff_bold_italic_tf = tf_bold_italic orelse eff_bold_tf;
        const bold_italic_skew: f32 = if (tf_bold_italic != null) 0.0 else -0.20;

        return .{
            .sizes = sizes,
            .paint = paint,
            .typeface_sans = tf_sans,
            .typeface_bold = tf_bold,
            .typeface_italic = tf_italic,
            .typeface_bold_italic = tf_bold_italic,
            .typeface_mono = tf_mono,
            .h1 = makeFont(eff_bold_tf, sizes.h1),
            .h2 = makeFont(eff_bold_tf, sizes.h2),
            .h3 = makeFont(eff_bold_tf, sizes.h3),
            .title = makeFont(eff_bold_tf, sizes.title),
            .body = makeFont(tf_sans, sizes.body),
            .body_bold = makeFont(eff_bold_tf, sizes.body),
            .body_italic = makeFontSkew(eff_italic_tf, sizes.body, italic_skew),
            .body_bold_italic = makeFontSkew(eff_bold_italic_tf, sizes.body, bold_italic_skew),
            .mono = makeFont(tf_mono orelse tf_sans, sizes.mono),
            .code = makeFont(tf_mono orelse tf_sans, sizes.code),
        };
    }

    pub fn initContext(self: *const FontSet, arena: std.mem.Allocator, ctx: *PlatformContext) Context {
        return .{
            .arena = arena,
            .canvas = undefined,
            .paint = self.paint,
            .font_title = self.title,
            .font_body = self.body,
            .font_mono = self.mono,
            .font_h1 = self.h1,
            .font_h2 = self.h2,
            .font_h3 = self.h3,
            .font_body_bold = self.body_bold,
            .font_body_italic = self.body_italic,
            .font_body_bold_italic = self.body_bold_italic,
            .platform_ctx = ctx,
            .backend_mode = ctx.backend_mode,
            .font_sizes = self.sizes,
            .has_canvas = (ctx.canvas != null),
            .has_skia_fonts = true,
        };
    }

    pub fn deinit(self: *FontSet) void {
        self.paint.deinit();
        self.h1.deinit();
        self.h2.deinit();
        self.h3.deinit();
        self.title.deinit();
        self.body.deinit();
        self.body_bold.deinit();
        self.body_italic.deinit();
        self.body_bold_italic.deinit();
        self.mono.deinit();
        self.code.deinit();
        if (self.typeface_sans) |tf| tf.deinit();
        if (self.typeface_bold) |tf| tf.deinit();
        if (self.typeface_italic) |tf| tf.deinit();
        if (self.typeface_bold_italic) |tf| tf.deinit();
        if (self.typeface_mono) |tf| tf.deinit();
    }

    fn makeFont(tf: ?skia.Typeface, size: f32) skia.Font {
        return makeFontSkew(tf, size, 0.0);
    }

    fn makeFontSkew(tf: ?skia.Typeface, size: f32, skew_x: f32) skia.Font {
        const f = skia.Font.initWithSkew(tf, size, skew_x) catch unreachable;
        f.setEdging(.antialias);
        f.setSubpixel(true);
        return f;
    }
};

/// Bundles standard per-frame arena, font set, and `ui.Context` initialization for standalone apps.
pub const AppCore = struct {
    frame_arena: std.heap.ArenaAllocator,
    fonts: FontSet,
    ui_ctx: Context,

    pub fn init(allocator: std.mem.Allocator, ctx: *PlatformContext, sizes: FontSizes) AppCore {
        var frame_arena = std.heap.ArenaAllocator.init(allocator);
        const fonts = FontSet.init(ctx, sizes);
        const ui_ctx = fonts.initContext(frame_arena.allocator(), ctx);
        return .{
            .frame_arena = frame_arena,
            .fonts = fonts,
            .ui_ctx = ui_ctx,
        };
    }

    pub fn deinit(self: *AppCore) void {
        self.ui_ctx.deinit();
        self.fonts.deinit();
        self.frame_arena.deinit();
    }
};

/// Executes the standard 2-phase (`Pass.input` -> damage-rect calculation -> `Pass.paint` hardware scissor)
/// frame pipeline for a plugin's `app_tick`.
pub fn runTwoPhaseFrame(
    uic: *Context,
    ctx: *PlatformContext,
    frame_arena: *std.heap.ArenaAllocator,
    show_dirty_overlay: bool,
    state: anytype,
    comptime buildFn: anytype,
) bool {
    const has_canvas = (ctx.canvas != null);
    if (!has_canvas and uic.backend_mode != .native and uic.custom_painter == null and ctx.host_sync_native_widgets == null) {
        return false;
    }
    const canvas = skia.Canvas{ .ptr = ctx.canvas orelse @ptrFromInt(16) };

    _ = frame_arena.reset(.retain_capacity);
    ctx.needs_continuous_redraw = false;

    uic.platform_ctx = ctx;
    uic.has_canvas = has_canvas;
    const win_rect = skia.Rect.xywh(0, 0, ctx.width, ctx.height);

    // Pass 1: CPU-only layout, input & damage-rect calculation
    ctx.resetFrameSubphaseStats();
    ctx.beginWatchdogPhase(.pass_input);
    defer if (ctx.watchdog_phase != 0) {
        _ = ctx.endWatchdogPhase();
    };
    const t_input_start = platform.objc.getMonotonicNs();
    const paused_ns_start = ctx.watchdog_paused_ns;
    uic.beginPass(
        .input,
        frame_arena.allocator(),
        canvas,
        win_rect,
        ctx.mouse_x,
        ctx.mouse_y,
        ctx.mouse_down,
        ctx.mouse_pressed,
        ctx.mouse_released,
    );
    callBuildFn(buildFn, state, ctx);
    uic.endPass();

    if (!has_canvas and uic.custom_painter == null and (uic.dirty_rect != null or ctx.force_full_redraw)) {
        // Settle once in Pass.input so upstream labels reflect native/input mutations on the same frame
        // without losing Pass #1's damage or interaction history.
        const saved_dirty_rect = uic.dirty_rect;
        const saved_damage_list = uic.damage_list;
        const saved_animating = uic.animating_this_frame;
        const saved_prev_hot_id = uic.prev_hot_id;
        const saved_prev_active_id = uic.prev_active_id;

        uic.beginPass(.input, frame_arena.allocator(), canvas, win_rect, ctx.mouse_x, ctx.mouse_y, ctx.mouse_down, false, false);
        uic.key_events = &.{};
        uic.text_input = "";
        uic.scroll_dx = 0;
        uic.scroll_dy = 0;
        uic.magnify_delta = 0;
        uic.mouse_pressed = false;
        uic.mouse_released = false;
        uic.right_mouse_pressed = false;
        uic.right_mouse_released = false;
        uic.prev_hot_id = saved_prev_hot_id;
        uic.prev_active_id = saved_prev_active_id;
        if (saved_damage_list.len > 0) {
            for (saved_damage_list.rects[0..saved_damage_list.len]) |sd| {
                uic.damage_list.add(sd);
                uic.dirty_rect = if (uic.dirty_rect) |d| skia.Rect.unionRect(d, sd) else sd;
            }
        } else if (saved_dirty_rect) |sd| {
            uic.damage_list.add(sd);
            uic.dirty_rect = if (uic.dirty_rect) |d| skia.Rect.unionRect(d, sd) else sd;
        }
        callBuildFn(buildFn, state, ctx);
        uic.endPass();

        if (saved_animating) {
            uic.animating_this_frame = true;
        }
    }

    if (uic.animating_this_frame) ctx.needs_continuous_redraw = true;
    const t_input_end = platform.objc.getMonotonicNs();
    const paused_delta = ctx.watchdog_paused_ns -% paused_ns_start;
    const net_input_ns = (t_input_end -| t_input_start) -| paused_delta;
    ctx.phase_input_us = @intCast(net_input_ns / 1000);
    _ = ctx.endWatchdogPhase();

    if (ctx.force_full_redraw) {
        uic.dirty_rect = win_rect;
        uic.damage_list.clear();
        uic.damage_list.add(win_rect);
        ctx.force_full_redraw = false;
    }

    const raw_dmg = uic.dirty_rect orelse {
        return uic.syncNativeWidgetsToHost();
    };
    const dmg = skia.c.sk_rect_t{
        .left = @max(0.0, raw_dmg.left),
        .top = @max(0.0, raw_dmg.top),
        .right = @min(ctx.width, raw_dmg.right),
        .bottom = @min(ctx.height, raw_dmg.bottom),
    };
    const total_area = @max(1.0, skia.Rect.area(win_rect));
    const dirty_pct = (@min(total_area, uic.dirtyArea()) / total_area) * 100.0;
    ctx.show_dirty_overlay = show_dirty_overlay and (dirty_pct < 99.0);
    ctx.last_dirty_rect = dmg;

    if (!has_canvas and uic.custom_painter == null) {
        _ = uic.syncNativeWidgetsToHost();
        return true;
    }

    // Pass 2: Hardware scissor-clipped paint pass (or custom Painter pass)
    ctx.beginWatchdogPhase(.pass_paint);
    const t_paint_start = platform.objc.getMonotonicNs();
    if (has_canvas) {
        _ = canvas.save();
        uic.clipCanvasToDamage(dmg);
        canvas.clear(uic.theme.bg_canvas);
    } else if (uic.custom_painter) |cp| {
        _ = cp.save();
        cp.clipRect(dmg);
        cp.clear(uic.theme.bg_canvas);
    }
    defer {
        if (has_canvas) {
            canvas.restore();
        } else if (uic.custom_painter) |cp| {
            cp.restore();
        }
    }

    uic.clip_damage = dmg;
    uic.beginPass(
        .paint,
        frame_arena.allocator(),
        canvas,
        win_rect,
        ctx.mouse_x,
        ctx.mouse_y,
        ctx.mouse_down,
        ctx.mouse_pressed,
        ctx.mouse_released,
    );
    callBuildFn(buildFn, state, ctx);
    uic.endPass();
    _ = uic.syncNativeWidgetsToHost();
    const t_paint_end = platform.objc.getMonotonicNs();
    ctx.phase_paint_us = @intCast((t_paint_end - t_paint_start) / 1000);
    _ = ctx.endWatchdogPhase();

    const tc_stats = uic.getTextCacheStats();
    ctx.text_cache_lookups = tc_stats.lookups;
    ctx.text_cache_hits = tc_stats.hits;
    ctx.text_cache_misses = tc_stats.misses;
    ctx.text_cache_evictions = tc_stats.evictions;

    return true;
}

/// Renders any `ui.Context` view (even `.native` or `.hybrid` apps) directly to an offscreen
/// PNG byte slice using a raster `skia.Surface` fallback without requiring a live GUI window.
pub fn renderToPng(
    allocator: std.mem.Allocator,
    width: i32,
    height: i32,
    dpi_scale: f32,
    uic: *Context,
    ctx: *PlatformContext,
    frame_arena: *std.heap.ArenaAllocator,
    state: anytype,
    comptime buildFn: anytype,
) ![]u8 {
    const scale = if (dpi_scale > 0) dpi_scale else 1.0;
    const phys_w: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(@max(1, width))) * scale))));
    const phys_h: i32 = @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(@max(1, height))) * scale))));
    const surface = try skia.Surface.initRasterN32Premul(phys_w, phys_h);
    defer surface.deinit();

    const prev_canvas = ctx.canvas;
    const prev_w = ctx.width;
    const prev_h = ctx.height;
    const prev_scale = ctx.dpi_scale;
    const prev_force = ctx.force_full_redraw;

    const prev_has_canvas = uic.has_canvas;
    const prev_has_fonts = uic.has_skia_fonts;
    const prev_fallback = uic.force_painter_fallback;
    const prev_custom_painter = uic.custom_painter;
    const prev_paint = uic.paint;
    const prev_title = uic.font_title;
    const prev_body = uic.font_body;
    const prev_mono = uic.font_mono;
    const prev_h1 = uic.font_h1;
    const prev_h2 = uic.font_h2;
    const prev_h3 = uic.font_h3;
    const prev_bold = uic.font_body_bold;
    const prev_italic = uic.font_body_italic;
    const prev_bold_italic = uic.font_body_bold_italic;

    var temp_fonts: ?FontSet = null;
    defer {
        if (temp_fonts) |*tf| tf.deinit();
        ctx.canvas = prev_canvas;
        ctx.width = prev_w;
        ctx.height = prev_h;
        ctx.dpi_scale = prev_scale;
        ctx.force_full_redraw = prev_force;
        uic.has_canvas = prev_has_canvas;
        uic.has_skia_fonts = prev_has_fonts;
        uic.force_painter_fallback = prev_fallback;
        uic.custom_painter = prev_custom_painter;
        uic.paint = prev_paint;
        uic.font_title = prev_title;
        uic.font_body = prev_body;
        uic.font_mono = prev_mono;
        uic.font_h1 = prev_h1;
        uic.font_h2 = prev_h2;
        uic.font_h3 = prev_h3;
        uic.font_body_bold = prev_bold;
        uic.font_body_italic = prev_italic;
        uic.font_body_bold_italic = prev_bold_italic;
    }

    if (!uic.has_skia_fonts) {
        const fs = FontSet.init(ctx, uic.font_sizes);
        temp_fonts = fs;
        uic.paint = fs.paint;
        uic.font_title = fs.title;
        uic.font_body = fs.body;
        uic.font_mono = fs.mono;
        uic.font_h1 = fs.h1;
        uic.font_h2 = fs.h2;
        uic.font_h3 = fs.h3;
        uic.font_body_bold = fs.body_bold;
        uic.font_body_italic = fs.body_italic;
        uic.font_body_bold_italic = fs.body_bold_italic;
        uic.has_skia_fonts = true;
    }

    const r_canvas = surface.canvas();
    _ = r_canvas.save();
    r_canvas.scale(scale, scale);

    ctx.width = @floatFromInt(@max(1, width));
    ctx.height = @floatFromInt(@max(1, height));
    ctx.dpi_scale = scale;
    ctx.canvas = r_canvas.ptr;
    ctx.force_full_redraw = true;
    uic.force_painter_fallback = true;
    uic.custom_painter = null;

    _ = runTwoPhaseFrame(uic, ctx, frame_arena, false, state, buildFn);
    for (0..4) |_| {
        if (!runTwoPhaseFrame(uic, ctx, frame_arena, false, state, buildFn)) break;
    }
    r_canvas.restore();

    const png_data = try surface.encodePng();
    defer png_data.deinit();
    return try allocator.dupe(u8, png_data.slice());
}

fn callBuildFn(comptime buildFn: anytype, state: anytype, ctx: *PlatformContext) void {
    const fn_info = @typeInfo(@TypeOf(buildFn)).@"fn";
    if (fn_info.param_types.len == 1) {
        buildFn(state);
    } else {
        buildFn(state, ctx);
    }
}

/// Builds C-ABI plugin lifecycle hooks (`app_init`, `app_before_reload`,
/// `app_on_reload`, `app_deinit`, `app_tick`, `app_dump_crash_recovery`)
/// for a plugin state struct `StateType`.
///
/// `StateType` must have:
///   - `frame_arena: std.heap.ArenaAllocator`
///   - `ui_ctx: ui.Context`
///   - `snapshot_field`: struct field (e.g. `"doc"` or `"config"`) serialized across reloads,
///     containing `.show_dirty_overlay: bool`
///   - `init(self: *StateType, ctx: *PlatformContext) void` (or `initResources`)
///   - `deinit(self: *StateType) void` (or `deinitResources`)
///   - optional `onBeforeReload(self: *StateType, ctx: *PlatformContext) void` (or 1-arg `onBeforeReload(self: *StateType) void`)
///   - optional `onAfterReload(self: *StateType) void`
pub fn pluginHooks(
    comptime StateType: type,
    comptime snapshot_field: []const u8,
    comptime state_version: u64,
    comptime buildFn: anytype,
) type {
    const SnapshotType = @FieldType(StateType, snapshot_field);

    return struct {
        pub fn initStateOnly(ctx: *PlatformContext) ?*StateType {
            const state = std.heap.c_allocator.create(StateType) catch return null;
            state.* = .{
                .frame_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
                .fonts = undefined,
                .ui_ctx = undefined,
            };
            if (@hasDecl(StateType, "init")) {
                state.init(ctx);
            } else {
                state.initResources(ctx);
            }

            ctx.state = state;
            ctx.state_size = @sizeOf(StateType);
            ctx.state_version = state_version;
            ctx.force_full_redraw = true;
            return state;
        }

        pub fn app_init(ctx: *PlatformContext) callconv(.c) void {
            const state = initStateOnly(ctx) orelse return;
            ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
        }

        pub fn app_before_reload(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (ctx.state_store != null and ctx.host_use_state_raw != null) {
                ctx.pushScope("__app_runner");
                defer ctx.popScope();
                ctx.useState(root.WidgetId, "focused_id", 0).* = state.ui_ctx.focused_id;
            }
            if (@hasDecl(StateType, "onBeforeReload")) {
                const fn_info = @typeInfo(@TypeOf(StateType.onBeforeReload)).@"fn";
                if (fn_info.param_types.len == 1) {
                    state.onBeforeReload();
                } else {
                    state.onBeforeReload(ctx);
                }
            }
            ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }

        pub fn app_on_reload(ctx: *PlatformContext) callconv(.c) void {
            if (ctx.state == null) {
                // Allocate fresh state without overwriting `ctx.snapshot_buffer` written by `app_before_reload`.
                _ = initStateOnly(ctx);
            }
            if (ctx.state) |ptr| {
                const state: *StateType = @ptrCast(@alignCast(ptr));
                if (ctx.loadSnapshotJson(SnapshotType, std.heap.c_allocator)) |restored| {
                    @field(state, snapshot_field) = restored;
                }
                if (ctx.state_store != null and ctx.host_use_state_raw != null) {
                    ctx.pushScope("__app_runner");
                    defer ctx.popScope();
                    const saved_focus = ctx.useState(root.WidgetId, "focused_id", 0).*;
                    if (saved_focus != 0) {
                        state.ui_ctx.focused_id = saved_focus;
                    }
                }
                if (@hasDecl(StateType, "onAfterReload")) {
                    state.onAfterReload();
                }
                ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            }
            ctx.force_full_redraw = true;
        }

        pub fn app_deinit(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }

        pub fn app_tick(ctx: *PlatformContext) callconv(.c) bool {
            const state_ptr = ctx.state orelse return false;
            const state: *StateType = @ptrCast(@alignCast(state_ptr));
            const painted = runTwoPhaseFrame(
                &state.ui_ctx,
                ctx,
                &state.frame_arena,
                @field(state, snapshot_field).show_dirty_overlay,
                state,
                buildFn,
            );
            if (painted and (ctx.frame_count % 60 == 59)) {
                ctx.saveSnapshotJson(std.heap.c_allocator, @field(state, snapshot_field)) catch {};
            }
            return painted;
        }

        pub fn app_dump_crash_recovery(ctx: *PlatformContext, dir_ptr: [*]const u8, dir_len: usize) callconv(.c) usize {
            const ptr = ctx.state orelse return 0;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "dumpCrashRecovery")) {
                return state.dumpCrashRecovery(dir_ptr[0..dir_len]);
            }
            return 0;
        }
    };
}

/// Comptime generator that exports the standard 5 hot-reload C-ABI plugin symbols
/// (`app_init`, `app_before_reload`, `app_on_reload`, `app_deinit`, `app_tick`)
/// for a plugin state struct `StateType`.
pub fn exportPlugin(
    comptime StateType: type,
    comptime snapshot_field: []const u8,
    comptime state_version: u64,
    comptime buildFn: anytype,
) void {
    const Hooks = pluginHooks(StateType, snapshot_field, state_version, buildFn);

    @export(&Hooks.app_init, .{ .name = "app_init", .linkage = .strong });
    @export(&Hooks.app_before_reload, .{ .name = "app_before_reload", .linkage = .strong });
    @export(&Hooks.app_on_reload, .{ .name = "app_on_reload", .linkage = .strong });
    @export(&Hooks.app_deinit, .{ .name = "app_deinit", .linkage = .strong });
    @export(&Hooks.app_tick, .{ .name = "app_tick", .linkage = .strong });
    @export(&Hooks.app_dump_crash_recovery, .{ .name = "app_dump_crash_recovery", .linkage = .strong });
}

/// Builds static `HotDylib.Callbacks` for single-binary executables via `window_host.Config.static_app`.
/// Eliminates `.dylib` plugin builds and JSON reload snapshots while preserving two-phase `runTwoPhaseFrame`.
pub fn staticCallbacks(
    comptime StateType: type,
    comptime buildFn: anytype,
) platform.HotDylib.Callbacks {
    const Hooks = struct {
        fn app_init(ctx: *PlatformContext) callconv(.c) void {
            const state = std.heap.c_allocator.create(StateType) catch return;
            state.* = .{
                .frame_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
                .ui_ctx = undefined,
            };
            if (@hasDecl(StateType, "init")) {
                state.init(ctx);
            } else {
                state.initResources(ctx);
            }
            ctx.state = state;
            ctx.state_size = @sizeOf(StateType);
            ctx.force_full_redraw = true;
        }

        fn app_tick(ctx: *PlatformContext) callconv(.c) bool {
            const state_ptr = ctx.state orelse return false;
            const state: *StateType = @ptrCast(@alignCast(state_ptr));
            return runTwoPhaseFrame(
                &state.ui_ctx,
                ctx,
                &state.frame_arena,
                false,
                state,
                buildFn,
            );
        }

        fn app_deinit(ctx: *PlatformContext) callconv(.c) void {
            const ptr = ctx.state orelse return;
            const state: *StateType = @ptrCast(@alignCast(ptr));
            if (@hasDecl(StateType, "deinit")) {
                state.deinit();
            } else {
                state.deinitResources();
            }
            std.heap.c_allocator.destroy(state);
            ctx.state = null;
        }
    };

    return .{
        .init = Hooks.app_init,
        .tick = Hooks.app_tick,
        .deinit = Hooks.app_deinit,
    };
}

test "app_runner: runTwoPhaseFrame early-exit 0% idle GPU optimization and disjoint scissor damage" {
    const surface = try skia.Surface.initRasterN32Premul(480, 320);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = PlatformContext{ .width = 480.0, .height = 320.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    var fonts = FontSet.init(&pctx, .{});
    defer fonts.deinit();

    var frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame_arena.deinit();

    var uic = fonts.initContext(frame_arena.allocator(), &pctx);
    defer uic.deinit();

    const StatefulApp = struct {
        uic: *Context,
        input_passes: usize = 0,
        paint_passes: usize = 0,
        clicks: usize = 0,

        fn build(self: *@This(), _: *PlatformContext) void {
            if (self.uic.pass == .input) {
                self.input_passes += 1;
            } else {
                self.paint_passes += 1;
            }
            var col = self.uic.column(.{ .w = .pixels(200), .h = .pixels(100), .padding = root.Padding.all(8) });
            defer col.end();
            if (self.uic.btn("Click Me##runner_btn", .{ .w = .pixels(120), .h = 32 })) {
                self.clicks += 1;
            }
        }
    };

    var app = StatefulApp{ .uic = &uic };

    // Frame 1: force_full_redraw = true -> runs BOTH .input and .paint and returns true
    pctx.force_full_redraw = true;
    const painted_1 = runTwoPhaseFrame(&uic, &pctx, &frame_arena, false, &app, StatefulApp.build);
    try std.testing.expect(painted_1);
    try std.testing.expectEqual(@as(usize, 1), app.input_passes);
    try std.testing.expectEqual(@as(usize, 1), app.paint_passes);

    // Frame 2: Idle (no mouse move, no click, force_full_redraw = false) -> early-exits after .input (0% GPU!)
    const painted_2 = runTwoPhaseFrame(&uic, &pctx, &frame_arena, false, &app, StatefulApp.build);
    try std.testing.expect(!painted_2);
    try std.testing.expectEqual(@as(usize, 2), app.input_passes);
    try std.testing.expectEqual(@as(usize, 1), app.paint_passes);

    // Frame 3: Click inside button at (30, 20) -> marks button rect dirty, runs .paint, increments clicks
    pctx.mouse_x = 30.0;
    pctx.mouse_y = 20.0;
    pctx.mouse_down = true;
    pctx.mouse_pressed = true;
    pctx.mouse_released = true;
    const painted_3 = runTwoPhaseFrame(&uic, &pctx, &frame_arena, true, &app, StatefulApp.build);
    try std.testing.expect(painted_3);
    try std.testing.expectEqual(@as(usize, 3), app.input_passes);
    try std.testing.expectEqual(@as(usize, 2), app.paint_passes);
    try std.testing.expectEqual(@as(usize, 1), app.clicks);
}

test "app_runner: AppCore init/deinit and VTerm stashForReload/restoreAfterReload" {
    const surface = try skia.Surface.initRasterN32Premul(320, 200);
    defer surface.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = PlatformContext{ .width = 320.0, .height = 200.0 };
    pctx.bindHostStores(&store, &snap);
    pctx.canvas = surface.canvas().ptr;

    var core = AppCore.init(std.testing.allocator, &pctx, .{});
    defer core.deinit();

    var vt_before = root.VTerm.init();
    defer vt_before.deinit();
    vt_before.feedBytes("STASHED_TERM_ROW\r\n");
    vt_before.master_fd = 77;
    vt_before.child_pid = 88;
    vt_before.stashForReload(&core.ui_ctx, "test_vt_stash");
    try std.testing.expectEqual(@as(c_int, -1), vt_before.master_fd);
    try std.testing.expectEqual(@as(c_int, -1), vt_before.child_pid);

    var vt_after = root.VTerm.init();
    vt_after.restoreAfterReload(&core.ui_ctx, "test_vt_stash", "/tmp");
    try std.testing.expectEqual(@as(c_int, 77), vt_after.master_fd);
    try std.testing.expectEqual(@as(c_int, 88), vt_after.child_pid);
    try std.testing.expectEqual(@as(u16, 4), vt_after.working_dir_len);
    vt_after.detachNativeHandles();
    vt_after.deinit();
}

test "app_runner: pluginHooks app_before_reload -> app_on_reload preserves snapshot_field and VTerm stash without clobbering" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    var pctx = PlatformContext{
        .width = 640.0,
        .height = 480.0,
        .backend_mode = .native,
    };
    pctx.bindHostStores(&store, &snap);

    const Doc = struct {
        terminal_open: bool = false,
        term_count: u8 = 1,
        show_dirty_overlay: bool = false,
    };
    const PluginState = struct {
        frame_arena: std.heap.ArenaAllocator,
        fonts: ?FontSet = null,
        ui_ctx: Context,
        doc: Doc = .{},
        vt: ?root.VTerm = null,

        pub fn init(self: *@This(), ctx: *PlatformContext) void {
            self.fonts = null;
            self.ui_ctx = Context.initNative(self.frame_arena.allocator(), ctx, .{});
        }

        pub fn deinit(self: *@This()) void {
            if (self.vt) |*v| {
                v.deinit();
                self.vt = null;
            }
            self.ui_ctx.deinit();
            self.frame_arena.deinit();
        }

        pub fn onBeforeReload(self: *@This()) void {
            if (self.vt) |*v| {
                v.stashForReload(&self.ui_ctx, "test_hook_vt");
            }
        }

        pub fn onAfterReload(self: *@This()) void {
            if (self.doc.terminal_open) {
                var v = root.VTerm.init();
                v.restoreAfterReload(&self.ui_ctx, "test_hook_vt", "/tmp");
                self.vt = v;
            }
        }

        pub fn build(_: *@This(), _: *PlatformContext) void {}
    };

    const Hooks = pluginHooks(PluginState, "doc", 1, PluginState.build);
    Hooks.app_init(&pctx);
    defer Hooks.app_deinit(&pctx);

    const s1: *PluginState = @ptrCast(@alignCast(pctx.state.?));
    s1.doc.terminal_open = true;
    s1.doc.term_count = 3;
    var vt1 = root.VTerm.init();
    vt1.master_fd = 91;
    vt1.child_pid = 9001;
    s1.vt = vt1;

    Hooks.app_before_reload(&pctx);
    try std.testing.expect(pctx.state == null);

    Hooks.app_on_reload(&pctx);
    try std.testing.expect(pctx.state != null);

    const s2: *PluginState = @ptrCast(@alignCast(pctx.state.?));
    try std.testing.expect(s2.doc.terminal_open);
    try std.testing.expectEqual(@as(u8, 3), s2.doc.term_count);
    try std.testing.expect(s2.vt != null);
    try std.testing.expectEqual(@as(c_int, 91), s2.vt.?.master_fd);
    try std.testing.expectEqual(@as(c_int, 9001), s2.vt.?.child_pid);
    s2.vt.?.detachNativeHandles();
}
