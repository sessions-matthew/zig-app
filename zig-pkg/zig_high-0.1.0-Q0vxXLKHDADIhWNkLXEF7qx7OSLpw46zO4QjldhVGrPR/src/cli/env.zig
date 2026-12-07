//! Ergonomic environment variable and process argument inspection.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config");
const runtime = @import("runtime");
const str_mod = if (config.enable_strings) @import("str") else struct {};
const col_mod = if (config.enable_collections) @import("collections") else struct {};

const darwin_argv = struct {
    extern "c" fn _NSGetArgc() *c_int;
    extern "c" fn _NSGetArgv() *[*:null]?[*:0]u8;
};

/// Fast zero-allocation lookup for POSIX environment variables (`?[:0]const u8`).
pub fn getPosix(key: []const u8) ?[:0]const u8 {
    if (comptime builtin.os.tag == .windows) return null;
    const environ = runtime.defaultEnviron();
    return environ.getPosix(key);
}

fn getWithAlloc(alloc: std.mem.Allocator, io: std.Io, key: []const u8) !?str_mod.String {
    if (comptime builtin.os.tag != .windows) {
        if (runtime.defaultEnviron().getPosix(key)) |val_z| {
            return try str_mod.String.fromWithAlloc(alloc, val_z);
        }
        return null;
    }
    _ = io;
    const raw = std.process.Environ.getAlloc(runtime.defaultEnviron(), alloc, key) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => return err,
    };
    return str_mod.String.adoptOwnedSlice(alloc, raw);
}

/// Reads an environment variable as an owned `String` (returns `null` if unset).
pub const get = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn get(key: []const u8) ?str_mod.String {
        return getWithAlloc(runtime.atomicAllocator(), runtime.defaultIo(), key) catch null;
    }
}.get else struct {
    pub fn get(alloc: std.mem.Allocator, io: std.Io, key: []const u8) !?str_mod.String {
        return getWithAlloc(alloc, io, key);
    }
}.get;

/// Reads an environment variable or returns `fallback` when unset.
pub const getOr = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn getOr(key: []const u8, fallback: []const u8) config.OomResult(str_mod.String) {
        return get(key) orelse str_mod.String.from(fallback);
    }
}.getOr else struct {
    pub fn getOr(alloc: std.mem.Allocator, io: std.Io, key: []const u8, fallback: []const u8) !str_mod.String {
        return (try get(alloc, io, key)) orelse str_mod.String.from(alloc, fallback);
    }
}.getOr;

pub fn argsWithAlloc(alloc: std.mem.Allocator, io: std.Io) std.mem.Allocator.Error!col_mod.List(str_mod.String) {
    var out = if (comptime config.is_ambient) col_mod.List(str_mod.String).init() else col_mod.List(str_mod.String).init(alloc);
    errdefer {
        for (out.items()) |*a| a.deinitWithAlloc(alloc);
        out.deinit();
    }

    if (runtime.processInit()) |p| {
        var it = try std.process.Args.Iterator.initAllocator(p.minimal.args, alloc);
        defer it.deinit();
        while (it.next()) |arg| {
            try out.appendFallible(try str_mod.String.fromWithAlloc(alloc, arg));
        }
        return out;
    }

    if (comptime builtin.link_libc and builtin.os.tag.isDarwin()) {
        const argc_raw = darwin_argv._NSGetArgc().*;
        const argv = darwin_argv._NSGetArgv().*;
        const argc: usize = @intCast(@max(0, argc_raw));
        for (0..argc) |i| {
            const c_str = argv[i] orelse break;
            try out.appendFallible(try str_mod.String.fromWithAlloc(alloc, std.mem.span(c_str)));
        }
        return out;
    }

    if (comptime builtin.os.tag == .linux) {
        const raw = std.Io.Dir.readFileAlloc(.cwd(), io, "/proc/self/cmdline", alloc, .limited(1024 * 1024)) catch return out;
        defer alloc.free(raw);
        var it = std.mem.splitScalar(u8, raw, 0);
        while (it.next()) |part| {
            if (part.len == 0) continue;
            try out.appendFallible(try str_mod.String.fromWithAlloc(alloc, part));
        }
        return out;
    }

    return out;
}

/// Collects process CLI arguments (`argv`) into a `List(String)` even in zero-arg `main() void`.
pub const args = if (!(config.enable_strings and config.enable_collections)) struct {} else if (config.is_ambient) struct {
    pub fn args() config.OomResult(col_mod.List(str_mod.String)) {
        return config.unwrapOom(argsWithAlloc(runtime.atomicAllocator(), runtime.defaultIo()));
    }
}.args else struct {
    pub fn args(alloc: std.mem.Allocator, io: std.Io) config.OomResult(col_mod.List(str_mod.String)) {
        return config.unwrapOom(argsWithAlloc(alloc, io));
    }
}.args;
