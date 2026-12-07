//! Unified C-ABI bindings for SkiaSharp (`libSkiaSharp`), split by domain.
//! Native functions are parsed by translate-c and adapted through abi.zig.

const builtin = @import("builtin");
const is_wasi_guest = (builtin.os.tag == .wasi);
const guest_skia = @import("../wasm_guest_skia.zig");

pub const types = @import("types.zig");
pub const canvas = @import("canvas.zig");
pub const paint = @import("paint.zig");
pub const path = @import("path.zig");
pub const text = @import("text.zig");
pub const gpu = @import("gpu.zig");

// Opaque handles, structs & enums
pub const sk_refcnt_t = types.sk_refcnt_t;
pub const sk_nvrefcnt_t = types.sk_nvrefcnt_t;
pub const sk_flattenable_t = types.sk_flattenable_t;
pub const sk_surfaceprops_t = types.sk_surfaceprops_t;
pub const sk_canvas_t = types.sk_canvas_t;
pub const sk_nodraw_canvas_t = types.sk_nodraw_canvas_t;
pub const sk_nway_canvas_t = types.sk_nway_canvas_t;
pub const sk_overdraw_canvas_t = types.sk_overdraw_canvas_t;
pub const sk_data_t = types.sk_data_t;
pub const sk_drawable_t = types.sk_drawable_t;
pub const sk_image_t = types.sk_image_t;
pub const sk_maskfilter_t = types.sk_maskfilter_t;
pub const sk_paint_t = types.sk_paint_t;
pub const sk_font_t = types.sk_font_t;
pub const sk_path_t = types.sk_path_t;
pub const sk_pathbuilder_t = types.sk_pathbuilder_t;
pub const sk_picture_t = types.sk_picture_t;
pub const sk_picture_recorder_t = types.sk_picture_recorder_t;
pub const sk_bbh_factory_t = types.sk_bbh_factory_t;
pub const sk_rtree_factory_t = types.sk_rtree_factory_t;
pub const sk_shader_t = types.sk_shader_t;
pub const sk_surface_t = types.sk_surface_t;
pub const sk_region_t = types.sk_region_t;
pub const sk_region_iterator_t = types.sk_region_iterator_t;
pub const sk_region_cliperator_t = types.sk_region_cliperator_t;
pub const sk_region_spanerator_t = types.sk_region_spanerator_t;
pub const sk_string_t = types.sk_string_t;
pub const sk_bitmap_t = types.sk_bitmap_t;
pub const sk_pixmap_t = types.sk_pixmap_t;
pub const sk_colorfilter_t = types.sk_colorfilter_t;
pub const sk_imagefilter_t = types.sk_imagefilter_t;
pub const sk_blender_t = types.sk_blender_t;
pub const sk_typeface_t = types.sk_typeface_t;
pub const sk_fontmgr_t = types.sk_fontmgr_t;
pub const sk_fontstyle_t = types.sk_fontstyle_t;
pub const sk_fontstyleset_t = types.sk_fontstyleset_t;
pub const sk_codec_t = types.sk_codec_t;
pub const sk_colorspace_t = types.sk_colorspace_t;
pub const sk_stream_t = types.sk_stream_t;
pub const sk_stream_filestream_t = types.sk_stream_filestream_t;
pub const sk_stream_asset_t = types.sk_stream_asset_t;
pub const sk_stream_memorystream_t = types.sk_stream_memorystream_t;
pub const sk_stream_streamrewindable_t = types.sk_stream_streamrewindable_t;
pub const sk_wstream_t = types.sk_wstream_t;
pub const sk_wstream_filestream_t = types.sk_wstream_filestream_t;
pub const sk_wstream_dynamicmemorystream_t = types.sk_wstream_dynamicmemorystream_t;
pub const sk_document_t = types.sk_document_t;
pub const sk_path_iterator_t = types.sk_path_iterator_t;
pub const sk_path_rawiterator_t = types.sk_path_rawiterator_t;
pub const sk_path_effect_t = types.sk_path_effect_t;
pub const sk_opbuilder_t = types.sk_opbuilder_t;
pub const sk_pathmeasure_t = types.sk_pathmeasure_t;
pub const sk_rrect_t = types.sk_rrect_t;
pub const sk_textblob_t = types.sk_textblob_t;
pub const sk_textblob_builder_t = types.sk_textblob_builder_t;
pub const sk_runtimeeffect_t = types.sk_runtimeeffect_t;
pub const sk_vertices_t = types.sk_vertices_t;
pub const gr_direct_context_t = types.gr_direct_context_t;
pub const gr_recording_context_t = types.gr_recording_context_t;
pub const gr_backendrendertarget_t = types.gr_backendrendertarget_t;
pub const gr_backendtexture_t = types.gr_backendtexture_t;
pub const gr_glinterface_t = types.gr_glinterface_t;

