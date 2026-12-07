//! Ergonomic dynamic `JsonValue` tree with JS-style literal constructors (`from`/`obj`/`arr`),
//! null-safe optional chaining (`field`/`idx`/`query`/`*Or`), in-place mutation (`set`/`setPath`/`push`/`remove`),
//! RFC-7396 `merge`, and `.to(T)` typed struct extraction.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};
const schema = @import("schema.zig");

fn isByteStringType(comptime T: type) bool {
    if (T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8) return true;
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .one and switch (@typeInfo(p.child)) {
            .array => |arr_info| arr_info.child == u8,
            else => false,
        },
        .array => |arr_info| arr_info.child == u8,
        else => false,
    };
}

fn isListType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "raw") and
        @hasDecl(T, "constItems") and
        @hasDecl(T, "appendFallible");
}

fn isSetType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "raw") and
        @hasDecl(T, "items") and
        @hasDecl(T, "isSubsetOf");
}

fn isMapType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "raw") and
        @hasDecl(T, "keys") and
        @hasDecl(T, "constValues");
}

fn isTableType(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "soa") and
        @hasDecl(T, "column") and
        @hasDecl(T, "constColumn");
}

fn isSymbolType(comptime T: type) bool {
    return @typeInfo(T) == .@"enum" and @hasDecl(T, "isGlobal") and @hasDecl(T, "slice");
}

