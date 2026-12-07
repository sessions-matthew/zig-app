//! SkiaSharp C API paint and shader functions (`sk_paint.h`, `sk_shader.h`).

const t = @import("types.zig");
const abi = @import("abi.zig");

pub const sk_paint_new = abi.bind("sk_paint_new", fn () callconv(.c) ?*t.sk_paint_t);
pub const sk_paint_clone = abi.bind("sk_paint_clone", fn (paint: *t.sk_paint_t) callconv(.c) ?*t.sk_paint_t);
pub const sk_paint_delete = abi.bind("sk_paint_delete", fn (paint: *t.sk_paint_t) callconv(.c) void);
pub const sk_paint_reset = abi.bind("sk_paint_reset", fn (paint: *t.sk_paint_t) callconv(.c) void);
pub const sk_paint_is_antialias = abi.bind("sk_paint_is_antialias", fn (paint: *const t.sk_paint_t) callconv(.c) bool);
pub const sk_paint_set_antialias = abi.bind("sk_paint_set_antialias", fn (paint: *t.sk_paint_t, aa: bool) callconv(.c) void);
pub const sk_paint_get_color = abi.bind("sk_paint_get_color", fn (paint: *const t.sk_paint_t) callconv(.c) t.sk_color_t);
pub const sk_paint_get_color4f = abi.bind("sk_paint_get_color4f", fn (paint: *const t.sk_paint_t, color: *t.sk_color4f_t) callconv(.c) void);
pub const sk_paint_set_color = abi.bind("sk_paint_set_color", fn (paint: *t.sk_paint_t, color: t.sk_color_t) callconv(.c) void);
pub const sk_paint_set_color4f = abi.bind("sk_paint_set_color4f", fn (paint: *t.sk_paint_t, color: *t.sk_color4f_t, colorspace: ?*t.sk_colorspace_t) callconv(.c) void);
pub const sk_paint_get_style = abi.bind("sk_paint_get_style", fn (paint: *const t.sk_paint_t) callconv(.c) t.sk_paint_style_t);
pub const sk_paint_set_style = abi.bind("sk_paint_set_style", fn (paint: *t.sk_paint_t, style: t.sk_paint_style_t) callconv(.c) void);
pub const sk_paint_get_stroke_width = abi.bind("sk_paint_get_stroke_width", fn (paint: *const t.sk_paint_t) callconv(.c) f32);
pub const sk_paint_set_stroke_width = abi.bind("sk_paint_set_stroke_width", fn (paint: *t.sk_paint_t, width: f32) callconv(.c) void);
pub const sk_paint_get_stroke_miter = abi.bind("sk_paint_get_stroke_miter", fn (paint: *const t.sk_paint_t) callconv(.c) f32);
pub const sk_paint_set_stroke_miter = abi.bind("sk_paint_set_stroke_miter", fn (paint: *t.sk_paint_t, miter: f32) callconv(.c) void);
pub const sk_paint_get_stroke_cap = abi.bind("sk_paint_get_stroke_cap", fn (paint: *const t.sk_paint_t) callconv(.c) t.sk_stroke_cap_t);
pub const sk_paint_set_stroke_cap = abi.bind("sk_paint_set_stroke_cap", fn (paint: *t.sk_paint_t, cap: t.sk_stroke_cap_t) callconv(.c) void);
pub const sk_paint_get_stroke_join = abi.bind("sk_paint_get_stroke_join", fn (paint: *const t.sk_paint_t) callconv(.c) t.sk_stroke_join_t);
pub const sk_paint_set_stroke_join = abi.bind("sk_paint_set_stroke_join", fn (paint: *t.sk_paint_t, join: t.sk_stroke_join_t) callconv(.c) void);
pub const sk_paint_set_shader = abi.bind("sk_paint_set_shader", fn (paint: *t.sk_paint_t, shader: ?*t.sk_shader_t) callconv(.c) void);
pub const sk_paint_get_shader = abi.bind("sk_paint_get_shader", fn (paint: *t.sk_paint_t) callconv(.c) ?*t.sk_shader_t);
pub const sk_paint_set_maskfilter = abi.bind("sk_paint_set_maskfilter", fn (paint: *t.sk_paint_t, filter: ?*t.sk_maskfilter_t) callconv(.c) void);
pub const sk_paint_get_maskfilter = abi.bind("sk_paint_get_maskfilter", fn (paint: *t.sk_paint_t) callconv(.c) ?*t.sk_maskfilter_t);
pub const sk_paint_set_blendmode = abi.bind("sk_paint_set_blendmode", fn (paint: *t.sk_paint_t, mode: t.sk_blendmode_t) callconv(.c) void);
pub const sk_paint_get_blendmode = abi.bind("sk_paint_get_blendmode", fn (paint: *t.sk_paint_t) callconv(.c) t.sk_blendmode_t);
pub const sk_paint_is_dither = abi.bind("sk_paint_is_dither", fn (paint: *const t.sk_paint_t) callconv(.c) bool);
pub const sk_paint_set_dither = abi.bind("sk_paint_set_dither", fn (paint: *t.sk_paint_t, dither: bool) callconv(.c) void);
pub const sk_paint_set_colorfilter = abi.bind("sk_paint_set_colorfilter", fn (paint: *t.sk_paint_t, filter: ?*t.sk_colorfilter_t) callconv(.c) void);
pub const sk_paint_get_colorfilter = abi.bind("sk_paint_get_colorfilter", fn (paint: *t.sk_paint_t) callconv(.c) ?*t.sk_colorfilter_t);
pub const sk_paint_set_imagefilter = abi.bind("sk_paint_set_imagefilter", fn (paint: *t.sk_paint_t, filter: ?*t.sk_imagefilter_t) callconv(.c) void);
pub const sk_paint_get_imagefilter = abi.bind("sk_paint_get_imagefilter", fn (paint: *t.sk_paint_t) callconv(.c) ?*t.sk_imagefilter_t);
pub const sk_paint_set_path_effect = abi.bind("sk_paint_set_path_effect", fn (paint: *t.sk_paint_t, effect: ?*t.sk_path_effect_t) callconv(.c) void);
pub const sk_paint_get_path_effect = abi.bind("sk_paint_get_path_effect", fn (paint: *t.sk_paint_t) callconv(.c) ?*t.sk_path_effect_t);

