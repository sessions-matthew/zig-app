//! SkiaSharp C API surface, canvas, image, pixmap, data, and stream functions.

const t = @import("types.zig");
const abi = @import("abi.zig");

// Surface (sk_surface.h)
pub const sk_surface_new_null = abi.bind("sk_surface_new_null", fn (width: c_int, height: c_int) callconv(.c) ?*t.sk_surface_t);
pub const sk_surface_new_raster = abi.bind("sk_surface_new_raster", fn (info: *const t.sk_imageinfo_t, rowBytes: usize, props: ?*const t.sk_surfaceprops_t) callconv(.c) ?*t.sk_surface_t);
pub const sk_surface_new_raster_direct = abi.bind("sk_surface_new_raster_direct", fn (info: *const t.sk_imageinfo_t, pixels: *anyopaque, rowBytes: usize, releaseProc: t.sk_surface_raster_release_proc, context: ?*anyopaque, props: ?*const t.sk_surfaceprops_t) callconv(.c) ?*t.sk_surface_t);
pub const sk_surface_new_render_target = abi.bind("sk_surface_new_render_target", fn (context: *t.gr_recording_context_t, budgeted: bool, cinfo: *const t.sk_imageinfo_t, sampleCount: c_int, origin: t.gr_surfaceorigin_t, props: ?*const t.sk_surfaceprops_t, shouldCreateWithMips: bool) callconv(.c) ?*t.sk_surface_t);
pub const sk_surface_new_backend_render_target = abi.bind("sk_surface_new_backend_render_target", fn (context: *t.gr_recording_context_t, target: *const t.gr_backendrendertarget_t, origin: t.gr_surfaceorigin_t, colorType: t.sk_colortype_t, colorspace: ?*t.sk_colorspace_t, props: ?*const t.sk_surfaceprops_t) callconv(.c) ?*t.sk_surface_t);
pub const sk_surface_new_metal_layer = abi.bind("sk_surface_new_metal_layer", fn (context: *t.gr_recording_context_t, layer: t.gr_mtl_handle_t, origin: t.gr_surfaceorigin_t, sampleCount: c_int, colorType: t.sk_colortype_t, colorspace: ?*t.sk_colorspace_t, props: ?*const t.sk_surfaceprops_t, drawable: *t.gr_mtl_handle_t) callconv(.c) ?*t.sk_surface_t);
pub const sk_surface_unref = abi.bind("sk_surface_unref", fn (surface: *t.sk_surface_t) callconv(.c) void);
pub const sk_surface_get_canvas = abi.bind("sk_surface_get_canvas", fn (surface: *t.sk_surface_t) callconv(.c) *t.sk_canvas_t);
pub const sk_surface_new_image_snapshot = abi.bind("sk_surface_new_image_snapshot", fn (surface: *t.sk_surface_t) callconv(.c) ?*t.sk_image_t);
pub const sk_surface_new_image_snapshot_with_crop = abi.bind("sk_surface_new_image_snapshot_with_crop", fn (surface: *t.sk_surface_t, bounds: *const t.sk_irect_t) callconv(.c) ?*t.sk_image_t);
pub const sk_surface_draw = abi.bind("sk_surface_draw", fn (surface: *t.sk_surface_t, canvas: *t.sk_canvas_t, x: f32, y: f32, paint: ?*const t.sk_paint_t) callconv(.c) void);
pub const sk_surface_draw_with_sampling = abi.bind("sk_surface_draw_with_sampling", fn (surface: *t.sk_surface_t, canvas: *t.sk_canvas_t, x: f32, y: f32, sampling: *const t.sk_sampling_options_t, paint: ?*const t.sk_paint_t) callconv(.c) void);
pub const sk_surface_peek_pixels = abi.bind("sk_surface_peek_pixels", fn (surface: *t.sk_surface_t, pixmap: *t.sk_pixmap_t) callconv(.c) bool);
pub const sk_surface_read_pixels = abi.bind("sk_surface_read_pixels", fn (surface: *t.sk_surface_t, dstInfo: *t.sk_imageinfo_t, dstPixels: *anyopaque, dstRowBytes: usize, srcX: c_int, srcY: c_int) callconv(.c) bool);
pub const sk_surfaceprops_new = abi.bind("sk_surfaceprops_new", fn (flags: u32, geometry: t.sk_pixelgeometry_t) callconv(.c) ?*t.sk_surfaceprops_t);
pub const sk_surfaceprops_delete = abi.bind("sk_surfaceprops_delete", fn (props: *t.sk_surfaceprops_t) callconv(.c) void);

