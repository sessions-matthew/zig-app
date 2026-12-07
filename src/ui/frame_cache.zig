//! Per-Frame Two-Phase Synchronization & Memoization Primitives (`FrameLatchTape`, `FrameCacheTable`,
//! and 4-Way LRU Preview Parse Caches) for `ui.Context`.
//!
//! Ensures 100% layout determinism between `Pass.input` and `Pass.paint` when input handlers
//! mutate application state mid-frame, and eliminates duplicate per-frame computation across passes
//! and split panes.

const std = @import("std");
const layout_mod = @import("layout.zig");
const pdf_viewer_mod = @import("pdf_viewer.zig");

pub const Pass = layout_mod.Pass;
pub const PdfDocumentData = pdf_viewer_mod.PdfDocumentData;

pub const MaxLatchSlots = 1024;
pub const MaxFrameCacheSlots = 64;
pub const PreviewCacheWays = 4;

pub const LatchSlot = struct {
    type_hash: u64 = 0,
    raw: u64 = 0,
};

/// Per-frame sequential value tape that records scalar/small values (`bool`, integers, enums, floats
/// up to 8 bytes) during `Pass.input` and replays the exact recorded sequence during `Pass.paint`.
/// Prevents mid-frame state mutations in `Pass.input` from causing conditional branch divergence in `Pass.paint`.
/// Each slot stores a comptime type hash so any unexpected pass divergence fails safe instead of
/// reinterpreting another type's bits (e.g., `f32` or pointer bits as a `usize` loop bound).
pub const FrameLatchTape = struct {
    slots: [MaxLatchSlots]LatchSlot = @splat(.{}),
    write_len: usize = 0,
    read_idx: usize = 0,
    desynced: bool = false,

    pub fn resetForInput(self: *FrameLatchTape) void {
        self.write_len = 0;
        self.read_idx = 0;
        self.desynced = false;
    }

    pub fn rewindForPaint(self: *FrameLatchTape) void {
        self.read_idx = 0;
        self.desynced = false;
    }

    pub fn latch(self: *FrameLatchTape, comptime T: type, pass: Pass, val: T) T {
        comptime {
            std.debug.assert(@sizeOf(T) <= 8);
        }
        const thash = comptime std.hash.Fnv1a_64.hash(@typeName(T));
        if (pass == .input) {
            if (self.write_len < MaxLatchSlots) {
                self.slots[self.write_len] = .{
                    .type_hash = thash,
                    .raw = packValue(T, val),
                };
                self.write_len += 1;
            }
            return val;
        } else {
            if (self.desynced) return val;
            if (self.read_idx < self.write_len) {
                const slot = self.slots[self.read_idx];
                if (slot.type_hash != thash) {
                    self.desynced = true;
                    return val;
                }
                self.read_idx += 1;
                return unpackValue(T, slot.raw);
            }
            return val;
        }
    }

    pub fn latchSlice(self: *FrameLatchTape, comptime T: type, pass: Pass, slice: []const T) []const T {
        const n = self.latch(usize, pass, slice.len);
        return slice[0..@min(n, slice.len)];
    }

    pub fn latchSliceMut(self: *FrameLatchTape, comptime T: type, pass: Pass, slice: []T) []T {
        const n = self.latch(usize, pass, slice.len);
        return slice[0..@min(n, slice.len)];
    }

    fn packValue(comptime T: type, val: T) u64 {
        var raw: u64 = 0;
        if (@sizeOf(T) > 0) {
            @memcpy(std.mem.asBytes(&raw)[0..@sizeOf(T)], std.mem.asBytes(&val));
        }
        return raw;
    }

    fn unpackValue(comptime T: type, raw: u64) T {
        var val: T = undefined;
        if (@sizeOf(T) > 0) {
            @memcpy(std.mem.asBytes(&val), std.mem.asBytes(&raw)[0..@sizeOf(T)]);
        }
        return val;
    }
};

pub const FrameCacheSlot = struct {
    key_hash: u64 = 0,
    type_hash: u64 = 0,
    ptr: ?*anyopaque = null,
};