pub const sk_color_t = types.sk_color_t;
pub const sk_pmcolor_t = types.sk_pmcolor_t;
pub const sk_font_table_tag_t = types.sk_font_table_tag_t;
pub const gr_mtl_handle_t = types.gr_mtl_handle_t;
pub const sk_color4f_t = types.sk_color4f_t;
pub const sk_point_t = types.sk_point_t;
pub const sk_vector_t = types.sk_vector_t;
pub const sk_point3_t = types.sk_point3_t;
pub const sk_ipoint_t = types.sk_ipoint_t;
pub const sk_size_t = types.sk_size_t;
pub const sk_isize_t = types.sk_isize_t;
pub const sk_irect_t = types.sk_irect_t;
pub const sk_rect_t = types.sk_rect_t;
pub const sk_matrix_t = types.sk_matrix_t;
pub const sk_matrix44_t = types.sk_matrix44_t;
pub const sk_imageinfo_t = types.sk_imageinfo_t;
pub const sk_cubic_resampler_t = types.sk_cubic_resampler_t;
pub const sk_sampling_options_t = types.sk_sampling_options_t;
pub const sk_fontmetrics_t = types.sk_fontmetrics_t;
pub const sk_pngencoder_options_t = types.sk_pngencoder_options_t;
pub const sk_jpegencoder_options_t = types.sk_jpegencoder_options_t;
pub const sk_webpencoder_options_t = types.sk_webpencoder_options_t;
pub const sk_canvas_savelayerrec_t = types.sk_canvas_savelayerrec_t;
pub const sk_textblob_builder_runbuffer_t = types.sk_textblob_builder_runbuffer_t;

pub const sk_colortype_t = types.sk_colortype_t;
pub const sk_alphatype_t = types.sk_alphatype_t;
pub const sk_pixelgeometry_t = types.sk_pixelgeometry_t;
pub const sk_blendmode_t = types.sk_blendmode_t;
pub const sk_point_mode_t = types.sk_point_mode_t;
pub const sk_text_align_t = types.sk_text_align_t;
pub const sk_text_encoding_t = types.sk_text_encoding_t;
pub const sk_path_filltype_t = types.sk_path_filltype_t;
pub const sk_font_style_slant_t = types.sk_font_style_slant_t;
pub const sk_clipop_t = types.sk_clipop_t;
pub const sk_stroke_cap_t = types.sk_stroke_cap_t;
pub const sk_stroke_join_t = types.sk_stroke_join_t;
pub const sk_shader_tilemode_t = types.sk_shader_tilemode_t;
pub const sk_blurstyle_t = types.sk_blurstyle_t;
pub const sk_path_direction_t = types.sk_path_direction_t;
pub const sk_path_arc_size_t = types.sk_path_arc_size_t;
pub const sk_paint_style_t = types.sk_paint_style_t;
pub const sk_font_hinting_t = types.sk_font_hinting_t;
pub const sk_font_edging_t = types.sk_font_edging_t;
pub const sk_filter_mode_t = types.sk_filter_mode_t;
pub const sk_mipmap_mode_t = types.sk_mipmap_mode_t;
pub const sk_path_add_mode_t = types.sk_path_add_mode_t;
pub const sk_pathop_t = types.sk_pathop_t;
pub const sk_pngencoder_filterflags_t = types.sk_pngencoder_filterflags_t;
pub const sk_jpegencoder_downsample_t = types.sk_jpegencoder_downsample_t;
pub const sk_jpegencoder_alphaoption_t = types.sk_jpegencoder_alphaoption_t;
pub const sk_webpencoder_compression_t = types.sk_webpencoder_compression_t;
pub const sk_rrect_type_t = types.sk_rrect_type_t;
pub const sk_rrect_corner_t = types.sk_rrect_corner_t;
pub const sk_image_caching_hint_t = types.sk_image_caching_hint_t;
pub const gr_surfaceorigin_t = types.gr_surfaceorigin_t;
pub const sk_surface_raster_release_proc = types.sk_surface_raster_release_proc;
pub const sk_data_release_proc = types.sk_data_release_proc;
pub const sk_image_raster_release_proc = types.sk_image_raster_release_proc;

