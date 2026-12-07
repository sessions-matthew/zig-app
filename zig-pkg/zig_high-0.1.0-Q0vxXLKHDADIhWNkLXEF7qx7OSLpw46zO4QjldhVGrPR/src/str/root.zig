//! Rich Data-Oriented `String` (24-byte SSO value type) and `StringBuilder`.
//! Enforces `config.context_mode` (`.ambient` vs `.explicit`) and `config.oom_mode` (`-Doom=panic|error`).

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const sso = @import("sso.zig");

pub const unicode = if (config.has_utf8proc)
    @import("backends/utf8proc.zig")
else
    @import("backends/zig_unicode.zig");

pub const scan = @import("scan.zig");
pub const ascii = scan.ascii;

pub const NormForm = unicode.NormForm;
pub const GraphemeIterator = unicode.GraphemeIterator;

pub const CodepointIterator = struct {
    bytes: []const u8,
    index: usize = 0,

    pub fn next(self: *CodepointIterator) ?u21 {
        if (self.index >= self.bytes.len) return null;
        const seq_len = std.unicode.utf8ByteSequenceLength(self.bytes[self.index]) catch {
            self.index += 1;
            return 0xFFFD;
        };
        if (self.index + seq_len > self.bytes.len) {
            self.index = self.bytes.len;
            return 0xFFFD;
        }
        const cp = std.unicode.utf8Decode(self.bytes[self.index .. self.index + seq_len]) catch {
            self.index += 1;
            return 0xFFFD;
        };
        self.index += seq_len;
        return cp;
    }
};

pub const LineIterator = struct {
    bytes: []const u8,
    index: usize = 0,
    done: bool = false,

    pub fn next(self: *LineIterator) ?[]const u8 {
        if (self.done) return null;
        if (self.index >= self.bytes.len) {
            self.done = true;
            return null;
        }
        const start = self.index;
        while (self.index < self.bytes.len and self.bytes[self.index] != '\n') {
            self.index += 1;
        }
        var end = self.index;
        if (end > start and self.bytes[end - 1] == '\r') {
            end -= 1;
        }
        if (self.index < self.bytes.len and self.bytes[self.index] == '\n') {
            self.index += 1;
        } else {
            self.done = true;
        }
        return self.bytes[start..end];
    }
};

pub const SplitViewIterator = struct {
    haystack: []const u8,
    sep: []const u8,
    pos: usize = 0,
    finished: bool = false,

    pub fn next(self: *SplitViewIterator) ?[]const u8 {
        if (self.finished) return null;
        if (self.sep.len == 0) {
            self.finished = true;
            return self.haystack;
        }
        if (std.mem.indexOfPos(u8, self.haystack, self.pos, self.sep)) |found| {
            const out = self.haystack[self.pos..found];
            self.pos = found + self.sep.len;
            return out;
        }
        self.finished = true;
        return self.haystack[self.pos..];
    }
};

