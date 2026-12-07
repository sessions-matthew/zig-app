//! Host-owned Type-Hashed Key-Value Store (`useState` + scopes) and Reload-Boundary JSON Buffer.
//!
//! Safely crosses the `.dylib` C-ABI boundary without storing `.dylib` function pointers or
//! `.rodata` string slices in persistent host memory:
//!   1. **Host KV Store (`StateStore`)**: React Fast Refresh-style `useState(T, key, default)`
//!      with hierarchical `pushScope` / `popScope` ID stack. Validates compile-time type + field
//!      layout hashes on access; automatically frees and re-initializes only the modified key
//!      if `T`'s struct layout changes across a hot-reload.
//!   2. **Reload-Boundary Snapshot Buffer (`SnapshotBuffer`)**: Stores serialized JSON bytes in
//!      host-owned heap memory across `app_before_reload` -> `dlclose` -> `dlopen` -> `app_after_reload`,
//!      allowing structured global state to survive arbitrary field additions/removals.

const std = @import("std");

pub const StateEntry = struct {
    ptr: [*]u8,
    size: usize,
    alignment: u8,
    type_hash: u64,
};

/// Host-owned persistent Key-Value store for component-scoped `useState` hooks.
pub const StateStore = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(u64, StateEntry) = .empty,
    scope_stack: [32]u64 = @splat(0),
    scope_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) StateStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *StateStore) void {
        var it = self.map.valueIterator();
        while (it.next()) |entry| {
            const slice = entry.ptr[0..entry.size];
            self.allocator.rawFree(slice, @fromBackingInt(@intCast(entry.alignment)), @returnAddress());
        }
        self.map.deinit(self.allocator);
        self.scope_len = 0;
    }

    pub fn resetScopes(self: *StateStore) void {
        self.scope_len = 0;
    }

    pub fn currentScopeId(self: *const StateStore) u64 {
        return if (self.scope_len > 0) self.scope_stack[self.scope_len - 1] else 0;
    }

    pub fn pushScope(self: *StateStore, scope_name: []const u8) void {
        const parent = self.currentScopeId();
        const next_id = std.hash.Wyhash.hash(parent, scope_name);
        std.debug.assert(self.scope_len < self.scope_stack.len);
        self.scope_stack[self.scope_len] = next_id;
        self.scope_len += 1;
    }

    pub fn popScope(self: *StateStore) void {
        if (self.scope_len > 0) {
            self.scope_len -= 1;
        }
    }

    /// Looks up or allocates a state slot of `(size, alignment, type_hash)` under `(currentScopeId, key)`.
    /// Sets `initialized_out.* = true` if the existing slot matched `type_hash` and `size`,
    /// or `false` if a fresh allocation was created (or re-allocated after a type change).
    pub fn getOrAllocRaw(
        self: *StateStore,
        key: []const u8,
        size: usize,
        alignment_log2: u8,
        type_hash: u64,
        initialized_out: *bool,
    ) [*]u8 {
        const full_key = std.hash.Wyhash.hash(self.currentScopeId(), key);

        if (self.map.getPtr(full_key)) |entry| {
            if (entry.type_hash == type_hash and entry.size == size and entry.alignment == alignment_log2) {
                initialized_out.* = true;
                return entry.ptr;
            }
            // Type signature or size changed across hot-reload! Free old memory and re-allocate.
            const old_slice = entry.ptr[0..entry.size];
            self.allocator.rawFree(old_slice, @fromBackingInt(@intCast(entry.alignment)), @returnAddress());
        }

        const raw_ptr = self.allocator.rawAlloc(size, @fromBackingInt(@intCast(alignment_log2)), @returnAddress()) orelse
            @panic("OOM in StateStore.getOrAllocRaw");
        if (size > 0) @memset(raw_ptr[0..size], 0);

        self.map.put(self.allocator, full_key, .{
            .ptr = raw_ptr,
            .size = size,
            .alignment = alignment_log2,
            .type_hash = type_hash,
        }) catch @panic("OOM in StateStore.map.put");

        initialized_out.* = false;
        return raw_ptr;
    }

    /// Removes a key from the current scope if present.
    pub fn remove(self: *StateStore, key: []const u8) bool {
        const full_key = std.hash.Wyhash.hash(self.currentScopeId(), key);
        if (self.map.fetchRemove(full_key)) |kv| {
            const slice = kv.value.ptr[0..kv.value.size];
            self.allocator.rawFree(slice, @fromBackingInt(@intCast(kv.value.alignment)), @returnAddress());
            return true;
        }
        return false;
    }

    pub fn count(self: *const StateStore) usize {
        return self.map.count();
    }

    fn mixU64(x: u64) u64 {
        var z = x +% 0x9e3779b97f4a7c15;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn hashEntryMix(key: u64, type_hash: u64, ptr: [*]const u8, size: usize) u64 {
        @setRuntimeSafety(false);
        var h0: u64 = mixU64(key ^ type_hash);
        var h1: u64 = mixU64(key +% @as(u64, @intCast(size)) *% 0x9e3779b97f4a7c15);

        if (size > 0) {
            const slice = ptr[0..size];
            var off: usize = 0;
            while (off + 32 <= size) : (off += 32) {
                const v0 = std.mem.readInt(u64, slice[off..][0..8], .little);
                const v1 = std.mem.readInt(u64, slice[off + 8 ..][0..8], .little);
                const v2 = std.mem.readInt(u64, slice[off + 16 ..][0..8], .little);
                const v3 = std.mem.readInt(u64, slice[off + 24 ..][0..8], .little);
                h0 = (h0 ^ (v0 *% 0x9e3779b97f4a7c15)) *% 0xbf58476d1ce4e5b9 +% v2;
                h1 = (h1 ^ (v1 *% 0x94d049bb133111eb)) *% 0x517cc1b727220a95 +% v3;
                h0 = std.math.rotl(u64, h0, 27);
                h1 = std.math.rotl(u64, h1, 31);
            }
            while (off + 8 <= size) : (off += 8) {
                const v = std.mem.readInt(u64, slice[off..][0..8], .little);
                h0 = (h0 ^ v) *% 0xbf58476d1ce4e5b9;
                h1 = h1 +% v *% 0x94d049bb133111eb;
            }
            if (off < size) {
                var tail: u64 = 0;
                var shift: u6 = 0;
                while (off < size) : (off += 1) {
                    tail |= @as(u64, slice[off]) << shift;
                    shift +%= 8;
                }
                h0 ^= mixU64(tail ^ @as(u64, @intCast(size)));
                h1 +%= tail *% 0x9e3779b97f4a7c15;
            }
        }
        return mixU64(h0 ^ mixU64(h1));
    }

    /// Computes a deterministic, order-independent 64-bit content digest across all entries
    /// whose `type_hash` does not match `excluded_type_hash`.
    pub fn contentDigestExcludingType(self: *const StateStore, excluded_type_hash: u64) u64 {
        var xor_acc: u64 = 0x517cc1b727220a95;
        var sum_acc: u64 = 0x9e3779b97f4a7c15;
        var included_count: u64 = 0;

        var it = self.map.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr.*;
            if (excluded_type_hash != 0 and entry.type_hash == excluded_type_hash) continue;

            const entry_mix = hashEntryMix(kv.key_ptr.*, entry.type_hash, entry.ptr, entry.size);
            xor_acc ^= entry_mix;
            sum_acc +%= entry_mix;
            included_count += 1;
        }

        const mixed = mixU64(xor_acc ^ mixU64(sum_acc +% included_count *% 0x9e3779b97f4a7c15));
        return if (mixed == 0) 1 else mixed;
    }

    pub const BlobMagic = "ZSS1".*;

    /// Serializes all `StateStore` key/type/alignment/byte blobs into a portable binary stream
    /// (`"ZSS1" || count:u32 || [full_key:u64, type_hash:u64, size:u32, align_log2:u8, payload...]`).
    pub fn serializeBlob(self: *const StateStore, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(allocator);

        try out.appendSlice(allocator, &BlobMagic);
        var count_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_buf, @intCast(self.map.count()), .little);
        try out.appendSlice(allocator, &count_buf);

        var it = self.map.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr.*;
            var hdr: [21]u8 = undefined;
            std.mem.writeInt(u64, hdr[0..8], kv.key_ptr.*, .little);
            std.mem.writeInt(u64, hdr[8..16], entry.type_hash, .little);
            std.mem.writeInt(u32, hdr[16..20], @intCast(entry.size), .little);
            hdr[20] = entry.alignment;
            try out.appendSlice(allocator, &hdr);
            if (entry.size > 0) {
                try out.appendSlice(allocator, entry.ptr[0..entry.size]);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Restores entries serialized by `serializeBlob`, reusing or reallocating matching slots.
    pub fn deserializeBlob(self: *StateStore, bytes: []const u8) !void {
        if (bytes.len < 8) return error.InvalidStateBlob;
        if (!std.mem.eql(u8, bytes[0..4], &BlobMagic)) return error.InvalidStateBlob;
        const entry_count = std.mem.readInt(u32, bytes[4..8], .little);
        var pos: usize = 8;
        for (0..entry_count) |_| {
            if (pos + 21 > bytes.len) return error.InvalidStateBlob;
            const full_key = std.mem.readInt(u64, bytes[pos..][0..8], .little);
            const type_hash = std.mem.readInt(u64, bytes[pos + 8 ..][0..8], .little);
            const size: usize = std.mem.readInt(u32, bytes[pos + 16 ..][0..4], .little);
            const align_log2 = bytes[pos + 20];
            pos += 21;
            if (pos + size > bytes.len) return error.InvalidStateBlob;
            const payload = bytes[pos .. pos + size];
            pos += size;

            if (self.map.getPtr(full_key)) |existing| {
                if (existing.size == size and existing.alignment == align_log2) {
                    existing.type_hash = type_hash;
                    if (size > 0) @memcpy(existing.ptr[0..size], payload);
                    continue;
                }
                const old_slice = existing.ptr[0..existing.size];
                self.allocator.rawFree(old_slice, @fromBackingInt(@intCast(existing.alignment)), @returnAddress());
            }

            const raw_ptr = self.allocator.rawAlloc(@max(size, 1), @fromBackingInt(@intCast(align_log2)), @returnAddress()) orelse
                return error.OutOfMemory;
            if (size > 0) @memcpy(raw_ptr[0..size], payload);
            try self.map.put(self.allocator, full_key, .{
                .ptr = raw_ptr,
                .size = size,
                .alignment = align_log2,
                .type_hash = type_hash,
            });
        }
    }
};

