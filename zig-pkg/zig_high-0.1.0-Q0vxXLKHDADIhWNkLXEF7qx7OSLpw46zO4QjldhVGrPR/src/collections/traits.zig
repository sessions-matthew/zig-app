//! Automatic Hash/Equality traits for `Map(K, V)` and `Set(T)`.
//! Supports `str.String`, `[]const u8`, integers, floats (canonicalizing -0.0), enums,
//! `packed struct` handles, and plain value structs.

const std = @import("std");
const config = @import("config");
const str = if (config.enable_strings) @import("str") else struct {
    pub const String = opaque {};
};

pub fn isSliceStringStruct(comptime K: type) bool {
    const ti = @typeInfo(K);
    if (ti != .@"struct" or ti.@"struct".layout == .@"packed") return false;
    if (!@hasDecl(K, "slice") or !@hasDecl(K, "eql")) return false;
    const sli_info = @typeInfo(@TypeOf(K.slice));
    if (sli_info != .@"fn" or sli_info.@"fn".param_types.len != 1) return false;
    return sli_info.@"fn".return_type == []const u8;
}

pub fn AutoContext(comptime K: type) type {
    if (config.enable_strings and K == str.String) {
        return struct {
            pub fn hash(_: @This(), s: str.String) u32 {
                return std.array_hash_map.hashString(s.bytes());
            }

            pub fn eql(_: @This(), a: str.String, b: str.String, _: usize) bool {
                return a.eql(b);
            }
        };
    }

    if (isSliceStringStruct(K)) {
        return struct {
            pub fn hash(_: @This(), s: K) u32 {
                return std.array_hash_map.hashString(s.slice());
            }

            pub fn eql(_: @This(), a: K, b: K, _: usize) bool {
                return std.mem.eql(u8, a.slice(), b.slice());
            }
        };
    }

    if (K == []const u8 or K == []u8) {
        return std.array_hash_map.StringContext;
    }

    if (@typeInfo(K) == .float) {
        return struct {
            pub fn hash(_: @This(), key: K) u32 {
                const canonical: K = if (key == 0.0) 0.0 else key;
                return @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&canonical)));
            }

            pub fn eql(_: @This(), a: K, b: K, _: usize) bool {
                if (std.math.isNan(a) and std.math.isNan(b)) return true;
                return a == b;
            }
        };
    }

    return std.array_hash_map.AutoContext(K);
}

pub fn canMemEql(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .bool, .@"enum", .error_set => std.meta.hasUniqueRepresentation(T),
        else => false,
    };
}

fn hasBinaryEql(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => blk: {
            if (!@hasDecl(T, "eql")) break :blk false;
            const ti = @typeInfo(@TypeOf(T.eql));
            if (ti != .@"fn" or ti.@"fn".param_types.len != 2) break :blk false;
            const p1 = ti.@"fn".param_types[1] orelse break :blk false;
            break :blk p1 == T or p1 == *const T;
        },
        else => false,
    };
}

pub fn autoEql(comptime T: type, a: T, b: T) bool {
    if (comptime config.enable_strings and T == str.String) {
        return a.eql(b);
    }
    if (comptime T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8) {
        return std.mem.eql(u8, a, b);
    }
    if (comptime isSliceStringStruct(T)) {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
    if (comptime hasBinaryEql(T)) {
        return a.eql(b);
    }
    return switch (@typeInfo(T)) {
        .optional => {
            const av = a orelse return b == null;
            const bv = b orelse return false;
            return autoEql(@typeInfo(T).optional.child, av, bv);
        },
        .pointer => |p| switch (p.size) {
            .slice => {
                if (a.len != b.len) return false;
                if (comptime canMemEql(p.child)) {
                    return std.mem.eql(p.child, a, b);
                }
                for (a, b) |ae, be| {
                    if (!autoEql(p.child, ae, be)) return false;
                }
                return true;
            },
            else => std.meta.eql(a, b),
        },
        .array => |arr| {
            for (a, b) |ae, be| {
                if (!autoEql(arr.child, ae, be)) return false;
            }
            return true;
        },
        .@"struct" => |st| {
            if (comptime st.layout == .@"packed") return a == b;
            inline for (st.field_names) |name| {
                const F = @TypeOf(@field(a, name));
                if (!autoEql(F, @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        else => std.meta.eql(a, b),
    };
}
