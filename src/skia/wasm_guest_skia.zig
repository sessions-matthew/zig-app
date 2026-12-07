//! Layer 0 WebAssembly Guest Skia Command Batcher (`src/skia/wasm_guest_skia.zig`).
//!
//! When Lightning runs compiled to `wasm32-wasi`, Skia value objects (`Paint`, `Path`,
//! `PathBuilder`, `Data`) live directly in guest linear memory, while GPU/text/raster
//! resources (`Font`, `TextBlob`, `Shader`, `Image`, `Surface`, `Typeface`, `FontMgr`)
//! are referenced by 32-bit host handles via `"skia_host"` imports.
//!
//! Every `Canvas` draw call serializes into a contiguous frame command stream (`g_cmd_buf`)
//! replayed once per frame by `HotWasm` onto Metal/OpenGL/Raster `skia.Canvas`.

const std = @import("std");
const c = @import("c/types.zig");
const root = @import("root.zig");
const cmd = @import("wasm_cmd.zig");
const geom = @import("geometry.zig");

const Error = root.Error;
const Color4f = c.sk_color4f_t;
const ClipOp = c.sk_clipop_t;
const Point = geom.Point;

const sk_host = struct {
    extern "skia_host" fn sk_host_font_new(tf_handle: u32, size: f32, skew_x: f32) callconv(.c) u32;
    extern "skia_host" fn sk_host_font_delete(font_handle: u32) callconv(.c) void;
    extern "skia_host" fn sk_host_font_set_edging(font_handle: u32, edging: u32) callconv(.c) void;
    extern "skia_host" fn sk_host_font_set_subpixel(font_handle: u32, subpixel: u32) callconv(.c) void;
    extern "skia_host" fn sk_host_font_get_size(font_handle: u32) callconv(.c) f32;
    extern "skia_host" fn sk_host_font_get_typeface(font_handle: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_font_measure_text(font_handle: u32, text_ptr: u32, text_len: u32) callconv(.c) f32;
    extern "skia_host" fn sk_host_font_metrics(font_handle: u32, out_metrics_ptr: u32) callconv(.c) void;

    extern "skia_host" fn sk_host_fontmgr_default() callconv(.c) u32;
    extern "skia_host" fn sk_host_fontmgr_match(mgr_handle: u32, fam_ptr: u32, fam_len: u32, weight: i32, width: i32, slant: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_fontmgr_from_file(mgr_handle: u32, path_ptr: u32, path_len: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_typeface_unref(tf_handle: u32) callconv(.c) void;

    extern "skia_host" fn sk_host_textblob_make(font_handle: u32, text_ptr: u32, text_len: u32, out_width_ptr: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_textblob_delete(blob_handle: u32) callconv(.c) void;

    extern "skia_host" fn sk_host_shader_linear_gradient(x0: f32, y0: f32, x1: f32, y1: f32, colors_ptr: u32, pos_ptr: u32, count: u32, tile_mode: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_shader_delete(shader_handle: u32) callconv(.c) void;

    extern "skia_host" fn sk_host_image_from_encoded(data_ptr: u32, data_len: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_image_from_pixels(w: i32, h: i32, ct: u32, at: u32, pixels_ptr: u32, row_bytes: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_image_width(img_handle: u32) callconv(.c) i32;
    extern "skia_host" fn sk_host_image_height(img_handle: u32) callconv(.c) i32;
    extern "skia_host" fn sk_host_image_peek_pixel(img_handle: u32, x: i32, y: i32) callconv(.c) u32;
    extern "skia_host" fn sk_host_image_delete(img_handle: u32) callconv(.c) void;

    extern "skia_host" fn sk_host_surface_new_raster(w: i32, h: i32, ct: u32, at: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_surface_replay_cmds(surface_handle: u32, cmd_ptr: u32, cmd_len: u32) callconv(.c) void;
    extern "skia_host" fn sk_host_surface_snapshot_image(surface_handle: u32) callconv(.c) u32;
    extern "skia_host" fn sk_host_surface_peek_pixel(surface_handle: u32, x: i32, y: i32) callconv(.c) u32;
    extern "skia_host" fn sk_host_surface_delete(surface_handle: u32) callconv(.c) void;
};

pub const ScreenCanvasHandle: usize = 0xFFFF_0001;

pub inline fn handleToPtr(comptime T: type, handle: u32) *T {
    return @ptrFromInt(@as(usize, handle));
}

pub inline fn optHandleToPtr(comptime T: type, handle: u32) ?*T {
    if (handle == 0) return null;
    return @ptrFromInt(@as(usize, handle));
}

pub inline fn ptrToHandle(ptr: anytype) u32 {
    return @intCast(@intFromPtr(ptr));
}

pub inline fn optPtrToHandle(ptr: anytype) u32 {
    if (ptr) |p| return @intCast(@intFromPtr(p));
    return 0;
}

// ============================================================================
// Command Buffer State (2 MB inline fast path + dynamic C-allocator spill)
// ============================================================================

const CmdBuf = struct {
    inline_buf: [2 * 1024 * 1024]u8 = undefined,
    inline_used: usize = 0,
    overflow: std.ArrayListUnmanaged(u8) = .empty,
    save_depth: i32 = 1,

    fn reset(self: *CmdBuf) void {
        self.inline_used = 0;
        self.overflow.clearRetainingCapacity();
        self.save_depth = 1;
    }

    fn slice(self: *const CmdBuf) []const u8 {
        if (self.overflow.items.len > 0) return self.overflow.items;
        return self.inline_buf[0..self.inline_used];
    }

    fn appendBytes(self: *CmdBuf, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.overflow.items.len == 0) {
            if (self.inline_used + bytes.len <= self.inline_buf.len) {
                @memcpy(self.inline_buf[self.inline_used..][0..bytes.len], bytes);
                self.inline_used += bytes.len;
                return;
            }
            // Promote to C-allocator buffer
            const need = @max((self.inline_used + bytes.len) * 2, 4 * 1024 * 1024);
            self.overflow.ensureTotalCapacity(std.heap.c_allocator, need) catch return;
            self.overflow.appendSliceAssumeCapacity(self.inline_buf[0..self.inline_used]);
        }
        self.overflow.appendSlice(std.heap.c_allocator, bytes) catch {};
    }

    inline fn appendVal(self: *CmdBuf, v: anytype) void {
        self.appendBytes(std.mem.asBytes(&v));
    }

    inline fn appendOp(self: *CmdBuf, op: cmd.SkiaCmdOp) void {
        self.appendVal(@backingInt(op));
    }
};

var g_screen_cmd_buf: CmdBuf = .{};

pub fn resetCmdBuf() void {
    g_screen_cmd_buf.reset();
}

pub fn cmdBufPtr() u32 {
    const s = g_screen_cmd_buf.slice();
    return if (s.len > 0) @intCast(@intFromPtr(s.ptr)) else 0;
}

pub fn cmdBufLen() u32 {
    return @intCast(g_screen_cmd_buf.slice().len);
}

pub fn screenCanvas() Canvas {
    return .{ .ptr = @ptrFromInt(ScreenCanvasHandle) };
}

const MaxOffscreenSurfaces = 64;
const OffscreenSlot = struct {
    surface_handle: u32 = 0,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    save_depth: i32 = 1,
};
var g_offscreen_slots: [MaxOffscreenSurfaces]OffscreenSlot = @splat(.{});

fn findOffscreenSlot(handle: u32) ?*OffscreenSlot {
    if (handle == 0 or handle == ScreenCanvasHandle) return null;
    for (&g_offscreen_slots) |*slot| {
        if (slot.surface_handle == handle) return slot;
    }
    return null;
}

fn flushOffscreenSurface(handle: u32) void {
    const slot = findOffscreenSlot(handle) orelse return;
    if (slot.buf.items.len > 0) {
        sk_host.sk_host_surface_replay_cmds(
            handle,
            @intCast(@intFromPtr(slot.buf.items.ptr)),
            @intCast(slot.buf.items.len),
        );
        slot.buf.clearRetainingCapacity();
    }
}

const CmdSink = struct {
    screen: ?*CmdBuf = null,
    offscreen: ?*OffscreenSlot = null,

    fn forCanvas(ptr: *c.sk_canvas_t) CmdSink {
        const addr = @intFromPtr(ptr);
        if (addr == ScreenCanvasHandle) return .{ .screen = &g_screen_cmd_buf };
        if (findOffscreenSlot(@intCast(addr))) |slot| return .{ .offscreen = slot };
        return .{ .screen = &g_screen_cmd_buf };
    }

    inline fn appendBytes(self: CmdSink, bytes: []const u8) void {
        if (self.screen) |cb| {
            cb.appendBytes(bytes);
        } else if (self.offscreen) |slot| {
            slot.buf.appendSlice(std.heap.c_allocator, bytes) catch {};
        }
    }

    inline fn appendVal(self: CmdSink, v: anytype) void {
        self.appendBytes(std.mem.asBytes(&v));
    }

    inline fn appendOp(self: CmdSink, op: cmd.SkiaCmdOp) void {
        self.appendVal(@backingInt(op));
    }

    fn saveDepthPtr(self: CmdSink) *i32 {
        if (self.screen) |cb| return &cb.save_depth;
        return &self.offscreen.?.save_depth;
    }
};

// ============================================================================
// Guest Paint & Shader
// ============================================================================

const GuestPaint = struct {
    packed_paint: cmd.PackedPaint = .{},
};

pub const Paint = struct {
    ptr: *c.sk_paint_t,

    fn state(self: Paint) *GuestPaint {
        return @ptrCast(@alignCast(self.ptr));
    }

    pub fn init() Error!Paint {
        const gp = std.heap.c_allocator.create(GuestPaint) catch return Error.OutOfMemory;
        gp.* = .{};
        return .{ .ptr = @ptrCast(gp) };
    }

    pub fn deinit(self: Paint) void {
        std.heap.c_allocator.destroy(self.state());
    }

    pub fn setAntiAlias(self: Paint, aa: bool) void {
        self.state().packed_paint.anti_alias = @intFromBool(aa);
    }

    pub fn setColor(self: Paint, color: u32) void {
        self.state().packed_paint.color = color;
    }

    pub fn getColor(self: Paint) u32 {
        return self.state().packed_paint.color;
    }

    pub fn setStyle(self: Paint, style: c.sk_paint_style_t) void {
        self.state().packed_paint.style = @intCast(@backingInt(style));
    }

    pub fn setStrokeWidth(self: Paint, width: f32) void {
        self.state().packed_paint.stroke_width = width;
    }

    pub fn setStrokeCap(self: Paint, cap: c.sk_stroke_cap_t) void {
        self.state().packed_paint.stroke_cap = @intCast(@backingInt(cap));
    }

    pub fn setStrokeJoin(self: Paint, join: c.sk_stroke_join_t) void {
        self.state().packed_paint.stroke_join = @intCast(@backingInt(join));
    }

    pub fn setBlendMode(self: Paint, mode: c.sk_blendmode_t) void {
        self.state().packed_paint.blend_mode = @intCast(@backingInt(mode));
    }

    pub fn setShader(self: Paint, shader: ?Shader) void {
        self.state().packed_paint.shader_handle = if (shader) |s| ptrToHandle(s.ptr) else 0;
    }
};

pub const Shader = struct {
    ptr: *c.sk_shader_t,

    pub fn initLinearGradient(
        p0: Point,
        p1: Point,
        colors: []const u32,
        positions: ?[]const f32,
        tile_mode: c.sk_shader_tilemode_t,
    ) Error!Shader {
        if (colors.len == 0) return Error.InvalidOperation;
        const pos_ptr: u32 = if (positions) |p| @intCast(@intFromPtr(p.ptr)) else 0;
        const h = sk_host.sk_host_shader_linear_gradient(
            p0.x,
            p0.y,
            p1.x,
            p1.y,
            @intCast(@intFromPtr(colors.ptr)),
            pos_ptr,
            @intCast(colors.len),
            @intCast(@backingInt(tile_mode)),
        );
        if (h == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_shader_t, h) };
    }

    pub fn deinit(self: Shader) void {
        sk_host.sk_host_shader_delete(ptrToHandle(self.ptr));
    }
};

// ============================================================================
// Guest Path & PathBuilder
// ============================================================================

const GuestPath = struct {
    fill_type: u8 = 0,
    verbs: std.ArrayListUnmanaged(u8) = .empty,
    pts: std.ArrayListUnmanaged(f32) = .empty,
    svg: std.ArrayListUnmanaged(u8) = .empty,
    min_x: f32 = 0,
    min_y: f32 = 0,
    max_x: f32 = 0,
    max_y: f32 = 0,
    has_pts: bool = false,

    fn trackPt(self: *GuestPath, x: f32, y: f32) void {
        if (!self.has_pts) {
            self.has_pts = true;
            self.min_x = x;
            self.max_x = x;
            self.min_y = y;
            self.max_y = y;
        } else {
            self.min_x = @min(self.min_x, x);
            self.max_x = @max(self.max_x, x);
            self.min_y = @min(self.min_y, y);
            self.max_y = @max(self.max_y, y);
        }
    }

    fn deinitAll(self: *GuestPath) void {
        self.verbs.deinit(std.heap.c_allocator);
        self.pts.deinit(std.heap.c_allocator);
        self.svg.deinit(std.heap.c_allocator);
        std.heap.c_allocator.destroy(self);
    }
};

pub const Path = struct {
    ptr: *c.sk_path_t,

    fn state(self: Path) *GuestPath {
        return @ptrCast(@alignCast(self.ptr));
    }

    pub fn init() Error!Path {
        const gp = std.heap.c_allocator.create(GuestPath) catch return Error.OutOfMemory;
        gp.* = .{};
        return .{ .ptr = @ptrCast(gp) };
    }

    pub fn deinit(self: Path) void {
        self.state().deinitAll();
    }

    pub fn bounds(self: Path) c.sk_rect_t {
        const gp = self.state();
        if (!gp.has_pts) return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        return .{ .left = gp.min_x, .top = gp.min_y, .right = gp.max_x, .bottom = gp.max_y };
    }

    pub fn contains(self: Path, x: f32, y: f32) bool {
        const b = self.bounds();
        return x >= b.left and x <= b.right and y >= b.top and y <= b.bottom;
    }

    pub fn parseSvg(self: Path, svg_z: [*:0]const u8) bool {
        const gp = self.state();
        const s = std.mem.sliceTo(svg_z, 0);
        gp.svg.clearRetainingCapacity();
        gp.svg.appendSlice(std.heap.c_allocator, s) catch return false;
        return s.len > 0;
    }
};

pub const PathBuilder = struct {
    ptr: *c.sk_pathbuilder_t,

    fn state(self: PathBuilder) *GuestPath {
        return @ptrCast(@alignCast(self.ptr));
    }

    pub fn init() Error!PathBuilder {
        const gp = std.heap.c_allocator.create(GuestPath) catch return Error.OutOfMemory;
        gp.* = .{};
        return .{ .ptr = @ptrCast(gp) };
    }

    pub fn deinit(self: PathBuilder) void {
        self.state().deinitAll();
    }

    pub fn moveTo(self: PathBuilder, x: f32, y: f32) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.move)) catch return;
        gp.pts.appendSlice(std.heap.c_allocator, &.{ x, y }) catch return;
        gp.trackPt(x, y);
    }

    pub fn lineTo(self: PathBuilder, x: f32, y: f32) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.line)) catch return;
        gp.pts.appendSlice(std.heap.c_allocator, &.{ x, y }) catch return;
        gp.trackPt(x, y);
    }

    pub fn quadTo(self: PathBuilder, x0: f32, y0: f32, x1: f32, y1: f32) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.quad)) catch return;
        gp.pts.appendSlice(std.heap.c_allocator, &.{ x0, y0, x1, y1 }) catch return;
        gp.trackPt(x0, y0);
        gp.trackPt(x1, y1);
    }

    pub fn cubicTo(self: PathBuilder, x0: f32, y0: f32, x1: f32, y1: f32, x2: f32, y2: f32) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.cubic)) catch return;
        gp.pts.appendSlice(std.heap.c_allocator, &.{ x0, y0, x1, y1, x2, y2 }) catch return;
        gp.trackPt(x0, y0);
        gp.trackPt(x1, y1);
        gp.trackPt(x2, y2);
    }

    pub fn close(self: PathBuilder) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.close)) catch {};
    }

    pub fn addRect(self: PathBuilder, rect: c.sk_rect_t) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.rect)) catch return;
        gp.pts.appendSlice(std.heap.c_allocator, &.{ rect.left, rect.top, rect.right, rect.bottom }) catch return;
        gp.trackPt(rect.left, rect.top);
        gp.trackPt(rect.right, rect.bottom);
    }

    pub fn addRoundedRect(self: PathBuilder, rect: c.sk_rect_t, rx: f32, ry: f32) void {
        const gp = self.state();
        gp.verbs.append(std.heap.c_allocator, @backingInt(cmd.PathVerb.rrect)) catch return;
        gp.pts.appendSlice(std.heap.c_allocator, &.{ rect.left, rect.top, rect.right, rect.bottom, rx, ry }) catch return;
        gp.trackPt(rect.left, rect.top);
        gp.trackPt(rect.right, rect.bottom);
    }

    pub fn detach(self: PathBuilder) Error!Path {
        const gp = self.state();
        const out = std.heap.c_allocator.create(GuestPath) catch return Error.OutOfMemory;
        out.* = .{
            .fill_type = gp.fill_type,
            .verbs = gp.verbs,
            .pts = gp.pts,
            .svg = gp.svg,
            .min_x = gp.min_x,
            .min_y = gp.min_y,
            .max_x = gp.max_x,
            .max_y = gp.max_y,
            .has_pts = gp.has_pts,
        };
        gp.verbs = .empty;
        gp.pts = .empty;
        gp.svg = .empty;
        gp.has_pts = false;
        return .{ .ptr = @ptrCast(out) };
    }
};

