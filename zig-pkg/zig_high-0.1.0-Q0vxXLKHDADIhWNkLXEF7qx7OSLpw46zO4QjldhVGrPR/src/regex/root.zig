//! Regular expressions module (`PCRE2` 10.47 UTF-8+UCP default or pure-Zig `PikeVM` fallback).
//! Enforces `config.context_mode` (`.ambient` vs `.explicit`) and `config.oom_mode` (`-Doom=panic|error`).

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str = @import("str");

pub const backend = if (config.has_pcre2)
    @import("backends/pcre2.zig")
else
    @import("backends/pikevm.zig");

pub const CompileOptions = backend.CompileOptions;

pub const Match = struct {
    start: usize,
    end: usize,
    groups: []?[]const u8,
    re: *const Regex,

    pub fn slice(self: *const Match) []const u8 {
        return self.groups[0] orelse "";
    }

    pub fn group(self: *const Match, idx: usize) ?[]const u8 {
        if (idx >= self.groups.len) return null;
        return self.groups[idx];
    }

    pub const named = if (config.is_ambient) struct {
        pub fn named(self: *const Match, name: []const u8) ?[]const u8 {
            const idx = self.re.inner.namedGroupIndex(runtime.defaultAllocator(), name) orelse return null;
            return self.group(idx);
        }
    }.named else struct {
        pub fn named(self: *const Match, alloc: std.mem.Allocator, name: []const u8) ?[]const u8 {
            const idx = self.re.inner.namedGroupIndex(alloc, name) orelse return null;
            return self.group(idx);
        }
    }.named;

    pub fn deinitWithAlloc(self: *Match, alloc: std.mem.Allocator) void {
        alloc.free(self.groups);
        self.groups = &.{};
    }

    pub const deinit = if (config.is_ambient) struct {
        pub fn deinit(self: *Match) void {
            self.deinitWithAlloc(runtime.defaultAllocator());
        }
    }.deinit else struct {
        pub fn deinit(self: *Match, alloc: std.mem.Allocator) void {
            self.deinitWithAlloc(alloc);
        }
    }.deinit;
};

pub fn OpResult(comptime T: type) type {
    return if (config.oom_panics) T else anyerror!T;
}

inline fn unwrapOp(res: anytype) OpResult(config.OomPayload(@TypeOf(res))) {
    if (comptime config.oom_panics) {
        return res catch |err| @panic(@errorName(err));
    } else {
        return res;
    }
}

