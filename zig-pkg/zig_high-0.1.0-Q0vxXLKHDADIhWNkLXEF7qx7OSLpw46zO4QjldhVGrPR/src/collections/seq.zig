//! Zero-intermediate-allocation lazy Kotlin-style `Sequence` pipelines.
//! Supports bare functions, function pointers, combinators, and stateful closure structs.

const std = @import("std");
const config = @import("config");
const fn_traits = @import("fn_traits.zig");
const list_mod = @import("list.zig");
const set_mod = @import("set.zig");

pub fn Enumerated(comptime T: type) type {
    return struct {
        index: usize,
        value: T,
    };
}

pub fn Sequence(comptime Iter: type) type {
    return struct {
        const Self = @This();
        pub const Item = Iter.Item;

        iter: Iter,

        pub fn next(self: *Self) ?Item {
            return self.iter.next();
        }

        pub fn filter(self: Self, pred: anytype) Sequence(FilterIter(Iter, fn_traits.StoredFn(@TypeOf(pred)))) {
            return .{ .iter = .{ .inner = self.iter, .pred = fn_traits.toStored(pred) } };
        }

        pub fn map(self: Self, mapper: anytype) Sequence(MapIter(Iter, fn_traits.StoredFn(@TypeOf(mapper)))) {
            return .{ .iter = .{ .inner = self.iter, .mapper = fn_traits.toStored(mapper) } };
        }

        pub fn filterMap(self: Self, mapper: anytype) Sequence(FilterMapIter(Iter, fn_traits.StoredFn(@TypeOf(mapper)))) {
            const Ret = fn_traits.ReturnType1(@TypeOf(mapper), Item);
            comptime {
                if (@typeInfo(Ret) != .optional) {
                    @compileError("Sequence.filterMap mapper must return an optional type, found " ++ @typeName(Ret));
                }
            }
            return .{ .iter = .{ .inner = self.iter, .mapper = fn_traits.toStored(mapper) } };
        }

        pub fn take(self: Self, n: usize) Sequence(TakeIter(Iter)) {
            return .{ .iter = .{ .inner = self.iter, .remaining = n } };
        }

        pub fn drop(self: Self, n: usize) Sequence(DropIter(Iter)) {
            return .{ .iter = .{ .inner = self.iter, .to_drop = n } };
        }

        pub fn fold(self: Self, initial: anytype, reducer: anytype) fn_traits.FoldAccType(Item, @TypeOf(initial), @TypeOf(reducer)) {
            const Acc = fn_traits.FoldAccType(Item, @TypeOf(initial), @TypeOf(reducer));
            var copy = self;
            var acc: Acc = initial;
            while (copy.next()) |item| {
                acc = fn_traits.call2(reducer, acc, item);
            }
            return acc;
        }

        pub fn sum(self: Self) Item {
            var copy = self;
            var acc: Item = 0;
            while (copy.next()) |item| {
                acc += item;
            }
            return acc;
        }

        pub fn min(self: Self) ?Item {
            var copy = self;
            var best = copy.next() orelse return null;
            while (copy.next()) |item| {
                if (item < best) best = item;
            }
            return best;
        }

        pub fn max(self: Self) ?Item {
            var copy = self;
            var best = copy.next() orelse return null;
            while (copy.next()) |item| {
                if (item > best) best = item;
            }
            return best;
        }

        pub fn any(self: Self, pred: anytype) bool {
            var copy = self;
            while (copy.next()) |item| {
                if (fn_traits.call1(pred, item)) return true;
            }
            return false;
        }

        pub fn all(self: Self, pred: anytype) bool {
            var copy = self;
            while (copy.next()) |item| {
                if (!fn_traits.call1(pred, item)) return false;
            }
            return true;
        }

        pub fn count(self: Self) usize {
            var copy = self;
            var n: usize = 0;
            while (copy.next() != null) n += 1;
            return n;
        }

        pub fn first(self: Self) ?Item {
            var copy = self;
            return copy.next();
        }

        pub fn find(self: Self, pred: anytype) ?Item {
            var copy = self;
            while (copy.next()) |item| {
                if (fn_traits.call1(pred, item)) return item;
            }
            return null;
        }

        pub fn findIndex(self: Self, pred: anytype) ?usize {
            var copy = self;
            var idx: usize = 0;
            while (copy.next()) |item| {
                if (fn_traits.call1(pred, item)) return idx;
                idx += 1;
            }
            return null;
        }

        pub fn findMap(self: Self, mapper: anytype) fn_traits.ReturnType1(@TypeOf(mapper), Item) {
            const Ret = fn_traits.ReturnType1(@TypeOf(mapper), Item);
            comptime {
                if (@typeInfo(Ret) != .optional) {
                    @compileError("Sequence.findMap mapper must return an optional type, found " ++ @typeName(Ret));
                }
            }
            var copy = self;
            while (copy.next()) |item| {
                if (fn_traits.call1(mapper, item)) |mapped| return mapped;
            }
            return null;
        }

        pub fn forEach(self: Self, action: anytype) void {
            var copy = self;
            while (copy.next()) |item| {
                _ = fn_traits.call1(action, item);
            }
        }

        pub fn collectIntoFallible(self: Self, out: *list_mod.List(Item)) std.mem.Allocator.Error!void {
            return out.extendSeqFallible(self);
        }

        pub fn collectInto(self: Self, out: *list_mod.List(Item)) config.OomResult(void) {
            return out.extendSeq(self);
        }

        pub fn enumerated(self: Self) Sequence(EnumerateIter(Iter)) {
            return .{ .iter = .{ .inner = self.iter } };
        }

        pub const toSet = if (config.is_ambient) struct {
            pub fn toSet(self: Self) config.OomResult(set_mod.Set(Item)) {
                return config.unwrapOom(self.toSetFallible());
            }
        }.toSet else struct {
            pub fn toSet(self: Self, alloc: std.mem.Allocator) config.OomResult(set_mod.Set(Item)) {
                return config.unwrapOom(self.toSetWithAlloc(alloc));
            }
        }.toSet;

        fn toSetFallible(self: Self) std.mem.Allocator.Error!set_mod.Set(Item) {
            var out = set_mod.Set(Item).init();
            errdefer out.deinit();
            var copy = self;
            while (copy.next()) |item| {
                try out.addFallible(item);
            }
            return out;
        }

        fn toSetWithAlloc(self: Self, alloc: std.mem.Allocator) std.mem.Allocator.Error!set_mod.Set(Item) {
            var out = set_mod.Set(Item).init(alloc);
            errdefer out.deinit();
            var copy = self;
            while (copy.next()) |item| {
                try out.addFallible(item);
            }
            return out;
        }

        pub const toList = if (config.is_ambient) struct {
            pub fn toList(self: Self) config.OomResult(list_mod.List(Item)) {
                return config.unwrapOom(self.toListFallible());
            }
        }.toList else struct {
            pub fn toList(self: Self, alloc: std.mem.Allocator) config.OomResult(list_mod.List(Item)) {
                return config.unwrapOom(self.toListWithAlloc(alloc));
            }
        }.toList;

        fn toListFallible(self: Self) std.mem.Allocator.Error!list_mod.List(Item) {
            var out = list_mod.List(Item).init();
            var copy = self;
            while (copy.next()) |item| {
                try out.appendFallible(item);
            }
            return out;
        }

        fn toListWithAlloc(self: Self, alloc: std.mem.Allocator) std.mem.Allocator.Error!list_mod.List(Item) {
            var out = list_mod.List(Item).init(alloc);
            errdefer out.deinit();
            var copy = self;
            while (copy.next()) |item| {
                try out.appendFallible(item);
            }
            return out;
        }
    };
}