/// 24-byte Data-Oriented String with Small-String Optimization (<= 23 bytes inline, zero heap alloc)
/// and static-literal support (`fromLiteral`).
pub const String = extern struct {
    storage: sso.Storage = .empty,

    pub const empty: String = .{ .storage = .empty };

    fn isCoercibleByteSource(comptime Src: type) bool {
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

    pub fn __zhigh_can_coerce(comptime Src: type, comptime is_comptime_const: bool) bool {
        if (!isCoercibleByteSource(Src)) return false;
        return is_comptime_const or (config.is_ambient and config.oom_panics);
    }

    pub const __zhigh_from_comptime = fromLiteral;
    pub const __zhigh_from_runtime = if (config.is_ambient and config.oom_panics) from else {};

    pub fn __zhigh_can_eql(comptime Rhs: type) bool {
        return Rhs == String or Rhs == *const String or Rhs == *String or isCoercibleByteSource(Rhs);
    }

    comptime {
        if (@sizeOf(String) != 24) @compileError("String must remain 24 bytes");
    }

    // -------------------------------------------------------------------------
    // Zero-allocation constructors & inspection (identical across all modes)
    // -------------------------------------------------------------------------

    /// Creates a `String` from a compile-time string literal with zero heap allocation.
    pub fn fromLiteral(comptime lit: []const u8) String {
        return .{ .storage = sso.Storage.fromLiteral(lit) };
    }

    /// Creates an inline SSO `String` if `data.len <= 23`, otherwise returns `null`.
    pub fn tryInline(data: []const u8) ?String {
        if (data.len > sso.max_inline) return null;
        return .{ .storage = sso.Storage.fromBytes(undefined, data) catch unreachable };
    }

    pub inline fn bytes(self: *const String) []const u8 {
        return self.storage.bytes();
    }

    pub inline fn len(self: *const String) usize {
        return self.storage.len();
    }

    pub inline fn isEmpty(self: *const String) bool {
        return self.len() == 0;
    }

    pub inline fn isInline(self: *const String) bool {
        return !self.storage.isHeap();
    }

    pub fn charCount(self: *const String) usize {
        var it = self.codepoints();
        var count: usize = 0;
        while (it.next() != null) count += 1;
        return count;
    }

    pub fn graphemeCount(self: *const String) usize {
        var it = self.graphemes();
        var count: usize = 0;
        while (it.next() != null) count += 1;
        return count;
    }

    pub fn displayWidth(self: *const String) usize {
        return unicode.displayWidth(self.bytes());
    }

    pub fn eql(self: String, other: anytype) bool {
        const Other = @TypeOf(other);
        if (Other == String or Other == *const String or Other == *String) {
            return std.mem.eql(u8, self.bytes(), other.bytes());
        }
        const slice: []const u8 = other;
        return std.mem.eql(u8, self.bytes(), slice);
    }

    pub fn eqlSlice(self: String, other: []const u8) bool {
        return std.mem.eql(u8, self.bytes(), other);
    }

    pub fn eqlIgnoreCase(self: String, other: anytype) bool {
        const Other = @TypeOf(other);
        if (Other == String or Other == *const String or Other == *String) {
            return unicode.eqlIgnoreCase(self.bytes(), other.bytes());
        }
        const slice: []const u8 = other;
        return unicode.eqlIgnoreCase(self.bytes(), slice);
    }

    pub fn cmp(self: String, other: String) std.math.Order {
        return std.mem.order(u8, self.bytes(), other.bytes());
    }

    pub fn startsWith(self: String, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.bytes(), prefix);
    }

    pub fn endsWith(self: String, suffix: []const u8) bool {
        return std.mem.endsWith(u8, self.bytes(), suffix);
    }

    pub fn contains(self: String, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.bytes(), needle) != null;
    }

    pub fn indexOf(self: String, needle: []const u8) ?usize {
        return std.mem.indexOf(u8, self.bytes(), needle);
    }

    pub fn lastIndexOf(self: String, needle: []const u8) ?usize {
        return std.mem.lastIndexOf(u8, self.bytes(), needle);
    }

    /// Zero-allocation byte slice view clamped safely to `[0..self.len()]`.
    pub fn sliceView(self: *const String, start: usize, end: usize) []const u8 {
        const b = self.bytes();
        const s = @min(start, b.len);
        const e = @max(s, @min(end, b.len));
        return b[s..e];
    }

    /// Zero-allocation whitespace trim view.
    pub fn trimView(self: *const String) []const u8 {
        return std.mem.trim(u8, self.bytes(), " \t\r\n");
    }

    pub fn trimStartView(self: *const String) []const u8 {
        return std.mem.trimStart(u8, self.bytes(), " \t\r\n");
    }

    pub fn trimEndView(self: *const String) []const u8 {
        return std.mem.trimEnd(u8, self.bytes(), " \t\r\n");
    }

    pub fn lines(self: *const String) LineIterator {
        return .{ .bytes = self.bytes() };
    }

    pub fn codepoints(self: *const String) CodepointIterator {
        return .{ .bytes = self.bytes() };
    }

    pub fn graphemes(self: *const String) GraphemeIterator {
        return .{ .bytes = self.bytes() };
    }

    pub fn splitView(self: *const String, sep: []const u8) SplitViewIterator {
        return .{ .haystack = self.bytes(), .sep = sep };
    }

    pub fn format(self: String, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.bytes());
    }

    // -------------------------------------------------------------------------
    // Package-internal allocator-explicit implementation helpers
    // -------------------------------------------------------------------------

    pub fn fromWithAlloc(alloc: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!String {
        return .{ .storage = try sso.Storage.fromBytes(alloc, data) };
    }

    pub fn adoptOwnedWithAlloc(alloc: std.mem.Allocator, data: []u8) String {
        return .{ .storage = sso.Storage.adoptOwned(alloc, data) };
    }

    pub fn deinitWithAlloc(self: *String, alloc: std.mem.Allocator) void {
        self.storage.deinit(alloc);
    }

    pub fn fmtWithAlloc(alloc: std.mem.Allocator, comptime fmt_str: []const u8, args: anytype) std.mem.Allocator.Error!String {
        const buf = try std.fmt.allocPrint(alloc, fmt_str, args);
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    pub fn concatWithAlloc(self: String, alloc: std.mem.Allocator, other: []const u8) std.mem.Allocator.Error!String {
        const a = self.bytes();
        const total = a.len + other.len;
        const buf = try alloc.alloc(u8, total);
        @memcpy(buf[0..a.len], a);
        @memcpy(buf[a.len..total], other);
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    pub fn repeatWithAlloc(self: String, alloc: std.mem.Allocator, count_n: usize) std.mem.Allocator.Error!String {
        const src = self.bytes();
        if (count_n == 0 or src.len == 0) return .empty;
        const total = src.len * count_n;
        const buf = try alloc.alloc(u8, total);
        var pos: usize = 0;
        for (0..count_n) |_| {
            @memcpy(buf[pos .. pos + src.len], src);
            pos += src.len;
        }
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    pub fn replaceWithAlloc(
        self: String,
        alloc: std.mem.Allocator,
        needle: []const u8,
        replacement: []const u8,
        all: bool,
    ) std.mem.Allocator.Error!String {
        const src = self.bytes();
        if (needle.len == 0) return fromWithAlloc(alloc, src);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        var pos: usize = 0;
        var replaced_any = false;
        while (pos < src.len) {
            if (!replaced_any or all) {
                if (std.mem.indexOfPos(u8, src, pos, needle)) |found| {
                    try out.appendSlice(alloc, src[pos..found]);
                    try out.appendSlice(alloc, replacement);
                    pos = found + needle.len;
                    replaced_any = true;
                    continue;
                }
            }
            try out.appendSlice(alloc, src[pos..]);
            break;
        }
        const owned = try out.toOwnedSlice(alloc);
        return .{ .storage = sso.Storage.adoptOwned(alloc, owned) };
    }

    pub fn padWithAlloc(
        self: String,
        alloc: std.mem.Allocator,
        width: usize,
        fill: u8,
        left: bool,
    ) std.mem.Allocator.Error!String {
        const src = self.bytes();
        if (src.len >= width) return fromWithAlloc(alloc, src);
        const pad_len = width - src.len;
        const buf = try alloc.alloc(u8, width);
        if (left) {
            @memset(buf[0..pad_len], fill);
            @memcpy(buf[pad_len..width], src);
        } else {
            @memcpy(buf[0..src.len], src);
            @memset(buf[src.len..width], fill);
        }
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    pub fn splitWithAlloc(self: String, alloc: std.mem.Allocator, sep: []const u8) std.mem.Allocator.Error![]String {
        var list: std.ArrayList(String) = .empty;
        errdefer {
            for (list.items) |*item| item.deinitWithAlloc(alloc);
            list.deinit(alloc);
        }
        var it = self.splitView(sep);
        while (it.next()) |part| {
            try list.append(alloc, try fromWithAlloc(alloc, part));
        }
        return list.toOwnedSlice(alloc);
    }

    pub fn joinWithAlloc(alloc: std.mem.Allocator, sep: []const u8, parts: []const String) std.mem.Allocator.Error!String {
        if (parts.len == 0) return .empty;
        var total: usize = sep.len * (parts.len - 1);
        for (parts) |p| total += p.len();
        const buf = try alloc.alloc(u8, total);
        var pos: usize = 0;
        for (parts, 0..) |p, idx| {
            if (idx > 0) {
                @memcpy(buf[pos .. pos + sep.len], sep);
                pos += sep.len;
            }
            const b = p.bytes();
            @memcpy(buf[pos .. pos + b.len], b);
            pos += b.len;
        }
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    pub fn joinSlicesWithAlloc(alloc: std.mem.Allocator, sep: []const u8, parts: []const []const u8) std.mem.Allocator.Error!String {
        if (parts.len == 0) return .empty;
        var total: usize = sep.len * (parts.len - 1);
        for (parts) |p| total += p.len;
        const buf = try alloc.alloc(u8, total);
        var pos: usize = 0;
        for (parts, 0..) |p, idx| {
            if (idx > 0) {
                @memcpy(buf[pos .. pos + sep.len], sep);
                pos += sep.len;
            }
            @memcpy(buf[pos .. pos + p.len], p);
            pos += p.len;
        }
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    fn normalizeSafeWithAlloc(self: String, alloc: std.mem.Allocator, form: NormForm) std.mem.Allocator.Error!String {
        const buf = unicode.normalize(alloc, self.bytes(), form) catch |err| switch (@as(anyerror, err)) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fromWithAlloc(alloc, self.bytes()),
        };
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    fn caseFoldSafeWithAlloc(self: String, alloc: std.mem.Allocator) std.mem.Allocator.Error!String {
        const buf = unicode.caseFold(alloc, self.bytes()) catch |err| switch (@as(anyerror, err)) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fromWithAlloc(alloc, self.bytes()),
        };
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    // -------------------------------------------------------------------------
    // Enforced ContextMode + OomMode Public API
    // -------------------------------------------------------------------------

    pub const from = if (config.is_ambient) struct {
        pub fn from(data: []const u8) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(runtime.atomicAllocator(), data));
        }
    }.from else struct {
        pub fn from(alloc: std.mem.Allocator, data: []const u8) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(alloc, data));
        }
    }.from;

    pub const init = from;

    pub const deinit = if (config.is_ambient) struct {
        pub fn deinit(self: *String) void {
            self.deinitWithAlloc(runtime.atomicAllocator());
        }
    }.deinit else struct {
        pub fn deinit(self: *String, alloc: std.mem.Allocator) void {
            self.deinitWithAlloc(alloc);
        }
    }.deinit;

    pub const fmt = if (config.is_ambient) struct {
        pub fn fmt(comptime fmt_str: []const u8, args: anytype) config.OomResult(String) {
            return config.unwrapOom(fmtWithAlloc(runtime.atomicAllocator(), fmt_str, args));
        }
    }.fmt else struct {
        pub fn fmt(alloc: std.mem.Allocator, comptime fmt_str: []const u8, args: anytype) config.OomResult(String) {
            return config.unwrapOom(fmtWithAlloc(alloc, fmt_str, args));
        }
    }.fmt;

    pub const concat = if (config.is_ambient) struct {
        pub fn concat(self: String, other: []const u8) config.OomResult(String) {
            return config.unwrapOom(self.concatWithAlloc(runtime.atomicAllocator(), other));
        }
    }.concat else struct {
        pub fn concat(self: String, alloc: std.mem.Allocator, other: []const u8) config.OomResult(String) {
            return config.unwrapOom(self.concatWithAlloc(alloc, other));
        }
    }.concat;

    pub const concatStr = if (config.is_ambient) struct {
        pub fn concatStr(self: String, other: String) config.OomResult(String) {
            return config.unwrapOom(self.concatWithAlloc(runtime.atomicAllocator(), other.bytes()));
        }
    }.concatStr else struct {
        pub fn concatStr(self: String, alloc: std.mem.Allocator, other: String) config.OomResult(String) {
            return config.unwrapOom(self.concatWithAlloc(alloc, other.bytes()));
        }
    }.concatStr;

    pub const repeat = if (config.is_ambient) struct {
        pub fn repeat(self: String, count_n: usize) config.OomResult(String) {
            return config.unwrapOom(self.repeatWithAlloc(runtime.atomicAllocator(), count_n));
        }
    }.repeat else struct {
        pub fn repeat(self: String, alloc: std.mem.Allocator, count_n: usize) config.OomResult(String) {
            return config.unwrapOom(self.repeatWithAlloc(alloc, count_n));
        }
    }.repeat;

    pub const substring = if (config.is_ambient) struct {
        pub fn substring(self: String, start: usize, end: usize) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(runtime.atomicAllocator(), self.sliceView(start, end)));
        }
    }.substring else struct {
        pub fn substring(self: String, alloc: std.mem.Allocator, start: usize, end: usize) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(alloc, self.sliceView(start, end)));
        }
    }.substring;

    pub const trim = if (config.is_ambient) struct {
        pub fn trim(self: String) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(runtime.atomicAllocator(), self.trimView()));
        }
    }.trim else struct {
        pub fn trim(self: String, alloc: std.mem.Allocator) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(alloc, self.trimView()));
        }
    }.trim;

    pub const trimStart = if (config.is_ambient) struct {
        pub fn trimStart(self: String) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(runtime.atomicAllocator(), self.trimStartView()));
        }
    }.trimStart else struct {
        pub fn trimStart(self: String, alloc: std.mem.Allocator) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(alloc, self.trimStartView()));
        }
    }.trimStart;

    pub const trimEnd = if (config.is_ambient) struct {
        pub fn trimEnd(self: String) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(runtime.atomicAllocator(), self.trimEndView()));
        }
    }.trimEnd else struct {
        pub fn trimEnd(self: String, alloc: std.mem.Allocator) config.OomResult(String) {
            return config.unwrapOom(fromWithAlloc(alloc, self.trimEndView()));
        }
    }.trimEnd;

    fn toUpperWithAlloc(self: String, alloc: std.mem.Allocator) std.mem.Allocator.Error!String {
        const buf = try unicode.toUpper(alloc, self.bytes());
        return adoptOwnedWithAlloc(alloc, buf);
    }

    fn toLowerWithAlloc(self: String, alloc: std.mem.Allocator) std.mem.Allocator.Error!String {
        const buf = try unicode.toLower(alloc, self.bytes());
        return adoptOwnedWithAlloc(alloc, buf);
    }

    pub const toUpper = if (config.is_ambient) struct {
        pub fn toUpper(self: String) config.OomResult(String) {
            return config.unwrapOom(self.toUpperWithAlloc(runtime.atomicAllocator()));
        }
    }.toUpper else struct {
        pub fn toUpper(self: String, alloc: std.mem.Allocator) config.OomResult(String) {
            return config.unwrapOom(self.toUpperWithAlloc(alloc));
        }
    }.toUpper;

    pub const toLower = if (config.is_ambient) struct {
        pub fn toLower(self: String) config.OomResult(String) {
            return config.unwrapOom(self.toLowerWithAlloc(runtime.atomicAllocator()));
        }
    }.toLower else struct {
        pub fn toLower(self: String, alloc: std.mem.Allocator) config.OomResult(String) {
            return config.unwrapOom(self.toLowerWithAlloc(alloc));
        }
    }.toLower;

    pub const caseFold = if (config.is_ambient) struct {
        pub fn caseFold(self: String) config.OomResult(String) {
            return config.unwrapOom(self.caseFoldSafeWithAlloc(runtime.atomicAllocator()));
        }
    }.caseFold else struct {
        pub fn caseFold(self: String, alloc: std.mem.Allocator) config.OomResult(String) {
            return config.unwrapOom(self.caseFoldSafeWithAlloc(alloc));
        }
    }.caseFold;

    pub const normalize = if (config.is_ambient) struct {
        pub fn normalize(self: String, form: NormForm) config.OomResult(String) {
            return config.unwrapOom(self.normalizeSafeWithAlloc(runtime.atomicAllocator(), form));
        }
    }.normalize else struct {
        pub fn normalize(self: String, alloc: std.mem.Allocator, form: NormForm) config.OomResult(String) {
            return config.unwrapOom(self.normalizeSafeWithAlloc(alloc, form));
        }
    }.normalize;

    pub const tryNormalize = if (config.is_ambient) struct {
        pub fn tryNormalize(self: String, form: NormForm) !String {
            const alloc = runtime.atomicAllocator();
            const buf = try unicode.normalize(alloc, self.bytes(), form);
            return adoptOwnedWithAlloc(alloc, buf);
        }
    }.tryNormalize else struct {
        pub fn tryNormalize(self: String, alloc: std.mem.Allocator, form: NormForm) !String {
            const buf = try unicode.normalize(alloc, self.bytes(), form);
            return adoptOwnedWithAlloc(alloc, buf);
        }
    }.tryNormalize;

    pub const replace = if (config.is_ambient) struct {
        pub fn replace(self: String, needle: []const u8, replacement: []const u8) config.OomResult(String) {
            return config.unwrapOom(self.replaceWithAlloc(runtime.atomicAllocator(), needle, replacement, true));
        }
    }.replace else struct {
        pub fn replace(self: String, alloc: std.mem.Allocator, needle: []const u8, replacement: []const u8) config.OomResult(String) {
            return config.unwrapOom(self.replaceWithAlloc(alloc, needle, replacement, true));
        }
    }.replace;

    pub const replaceFirst = if (config.is_ambient) struct {
        pub fn replaceFirst(self: String, needle: []const u8, replacement: []const u8) config.OomResult(String) {
            return config.unwrapOom(self.replaceWithAlloc(runtime.atomicAllocator(), needle, replacement, false));
        }
    }.replaceFirst else struct {
        pub fn replaceFirst(self: String, alloc: std.mem.Allocator, needle: []const u8, replacement: []const u8) config.OomResult(String) {
            return config.unwrapOom(self.replaceWithAlloc(alloc, needle, replacement, false));
        }
    }.replaceFirst;

    pub const padLeft = if (config.is_ambient) struct {
        pub fn padLeft(self: String, width: usize, fill: u8) config.OomResult(String) {
            return config.unwrapOom(self.padWithAlloc(runtime.atomicAllocator(), width, fill, true));
        }
    }.padLeft else struct {
        pub fn padLeft(self: String, alloc: std.mem.Allocator, width: usize, fill: u8) config.OomResult(String) {
            return config.unwrapOom(self.padWithAlloc(alloc, width, fill, true));
        }
    }.padLeft;

    pub const padRight = if (config.is_ambient) struct {
        pub fn padRight(self: String, width: usize, fill: u8) config.OomResult(String) {
            return config.unwrapOom(self.padWithAlloc(runtime.atomicAllocator(), width, fill, false));
        }
    }.padRight else struct {
        pub fn padRight(self: String, alloc: std.mem.Allocator, width: usize, fill: u8) config.OomResult(String) {
            return config.unwrapOom(self.padWithAlloc(alloc, width, fill, false));
        }
    }.padRight;

    pub const split = if (config.is_ambient) struct {
        pub fn split(self: String, sep: []const u8) config.OomResult([]String) {
            return config.unwrapOom(self.splitWithAlloc(runtime.defaultAllocator(), sep));
        }
    }.split else struct {
        pub fn split(self: String, alloc: std.mem.Allocator, sep: []const u8) config.OomResult([]String) {
            return config.unwrapOom(self.splitWithAlloc(alloc, sep));
        }
    }.split;

    pub const join = if (config.is_ambient) struct {
        pub fn join(sep: []const u8, parts: []const String) config.OomResult(String) {
            return config.unwrapOom(joinWithAlloc(runtime.atomicAllocator(), sep, parts));
        }
    }.join else struct {
        pub fn join(alloc: std.mem.Allocator, sep: []const u8, parts: []const String) config.OomResult(String) {
            return config.unwrapOom(joinWithAlloc(alloc, sep, parts));
        }
    }.join;

    pub fn adoptOwnedSlice(alloc: std.mem.Allocator, buf: []u8) String {
        return .{ .storage = sso.Storage.adoptOwned(alloc, buf) };
    }

    pub fn jsonStringify(self: String, jw: anytype) !void {
        try jw.write(self.bytes());
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !String {
        const s = try std.json.innerParse([]const u8, alloc, source, options);
        return fromWithAlloc(if (comptime config.is_ambient) runtime.atomicAllocator() else alloc, s);
    }

    pub const joinSlices = if (config.is_ambient) struct {
        pub fn joinSlices(sep: []const u8, parts: []const []const u8) config.OomResult(String) {
            return config.unwrapOom(joinSlicesWithAlloc(runtime.atomicAllocator(), sep, parts));
        }
    }.joinSlices else struct {
        pub fn joinSlices(alloc: std.mem.Allocator, sep: []const u8, parts: []const []const u8) config.OomResult(String) {
            return config.unwrapOom(joinSlicesWithAlloc(alloc, sep, parts));
        }
    }.joinSlices;
};

