//! Pure-Zig Unicode fallback backend (`-Dunicode=zig`).

const std = @import("std");

pub const NormForm = enum {
    nfc,
    nfd,
    nfkc,
    nfkd,
};

pub fn normalize(alloc: std.mem.Allocator, input: []const u8, form: NormForm) ![]u8 {
    _ = form;
    return alloc.dupe(u8, input);
}

pub fn caseFold(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    return toLower(alloc, input);
}

pub fn toUpper(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, input);
    for (out) |*ch| {
        ch.* = std.ascii.toUpper(ch.*);
    }
    return out;
}

pub fn toLower(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, input);
    for (out) |*ch| {
        ch.* = std.ascii.toLower(ch.*);
    }
    return out;
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn displayWidth(input: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch 1;
        i += @min(seq_len, input.len - i);
        count += 1;
    }
    return count;
}

pub const GraphemeIterator = struct {
    bytes: []const u8,
    index: usize = 0,

    pub fn next(self: *GraphemeIterator) ?[]const u8 {
        if (self.index >= self.bytes.len) return null;
        const start = self.index;
        const seq_len = std.unicode.utf8ByteSequenceLength(self.bytes[self.index]) catch 1;
        self.index += @min(seq_len, self.bytes.len - self.index);
        return self.bytes[start..self.index];
    }
};