// ============================================================================
// Host-Handle Font, TextBlob, Typeface, FontMgr
// ============================================================================

pub const Typeface = struct {
    ptr: *c.sk_typeface_t,

    pub fn deinit(self: Typeface) void {
        sk_host.sk_host_typeface_unref(ptrToHandle(self.ptr));
    }
};

pub const FontMgr = struct {
    ptr: *c.sk_fontmgr_t,

    pub fn initDefault() Error!FontMgr {
        const h = sk_host.sk_host_fontmgr_default();
        if (h == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_fontmgr_t, h) };
    }

    pub fn deinit(_: FontMgr) void {}

    pub fn matchFamilyStyle(self: FontMgr, family_name: ?[:0]const u8, weight: i32, width: i32, slant: c.sk_font_style_slant_t) Error!?Typeface {
        const fam = family_name orelse "";
        const fp: u32 = if (fam.len > 0) @intCast(@intFromPtr(fam.ptr)) else 0;
        const h = sk_host.sk_host_fontmgr_match(ptrToHandle(self.ptr), fp, @intCast(fam.len), weight, width, @intCast(@backingInt(slant)));
        if (h == 0) return null;
        return .{ .ptr = handleToPtr(c.sk_typeface_t, h) };
    }

    pub fn createFromFile(self: FontMgr, path: [:0]const u8) ?Typeface {
        const h = sk_host.sk_host_fontmgr_from_file(ptrToHandle(self.ptr), @intCast(@intFromPtr(path.ptr)), @intCast(path.len));
        if (h == 0) return null;
        return .{ .ptr = handleToPtr(c.sk_typeface_t, h) };
    }
};