/// Dynamic JSON value tree backed by 24-byte `String`, `List(JsonValue)`, and `Map(String, JsonValue)`.
pub const JsonValue = if (!(config.enable_strings and config.enable_collections)) opaque {} else union(enum) {
    pub const is_json_value = true;

    null_val,
    bool_val: bool,
    int_val: i64,
    float_val: f64,
    string: str_mod.String,
    array: col_mod.List(JsonValue),
    object: col_mod.Map(str_mod.String, JsonValue),

    const null_sentinel: @This() = .null_val;

    inline fn strAllocFor(alloc: std.mem.Allocator) std.mem.Allocator {
        return if (comptime config.is_ambient) runtime.atomicAllocator() else alloc;
    }

    // -------------------------------------------------------------------------
    // Type & Scalar Accessors + Defaulted `*Or` Extractors
    // -------------------------------------------------------------------------

    pub fn isNull(self: JsonValue) bool {
        return self == .null_val;
    }

    pub fn isObject(self: JsonValue) bool {
        return self == .object;
    }

    pub fn isArray(self: JsonValue) bool {
        return self == .array;
    }

    pub fn eql(self: JsonValue, other: JsonValue) bool {
        if (@intFromEnum(self) != @intFromEnum(other)) return false;
        return switch (self) {
            .null_val => true,
            .bool_val => |b| b == other.bool_val,
            .int_val => |i| i == other.int_val,
            .float_val => |f| f == other.float_val,
            .string => |s| s.eql(other.string),
            .array => |arr_v| arr_v.eql(other.array),
            .object => |obj_v| obj_v.eql(other.object),
        };
    }

    pub fn len(self: JsonValue) usize {
        return switch (self) {
            .array => |lst| lst.len(),
            .object => |m| m.count(),
            .string => |s| s.len(),
            else => 0,
        };
    }

    pub fn contains(self: *const JsonValue, key: []const u8) bool {
        return self.getRef(key) != null;
    }

    pub fn asBool(self: JsonValue) ?bool {
        return switch (self) {
            .bool_val => |b| b,
            else => null,
        };
    }

    pub fn boolOr(self: JsonValue, fallback: bool) bool {
        return self.asBool() orelse fallback;
    }

    pub fn asInt(self: JsonValue) ?i64 {
        return switch (self) {
            .int_val => |i| i,
            .float_val => |f| @intFromFloat(f),
            else => null,
        };
    }

    pub fn intOr(self: JsonValue, fallback: i64) i64 {
        return self.asInt() orelse fallback;
    }

    pub fn asFloat(self: JsonValue) ?f64 {
        return switch (self) {
            .float_val => |f| f,
            .int_val => |i| @floatFromInt(i),
            else => null,
        };
    }

    pub fn floatOr(self: JsonValue, fallback: f64) f64 {
        return self.asFloat() orelse fallback;
    }

    /// Borrows the UTF-8 bytes of a `.string` value without copying (`*const JsonValue` keeps SSO slices valid!).
    pub fn asStr(self: *const JsonValue) ?[]const u8 {
        return switch (self.*) {
            .string => |*s| s.bytes(),
            else => null,
        };
    }

    pub fn strOr(self: *const JsonValue, fallback: []const u8) []const u8 {
        return self.asStr() orelse fallback;
    }

    pub fn asString(self: JsonValue) ?str_mod.String {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn items(self: *const JsonValue) []const JsonValue {
        return switch (self.*) {
            .array => |*lst| lst.constItems(),
            else => &.{},
        };
    }

    pub fn keys(self: *const JsonValue) []const str_mod.String {
        return switch (self.*) {
            .object => |*m| m.keys(),
            else => &.{},
        };
    }

    // -------------------------------------------------------------------------
    // Null-Safe Navigation & Dot/Bracket/RFC-6901 Path Queries
    // -------------------------------------------------------------------------

    pub fn getRef(self: *const JsonValue, key: []const u8) ?*const JsonValue {
        return switch (self.*) {
            .object => |*m| {
                if (str_mod.String.tryInline(key)) |inline_key| {
                    return m.raw.getPtr(inline_key);
                }
                const ks = m.keys();
                const vs = m.constValues();
                for (ks, vs) |*k, *v| {
                    if (std.mem.eql(u8, k.bytes(), key)) return v;
                }
                return null;
            },
            else => null,
        };
    }

    pub fn get(self: *const JsonValue, key: []const u8) ?JsonValue {
        const ptr = self.getRef(key) orelse return null;
        return ptr.*;
    }

    pub fn getPtr(self: *JsonValue, key: []const u8) ?*JsonValue {
        return switch (self.*) {
            .object => |*m| {
                if (str_mod.String.tryInline(key)) |inline_key| {
                    return m.getPtr(inline_key);
                }
                const ks = m.keys();
                const vs = m.values();
                for (ks, vs) |*k, *v| {
                    if (std.mem.eql(u8, k.bytes(), key)) return v;
                }
                return null;
            },
            else => null,
        };
    }

    pub fn atRef(self: *const JsonValue, index: usize) ?*const JsonValue {
        return switch (self.*) {
            .array => |*lst| if (index < lst.len()) &lst.constItems()[index] else null,
            else => null,
        };
    }

    pub fn at(self: *const JsonValue, index: usize) ?JsonValue {
        const ptr = self.atRef(index) orelse return null;
        return ptr.*;
    }

    pub fn atPtr(self: *JsonValue, index: usize) ?*JsonValue {
        return switch (self.*) {
            .array => |*lst| if (index < lst.len()) &lst.items()[index] else null,
            else => null,
        };
    }

    /// Null-safe object property lookup returning `*const JsonValue` (`null_sentinel` if missing).
    pub fn field(self: *const JsonValue, key: []const u8) *const JsonValue {
        return self.getRef(key) orelse &null_sentinel;
    }

    /// Null-safe array index lookup returning `*const JsonValue` (`null_sentinel` if out of bounds).
    pub fn idx(self: *const JsonValue, index: usize) *const JsonValue {
        return self.atRef(index) orelse &null_sentinel;
    }

    fn stepJsonPointerSegment(cur: *const JsonValue, seg: []const u8) ?*const JsonValue {
        if (std.mem.indexOfScalar(u8, seg, '~') == null) {
            return switch (cur.*) {
                .object => cur.getRef(seg),
                .array => blk: {
                    const index = std.fmt.parseInt(usize, seg, 10) catch break :blk null;
                    break :blk cur.atRef(index);
                },
                else => null,
            };
        }
        // RFC-6901 unescaping (`~1` -> `/`, `~0` -> `~`) using a stack buffer when small.
        var stack_buf: [256]u8 = undefined;
        if (seg.len <= stack_buf.len) {
            var out_len: usize = 0;
            var i: usize = 0;
            while (i < seg.len) : (i += 1) {
                if (seg[i] == '~' and i + 1 < seg.len) {
                    if (seg[i + 1] == '1') {
                        stack_buf[out_len] = '/';
                        out_len += 1;
                        i += 1;
                        continue;
                    } else if (seg[i + 1] == '0') {
                        stack_buf[out_len] = '~';
                        out_len += 1;
                        i += 1;
                        continue;
                    }
                }
                stack_buf[out_len] = seg[i];
                out_len += 1;
            }
            const unescaped = stack_buf[0..out_len];
            return cur.getRef(unescaped);
        }
        return cur.getRef(seg);
    }

    /// Queries nested objects/arrays via either dot/bracket syntax (`"users[0].profile.email"`)
    /// or RFC-6901 JSON Pointer syntax (`"/users/0/profile/email"`). Returns `null` if missing.
    pub fn queryOpt(self: *const JsonValue, path_expr: []const u8) ?*const JsonValue {
        if (path_expr.len == 0) return self;

        var cur: *const JsonValue = self;
        if (path_expr[0] == '/') {
            var it = std.mem.splitScalar(u8, path_expr[1..], '/');
            while (it.next()) |seg| {
                cur = stepJsonPointerSegment(cur, seg) orelse return null;
            }
            return cur;
        }

        var i: usize = 0;
        while (i < path_expr.len) {
            const c = path_expr[i];
            if (c == '.') {
                i += 1;
                continue;
            }
            if (c == '[') {
                const close = std.mem.indexOfScalarPos(u8, path_expr, i + 1, ']') orelse return null;
                const inner = path_expr[i + 1 .. close];
                i = close + 1;
                if (inner.len >= 2 and ((inner[0] == '"' and inner[inner.len - 1] == '"') or (inner[0] == '\'' and inner[inner.len - 1] == '\''))) {
                    cur = cur.getRef(inner[1 .. inner.len - 1]) orelse return null;
                } else if (std.fmt.parseInt(usize, inner, 10)) |index| {
                    cur = cur.atRef(index) orelse return null;
                } else |_| {
                    cur = cur.getRef(inner) orelse return null;
                }
                continue;
            }
            var end = i;
            while (end < path_expr.len and path_expr[end] != '.' and path_expr[end] != '[') : (end += 1) {}
            const seg = path_expr[i..end];
            i = end;
            cur = switch (cur.*) {
                .object => cur.getRef(seg) orelse return null,
                .array => blk: {
                    const index = std.fmt.parseInt(usize, seg, 10) catch return null;
                    break :blk cur.atRef(index) orelse return null;
                },
                else => return null,
            };
        }
        return cur;
    }

    /// Null-safe path query returning `*const JsonValue` (`null_sentinel` when missing).
    pub fn query(self: *const JsonValue, path_expr: []const u8) *const JsonValue {
        return self.queryOpt(path_expr) orelse &null_sentinel;
    }

    // -------------------------------------------------------------------------
    // Lifecycle, Cloning, Conversion & Construction
    // -------------------------------------------------------------------------

    pub fn deinitWithAlloc(self: *JsonValue, alloc: std.mem.Allocator) void {
        const sa = strAllocFor(alloc);
        switch (self.*) {
            .string => |*s| s.deinitWithAlloc(sa),
            .array => |*lst| {
                for (lst.items()) |*child| child.deinitWithAlloc(alloc);
                lst.deinit();
            },
            .object => |*obj_map| {
                const ks = obj_map.keys();
                const vs = obj_map.values();
                for (ks, vs) |*k, *v| {
                    var key_copy = k.*;
                    key_copy.deinitWithAlloc(sa);
                    v.deinitWithAlloc(alloc);
                }
                obj_map.deinit();
            },
            else => {},
        }
        self.* = .null_val;
    }

    pub const deinit = if (config.is_ambient) struct {
        pub fn deinit(self: *JsonValue) void {
            self.deinitWithAlloc(runtime.defaultAllocator());
        }
    }.deinit else struct {
        pub fn deinit(self: *JsonValue, alloc: std.mem.Allocator) void {
            self.deinitWithAlloc(alloc);
        }
    }.deinit;

    pub fn cloneWithAlloc(alloc: std.mem.Allocator, val: JsonValue) std.mem.Allocator.Error!JsonValue {
        const sa = strAllocFor(alloc);
        return switch (val) {
            .null_val => .null_val,
            .bool_val => |b| .{ .bool_val = b },
            .int_val => |i| .{ .int_val = i },
            .float_val => |f| .{ .float_val = f },
            .string => |s| .{ .string = try str_mod.String.fromWithAlloc(sa, s.bytes()) },
            .array => |lst| blk: {
                var out = if (comptime config.is_ambient) col_mod.List(JsonValue).init() else col_mod.List(JsonValue).init(alloc);
                errdefer {
                    for (out.items()) |*item| item.deinitWithAlloc(alloc);
                    out.deinit();
                }
                for (lst.constItems()) |item| {
                    try out.appendFallible(try cloneWithAlloc(alloc, item));
                }
                break :blk .{ .array = out };
            },
            .object => |m| blk: {
                var out = if (comptime config.is_ambient) col_mod.Map(str_mod.String, JsonValue).init() else col_mod.Map(str_mod.String, JsonValue).init(alloc);
                errdefer {
                    for (out.keys(), out.values()) |*k, *v| {
                        var kc = k.*;
                        kc.deinitWithAlloc(sa);
                        v.deinitWithAlloc(alloc);
                    }
                    out.deinit();
                }
                for (m.keys(), m.constValues()) |*k, v| {
                    const kc = try str_mod.String.fromWithAlloc(sa, k.bytes());
                    errdefer {
                        var tmp_k = kc;
                        tmp_k.deinitWithAlloc(sa);
                    }
                    try out.putFallible(kc, try cloneWithAlloc(alloc, v));
                }
                break :blk .{ .object = out };
            },
        };
    }

    /// Converts any Zig primitive, struct literal, tuple, optional, slice, `String`, `Symbol`,
    /// `List`, `Map`, `Set`, or `Table` into a dynamic `JsonValue`.
    pub fn fromWithAlloc(alloc: std.mem.Allocator, val: anytype) std.mem.Allocator.Error!JsonValue {
        const T = @TypeOf(val);
        const sa = strAllocFor(alloc);

        if (comptime T == JsonValue) {
            return cloneWithAlloc(alloc, val);
        }
        if (comptime T == str_mod.String) {
            return .{ .string = try str_mod.String.fromWithAlloc(sa, val.bytes()) };
        }
        if (comptime isByteStringType(T)) {
            const bytes: []const u8 = switch (@typeInfo(T)) {
                .array => &val,
                else => val,
            };
            return .{ .string = try str_mod.String.fromWithAlloc(sa, bytes) };
        }
        if (comptime isSymbolType(T)) {
            if (val.isGlobal()) {
                return .{ .string = try str_mod.String.fromWithAlloc(sa, val.slice()) };
            }
            return .{ .int_val = @intCast(val.toInt()) };
        }
        if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "formatIsoBuf") and @hasField(T, "epoch_ns")) {
            var buf: [36]u8 = undefined;
            return .{ .string = try str_mod.String.fromWithAlloc(sa, val.formatIsoBuf(&buf)) };
        }
        if (comptime isListType(T)) {
            return fromSliceWithAlloc(alloc, val.constItems());
        }
        if (comptime isSetType(T)) {
            return fromSliceWithAlloc(alloc, val.items());
        }
        if (comptime isTableType(T)) {
            var out = if (comptime config.is_ambient) col_mod.List(JsonValue).init() else col_mod.List(JsonValue).init(alloc);
            errdefer {
                for (out.items()) |*item| item.deinitWithAlloc(alloc);
                out.deinit();
            }
            for (0..val.len()) |i| {
                try out.appendFallible(try fromWithAlloc(alloc, val.get(i)));
            }
            return .{ .array = out };
        }
        if (comptime isMapType(T)) {
            var out = if (comptime config.is_ambient) col_mod.Map(str_mod.String, JsonValue).init() else col_mod.Map(str_mod.String, JsonValue).init(alloc);
            errdefer {
                for (out.keys(), out.values()) |*k, *v| {
                    var kc = k.*;
                    kc.deinitWithAlloc(sa);
                    v.deinitWithAlloc(alloc);
                }
                out.deinit();
            }
            for (val.keys(), val.constValues()) |*k, v| {
                const k_slice: []const u8 = if (comptime @TypeOf(k.*) == []const u8)
                    k.*
                else if (comptime @TypeOf(k.*) == str_mod.String)
                    k.bytes()
                else if (comptime isSymbolType(@TypeOf(k.*)))
                    k.slice()
                else
                    @compileError("JsonValue object map requires string/Symbol keys");
                const k_owned = try str_mod.String.fromWithAlloc(sa, k_slice);
                errdefer {
                    var tmp_k = k_owned;
                    tmp_k.deinitWithAlloc(sa);
                }
                try out.putFallible(k_owned, try fromWithAlloc(alloc, v));
            }
            return .{ .object = out };
        }

        return switch (@typeInfo(T)) {
            .null => .null_val,
            .bool => .{ .bool_val = val },
            .int, .comptime_int => .{ .int_val = @intCast(val) },
            .float, .comptime_float => .{ .float_val = @floatCast(val) },
            .@"enum", .enum_literal => .{ .string = try str_mod.String.fromWithAlloc(sa, @tagName(val)) },
            .optional => if (val) |inner| try fromWithAlloc(alloc, inner) else .null_val,
            .array => fromSliceWithAlloc(alloc, &val),
            .pointer => |p| switch (p.size) {
                .slice => fromSliceWithAlloc(alloc, val),
                .one => fromWithAlloc(alloc, val.*),
                else => @compileError("Unsupported pointer in JsonValue.from: " ++ @typeName(T)),
            },
            .@"struct" => |st| if (st.is_tuple) blk: {
                var out = if (comptime config.is_ambient) col_mod.List(JsonValue).init() else col_mod.List(JsonValue).init(alloc);
                errdefer {
                    for (out.items()) |*item| item.deinitWithAlloc(alloc);
                    out.deinit();
                }
                inline for (st.field_names) |fname| {
                    try out.appendFallible(try fromWithAlloc(alloc, @field(val, fname)));
                }
                break :blk .{ .array = out };
            } else blk: {
                var out = if (comptime config.is_ambient) col_mod.Map(str_mod.String, JsonValue).init() else col_mod.Map(str_mod.String, JsonValue).init(alloc);
                errdefer {
                    for (out.keys(), out.values()) |*k, *v| {
                        var kc = k.*;
                        kc.deinitWithAlloc(sa);
                        v.deinitWithAlloc(alloc);
                    }
                    out.deinit();
                }
                inline for (st.field_names, st.field_types) |fname, ftype| {
                    if (comptime ftype != void) {
                        const key_s = try str_mod.String.fromWithAlloc(sa, fname);
                        errdefer {
                            var tmp_k = key_s;
                            tmp_k.deinitWithAlloc(sa);
                        }
                        try out.putFallible(key_s, try fromWithAlloc(alloc, @field(val, fname)));
                    }
                }
                break :blk .{ .object = out };
            },
            else => @compileError("Unsupported type in JsonValue.from: " ++ @typeName(T)),
        };
    }

    fn fromSliceWithAlloc(alloc: std.mem.Allocator, slice: anytype) std.mem.Allocator.Error!JsonValue {
        var out = if (comptime config.is_ambient) col_mod.List(JsonValue).init() else col_mod.List(JsonValue).init(alloc);
        errdefer {
            for (out.items()) |*item| item.deinitWithAlloc(alloc);
            out.deinit();
        }
        for (slice) |item| {
            try out.appendFallible(try fromWithAlloc(alloc, item));
        }
        return .{ .array = out };
    }

    pub fn emptyObject(alloc: std.mem.Allocator) JsonValue {
        return .{
            .object = if (comptime config.is_ambient)
                col_mod.Map(str_mod.String, JsonValue).init()
            else
                col_mod.Map(str_mod.String, JsonValue).init(alloc),
        };
    }

    pub fn emptyArray(alloc: std.mem.Allocator) JsonValue {
        return .{
            .array = if (comptime config.is_ambient)
                col_mod.List(JsonValue).init()
            else
                col_mod.List(JsonValue).init(alloc),
        };
    }

    // -------------------------------------------------------------------------
    // In-Place Mutation (`set`, `setPath`, `push`, `remove`, `merge`)
    // -------------------------------------------------------------------------

    pub fn setWithAlloc(self: *JsonValue, alloc: std.mem.Allocator, key: []const u8, val: anytype) std.mem.Allocator.Error!void {
        const sa = strAllocFor(alloc);
        if (self.* != .object) {
            self.deinitWithAlloc(alloc);
            self.* = emptyObject(alloc);
        }
        const m = &self.object;
        if (self.getPtr(key)) |existing| {
            const replacement = try fromWithAlloc(alloc, val);
            existing.deinitWithAlloc(alloc);
            existing.* = replacement;
            return;
        }
        const key_owned = try str_mod.String.fromWithAlloc(sa, key);
        errdefer {
            var tmp_k = key_owned;
            tmp_k.deinitWithAlloc(sa);
        }
        var new_val = try fromWithAlloc(alloc, val);
        errdefer new_val.deinitWithAlloc(alloc);
        try m.putFallible(key_owned, new_val);
    }

    pub const set = if (config.is_ambient) struct {
        pub fn set(self: *JsonValue, key: []const u8, val: anytype) config.OomResult(void) {
            return config.unwrapOom(self.setWithAlloc(runtime.defaultAllocator(), key, val));
        }
    }.set else struct {
        pub fn set(self: *JsonValue, alloc: std.mem.Allocator, key: []const u8, val: anytype) config.OomResult(void) {
            return config.unwrapOom(self.setWithAlloc(alloc, key, val));
        }
    }.set;

    pub fn setPathWithAlloc(self: *JsonValue, alloc: std.mem.Allocator, dot_path: []const u8, val: anytype) std.mem.Allocator.Error!void {
        var cur: *JsonValue = self;
        var it = std.mem.splitScalar(u8, dot_path, '.');
        var seg_opt = it.next();
        while (seg_opt) |seg| {
            const next_seg = it.next();
            if (next_seg == null) {
                try cur.setWithAlloc(alloc, seg, val);
                return;
            }
            if (cur.* != .object) {
                cur.deinitWithAlloc(alloc);
                cur.* = emptyObject(alloc);
            }
            if (cur.getPtr(seg)) |child| {
                cur = child;
            } else {
                try cur.setWithAlloc(alloc, seg, emptyObject(alloc));
                cur = cur.getPtr(seg).?;
            }
            seg_opt = next_seg;
        }
    }

    pub const setPath = if (config.is_ambient) struct {
        pub fn setPath(self: *JsonValue, dot_path: []const u8, val: anytype) config.OomResult(void) {
            return config.unwrapOom(self.setPathWithAlloc(runtime.defaultAllocator(), dot_path, val));
        }
    }.setPath else struct {
        pub fn setPath(self: *JsonValue, alloc: std.mem.Allocator, dot_path: []const u8, val: anytype) config.OomResult(void) {
            return config.unwrapOom(self.setPathWithAlloc(alloc, dot_path, val));
        }
    }.setPath;

    pub fn pushWithAlloc(self: *JsonValue, alloc: std.mem.Allocator, val: anytype) std.mem.Allocator.Error!void {
        if (self.* != .array) {
            self.deinitWithAlloc(alloc);
            self.* = emptyArray(alloc);
        }
        var elem = try fromWithAlloc(alloc, val);
        errdefer elem.deinitWithAlloc(alloc);
        try self.array.appendFallible(elem);
    }

    pub const push = if (config.is_ambient) struct {
        pub fn push(self: *JsonValue, val: anytype) config.OomResult(void) {
            return config.unwrapOom(self.pushWithAlloc(runtime.defaultAllocator(), val));
        }
    }.push else struct {
        pub fn push(self: *JsonValue, alloc: std.mem.Allocator, val: anytype) config.OomResult(void) {
            return config.unwrapOom(self.pushWithAlloc(alloc, val));
        }
    }.push;

    pub fn removeWithAlloc(self: *JsonValue, alloc: std.mem.Allocator, key: []const u8) bool {
        if (self.* != .object) return false;
        const sa = strAllocFor(alloc);
        if (str_mod.String.tryInline(key)) |inline_k| {
            if (self.object.raw.fetchOrderedRemove(inline_k)) |kv| {
                var kc = kv.key;
                var vc = kv.value;
                kc.deinitWithAlloc(sa);
                vc.deinitWithAlloc(alloc);
                return true;
            }
            return false;
        }
        const ks = self.object.keys();
        for (ks) |k| {
            if (std.mem.eql(u8, k.bytes(), key)) {
                if (self.object.raw.fetchOrderedRemove(k)) |kv| {
                    var kc = kv.key;
                    var vc = kv.value;
                    kc.deinitWithAlloc(sa);
                    vc.deinitWithAlloc(alloc);
                    return true;
                }
            }
        }
        return false;
    }

    pub const remove = if (config.is_ambient) struct {
        pub fn remove(self: *JsonValue, key: []const u8) bool {
            return self.removeWithAlloc(runtime.defaultAllocator(), key);
        }
    }.remove else struct {
        pub fn remove(self: *JsonValue, alloc: std.mem.Allocator, key: []const u8) bool {
            return self.removeWithAlloc(alloc, key);
        }
    }.remove;

    /// RFC-7396 recursive JSON Merge Patch: merges `patch` object keys into `self`
    /// (`null` deletes keys, nested objects merge recursively).
    pub fn mergeWithAlloc(self: *JsonValue, alloc: std.mem.Allocator, patch: anytype) std.mem.Allocator.Error!void {
        if (@TypeOf(patch) == JsonValue) {
            return mergeJsonValue(self, alloc, patch);
        }
        var p_owned = try fromWithAlloc(alloc, patch);
        defer p_owned.deinitWithAlloc(alloc);
        return mergeJsonValue(self, alloc, p_owned);
    }

    fn mergeJsonValue(target: *JsonValue, alloc: std.mem.Allocator, patch: JsonValue) std.mem.Allocator.Error!void {
        if (patch != .object) {
            const cloned = try cloneWithAlloc(alloc, patch);
            target.deinitWithAlloc(alloc);
            target.* = cloned;
            return;
        }
        if (target.* != .object) {
            target.deinitWithAlloc(alloc);
            target.* = emptyObject(alloc);
        }
        const p_map = patch.object;
        for (p_map.keys(), p_map.constValues()) |*pk, pv| {
            if (pv == .null_val) {
                _ = target.removeWithAlloc(alloc, pk.bytes());
            } else if (pv == .object) {
                if (target.getPtr(pk.bytes())) |existing| {
                    try mergeJsonValue(existing, alloc, pv);
                } else {
                    try target.setWithAlloc(alloc, pk.bytes(), pv);
                }
            } else {
                try target.setWithAlloc(alloc, pk.bytes(), pv);
            }
        }
    }

    pub const merge = if (config.is_ambient) struct {
        pub fn merge(self: *JsonValue, patch: anytype) config.OomResult(void) {
            return config.unwrapOom(self.mergeWithAlloc(runtime.defaultAllocator(), patch));
        }
    }.merge else struct {
        pub fn merge(self: *JsonValue, alloc: std.mem.Allocator, patch: anytype) config.OomResult(void) {
            return config.unwrapOom(self.mergeWithAlloc(alloc, patch));
        }
    }.merge;

    // -------------------------------------------------------------------------
    // Formatting, Serialization & `.to(T)` Materialization
    // -------------------------------------------------------------------------

    pub fn stringifyWithAlloc(self: *const JsonValue, alloc: std.mem.Allocator, whitespace: std.json.Stringify.Options.Whitespace) std.mem.Allocator.Error!str_mod.String {
        const sa = strAllocFor(alloc);
        const slice = try std.json.Stringify.valueAlloc(sa, self, .{ .whitespace = whitespace });
        return str_mod.String.adoptOwnedSlice(sa, slice);
    }

    pub const stringify = if (config.is_ambient) struct {
        pub fn stringify(self: *const JsonValue) config.OomResult(str_mod.String) {
            return config.unwrapOom(self.stringifyWithAlloc(runtime.atomicAllocator(), .minified));
        }
    }.stringify else struct {
        pub fn stringify(self: *const JsonValue, alloc: std.mem.Allocator) config.OomResult(str_mod.String) {
            return config.unwrapOom(self.stringifyWithAlloc(alloc, .minified));
        }
    }.stringify;

    pub const pretty = if (config.is_ambient) struct {
        pub fn pretty(self: *const JsonValue) config.OomResult(str_mod.String) {
            return config.unwrapOom(self.stringifyWithAlloc(runtime.atomicAllocator(), .indent_2));
        }
    }.pretty else struct {
        pub fn pretty(self: *const JsonValue, alloc: std.mem.Allocator) config.OomResult(str_mod.String) {
            return config.unwrapOom(self.stringifyWithAlloc(alloc, .indent_2));
        }
    }.pretty;

    /// Materializes this `JsonValue` subtree into a typed Zig struct `T`
    /// (honoring automatic `camelCase` <-> `snake_case` matching and `json_meta`).
    pub const to = if (config.is_ambient) struct {
        pub fn to(self: *const JsonValue, comptime T: type) !T {
            return schema.fromJsonValue(T, runtime.defaultAllocator(), self);
        }
    }.to else struct {
        pub fn to(self: *const JsonValue, alloc: std.mem.Allocator, comptime T: type) !T {
            return schema.fromJsonValue(T, alloc, self);
        }
    }.to;

    pub fn format(self: JsonValue, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var jw: std.json.Stringify = .{ .writer = writer, .options = .{} };
        self.jsonStringify(&jw) catch return error.WriteFailed;
    }

    pub fn jsonStringify(self: *const JsonValue, jw: anytype) !void {
        switch (self.*) {
            .null_val => try jw.write(null),
            .bool_val => |b| try jw.write(b),
            .int_val => |i| try jw.write(i),
            .float_val => |f| try jw.write(f),
            .string => |*s| try jw.write(s.bytes()),
            .array => |*lst| try jw.write(lst),
            .object => |*obj_map| try jw.write(obj_map),
        }
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !JsonValue {
        const max_len = options.max_value_len orelse std.json.default_max_value_len;
        switch (try source.peekNextTokenType()) {
            .null => {
                _ = try source.next();
                return .null_val;
            },
            .true => {
                _ = try source.next();
                return .{ .bool_val = true };
            },
            .false => {
                _ = try source.next();
                return .{ .bool_val = false };
            },
            .number => {
                const tok = try source.nextAllocMax(alloc, .alloc_if_needed, max_len);
                const slice = switch (tok) {
                    inline .number, .allocated_number => |s| s,
                    else => return error.UnexpectedToken,
                };
                if (std.fmt.parseInt(i64, slice, 10)) |iv| {
                    return .{ .int_val = iv };
                } else |_| {
                    const fv = std.fmt.parseFloat(f64, slice) catch return error.UnexpectedToken;
                    return .{ .float_val = fv };
                }
            },
            .string => {
                return .{ .string = try str_mod.String.jsonParse(alloc, source, options) };
            },
            .array_begin => {
                return .{ .array = try col_mod.List(JsonValue).jsonParse(alloc, source, options) };
            },
            .object_begin => {
                return .{ .object = try col_mod.Map(str_mod.String, JsonValue).jsonParse(alloc, source, options) };
            },
            else => return error.UnexpectedToken,
        }
    }
};

