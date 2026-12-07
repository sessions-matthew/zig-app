//! SkiaSharp C API font, typeface, fontmgr, and textblob functions (`sk_font.h`, `sk_typeface.h`, `sk_textblob.h`).

const t = @import("types.zig");
const abi = @import("abi.zig");

pub const sk_font_new_with_values = abi.bind("sk_font_new_with_values", fn (typeface: ?*t.sk_typeface_t, size: f32, scaleX: f32, skewX: f32) callconv(.c) ?*t.sk_font_t);
pub const sk_font_delete = abi.bind("sk_font_delete", fn (font: *t.sk_font_t) callconv(.c) void);
pub const sk_font_set_embedded_bitmaps = abi.bind("sk_font_set_embedded_bitmaps", fn (font: *t.sk_font_t, value: bool) callconv(.c) void);
pub const sk_font_set_subpixel = abi.bind("sk_font_set_subpixel", fn (font: *t.sk_font_t, value: bool) callconv(.c) void);
pub const sk_font_is_subpixel = abi.bind("sk_font_is_subpixel", fn (font: *const t.sk_font_t) callconv(.c) bool);
pub const sk_font_get_edging = abi.bind("sk_font_get_edging", fn (font: *const t.sk_font_t) callconv(.c) t.sk_font_edging_t);
pub const sk_font_set_edging = abi.bind("sk_font_set_edging", fn (font: *t.sk_font_t, value: t.sk_font_edging_t) callconv(.c) void);
pub const sk_font_get_hinting = abi.bind("sk_font_get_hinting", fn (font: *const t.sk_font_t) callconv(.c) t.sk_font_hinting_t);
pub const sk_font_set_hinting = abi.bind("sk_font_set_hinting", fn (font: *t.sk_font_t, value: t.sk_font_hinting_t) callconv(.c) void);
pub const sk_font_get_size = abi.bind("sk_font_get_size", fn (font: *const t.sk_font_t) callconv(.c) f32);
pub const sk_font_set_size = abi.bind("sk_font_set_size", fn (font: *t.sk_font_t, value: f32) callconv(.c) void);
pub const sk_font_get_typeface = abi.bind("sk_font_get_typeface", fn (font: *const t.sk_font_t) callconv(.c) ?*t.sk_typeface_t);
pub const sk_font_set_typeface = abi.bind("sk_font_set_typeface", fn (font: *t.sk_font_t, value: ?*t.sk_typeface_t) callconv(.c) void);
pub const sk_font_measure_text = abi.bind("sk_font_measure_text", fn (font: *const t.sk_font_t, text: *const anyopaque, byteLength: usize, encoding: t.sk_text_encoding_t, bounds: ?*t.sk_rect_t, paint: ?*const t.sk_paint_t) callconv(.c) f32);
pub const sk_font_get_metrics = abi.bind("sk_font_get_metrics", fn (font: *const t.sk_font_t, metrics: ?*t.sk_fontmetrics_t) callconv(.c) f32);
pub const sk_font_text_to_glyphs = abi.bind("sk_font_text_to_glyphs", fn (font: *const t.sk_font_t, text: *const anyopaque, byteLength: usize, encoding: t.sk_text_encoding_t, glyphs: ?[*]u16, maxGlyphCount: c_int) callconv(.c) c_int);
pub const sk_font_unichar_to_glyph = abi.bind("sk_font_unichar_to_glyph", fn (font: *const t.sk_font_t, uni: i32) callconv(.c) u16);
pub const sk_font_unichars_to_glyphs = abi.bind("sk_font_unichars_to_glyphs", fn (font: *const t.sk_font_t, uni: [*]const i32, count: c_int, glyphs: [*]u16) callconv(.c) void);
pub const sk_font_get_widths_bounds = abi.bind("sk_font_get_widths_bounds", fn (font: *const t.sk_font_t, glyphs: [*]const u16, count: c_int, widths: ?[*]f32, bounds: ?[*]t.sk_rect_t, paint: ?*const t.sk_paint_t) callconv(.c) void);
pub const sk_font_get_xpos = abi.bind("sk_font_get_xpos", fn (font: *const t.sk_font_t, glyphs: [*]const u16, count: c_int, xpos: [*]f32, origin: f32) callconv(.c) void);

