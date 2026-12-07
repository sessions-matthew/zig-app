//! Dense contiguous `Map(K, V)` wrapping `std.ArrayHashMapUnmanaged` with auto traits
//! for `String`, `[]const u8`, primitives, enums, handles, and structs, plus `groupBy` / `associateBy`.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");
const traits = @import("traits.zig");
const fn_traits = @import("fn_traits.zig");
const list_mod = @import("list.zig");

pub fn Map(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const Ctx = traits.AutoContext(K);
        const Inner = std.ArrayHashMapUnmanaged(K, V, Ctx, traits.isSliceStringStruct(K) or !std.meta.hasUniqueRepresentation(K));

        raw: Inner = .empty,
        allocator: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

        pub const init = if (config.is_ambient) struct {
            pub fn init() Self {
                return .{};
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator) Self {
                return .{ .raw = .empty, .allocator = alloc };
            }
        }.init;

        inline fn getAlloc(self: *const Self) std.mem.Allocator {
            return if (config.is_ambient) mem.allocFor(struct { k: K, v: V }) else self.allocator;
        }

        pub fn deinit(self: *Self) void {
            self.raw.deinit(self.getAlloc());
        }

        pub fn clear(self: *Self) void {
            self.raw.clearRetainingCapacity();
        }

        pub fn count(self: *const Self) usize {
            return self.raw.count();
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.raw.count() == 0;
        }

        pub fn putFallible(self: *Self, key: K, value: V) std.mem.Allocator.Error!void {
            try self.raw.put(self.getAlloc(), key, value);
        }

        pub fn put(self: *Self, key: K, value: V) config.OomResult(void) {
            return config.unwrapOom(self.putFallible(key, value));
        }

        pub fn get(self: *const Self, key: K) ?V {
            return self.raw.get(key);
        }

        pub fn getPtr(self: *Self, key: K) ?*V {
            return self.raw.getPtr(key);
        }

        pub fn getOrDefault(self: *const Self, key: K, default_val: V) V {
            return self.raw.get(key) orelse default_val;
        }

        pub fn getOrPutFallible(self: *Self, key: K) std.mem.Allocator.Error!Inner.GetOrPutResult {
            return self.raw.getOrPut(self.getAlloc(), key);
        }

        pub fn getOrPut(self: *Self, key: K) config.OomResult(Inner.GetOrPutResult) {
            return config.unwrapOom(self.getOrPutFallible(key));
        }

        pub fn contains(self: *const Self, key: K) bool {
            return self.raw.contains(key);
        }

        pub fn remove(self: *Self, key: K) bool {
            return self.raw.swapRemove(key);
        }

        pub fn orderedRemove(self: *Self, key: K) bool {
            return self.raw.orderedRemove(key);
        }

        pub const Entry = struct {
            key: K,
            value: V,
        };

        pub const Iterator = struct {
            keys: []const K,
            vals: []const V,
            index: usize = 0,

            pub fn next(self: *@This()) ?Entry {
                if (self.index >= self.keys.len) return null;
                const idx = self.index;
                self.index += 1;
                return .{ .key = self.keys[idx], .value = self.vals[idx] };
            }
        };

        pub fn iterator(self: *const Self) Iterator {
            return .{ .keys = self.keys(), .vals = self.constValues() };
        }

        pub fn keys(self: *const Self) []const K {
            return self.raw.keys();
        }

        pub fn values(self: *Self) []V {
            return self.raw.values();
        }

        pub fn constValues(self: *const Self) []const V {
            return self.raw.values();
        }

        pub fn mapValues(self: *const Self, comptime OutV: type, mapper: anytype) config.OomResult(Map(K, OutV)) {
            return config.unwrapOom(self.mapValuesFallible(OutV, mapper));
        }

        fn mapValuesFallible(self: *const Self, comptime OutV: type, mapper: anytype) std.mem.Allocator.Error!Map(K, OutV) {
            var out = if (config.is_ambient) Map(K, OutV).init() else Map(K, OutV).init(self.allocator);
            errdefer out.deinit();
            const ks = self.keys();
            const vs = self.constValues();
            for (ks, vs) |k, v| {
                try out.putFallible(k, fn_traits.call2(mapper, k, v));
            }
            return out;
        }

        pub fn filterEntries(self: *const Self, pred: anytype) config.OomResult(Self) {
            return config.unwrapOom(self.filterEntriesFallible(pred));
        }

        fn filterEntriesFallible(self: *const Self, pred: anytype) std.mem.Allocator.Error!Self {
            var out = if (config.is_ambient) Self.init() else Self.init(self.allocator);
            errdefer out.deinit();
            const ks = self.keys();
            const vs = self.constValues();
            for (ks, vs) |k, v| {
                if (fn_traits.call2(pred, k, v)) try out.putFallible(k, v);
            }
            return out;
        }

        pub fn isStringKey() bool {
            if (K == []const u8) return true;
            if (@typeInfo(K) == .@"struct" and @hasDecl(K, "bytes") and @hasDecl(K, "fromWithAlloc")) return true;
            if (@typeInfo(K) == .@"enum" and @hasDecl(K, "slice") and @hasDecl(K, "isGlobal")) return true;
            return false;
        }

        pub fn keyAsSlice(k: *const K) []const u8 {
            if (comptime K == []const u8) return k.*;
            if (comptime @typeInfo(K) == .@"struct" and @hasDecl(K, "bytes")) return k.bytes();
            if (comptime @typeInfo(K) == .@"enum" and @hasDecl(K, "slice")) return k.slice();
            unreachable;
        }

        pub fn eql(self: *const Self, other: Self) bool {
            if (self.count() != other.count()) return false;
            for (self.raw.keys(), self.raw.values()) |k, v| {
                const ov = other.get(k) orelse return false;
                if (!traits.autoEql(V, v, ov)) return false;
            }
            return true;
        }

        pub fn jsonStringify(self: *const Self, jw: anytype) !void {
            const ks = self.keys();
            const vs = self.constValues();
            if (comptime isStringKey()) {
                try jw.beginObject();
                for (ks, vs) |*k, v| {
                    try jw.objectField(keyAsSlice(k));
                    try jw.write(v);
                }
                try jw.endObject();
            } else {
                try jw.beginArray();
                for (ks, vs) |k, v| {
                    try jw.beginArray();
                    try jw.write(k);
                    try jw.write(v);
                    try jw.endArray();
                }
                try jw.endArray();
            }
        }

        pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            var out = if (comptime config.is_ambient) Self.init() else Self.init(alloc);
            errdefer out.deinit();

            if (comptime isStringKey()) {
                if (.object_begin != try source.next()) return error.UnexpectedToken;
                const max_len = options.max_value_len orelse std.json.default_max_value_len;
                while (true) {
                    const tok = try source.nextAllocMax(alloc, options.allocate orelse .alloc_if_needed, max_len);
                    switch (tok) {
                        .object_end => break,
                        inline .string, .allocated_string => |key_slice| {
                            const parsed_key: K = if (comptime K == []const u8)
                                key_slice
                            else if (comptime @typeInfo(K) == .@"struct" and @hasDecl(K, "fromWithAlloc"))
                                try K.fromWithAlloc(if (comptime config.is_ambient) mem.atomicAllocator() else alloc, key_slice)
                            else
                                @compileError("Map key type " ++ @typeName(K) ++ " requires explicit jsonParse handler");
                            const val = try std.json.innerParse(V, alloc, source, options);
                            try out.putFallible(parsed_key, val);
                        },
                        else => return error.UnexpectedToken,
                    }
                }
            } else {
                if (.array_begin != try source.next()) return error.UnexpectedToken;
                while (true) {
                    switch (try source.peekNextTokenType()) {
                        .array_end => {
                            _ = try source.next();
                            break;
                        },
                        else => {
                            if (.array_begin != try source.next()) return error.UnexpectedToken;
                            const k = try std.json.innerParse(K, alloc, source, options);
                            const v = try std.json.innerParse(V, alloc, source, options);
                            if (.array_end != try source.next()) return error.UnexpectedToken;
                            try out.putFallible(k, v);
                        },
                    }
                }
            }
            return out;
        }
    };
}