// Surface, Canvas, Image, Pixmap, Data, Stream & String functions
pub const sk_surface_new_null = canvas.sk_surface_new_null;
pub const sk_surface_new_raster = canvas.sk_surface_new_raster;
pub const sk_surface_new_raster_direct = canvas.sk_surface_new_raster_direct;
pub const sk_surface_new_render_target = canvas.sk_surface_new_render_target;
pub const sk_surface_new_backend_render_target = canvas.sk_surface_new_backend_render_target;
pub const sk_surface_new_metal_layer = canvas.sk_surface_new_metal_layer;
pub const sk_surface_unref = canvas.sk_surface_unref;
pub const sk_surface_get_canvas = canvas.sk_surface_get_canvas;
pub const sk_surface_new_image_snapshot = canvas.sk_surface_new_image_snapshot;
pub const sk_surface_new_image_snapshot_with_crop = canvas.sk_surface_new_image_snapshot_with_crop;
pub const sk_surface_draw = canvas.sk_surface_draw;
pub const sk_surface_draw_with_sampling = canvas.sk_surface_draw_with_sampling;
pub const sk_surface_peek_pixels = canvas.sk_surface_peek_pixels;
pub const sk_surface_read_pixels = canvas.sk_surface_read_pixels;
pub const sk_surfaceprops_new = canvas.sk_surfaceprops_new;
pub const sk_surfaceprops_delete = canvas.sk_surfaceprops_delete;