/// Contiguous growable string builder.
pub const StringBuilder = struct {
    buf: std.ArrayList(u8) = .empty,
    allocator: if (config.is_explicit) std.mem.Allocator else void = if (config.is_explicit) undefined else {},

    pub const init = if (config.is_ambient) struct {
        pub fn init() StringBuilder {
            return .{};
        }
    }.init else struct {
        pub fn init(alloc: std.mem.Allocator) StringBuilder {
            return .{ .buf = .empty, .allocator = alloc };
        }
    }.init;

    inline fn getAlloc(self: *const StringBuilder) std.mem.Allocator {
        return if (config.is_ambient) runtime.atomicAllocator() else self.allocator;
    }

    pub fn deinit(self: *StringBuilder) void {
        self.buf.deinit(self.getAlloc());
    }

    pub fn clear(self: *StringBuilder) void {
        self.buf.clearRetainingCapacity();
    }

    pub fn len(self: *const StringBuilder) usize {
        return self.buf.items.len;
    }

    pub fn slice(self: *const StringBuilder) []const u8 {
        return self.buf.items;
    }

    pub fn append(self: *StringBuilder, data: []const u8) config.OomResult(void) {
        return config.unwrapOom(self.buf.appendSlice(self.getAlloc(), data));
    }

    pub fn appendStr(self: *StringBuilder, s: String) config.OomResult(void) {
        return config.unwrapOom(self.buf.appendSlice(self.getAlloc(), s.bytes()));
    }

    pub fn appendByte(self: *StringBuilder, byte: u8) config.OomResult(void) {
        return config.unwrapOom(self.buf.append(self.getAlloc(), byte));
    }

    pub fn appendLine(self: *StringBuilder, data: []const u8) config.OomResult(void) {
        return config.unwrapOom(self.appendLineFallible(data));
    }

    fn appendLineFallible(self: *StringBuilder, data: []const u8) std.mem.Allocator.Error!void {
        const alloc = self.getAlloc();
        try self.buf.appendSlice(alloc, data);
        try self.buf.append(alloc, '\n');
    }

    pub fn appendFmt(self: *StringBuilder, comptime fmt_str: []const u8, args: anytype) config.OomResult(void) {
        return config.unwrapOom(self.buf.print(self.getAlloc(), fmt_str, args));
    }

    pub fn toString(self: *const StringBuilder) config.OomResult(String) {
        return config.unwrapOom(String.fromWithAlloc(self.getAlloc(), self.buf.items));
    }
};

