//! Skia implementation of `graphics.Painter` (`src/ui/painter_skia.zig`).
//! Delegates text shaping/rendering to `ui.Context.drawTextCached` and `measureTextCached`
//! so `TextCache` (`SkTextBlob` caching) stays active on the Skia backend.

const graphics = @import("graphics");
const root = @import("root.zig");

pub const SkiaPainter = struct {
    uic: ?*root.Context = null,

    pub fn painter(self: *SkiaPainter, uic: *root.Context) graphics.Painter {
        self.uic = uic;
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = graphics.Painter.VTable{
        .save = saveImpl,
        .restore = restoreImpl,
        .restoreToCount = restoreToCountImpl,
        .clipRect = clipRectImpl,
        .clear = clearImpl,
        .fillRect = fillRectImpl,
        .strokeRect = strokeRectImpl,
        .drawLine = drawLineImpl,
        .fillCircle = fillCircleImpl,
        .measureText = measureTextImpl,
        .drawText = drawTextImpl,
    };

    fn getCtx(ptr: *anyopaque) *root.Context {
        const self: *SkiaPainter = @ptrCast(@alignCast(ptr));
        return self.uic.?;
    }

    fn saveImpl(ptr: *anyopaque) i32 {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return 0;
        return uic.canvas.save();
    }

    fn restoreImpl(ptr: *anyopaque) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.canvas.restore();
    }

    fn restoreToCountImpl(ptr: *anyopaque, count: i32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.canvas.restoreToCount(count);
    }

    fn clipRectImpl(ptr: *anyopaque, rect: graphics.RectData) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.canvas.clipRect(rect, .intersect, false);
    }

    fn clearImpl(ptr: *anyopaque, color: u32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.canvas.clear(color);
    }

    fn fillRectImpl(ptr: *anyopaque, rect: graphics.RectData, color: u32, radius: f32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.paint.setStyle(.fill);
        uic.paint.setColor(color);
        if (radius > 0.0) {
            uic.canvas.drawRoundRect(rect, radius, radius, uic.paint);
        } else {
            uic.canvas.drawRect(rect, uic.paint);
        }
    }

    fn strokeRectImpl(ptr: *anyopaque, rect: graphics.RectData, color: u32, width: f32, radius: f32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(width);
        uic.paint.setColor(color);
        if (radius > 0.0) {
            uic.canvas.drawRoundRect(rect, radius, radius, uic.paint);
        } else {
            uic.canvas.drawRect(rect, uic.paint);
        }
    }

    fn drawLineImpl(ptr: *anyopaque, x0: f32, y0: f32, x1: f32, y1: f32, color: u32, width: f32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.paint.setStyle(.stroke);
        uic.paint.setStrokeWidth(width);
        uic.paint.setColor(color);
        uic.canvas.drawLine(x0, y0, x1, y1, uic.paint);
    }

    fn fillCircleImpl(ptr: *anyopaque, cx: f32, cy: f32, radius: f32, color: u32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas) return;
        uic.paint.setStyle(.fill);
        uic.paint.setColor(color);
        uic.canvas.drawCircle(cx, cy, radius, uic.paint);
    }

    fn measureTextImpl(ptr: *anyopaque, role: graphics.FontRole, text: []const u8) f32 {
        const uic = getCtx(ptr);
        if (!uic.has_skia_fonts) {
            return uic.font_sizes.estimateTextWidth(role, text);
        }
        return uic.measureTextCached(uic.fontForRole(role), text);
    }

    fn drawTextImpl(ptr: *anyopaque, role: graphics.FontRole, text: []const u8, x: f32, y: f32, color: u32) void {
        const uic = getCtx(ptr);
        if (!uic.has_canvas or !uic.has_skia_fonts) return;
        uic.paint.setStyle(.fill);
        uic.paint.setColor(color);
        uic.drawTextCached(uic.fontForRole(role), text, x, y);
    }
};