pub const sk_canvas_destroy = canvas.sk_canvas_destroy;
pub const sk_canvas_clear = canvas.sk_canvas_clear;
pub const sk_canvas_clear_color4f = canvas.sk_canvas_clear_color4f;
pub const sk_canvas_discard = canvas.sk_canvas_discard;
pub const sk_canvas_get_save_count = canvas.sk_canvas_get_save_count;
pub const sk_canvas_restore_to_count = canvas.sk_canvas_restore_to_count;
pub const sk_canvas_draw_color = canvas.sk_canvas_draw_color;
pub const sk_canvas_draw_color4f = canvas.sk_canvas_draw_color4f;
pub const sk_canvas_draw_points = canvas.sk_canvas_draw_points;
pub const sk_canvas_draw_point = canvas.sk_canvas_draw_point;
pub const sk_canvas_draw_line = canvas.sk_canvas_draw_line;
pub const sk_canvas_draw_simple_text = canvas.sk_canvas_draw_simple_text;
pub const sk_canvas_draw_text_blob = canvas.sk_canvas_draw_text_blob;
pub const sk_canvas_reset_matrix = canvas.sk_canvas_reset_matrix;
pub const sk_canvas_set_matrix = canvas.sk_canvas_set_matrix;
pub const sk_canvas_get_matrix = canvas.sk_canvas_get_matrix;
pub const sk_canvas_draw_round_rect = canvas.sk_canvas_draw_round_rect;
pub const sk_canvas_clip_rect_with_operation = canvas.sk_canvas_clip_rect_with_operation;
pub const sk_canvas_clip_path_with_operation = canvas.sk_canvas_clip_path_with_operation;
pub const sk_canvas_clip_rrect_with_operation = canvas.sk_canvas_clip_rrect_with_operation;
pub const sk_canvas_get_local_clip_bounds = canvas.sk_canvas_get_local_clip_bounds;
pub const sk_canvas_get_device_clip_bounds = canvas.sk_canvas_get_device_clip_bounds;
pub const sk_canvas_save = if (is_wasi_guest) struct {
    pub fn f(ptr: *types.sk_canvas_t) callconv(.c) c_int {
        return (guest_skia.Canvas{ .ptr = ptr }).save();
    }
}.f else canvas.sk_canvas_save;
pub const sk_canvas_save_layer = canvas.sk_canvas_save_layer;
pub const sk_canvas_save_layer_rec = canvas.sk_canvas_save_layer_rec;
pub const sk_canvas_restore = if (is_wasi_guest) struct {
    pub fn f(ptr: *types.sk_canvas_t) callconv(.c) void {
        (guest_skia.Canvas{ .ptr = ptr }).restore();
    }
}.f else canvas.sk_canvas_restore;
pub const sk_canvas_translate = if (is_wasi_guest) struct {
    pub fn f(ptr: *types.sk_canvas_t, dx: f32, dy: f32) callconv(.c) void {
        (guest_skia.Canvas{ .ptr = ptr }).translate(dx, dy);
    }
}.f else canvas.sk_canvas_translate;
pub const sk_canvas_scale = if (is_wasi_guest) struct {
    pub fn f(ptr: *types.sk_canvas_t, sx: f32, sy: f32) callconv(.c) void {
        (guest_skia.Canvas{ .ptr = ptr }).scale(sx, sy);
    }
}.f else canvas.sk_canvas_scale;
pub const sk_canvas_rotate_degrees = canvas.sk_canvas_rotate_degrees;
pub const sk_canvas_rotate_radians = canvas.sk_canvas_rotate_radians;
pub const sk_canvas_skew = canvas.sk_canvas_skew;
pub const sk_canvas_concat = canvas.sk_canvas_concat;
pub const sk_canvas_quick_reject = canvas.sk_canvas_quick_reject;
pub const sk_canvas_draw_paint = canvas.sk_canvas_draw_paint;
pub const sk_canvas_draw_rect = canvas.sk_canvas_draw_rect;
pub const sk_canvas_draw_rrect = canvas.sk_canvas_draw_rrect;
pub const sk_canvas_draw_circle = canvas.sk_canvas_draw_circle;
pub const sk_canvas_draw_oval = canvas.sk_canvas_draw_oval;
pub const sk_canvas_draw_path = canvas.sk_canvas_draw_path;
pub const sk_canvas_draw_image = canvas.sk_canvas_draw_image;
pub const sk_canvas_draw_image_rect = canvas.sk_canvas_draw_image_rect;
pub const sk_canvas_draw_arc = canvas.sk_canvas_draw_arc;
pub const sk_canvas_draw_drrect = canvas.sk_canvas_draw_drrect;

pub const sk_image_ref = canvas.sk_image_ref;
pub const sk_image_unref = canvas.sk_image_unref;
pub const sk_image_new_raster_copy = canvas.sk_image_new_raster_copy;
pub const sk_image_new_raster_copy_with_pixmap = canvas.sk_image_new_raster_copy_with_pixmap;
pub const sk_image_new_from_encoded = canvas.sk_image_new_from_encoded;
pub const sk_image_get_width = canvas.sk_image_get_width;
pub const sk_image_get_height = canvas.sk_image_get_height;
pub const sk_image_get_unique_id = canvas.sk_image_get_unique_id;
pub const sk_image_get_alpha_type = canvas.sk_image_get_alpha_type;
pub const sk_image_get_color_type = canvas.sk_image_get_color_type;
pub const sk_image_peek_pixels = canvas.sk_image_peek_pixels;
pub const sk_image_read_pixels = canvas.sk_image_read_pixels;
pub const sk_image_is_lazy_generated = canvas.sk_image_is_lazy_generated;
pub const sk_image_is_texture_backed = canvas.sk_image_is_texture_backed;
pub const sk_image_make_non_texture_image = canvas.sk_image_make_non_texture_image;
pub const sk_image_make_raster_image = canvas.sk_image_make_raster_image;
pub const sk_image_make_texture_image = canvas.sk_image_make_texture_image;

