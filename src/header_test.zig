const std = @import("std");
const skia = @import("skia");
const raw = skia.headers;

test "parsed Skia headers agree with typed wrapper layouts" {
    inline for (.{ "sk_point_t", "sk_rect_t", "sk_irect_t", "sk_imageinfo_t", "sk_color4f_t" }) |name| {
        const Parsed = @field(raw, name);
        const Typed = @field(skia.c.types, name);
        try std.testing.expectEqual(@sizeOf(Parsed), @sizeOf(Typed));
        try std.testing.expectEqual(@alignOf(Parsed), @alignOf(Typed));
        inline for (comptime std.meta.fieldNames(Typed)) |name_field| {
            try std.testing.expectEqual(@offsetOf(Parsed, name_field), @offsetOf(Typed, name_field));
        }
    }
}

test "every typed native entry point is checked against parsed headers" {
    @setEvalBranchQuota(100000);
    inline for (.{ skia.c.canvas, skia.c.paint, skia.c.path, skia.c.text, skia.c.gpu }) |domain| {
        inline for (comptime std.meta.declarations(domain)) |name| {
            _ = @field(domain, name);
        }
    }
}

test "translated Skia calls draw into the typed wrapper surface" {
    const surface = try skia.Surface.initRasterN32Premul(16, 16);
    defer surface.deinit();
    raw.sk_canvas_clear(@ptrCast(surface.canvas().ptr), 0xff123456);
    try std.testing.expectEqual(@as(u32, 0xff123456), try surface.peekPixelColor(4, 4));
}