pub const Font = struct {
    ptr: *c.sk_font_t,

    pub fn init(typeface: ?Typeface, size: f32) Error!Font {
        const tf_h: u32 = if (typeface) |tf| ptrToHandle(tf.ptr) else 0;
        const h = sk_host.sk_host_font_new(tf_h, size, 0.0);
        if (h == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_font_t, h) };
    }

    pub fn initWithSkew(typeface: ?Typeface, size: f32, skew_x: f32) Error!Font {
        const tf_h: u32 = if (typeface) |tf| ptrToHandle(tf.ptr) else 0;
        const h = sk_host.sk_host_font_new(tf_h, size, skew_x);
        if (h == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_font_t, h) };
    }

    pub fn initFromRawTypeface(tf_ptr: ?*c.sk_typeface_t, size: f32, skew_x: f32) Error!Font {
        const tf_h = optPtrToHandle(tf_ptr);
        const h = sk_host.sk_host_font_new(tf_h, size, skew_x);
        if (h == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_font_t, h) };
    }

    pub fn deinit(self: Font) void {
        sk_host.sk_host_font_delete(ptrToHandle(self.ptr));
    }

    pub fn getTypefacePtr(self: Font) ?*c.sk_typeface_t {
        const tf_h = sk_host.sk_host_font_get_typeface(ptrToHandle(self.ptr));
        return optHandleToPtr(c.sk_typeface_t, tf_h);
    }

    pub fn setEdging(self: Font, edging: c.sk_font_edging_t) void {
        sk_host.sk_host_font_set_edging(ptrToHandle(self.ptr), @intCast(@backingInt(edging)));
    }

    pub fn setSubpixel(self: Font, subpixel: bool) void {
        sk_host.sk_host_font_set_subpixel(ptrToHandle(self.ptr), @intFromBool(subpixel));
    }

    pub fn getSize(self: Font) f32 {
        return sk_host.sk_host_font_get_size(ptrToHandle(self.ptr));
    }

    pub fn measureText(self: Font, text: []const u8) f32 {
        if (text.len == 0) return 0;
        return sk_host.sk_host_font_measure_text(ptrToHandle(self.ptr), @intCast(@intFromPtr(text.ptr)), @intCast(text.len));
    }

    pub fn getMetrics(self: Font) c.sk_fontmetrics_t {
        var m: c.sk_fontmetrics_t = std.mem.zeroes(c.sk_fontmetrics_t);
        sk_host.sk_host_font_metrics(ptrToHandle(self.ptr), @intCast(@intFromPtr(&m)));
        return m;
    }
};

