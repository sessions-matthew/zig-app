//! Ergonomic top-level type-inferred factories for `zig-high` (`str`, `fmt`, `re`, `sym`,
//! `listOf`, `mapOf`, `setOf`, `chan`, etc.).

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");

const str_mod = if (config.enable_strings) @import("str") else struct {};
const regex_mod = if (config.enable_regex) @import("regex") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};
const dod_mod = if (config.enable_dod) @import("dod") else struct {};
const sync_mod = if (config.enable_sync) @import("sync") else struct {};
const coro_mod = if (config.enable_coro) @import("coro") else struct {};

fn RuntimeValType(comptime T: type) type {
    return switch (T) {
        comptime_int => i64,
        comptime_float => f64,
        else => switch (@typeInfo(T)) {
            .pointer => |p| switch (p.size) {
                .one => switch (@typeInfo(p.child)) {
                    .array => |arr| if (arr.child == u8) []const u8 else T,
                    else => T,
                },
                else => T,
            },
            else => T,
        },
    };
}

fn TupleElemType(comptime TupleType: type) type {
    const field_types = @typeInfo(TupleType).@"struct".field_types;
    if (field_types.len == 0) @compileError("Cannot infer element type from empty tuple .{}; use List(T).init() instead");
    var acc: type = RuntimeValType(field_types[0]);
    inline for (field_types[1..]) |ft_raw| {
        const ft = RuntimeValType(ft_raw);
        if (ft != acc) {
            acc = @TypeOf(@as(acc, undefined), @as(ft, undefined));
        }
    }
    return RuntimeValType(acc);
}

fn ContainerElemType(comptime ArgType: type) type {
    return switch (@typeInfo(ArgType)) {
        .@"struct" => |st| if (st.is_tuple) TupleElemType(ArgType) else @compileError("Expected tuple or slice"),
        .pointer => |p| switch (p.size) {
            .slice => p.child,
            .one => switch (@typeInfo(p.child)) {
                .array => |arr| arr.child,
                else => @compileError("Expected slice or array pointer"),
            },
            else => @compileError("Expected slice"),
        },
        .array => |arr| arr.child,
        else => @compileError("Expected tuple, array, or slice"),
    };
}

/// Creates a 24-byte SSO `String` from `[]const u8` (or passes through an existing `String`).
pub const str = if (config.is_ambient) struct {
    pub fn str(val: anytype) config.OomResult(str_mod.String) {
        if (comptime @TypeOf(val) == str_mod.String) return val;
        return str_mod.String.from(val);
    }
}.str else struct {
    pub fn str(alloc: std.mem.Allocator, val: anytype) config.OomResult(str_mod.String) {
        if (comptime @TypeOf(val) == str_mod.String) return val;
        return str_mod.String.from(alloc, val);
    }
}.str;

/// Formats a `String`.
pub const fmt = if (config.is_ambient) struct {
    pub fn fmt(comptime pattern: []const u8, args: anytype) config.OomResult(str_mod.String) {
        return str_mod.String.fmt(pattern, args);
    }
}.fmt else struct {
    pub fn fmt(alloc: std.mem.Allocator, comptime pattern: []const u8, args: anytype) config.OomResult(str_mod.String) {
        return str_mod.String.fmt(alloc, pattern, args);
    }
}.fmt;

/// Compiles a regular expression with default options.
pub const re = if (config.is_ambient) struct {
    pub fn re(pattern: []const u8) !regex_mod.Regex {
        return regex_mod.Regex.compile(pattern, .{});
    }
}.re else struct {
    pub fn re(alloc: std.mem.Allocator, pattern: []const u8) !regex_mod.Regex {
        return regex_mod.Regex.compile(alloc, pattern, .{});
    }
}.re;

/// Compiles a regular expression with explicit `CompileOptions`.
pub const reWith = if (config.is_ambient) struct {
    pub fn reWith(pattern: []const u8, opts: regex_mod.CompileOptions) !regex_mod.Regex {
        return regex_mod.Regex.compile(pattern, opts);
    }
}.reWith else struct {
    pub fn reWith(alloc: std.mem.Allocator, pattern: []const u8, opts: regex_mod.CompileOptions) !regex_mod.Regex {
        return regex_mod.Regex.compile(alloc, pattern, opts);
    }
}.reWith;

