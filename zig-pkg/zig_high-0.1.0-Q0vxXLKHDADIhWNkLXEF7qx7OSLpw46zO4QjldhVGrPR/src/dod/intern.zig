//! Contiguous string `InternPool` and 32-bit copyable `Symbol` handle.
//! Supports both local `InternPool` symbols and thread-safe global runtime symbols (`sym("...")` / `Symbol.str()`).

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str = if (config.enable_strings) @import("str") else struct {
    pub const String = opaque {};
};

const GLOBAL_BIT: u32 = 0x8000_0000;
const INDEX_MASK: u32 = 0x7FFF_FFFF;

fn isSymbolByteSource(comptime Src: type) bool {
    return switch (@typeInfo(Src)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |arr| arr.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

fn internComptimeLiteral(comptime name: []const u8) Symbol {
    const Cache = struct {
        const literal_key = name;
        var raw: std.atomic.Value(u32) = .init(0);
    };
    _ = Cache.literal_key;
    const cached = Cache.raw.load(.acquire);
    if (cached != 0) return @enumFromInt(cached);
    const s = globalIntern(name);
    Cache.raw.store(@intFromEnum(s), .release);
    return s;
}

pub const Symbol = enum(u32) {
    _,

    /// Interns a compile-time string or `.enum_literal` with a per-literal static atomic ID cache.
    pub fn fromLiteral(comptime lit: anytype) Symbol {
        if (comptime @TypeOf(lit) == @TypeOf(.enum_literal)) {
            return internComptimeLiteral(@tagName(lit));
        }
        return internComptimeLiteral(@as([]const u8, lit));
    }

    pub fn __zhigh_can_coerce(comptime Src: type, comptime is_comptime_const: bool) bool {
        if (Src == @TypeOf(.enum_literal)) return true;
        return is_comptime_const and isSymbolByteSource(Src);
    }

    pub const __zhigh_from_comptime = fromLiteral;

    pub fn __zhigh_can_eql(comptime Rhs: type) bool {
        return Rhs == Symbol or Rhs == @TypeOf(.enum_literal) or
            isSymbolByteSource(Rhs) or
            (config.enable_strings and (Rhs == str.String or Rhs == *const str.String or Rhs == *str.String));
    }

    pub fn eql(self: Symbol, other: anytype) bool {
        const R = @TypeOf(other);
        if (comptime R == Symbol) return self == other;
        if (comptime R == @TypeOf(.enum_literal)) return self == fromLiteral(other);
        if (comptime config.enable_strings and (R == str.String or R == *const str.String or R == *str.String)) {
            return std.mem.eql(u8, self.slice(), other.bytes());
        }
        const other_bytes: []const u8 = other;
        return std.mem.eql(u8, self.slice(), other_bytes);
    }

    pub inline fn toInt(self: Symbol) u32 {
        return @intFromEnum(self);
    }

    pub inline fn isGlobal(self: Symbol) bool {
        return (@intFromEnum(self) & GLOBAL_BIT) != 0;
    }

    /// Resolves a global `Symbol` created via `sym(...)` back to its stable UTF-8 slice.
    pub fn slice(self: Symbol) []const u8 {
        if (!self.isGlobal()) @panic("Symbol.slice() called on local InternPool symbol; use pool.resolve(sym)");
        return globalResolve(@intFromEnum(self) & INDEX_MASK);
    }

    pub const toStr = slice;

    pub fn format(self: Symbol, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.isGlobal()) {
            try writer.writeAll(self.slice());
        } else {
            try writer.print("Symbol({d})", .{@intFromEnum(self)});
        }
    }

    pub fn jsonStringify(self: Symbol, jw: anytype) !void {
        if (self.isGlobal()) {
            try jw.write(self.slice());
        } else {
            try jw.write(@intFromEnum(self));
        }
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Symbol {
        const s = try std.json.innerParse([]const u8, alloc, source, options);
        return sym(s);
    }
};

// -----------------------------------------------------------------------------
// Thread-safe global Symbol interning (immutable slabs -> slices never move)
// -----------------------------------------------------------------------------

const SLAB_SIZE = 64 * 1024;
const CHUNK_LEN = 1024;
const MAX_CHUNKS = 1024;

const Slab = struct {
    used: usize = 0,
    buf: []u8,
    prev: ?*Slab = null,
};

var global_lock: std.atomic.Value(bool) = .init(false);
var global_head_slab: ?*Slab = null;
var global_chunks: [MAX_CHUNKS]?*[CHUNK_LEN][]const u8 = @splat(null);
var global_count: u32 = 0;
var global_map: std.StringHashMapUnmanaged(u32) = .empty;

inline fn lockGlobal() void {
    while (global_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

inline fn unlockGlobal() void {
    global_lock.store(false, .release);
}

fn allocImmutableBytes(bytes: []const u8) []const u8 {
    const alloc = std.heap.smp_allocator;
    if (bytes.len > SLAB_SIZE) {
        return alloc.dupe(u8, bytes) catch @panic("OutOfMemory");
    }
    if (global_head_slab == null or global_head_slab.?.used + bytes.len > global_head_slab.?.buf.len) {
        const slab = alloc.create(Slab) catch @panic("OutOfMemory");
        slab.* = .{
            .used = 0,
            .buf = alloc.alloc(u8, SLAB_SIZE) catch @panic("OutOfMemory"),
            .prev = global_head_slab,
        };
        global_head_slab = slab;
    }
    const slab = global_head_slab.?;
    const dst = slab.buf[slab.used .. slab.used + bytes.len];
    @memcpy(dst, bytes);
    slab.used += bytes.len;
    return dst;
}

/// Interns `slice_or_str` into the thread-safe global symbol table and returns an O(1) `Symbol`.
pub fn globalIntern(bytes: []const u8) Symbol {
    lockGlobal();
    defer unlockGlobal();

    if (global_map.get(bytes)) |idx| {
        return @enumFromInt(idx | GLOBAL_BIT);
    }

    const stable = allocImmutableBytes(bytes);
    const idx = global_count;
    const chunk_idx = idx / CHUNK_LEN;
    const slot_idx = idx % CHUNK_LEN;
    if (chunk_idx >= MAX_CHUNKS) @panic("Global Symbol table capacity exceeded");

    if (global_chunks[chunk_idx] == null) {
        global_chunks[chunk_idx] = std.heap.smp_allocator.create([CHUNK_LEN][]const u8) catch @panic("OutOfMemory");
    }
    global_chunks[chunk_idx].?[slot_idx] = stable;
    global_map.put(std.heap.smp_allocator, stable, idx) catch @panic("OutOfMemory");
    global_count += 1;
    return @enumFromInt(idx | GLOBAL_BIT);
}

fn globalResolve(idx: u32) []const u8 {
    lockGlobal();
    defer unlockGlobal();
    std.debug.assert(idx < global_count);
    return global_chunks[idx / CHUNK_LEN].?[idx % CHUNK_LEN];
}

/// Global Clojure/Ruby-style atom constructor: accepts `[]const u8`, `str.String`, or `.enum_literal`.
pub fn sym(val: anytype) Symbol {
    const V = @TypeOf(val);
    if (comptime V == Symbol) return val;
    if (comptime V == @TypeOf(.enum_literal)) return Symbol.fromLiteral(val);
    if (comptime config.enable_strings and V == str.String) {
        return globalIntern(val.bytes());
    }
    return globalIntern(val);
}

// -----------------------------------------------------------------------------
// Local Arena-Backed InternPool
// -----------------------------------------------------------------------------

const Entry = struct {
    offset: u32,
    len: u32,
};

pub const InternPool = struct {
    bytes: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    index_map: std.ArrayHashMapUnmanaged(u32, void, MapCtx, false) = .empty,
    allocator: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

    const MapCtx = struct {
        bytes: []const u8,
        entries: []const Entry,

        pub fn hash(self: MapCtx, sym_idx: u32) u32 {
            const e = self.entries[sym_idx];
            return std.array_hash_map.hashString(self.bytes[e.offset .. e.offset + e.len]);
        }

        pub fn eql(self: MapCtx, a_idx: u32, b_idx: u32, _: usize) bool {
            const ea = self.entries[a_idx];
            const eb = self.entries[b_idx];
            return std.mem.eql(
                u8,
                self.bytes[ea.offset .. ea.offset + ea.len],
                self.bytes[eb.offset .. eb.offset + eb.len],
            );
        }
    };

    const SliceLookupCtx = struct {
        bytes: []const u8,
        entries: []const Entry,

        pub fn hash(_: SliceLookupCtx, key: []const u8) u32 {
            return std.array_hash_map.hashString(key);
        }

        pub fn eql(self: SliceLookupCtx, key: []const u8, b_idx: u32, _: usize) bool {
            const eb = self.entries[b_idx];
            return std.mem.eql(u8, key, self.bytes[eb.offset .. eb.offset + eb.len]);
        }
    };

    pub const init = if (config.is_ambient) struct {
        pub fn init() InternPool {
            return .{};
        }
    }.init else struct {
        pub fn init(alloc: std.mem.Allocator) InternPool {
            return .{ .allocator = alloc };
        }
    }.init;

    inline fn byteAlloc(self: *const InternPool) std.mem.Allocator {
        return if (config.is_ambient) runtime.atomicAllocator() else self.allocator;
    }

    inline fn metaAlloc(self: *const InternPool) std.mem.Allocator {
        return if (config.is_ambient) runtime.atomicAllocator() else self.allocator;
    }

    pub fn deinit(self: *InternPool) void {
        self.bytes.deinit(self.byteAlloc());
        self.entries.deinit(self.metaAlloc());
        self.index_map.deinit(self.metaAlloc());
    }

    pub fn count(self: *const InternPool) usize {
        return self.entries.items.len;
    }

    pub fn intern(self: *InternPool, slice_bytes: []const u8) config.OomResult(Symbol) {
        return config.unwrapOom(self.internFallible(slice_bytes));
    }

    fn internFallible(self: *InternPool, slice_bytes: []const u8) std.mem.Allocator.Error!Symbol {
        const lookup_ctx: SliceLookupCtx = .{
            .bytes = self.bytes.items,
            .entries = self.entries.items,
        };
        const map_ctx: MapCtx = .{
            .bytes = self.bytes.items,
            .entries = self.entries.items,
        };
        const gop = try self.index_map.getOrPutContextAdapted(
            self.metaAlloc(),
            slice_bytes,
            lookup_ctx,
            map_ctx,
        );
        if (gop.found_existing) {
            return @enumFromInt(gop.key_ptr.*);
        }

        const offset: u32 = @intCast(self.bytes.items.len);
        const len_u32: u32 = @intCast(slice_bytes.len);
        try self.bytes.appendSlice(self.byteAlloc(), slice_bytes);

        const sym_idx: u32 = @intCast(self.entries.items.len);
        try self.entries.append(self.metaAlloc(), .{ .offset = offset, .len = len_u32 });
        gop.key_ptr.* = sym_idx;
        return @enumFromInt(sym_idx);
    }

    pub fn internStr(self: *InternPool, s: str.String) config.OomResult(Symbol) {
        if (comptime !config.enable_strings) @compileError("internStr requires -Dstrings=true");
        return self.intern(s.bytes());
    }

    pub fn resolve(self: *const InternPool, s: Symbol) []const u8 {
        if (s.isGlobal()) return s.slice();
        const idx = @intFromEnum(s);
        const e = self.entries.items[idx];
        return self.bytes.items[e.offset .. e.offset + e.len];
    }
};