/// Host-owned byte buffer for Reload-Boundary JSON Serialization (`onBeforeReload` / `onAfterReload`).
pub const SnapshotBuffer = struct {
    allocator: std.mem.Allocator,
    bytes: ?[]u8 = null,
    lock_state: std.atomic.Value(u32) = .init(0),

    pub fn init(allocator: std.mem.Allocator) SnapshotBuffer {
        return .{ .allocator = allocator };
    }

    pub fn tryLock(self: *SnapshotBuffer) bool {
        return self.lock_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }

    pub fn lock(self: *SnapshotBuffer) void {
        while (self.lock_state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SnapshotBuffer) void {
        self.lock_state.store(0, .release);
    }

    pub fn deinit(self: *SnapshotBuffer) void {
        self.lock();
        defer self.unlock();
        if (self.bytes) |b| {
            self.allocator.free(b);
            self.bytes = null;
        }
    }

    pub fn write(self: *SnapshotBuffer, data: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.bytes) |old| {
            self.allocator.free(old);
            self.bytes = null;
        }
        if (data.len == 0) return;
        const copy = self.allocator.dupe(u8, data) catch return;
        self.bytes = copy;
    }

    pub fn slice(self: *const SnapshotBuffer) []const u8 {
        return self.bytes orelse &.{};
    }
};