fn SliceIter(comptime T: type) type {
    return struct {
        pub const Item = T;
        slice: []const T,
        index: usize = 0,

        pub fn next(self: *@This()) ?T {
            if (self.index >= self.slice.len) return null;
            const v = self.slice[self.index];
            self.index += 1;
            return v;
        }
    };
}

fn RangeIter(comptime T: type) type {
    return struct {
        pub const Item = T;
        current: T,
        end: T,
        step: T,

        pub fn next(self: *@This()) ?T {
            if (self.current >= self.end) return null;
            const v = self.current;
            self.current += self.step;
            return v;
        }
    };
}

fn FilterIter(comptime Inner: type, comptime Pred: type) type {
    return struct {
        pub const Item = Inner.Item;
        inner: Inner,
        pred: Pred,

        pub fn next(self: *@This()) ?Item {
            while (self.inner.next()) |item| {
                if (fn_traits.call1(self.pred, item)) return item;
            }
            return null;
        }
    };
}

fn MapIter(comptime Inner: type, comptime Mapper: type) type {
    return struct {
        pub const Item = fn_traits.ReturnType1(Mapper, Inner.Item);
        inner: Inner,
        mapper: Mapper,

        pub fn next(self: *@This()) ?Item {
            const item = self.inner.next() orelse return null;
            return fn_traits.call1(self.mapper, item);
        }
    };
}