// -----------------------------------------------------------------------------
// Unit Tests (verified across Ambient/GC, Explicit/LeakCheck, -Doom=panic|error)
// -----------------------------------------------------------------------------

fn testStrFrom(data: []const u8) !String {
    return if (config.is_ambient)
        config.asErrorUnion(String.from(data))
    else
        config.asErrorUnion(String.from(std.testing.allocator, data));
}

fn testStrDeinit(s: *String) void {
    if (config.is_ambient) s.deinit() else s.deinit(std.testing.allocator);
}

test "SSO boundary (23 bytes inline vs 24 bytes heap) and static literal" {
    var s23 = try testStrFrom("12345678901234567890123");
    defer testStrDeinit(&s23);
    try std.testing.expectEqual(@as(usize, 23), s23.len());
    try std.testing.expect(s23.isInline());

    var s24 = try testStrFrom("123456789012345678901234");
    defer testStrDeinit(&s24);
    try std.testing.expectEqual(@as(usize, 24), s24.len());
    try std.testing.expect(!s24.isInline());

    var lit = String.fromLiteral("this is a long static literal string stored in rodata");
    defer testStrDeinit(&lit);
    try std.testing.expect(!lit.isInline());
    try std.testing.expect(lit.startsWith("this is a long"));
}

test "String fluent ops: concat, replace, split, join, trim, fmt" {
    var base = try testStrFrom("  hello, zig, high  ");
    defer testStrDeinit(&base);

    var trimmed = if (config.is_ambient)
        try config.asErrorUnion(base.trim())
    else
        try config.asErrorUnion(base.trim(std.testing.allocator));
    defer testStrDeinit(&trimmed);
    try std.testing.expectEqualStrings("hello, zig, high", trimmed.bytes());

    var replaced = if (config.is_ambient)
        try config.asErrorUnion(trimmed.replace(", ", "|"))
    else
        try config.asErrorUnion(trimmed.replace(std.testing.allocator, ", ", "|"));
    defer testStrDeinit(&replaced);
    try std.testing.expectEqualStrings("hello|zig|high", replaced.bytes());

    const parts = if (config.is_ambient)
        try config.asErrorUnion(replaced.split("|"))
    else
        try config.asErrorUnion(replaced.split(std.testing.allocator, "|"));
    defer {
        for (parts) |*p| testStrDeinit(p);
        if (config.is_explicit) std.testing.allocator.free(parts);
    }
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("zig", parts[1].bytes());

    var rejoined = if (config.is_ambient)
        try config.asErrorUnion(String.join(" -> ", parts))
    else
        try config.asErrorUnion(String.join(std.testing.allocator, " -> ", parts));
    defer testStrDeinit(&rejoined);
    try std.testing.expectEqualStrings("hello -> zig -> high", rejoined.bytes());

    var formatted = if (config.is_ambient)
        try config.asErrorUnion(String.fmt("val={d}, s={s}", .{ 42, "ok" }))
    else
        try config.asErrorUnion(String.fmt(std.testing.allocator, "val={d}, s={s}", .{ 42, "ok" }));
    defer testStrDeinit(&formatted);
    try std.testing.expectEqualStrings("val=42, s=ok", formatted.bytes());

    if (comptime config.is_ambient and config.oom_panics) {
        // Verify infallible fluent chaining without any `try`
        const chained = String.from("  zig high  ").trim().toUpper().replace(" ", "_");
        try std.testing.expectEqualStrings("ZIG_HIGH", chained.bytes());
    }
}