/// Fixed-capacity UTF-8 string value safe to store inside `useState` or global state structs
/// without risking `.rodata` string literal segfaults when old `.dylib` images are `dlclose`d.
pub fn InlineString(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Capacity = capacity;

        buf: [capacity]u8 = @splat(0),
        len: usize = 0,

        pub fn init(str: []const u8) Self {
            var s = Self{};
            s.set(str);
            return s;
        }

        pub fn set(self: *Self, str: []const u8) void {
            const n = @min(str.len, capacity);
            if (n > 0) {
                if (@inComptime()) {
                    @memcpy(self.buf[0..n], str[0..n]);
                } else {
                    const dst_start = @intFromPtr(&self.buf);
                    const dst_end = dst_start + capacity;
                    const src_start = @intFromPtr(str.ptr);
                    if (src_start >= dst_start and src_start < dst_end) {
                        std.mem.copyForwards(u8, self.buf[0..n], str[0..n]);
                    } else {
                        @memcpy(self.buf[0..n], str[0..n]);
                    }
                }
            }
            self.len = n;
        }

        pub fn appendSlice(self: *Self, str: []const u8) void {
            const cur = @min(self.len, capacity);
            const avail = capacity - cur;
            const n = @min(str.len, avail);
            if (n > 0) {
                @memcpy(self.buf[cur .. cur + n], str[0..n]);
                self.len = cur + n;
            }
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..@min(self.len, capacity)];
        }

        pub fn trim(self: *const Self, chars: []const u8) []const u8 {
            return std.mem.trim(u8, self.slice(), chars);
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn eql(self: *const Self, other: []const u8) bool {
            return std.mem.eql(u8, self.slice(), other);
        }

        pub fn jsonStringify(self: *const Self, jws: anytype) !void {
            try jws.write(self.slice());
        }

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            const str = try std.json.innerParse([]const u8, allocator, source, options);
            return Self.init(str);
        }

        pub fn jsonParseFromValue(_: std.mem.Allocator, source: std.json.Value, _: std.json.ParseOptions) !Self {
            return switch (source) {
                .string => |s| Self.init(s),
                else => error.UnexpectedToken,
            };
        }
    };
}

