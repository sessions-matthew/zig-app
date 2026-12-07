//! Compile-time feature and backend configuration for `zig-high`.
//! Resolved from `build_options` emitted by `build.zig`.

const std = @import("std");
const build_options = @import("build_options");

pub const ContextMode = enum {
    ambient,
    explicit,
};

pub const OomMode = enum {
    panic,
    @"error",
};

pub const MemBackend = enum {
    gc,
    mimalloc,
    std,
};

pub const UnicodeBackend = enum {
    utf8proc,
    zig,
};

pub const RegexBackend = enum {
    pcre2,
    zig,
};

pub const context_mode: ContextMode = switch (build_options.context_mode) {
    .ambient => .ambient,
    .explicit => .explicit,
};

pub const oom_mode: OomMode = switch (build_options.oom_mode) {
    .panic => .panic,
    .@"error" => .@"error",
};

pub const mem_backend: MemBackend = switch (build_options.mem_backend) {
    .gc => .gc,
    .mimalloc => .mimalloc,
    .std => .std,
};

pub const unicode_backend: UnicodeBackend = switch (build_options.unicode_backend) {
    .utf8proc => .utf8proc,
    .zig => .zig,
};

pub const regex_backend: RegexBackend = switch (build_options.regex_backend) {
    .pcre2 => .pcre2,
    .zig => .zig,
};

pub const is_ambient: bool = (context_mode == .ambient);
pub const is_explicit: bool = (context_mode == .explicit);
pub const oom_panics: bool = (oom_mode == .panic);

pub const has_gc: bool = (mem_backend == .gc);
pub const has_mimalloc: bool = (mem_backend == .mimalloc);
pub const has_std_mem: bool = (mem_backend == .std);

pub const has_utf8proc: bool = (unicode_backend == .utf8proc);
pub const has_pcre2: bool = (regex_backend == .pcre2);
pub const has_compiler_extensions: bool = @hasDecl(std.zig, "has_zhigh_extensions");

pub const enable_strings: bool = build_options.enable_strings;
pub const enable_regex: bool = build_options.enable_regex;
pub const enable_collections: bool = build_options.enable_collections;
pub const enable_dod: bool = build_options.enable_dod;
pub const enable_sync: bool = build_options.enable_sync;
pub const enable_coro: bool = build_options.enable_coro;
pub const enable_errors: bool = build_options.enable_errors;
pub const enable_time: bool = build_options.enable_time;
pub const enable_json: bool = build_options.enable_json;
pub const enable_fs: bool = build_options.enable_fs;
pub const enable_cli: bool = build_options.enable_cli;
pub const enable_http: bool = build_options.enable_http;

pub fn OomPayload(comptime ResType: type) type {
    return switch (@typeInfo(ResType)) {
        .error_union => |eu| eu.payload,
        else => ResType,
    };
}

/// Returns `T` when `-Doom=panic` is active, or `Allocator.Error!T` when `-Doom=error` is active.
pub fn OomResult(comptime T: type) type {
    return if (oom_panics) T else std.mem.Allocator.Error!T;
}

/// Unwraps `res` by panicking on error in `-Doom=panic` mode, or propagates `res` in `-Doom=error` mode.
pub inline fn unwrapOom(res: anytype) OomResult(OomPayload(@TypeOf(res))) {
    if (comptime oom_panics) {
        return res catch |err| @panic(@errorName(err));
    } else {
        return res;
    }
}

/// Normalizes an `OomResult(T)` back into `Allocator.Error!T` for unified test assertions across `-Doom` modes.
pub inline fn asErrorUnion(res: anytype) std.mem.Allocator.Error!OomPayload(@TypeOf(res)) {
    return res;
}

pub fn assertAmbient(comptime caller: []const u8) void {
    if (is_explicit) {
        @compileError(caller ++ " is only available when -Dcontext=ambient; pass an explicit Allocator/Io in -Dcontext=explicit mode");
    }
}

pub fn assertExplicit(comptime caller: []const u8) void {
    if (is_ambient) {
        @compileError(caller ++ " is only available when -Dcontext=explicit; omit Allocator/Io in -Dcontext=ambient mode");
    }
}
