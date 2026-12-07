//! Zero-allocation composable pipeline combinators (`zhigh.op`):
//! `gt`, `lt`, `gte`, `lte`, `eq`, `neq`, `add`, `sub`, `mul`, `div`,
//! `not`, `and_`, `or_`, `pipe`, `field`, `fieldEq`, `fieldGt`, `fieldLt`,
//! `startsWith`, `endsWith`, `containsStr`, `nonEmpty`, `asc`, `desc`, `ascBy`, `descBy`.
//!
//! Combinators also expose fluent chaining methods (`.then(next)`, `.and_(other)`, `.or_(other)`),
//! e.g. `op.fieldEq(.healthy, true).and_(op.fieldGt(.rps, 500))` or
//! `op.field(.rps).then(op.add(100)).then(op.mul(2))`.

const std = @import("std");
const traits = @import("traits.zig");

fn RuntimeValType(comptime T: type) type {
    return switch (T) {
        comptime_int => i64,
        comptime_float => f64,
        else => switch (@typeInfo(T)) {
            .pointer => |p| blk: {
                if (p.size == .one and p.attrs.@"const") {
                    switch (@typeInfo(p.child)) {
                        .array => |arr| if (arr.child == u8) break :blk []const u8,
                        else => {},
                    }
                }
                break :blk T;
            },
            else => T,
        },
    };
}

inline fn isStringStruct(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "bytes");
}

inline fn isByteSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

inline fn coerceLike(comptime Target: type, val: anytype) Target {
    const V = @TypeOf(val);
    if (V == Target) return val;
    return switch (@typeInfo(Target)) {
        .float => switch (@typeInfo(V)) {
            .int, .comptime_int => @floatFromInt(val),
            .float, .comptime_float => @floatCast(val),
            else => val,
        },
        .int => switch (@typeInfo(V)) {
            .int, .comptime_int => @intCast(val),
            .float, .comptime_float => @intFromFloat(val),
            else => val,
        },
        else => val,
    };
}

inline fn compareOrdered(comptime op: CmpOp, lhs: anytype, val: anytype) bool {
    const L = @TypeOf(lhs);
    if (comptime isStringStruct(L)) {
        const s = (&lhs).bytes();
        const rhs: []const u8 = if (comptime isStringStruct(@TypeOf(val))) (&val).bytes() else val;
        return switch (op) {
            .eq => std.mem.eql(u8, s, rhs),
            .neq => !std.mem.eql(u8, s, rhs),
            else => @compileError("Ordering combinator not supported on String; use eq/neq"),
        };
    }
    if (comptime isByteSlice(L)) {
        const s: []const u8 = lhs;
        const rhs: []const u8 = if (comptime isStringStruct(@TypeOf(val))) (&val).bytes() else val;
        return switch (op) {
            .eq => std.mem.eql(u8, s, rhs),
            .neq => !std.mem.eql(u8, s, rhs),
            else => @compileError("Ordering combinator not supported on byte slices; use eq/neq"),
        };
    }
    const rhs = coerceLike(L, val);
    return switch (op) {
        .gt => lhs > rhs,
        .lt => lhs < rhs,
        .gte => lhs >= rhs,
        .lte => lhs <= rhs,
        .eq => lhs == rhs,
        .neq => lhs != rhs,
    };
}

const CmpOp = enum { gt, lt, gte, lte, eq, neq };
const ArithOp = enum { add, sub, mul, div };

fn PipeReturnType(comptime F1: type, comptime F2: type, comptime Item: type) type {
    return traits.ReturnType1(F2, traits.ReturnType1(F1, Item));
}

pub fn PipeCombinator(comptime F1: type, comptime F2: type) type {
    return struct {
        f1: F1,
        f2: F2,

        pub fn call(self: @This(), item: anytype) PipeReturnType(F1, F2, @TypeOf(item)) {
            return traits.call1(self.f2, traits.call1(self.f1, item));
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

fn BinaryPredCombinator(comptime P1: type, comptime P2: type, comptime is_and: bool) type {
    return struct {
        p1: P1,
        p2: P2,

        pub fn call(self: @This(), item: anytype) bool {
            if (comptime is_and) {
                return traits.call1(self.p1, item) and traits.call1(self.p2, item);
            } else {
                return traits.call1(self.p1, item) or traits.call1(self.p2, item);
            }
        }

        pub fn and_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), true) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn or_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), false) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

fn CmpCombinator(comptime T: type, comptime op: CmpOp) type {
    return struct {
        val: T,

        pub fn call(self: @This(), item: anytype) bool {
            return compareOrdered(op, item, self.val);
        }

        pub fn and_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), true) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn or_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), false) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