pub const sk_pixmap_destructor = canvas.sk_pixmap_destructor;
pub const sk_pixmap_new = canvas.sk_pixmap_new;
pub const sk_pixmap_new_with_params = canvas.sk_pixmap_new_with_params;
pub const sk_pixmap_get_info = canvas.sk_pixmap_get_info;
pub const sk_pixmap_get_row_bytes = canvas.sk_pixmap_get_row_bytes;
pub const sk_pixmap_get_pixel_color = canvas.sk_pixmap_get_pixel_color;
pub const sk_pixmap_get_writable_addr = canvas.sk_pixmap_get_writable_addr;
pub const sk_pngencoder_encode = canvas.sk_pngencoder_encode;
pub const sk_jpegencoder_encode = canvas.sk_jpegencoder_encode;
pub const sk_webpencoder_encode = canvas.sk_webpencoder_encode;

pub const sk_data_new_empty = canvas.sk_data_new_empty;
pub const sk_data_new_with_copy = canvas.sk_data_new_with_copy;
pub const sk_data_ref = canvas.sk_data_ref;
pub const sk_data_unref = canvas.sk_data_unref;
pub const sk_data_get_size = canvas.sk_data_get_size;
pub const sk_data_get_data = canvas.sk_data_get_data;
pub const sk_data_get_bytes = canvas.sk_data_get_bytes;
pub const sk_data_new_from_file = canvas.sk_data_new_from_file;

pub const sk_dynamicmemorywstream_new = canvas.sk_dynamicmemorywstream_new;
pub const sk_dynamicmemorywstream_detach_as_data = canvas.sk_dynamicmemorywstream_detach_as_data;
pub const sk_dynamicmemorywstream_destroy = canvas.sk_dynamicmemorywstream_destroy;
pub const sk_filewstream_new = canvas.sk_filewstream_new;
pub const sk_filewstream_destroy = canvas.sk_filewstream_destroy;
pub const sk_filewstream_is_valid = canvas.sk_filewstream_is_valid;

pub const sk_string_new_empty = canvas.sk_string_new_empty;
pub const sk_string_new_with_copy = canvas.sk_string_new_with_copy;
pub const sk_string_destructor = canvas.sk_string_destructor;
pub const sk_string_get_size = canvas.sk_string_get_size;
pub const sk_string_get_c_str = canvas.sk_string_get_c_str;

