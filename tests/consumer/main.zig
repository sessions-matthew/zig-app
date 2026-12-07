const std = @import("std");
const app = @import("zig_app");

pub fn main() !void {
    // Exercise both a header-generated native function and zig-high from a
    // different build root, including the runtime library search path.
    const surface = try app.skia.Surface.initRasterN32Premul(8, 8);
    defer surface.deinit();
    app.skia.headers.sk_canvas_clear(@ptrCast(surface.canvas().ptr), 0xffabcdef);
    if (try surface.peekPixelColor(2, 2) != 0xffabcdef) return error.BadPixel;
    const value = app.op.mul(@as(i32, 3)).call(@as(i32, 7));
    try std.testing.expectEqual(@as(i32, 21), value);
}