// Canvas (sk_canvas.h)
pub const sk_canvas_destroy = abi.bind("sk_canvas_destroy", fn (canvas: *t.sk_canvas_t) callconv(.c) void);
pub const sk_canvas_clear = abi.bind("sk_canvas_clear", fn (canvas: *t.sk_canvas_t, color: t.sk_color_t) callconv(.c) void);
pub const sk_canvas_clear_color4f = abi.bind("sk_canvas_clear_color4f", fn (canvas: *t.sk_canvas_t, color: t.sk_color4f_t) callconv(.c) void);
pub const sk_canvas_discard = abi.bind("sk_canvas_discard", fn (canvas: *t.sk_canvas_t) callconv(.c) void);
pub const sk_canvas_get_save_count = abi.bind("sk_canvas_get_save_count", fn (canvas: *t.sk_canvas_t) callconv(.c) c_int);
pub const sk_canvas_restore_to_count = abi.bind("sk_canvas_restore_to_count", fn (canvas: *t.sk_canvas_t, saveCount: c_int) callconv(.c) void);
pub const sk_canvas_draw_color = abi.bind("sk_canvas_draw_color", fn (canvas: *t.sk_canvas_t, color: t.sk_color_t, mode: t.sk_blendmode_t) callconv(.c) void);
pub const sk_canvas_draw_color4f = abi.bind("sk_canvas_draw_color4f", fn (canvas: *t.sk_canvas_t, color: t.sk_color4f_t, mode: t.sk_blendmode_t) callconv(.c) void);
pub const sk_canvas_draw_points = abi.bind("sk_canvas_draw_points", fn (canvas: *t.sk_canvas_t, pointMode: t.sk_point_mode_t, count: usize, points: [*]const t.sk_point_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_point = abi.bind("sk_canvas_draw_point", fn (canvas: *t.sk_canvas_t, x: f32, y: f32, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_line = abi.bind("sk_canvas_draw_line", fn (canvas: *t.sk_canvas_t, x0: f32, y0: f32, x1: f32, y1: f32, paint: *t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_simple_text = abi.bind("sk_canvas_draw_simple_text", fn (canvas: *t.sk_canvas_t, text: *const anyopaque, byte_length: usize, encoding: t.sk_text_encoding_t, x: f32, y: f32, font: *const t.sk_font_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_text_blob = abi.bind("sk_canvas_draw_text_blob", fn (canvas: *t.sk_canvas_t, text: *t.sk_textblob_t, x: f32, y: f32, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_reset_matrix = abi.bind("sk_canvas_reset_matrix", fn (canvas: *t.sk_canvas_t) callconv(.c) void);
pub const sk_canvas_set_matrix = abi.bind("sk_canvas_set_matrix", fn (canvas: *t.sk_canvas_t, matrix: *const t.sk_matrix44_t) callconv(.c) void);
pub const sk_canvas_get_matrix = abi.bind("sk_canvas_get_matrix", fn (canvas: *t.sk_canvas_t, matrix: *t.sk_matrix44_t) callconv(.c) void);
pub const sk_canvas_draw_round_rect = abi.bind("sk_canvas_draw_round_rect", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rect_t, rx: f32, ry: f32, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_clip_rect_with_operation = abi.bind("sk_canvas_clip_rect_with_operation", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rect_t, op: t.sk_clipop_t, doAA: bool) callconv(.c) void);
pub const sk_canvas_clip_path_with_operation = abi.bind("sk_canvas_clip_path_with_operation", fn (canvas: *t.sk_canvas_t, path: *const t.sk_path_t, op: t.sk_clipop_t, doAA: bool) callconv(.c) void);
pub const sk_canvas_clip_rrect_with_operation = abi.bind("sk_canvas_clip_rrect_with_operation", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rrect_t, op: t.sk_clipop_t, doAA: bool) callconv(.c) void);
pub const sk_canvas_get_local_clip_bounds = abi.bind("sk_canvas_get_local_clip_bounds", fn (canvas: *t.sk_canvas_t, bounds: *t.sk_rect_t) callconv(.c) bool);
pub const sk_canvas_get_device_clip_bounds = abi.bind("sk_canvas_get_device_clip_bounds", fn (canvas: *t.sk_canvas_t, bounds: *t.sk_irect_t) callconv(.c) bool);
pub const sk_canvas_save = abi.bind("sk_canvas_save", fn (canvas: *t.sk_canvas_t) callconv(.c) c_int);
pub const sk_canvas_save_layer = abi.bind("sk_canvas_save_layer", fn (canvas: *t.sk_canvas_t, rect: ?*const t.sk_rect_t, paint: ?*const t.sk_paint_t) callconv(.c) c_int);
pub const sk_canvas_save_layer_rec = abi.bind("sk_canvas_save_layer_rec", fn (canvas: *t.sk_canvas_t, rec: *const t.sk_canvas_savelayerrec_t) callconv(.c) c_int);
pub const sk_canvas_restore = abi.bind("sk_canvas_restore", fn (canvas: *t.sk_canvas_t) callconv(.c) void);
pub const sk_canvas_translate = abi.bind("sk_canvas_translate", fn (canvas: *t.sk_canvas_t, dx: f32, dy: f32) callconv(.c) void);
pub const sk_canvas_scale = abi.bind("sk_canvas_scale", fn (canvas: *t.sk_canvas_t, sx: f32, sy: f32) callconv(.c) void);
pub const sk_canvas_rotate_degrees = abi.bind("sk_canvas_rotate_degrees", fn (canvas: *t.sk_canvas_t, degrees: f32) callconv(.c) void);
pub const sk_canvas_rotate_radians = abi.bind("sk_canvas_rotate_radians", fn (canvas: *t.sk_canvas_t, radians: f32) callconv(.c) void);
pub const sk_canvas_skew = abi.bind("sk_canvas_skew", fn (canvas: *t.sk_canvas_t, sx: f32, sy: f32) callconv(.c) void);
pub const sk_canvas_concat = abi.bind("sk_canvas_concat", fn (canvas: *t.sk_canvas_t, matrix: *const t.sk_matrix44_t) callconv(.c) void);
pub const sk_canvas_quick_reject = abi.bind("sk_canvas_quick_reject", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rect_t) callconv(.c) bool);
pub const sk_canvas_draw_paint = abi.bind("sk_canvas_draw_paint", fn (canvas: *t.sk_canvas_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_rect = abi.bind("sk_canvas_draw_rect", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rect_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_rrect = abi.bind("sk_canvas_draw_rrect", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rrect_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_circle = abi.bind("sk_canvas_draw_circle", fn (canvas: *t.sk_canvas_t, cx: f32, cy: f32, rad: f32, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_oval = abi.bind("sk_canvas_draw_oval", fn (canvas: *t.sk_canvas_t, rect: *const t.sk_rect_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_path = abi.bind("sk_canvas_draw_path", fn (canvas: *t.sk_canvas_t, path: *const t.sk_path_t, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_image = abi.bind("sk_canvas_draw_image", fn (canvas: *t.sk_canvas_t, image: *const t.sk_image_t, x: f32, y: f32, sampling: *const t.sk_sampling_options_t, paint: ?*const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_image_rect = abi.bind("sk_canvas_draw_image_rect", fn (canvas: *t.sk_canvas_t, image: *const t.sk_image_t, srcR: ?*const t.sk_rect_t, dstR: *const t.sk_rect_t, sampling: *const t.sk_sampling_options_t, paint: ?*const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_arc = abi.bind("sk_canvas_draw_arc", fn (canvas: *t.sk_canvas_t, oval: *const t.sk_rect_t, startAngle: f32, sweepAngle: f32, useCenter: bool, paint: *const t.sk_paint_t) callconv(.c) void);
pub const sk_canvas_draw_drrect = abi.bind("sk_canvas_draw_drrect", fn (canvas: *t.sk_canvas_t, outer: *const t.sk_rrect_t, inner: *const t.sk_rrect_t, paint: *const t.sk_paint_t) callconv(.c) void);

// Image & Pixmap (sk_image.h, sk_pixmap.h)
pub const sk_image_ref = abi.bind("sk_image_ref", fn (image: *const t.sk_image_t) callconv(.c) void);
pub const sk_image_unref = abi.bind("sk_image_unref", fn (image: *const t.sk_image_t) callconv(.c) void);
pub const sk_image_new_raster_copy = abi.bind("sk_image_new_raster_copy", fn (info: *const t.sk_imageinfo_t, pixels: *const anyopaque, rowBytes: usize) callconv(.c) ?*t.sk_image_t);
pub const sk_image_new_raster_copy_with_pixmap = abi.bind("sk_image_new_raster_copy_with_pixmap", fn (pixmap: *const t.sk_pixmap_t) callconv(.c) ?*t.sk_image_t);
pub const sk_image_new_from_encoded = abi.bind("sk_image_new_from_encoded", fn (data: *const t.sk_data_t) callconv(.c) ?*t.sk_image_t);
pub const sk_image_get_width = abi.bind("sk_image_get_width", fn (image: *const t.sk_image_t) callconv(.c) c_int);
pub const sk_image_get_height = abi.bind("sk_image_get_height", fn (image: *const t.sk_image_t) callconv(.c) c_int);
pub const sk_image_get_unique_id = abi.bind("sk_image_get_unique_id", fn (image: *const t.sk_image_t) callconv(.c) u32);
pub const sk_image_get_alpha_type = abi.bind("sk_image_get_alpha_type", fn (image: *const t.sk_image_t) callconv(.c) t.sk_alphatype_t);
pub const sk_image_get_color_type = abi.bind("sk_image_get_color_type", fn (image: *const t.sk_image_t) callconv(.c) t.sk_colortype_t);
pub const sk_image_peek_pixels = abi.bind("sk_image_peek_pixels", fn (image: *const t.sk_image_t, pixmap: *t.sk_pixmap_t) callconv(.c) bool);
pub const sk_image_read_pixels = abi.bind("sk_image_read_pixels", fn (image: *const t.sk_image_t, dstInfo: *const t.sk_imageinfo_t, dstPixels: *anyopaque, dstRowBytes: usize, srcX: c_int, srcY: c_int, cachingHint: t.sk_image_caching_hint_t) callconv(.c) bool);
pub const sk_image_is_lazy_generated = abi.bind("sk_image_is_lazy_generated", fn (image: *const t.sk_image_t) callconv(.c) bool);
pub const sk_image_is_texture_backed = abi.bind("sk_image_is_texture_backed", fn (image: *const t.sk_image_t) callconv(.c) bool);
pub const sk_image_make_non_texture_image = abi.bind("sk_image_make_non_texture_image", fn (image: *const t.sk_image_t) callconv(.c) ?*t.sk_image_t);
pub const sk_image_make_raster_image = abi.bind("sk_image_make_raster_image", fn (image: *const t.sk_image_t) callconv(.c) ?*t.sk_image_t);
pub const sk_image_make_texture_image = abi.bind("sk_image_make_texture_image", fn (image: *const t.sk_image_t, context: *t.gr_direct_context_t, mipmapped: bool, budgeted: bool) callconv(.c) ?*t.sk_image_t);

pub const sk_pixmap_destructor = abi.bind("sk_pixmap_destructor", fn (pixmap: *t.sk_pixmap_t) callconv(.c) void);
pub const sk_pixmap_new = abi.bind("sk_pixmap_new", fn () callconv(.c) ?*t.sk_pixmap_t);
pub const sk_pixmap_new_with_params = abi.bind("sk_pixmap_new_with_params", fn (info: *const t.sk_imageinfo_t, addr: *const anyopaque, rowBytes: usize) callconv(.c) ?*t.sk_pixmap_t);
pub const sk_pixmap_get_info = abi.bind("sk_pixmap_get_info", fn (pixmap: *const t.sk_pixmap_t, info: *t.sk_imageinfo_t) callconv(.c) void);
pub const sk_pixmap_get_row_bytes = abi.bind("sk_pixmap_get_row_bytes", fn (pixmap: *const t.sk_pixmap_t) callconv(.c) usize);
pub const sk_pixmap_get_pixel_color = abi.bind("sk_pixmap_get_pixel_color", fn (pixmap: *const t.sk_pixmap_t, x: c_int, y: c_int) callconv(.c) t.sk_color_t);
pub const sk_pixmap_get_writable_addr = abi.bind("sk_pixmap_get_writable_addr", fn (pixmap: *const t.sk_pixmap_t) callconv(.c) ?*anyopaque);
pub const sk_pngencoder_encode = abi.bind("sk_pngencoder_encode", fn (dst: *t.sk_wstream_t, src: *const t.sk_pixmap_t, options: *const t.sk_pngencoder_options_t) callconv(.c) bool);
pub const sk_jpegencoder_encode = abi.bind("sk_jpegencoder_encode", fn (dst: *t.sk_wstream_t, src: *const t.sk_pixmap_t, options: *const t.sk_jpegencoder_options_t) callconv(.c) bool);
pub const sk_webpencoder_encode = abi.bind("sk_webpencoder_encode", fn (dst: *t.sk_wstream_t, src: *const t.sk_pixmap_t, options: *const t.sk_webpencoder_options_t) callconv(.c) bool);

// Data, Stream & String (sk_data.h, sk_stream.h, sk_string.h)
pub const sk_data_new_empty = abi.bind("sk_data_new_empty", fn () callconv(.c) ?*t.sk_data_t);
pub const sk_data_new_with_copy = abi.bind("sk_data_new_with_copy", fn (src: *const anyopaque, length: usize) callconv(.c) ?*t.sk_data_t);
pub const sk_data_ref = abi.bind("sk_data_ref", fn (data: *const t.sk_data_t) callconv(.c) void);
pub const sk_data_unref = abi.bind("sk_data_unref", fn (data: *const t.sk_data_t) callconv(.c) void);
pub const sk_data_get_size = abi.bind("sk_data_get_size", fn (data: *const t.sk_data_t) callconv(.c) usize);
pub const sk_data_get_data = abi.bind("sk_data_get_data", fn (data: *const t.sk_data_t) callconv(.c) ?*const anyopaque);
pub const sk_data_get_bytes = abi.bind("sk_data_get_bytes", fn (data: *const t.sk_data_t) callconv(.c) ?[*]const u8);
pub const sk_data_new_from_file = abi.bind("sk_data_new_from_file", fn (path: [*:0]const u8) callconv(.c) ?*t.sk_data_t);

pub const sk_dynamicmemorywstream_new = abi.bind("sk_dynamicmemorywstream_new", fn () callconv(.c) ?*t.sk_wstream_dynamicmemorystream_t);
pub const sk_dynamicmemorywstream_detach_as_data = abi.bind("sk_dynamicmemorywstream_detach_as_data", fn (stream: *t.sk_wstream_dynamicmemorystream_t) callconv(.c) ?*t.sk_data_t);
pub const sk_dynamicmemorywstream_destroy = abi.bind("sk_dynamicmemorywstream_destroy", fn (stream: *t.sk_wstream_dynamicmemorystream_t) callconv(.c) void);
pub const sk_filewstream_new = abi.bind("sk_filewstream_new", fn (path: [*:0]const u8) callconv(.c) ?*t.sk_wstream_filestream_t);
pub const sk_filewstream_destroy = abi.bind("sk_filewstream_destroy", fn (stream: *t.sk_wstream_filestream_t) callconv(.c) void);
pub const sk_filewstream_is_valid = abi.bind("sk_filewstream_is_valid", fn (stream: *t.sk_wstream_filestream_t) callconv(.c) bool);

pub const sk_string_new_empty = abi.bind("sk_string_new_empty", fn () callconv(.c) ?*t.sk_string_t);
pub const sk_string_new_with_copy = abi.bind("sk_string_new_with_copy", fn (src: [*]const u8, length: usize) callconv(.c) ?*t.sk_string_t);
pub const sk_string_destructor = abi.bind("sk_string_destructor", fn (str: *const t.sk_string_t) callconv(.c) void);
pub const sk_string_get_size = abi.bind("sk_string_get_size", fn (str: *const t.sk_string_t) callconv(.c) usize);
pub const sk_string_get_c_str = abi.bind("sk_string_get_c_str", fn (str: *const t.sk_string_t) callconv(.c) [*:0]const u8);