pub const ShapedText = struct {
    blob: ?TextBlob,
    width: f32,
};

pub const TextBlob = struct {
    ptr: *c.sk_textblob_t,

    pub fn initFromUtf8(text: []const u8, font: Font) Error!TextBlob {
        const shaped = try shapeUtf8(text, font, true);
        return shaped.blob orelse Error.InvalidOperation;
    }

    pub fn initFromUtf8WithWidth(text: []const u8, font: Font) Error!ShapedText {
        return shapeUtf8(text, font, true);
    }

    pub fn shapeUtf8(text: []const u8, font: Font, build_blob: bool) Error!ShapedText {
        if (text.len == 0) return Error.InvalidOperation;
        if (!build_blob) {
            return .{ .blob = null, .width = font.measureText(text) };
        }
        var w: f32 = 0;
        const h = sk_host.sk_host_textblob_make(
            ptrToHandle(font.ptr),
            @intCast(@intFromPtr(text.ptr)),
            @intCast(text.len),
            @intCast(@intFromPtr(&w)),
        );
        if (h == 0) return Error.InvalidOperation;
        return .{ .blob = .{ .ptr = handleToPtr(c.sk_textblob_t, h) }, .width = w };
    }

    pub fn deinit(self: TextBlob) void {
        sk_host.sk_host_textblob_delete(ptrToHandle(self.ptr));
    }
};