pub const sk_textblob_ref = abi.bind("sk_textblob_ref", fn (blob: *const t.sk_textblob_t) callconv(.c) void);
pub const sk_textblob_unref = abi.bind("sk_textblob_unref", fn (blob: *const t.sk_textblob_t) callconv(.c) void);
pub const sk_textblob_builder_new = abi.bind("sk_textblob_builder_new", fn () callconv(.c) ?*t.sk_textblob_builder_t);
pub const sk_textblob_builder_delete = abi.bind("sk_textblob_builder_delete", fn (builder: *t.sk_textblob_builder_t) callconv(.c) void);
pub const sk_textblob_builder_make = abi.bind("sk_textblob_builder_make", fn (builder: *t.sk_textblob_builder_t) callconv(.c) ?*t.sk_textblob_t);
pub const sk_textblob_builder_alloc_run_pos_h = abi.bind("sk_textblob_builder_alloc_run_pos_h", fn (builder: *t.sk_textblob_builder_t, font: *const t.sk_font_t, count: c_int, y: f32, bounds: ?*const t.sk_rect_t, runbuffer: *t.sk_textblob_builder_runbuffer_t) callconv(.c) void);

pub const sk_typeface_unref = abi.bind("sk_typeface_unref", fn (typeface: *t.sk_typeface_t) callconv(.c) void);
pub const sk_typeface_create_empty = abi.bind("sk_typeface_create_empty", fn () callconv(.c) ?*t.sk_typeface_t);
pub const sk_typeface_unichar_to_glyph = abi.bind("sk_typeface_unichar_to_glyph", fn (typeface: *const t.sk_typeface_t, unichar: i32) callconv(.c) u16);
pub const sk_typeface_get_family_name = abi.bind("sk_typeface_get_family_name", fn (typeface: *const t.sk_typeface_t) callconv(.c) ?*t.sk_string_t);
pub const sk_typeface_get_units_per_em = abi.bind("sk_typeface_get_units_per_em", fn (typeface: *const t.sk_typeface_t) callconv(.c) c_int);

pub const sk_fontmgr_create_default = abi.bind("sk_fontmgr_create_default", fn () callconv(.c) ?*t.sk_fontmgr_t);
pub const sk_fontmgr_unref = abi.bind("sk_fontmgr_unref", fn (fontmgr: *t.sk_fontmgr_t) callconv(.c) void);
pub const sk_fontmgr_count_families = abi.bind("sk_fontmgr_count_families", fn (fontmgr: *t.sk_fontmgr_t) callconv(.c) c_int);
pub const sk_fontmgr_match_family_style = abi.bind("sk_fontmgr_match_family_style", fn (fontmgr: *t.sk_fontmgr_t, familyName: ?[*:0]const u8, style: *t.sk_fontstyle_t) callconv(.c) ?*t.sk_typeface_t);
pub const sk_fontmgr_match_family_style_character = abi.bind("sk_fontmgr_match_family_style_character", fn (fontmgr: *t.sk_fontmgr_t, familyName: ?[*:0]const u8, style: *t.sk_fontstyle_t, bcp47: ?[*]const [*:0]const u8, bcp47Count: c_int, character: i32) callconv(.c) ?*t.sk_typeface_t);
pub const sk_fontmgr_create_from_data = abi.bind("sk_fontmgr_create_from_data", fn (fontmgr: *t.sk_fontmgr_t, data: *t.sk_data_t, index: c_int) callconv(.c) ?*t.sk_typeface_t);
pub const sk_fontmgr_create_from_file = abi.bind("sk_fontmgr_create_from_file", fn (fontmgr: *t.sk_fontmgr_t, path: [*:0]const u8, index: c_int) callconv(.c) ?*t.sk_typeface_t);

pub const sk_fontstyle_new = abi.bind("sk_fontstyle_new", fn (weight: c_int, width: c_int, slant: t.sk_font_style_slant_t) callconv(.c) ?*t.sk_fontstyle_t);
pub const sk_fontstyle_delete = abi.bind("sk_fontstyle_delete", fn (fs: *t.sk_fontstyle_t) callconv(.c) void);
