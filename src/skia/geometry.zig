//! Geometric primitives (`Point`, `Rect`, `IRect`, `Size`, `ImageInfo`).

const c = @import("c/root.zig");
const graphics = @import("graphics");

pub const Point = c.sk_point_t;
pub const IPoint = c.sk_ipoint_t;
pub const Size = c.sk_size_t;
pub const ISize = c.sk_isize_t;
pub const ClipOp = c.sk_clipop_t;
pub const Rect = graphics.Rect;
pub const IRect = graphics.IRect;

pub const ImageInfo = struct {
    pub fn initN32Premul(width: i32, height: i32) c.sk_imageinfo_t {
        return .{
            .colorspace = null,
            .width = width,
            .height = height,
            .colorType = .rgba_8888,
            .alphaType = .premul,
        };
    }

    pub fn initBgra8888Premul(width: i32, height: i32) c.sk_imageinfo_t {
        return .{
            .colorspace = null,
            .width = width,
            .height = height,
            .colorType = .bgra_8888,
            .alphaType = .premul,
        };
    }
};
