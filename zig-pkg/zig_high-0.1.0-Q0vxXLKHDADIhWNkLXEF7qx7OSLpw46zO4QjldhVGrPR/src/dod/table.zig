//! Comptime Struct-of-Arrays (SoA) `Table(Row)` built on `std.MultiArrayList(Row)`.
//! Zero-value ready (`= .{}`) in `.ambient` mode; routes pointer-free rows to `GC_malloc_atomic`.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");
const collections = @import("collections");

pub fn Table(comptime Row: type) type {
    return struct {
        const Self = @This();
        const SoA = std.MultiArrayList(Row);
        pub const Field = SoA.Field;

        soa: SoA = .empty,
        allocator: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

        pub const init = if (config.is_ambient) struct {
            pub fn init() Self {
                return .{};
            }
        }.init else struct {
            pub fn init(alloc: std.mem.Allocator) Self {
                return .{ .soa = .empty, .allocator = alloc };
            }
        }.init;

        inline fn getAlloc(self: *const Self) std.mem.Allocator {
            return if (config.is_ambient) mem.allocFor(Row) else self.allocator;
        }

        pub fn deinit(self: *Self) void {
            self.soa.deinit(self.getAlloc());
        }

        pub fn clear(self: *Self) void {
            self.soa.shrinkRetainingCapacity(0);
        }

        pub fn len(self: *const Self) usize {
            return self.soa.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.soa.len == 0;
        }

        pub fn ensureCapacity(self: *Self, cap: usize) config.OomResult(void) {
            return config.unwrapOom(self.soa.ensureTotalCapacity(self.getAlloc(), cap));
        }

        /// Appends a row and returns its current row index.
        pub fn insert(self: *Self, row: Row) config.OomResult(usize) {
            return config.unwrapOom(self.insertFallible(row));
        }

        pub fn insertFallible(self: *Self, row: Row) std.mem.Allocator.Error!usize {
            const idx = self.soa.len;
            try self.soa.append(self.getAlloc(), row);
            return idx;
        }

        pub const append = insert;

        pub fn swapRemove(self: *Self, index: usize) void {
            self.soa.swapRemove(index);
        }

        pub fn get(self: *const Self, index: usize) Row {
            return self.soa.get(index);
        }

        pub fn set(self: *Self, index: usize, row: Row) void {
            self.soa.set(index, row);
        }

        /// Returns a contiguous mutable slice for a single column (ideal for cache-linear & SIMD loops).
        pub fn column(self: *Self, comptime field: Field) []@FieldType(Row, @tagName(field)) {
            return self.soa.items(field);
        }

        pub fn constColumn(self: *const Self, comptime field: Field) []const @FieldType(Row, @tagName(field)) {
            return self.soa.items(field);
        }

        pub fn countWhere(self: *const Self, pred: anytype) usize {
            var n: usize = 0;
            for (0..self.soa.len) |i| {
                if (collections.fn_traits.call1(pred, self.soa.get(i))) n += 1;
            }
            return n;
        }

        pub fn filterIndices(self: *const Self, pred: anytype) config.OomResult(collections.List(u32)) {
            return config.unwrapOom(self.filterIndicesFallible(pred));
        }

        fn filterIndicesFallible(self: *const Self, pred: anytype) std.mem.Allocator.Error!collections.List(u32) {
            var out = if (config.is_ambient)
                collections.List(u32).init()
            else
                collections.List(u32).init(self.allocator);
            errdefer out.deinit();

            for (0..self.soa.len) |i| {
                if (collections.fn_traits.call1(pred, self.soa.get(i))) {
                    try out.appendFallible(@intCast(i));
                }
            }
            return out;
        }

        pub fn jsonStringify(self: *const Self, jw: anytype) !void {
            try jw.beginArray();
            for (0..self.soa.len) |i| {
                try jw.write(self.soa.get(i));
            }
            try jw.endArray();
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
                        const row = try std.json.innerParse(Row, alloc, source, options);
                        _ = try out.insertFallible(row);
                    },
                }
            }
            return out;
        }
    };
}