/// Generates a compile-time hash of `T`'s type name, size, alignment, and struct/enum/union fields.
/// Recursive up to depth 4 so nested structs also invalidate cleanly when modified.
pub fn computeTypeHash(comptime T: type) u64 {
    return comptime blk: {
        @setEvalBranchQuota(50_000);
        break :blk computeTypeHashDepth(T, 0);
    };
}

fn computeTypeHashDepth(comptime T: type, comptime depth: usize) u64 {
    comptime {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(@typeName(T));
        const sz: usize = @sizeOf(T);
        const al: usize = @alignOf(T);
        hasher.update(std.mem.asBytes(&sz));
        hasher.update(std.mem.asBytes(&al));

        if (depth < 4) {
            switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    for (info.field_names, info.field_types) |fname, FType| {
                        hasher.update(fname);
                        const field_hash = computeTypeHashDepth(FType, depth + 1);
                        hasher.update(std.mem.asBytes(&field_hash));
                    }
                },
                .@"enum" => |info| {
                    for (info.field_names, info.field_values) |fname, fval| {
                        hasher.update(fname);
                        const val: i128 = @intCast(fval);
                        hasher.update(std.mem.asBytes(&val));
                    }
                },
                .@"union" => |info| {
                    for (info.field_names, info.field_types) |fname, FType| {
                        hasher.update(fname);
                        const field_hash = computeTypeHashDepth(FType, depth + 1);
                        hasher.update(std.mem.asBytes(&field_hash));
                    }
                },
                else => {},
            }
        }
        const final = hasher.final();
        return if (final == 0) 1 else final;
    }
}

test "StateStore useState, scopes, and automatic type-evolution re-initialization" {
    var store = StateStore.init(std.testing.allocator);
    defer store.deinit();

    const Hooks = struct {
        fn useState(s: *StateStore, comptime T: type, key: []const u8, default: T) *T {
            var initialized = false;
            const raw = s.getOrAllocRaw(
                key,
                @sizeOf(T),
                @ctz(@as(usize, @alignOf(T))),
                comptime computeTypeHash(T),
                &initialized,
            );
            const typed: *T = @ptrCast(@alignCast(raw));
            if (!initialized) {
                typed.* = default;
            }
            return typed;
        }
    };

    // 1. Allocate state and mutate it
    const counter = Hooks.useState(&store, i32, "count", 10);
    try std.testing.expectEqual(@as(i32, 10), counter.*);
    counter.* = 42;

    // 2. Subsequent access with same key & type returns existing pointer and value
    const counter_again = Hooks.useState(&store, i32, "count", 10);
    try std.testing.expectEqual(@as(i32, 42), counter_again.*);

    // 3. Scoped state with identical key name does not collide with root scope
    store.pushScope("sidebar");
    const scoped_counter = Hooks.useState(&store, i32, "count", 99);
    try std.testing.expectEqual(@as(i32, 99), scoped_counter.*);
    scoped_counter.* = 100;
    store.popScope();

    try std.testing.expectEqual(@as(i32, 42), Hooks.useState(&store, i32, "count", 10).*);

    // 4. Simulate struct change across hot-reload on the same key ("panel_cfg"):
    const ConfigV1 = struct {
        speed: f32 = 1.0,
        rings: u32 = 4,
    };
    const ConfigV2 = struct {
        speed: f32 = 1.0,
        rings: u32 = 4,
        new_field: bool = true,
    };

    const cfg_v1 = Hooks.useState(&store, ConfigV1, "panel_cfg", .{ .speed = 2.5, .rings = 6 });
    try std.testing.expectEqual(@as(f32, 2.5), cfg_v1.speed);

    // Accessing "panel_cfg" with ConfigV2 detects the type hash mismatch, frees ConfigV1, and initializes ConfigV2
    const cfg_v2 = Hooks.useState(&store, ConfigV2, "panel_cfg", .{});
    try std.testing.expectEqual(@as(f32, 1.0), cfg_v2.speed);
    try std.testing.expect(cfg_v2.new_field);
}