fn FilterMapIter(comptime Inner: type, comptime Mapper: type) type {
    const Ret = fn_traits.ReturnType1(Mapper, Inner.Item);
    const Out = @typeInfo(Ret).optional.child;
    return struct {
        pub const Item = Out;
        inner: Inner,
        mapper: Mapper,

        pub fn next(self: *@This()) ?Out {
            while (self.inner.next()) |item| {
                if (fn_traits.call1(self.mapper, item)) |mapped| return mapped;
            }
            return null;
        }
    };
}

fn TakeIter(comptime Inner: type) type {
    return struct {
        pub const Item = Inner.Item;
        inner: Inner,
        remaining: usize,

        pub fn next(self: *@This()) ?Item {
            if (self.remaining == 0) return null;
            const item = self.inner.next() orelse return null;
            self.remaining -= 1;
            return item;
        }
    };
}

fn DropIter(comptime Inner: type) type {
    return struct {
        pub const Item = Inner.Item;
        inner: Inner,
        to_drop: usize,

        pub fn next(self: *@This()) ?Item {
            while (self.to_drop > 0) : (self.to_drop -= 1) {
                if (self.inner.next() == null) return null;
            }
            return self.inner.next();
        }
    };
}

fn EnumerateIter(comptime Inner: type) type {
    return struct {
        pub const Item = Enumerated(Inner.Item);
        inner: Inner,
        index: usize = 0,

        pub fn next(self: *@This()) ?Item {
            const v = self.inner.next() orelse return null;
            const idx = self.index;
            self.index += 1;
            return .{ .index = idx, .value = v };
        }
    };
}

fn ConstPtrSliceIter(comptime T: type) type {
    return struct {
        pub const Item = *const T;
        slice: []const T,
        index: usize = 0,

        pub fn next(self: *@This()) ?*const T {
            if (self.index >= self.slice.len) return null;
            const v = &self.slice[self.index];
            self.index += 1;
            return v;
        }
    };
}

fn MutSliceIter(comptime T: type) type {
    return struct {
        pub const Item = *T;
        slice: []T,
        index: usize = 0,

        pub fn next(self: *@This()) ?*T {
            if (self.index >= self.slice.len) return null;
            const v = &self.slice[self.index];
            self.index += 1;
            return v;
        }
    };
}

pub fn fromSlice(comptime T: type, slice: []const T) Sequence(SliceIter(T)) {
    return .{ .iter = .{ .slice = slice } };
}

pub fn fromSlicePtr(comptime T: type, slice: []const T) Sequence(ConstPtrSliceIter(T)) {
    return .{ .iter = .{ .slice = slice } };
}

pub fn fromSliceMut(comptime T: type, slice: []T) Sequence(MutSliceIter(T)) {
    return .{ .iter = .{ .slice = slice } };
}

fn IterAdapter(comptime RawIter: type) type {
    const ret_ty = @typeInfo(@TypeOf(RawIter.next)).@"fn".return_type.?;
    const Elem = @typeInfo(ret_ty).optional.child;
    return struct {
        pub const Item = Elem;
        inner: RawIter,

        pub fn next(self: *@This()) ?Elem {
            return self.inner.next();
        }
    };
}

pub fn fromIter(iter: anytype) Sequence(IterAdapter(@TypeOf(iter))) {
    return .{ .iter = .{ .inner = iter } };
}

pub fn range(comptime T: type, start: T, end_exclusive: T) Sequence(RangeIter(T)) {
    return .{ .iter = .{ .current = start, .end = end_exclusive, .step = 1 } };
}

test "fromSlicePtr yields stable pointers into backing storage" {
    const InlineBox = struct {
        buf: [32]u8 = undefined,
        len: usize = 0,
        fn init(s: []const u8) @This() {
            var out = @This(){ .len = s.len };
            @memcpy(out.buf[0..s.len], s);
            return out;
        }
        fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };

    const items = [_]InlineBox{
        InlineBox.init("src/main.zig"),
        InlineBox.init("README.md"),
    };
    var it = fromSlicePtr(InlineBox, &items).map(struct {
        fn call(b: *const InlineBox) []const u8 {
            return b.slice();
        }
    }.call);
    try std.testing.expectEqualStrings("src/main.zig", it.next().?);
    try std.testing.expectEqualStrings("README.md", it.next().?);
    try std.testing.expect(it.next() == null);
}