/// Groups items of a slice into `Map(K, List(T))` by key selector.
pub const groupBy = if (config.is_ambient) struct {
    pub fn groupBy(comptime T: type, comptime K: type, items: []const T, key_fn: anytype) config.OomResult(Map(K, list_mod.List(T))) {
        return config.unwrapOom(groupByImpl({}, T, K, items, key_fn));
    }
}.groupBy else struct {
    pub fn groupBy(alloc: std.mem.Allocator, comptime T: type, comptime K: type, items: []const T, key_fn: anytype) config.OomResult(Map(K, list_mod.List(T))) {
        return config.unwrapOom(groupByImpl(alloc, T, K, items, key_fn));
    }
}.groupBy;

fn groupByImpl(
    alloc: if (config.is_explicit) std.mem.Allocator else void,
    comptime T: type,
    comptime K: type,
    items: []const T,
    key_fn: anytype,
) std.mem.Allocator.Error!Map(K, list_mod.List(T)) {
    var out = if (config.is_ambient) Map(K, list_mod.List(T)).init() else Map(K, list_mod.List(T)).init(alloc);
    errdefer {
        for (out.values()) |*lst| lst.deinit();
        out.deinit();
    }
    for (items) |item| {
        const k = fn_traits.call1(key_fn, item);
        const gop = try out.getOrPutFallible(k);
        if (!gop.found_existing) {
            gop.value_ptr.* = if (config.is_ambient) list_mod.List(T).init() else list_mod.List(T).init(alloc);
        }
        try gop.value_ptr.appendFallible(item);
    }
    return out;
}

/// Indexes items of a slice into `Map(K, T)` by key selector (last value wins on duplicate key).
pub const associateBy = if (config.is_ambient) struct {
    pub fn associateBy(comptime T: type, comptime K: type, items: []const T, key_fn: anytype) config.OomResult(Map(K, T)) {
        return config.unwrapOom(associateByImpl({}, T, K, items, key_fn));
    }
}.associateBy else struct {
    pub fn associateBy(alloc: std.mem.Allocator, comptime T: type, comptime K: type, items: []const T, key_fn: anytype) config.OomResult(Map(K, T)) {
        return config.unwrapOom(associateByImpl(alloc, T, K, items, key_fn));
    }
}.associateBy;

fn associateByImpl(
    alloc: if (config.is_explicit) std.mem.Allocator else void,
    comptime T: type,
    comptime K: type,
    items: []const T,
    key_fn: anytype,
) std.mem.Allocator.Error!Map(K, T) {
    var out = if (config.is_ambient) Map(K, T).init() else Map(K, T).init(alloc);
    errdefer out.deinit();
    for (items) |item| {
        try out.putFallible(fn_traits.call1(key_fn, item), item);
    }
    return out;
}