test "SnapshotBuffer tryLock, lock, unlock, and concurrent-safe write/slice" {
    var snap = SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    try std.testing.expect(snap.tryLock());
    try std.testing.expect(!snap.tryLock());
    snap.unlock();

    snap.write("{\"v\":1}");
    try std.testing.expectEqualStrings("{\"v\":1}", snap.slice());

    snap.lock();
    try std.testing.expect(!snap.tryLock());
    try std.testing.expectEqualStrings("{\"v\":1}", snap.slice());
    snap.unlock();

    snap.write("{\"v\":2}");
    try std.testing.expectEqualStrings("{\"v\":2}", snap.slice());
}

test "StateStore contentDigestExcludingType is deterministic, order-independent, and filters excluded type_hash" {
    const TrackedA = struct { a: i32, b: u32 };
    const ExcludedB = struct { counter: u64 };

    const hash_a = computeTypeHash(TrackedA);
    const hash_b = computeTypeHash(ExcludedB);

    var s1 = StateStore.init(std.testing.allocator);
    defer s1.deinit();
    var s2 = StateStore.init(std.testing.allocator);
    defer s2.deinit();

    var init_flag = false;
    // Verify fresh raw allocation is zero-initialized.
    const raw1 = s1.getOrAllocRaw("first", @sizeOf(TrackedA), @ctz(@as(usize, @alignOf(TrackedA))), hash_a, &init_flag);
    try std.testing.expect(!init_flag);
    for (raw1[0..@sizeOf(TrackedA)]) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    const p1: *TrackedA = @ptrCast(@alignCast(raw1));
    p1.* = .{ .a = 7, .b = 11 };

    const raw_b1 = s1.getOrAllocRaw("excl", @sizeOf(ExcludedB), @ctz(@as(usize, @alignOf(ExcludedB))), hash_b, &init_flag);
    const pb1: *ExcludedB = @ptrCast(@alignCast(raw_b1));
    pb1.* = .{ .counter = 100 };

    const raw_other1 = s1.getOrAllocRaw("second", @sizeOf(TrackedA), @ctz(@as(usize, @alignOf(TrackedA))), hash_a, &init_flag);
    const p_other1: *TrackedA = @ptrCast(@alignCast(raw_other1));
    p_other1.* = .{ .a = 99, .b = 3 };

    // Insert in opposite order in s2 and with a different ExcludedB value.
    const raw_other2 = s2.getOrAllocRaw("second", @sizeOf(TrackedA), @ctz(@as(usize, @alignOf(TrackedA))), hash_a, &init_flag);
    const p_other2: *TrackedA = @ptrCast(@alignCast(raw_other2));
    p_other2.* = .{ .a = 99, .b = 3 };

    const raw_b2 = s2.getOrAllocRaw("excl", @sizeOf(ExcludedB), @ctz(@as(usize, @alignOf(ExcludedB))), hash_b, &init_flag);
    const pb2: *ExcludedB = @ptrCast(@alignCast(raw_b2));
    pb2.* = .{ .counter = 99999 };

    const raw2 = s2.getOrAllocRaw("first", @sizeOf(TrackedA), @ctz(@as(usize, @alignOf(TrackedA))), hash_a, &init_flag);
    const p2: *TrackedA = @ptrCast(@alignCast(raw2));
    p2.* = .{ .a = 7, .b = 11 };

    const d1 = s1.contentDigestExcludingType(hash_b);
    const d2 = s2.contentDigestExcludingType(hash_b);
    try std.testing.expect(d1 != 0);
    try std.testing.expectEqual(d1, d2);

    // Changing ExcludedB does not change digest when hash_b is excluded, but does when not excluded.
    pb1.counter = 4242;
    try std.testing.expectEqual(d1, s1.contentDigestExcludingType(hash_b));
    try std.testing.expect(s1.contentDigestExcludingType(0) != s2.contentDigestExcludingType(0));

    // Mutating TrackedA changes the digest.
    p1.a = 8;
    try std.testing.expect(s1.contentDigestExcludingType(hash_b) != d1);
}

