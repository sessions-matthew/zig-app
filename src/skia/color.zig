//! Color utilities and 32-bit ARGB helpers for Skia.

const c = @import("c/root.zig");
const graphics = @import("graphics");

pub const ColorType = c.sk_colortype_t;
pub const AlphaType = c.sk_alphatype_t;
pub const Color4f = c.sk_color4f_t;
pub const Color = graphics.Color;