/// Compiles a regular expression and panics on invalid pattern syntax.
pub const mustRe = if (config.is_ambient) struct {
    pub fn mustRe(pattern: []const u8) regex_mod.Regex {
        return regex_mod.Regex.mustCompile(pattern, .{});
    }
}.mustRe else struct {
    pub fn mustRe(alloc: std.mem.Allocator, pattern: []const u8) regex_mod.Regex {
        return regex_mod.Regex.mustCompile(alloc, pattern, .{});
    }
}.mustRe;

/// Interns a global O(1) `Symbol` (`sym("hero.knight")`).
pub const sym = if (config.enable_dod) dod_mod.sym else struct {};

fn listOfImpl(
    alloc: if (config.is_explicit) std.mem.Allocator else void,
    items: anytype,
) std.mem.Allocator.Error!col_mod.List(ContainerElemType(@TypeOf(items))) {
    const ArgT = @TypeOf(items);
    const Elem = ContainerElemType(ArgT);
    var out = if (config.is_ambient) col_mod.List(Elem).init() else col_mod.List(Elem).init(alloc);
    errdefer out.deinit();

    switch (@typeInfo(ArgT)) {
        .@"struct" => |st| {
            try out.ensureCapacityFallible(st.field_names.len);
            inline for (st.field_names) |fname| {
                const v: Elem = @field(items, fname);
                try out.appendFallible(v);
            }
        },
        .array => try out.appendSliceFallible(&items),
        else => try out.appendSliceFallible(items),
    }
    return out;
}

/// Creates a `List(Elem)` from a tuple literal (`.{ -5, 10, 25 }`) or slice (`&.{ ... }`).
pub const listOf = if (config.is_ambient) struct {
    pub fn listOf(items: anytype) config.OomResult(col_mod.List(ContainerElemType(@TypeOf(items)))) {
        return config.unwrapOom(listOfImpl({}, items));
    }
}.listOf else struct {
    pub fn listOf(alloc: std.mem.Allocator, items: anytype) config.OomResult(col_mod.List(ContainerElemType(@TypeOf(items)))) {
        return config.unwrapOom(listOfImpl(alloc, items));
    }
}.listOf;

fn setOfImpl(
    alloc: if (config.is_explicit) std.mem.Allocator else void,
    items: anytype,
) std.mem.Allocator.Error!col_mod.Set(ContainerElemType(@TypeOf(items))) {
    const ArgT = @TypeOf(items);
    const Elem = ContainerElemType(ArgT);
    var out = if (config.is_ambient) col_mod.Set(Elem).init() else col_mod.Set(Elem).init(alloc);
    errdefer out.deinit();

    switch (@typeInfo(ArgT)) {
        .@"struct" => |st| {
            inline for (st.field_names) |fname| {
                const v: Elem = @field(items, fname);
                try out.addFallible(v);
            }
        },
        .array => for (items) |v| try out.addFallible(v),
        else => for (items) |v| try out.addFallible(v),
    }
    return out;
}

/// Creates a `Set(Elem)` from a tuple literal or slice.
pub const setOf = if (config.is_ambient) struct {
    pub fn setOf(items: anytype) config.OomResult(col_mod.Set(ContainerElemType(@TypeOf(items)))) {
        return config.unwrapOom(setOfImpl({}, items));
    }
}.setOf else struct {
    pub fn setOf(alloc: std.mem.Allocator, items: anytype) config.OomResult(col_mod.Set(ContainerElemType(@TypeOf(items)))) {
        return config.unwrapOom(setOfImpl(alloc, items));
    }
}.setOf;

