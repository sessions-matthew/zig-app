//! Typed semantic facade over the functions produced by the C parser.
//! The facade can strengthen pointer nullability and use Zig enums, but must
//! preserve the parsed C calling convention, parameter ABI, and aggregate layout.
const std = @import("std");
const enable_skia = @import("app_options").enable_skia;
const headers = if (enable_skia) @import("skia_headers") else struct {};

fn stubReturn(comptime R: type) R {
    if (R == void) return;
    if (R == [*:0]const u8) return "";
    return switch (@typeInfo(R)) {
        .optional => null,
        .bool => false,
        .int => 0,
        .float => 0.0,
        .@"enum" => @fromBackingInt(@intCast(0)),
        .pointer => @panic("Skia is disabled (-Dskia=false)"),
        else => std.mem.zeroes(R),
    };
}

fn makeStub(comptime Signature: type) type {
    const fn_info = @typeInfo(Signature).@"fn";
    const R = fn_info.return_type.?;
    const P = fn_info.param_types;
    return switch (P.len) {
        0 => struct {
            fn call() callconv(.c) R {
                return stubReturn(R);
            }
        },
        1 => struct {
            fn call(_: P[0].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        2 => struct {
            fn call(_: P[0].?, _: P[1].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        3 => struct {
            fn call(_: P[0].?, _: P[1].?, _: P[2].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        4 => struct {
            fn call(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        5 => struct {
            fn call(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?, _: P[4].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        6 => struct {
            fn call(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?, _: P[4].?, _: P[5].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        7 => struct {
            fn call(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?, _: P[4].?, _: P[5].?, _: P[6].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        8 => struct {
            fn call(_: P[0].?, _: P[1].?, _: P[2].?, _: P[3].?, _: P[4].?, _: P[5].?, _: P[6].?, _: P[7].?) callconv(.c) R {
                return stubReturn(R);
            }
        },
        else => @compileError("Unsupported Skia stub arity"),
    };
}

pub fn bind(comptime name: []const u8, comptime Signature: type) *const Signature {
    if (comptime !enable_skia) {
        return &makeStub(Signature).call;
    }
    comptime {
        if (!@hasDecl(headers, name)) @compileError("Skia header has no declaration: " ++ name);
        if (!compatible(Signature, @TypeOf(@field(headers, name))))
            @compileError("Skia typed facade disagrees with parsed C ABI: " ++ name);
    }
    return @ptrCast(&@field(headers, name));
}

fn pointee(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| pointee(o.child),
        .pointer => |p| p.child,
        else => T,
    };
}

fn isPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| @typeInfo(o.child) == .pointer,
        else => false,
    };
}

fn compatible(comptime A: type, comptime B: type) bool {
    if (A == B) return true;
    const a = @typeInfo(A);
    const b = @typeInfo(B);
    if (a == .@"fn" or b == .@"fn") {
        if (a != .@"fn" or b != .@"fn") return false;
        const fa = a.@"fn";
        const fb = b.@"fn";
        if (!std.meta.eql(fa.attrs.@"callconv", fb.attrs.@"callconv") or fa.attrs.varargs != fb.attrs.varargs or fa.param_types.len != fb.param_types.len) return false;
        if (!compatible(fa.return_type.?, fb.return_type.?)) return false;
        for (fa.param_types, fb.param_types) |pa, pb| {
            if (!compatible(pa.?, pb.?)) return false;
        }
        return true;
    }
    if (isPointer(A) and isPointer(B)) {
        if (@sizeOf(A) != @sizeOf(B)) return false;
        const PA = pointee(A);
        const PB = pointee(B);
        // Opaque handles and void pointers carry no by-value layout information.
        if (PA == anyopaque or PB == anyopaque or @typeInfo(PA) == .@"opaque" or @typeInfo(PB) == .@"opaque") return true;
        // C pointers to the first element are also represented as pointer-to-array
        // by the ergonomic facade (e.g. two gradient endpoints).
        if (@typeInfo(PA) == .array) return compatible(@typeInfo(PA).array.child, PB);
        if (@typeInfo(PB) == .array) return compatible(PA, @typeInfo(PB).array.child);
        return compatible(PA, PB);
    }
    if (A == void or B == void) return false;
    if (@sizeOf(A) != @sizeOf(B) or @alignOf(A) != @alignOf(B)) return false;
    if ((a == .int or a == .@"enum") and (b == .int or b == .@"enum")) return true;
    if (a == .@"struct" and b == .@"struct") {
        const sa = a.@"struct";
        const sb = b.@"struct";
        if (sa.field_types.len != sb.field_types.len) return false;
        for (sa.field_types, sb.field_types, sa.field_names, sb.field_names) |ta, tb, na, nb| {
            if (@offsetOf(A, na) != @offsetOf(B, nb) or !compatible(ta, tb)) return false;
        }
        return true;
    }
    if (a == .array and b == .array) return a.array.len == b.array.len and compatible(a.array.child, b.array.child);
    return false;
}

test "ABI checker rejects float/integer and parameter-count mismatches" {
    try std.testing.expect(!compatible(f32, u32));
    try std.testing.expect(!compatible(fn (u32) callconv(.c) void, fn () callconv(.c) void));
    try std.testing.expect(compatible(?*anyopaque, [*c]u8));
}