// Paint & Shader functions
pub const sk_paint_new = paint.sk_paint_new;
pub const sk_paint_clone = paint.sk_paint_clone;
pub const sk_paint_delete = paint.sk_paint_delete;
pub const sk_paint_reset = paint.sk_paint_reset;
pub const sk_paint_is_antialias = paint.sk_paint_is_antialias;
pub const sk_paint_set_antialias = paint.sk_paint_set_antialias;
pub const sk_paint_get_color = paint.sk_paint_get_color;
pub const sk_paint_get_color4f = paint.sk_paint_get_color4f;
pub const sk_paint_set_color = paint.sk_paint_set_color;
pub const sk_paint_set_color4f = paint.sk_paint_set_color4f;
pub const sk_paint_get_style = paint.sk_paint_get_style;
pub const sk_paint_set_style = paint.sk_paint_set_style;
pub const sk_paint_get_stroke_width = paint.sk_paint_get_stroke_width;
pub const sk_paint_set_stroke_width = paint.sk_paint_set_stroke_width;
pub const sk_paint_get_stroke_miter = paint.sk_paint_get_stroke_miter;
pub const sk_paint_set_stroke_miter = paint.sk_paint_set_stroke_miter;
pub const sk_paint_get_stroke_cap = paint.sk_paint_get_stroke_cap;
pub const sk_paint_set_stroke_cap = paint.sk_paint_set_stroke_cap;
pub const sk_paint_get_stroke_join = paint.sk_paint_get_stroke_join;
pub const sk_paint_set_stroke_join = paint.sk_paint_set_stroke_join;
pub const sk_paint_set_shader = paint.sk_paint_set_shader;
pub const sk_paint_get_shader = paint.sk_paint_get_shader;
pub const sk_paint_set_maskfilter = paint.sk_paint_set_maskfilter;
pub const sk_paint_get_maskfilter = paint.sk_paint_get_maskfilter;
pub const sk_paint_set_blendmode = paint.sk_paint_set_blendmode;
pub const sk_paint_get_blendmode = paint.sk_paint_get_blendmode;
pub const sk_paint_is_dither = paint.sk_paint_is_dither;
pub const sk_paint_set_dither = paint.sk_paint_set_dither;
pub const sk_paint_set_colorfilter = paint.sk_paint_set_colorfilter;
pub const sk_paint_get_colorfilter = paint.sk_paint_get_colorfilter;
pub const sk_colorfilter_new_mode = paint.sk_colorfilter_new_mode;
pub const sk_colorfilter_unref = paint.sk_colorfilter_unref;
pub const sk_paint_set_imagefilter = paint.sk_paint_set_imagefilter;
pub const sk_paint_get_imagefilter = paint.sk_paint_get_imagefilter;
pub const sk_paint_set_path_effect = paint.sk_paint_set_path_effect;
pub const sk_paint_get_path_effect = paint.sk_paint_get_path_effect;

pub const sk_shader_ref = paint.sk_shader_ref;
pub const sk_shader_unref = paint.sk_shader_unref;
pub const sk_shader_new_linear_gradient = paint.sk_shader_new_linear_gradient;
pub const sk_shader_new_radial_gradient = paint.sk_shader_new_radial_gradient;

// Path, PathBuilder & RRect functions
pub const sk_path_new = path.sk_path_new;
pub const sk_path_delete = path.sk_path_delete;
pub const sk_path_clone = path.sk_path_clone;
pub const sk_path_get_bounds = path.sk_path_get_bounds;
pub const sk_path_compute_tight_bounds = path.sk_path_compute_tight_bounds;
pub const sk_path_get_filltype = path.sk_path_get_filltype;
pub const sk_path_set_filltype = path.sk_path_set_filltype;
pub const sk_path_transform = path.sk_path_transform;
pub const sk_path_reset = path.sk_path_reset;
pub const sk_path_rewind = path.sk_path_rewind;
pub const sk_path_count_points = path.sk_path_count_points;
pub const sk_path_count_verbs = path.sk_path_count_verbs;
pub const sk_path_contains = path.sk_path_contains;
pub const sk_path_parse_svg_string = path.sk_path_parse_svg_string;
pub const sk_path_to_svg_string = path.sk_path_to_svg_string;
pub const sk_pathop_op = path.sk_pathop_op;
pub const sk_pathop_simplify = path.sk_pathop_simplify;