fn ArithCombinator(comptime T: type, comptime op: ArithOp) type {
    return struct {
        val: T,

        pub fn call(self: @This(), item: anytype) @TypeOf(item) {
            const ItemT = @TypeOf(item);
            const rhs = coerceLike(ItemT, self.val);
            return switch (op) {
                .add => item + rhs,
                .sub => item - rhs,
                .mul => item * rhs,
                .div => @divTrunc(item, rhs),
            };
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

fn NotCombinator(comptime Pred: type) type {
    return struct {
        pred: Pred,

        pub fn call(self: @This(), item: anytype) bool {
            return !traits.call1(self.pred, item);
        }

        pub fn and_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), true) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn or_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), false) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

fn FieldCombinator(comptime tag_name: []const u8) type {
    return struct {
        pub fn call(_: @This(), row: anytype) @TypeOf(@field(row, tag_name)) {
            return @field(row, tag_name);
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

fn FieldCmpCombinator(comptime tag_name: []const u8, comptime T: type, comptime op: CmpOp) type {
    return struct {
        val: T,

        pub fn call(self: @This(), row: anytype) bool {
            return compareOrdered(op, @field(row, tag_name), self.val);
        }

        pub fn and_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), true) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn or_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), false) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

const StrPredKind = enum { starts_with, ends_with, contains };

fn StrPredCombinator(comptime kind: StrPredKind) type {
    return struct {
        needle: []const u8,

        pub fn call(self: @This(), item: anytype) bool {
            const ItemT = @TypeOf(item);
            const hay: []const u8 = if (comptime isStringStruct(ItemT)) (&item).bytes() else item;
            return switch (kind) {
                .starts_with => std.mem.startsWith(u8, hay, self.needle),
                .ends_with => std.mem.endsWith(u8, hay, self.needle),
                .contains => std.mem.indexOf(u8, hay, self.needle) != null,
            };
        }

        pub fn and_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), true) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn or_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), false) {
            return .{ .p1 = self, .p2 = traits.toStored(other) };
        }

        pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
            return .{ .f1 = self, .f2 = traits.toStored(next) };
        }
    };
}

const NonEmptyCombinator = struct {
    pub fn call(_: @This(), item: anytype) bool {
        const ItemT = @TypeOf(item);
        if (comptime isStringStruct(ItemT)) return !(&item).isEmpty();
        if (comptime @typeInfo(ItemT) == .@"struct" and @hasDecl(ItemT, "isEmpty")) return !item.isEmpty();
        if (comptime @typeInfo(ItemT) == .pointer and @typeInfo(ItemT).pointer.size == .slice) return item.len > 0;
        if (comptime @typeInfo(ItemT) == .@"struct" and @hasField(ItemT, "len")) return item.len > 0;
        @compileError("op.nonEmpty requires a slice, String, or collection with isEmpty()");
    }

    pub fn and_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), true) {
        return .{ .p1 = self, .p2 = traits.toStored(other) };
    }

    pub fn or_(self: @This(), other: anytype) BinaryPredCombinator(@This(), traits.StoredFn(@TypeOf(other)), false) {
        return .{ .p1 = self, .p2 = traits.toStored(other) };
    }

    pub fn then(self: @This(), next: anytype) PipeCombinator(@This(), traits.StoredFn(@TypeOf(next))) {
        return .{ .f1 = self, .f2 = traits.toStored(next) };
    }
};

fn OrderCombinator(comptime is_asc: bool) type {
    return struct {
        pub fn call(_: @This(), a: anytype, b: anytype) bool {
            const T = @TypeOf(a);
            if (comptime isStringStruct(T)) {
                const ord = std.mem.order((&a).bytes(), (&b).bytes());
                return if (comptime is_asc) ord == .lt else ord == .gt;
            }
            if (comptime isByteSlice(T)) {
                const ord = std.mem.order(a, b);
                return if (comptime is_asc) ord == .lt else ord == .gt;
            }
            return if (comptime is_asc) a < b else a > b;
        }
    };
}

fn FieldOrderCombinator(comptime tag_name: []const u8, comptime is_asc: bool) type {
    return struct {
        pub fn call(_: @This(), a: anytype, b: anytype) bool {
            const fa = @field(a, tag_name);
            const fb = @field(b, tag_name);
            const ord: OrderCombinator(is_asc) = .{};
            return ord.call(fa, fb);
        }
    };
}

