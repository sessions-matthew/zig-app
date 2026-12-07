//! High-level path manipulation wrapping `std.fs.path` with zero-copy slice helpers
//! and `String`-returning `join` / `normalize`.

const std = @import("std");
const config = @import("config");
const runtime = @import("runtime");
const str_mod = if (config.enable_strings) @import("str") else struct {};

pub const sep = std.fs.path.sep;

pub fn basename(p: []const u8) []const u8 {
    return std.fs.path.basename(p);
}

pub fn dirname(p: []const u8) ?[]const u8 {
    return std.fs.path.dirname(p);
}

pub fn extension(p: []const u8) []const u8 {
    return std.fs.path.extension(p);
}

pub fn stem(p: []const u8) []const u8 {
    return std.fs.path.stem(p);
}

pub fn isAbsolute(p: []const u8) bool {
    return std.fs.path.isAbsolute(p);
}

fn joinWithAlloc(alloc: std.mem.Allocator, parts: []const []const u8) std.mem.Allocator.Error!str_mod.String {
    const joined = try std.fs.path.join(alloc, parts);
    return str_mod.String.adoptOwnedSlice(alloc, joined);
}

fn normalizeWithAlloc(alloc: std.mem.Allocator, p: []const u8) std.mem.Allocator.Error!str_mod.String {
    const resolved = try std.fs.path.resolveAlloc(alloc, &.{p});
    return str_mod.String.adoptOwnedSlice(alloc, resolved);
}

/// Joins path components using the platform separator into a `String`.
pub const join = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn join(parts: []const []const u8) config.OomResult(str_mod.String) {
        return config.unwrapOom(joinWithAlloc(runtime.atomicAllocator(), parts));
    }
}.join else struct {
    pub fn join(alloc: std.mem.Allocator, parts: []const []const u8) config.OomResult(str_mod.String) {
        return config.unwrapOom(joinWithAlloc(alloc, parts));
    }
}.join;

/// Resolves `.` and `..` segments cleanly inside `p`.
pub const normalize = if (!config.enable_strings) struct {} else if (config.is_ambient) struct {
    pub fn normalize(p: []const u8) config.OomResult(str_mod.String) {
        return config.unwrapOom(normalizeWithAlloc(runtime.atomicAllocator(), p));
    }
}.normalize else struct {
    pub fn normalize(alloc: std.mem.Allocator, p: []const u8) config.OomResult(str_mod.String) {
        return config.unwrapOom(normalizeWithAlloc(alloc, p));
    }
}.normalize;
