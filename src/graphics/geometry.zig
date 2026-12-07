//! Pure-Zig backend-neutral 2D geometric primitives binary-compatible with Skia's C-ABI structs.

pub const Point = extern struct {
    x: f32 = 0,
    y: f32 = 0,
};

pub const IPoint = extern struct {
    x: i32 = 0,
    y: i32 = 0,
};

pub const Size2D = extern struct {
    w: f32 = 0,
    h: f32 = 0,
};

pub const ISize = extern struct {
    w: i32 = 0,
    h: i32 = 0,
};

pub const RectData = extern struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
};

pub const IRectData = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
};

pub const Rect = struct {
    pub fn ltrb(left: f32, top: f32, right: f32, bottom: f32) RectData {
        return .{ .left = left, .top = top, .right = right, .bottom = bottom };
    }

    pub fn xywh(x: f32, y: f32, w: f32, h: f32) RectData {
        return .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
    }

    pub fn outset(r: RectData, dx: f32, dy: f32) RectData {
        return .{
            .left = r.left - dx,
            .top = r.top - dy,
            .right = r.right + dx,
            .bottom = r.bottom + dy,
        };
    }

    pub fn inset(r: RectData, dx: f32, dy: f32) RectData {
        const l = r.left + dx;
        const t = r.top + dy;
        return .{
            .left = l,
            .top = t,
            .right = @max(l, r.right - dx),
            .bottom = @max(t, r.bottom - dy),
        };
    }

    pub fn intersect(a: RectData, b: RectData) RectData {
        const l = @max(a.left, b.left);
        const t = @max(a.top, b.top);
        const r = @min(a.right, b.right);
        const bot = @min(a.bottom, b.bottom);
        if (r <= l or bot <= t) return .{ .left = l, .top = t, .right = l, .bottom = t };
        return .{ .left = l, .top = t, .right = r, .bottom = bot };
    }

    pub fn unionRect(a: RectData, b: RectData) RectData {
        return .{
            .left = @min(a.left, b.left),
            .top = @min(a.top, b.top),
            .right = @max(a.right, b.right),
            .bottom = @max(a.bottom, b.bottom),
        };
    }

    pub fn intersects(a: RectData, b: RectData) bool {
        return a.left < b.right and a.right > b.left and a.top < b.bottom and a.bottom > b.top;
    }

    pub fn contains(r: RectData, x: f32, y: f32) bool {
        return x >= r.left and x <= r.right and y >= r.top and y <= r.bottom;
    }

    pub fn width(r: RectData) f32 {
        return @max(0.0, r.right - r.left);
    }

    pub fn height(r: RectData) f32 {
        return @max(0.0, r.bottom - r.top);
    }

    pub fn area(r: RectData) f32 {
        return width(r) * height(r);
    }
};

pub const IRect = struct {
    pub fn ltrb(left: i32, top: i32, right: i32, bottom: i32) IRectData {
        return .{ .left = left, .top = top, .right = right, .bottom = bottom };
    }

    pub fn xywh(x: i32, y: i32, w: i32, h: i32) IRectData {
        return .{ .left = x, .top = y, .right = x + w, .bottom = y + h };
    }
};
