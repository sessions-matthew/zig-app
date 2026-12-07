//! Abstract 2D `Painter` interface and pure-Zig `NullPainter` fallback.

const geom = @import("geometry.zig");
const ux = @import("ux.zig");

pub const RectData = geom.RectData;
pub const FontRole = ux.FontRole;
pub const FontSizes = ux.FontSizes;

pub const Painter = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        save: *const fn (ptr: *anyopaque) i32,
        restore: *const fn (ptr: *anyopaque) void,
        restoreToCount: *const fn (ptr: *anyopaque, count: i32) void,
        clipRect: *const fn (ptr: *anyopaque, rect: RectData) void,
        clear: *const fn (ptr: *anyopaque, color: u32) void,
        fillRect: *const fn (ptr: *anyopaque, rect: RectData, color: u32, radius: f32) void,
        strokeRect: *const fn (ptr: *anyopaque, rect: RectData, color: u32, width: f32, radius: f32) void,
        drawLine: *const fn (ptr: *anyopaque, x0: f32, y0: f32, x1: f32, y1: f32, color: u32, width: f32) void,
        fillCircle: *const fn (ptr: *anyopaque, cx: f32, cy: f32, radius: f32, color: u32) void,
        measureText: *const fn (ptr: *anyopaque, role: FontRole, text: []const u8) f32,
        drawText: *const fn (ptr: *anyopaque, role: FontRole, text: []const u8, x: f32, y: f32, color: u32) void,
    };

    pub inline fn save(self: Painter) i32 {
        return self.vtable.save(self.ptr);
    }

    pub inline fn restore(self: Painter) void {
        self.vtable.restore(self.ptr);
    }

    pub inline fn restoreToCount(self: Painter, count: i32) void {
        self.vtable.restoreToCount(self.ptr, count);
    }

    pub inline fn clipRect(self: Painter, rect: RectData) void {
        self.vtable.clipRect(self.ptr, rect);
    }

    pub inline fn clear(self: Painter, color: u32) void {
        self.vtable.clear(self.ptr, color);
    }

    pub inline fn fillRect(self: Painter, rect: RectData, color: u32, radius: f32) void {
        self.vtable.fillRect(self.ptr, rect, color, radius);
    }

    pub inline fn strokeRect(self: Painter, rect: RectData, color: u32, width: f32, radius: f32) void {
        self.vtable.strokeRect(self.ptr, rect, color, width, radius);
    }

    pub inline fn drawLine(self: Painter, x0: f32, y0: f32, x1: f32, y1: f32, color: u32, width: f32) void {
        self.vtable.drawLine(self.ptr, x0, y0, x1, y1, color, width);
    }

    pub inline fn fillCircle(self: Painter, cx: f32, cy: f32, radius: f32, color: u32) void {
        self.vtable.fillCircle(self.ptr, cx, cy, radius, color);
    }

    pub inline fn measureText(self: Painter, role: FontRole, text: []const u8) f32 {
        return self.vtable.measureText(self.ptr, role, text);
    }

    pub inline fn drawText(self: Painter, role: FontRole, text: []const u8, x: f32, y: f32, color: u32) void {
        self.vtable.drawText(self.ptr, role, text, x, y, color);
    }
};

/// No-op painter with deterministic pure-Zig font advance estimation for headless/native-only frames.
pub const NullPainter = struct {
    font_sizes: FontSizes = .{},
    save_depth: i32 = 0,

    pub fn painter(self: *NullPainter) Painter {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = Painter.VTable{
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

    fn saveImpl(ptr: *anyopaque) i32 {
        const self: *NullPainter = @ptrCast(@alignCast(ptr));
        const prev = self.save_depth;
        self.save_depth += 1;
        return prev;
    }

    fn restoreImpl(ptr: *anyopaque) void {
        const self: *NullPainter = @ptrCast(@alignCast(ptr));
        if (self.save_depth > 0) self.save_depth -= 1;
    }

    fn restoreToCountImpl(ptr: *anyopaque, count: i32) void {
        const self: *NullPainter = @ptrCast(@alignCast(ptr));
        if (count >= 0 and count <= self.save_depth) {
            self.save_depth = count;
        }
    }

    fn clipRectImpl(_: *anyopaque, _: RectData) void {}
    fn clearImpl(_: *anyopaque, _: u32) void {}
    fn fillRectImpl(_: *anyopaque, _: RectData, _: u32, _: f32) void {}
    fn strokeRectImpl(_: *anyopaque, _: RectData, _: u32, _: f32, _: f32) void {}
    fn drawLineImpl(_: *anyopaque, _: f32, _: f32, _: f32, _: f32, _: u32, _: f32) void {}
    fn fillCircleImpl(_: *anyopaque, _: f32, _: f32, _: f32, _: u32) void {}

    fn measureTextImpl(ptr: *anyopaque, role: FontRole, text: []const u8) f32 {
        const self: *const NullPainter = @ptrCast(@alignCast(ptr));
        return self.font_sizes.estimateTextWidth(role, text);
    }

    fn drawTextImpl(_: *anyopaque, _: FontRole, _: []const u8, _: f32, _: f32, _: u32) void {}
};