// -----------------------------------------------------------------------------
// Public Constructors (`from`, `j`, `obj`, `arr`)
// -----------------------------------------------------------------------------

pub const from = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn from(val: anytype) config.OomResult(JsonValue) {
        return config.unwrapOom(JsonValue.fromWithAlloc(runtime.defaultAllocator(), val));
    }
}.from else struct {
    pub fn from(alloc: std.mem.Allocator, val: anytype) config.OomResult(JsonValue) {
        return config.unwrapOom(JsonValue.fromWithAlloc(alloc, val));
    }
}.from;

pub const j = from;

/// Constructs a JSON object `JsonValue` from any struct literal (mapping `.{}` to `{}`).
pub const obj = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn obj(val: anytype) config.OomResult(JsonValue) {
        const T = @TypeOf(val);
        if (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".field_names.len == 0) {
            return JsonValue.emptyObject(runtime.defaultAllocator());
        }
        return from(val);
    }
}.obj else struct {
    pub fn obj(alloc: std.mem.Allocator, val: anytype) config.OomResult(JsonValue) {
        const T = @TypeOf(val);
        if (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".field_names.len == 0) {
            return JsonValue.emptyObject(alloc);
        }
        return from(alloc, val);
    }
}.obj;

/// Constructs a JSON array `JsonValue` from a tuple or slice.
pub const arr = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn arr(val: anytype) config.OomResult(JsonValue) {
        return from(val);
    }
}.arr else struct {
    pub fn arr(alloc: std.mem.Allocator, val: anytype) config.OomResult(JsonValue) {
        return from(alloc, val);
    }
}.arr;