// ============================================================================
// Surface, Canvas, Image, Data
// ============================================================================

pub const Data = struct {
    ptr: *c.sk_data_t,

    const GuestData = struct {
        bytes: []u8,
    };

    pub fn initWithCopy(bytes: []const u8) Error!Data {
        const gd = std.heap.c_allocator.create(GuestData) catch return Error.OutOfMemory;
        errdefer std.heap.c_allocator.destroy(gd);
        if (bytes.len == 0) {
            gd.bytes = &.{};
        } else {
            gd.bytes = std.heap.c_allocator.dupe(u8, bytes) catch return Error.OutOfMemory;
        }
        return .{ .ptr = @ptrCast(gd) };
    }

    pub fn initFromFile(path_z: [*:0]const u8) Error!Data {
        const fp = std.c.fopen(path_z, "rb") orelse return Error.InvalidOperation;
        defer _ = std.c.fclose(fp);
        var chunks = std.ArrayListUnmanaged(u8).empty;
        errdefer chunks.deinit(std.heap.c_allocator);
        var tmp: [4096]u8 = undefined;
        while (true) {
            const n = std.c.fread(&tmp, 1, tmp.len, fp);
            if (n == 0) break;
            chunks.appendSlice(std.heap.c_allocator, tmp[0..n]) catch return Error.OutOfMemory;
        }
        const owned = chunks.toOwnedSlice(std.heap.c_allocator) catch return Error.OutOfMemory;
        const gd = std.heap.c_allocator.create(GuestData) catch {
            std.heap.c_allocator.free(owned);
            return Error.OutOfMemory;
        };
        gd.bytes = owned;
        return .{ .ptr = @ptrCast(gd) };
    }

    pub fn deinit(self: Data) void {
        const gd: *GuestData = @ptrCast(@alignCast(self.ptr));
        if (gd.bytes.len > 0) std.heap.c_allocator.free(gd.bytes);
        std.heap.c_allocator.destroy(gd);
    }

    pub fn slice(self: Data) []const u8 {
        const gd: *const GuestData = @ptrCast(@alignCast(self.ptr));
        return gd.bytes;
    }
};