fn MapKeyType(comptime ArgT: type) type {
    const st = @typeInfo(ArgT).@"struct";
    if (st.field_names.len == 0) @compileError("Cannot infer Map types from empty .{}; use Map(K, V).init() instead");
    if (!st.is_tuple) return []const u8;
    var acc: type = RuntimeValType(@typeInfo(st.field_types[0]).@"struct".field_types[0]);
    inline for (st.field_types[1..]) |pair_t| {
        const kt = RuntimeValType(@typeInfo(pair_t).@"struct".field_types[0]);
        if (kt != acc) acc = @TypeOf(@as(acc, undefined), @as(kt, undefined));
    }
    return RuntimeValType(acc);
}

fn MapValType(comptime ArgT: type) type {
    const st = @typeInfo(ArgT).@"struct";
    if (st.field_names.len == 0) @compileError("Cannot infer Map types from empty .{}; use Map(K, V).init() instead");
    if (!st.is_tuple) {
        var acc: type = RuntimeValType(st.field_types[0]);
        inline for (st.field_types[1..]) |ft| {
            const vt = RuntimeValType(ft);
            if (vt != acc) acc = @TypeOf(@as(acc, undefined), @as(vt, undefined));
        }
        return RuntimeValType(acc);
    }
    var acc: type = RuntimeValType(@typeInfo(st.field_types[0]).@"struct".field_types[1]);
    inline for (st.field_types[1..]) |pair_t| {
        const vt = RuntimeValType(@typeInfo(pair_t).@"struct".field_types[1]);
        if (vt != acc) acc = @TypeOf(@as(acc, undefined), @as(vt, undefined));
    }
    return RuntimeValType(acc);
}

fn mapOfImpl(
    alloc: if (config.is_explicit) std.mem.Allocator else void,
    entries: anytype,
) std.mem.Allocator.Error!col_mod.Map(MapKeyType(@TypeOf(entries)), MapValType(@TypeOf(entries))) {
    const ArgT = @TypeOf(entries);
    const st = @typeInfo(ArgT).@"struct";
    const K = MapKeyType(ArgT);
    const V = MapValType(ArgT);

    var out = if (config.is_ambient) col_mod.Map(K, V).init() else col_mod.Map(K, V).init(alloc);
    errdefer out.deinit();

    if (st.is_tuple) {
        inline for (st.field_names) |fname| {
            const pair = @field(entries, fname);
            const k: K = pair[0];
            const v: V = pair[1];
            try out.putFallible(k, v);
        }
    } else {
        inline for (st.field_names) |fname| {
            const k: []const u8 = fname;
            const v: V = @field(entries, fname);
            try out.putFallible(k, v);
        }
    }
    return out;
}

/// Creates a `Map(K, V)` from either a tuple of pairs `.{ .{ "a", 1 }, .{ "b", 2 } }`
/// or an anonymous struct literal `.{ .alice = 10, .bob = 25 }`.
pub const mapOf = if (config.is_ambient) struct {
    pub fn mapOf(entries: anytype) config.OomResult(col_mod.Map(MapKeyType(@TypeOf(entries)), MapValType(@TypeOf(entries)))) {
        return config.unwrapOom(mapOfImpl({}, entries));
    }
}.mapOf else struct {
    pub fn mapOf(alloc: std.mem.Allocator, entries: anytype) config.OomResult(col_mod.Map(MapKeyType(@TypeOf(entries)), MapValType(@TypeOf(entries)))) {
        return config.unwrapOom(mapOfImpl(alloc, entries));
    }
}.mapOf;

/// Creates a typed `Chan(T)` with capacity `cap`.
pub const chan = if (config.is_ambient) struct {
    pub fn chan(comptime T: type, cap: usize) config.OomResult(sync_mod.Chan(T)) {
        return sync_mod.Chan(T).init(cap);
    }
}.chan else struct {
    pub fn chan(alloc: std.mem.Allocator, comptime T: type, cap: usize) config.OomResult(sync_mod.Chan(T)) {
        return sync_mod.Chan(T).init(alloc, cap);
    }
}.chan;

/// Creates a stackless `AsyncQueue(T)` with capacity `cap`.
pub const asyncQueue = if (config.enable_coro) coro_mod.asyncQueue else struct {};