test "StateStore remove frees entries and contentDigestExcludingType detects single-byte mutations across unaligned large buffers" {
    const LargeBlob = struct {
        data: [16387]u8 = @splat(0),
    };

    var store = StateStore.init(std.testing.allocator);
    defer store.deinit();

    var init_flag = false;
    const raw_small = store.getOrAllocRaw("small", @sizeOf(u32), @ctz(@as(usize, @alignOf(u32))), computeTypeHash(u32), &init_flag);
    try std.testing.expect(!init_flag);
    const small_ptr: *u32 = @ptrCast(@alignCast(raw_small));
    small_ptr.* = 0x12345678;

    const raw_blob = store.getOrAllocRaw("blob", @sizeOf(LargeBlob), @ctz(@as(usize, @alignOf(LargeBlob))), computeTypeHash(LargeBlob), &init_flag);
    try std.testing.expect(!init_flag);
    const blob_ptr: *LargeBlob = @ptrCast(@alignCast(raw_blob));
    try std.testing.expectEqual(@as(usize, 2), store.count());

    const base_digest = store.contentDigestExcludingType(0);

    // Offset 0 mutation
    blob_ptr.data[0] = 0xAA;
    const d_start = store.contentDigestExcludingType(0);
    try std.testing.expect(d_start != base_digest);
    blob_ptr.data[0] = 0;
    try std.testing.expectEqual(base_digest, store.contentDigestExcludingType(0));

    // Middle offset mutation
    blob_ptr.data[8195] = 0x55;
    const d_mid = store.contentDigestExcludingType(0);
    try std.testing.expect(d_mid != base_digest);
    blob_ptr.data[8195] = 0;
    try std.testing.expectEqual(base_digest, store.contentDigestExcludingType(0));

    // Unaligned tail byte mutation (size - 1)
    blob_ptr.data[blob_ptr.data.len - 1] = 0xFF;
    const d_end = store.contentDigestExcludingType(0);
    try std.testing.expect(d_end != base_digest);
    blob_ptr.data[blob_ptr.data.len - 1] = 0;
    try std.testing.expectEqual(base_digest, store.contentDigestExcludingType(0));

    // Removing the key frees it and decrements count
    try std.testing.expect(store.remove("blob"));
    try std.testing.expect(!store.remove("blob"));
    try std.testing.expectEqual(@as(usize, 1), store.count());
    try std.testing.expect(store.remove("small"));
    try std.testing.expectEqual(@as(usize, 0), store.count());
}

test "StateStore serializeBlob and deserializeBlob round-trip preserves scoped entries" {
    const Dummy = struct { count: u32 = 0, label: InlineString(32) = .{} };
    var src = StateStore.init(std.testing.allocator);
    defer src.deinit();

    src.pushScope("app");
    src.pushScope("panel_1");
    var inited = false;
    const raw_d = src.getOrAllocRaw("state", @sizeOf(Dummy), @ctz(@as(usize, @alignOf(Dummy))), computeTypeHash(Dummy), &inited);
    const d: *Dummy = @ptrCast(@alignCast(raw_d));
    d.count = 42;
    d.label.set("preserved across reload");
    src.popScope();
    src.popScope();

    const blob = try src.serializeBlob(std.testing.allocator);
    defer std.testing.allocator.free(blob);
    try std.testing.expect(std.mem.startsWith(u8, blob, &StateStore.BlobMagic));

    var dst = StateStore.init(std.testing.allocator);
    defer dst.deinit();
    try dst.deserializeBlob(blob);
    try std.testing.expectEqual(@as(usize, 1), dst.count());

    dst.pushScope("app");
    dst.pushScope("panel_1");
    var restored_flag = false;
    const raw_d2 = dst.getOrAllocRaw("state", @sizeOf(Dummy), @ctz(@as(usize, @alignOf(Dummy))), computeTypeHash(Dummy), &restored_flag);
    try std.testing.expect(restored_flag);
    const d2: *const Dummy = @ptrCast(@alignCast(raw_d2));
    try std.testing.expectEqual(@as(u32, 42), d2.count);
    try std.testing.expectEqualStrings("preserved across reload", d2.label.slice());
}

test "InlineString serializes as compact UTF-8 JSON string instead of byte array" {
    const Doc = struct {
        title: InlineString(256) = .init("*scratch*"),
        empty: InlineString(256) = .{},
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.json.Stringify.value(Doc{}, .{}, &out.writer);
    const json = out.written();
    try std.testing.expectEqualStrings("{\"title\":\"*scratch*\",\"empty\":\"\"}", json);

    const parsed = try std.json.parseFromSlice(Doc, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("*scratch*", parsed.value.title.slice());
    try std.testing.expectEqualStrings("", parsed.value.empty.slice());
}
