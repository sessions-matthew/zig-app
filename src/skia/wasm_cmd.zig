//! Binary Wire Opcodes & Structs for Batched Wasm-Guest Skia Command Streams (`src/skia/wasm_cmd.zig`).
//!
//! Lives in Layer 0 (`src/skia/`) so both the `wasm32-wasi` guest Skia shim (`wasm_guest_skia.zig`)
//! and the native Layer 1 host (`HotWasm` in `src/platform/hot_wasm.zig`) share exact binary
//! serialization layouts with zero upward imports.

const std = @import("std");

pub const SkiaCmdOp = enum(u8) {
    save = 1,
    restore = 2,
    restore_to_count = 3,
    translate = 4,
    scale = 5,
    rotate_deg = 6,
    skew = 7,
    clip_rect = 8,
    clip_path_verbs = 9,
    clear = 10,
    clear_4f = 11,
    draw_rect = 12,
    draw_round_rect = 13,
    draw_circle = 14,
    draw_line = 15,
    draw_path_verbs = 16,
    draw_path_svg = 17,
    draw_text_blob = 18,
    draw_simple_text = 19,
    draw_image = 20,
    draw_image_rect = 21,
    draw_surface = 22,
    clip_path_svg = 23,
};

pub const PathVerb = enum(u8) {
    move = 0,
    line = 1,
    quad = 2,
    cubic = 3,
    close = 4,
    rect = 5,
    rrect = 6,
};

/// Fixed 24-byte POD paint snapshot serialized inline into draw commands.
pub const PackedPaint = extern struct {
    color: u32 = 0xFF000000,
    stroke_width: f32 = 0.0,
    style: u8 = 0, // 0=fill, 1=stroke, 2=stroke_and_fill
    anti_alias: u8 = 1,
    stroke_cap: u8 = 0,
    stroke_join: u8 = 0,
    blend_mode: u8 = 3, // src_over = 3 in SkiaSharp
    _pad: [3]u8 = @splat(0),
    shader_handle: u32 = 0,
    _reserved: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(PackedPaint) == 24);
}
