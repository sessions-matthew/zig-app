//! 24-byte Data-Oriented Small-String-Optimization (SSO) storage.
//! Strings up to 23 UTF-8 bytes are stored completely inline with zero heap allocation.
//! Static string literals (`fromLiteral`) are tagged as non-owned `.rodata` with zero allocation.

const std = @import("std");
const builtin = @import("builtin");

pub const max_inline: usize = 23;

const is_big_endian = builtin.cpu.arch.endian() == .big;

const InlineRepr = if (is_big_endian) extern struct {
    meta: u8,
    buf: [max_inline]u8,
} else extern struct {
    buf: [max_inline]u8,
    meta: u8,
};

const HeapRepr = if (is_big_endian) extern struct {
    flags_and_len_hi: usize,
    len: usize,
    ptr: [*]const u8,
} else extern struct {
    ptr: [*]const u8,
    len: usize,
    flags_and_len: usize,
};

const META_HEAP_BIT: u8 = 0x80;
const META_OWNED_BIT: u8 = 0x40;
const META_INLINE_LEN_MASK: u8 = 0x3F;

const WORD_HEAP_BIT: usize = @as(usize, 1) << (@bitSizeOf(usize) - 1);
const WORD_OWNED_BIT: usize = @as(usize, 1) << (@bitSizeOf(usize) - 2);

pub const Storage = extern union {
    raw: [24]u8,
    inline_repr: InlineRepr,
    heap_repr: HeapRepr,

    comptime {
        if (@sizeOf(Storage) != 24) @compileError("SSO Storage must be exactly 24 bytes");
        if (@alignOf(Storage) != @alignOf(usize)) @compileError("SSO Storage must be word-aligned");
    }

    pub const empty: Storage = .{
        .raw = @splat(0),
    };

    inline fn metaByte(self: *const Storage) u8 {
        return if (is_big_endian) self.raw[0] else self.raw[23];
    }

    pub inline fn isHeap(self: *const Storage) bool {
        return (self.metaByte() & META_HEAP_BIT) != 0;
    }

    pub inline fn isHeapOwned(self: *const Storage) bool {
        const m = self.metaByte();
        return (m & META_HEAP_BIT) != 0 and (m & META_OWNED_BIT) != 0;
    }

    pub fn fromLiteral(comptime lit: []const u8) Storage {
        if (lit.len <= max_inline) {
            var s: Storage = .empty;
            @memcpy(s.inline_repr.buf[0..lit.len], lit);
            s.inline_repr.meta = @intCast(lit.len);
            return s;
        }
        return .{
            .heap_repr = if (is_big_endian) .{
                .flags_and_len_hi = WORD_HEAP_BIT,
                .len = lit.len,
                .ptr = lit.ptr,
            } else .{
                .ptr = lit.ptr,
                .len = lit.len,
                .flags_and_len = WORD_HEAP_BIT,
            },
        };
    }

    pub fn fromBytes(alloc: std.mem.Allocator, data: []const u8) !Storage {
        if (data.len <= max_inline) {
            var s: Storage = .empty;
            @memcpy(s.inline_repr.buf[0..data.len], data);
            s.inline_repr.meta = @intCast(data.len);
            return s;
        }
        const duped = try alloc.dupe(u8, data);
        return .{
            .heap_repr = if (is_big_endian) .{
                .flags_and_len_hi = WORD_HEAP_BIT | WORD_OWNED_BIT,
                .len = duped.len,
                .ptr = duped.ptr,
            } else .{
                .ptr = duped.ptr,
                .len = duped.len,
                .flags_and_len = WORD_HEAP_BIT | WORD_OWNED_BIT,
            },
        };
    }

    /// Takes ownership of an already-allocated heap slice (or stores inline and frees if <= 23).
    pub fn adoptOwned(alloc: std.mem.Allocator, data: []u8) Storage {
        if (data.len <= max_inline) {
            var s: Storage = .empty;
            @memcpy(s.inline_repr.buf[0..data.len], data);
            s.inline_repr.meta = @intCast(data.len);
            alloc.free(data);
            return s;
        }
        return .{
            .heap_repr = if (is_big_endian) .{
                .flags_and_len_hi = WORD_HEAP_BIT | WORD_OWNED_BIT,
                .len = data.len,
                .ptr = data.ptr,
            } else .{
                .ptr = data.ptr,
                .len = data.len,
                .flags_and_len = WORD_HEAP_BIT | WORD_OWNED_BIT,
            },
        };
    }

    pub fn bytes(self: *const Storage) []const u8 {
        if (!self.isHeap()) {
            const n: usize = self.inline_repr.meta & META_INLINE_LEN_MASK;
            return self.inline_repr.buf[0..n];
        }
        return self.heap_repr.ptr[0..self.heap_repr.len];
    }

    pub fn len(self: *const Storage) usize {
        if (!self.isHeap()) {
            return self.inline_repr.meta & META_INLINE_LEN_MASK;
        }
        return self.heap_repr.len;
    }

    pub fn deinit(self: *Storage, alloc: std.mem.Allocator) void {
        if (self.isHeapOwned()) {
            const slice: []u8 = @constCast(self.heap_repr.ptr[0..self.heap_repr.len]);
            alloc.free(slice);
        }
        self.* = .empty;
    }
};