inline fn tagSlice(comptime tag: anytype) []const u8 {
    return switch (@typeInfo(@TypeOf(tag))) {
        .enum_literal => @tagName(tag),
        else => @as([]const u8, tag),
    };
}

pub fn gt(val: anytype) CmpCombinator(RuntimeValType(@TypeOf(val)), .gt) {
    return .{ .val = val };
}

pub fn lt(val: anytype) CmpCombinator(RuntimeValType(@TypeOf(val)), .lt) {
    return .{ .val = val };
}

pub fn gte(val: anytype) CmpCombinator(RuntimeValType(@TypeOf(val)), .gte) {
    return .{ .val = val };
}

pub fn lte(val: anytype) CmpCombinator(RuntimeValType(@TypeOf(val)), .lte) {
    return .{ .val = val };
}

pub fn eq(val: anytype) CmpCombinator(RuntimeValType(@TypeOf(val)), .eq) {
    return .{ .val = val };
}

pub fn neq(val: anytype) CmpCombinator(RuntimeValType(@TypeOf(val)), .neq) {
    return .{ .val = val };
}

pub fn add(val: anytype) ArithCombinator(RuntimeValType(@TypeOf(val)), .add) {
    return .{ .val = val };
}

pub fn sub(val: anytype) ArithCombinator(RuntimeValType(@TypeOf(val)), .sub) {
    return .{ .val = val };
}

pub fn mul(val: anytype) ArithCombinator(RuntimeValType(@TypeOf(val)), .mul) {
    return .{ .val = val };
}

pub fn div(val: anytype) ArithCombinator(RuntimeValType(@TypeOf(val)), .div) {
    return .{ .val = val };
}

pub fn not(pred: anytype) NotCombinator(traits.StoredFn(@TypeOf(pred))) {
    return .{ .pred = traits.toStored(pred) };
}

pub fn and_(p1: anytype, p2: anytype) BinaryPredCombinator(traits.StoredFn(@TypeOf(p1)), traits.StoredFn(@TypeOf(p2)), true) {
    return .{ .p1 = traits.toStored(p1), .p2 = traits.toStored(p2) };
}

pub fn or_(p1: anytype, p2: anytype) BinaryPredCombinator(traits.StoredFn(@TypeOf(p1)), traits.StoredFn(@TypeOf(p2)), false) {
    return .{ .p1 = traits.toStored(p1), .p2 = traits.toStored(p2) };
}

/// Function composition `pipe(f1, f2)` evaluating `f2(f1(x))`.
pub fn pipe(f1: anytype, f2: anytype) PipeCombinator(traits.StoredFn(@TypeOf(f1)), traits.StoredFn(@TypeOf(f2))) {
    return .{ .f1 = traits.toStored(f1), .f2 = traits.toStored(f2) };
}

pub fn field(comptime tag: anytype) FieldCombinator(tagSlice(tag)) {
    return .{};
}

pub fn fieldEq(comptime tag: anytype, val: anytype) FieldCmpCombinator(tagSlice(tag), RuntimeValType(@TypeOf(val)), .eq) {
    return .{ .val = val };
}

pub fn fieldGt(comptime tag: anytype, val: anytype) FieldCmpCombinator(tagSlice(tag), RuntimeValType(@TypeOf(val)), .gt) {
    return .{ .val = val };
}

pub fn fieldLt(comptime tag: anytype, val: anytype) FieldCmpCombinator(tagSlice(tag), RuntimeValType(@TypeOf(val)), .lt) {
    return .{ .val = val };
}

pub fn startsWith(prefix: []const u8) StrPredCombinator(.starts_with) {
    return .{ .needle = prefix };
}

pub fn endsWith(suffix: []const u8) StrPredCombinator(.ends_with) {
    return .{ .needle = suffix };
}

pub fn containsStr(needle: []const u8) StrPredCombinator(.contains) {
    return .{ .needle = needle };
}

pub fn nonEmpty() NonEmptyCombinator {
    return .{};
}

pub fn asc() OrderCombinator(true) {
    return .{};
}

pub fn desc() OrderCombinator(false) {
    return .{};
}

pub fn ascBy(comptime tag: anytype) FieldOrderCombinator(tagSlice(tag), true) {
    return .{};
}

pub fn descBy(comptime tag: anytype) FieldOrderCombinator(tagSlice(tag), false) {
    return .{};
}
