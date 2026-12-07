//! Idiomatic wrappers for `Path` and `PathBuilder`.

const c = @import("c/root.zig");
const root = @import("root.zig");
const Error = root.Error;

pub const PathDirection = c.sk_path_direction_t;
pub const PathFillType = c.sk_path_filltype_t;

const guest = @import("wasm_guest_skia.zig");

const NativePath = struct {
    ptr: *c.sk_path_t,

    pub fn init() Error!NativePath {
        const ptr = c.sk_path_new() orelse return Error.OutOfMemory;
        return .{ .ptr = ptr };
    }

    pub fn deinit(self: NativePath) void {
        c.sk_path_delete(self.ptr);
    }

    pub fn bounds(self: NativePath) c.sk_rect_t {
        var r: c.sk_rect_t = undefined;
        c.sk_path_get_bounds(self.ptr, &r);
        return r;
    }

    pub fn contains(self: NativePath, x: f32, y: f32) bool {
        return c.sk_path_contains(self.ptr, x, y);
    }

    pub fn parseSvg(self: NativePath, svg_z: [*:0]const u8) bool {
        return c.sk_path_parse_svg_string(self.ptr, svg_z);
    }
};

const NativePathBuilder = struct {
    ptr: *c.sk_pathbuilder_t,

    pub fn init() Error!NativePathBuilder {
        const ptr = c.sk_pathbuilder_new() orelse return Error.OutOfMemory;
        return .{ .ptr = ptr };
    }

    pub fn deinit(self: NativePathBuilder) void {
        c.sk_pathbuilder_delete(self.ptr);
    }

    pub fn moveTo(self: NativePathBuilder, x: f32, y: f32) void {
        c.sk_pathbuilder_move_to(self.ptr, x, y);
    }

    pub fn lineTo(self: NativePathBuilder, x: f32, y: f32) void {
        c.sk_pathbuilder_line_to(self.ptr, x, y);
    }

    pub fn quadTo(self: NativePathBuilder, x0: f32, y0: f32, x1: f32, y1: f32) void {
        c.sk_pathbuilder_quad_to(self.ptr, x0, y0, x1, y1);
    }

    pub fn cubicTo(self: NativePathBuilder, x0: f32, y0: f32, x1: f32, y1: f32, x2: f32, y2: f32) void {
        c.sk_pathbuilder_cubic_to(self.ptr, x0, y0, x1, y1, x2, y2);
    }

    pub fn close(self: NativePathBuilder) void {
        c.sk_pathbuilder_close(self.ptr);
    }

    pub fn addRect(self: NativePathBuilder, rect: c.sk_rect_t) void {
        var r = rect;
        c.sk_pathbuilder_add_rect(self.ptr, &r, .cw);
    }

    pub fn addCircle(self: NativePathBuilder, x: f32, y: f32, radius: f32, dir: c.sk_path_direction_t) void {
        c.sk_pathbuilder_add_circle(self.ptr, x, y, radius, dir);
    }

    pub fn detach(self: NativePathBuilder) Error!NativePath {
        const path_ptr = c.sk_pathbuilder_detach_path(self.ptr) orelse return Error.OutOfMemory;
        return .{ .ptr = path_ptr };
    }
};

pub const Path = if (root.is_wasm_guest) guest.Path else NativePath;
pub const PathBuilder = if (root.is_wasm_guest) guest.PathBuilder else NativePathBuilder;