pub const Regex = struct {
    inner: backend.CompiledRegex,

    // -------------------------------------------------------------------------
    // Package-internal explicit-allocator helpers
    // -------------------------------------------------------------------------

    pub fn compileWithAlloc(alloc: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) !Regex {
        return .{ .inner = try backend.CompiledRegex.compile(alloc, pattern, opts) };
    }

    pub fn deinitWithAlloc(self: *Regex, alloc: std.mem.Allocator) void {
        self.inner.deinit(alloc);
    }

    pub fn findWithAlloc(self: *const Regex, alloc: std.mem.Allocator, input: []const u8) !?Match {
        const raw = (try self.inner.findAt(alloc, input, 0)) orelse return null;
        return .{
            .start = raw.start,
            .end = raw.end,
            .groups = raw.groups,
            .re = self,
        };
    }

    pub fn findAllWithAlloc(self: *const Regex, alloc: std.mem.Allocator, input: []const u8) ![]Match {
        var list: std.ArrayList(Match) = .empty;
        errdefer {
            for (list.items) |*m| m.deinitWithAlloc(alloc);
            list.deinit(alloc);
        }

        var pos: usize = 0;
        while (pos <= input.len) {
            const raw = (try self.inner.findAt(alloc, input, pos)) orelse break;
            try list.append(alloc, .{
                .start = raw.start,
                .end = raw.end,
                .groups = raw.groups,
                .re = self,
            });
            if (raw.end == pos) {
                pos += 1;
            } else {
                pos = raw.end;
            }
        }
        return list.toOwnedSlice(alloc);
    }

    pub fn replaceWithAlloc(
        self: *const Regex,
        alloc: std.mem.Allocator,
        input: []const u8,
        replacement: []const u8,
        global: bool,
    ) !str.String {
        const buf = try self.inner.replace(alloc, input, replacement, global);
        return str.String.adoptOwnedWithAlloc(alloc, buf);
    }

    pub fn splitWithAlloc(self: *const Regex, alloc: std.mem.Allocator, input: []const u8) ![]str.String {
        var list: std.ArrayList(str.String) = .empty;
        errdefer {
            for (list.items) |*s| s.deinitWithAlloc(alloc);
            list.deinit(alloc);
        }

        var pos: usize = 0;
        var last_cut: usize = 0;
        while (pos <= input.len) {
            const raw = (try self.inner.findAt(alloc, input, pos)) orelse break;
            defer alloc.free(raw.groups);

            try list.append(alloc, try str.String.fromWithAlloc(alloc, input[last_cut..raw.start]));
            last_cut = raw.end;
            pos = if (raw.end == pos) pos + 1 else raw.end;
        }
        try list.append(alloc, try str.String.fromWithAlloc(alloc, input[last_cut..]));
        return list.toOwnedSlice(alloc);
    }

    // -------------------------------------------------------------------------
    // Enforced ContextMode + OomMode Public API
    // -------------------------------------------------------------------------

    pub const compile = if (config.is_ambient) struct {
        pub fn compile(pattern: []const u8, opts: CompileOptions) !Regex {
            return compileWithAlloc(runtime.defaultAllocator(), pattern, opts);
        }
    }.compile else struct {
        pub fn compile(alloc: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) !Regex {
            return compileWithAlloc(alloc, pattern, opts);
        }
    }.compile;

    /// Compiles a pattern and panics on invalid regex syntax or OOM (ideal for static/literal patterns).
    pub const mustCompile = if (config.is_ambient) struct {
        pub fn mustCompile(pattern: []const u8, opts: CompileOptions) Regex {
            return compileWithAlloc(runtime.defaultAllocator(), pattern, opts) catch |err| @panic(@errorName(err));
        }
    }.mustCompile else struct {
        pub fn mustCompile(alloc: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) Regex {
            return compileWithAlloc(alloc, pattern, opts) catch |err| @panic(@errorName(err));
        }
    }.mustCompile;

    pub const deinit = if (config.is_ambient) struct {
        pub fn deinit(self: *Regex) void {
            self.deinitWithAlloc(runtime.defaultAllocator());
        }
    }.deinit else struct {
        pub fn deinit(self: *Regex, alloc: std.mem.Allocator) void {
            self.deinitWithAlloc(alloc);
        }
    }.deinit;

    pub fn isMatch(self: *const Regex, input: []const u8) bool {
        return self.inner.isMatch(input);
    }

    pub const find = if (config.is_ambient) struct {
        pub fn find(self: *const Regex, input: []const u8) OpResult(?Match) {
            return unwrapOp(self.findWithAlloc(runtime.defaultAllocator(), input));
        }
    }.find else struct {
        pub fn find(self: *const Regex, alloc: std.mem.Allocator, input: []const u8) OpResult(?Match) {
            return unwrapOp(self.findWithAlloc(alloc, input));
        }
    }.find;

    pub const findAll = if (config.is_ambient) struct {
        pub fn findAll(self: *const Regex, input: []const u8) OpResult([]Match) {
            return unwrapOp(self.findAllWithAlloc(runtime.defaultAllocator(), input));
        }
    }.findAll else struct {
        pub fn findAll(self: *const Regex, alloc: std.mem.Allocator, input: []const u8) OpResult([]Match) {
            return unwrapOp(self.findAllWithAlloc(alloc, input));
        }
    }.findAll;

    pub const replace = if (config.is_ambient) struct {
        pub fn replace(self: *const Regex, input: []const u8, replacement: []const u8) OpResult(str.String) {
            return unwrapOp(self.replaceWithAlloc(runtime.atomicAllocator(), input, replacement, false));
        }
    }.replace else struct {
        pub fn replace(self: *const Regex, alloc: std.mem.Allocator, input: []const u8, replacement: []const u8) OpResult(str.String) {
            return unwrapOp(self.replaceWithAlloc(alloc, input, replacement, false));
        }
    }.replace;

    pub const replaceAll = if (config.is_ambient) struct {
        pub fn replaceAll(self: *const Regex, input: []const u8, replacement: []const u8) OpResult(str.String) {
            return unwrapOp(self.replaceWithAlloc(runtime.atomicAllocator(), input, replacement, true));
        }
    }.replaceAll else struct {
        pub fn replaceAll(self: *const Regex, alloc: std.mem.Allocator, input: []const u8, replacement: []const u8) OpResult(str.String) {
            return unwrapOp(self.replaceWithAlloc(alloc, input, replacement, true));
        }
    }.replaceAll;

    pub const split = if (config.is_ambient) struct {
        pub fn split(self: *const Regex, input: []const u8) OpResult([]str.String) {
            return unwrapOp(self.splitWithAlloc(runtime.defaultAllocator(), input));
        }
    }.split else struct {
        pub fn split(self: *const Regex, alloc: std.mem.Allocator, input: []const u8) OpResult([]str.String) {
            return unwrapOp(self.splitWithAlloc(alloc, input));
        }
    }.split;
};

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