fn eqlHasBinaryMethod(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "eql") and
            @typeInfo(@TypeOf(T.eql)) == .@"fn" and
            @typeInfo(@TypeOf(T.eql)).@"fn".param_types.len == 2,
        else => false,
    };
}

fn eqlSliceElemType(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child,
            .one => switch (@typeInfo(p.child)) {
                .array => |arr| arr.child,
                else => null,
            },
            else => null,
        },
        else => null,
    };
}

fn eqlCanDispatch(comptime L: type, comptime R: type) bool {
    if (!eqlHasBinaryMethod(L)) return false;
    if (@hasDecl(L, "__zhigh_can_eql")) return L.__zhigh_can_eql(R);
    const p1 = @typeInfo(@TypeOf(L.eql)).@"fn".param_types[1];
    return p1 != null and p1.? == R;
}

fn eqlCanMemEql(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .bool, .@"enum", .error_set => std.meta.hasUniqueRepresentation(T),
        else => false,
    };
}

fn eqlIsNumeric(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float => true,
        else => false,
    };
}

/// Deep value-equality helper (`zhigh.eql(a, b)`) for slices, string literals, `String`,
/// optionals, `.eql(...)` containers, arrays, tagged unions, and plain structs.
pub fn eql(a: anytype, b: anytype) bool {
    const L = @TypeOf(a);
    const R = @TypeOf(b);

    if (comptime L == @TypeOf(null) and R == @TypeOf(null)) return true;
    if (comptime L == @TypeOf(null)) return b == null;
    if (comptime R == @TypeOf(null)) return a == null;

    if (comptime @typeInfo(L) == .optional and @typeInfo(R) == .optional) {
        const av = a orelse return b == null;
        const bv = b orelse return false;
        return eql(av, bv);
    }
    if (comptime @typeInfo(L) == .optional) {
        const av = a orelse return false;
        return eql(av, b);
    }
    if (comptime @typeInfo(R) == .optional) {
        const bv = b orelse return false;
        return eql(a, bv);
    }

    if (comptime L == R and eqlHasBinaryMethod(L)) {
        return a.eql(b);
    }
    if (comptime eqlCanDispatch(L, R)) {
        return a.eql(b);
    }
    if (comptime eqlCanDispatch(R, L)) {
        return b.eql(a);
    }

    if (comptime eqlSliceElemType(L)) |LElem| {
        if (comptime eqlSliceElemType(R)) |RElem| {
            const Elem = if (LElem == RElem) LElem else LElem;
            const ls: []const Elem = a;
            const rs: []const Elem = b;
            if (ls.len != rs.len) return false;
            if (comptime eqlCanMemEql(Elem)) {
                return std.mem.eql(Elem, ls, rs);
            }
            for (ls, rs) |lhs_elem, rhs_elem| {
                if (!eql(lhs_elem, rhs_elem)) return false;
            }
            return true;
        }
    }

    if (comptime @typeInfo(L) == .array and @typeInfo(R) == .array) {
        const la = @typeInfo(L).array;
        const rb = @typeInfo(R).array;
        if (la.len != rb.len) return false;
        for (a, b) |ae, be| {
            if (!eql(ae, be)) return false;
        }
        return true;
    }

    if (comptime L == R and @typeInfo(L) == .@"struct") {
        const st = @typeInfo(L).@"struct";
        if (comptime st.layout == .@"packed") return a == b;
        inline for (st.field_names) |name| {
            if (!eql(@field(a, name), @field(b, name))) return false;
        }
        return true;
    }

    if (comptime L == R and @typeInfo(L) == .@"union" and @typeInfo(L).@"union".tag_type != null) {
        const Tag = @typeInfo(L).@"union".tag_type.?;
        if (@as(Tag, a) != @as(Tag, b)) return false;
        switch (a) {
            inline else => |av, tag| return eql(av, @field(b, @tagName(tag))),
        }
    }

    if (comptime eqlIsNumeric(L) and eqlIsNumeric(R)) {
        return a == b;
    }

    return std.meta.eql(a, b);
}

pub const app = runtime.app;
