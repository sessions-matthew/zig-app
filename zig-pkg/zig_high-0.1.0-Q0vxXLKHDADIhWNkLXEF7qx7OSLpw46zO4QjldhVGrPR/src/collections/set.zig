//! Dense contiguous `Set(T)` with algebraic set operations (`unionWith`, `intersect`, `difference`).

const std = @import("std");
const config = @import("config");
const mem = @import("mem");
const traits = @import("traits.zig");

pub fn Set(comptime T: type) type {
    return struct {
        const Self = @This();
        const Ctx = traits.AutoContext(T);
        const Inner = std.ArrayHashMapUnmanaged(T, void, Ctx, traits.isSliceStringStruct(T) or !std.meta.hasUniqueRepresentation(T));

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

        pub const of = if (config.is_ambient) struct {
            pub fn of(slice_items: []const T) config.OomResult(Self) {
                return config.unwrapOom(ofImpl({}, slice_items));
            }
        }.of else struct {
            pub fn of(alloc: std.mem.Allocator, slice_items: []const T) config.OomResult(Self) {
                return config.unwrapOom(ofImpl(alloc, slice_items));
            }
        }.of;

        fn ofImpl(alloc: if (config.is_explicit) std.mem.Allocator else void, slice_items: []const T) std.mem.Allocator.Error!Self {
            var s = if (config.is_ambient) Self.init() else Self.init(alloc);
            errdefer s.deinit();
            for (slice_items) |item| try s.addFallible(item);
            return s;
        }

        inline fn getAlloc(self: *const Self) std.mem.Allocator {
            return if (config.is_ambient) mem.allocFor(T) else self.allocator;
        }

        fn makeEmpty(self: *const Self) Self {
            return if (config.is_ambient) Self.init() else Self.init(self.allocator);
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

        pub fn addFallible(self: *Self, item: T) std.mem.Allocator.Error!void {
            try self.raw.put(self.getAlloc(), item, {});
        }

        pub fn add(self: *Self, item: T) config.OomResult(void) {
            return config.unwrapOom(self.addFallible(item));
        }

        pub fn remove(self: *Self, item: T) bool {
            return self.raw.swapRemove(item);
        }

        pub fn contains(self: *const Self, item: T) bool {
            return self.raw.contains(item);
        }

        pub fn items(self: *const Self) []const T {
            return self.raw.keys();
        }

        pub const __zhigh_for_slice = items;

        pub fn unionWith(self: *const Self, other: *const Self) config.OomResult(Self) {
            return config.unwrapOom(self.unionWithFallible(other));
        }

        fn unionWithFallible(self: *const Self, other: *const Self) std.mem.Allocator.Error!Self {
            var out = self.makeEmpty();
            errdefer out.deinit();
            for (self.items()) |it| try out.addFallible(it);
            for (other.items()) |it| try out.addFallible(it);
            return out;
        }

        pub fn intersect(self: *const Self, other: *const Self) config.OomResult(Self) {
            return config.unwrapOom(self.intersectFallible(other));
        }

        fn intersectFallible(self: *const Self, other: *const Self) std.mem.Allocator.Error!Self {
            var out = self.makeEmpty();
            errdefer out.deinit();
            for (self.items()) |it| {
                if (other.contains(it)) try out.addFallible(it);
            }
            return out;
        }

        pub fn difference(self: *const Self, other: *const Self) config.OomResult(Self) {
            return config.unwrapOom(self.differenceFallible(other));
        }

        fn differenceFallible(self: *const Self, other: *const Self) std.mem.Allocator.Error!Self {
            var out = self.makeEmpty();
            errdefer out.deinit();
            for (self.items()) |it| {
                if (!other.contains(it)) try out.addFallible(it);
            }
            return out;
        }

        pub fn isSubsetOf(self: *const Self, other: *const Self) bool {
            for (self.items()) |it| {
                if (!other.contains(it)) return false;
            }
            return true;
        }

        pub fn eql(self: *const Self, other: Self) bool {
            if (self.count() != other.count()) return false;
            for (self.items()) |it| {
                if (!other.contains(it)) return false;
            }
            return true;
        }

        pub fn jsonStringify(self: *const Self, jw: anytype) !void {
            try jw.write(self.items());
        }

        pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            if (.array_begin != try source.next()) return error.UnexpectedToken;
            var out = if (comptime config.is_ambient) Self.init() else Self.init(alloc);
            errdefer out.deinit();
            while (true) {
                switch (try source.peekNextTokenType()) {
                    .array_end => {
                        _ = try source.next();
                        break;
                    },
                    else => {
                        const item = try std.json.innerParse(T, alloc, source, options);
                        try out.addFallible(item);
                    },
                }
            }
            return out;
        }
    };
}
