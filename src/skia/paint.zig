//! Idiomatic wrappers for `Paint` and `Shader`.

const c = @import("c/root.zig");
const root = @import("root.zig");
const Error = root.Error;
const Point = @import("geometry.zig").Point;

pub const BlendMode = c.sk_blendmode_t;
pub const PaintStyle = c.sk_paint_style_t;
pub const StrokeCap = c.sk_stroke_cap_t;
pub const StrokeJoin = c.sk_stroke_join_t;
pub const TileMode = c.sk_shader_tilemode_t;

const guest = @import("wasm_guest_skia.zig");

const NativePaint = struct {
    ptr: *c.sk_paint_t,

    pub fn init() Error!NativePaint {
        const ptr = c.sk_paint_new() orelse return Error.OutOfMemory;
        return .{ .ptr = ptr };
    }

    pub fn deinit(self: NativePaint) void {
        c.sk_paint_delete(self.ptr);
    }

    pub fn setAntiAlias(self: NativePaint, aa: bool) void {
        c.sk_paint_set_antialias(self.ptr, aa);
    }

    pub fn setColor(self: NativePaint, color: u32) void {
        c.sk_paint_set_color(self.ptr, color);
    }

    pub fn getColor(self: NativePaint) u32 {
        return c.sk_paint_get_color(self.ptr);
    }

    pub fn setStyle(self: NativePaint, style: PaintStyle) void {
        c.sk_paint_set_style(self.ptr, style);
    }

    pub fn setStrokeWidth(self: NativePaint, width: f32) void {
        c.sk_paint_set_stroke_width(self.ptr, width);
    }

    pub fn setStrokeCap(self: NativePaint, cap: StrokeCap) void {
        c.sk_paint_set_stroke_cap(self.ptr, cap);
    }

    pub fn setStrokeJoin(self: NativePaint, join: StrokeJoin) void {
        c.sk_paint_set_stroke_join(self.ptr, join);
    }

    pub fn setBlendMode(self: NativePaint, mode: BlendMode) void {
        c.sk_paint_set_blendmode(self.ptr, mode);
    }

    pub fn setShader(self: NativePaint, shader: ?NativeShader) void {
        c.sk_paint_set_shader(self.ptr, if (shader) |s| s.ptr else null);
    }
};

const NativeShader = struct {
    ptr: *c.sk_shader_t,

    pub fn initLinearGradient(
        p0: Point,
        p1: Point,
        colors: []const u32,
        positions: ?[]const f32,
        tile_mode: TileMode,
    ) Error!NativeShader {
        const pts: [2]Point = .{ p0, p1 };
        const pos_ptr: ?[*]const f32 = if (positions) |p| p.ptr else null;
        const ptr = c.sk_shader_new_linear_gradient(
            &pts,
            colors.ptr,
            pos_ptr,
            @intCast(colors.len),
            tile_mode,
            null,
        ) orelse return Error.OutOfMemory;
        return .{ .ptr = ptr };
    }

    pub fn initRadialGradient(
        center: Point,
        radius: f32,
        colors: []const u32,
        positions: ?[]const f32,
        tile_mode: TileMode,
    ) Error!NativeShader {
        var c_pt = center;
        const pos_ptr: ?[*]const f32 = if (positions) |p| p.ptr else null;
        const ptr = c.sk_shader_new_radial_gradient(
            &c_pt,
            radius,
            colors.ptr,
            pos_ptr,
            @intCast(colors.len),
            tile_mode,
            null,
        ) orelse return Error.OutOfMemory;
        return .{ .ptr = ptr };
    }

    pub fn deinit(self: NativeShader) void {
        c.sk_shader_unref(self.ptr);
    }
};

pub const Paint = if (root.is_wasm_guest) guest.Paint else NativePaint;
pub const Shader = if (root.is_wasm_guest) guest.Shader else NativeShader;
