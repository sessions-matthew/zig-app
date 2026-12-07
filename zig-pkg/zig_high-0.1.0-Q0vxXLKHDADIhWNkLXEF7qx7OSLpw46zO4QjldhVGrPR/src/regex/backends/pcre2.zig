//! PCRE2 (10.47, 8-bit UTF-8 + Unicode UCP) regular expression backend.
//! Supports optional Boehm GC finalization so compiled regexes are cleaned up
//! automatically in `.ambient` + `.gc` mode if `deinit()` is omitted.

const std = @import("std");
const config = @import("config");
const mem = @import("mem");
const runtime = @import("runtime");

pub const CompileOptions = struct {
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    unicode: bool = true,
};

const pcre2_code_8 = opaque {};
const pcre2_match_data_8 = opaque {};
const pcre2_compile_context_8 = opaque {};
const pcre2_match_context_8 = opaque {};

const PCRE2_CASELESS: u32 = 0x00000008;
const PCRE2_DOTALL: u32 = 0x00000020;
const PCRE2_MULTILINE: u32 = 0x00000400;
const PCRE2_UCP: u32 = 0x00020000;
const PCRE2_UTF: u32 = 0x00080000;

const PCRE2_SUBSTITUTE_GLOBAL: u32 = 0x00000100;
const PCRE2_SUBSTITUTE_EXTENDED: u32 = 0x00000200;
const PCRE2_SUBSTITUTE_OVERFLOW_LENGTH: u32 = 0x00001000;

const PCRE2_ERROR_NOMATCH: c_int = -1;
const PCRE2_ERROR_NOMEMORY: c_int = -48;
const PCRE2_UNSET: usize = ~@as(usize, 0);

extern "c" fn pcre2_compile_8(
    pattern: [*]const u8,
    length: usize,
    options: u32,
    errorcode: *c_int,
    erroroffset: *usize,
    ccontext: ?*pcre2_compile_context_8,
) ?*pcre2_code_8;
extern "c" fn pcre2_code_free_8(code: ?*pcre2_code_8) void;
extern "c" fn pcre2_match_data_create_from_pattern_8(
    code: *const pcre2_code_8,
    gcontext: ?*anyopaque,
) ?*pcre2_match_data_8;
extern "c" fn pcre2_match_data_free_8(match_data: ?*pcre2_match_data_8) void;
extern "c" fn pcre2_match_8(
    code: *const pcre2_code_8,
    subject: [*]const u8,
    length: usize,
    startoffset: usize,
    options: u32,
    match_data: *pcre2_match_data_8,
    mcontext: ?*pcre2_match_context_8,
) c_int;
extern "c" fn pcre2_get_ovector_pointer_8(match_data: *pcre2_match_data_8) [*]usize;
extern "c" fn pcre2_get_ovector_count_8(match_data: *pcre2_match_data_8) u32;
extern "c" fn pcre2_substitute_8(
    code: *const pcre2_code_8,
    subject: [*]const u8,
    length: usize,
    startoffset: usize,
    options: u32,
    match_data: ?*pcre2_match_data_8,
    mcontext: ?*pcre2_match_context_8,
    replacement: [*]const u8,
    rlength: usize,
    outputbuffer: [*]u8,
    outlengthptr: *usize,
) c_int;
extern "c" fn pcre2_substring_number_from_name_8(
    code: *const pcre2_code_8,
    name: [*:0]const u8,
) c_int;

const CodeHolder = struct {
    code: ?*pcre2_code_8,
};

fn finalizeCodeHolder(obj: ?*anyopaque, cd: ?*anyopaque) callconv(.c) void {
    _ = cd;
    const holder: *CodeHolder = @ptrCast(@alignCast(obj orelse return));
    if (holder.code) |c| {
        holder.code = null;
        pcre2_code_free_8(c);
    }
}