pub const sk_pathbuilder_new = path.sk_pathbuilder_new;
pub const sk_pathbuilder_new_from_path = path.sk_pathbuilder_new_from_path;
pub const sk_pathbuilder_delete = path.sk_pathbuilder_delete;
pub const sk_pathbuilder_move_to = path.sk_pathbuilder_move_to;
pub const sk_pathbuilder_line_to = path.sk_pathbuilder_line_to;
pub const sk_pathbuilder_quad_to = path.sk_pathbuilder_quad_to;
pub const sk_pathbuilder_conic_to = path.sk_pathbuilder_conic_to;
pub const sk_pathbuilder_cubic_to = path.sk_pathbuilder_cubic_to;
pub const sk_pathbuilder_arc_to = path.sk_pathbuilder_arc_to;
pub const sk_pathbuilder_arc_to_with_oval = path.sk_pathbuilder_arc_to_with_oval;
pub const sk_pathbuilder_arc_to_with_points = path.sk_pathbuilder_arc_to_with_points;
pub const sk_pathbuilder_close = path.sk_pathbuilder_close;
pub const sk_pathbuilder_rmove_to = path.sk_pathbuilder_rmove_to;
pub const sk_pathbuilder_rline_to = path.sk_pathbuilder_rline_to;
pub const sk_pathbuilder_rquad_to = path.sk_pathbuilder_rquad_to;
pub const sk_pathbuilder_rconic_to = path.sk_pathbuilder_rconic_to;
pub const sk_pathbuilder_rcubic_to = path.sk_pathbuilder_rcubic_to;
pub const sk_pathbuilder_add_rect = path.sk_pathbuilder_add_rect;
pub const sk_pathbuilder_add_rrect = path.sk_pathbuilder_add_rrect;
pub const sk_pathbuilder_add_rounded_rect = if (is_wasi_guest) struct {
    pub fn f(builder: *types.sk_pathbuilder_t, rect: *const types.sk_rect_t, rx: f32, ry: f32, _: types.sk_path_direction_t) callconv(.c) void {
        (guest_skia.PathBuilder{ .ptr = builder }).addRoundedRect(rect.*, rx, ry);
    }
}.f else path.sk_pathbuilder_add_rounded_rect;
pub const sk_pathbuilder_add_oval = path.sk_pathbuilder_add_oval;
pub const sk_pathbuilder_add_circle = path.sk_pathbuilder_add_circle;
pub const sk_pathbuilder_add_arc = path.sk_pathbuilder_add_arc;
pub const sk_pathbuilder_add_poly = path.sk_pathbuilder_add_poly;
pub const sk_pathbuilder_add_path = path.sk_pathbuilder_add_path;
pub const sk_pathbuilder_set_filltype = path.sk_pathbuilder_set_filltype;
pub const sk_pathbuilder_get_filltype = path.sk_pathbuilder_get_filltype;
pub const sk_pathbuilder_reset = path.sk_pathbuilder_reset;
pub const sk_pathbuilder_detach_path = path.sk_pathbuilder_detach_path;
pub const sk_pathbuilder_snapshot_path = path.sk_pathbuilder_snapshot_path;

pub const sk_rrect_new = path.sk_rrect_new;
pub const sk_rrect_new_copy = path.sk_rrect_new_copy;
pub const sk_rrect_delete = path.sk_rrect_delete;
pub const sk_rrect_get_type = path.sk_rrect_get_type;
pub const sk_rrect_get_rect = path.sk_rrect_get_rect;
pub const sk_rrect_get_radii = path.sk_rrect_get_radii;
pub const sk_rrect_get_width = path.sk_rrect_get_width;
pub const sk_rrect_get_height = path.sk_rrect_get_height;
pub const sk_rrect_set_empty = path.sk_rrect_set_empty;
pub const sk_rrect_set_rect = path.sk_rrect_set_rect;
pub const sk_rrect_set_oval = path.sk_rrect_set_oval;
pub const sk_rrect_set_rect_xy = path.sk_rrect_set_rect_xy;
pub const sk_rrect_set_rect_radii = path.sk_rrect_set_rect_radii;
pub const sk_rrect_inset = path.sk_rrect_inset;
pub const sk_rrect_outset = path.sk_rrect_outset;
pub const sk_rrect_offset = path.sk_rrect_offset;

// Text, Font, Typeface, FontMgr & TextBlob functions
pub const sk_font_new_with_values = text.sk_font_new_with_values;
pub const sk_font_delete = text.sk_font_delete;
pub const sk_font_set_subpixel = text.sk_font_set_subpixel;
pub const sk_font_is_subpixel = text.sk_font_is_subpixel;
pub const sk_font_get_edging = text.sk_font_get_edging;
pub const sk_font_set_edging = text.sk_font_set_edging;
pub const sk_font_get_hinting = text.sk_font_get_hinting;
pub const sk_font_set_hinting = text.sk_font_set_hinting;
pub const sk_font_get_size = text.sk_font_get_size;
pub const sk_font_set_size = text.sk_font_set_size;
pub const sk_font_get_typeface = text.sk_font_get_typeface;
pub const sk_font_set_typeface = text.sk_font_set_typeface;
pub const sk_font_measure_text = text.sk_font_measure_text;
pub const sk_font_get_metrics = text.sk_font_get_metrics;
pub const sk_font_text_to_glyphs = text.sk_font_text_to_glyphs;
pub const sk_font_unichar_to_glyph = text.sk_font_unichar_to_glyph;
pub const sk_font_unichars_to_glyphs = text.sk_font_unichars_to_glyphs;
pub const sk_font_get_widths_bounds = text.sk_font_get_widths_bounds;
pub const sk_font_get_xpos = text.sk_font_get_xpos;
pub const sk_font_set_embedded_bitmaps = text.sk_font_set_embedded_bitmaps;