pub const Image = struct {
    ptr: *c.sk_image_t,

    pub fn initRasterCopy(info: c.sk_imageinfo_t, pixels: *const anyopaque, row_bytes: usize) Error!Image {
        const h = sk_host.sk_host_image_from_pixels(
            info.width,
            info.height,
            @intCast(@backingInt(info.colorType)),
            @intCast(@backingInt(info.alphaType)),
            @intCast(@intFromPtr(pixels)),
            @intCast(row_bytes),
        );
        if (h == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_image_t, h) };
    }

    pub fn initFromEncoded(data: Data) Error!Image {
        return initFromEncodedBytes(data.slice());
    }

    pub fn initFromEncodedBytes(bytes: []const u8) Error!Image {
        if (bytes.len == 0) return Error.InvalidOperation;
        const h = sk_host.sk_host_image_from_encoded(@intCast(@intFromPtr(bytes.ptr)), @intCast(bytes.len));
        if (h == 0) return Error.InvalidOperation;
        return .{ .ptr = handleToPtr(c.sk_image_t, h) };
    }

    pub fn initFromFile(path_z: [*:0]const u8) Error!Image {
        const data = try Data.initFromFile(path_z);
        defer data.deinit();
        return initFromEncoded(data);
    }

    pub fn deinit(self: Image) void {
        sk_host.sk_host_image_delete(ptrToHandle(self.ptr));
    }

    pub fn width(self: Image) i32 {
        return sk_host.sk_host_image_width(ptrToHandle(self.ptr));
    }

    pub fn height(self: Image) i32 {
        return sk_host.sk_host_image_height(ptrToHandle(self.ptr));
    }

    pub fn peekPixelColor(self: Image, x: i32, y: i32) ?u32 {
        const w = self.width();
        const h = self.height();
        if (x < 0 or y < 0 or x >= w or y >= h) return null;
        return sk_host.sk_host_image_peek_pixel(ptrToHandle(self.ptr), x, y);
    }
};

