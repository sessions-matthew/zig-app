//! Fixed-Capacity POD Ordered Ring / Deduplicated Set (`OrderedRing(T, Cap)`).
//! Snapshot- and hot-reload-safe (zero pointers, zero heap allocation), while offering
//! high-level set membership, wrap-around cursor stepping, `retain`, and lazy `Sequence` views.

const std = @import("std");
const col = @import("collections");

pub fn OrderedRing(comptime T: type, comptime Cap: usize) type {
    comptime {
        if (Cap == 0 or Cap > std.math.maxInt(u16)) {
            @compileError("OrderedRing capacity must be in 1..65535");
        }
    }

    return struct {
        const Self = @This();
        pub const Capacity = Cap;

        items_buf: [Cap]T = @splat(std.mem.zeroes(T)),
        count_val: u16 = 0,

        pub fn len(self: *const Self) usize {
            return @min(@as(usize, self.count_val), Cap);
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len() == 0;
        }

        pub fn clear(self: *Self) void {
            self.items_buf = @splat(std.mem.zeroes(T));
            self.count_val = 0;
        }

        pub fn slice(self: *const Self) []const T {
            return self.items_buf[0..self.len()];
        }

        pub fn sliceMut(self: *Self) []T {
            return self.items_buf[0..self.len()];
        }

        pub const __zhigh_for_slice = slice;
        pub const __zhigh_for_slice_mut = sliceMut;

        pub fn indexOf(self: *const Self, val: T) ?usize {
            for (self.slice(), 0..) |item, i| {
                if (col.traits.autoEql(T, item, val)) return i;
            }
            return null;
        }

        pub fn contains(self: *const Self, val: T) bool {
            return self.indexOf(val) != null;
        }

        pub fn last(self: *const Self) ?T {
            const n = self.len();
            if (n == 0) return null;
            return self.items_buf[n - 1];
        }

        pub fn insert(self: *Self, val: T) bool {
            if (self.contains(val)) return true;
            const n = self.len();
            if (n >= Cap) return false;
            self.items_buf[n] = val;
            self.count_val = @intCast(n + 1);
            return true;
        }

        pub fn remove(self: *Self, val: T) bool {
            const idx = self.indexOf(val) orelse return false;
            const n = self.len();
            var i = idx;
            while (i + 1 < n) : (i += 1) {
                self.items_buf[i] = self.items_buf[i + 1];
            }
            self.items_buf[n - 1] = std.mem.zeroes(T);
            self.count_val = @intCast(n - 1);
            return true;
        }

        pub fn retain(self: *Self, pred: anytype) void {
            const n = self.len();
            var write_idx: usize = 0;
            for (self.items_buf[0..n]) |item| {
                if (col.fn_traits.call1(pred, item)) {
                    self.items_buf[write_idx] = item;
                    write_idx += 1;
                }
            }
            for (write_idx..n) |i| {
                self.items_buf[i] = std.mem.zeroes(T);
            }
            self.count_val = @intCast(write_idx);
        }

        pub fn stepWrap(self: *const Self, current: T, dir: i8) ?T {
            const n = self.len();
            if (n == 0) return null;
            if (n == 1) return self.items_buf[0];
            const cur_pos = self.indexOf(current) orelse 0;
            const next_pos = if (dir < 0)
                (cur_pos + n - 1) % n
            else
                (cur_pos + 1) % n;
            return self.items_buf[next_pos];
        }

        pub fn seq(self: *const Self) @TypeOf(col.seq.fromSlice(T, self.slice())) {
            return col.seq.fromSlice(T, self.slice());
        }
    };
}