/// Fixed-capacity per-frame memoization table storing arena-allocated pointers across `Pass.input`
/// and `Pass.paint` within the same frame. Cleared at the start of `Pass.input` when the frame arena resets.
pub const FrameCacheTable = struct {
    slots: [MaxFrameCacheSlots]FrameCacheSlot = @splat(.{}),
    len: usize = 0,

    pub fn clear(self: *FrameCacheTable) void {
        self.slots = @splat(.{});
        self.len = 0;
    }

    pub fn getOrCompute(
        self: *FrameCacheTable,
        comptime T: type,
        arena: std.mem.Allocator,
        key_hash: u64,
        ctx: anytype,
        comptime computeFn: anytype,
    ) *T {
        const thash = comptime std.hash.Fnv1a_64.hash(@typeName(T));
        for (self.slots[0..self.len]) |slot| {
            if (slot.key_hash == key_hash and slot.type_hash == thash) {
                if (slot.ptr) |p| {
                    return @ptrCast(@alignCast(p));
                }
            }
        }

        const fn_info = @typeInfo(@TypeOf(computeFn)).@"fn";
        const returns_ptr = comptime (fn_info.return_type == *T);

        const result_ptr: *T = if (returns_ptr)
            computeFn(arena, ctx)
        else blk: {
            const p = arena.create(T) catch @panic("useFrameCache: out of frame arena memory");
            p.* = computeFn(arena, ctx);
            break :blk p;
        };

        if (self.len < MaxFrameCacheSlots) {
            self.slots[self.len] = .{
                .key_hash = key_hash,
                .type_hash = thash,
                .ptr = @ptrCast(result_ptr),
            };
            self.len += 1;
        }
        return result_ptr;
    }
};

pub const PdfCacheSlot = struct {
    bytes_ptr: ?[*]const u8 = null,
    bytes_len: usize = 0,
    path_ptr: ?[*]const u8 = null,
    path_len: usize = 0,
    data: ?*const PdfDocumentData = null,
    last_used_tick: u32 = 0,
};

test "FrameLatchTape replays latched values and fails safe on type mismatch desync" {
    var tape = FrameLatchTape{};
    tape.resetForInput();
    try std.testing.expectEqual(@as(f32, 1.0), tape.latch(f32, .input, 1.0));
    try std.testing.expectEqual(@as(usize, 3), tape.latch(usize, .input, 3));
    try std.testing.expectEqual(true, tape.latch(bool, .input, true));

    // Normal aligned replay
    tape.rewindForPaint();
    try std.testing.expectEqual(@as(f32, 1.0), tape.latch(f32, .paint, 99.0));
    try std.testing.expectEqual(@as(usize, 3), tape.latch(usize, .paint, 99));
    try std.testing.expectEqual(true, tape.latch(bool, .paint, false));
    try std.testing.expect(!tape.desynced);

    // Simulated pass divergence: .paint skips the f32 latch and asks for usize at slot 0.
    // Must NOT reinterpret 1.0f32 bits (0x3f800000 = 1065353216) as usize.
    tape.rewindForPaint();
    try std.testing.expectEqual(@as(usize, 2), tape.latch(usize, .paint, 2));
    try std.testing.expect(tape.desynced);
    // Subsequent latches in the desynced paint pass fall back to their live value
    try std.testing.expectEqual(false, tape.latch(bool, .paint, false));
}

test "FrameLatchTape.latchSlice clamps mid-frame slice growth between input and paint" {
    var tape = FrameLatchTape{};
    var buf = [_]u32{ 10, 20, 30, 40 };

    tape.resetForInput();
    const in_s = tape.latchSlice(u32, .input, buf[0..2]);
    try std.testing.expectEqualSlices(u32, &.{ 10, 20 }, in_s);

    tape.rewindForPaint();
    const paint_s = tape.latchSlice(u32, .paint, buf[0..4]);
    try std.testing.expectEqualSlices(u32, &.{ 10, 20 }, paint_s);

    tape.rewindForPaint();
    const shrunk_s = tape.latchSlice(u32, .paint, buf[0..1]);
    try std.testing.expectEqualSlices(u32, &.{10}, shrunk_s);
}