test "Unicode normalization, casing, and grapheme segmentation" {
    if (comptime config.has_utf8proc) {
        var decomposed = try testStrFrom("e\u{0301}clair");
        defer testStrDeinit(&decomposed);
        var nfc = if (config.is_ambient)
            try config.asErrorUnion(decomposed.normalize(.nfc))
        else
            try config.asErrorUnion(decomposed.normalize(std.testing.allocator, .nfc));
        defer testStrDeinit(&nfc);
        try std.testing.expectEqualStrings("éclair", nfc.bytes());

        var lower = try testStrFrom("über-straße");
        defer testStrDeinit(&lower);
        var upper = if (config.is_ambient)
            try config.asErrorUnion(lower.toUpper())
        else
            try config.asErrorUnion(lower.toUpper(std.testing.allocator));
        defer testStrDeinit(&upper);
        try std.testing.expectEqualStrings("ÜBER-STRAẞE", upper.bytes());

        var family = try testStrFrom("👨‍👩‍👧‍👦!");
        defer testStrDeinit(&family);
        try std.testing.expectEqual(@as(usize, 2), family.graphemeCount());
    } else {
        var ascii_str = try testStrFrom("Hello Zig");
        defer testStrDeinit(&ascii_str);
        var up = if (config.is_ambient)
            try config.asErrorUnion(ascii_str.toUpper())
        else
            try config.asErrorUnion(ascii_str.toUpper(std.testing.allocator));
        defer testStrDeinit(&up);
        try std.testing.expectEqualStrings("HELLO ZIG", up.bytes());
    }
}

test "StringBuilder builds long heap string cleanly" {
    var sb = if (config.is_ambient)
        StringBuilder.init()
    else
        StringBuilder.init(std.testing.allocator);
    defer sb.deinit();

    try config.asErrorUnion(sb.append("item-"));
    try config.asErrorUnion(sb.appendFmt("{d}:", .{101}));
    try config.asErrorUnion(sb.appendLine("ready and longer than 23 bytes total"));
    var res = try config.asErrorUnion(sb.toString());
    defer testStrDeinit(&res);
    try std.testing.expect(!res.isInline());
    try std.testing.expectEqualStrings("item-101:ready and longer than 23 bytes total\n", res.bytes());
}

test {
    _ = scan;
}
