//! `utf8proc` (v2.12.0) Unicode normalization, casing, grapheme, and display-width backend.

const std = @import("std");

pub const NormForm = enum {
    nfc,
    nfd,
    nfkc,
    nfkd,
};

const UTF8PROC_NULLTERM: c_int = 1 << 0;
const UTF8PROC_STABLE: c_int = 1 << 1;
const UTF8PROC_COMPAT: c_int = 1 << 2;
const UTF8PROC_COMPOSE: c_int = 1 << 3;
const UTF8PROC_DECOMPOSE: c_int = 1 << 4;
const UTF8PROC_CASEFOLD: c_int = 1 << 10;

extern "c" fn utf8proc_iterate(str: [*]const u8, strlen: isize, codepoint_ref: *i32) isize;
extern "c" fn utf8proc_encode_char(codepoint: i32, dst: [*]u8) isize;
extern "c" fn utf8proc_tolower(c: i32) i32;
extern "c" fn utf8proc_toupper(c: i32) i32;
extern "c" fn utf8proc_charwidth(codepoint: i32) c_int;
extern "c" fn utf8proc_grapheme_break_stateful(codepoint1: i32, codepoint2: i32, state: *i32) bool;
extern "c" fn utf8proc_map(str: [*]const u8, strlen: isize, dstptr: *?[*]u8, options: c_int) isize;

pub fn normalize(alloc: std.mem.Allocator, input: []const u8, form: NormForm) ![]u8 {
    if (input.len == 0) return alloc.alloc(u8, 0);
    const opts: c_int = switch (form) {
        .nfc => UTF8PROC_STABLE | UTF8PROC_COMPOSE,
        .nfd => UTF8PROC_STABLE | UTF8PROC_DECOMPOSE,
        .nfkc => UTF8PROC_STABLE | UTF8PROC_COMPAT | UTF8PROC_COMPOSE,
        .nfkd => UTF8PROC_STABLE | UTF8PROC_COMPAT | UTF8PROC_DECOMPOSE,
    };
    return mapWithOptions(alloc, input, opts);
}

pub fn caseFold(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    if (input.len == 0) return alloc.alloc(u8, 0);
    return mapWithOptions(alloc, input, UTF8PROC_STABLE | UTF8PROC_CASEFOLD);
}

fn mapWithOptions(alloc: std.mem.Allocator, input: []const u8, options: c_int) ![]u8 {
    var out_ptr: ?[*]u8 = null;
    const rc = utf8proc_map(input.ptr, @intCast(input.len), &out_ptr, options);
    defer if (out_ptr) |p| std.c.free(p);

    if (rc < 0) return error.InvalidUtf8;
    const len: usize = @intCast(rc);
    const src_ptr = out_ptr orelse return alloc.alloc(u8, 0);
    const result = try alloc.alloc(u8, len);
    @memcpy(result, src_ptr[0..len]);
    return result;
}

pub fn toUpper(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    return mapCodepoints(alloc, input, utf8proc_toupper);
}

pub fn toLower(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    return mapCodepoints(alloc, input, utf8proc_tolower);
}

fn mapCodepoints(
    alloc: std.mem.Allocator,
    input: []const u8,
    comptime mapper: fn (i32) callconv(.c) i32,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, input.len);

    var idx: usize = 0;
    var enc_buf: [4]u8 = undefined;
    while (idx < input.len) {
        var cp: i32 = 0;
        const step = utf8proc_iterate(input.ptr + idx, @intCast(input.len - idx), &cp);
        if (step <= 0) {
            try out.append(alloc, input[idx]);
            idx += 1;
            continue;
        }
        const mapped = mapper(cp);
        const enc_len = utf8proc_encode_char(mapped, &enc_buf);
        if (enc_len > 0) {
            try out.appendSlice(alloc, enc_buf[0..@intCast(enc_len)]);
        }
        idx += @intCast(step);
    }
    return out.toOwnedSlice(alloc);
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        var cpa: i32 = 0;
        var cpb: i32 = 0;
        const sa = utf8proc_iterate(a.ptr + ia, @intCast(a.len - ia), &cpa);
        const sb = utf8proc_iterate(b.ptr + ib, @intCast(b.len - ib), &cpb);
        if (sa <= 0 or sb <= 0) {
            if (a[ia] != b[ib]) return false;
            ia += 1;
            ib += 1;
            continue;
        }
        if (utf8proc_tolower(cpa) != utf8proc_tolower(cpb)) return false;
        ia += @intCast(sa);
        ib += @intCast(sb);
    }
    return ia == a.len and ib == b.len;
}

pub fn displayWidth(input: []const u8) usize {
    var idx: usize = 0;
    var width: usize = 0;
    while (idx < input.len) {
        var cp: i32 = 0;
        const step = utf8proc_iterate(input.ptr + idx, @intCast(input.len - idx), &cp);
        if (step <= 0) {
            idx += 1;
            continue;
        }
        const w = utf8proc_charwidth(cp);
        if (w > 0) width += @intCast(w);
        idx += @intCast(step);
    }
    return width;
}

pub const GraphemeIterator = struct {
    bytes: []const u8,
    index: usize = 0,

    pub fn next(self: *GraphemeIterator) ?[]const u8 {
        if (self.index >= self.bytes.len) return null;
        const start = self.index;
        var prev_cp: i32 = 0;
        const first_step = utf8proc_iterate(
            self.bytes.ptr + self.index,
            @intCast(self.bytes.len - self.index),
            &prev_cp,
        );
        if (first_step <= 0) {
            self.index += 1;
            return self.bytes[start..self.index];
        }
        self.index += @intCast(first_step);
        var state: i32 = 0;
        while (self.index < self.bytes.len) {
            var next_cp: i32 = 0;
            const step = utf8proc_iterate(
                self.bytes.ptr + self.index,
                @intCast(self.bytes.len - self.index),
                &next_cp,
            );
            if (step <= 0) break;
            if (utf8proc_grapheme_break_stateful(prev_cp, next_cp, &state)) break;
            self.index += @intCast(step);
            prev_cp = next_cp;
        }
        return self.bytes[start..self.index];
    }
};

comptime {
    _ = UTF8PROC_NULLTERM;
}