pub const sk_textblob_ref = text.sk_textblob_ref;
pub const sk_textblob_unref = text.sk_textblob_unref;
pub const sk_textblob_builder_new = text.sk_textblob_builder_new;
pub const sk_textblob_builder_delete = text.sk_textblob_builder_delete;
pub const sk_textblob_builder_make = text.sk_textblob_builder_make;
pub const sk_textblob_builder_alloc_run_pos_h = text.sk_textblob_builder_alloc_run_pos_h;

pub const sk_typeface_unref = text.sk_typeface_unref;
pub const sk_typeface_create_empty = text.sk_typeface_create_empty;
pub const sk_typeface_get_family_name = text.sk_typeface_get_family_name;
pub const sk_typeface_get_units_per_em = text.sk_typeface_get_units_per_em;
pub const sk_typeface_unichar_to_glyph = text.sk_typeface_unichar_to_glyph;

pub const sk_fontmgr_create_default = text.sk_fontmgr_create_default;
pub const sk_fontmgr_unref = text.sk_fontmgr_unref;
pub const sk_fontmgr_count_families = text.sk_fontmgr_count_families;
pub const sk_fontmgr_match_family_style = text.sk_fontmgr_match_family_style;
pub const sk_fontmgr_match_family_style_character = text.sk_fontmgr_match_family_style_character;
pub const sk_fontmgr_create_from_data = text.sk_fontmgr_create_from_data;
pub const sk_fontmgr_create_from_file = text.sk_fontmgr_create_from_file;

pub const sk_fontstyle_new = text.sk_fontstyle_new;
pub const sk_fontstyle_delete = text.sk_fontstyle_delete;

// GPU DirectContext functions
pub const gr_recording_context_unref = gpu.gr_recording_context_unref;
pub const gr_direct_context_make_metal = gpu.gr_direct_context_make_metal;
pub const gr_direct_context_make_gl = gpu.gr_direct_context_make_gl;
pub const gr_gl_framebufferinfo_t = gpu.gr_gl_framebufferinfo_t;
pub const gr_backendrendertarget_new_gl = gpu.gr_backendrendertarget_new_gl;
pub const gr_backendrendertarget_delete = gpu.gr_backendrendertarget_delete;
pub const gr_direct_context_flush = gpu.gr_direct_context_flush;
pub const gr_direct_context_submit = gpu.gr_direct_context_submit;
pub const gr_direct_context_flush_and_submit = gpu.gr_direct_context_flush_and_submit;
pub const gr_direct_context_flush_surface = gpu.gr_direct_context_flush_surface;
pub const gr_direct_context_set_resource_cache_limit = gpu.gr_direct_context_set_resource_cache_limit;
pub const gr_direct_context_get_resource_cache_usage = gpu.gr_direct_context_get_resource_cache_usage;
pub const gr_direct_context_purge_unlocked_resources = gpu.gr_direct_context_purge_unlocked_resources;
pub const gr_direct_context_perform_deferred_cleanup = gpu.gr_direct_context_perform_deferred_cleanup;
pub const gr_direct_context_free_gpu_resources = gpu.gr_direct_context_free_gpu_resources;
pub const gr_direct_context_reset_context = gpu.gr_direct_context_reset_context;
pub const gr_direct_context_release_resources_and_abandon_context = gpu.gr_direct_context_release_resources_and_abandon_context;