pub const sk_shader_ref = abi.bind("sk_shader_ref", fn (shader: *t.sk_shader_t) callconv(.c) void);
pub const sk_shader_unref = abi.bind("sk_shader_unref", fn (shader: *t.sk_shader_t) callconv(.c) void);
pub const sk_shader_new_linear_gradient = abi.bind("sk_shader_new_linear_gradient", fn (points: *const [2]t.sk_point_t, colors: [*]const t.sk_color_t, colorPos: ?[*]const f32, colorCount: c_int, tileMode: t.sk_shader_tilemode_t, localMatrix: ?*const t.sk_matrix_t) callconv(.c) ?*t.sk_shader_t);
pub const sk_shader_new_radial_gradient = abi.bind("sk_shader_new_radial_gradient", fn (center: *const t.sk_point_t, radius: f32, colors: [*]const t.sk_color_t, colorPos: ?[*]const f32, colorCount: c_int, tileMode: t.sk_shader_tilemode_t, localMatrix: ?*const t.sk_matrix_t) callconv(.c) ?*t.sk_shader_t);

pub const sk_colorfilter_new_mode = abi.bind("sk_colorfilter_new_mode", fn (c: t.sk_color_t, mode: t.sk_blendmode_t) callconv(.c) ?*t.sk_colorfilter_t);
pub const sk_colorfilter_unref = abi.bind("sk_colorfilter_unref", fn (filter: *t.sk_colorfilter_t) callconv(.c) void);