fn testCompile(pattern: []const u8, opts: CompileOptions) !Regex {
    return if (config.is_ambient)
        Regex.compile(pattern, opts)
    else
        Regex.compile(std.testing.allocator, pattern, opts);
}

fn testDeinitRe(re: *Regex) void {
    if (config.is_ambient) re.deinit() else re.deinit(std.testing.allocator);
}

fn asAnyErr(res: anytype) anyerror!config.OomPayload(@TypeOf(res)) {
    return res;
}

test "Regex match, find, findAll, replace, replaceAll, and split" {
    var re = try testCompile("([a-z]+)=(\\d+)", .{});
    defer testDeinitRe(&re);

    try std.testing.expect(re.isMatch("k=42"));
    try std.testing.expect(!re.isMatch("123=abc"));

    const m_opt = if (config.is_ambient)
        try asAnyErr(re.find("pre foo=123 bar=456"))
    else
        try asAnyErr(re.find(std.testing.allocator, "pre foo=123 bar=456"));
    try std.testing.expect(m_opt != null);
    {
        var m = m_opt.?;
        defer if (config.is_ambient) m.deinit() else m.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("foo=123", m.slice());
        try std.testing.expectEqualStrings("foo", m.group(1).?);
        try std.testing.expectEqualStrings("123", m.group(2).?);
    }

    const all = if (config.is_ambient)
        try asAnyErr(re.findAll("a=1 b=22 c=333"))
    else
        try asAnyErr(re.findAll(std.testing.allocator, "a=1 b=22 c=333"));
    defer {
        for (all) |*m| {
            if (config.is_ambient) m.deinit() else m.deinit(std.testing.allocator);
        }
        if (config.is_explicit) std.testing.allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("333", all[2].group(2).?);

    var rep_one = if (config.is_ambient)
        try asAnyErr(re.replace("a=1 b=2", "$1:$2"))
    else
        try asAnyErr(re.replace(std.testing.allocator, "a=1 b=2", "$1:$2"));
    defer if (config.is_ambient) rep_one.deinit() else rep_one.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("a:1 b=2", rep_one.bytes());

    var rep_all = if (config.is_ambient)
        try asAnyErr(re.replaceAll("a=1 b=2", "[$1:$2]"))
    else
        try asAnyErr(re.replaceAll(std.testing.allocator, "a=1 b=2", "[$1:$2]"));
    defer if (config.is_ambient) rep_all.deinit() else rep_all.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("[a:1] [b:2]", rep_all.bytes());

    var sep_re = try testCompile("[,;]\\s*", .{});
    defer testDeinitRe(&sep_re);
    const parts = if (config.is_ambient)
        try asAnyErr(sep_re.split("one, two;  three"))
    else
        try asAnyErr(sep_re.split(std.testing.allocator, "one, two;  three"));
    defer {
        for (parts) |*p| {
            if (config.is_ambient) p.deinit() else p.deinit(std.testing.allocator);
        }
        if (config.is_explicit) std.testing.allocator.free(parts);
    }
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("three", parts[2].bytes());
}

test "PCRE2 named captures and Unicode properties" {
    if (comptime !config.has_pcre2) return;

    var re = if (config.is_ambient)
        Regex.mustCompile("(?<year>\\d{4})-(?<month>\\d{2})\\s+(?<word>\\p{L}+)", .{})
    else
        Regex.mustCompile(std.testing.allocator, "(?<year>\\d{4})-(?<month>\\d{2})\\s+(?<word>\\p{L}+)", .{});
    defer testDeinitRe(&re);

    const m_opt = if (config.is_ambient)
        try asAnyErr(re.find("date: 2026-11 Zürich"))
    else
        try asAnyErr(re.find(std.testing.allocator, "date: 2026-11 Zürich"));
    try std.testing.expect(m_opt != null);
    var m = m_opt.?;
    defer if (config.is_ambient) m.deinit() else m.deinit(std.testing.allocator);

    const year = if (config.is_ambient) m.named("year") else m.named(std.testing.allocator, "year");
    const month = if (config.is_ambient) m.named("month") else m.named(std.testing.allocator, "month");
    const word = if (config.is_ambient) m.named("word") else m.named(std.testing.allocator, "word");

    try std.testing.expectEqualStrings("2026", year.?);
    try std.testing.expectEqualStrings("11", month.?);
    try std.testing.expectEqualStrings("Zürich", word.?);
}