pub const Surface = struct {
    ptr: *c.sk_surface_t,

    pub fn initRaster(info: c.sk_imageinfo_t) Error!Surface {
        const h = sk_host.sk_host_surface_new_raster(
            info.width,
            info.height,
            @intCast(@backingInt(info.colorType)),
            @intCast(@backingInt(info.alphaType)),
        );
        if (h == 0) return Error.InvalidSurface;
        for (&g_offscreen_slots) |*slot| {
            if (slot.surface_handle == 0) {
                slot.* = .{ .surface_handle = h };
                break;
            }
        }
        return .{ .ptr = handleToPtr(c.sk_surface_t, h) };
    }

    pub fn initRasterN32Premul(width: i32, height: i32) Error!Surface {
        return initRaster(geom.ImageInfo.initN32Premul(width, height));
    }

    pub fn draw(self: Surface, target_canvas: Canvas, x: f32, y: f32, paint: ?Paint) void {
        const sh = ptrToHandle(self.ptr);
        flushOffscreenSurface(sh);
        const sink = CmdSink.forCanvas(target_canvas.ptr);
        sink.appendOp(.draw_surface);
        sink.appendVal(@as(u8, @intFromBool(paint != null)));
        sink.appendVal(if (paint) |p| p.state().packed_paint else cmd.PackedPaint{});
        sink.appendVal(sh);
        sink.appendVal(x);
        sink.appendVal(y);
    }

    pub fn deinit(self: Surface) void {
        const sh = ptrToHandle(self.ptr);
        if (findOffscreenSlot(sh)) |slot| {
            slot.buf.deinit(std.heap.c_allocator);
            slot.* = .{};
        }
        sk_host.sk_host_surface_delete(sh);
    }

    pub fn canvas(self: Surface) Canvas {
        return .{ .ptr = @ptrFromInt(@intFromPtr(self.ptr)) };
    }

    pub fn makeImageSnapshot(self: Surface) Error!Image {
        const sh = ptrToHandle(self.ptr);
        flushOffscreenSurface(sh);
        const ih = sk_host.sk_host_surface_snapshot_image(sh);
        if (ih == 0) return Error.OutOfMemory;
        return .{ .ptr = handleToPtr(c.sk_image_t, ih) };
    }

    pub fn encodePng(_: Surface) Error!Data {
        return Error.EncodingFailed;
    }

    pub fn peekPixelColor(self: Surface, x: i32, y: i32) Error!u32 {
        const sh = ptrToHandle(self.ptr);
        flushOffscreenSurface(sh);
        return sk_host.sk_host_surface_peek_pixel(sh, x, y);
    }
};

