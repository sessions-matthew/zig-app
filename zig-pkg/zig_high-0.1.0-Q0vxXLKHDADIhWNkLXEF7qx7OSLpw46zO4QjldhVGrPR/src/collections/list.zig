//! Contiguous Data-Oriented `List(T)` with Kotlin-inspired functional pipelines.
//! In `.ambient` mode, `List(T)` is zero-value ready (`= .{}`), 24 bytes (no stored allocator),
//! and routes pointer-free elements to `GC_malloc_atomic`.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");
const traits = @import("traits.zig");
const fn_traits = @import("fn_traits.zig");
const map_mod = @import("map.zig");
const seq_mod = @import("seq.zig");

pub fn List(comptime T: type) type {
    return struct {
        const Self = @This();

        raw: std.ArrayList(T) = .empty,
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
            var self = if (config.is_ambient) Self.init() else Self.init(alloc);
            errdefer self.deinit();
            try self.appendSliceFallible(slice_items);
            return self;
        }

        pub const withCapacity = if (config.is_ambient) struct {
            pub fn withCapacity(cap: usize) config.OomResult(Self) {
                return config.unwrapOom(withCapImpl({}, cap));
            }
        }.withCapacity else struct {
            pub fn withCapacity(alloc: std.mem.Allocator, cap: usize) config.OomResult(Self) {
                return config.unwrapOom(withCapImpl(alloc, cap));
            }
        }.withCapacity;

        fn withCapImpl(alloc: if (config.is_explicit) std.mem.Allocator else void, cap: usize) std.mem.Allocator.Error!Self {
            var self = if (config.is_ambient) Self.init() else Self.init(alloc);
            errdefer self.deinit();
            try self.ensureCapacityFallible(cap);
            return self;
        }

        inline fn allocFor(self: *const Self, comptime Elem: type) std.mem.Allocator {
            return if (config.is_ambient) mem.allocFor(Elem) else self.allocator;
        }

        fn makeOther(self: *const Self, comptime Elem: type) List(Elem) {
            return if (config.is_ambient) List(Elem).init() else List(Elem).init(self.allocator);
        }

        pub fn deinit(self: *Self) void {
            self.raw.deinit(self.allocFor(T));
        }

        pub fn clear(self: *Self) void {
            self.raw.clearRetainingCapacity();
        }

        pub fn len(self: *const Self) usize {
            return self.raw.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.raw.items.len == 0;
        }

        pub fn items(self: *Self) []T {
            return self.raw.items;
        }

        pub fn constItems(self: *const Self) []const T {
            return self.raw.items;
        }

        pub const __zhigh_for_slice = constItems;
        pub const __zhigh_for_slice_mut = items;

        pub fn truncate(self: *Self, new_len: usize) void {
            if (new_len < self.raw.items.len) {
                self.raw.shrinkRetainingCapacity(new_len);
            }
        }

        pub fn extendSeqFallible(self: *Self, sequence: anytype) std.mem.Allocator.Error!void {
            var copy = sequence;
            while (copy.next()) |item| {
                try self.appendFallible(item);
            }
        }

        pub fn extendSeq(self: *Self, sequence: anytype) config.OomResult(void) {
            return config.unwrapOom(self.extendSeqFallible(sequence));
        }

        pub fn ensureCapacityFallible(self: *Self, cap: usize) std.mem.Allocator.Error!void {
            try self.raw.ensureTotalCapacity(self.allocFor(T), cap);
        }

        pub fn ensureCapacity(self: *Self, cap: usize) config.OomResult(void) {
            return config.unwrapOom(self.ensureCapacityFallible(cap));
        }

        pub fn appendFallible(self: *Self, value: T) std.mem.Allocator.Error!void {
            try self.raw.append(self.allocFor(T), value);
        }

        pub fn append(self: *Self, value: T) config.OomResult(void) {
            return config.unwrapOom(self.appendFallible(value));
        }

        pub const push = append;

        pub fn appendSliceFallible(self: *Self, slice_items: []const T) std.mem.Allocator.Error!void {
            try self.raw.appendSlice(self.allocFor(T), slice_items);
        }

        pub fn appendSlice(self: *Self, slice_items: []const T) config.OomResult(void) {
            return config.unwrapOom(self.appendSliceFallible(slice_items));
        }

        pub fn pop(self: *Self) ?T {
            return self.raw.pop();
        }

        pub fn swapRemove(self: *Self, index: usize) T {
            return self.raw.swapRemove(index);
        }

        pub fn orderedRemove(self: *Self, index: usize) T {
            return self.raw.orderedRemove(index);
        }

        pub fn get(self: *const Self, index: usize) ?T {
            if (index >= self.raw.items.len) return null;
            return self.raw.items[index];
        }

        pub fn firstOrNull(self: *const Self) ?T {
            return self.get(0);
        }

        pub fn lastOrNull(self: *const Self) ?T {
            if (self.raw.items.len == 0) return null;
            return self.raw.items[self.raw.items.len - 1];
        }

        pub fn contains(self: *const Self, needle: T) bool {
            return self.indexOf(needle) != null;
        }

        pub fn indexOf(self: *const Self, needle: T) ?usize {
            for (self.raw.items, 0..) |item, i| {
                if (traits.autoEql(T, item, needle)) return i;
            }
            return null;
        }

        pub fn seq(self: *const Self) @TypeOf(seq_mod.fromSlice(T, &.{})) {
            return seq_mod.fromSlice(T, self.raw.items);
        }

        pub fn seqPtr(self: *const Self) @TypeOf(seq_mod.fromSlicePtr(T, &.{})) {
            return seq_mod.fromSlicePtr(T, self.raw.items);
        }

        pub fn map(self: *const Self, mapper: anytype) config.OomResult(List(fn_traits.ReturnType1(@TypeOf(mapper), T))) {
            return config.unwrapOom(self.mapFallible(mapper));
        }

        fn mapFallible(self: *const Self, mapper: anytype) std.mem.Allocator.Error!List(fn_traits.ReturnType1(@TypeOf(mapper), T)) {
            const Out = fn_traits.ReturnType1(@TypeOf(mapper), T);
            var out = self.makeOther(Out);
            errdefer out.deinit();
            try out.ensureCapacityFallible(self.raw.items.len);
            for (self.raw.items) |item| {
                try out.appendFallible(fn_traits.call1(mapper, item));
            }
            return out;
        }

        pub fn filter(self: *const Self, pred: anytype) config.OomResult(Self) {
            return config.unwrapOom(self.filterFallible(pred));
        }

        fn filterFallible(self: *const Self, pred: anytype) std.mem.Allocator.Error!Self {
            var out = self.makeOther(T);
            errdefer out.deinit();
            for (self.raw.items) |item| {
                if (fn_traits.call1(pred, item)) try out.appendFallible(item);
            }
            return out;
        }

        pub fn flatMap(self: *const Self, mapper: anytype) config.OomResult(List(std.meta.Elem(fn_traits.ReturnType1(@TypeOf(mapper), T)))) {
            return config.unwrapOom(self.flatMapFallible(mapper));
        }

        fn flatMapFallible(self: *const Self, mapper: anytype) std.mem.Allocator.Error!List(std.meta.Elem(fn_traits.ReturnType1(@TypeOf(mapper), T))) {
            const OutSlice = fn_traits.ReturnType1(@TypeOf(mapper), T);
            const Out = std.meta.Elem(OutSlice);
            var out = self.makeOther(Out);
            errdefer out.deinit();
            for (self.raw.items) |item| {
                try out.appendSliceFallible(fn_traits.call1(mapper, item));
            }
            return out;
        }

        pub fn fold(self: *const Self, initial: anytype, reducer: anytype) fn_traits.FoldAccType(T, @TypeOf(initial), @TypeOf(reducer)) {
            const Acc = fn_traits.FoldAccType(T, @TypeOf(initial), @TypeOf(reducer));
            var acc: Acc = initial;
            for (self.raw.items) |item| {
                acc = fn_traits.call2(reducer, acc, item);
            }
            return acc;
        }

        pub fn reduce(self: *const Self, reducer: anytype) ?T {
            if (self.raw.items.len == 0) return null;
            var acc = self.raw.items[0];
            for (self.raw.items[1..]) |item| {
                acc = fn_traits.call2(reducer, acc, item);
            }
            return acc;
        }

        pub fn sum(self: *const Self) T {
            var acc: T = 0;
            for (self.raw.items) |item| acc += item;
            return acc;
        }

        pub fn min(self: *const Self) ?T {
            if (self.raw.items.len == 0) return null;
            var best = self.raw.items[0];
            for (self.raw.items[1..]) |item| {
                if (item < best) best = item;
            }
            return best;
        }

        pub fn max(self: *const Self) ?T {
            if (self.raw.items.len == 0) return null;
            var best = self.raw.items[0];
            for (self.raw.items[1..]) |item| {
                if (item > best) best = item;
            }
            return best;
        }

        pub fn any(self: *const Self, pred: anytype) bool {
            for (self.raw.items) |item| {
                if (fn_traits.call1(pred, item)) return true;
            }
            return false;
        }

        pub fn all(self: *const Self, pred: anytype) bool {
            for (self.raw.items) |item| {
                if (!fn_traits.call1(pred, item)) return false;
            }
            return true;
        }

        pub fn none(self: *const Self, pred: anytype) bool {
            return !self.any(pred);
        }

        pub fn count(self: *const Self, pred: anytype) usize {
            var n: usize = 0;
            for (self.raw.items) |item| {
                if (fn_traits.call1(pred, item)) n += 1;
            }
            return n;
        }

        pub fn find(self: *const Self, pred: anytype) ?T {
            for (self.raw.items) |item| {
                if (fn_traits.call1(pred, item)) return item;
            }
            return null;
        }

        pub fn findIndex(self: *const Self, pred: anytype) ?usize {
            for (self.raw.items, 0..) |item, i| {
                if (fn_traits.call1(pred, item)) return i;
            }
            return null;
        }

        pub fn findMap(self: *const Self, mapper: anytype) fn_traits.ReturnType1(@TypeOf(mapper), T) {
            const Ret = fn_traits.ReturnType1(@TypeOf(mapper), T);
            comptime {
                if (@typeInfo(Ret) != .optional) {
                    @compileError("List.findMap mapper must return an optional type, found " ++ @typeName(Ret));
                }
            }
            for (self.raw.items) |item| {
                if (fn_traits.call1(mapper, item)) |mapped| return mapped;
            }
            return null;
        }

        pub const PartitionResult = struct {
            matching: Self,
            rest: Self,

            pub fn deinit(self: *@This()) void {
                self.matching.deinit();
                self.rest.deinit();
            }
        };

        pub fn partition(self: *const Self, pred: anytype) config.OomResult(PartitionResult) {
            return config.unwrapOom(self.partitionFallible(pred));
        }

        fn partitionFallible(self: *const Self, pred: anytype) std.mem.Allocator.Error!PartitionResult {
            var matching = self.makeOther(T);
            errdefer matching.deinit();
            var rest = self.makeOther(T);
            errdefer rest.deinit();

            for (self.raw.items) |item| {
                if (fn_traits.call1(pred, item)) {
                    try matching.appendFallible(item);
                } else {
                    try rest.appendFallible(item);
                }
            }
            return .{ .matching = matching, .rest = rest };
        }

        /// Returns contiguous zero-copy slice chunks of up to `chunk_size` elements.
        pub fn chunked(self: *const Self, chunk_size: usize) config.OomResult(List([]const T)) {
            return config.unwrapOom(self.chunkedFallible(chunk_size));
        }

        fn chunkedFallible(self: *const Self, chunk_size: usize) std.mem.Allocator.Error!List([]const T) {
            std.debug.assert(chunk_size > 0);
            var out = self.makeOther([]const T);
            errdefer out.deinit();
            var i: usize = 0;
            while (i < self.raw.items.len) : (i += chunk_size) {
                const end = @min(i + chunk_size, self.raw.items.len);
                try out.appendFallible(self.raw.items[i..end]);
            }
            return out;
        }

        /// Returns sliding slice windows of `size` advancing by `step`.
        pub fn windowed(self: *const Self, size: usize, step: usize) config.OomResult(List([]const T)) {
            return config.unwrapOom(self.windowedFallible(size, step));
        }

        fn windowedFallible(self: *const Self, size: usize, step: usize) std.mem.Allocator.Error!List([]const T) {
            std.debug.assert(size > 0 and step > 0);
            var out = self.makeOther([]const T);
            errdefer out.deinit();
            if (self.raw.items.len < size) return out;
            var i: usize = 0;
            while (i + size <= self.raw.items.len) : (i += step) {
                try out.appendFallible(self.raw.items[i .. i + size]);
            }
            return out;
        }

        pub fn take(self: *const Self, n: usize) config.OomResult(Self) {
            return config.unwrapOom(self.takeFallible(n));
        }

        fn takeFallible(self: *const Self, n: usize) std.mem.Allocator.Error!Self {
            var out = self.makeOther(T);
            errdefer out.deinit();
            try out.appendSliceFallible(self.raw.items[0..@min(n, self.raw.items.len)]);
            return out;
        }

        pub fn drop(self: *const Self, n: usize) config.OomResult(Self) {
            return config.unwrapOom(self.dropFallible(n));
        }

        fn dropFallible(self: *const Self, n: usize) std.mem.Allocator.Error!Self {
            var out = self.makeOther(T);
            errdefer out.deinit();
            const start = @min(n, self.raw.items.len);
            try out.appendSliceFallible(self.raw.items[start..]);
            return out;
        }

        pub fn reversed(self: *const Self) config.OomResult(Self) {
            return config.unwrapOom(self.reversedFallible());
        }

        fn reversedFallible(self: *const Self) std.mem.Allocator.Error!Self {
            var out = self.makeOther(T);
            errdefer out.deinit();
            try out.ensureCapacityFallible(self.raw.items.len);
            var i = self.raw.items.len;
            while (i > 0) {
                i -= 1;
                try out.appendFallible(self.raw.items[i]);
            }
            return out;
        }

        pub fn sortInPlace(self: *Self, comptime lessThan: fn (void, T, T) bool) void {
            std.mem.sort(T, self.raw.items, {}, lessThan);
        }

        pub fn sortedBy(self: *const Self, comptime lessThan: fn (void, T, T) bool) config.OomResult(Self) {
            return config.unwrapOom(self.sortedByFallible(lessThan));
        }

        fn sortedByFallible(self: *const Self, comptime lessThan: fn (void, T, T) bool) std.mem.Allocator.Error!Self {
            var out = self.makeOther(T);
            errdefer out.deinit();
            try out.appendSliceFallible(self.raw.items);
            out.sortInPlace(lessThan);
            return out;
        }

        pub fn sortInPlaceByField(self: *Self, comptime field_tag: anytype) void {
            const fname = @tagName(field_tag);
            const cmp = struct {
                fn lessThan(_: void, a: T, b: T) bool {
                    return @field(a, fname) < @field(b, fname);
                }
            }.lessThan;
            self.sortInPlace(cmp);
        }

        pub fn sortedByField(self: *const Self, comptime field_tag: anytype) config.OomResult(Self) {
            const fname = @tagName(field_tag);
            const cmp = struct {
                fn lessThan(_: void, a: T, b: T) bool {
                    return @field(a, fname) < @field(b, fname);
                }
            }.lessThan;
            return self.sortedBy(cmp);
        }

        pub fn forEach(self: *const Self, action: anytype) void {
            for (self.raw.items) |item| {
                _ = fn_traits.call1(action, item);
            }
        }

        pub fn forEachMut(self: *Self, action: anytype) void {
            for (self.raw.items) |*item| {
                _ = fn_traits.call1(action, item);
            }
        }

        /// Filters items in-place, preserving relative order of elements matching `pred`.
        pub fn retain(self: *Self, pred: anytype) void {
            var write_idx: usize = 0;
            for (self.raw.items) |item| {
                if (fn_traits.call1(pred, item)) {
                    self.raw.items[write_idx] = item;
                    write_idx += 1;
                }
            }
            self.raw.items.len = write_idx;
        }

        /// In-place sort using any 2-arg comparator (`Fn`, `op.asc()`, `op.descBy(.hp)`, `bind`, or `lam`).
        pub fn sortWith(self: *Self, cmp: anytype) void {
            const stored = fn_traits.toStored(cmp);
            const Ctx = @TypeOf(stored);
            const Adapter = struct {
                fn lessThan(ctx: Ctx, a: T, b: T) bool {
                    return fn_traits.call2(ctx, a, b);
                }
            };
            std.mem.sort(T, self.raw.items, stored, Adapter.lessThan);
        }

        /// Returns a sorted copy using any 2-arg comparator (`Fn`, `op.desc()`, `op.descBy(.hp)`, `bind`, or `lam`).
        pub fn sortedWith(self: *const Self, cmp: anytype) config.OomResult(Self) {
            return config.unwrapOom(self.sortedWithFallible(cmp));
        }

        /// Groups elements of this list into `Map(K, List(T))` by key selector.
        pub fn groupBy(self: *const Self, key_fn: anytype) config.OomResult(map_mod.Map(fn_traits.ReturnType1(@TypeOf(key_fn), T), Self)) {
            const K = fn_traits.ReturnType1(@TypeOf(key_fn), T);
            return if (comptime config.is_ambient)
                map_mod.groupBy(T, K, self.constItems(), key_fn)
            else
                map_mod.groupBy(self.allocator, T, K, self.constItems(), key_fn);
        }

        /// Indexes elements of this list into `Map(K, T)` by key selector.
        pub fn associateBy(self: *const Self, key_fn: anytype) config.OomResult(map_mod.Map(fn_traits.ReturnType1(@TypeOf(key_fn), T), T)) {
            const K = fn_traits.ReturnType1(@TypeOf(key_fn), T);
            return if (comptime config.is_ambient)
                map_mod.associateBy(T, K, self.constItems(), key_fn)
            else
                map_mod.associateBy(self.allocator, T, K, self.constItems(), key_fn);
        }

        fn sortedWithFallible(self: *const Self, cmp: anytype) std.mem.Allocator.Error!Self {
            var out = self.makeOther(T);
            errdefer out.deinit();
            try out.appendSliceFallible(self.raw.items);
            out.sortWith(cmp);
            return out;
        }

        pub fn eql(self: *const Self, other: Self) bool {
            if (self.raw.items.len != other.raw.items.len) return false;
            if (comptime traits.canMemEql(T)) {
                return std.mem.eql(T, self.raw.items, other.raw.items);
            }
            for (self.raw.items, other.raw.items) |a, b| {
                if (!traits.autoEql(T, a, b)) return false;
            }
            return true;
        }

        pub fn jsonStringify(self: *const Self, jw: anytype) !void {
            try jw.write(self.constItems());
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
                        try out.appendFallible(item);
                    },
                }
            }
            return out;
        }
    };
}