pub const CompiledRegex = struct {
    code: ?*pcre2_code_8,
    gc_holder: ?*CodeHolder,

    pub fn compile(alloc: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) !CompiledRegex {
        var flags: u32 = 0;
        if (opts.unicode) flags |= PCRE2_UTF | PCRE2_UCP;
        if (opts.ignore_case) flags |= PCRE2_CASELESS;
        if (opts.multiline) flags |= PCRE2_MULTILINE;
        if (opts.dot_all) flags |= PCRE2_DOTALL;

        var err_code: c_int = 0;
        var err_offset: usize = 0;
        const raw_code = pcre2_compile_8(
            pattern.ptr,
            pattern.len,
            flags,
            &err_code,
            &err_offset,
            null,
        ) orelse return error.InvalidRegex;

        if (comptime config.has_gc and config.is_ambient) {
            const holder = alloc.create(CodeHolder) catch {
                pcre2_code_free_8(raw_code);
                return error.OutOfMemory;
            };
            holder.* = .{ .code = raw_code };
            mem.gc.registerFinalizer(holder, finalizeCodeHolder, null);
            return .{ .code = raw_code, .gc_holder = holder };
        }
        return .{ .code = raw_code, .gc_holder = null };
    }

    pub fn deinit(self: *CompiledRegex, alloc: std.mem.Allocator) void {
        _ = alloc;
        if (self.gc_holder) |h| {
            h.code = null;
            self.gc_holder = null;
        }
        if (self.code) |c| {
            self.code = null;
            pcre2_code_free_8(c);
        }
    }

    pub fn isMatch(self: *const CompiledRegex, input: []const u8) bool {
        const code = self.code orelse return false;
        const mdata = pcre2_match_data_create_from_pattern_8(code, null) orelse return false;
        defer pcre2_match_data_free_8(mdata);
        const rc = pcre2_match_8(code, input.ptr, input.len, 0, 0, mdata, null);
        return rc >= 0;
    }

    pub const RawMatch = struct {
        start: usize,
        end: usize,
        groups: []?[]const u8,
    };

    pub fn findAt(
        self: *const CompiledRegex,
        alloc: std.mem.Allocator,
        input: []const u8,
        start_offset: usize,
    ) !?RawMatch {
        const code = self.code orelse return null;
        if (start_offset > input.len) return null;
        const mdata = pcre2_match_data_create_from_pattern_8(code, null) orelse return error.OutOfMemory;
        defer pcre2_match_data_free_8(mdata);

        const rc = pcre2_match_8(code, input.ptr, input.len, start_offset, 0, mdata, null);
        if (rc == PCRE2_ERROR_NOMATCH) return null;
        if (rc < 0) return error.RegexMatchFailed;

        const ovec = pcre2_get_ovector_pointer_8(mdata);
        const count: usize = @intCast(pcre2_get_ovector_count_8(mdata));
        const groups = try alloc.alloc(?[]const u8, count);
        errdefer alloc.free(groups);

        for (0..count) |i| {
            const s = ovec[i * 2];
            const e = ovec[i * 2 + 1];
            if (s == PCRE2_UNSET or e == PCRE2_UNSET or s > e or e > input.len) {
                groups[i] = null;
            } else {
                groups[i] = input[s..e];
            }
        }
        return .{
            .start = ovec[0],
            .end = ovec[1],
            .groups = groups,
        };
    }

    pub fn namedGroupIndex(self: *const CompiledRegex, alloc: std.mem.Allocator, name: []const u8) ?usize {
        const code = self.code orelse return null;
        var stack_buf: [128]u8 = undefined;
        const name_z: [:0]const u8 = if (name.len < stack_buf.len) blk: {
            @memcpy(stack_buf[0..name.len], name);
            stack_buf[name.len] = 0;
            break :blk stack_buf[0..name.len :0];
        } else {
            const heap_z = alloc.alloc(u8, name.len + 1) catch return null;
            defer alloc.free(heap_z);
            @memcpy(heap_z[0..name.len], name);
            heap_z[name.len] = 0;
            const idx = pcre2_substring_number_from_name_8(code, @ptrCast(heap_z.ptr));
            return if (idx >= 0) @intCast(idx) else null;
        };
        const idx = pcre2_substring_number_from_name_8(code, name_z.ptr);
        return if (idx >= 0) @intCast(idx) else null;
    }

    pub fn replace(
        self: *const CompiledRegex,
        alloc: std.mem.Allocator,
        input: []const u8,
        replacement: []const u8,
        global: bool,
    ) ![]u8 {
        const code = self.code orelse return alloc.dupe(u8, input);
        var opts: u32 = PCRE2_SUBSTITUTE_OVERFLOW_LENGTH | PCRE2_SUBSTITUTE_EXTENDED;
        if (global) opts |= PCRE2_SUBSTITUTE_GLOBAL;

        var cap: usize = @max(input.len + replacement.len + 64, 128);
        var buf = try alloc.alloc(u8, cap);
        errdefer alloc.free(buf);

        var out_len: usize = cap;
        var rc = pcre2_substitute_8(
            code,
            input.ptr,
            input.len,
            0,
            opts,
            null,
            null,
            replacement.ptr,
            replacement.len,
            buf.ptr,
            &out_len,
        );

        if (rc == PCRE2_ERROR_NOMEMORY) {
            alloc.free(buf);
            cap = out_len + 1;
            buf = try alloc.alloc(u8, cap);
            out_len = cap;
            rc = pcre2_substitute_8(
                code,
                input.ptr,
                input.len,
                0,
                opts,
                null,
                null,
                replacement.ptr,
                replacement.len,
                buf.ptr,
                &out_len,
            );
        }

        if (rc < 0) return error.RegexReplaceFailed;
        const exact = try alloc.alloc(u8, out_len);
        @memcpy(exact, buf[0..out_len]);
        alloc.free(buf);
        return exact;
    }
};

comptime {
    _ = runtime;
}