pub const Canvas = struct {
    ptr: *c.sk_canvas_t,

    inline fn packedPaint(p: Paint) cmd.PackedPaint {
        return p.state().packed_paint;
    }

    pub fn clear(self: Canvas, color: u32) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.clear);
        sink.appendVal(color);
    }

    pub fn clearColor4f(self: Canvas, color: Color4f) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.clear_4f);
        sink.appendVal(color);
    }

    pub fn save(self: Canvas) i32 {
        const sink = CmdSink.forCanvas(self.ptr);
        const dp = sink.saveDepthPtr();
        const prev = dp.*;
        dp.* += 1;
        sink.appendOp(.save);
        return prev;
    }

    pub fn restore(self: Canvas) void {
        const sink = CmdSink.forCanvas(self.ptr);
        const dp = sink.saveDepthPtr();
        if (dp.* > 1) dp.* -= 1;
        sink.appendOp(.restore);
    }

    pub fn restoreToCount(self: Canvas, save_count: i32) void {
        const sink = CmdSink.forCanvas(self.ptr);
        const dp = sink.saveDepthPtr();
        dp.* = @max(1, @min(dp.*, save_count));
        sink.appendOp(.restore_to_count);
        sink.appendVal(save_count);
    }

    pub fn translate(self: Canvas, dx: f32, dy: f32) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.translate);
        sink.appendVal(dx);
        sink.appendVal(dy);
    }

    pub fn scale(self: Canvas, sx: f32, sy: f32) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.scale);
        sink.appendVal(sx);
        sink.appendVal(sy);
    }

    pub fn rotateDegrees(self: Canvas, degrees: f32) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.rotate_deg);
        sink.appendVal(degrees);
    }

    pub fn skew(self: Canvas, sx: f32, sy: f32) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.skew);
        sink.appendVal(sx);
        sink.appendVal(sy);
    }

    pub fn clipRect(self: Canvas, rect: c.sk_rect_t, op: ClipOp, anti_alias: bool) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.clip_rect);
        sink.appendVal(@as(u8, @intCast(@backingInt(op))));
        sink.appendVal(@as(u8, @intFromBool(anti_alias)));
        sink.appendVal(rect);
    }

    pub fn clipPath(self: Canvas, path: Path, op: ClipOp, anti_alias: bool) void {
        const gp = path.state();
        const sink = CmdSink.forCanvas(self.ptr);
        if (gp.verbs.items.len == 0 and gp.svg.items.len > 0) {
            sink.appendOp(.clip_path_svg);
            sink.appendVal(@as(u8, @intCast(@backingInt(op))));
            sink.appendVal(@as(u8, @intFromBool(anti_alias)));
            sink.appendVal(gp.fill_type);
            sink.appendVal(@as(u32, @intCast(gp.svg.items.len)));
            sink.appendBytes(gp.svg.items);
            return;
        }
        sink.appendOp(.clip_path_verbs);
        sink.appendVal(@as(u8, @intCast(@backingInt(op))));
        sink.appendVal(@as(u8, @intFromBool(anti_alias)));
        sink.appendVal(gp.fill_type);
        sink.appendVal(@as(u32, @intCast(gp.verbs.items.len)));
        sink.appendVal(@as(u32, @intCast(gp.pts.items.len)));
        sink.appendBytes(gp.verbs.items);
        if (gp.pts.items.len > 0) {
            sink.appendBytes(std.mem.sliceAsBytes(gp.pts.items));
        }
    }

    pub fn quickReject(_: Canvas, _: c.sk_rect_t) bool {
        return false;
    }

    pub fn drawRect(self: Canvas, rect: c.sk_rect_t, paint: Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_rect);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(rect);
    }

    pub fn drawRoundRect(self: Canvas, rect: c.sk_rect_t, rx: f32, ry: f32, paint: Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_round_rect);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(rect);
        sink.appendVal(rx);
        sink.appendVal(ry);
    }

    pub fn drawCircle(self: Canvas, cx: f32, cy: f32, radius: f32, paint: Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_circle);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(cx);
        sink.appendVal(cy);
        sink.appendVal(radius);
    }

    pub fn drawLine(self: Canvas, x0: f32, y0: f32, x1: f32, y1: f32, paint: Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_line);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(x0);
        sink.appendVal(y0);
        sink.appendVal(x1);
        sink.appendVal(y1);
    }

    pub fn drawPath(self: Canvas, path: Path, paint: Paint) void {
        const gp = path.state();
        const sink = CmdSink.forCanvas(self.ptr);
        if (gp.verbs.items.len == 0 and gp.svg.items.len > 0) {
            sink.appendOp(.draw_path_svg);
            sink.appendVal(packedPaint(paint));
            sink.appendVal(gp.fill_type);
            sink.appendVal(@as(u32, @intCast(gp.svg.items.len)));
            sink.appendBytes(gp.svg.items);
            return;
        }
        sink.appendOp(.draw_path_verbs);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(gp.fill_type);
        sink.appendVal(@as(u32, @intCast(gp.verbs.items.len)));
        sink.appendVal(@as(u32, @intCast(gp.pts.items.len)));
        sink.appendBytes(gp.verbs.items);
        if (gp.pts.items.len > 0) {
            sink.appendBytes(std.mem.sliceAsBytes(gp.pts.items));
        }
    }

    pub fn drawSimpleText(self: Canvas, text: []const u8, x: f32, y: f32, font: Font, paint: Paint) void {
        if (text.len == 0) return;
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_simple_text);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(ptrToHandle(font.ptr));
        sink.appendVal(x);
        sink.appendVal(y);
        sink.appendVal(@as(u32, @intCast(text.len)));
        sink.appendBytes(text);
    }

    pub fn drawTextBlob(self: Canvas, blob: TextBlob, x: f32, y: f32, paint: Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_text_blob);
        sink.appendVal(packedPaint(paint));
        sink.appendVal(ptrToHandle(blob.ptr));
        sink.appendVal(x);
        sink.appendVal(y);
    }

    pub fn drawImage(self: Canvas, image: Image, x: f32, y: f32, paint: ?Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_image);
        sink.appendVal(@as(u8, @intFromBool(paint != null)));
        sink.appendVal(if (paint) |p| packedPaint(p) else cmd.PackedPaint{});
        sink.appendVal(ptrToHandle(image.ptr));
        sink.appendVal(x);
        sink.appendVal(y);
    }

    pub fn drawImageRect(self: Canvas, image: Image, dst: c.sk_rect_t, paint: ?Paint) void {
        self.drawImageRectSampling(image, dst, false, paint);
    }

    pub fn drawImageRectSampling(self: Canvas, image: Image, dst: c.sk_rect_t, nearest: bool, paint: ?Paint) void {
        const sink = CmdSink.forCanvas(self.ptr);
        sink.appendOp(.draw_image_rect);
        sink.appendVal(@as(u8, @intFromBool(paint != null)));
        sink.appendVal(@as(u8, @intFromBool(nearest)));
        sink.appendVal(if (paint) |p| packedPaint(p) else cmd.PackedPaint{});
        sink.appendVal(ptrToHandle(image.ptr));
        sink.appendVal(dst);
    }
};
