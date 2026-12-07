//! Zero-copy-fast-path JSONC (`//` line comments, `/* ... */` block comments, and trailing commas)
//! sanitizer preserving exact 1:1 line and byte/column offsets for `std.json.Diagnostics`.

const std = @import("std");

pub const Sanitized = struct {
    slice: []const u8,
    owned: ?[]u8 = null,

    pub fn isOwned(self: Sanitized) bool {
        return self.owned != null;
    }

    pub fn deinit(self: Sanitized, alloc: std.mem.Allocator) void {
        if (self.owned) |b| alloc.free(b);
    }
};

fn isJsonWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn nextSignificantByte(buf: []const u8, start: usize) ?u8 {
    var i = start;
    while (i < buf.len) {
        const c = buf[i];
        if (isJsonWs(c)) {
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < buf.len) {
            if (buf[i + 1] == '/') {
                i += 2;
                while (i < buf.len and buf[i] != '\n') : (i += 1) {}
                continue;
            }
            if (buf[i + 1] == '*') {
                i += 2;
                while (i + 1 < buf.len and !(buf[i] == '*' and buf[i + 1] == '/')) : (i += 1) {}
                if (i + 1 < buf.len) i += 2 else return null;
                continue;
            }
        }
        return c;
    }
    return null;
}

/// Fast single-pass scan returning `true` only if comments or trailing commas exist.
pub fn needsSanitize(input: []const u8) bool {
    var i: usize = 0;
    var in_str = false;
    var escaped = false;

    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (in_str) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == '/' and i + 1 < input.len and (input[i + 1] == '/' or input[i + 1] == '*')) {
            return true;
        }
        if (c == ',') {
            if (nextSignificantByte(input, i + 1)) |nxt| {
                if (nxt == '}' or nxt == ']') return true;
            }
        }
    }
    return false;
}

/// Sanitizes JSONC into standard RFC-8259 JSON while keeping line numbers and columns intact.
/// If `input` is already standard JSON, returns `.{ .slice = input, .owned = null }` with zero allocation.
pub fn sanitize(alloc: std.mem.Allocator, input: []const u8) std.mem.Allocator.Error!Sanitized {
    if (!needsSanitize(input)) {
        return .{ .slice = input, .owned = null };
    }

    const buf = try alloc.alloc(u8, input.len);
    var i: usize = 0;
    var in_str = false;
    var escaped = false;

    // Pass 1: strip `//` and `/* ... */` comments (preserving `\n`).
    while (i < input.len) {
        const c = input[i];
        if (in_str) {
            buf[i] = c;
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if (c == '"') {
            in_str = true;
            buf[i] = c;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < input.len and input[i + 1] == '/') {
            buf[i] = ' ';
            buf[i + 1] = ' ';
            i += 2;
            while (i < input.len and input[i] != '\n') : (i += 1) {
                buf[i] = ' ';
            }
            continue;
        }
        if (c == '/' and i + 1 < input.len and input[i + 1] == '*') {
            buf[i] = ' ';
            buf[i + 1] = ' ';
            i += 2;
            while (i < input.len) {
                if (i + 1 < input.len and input[i] == '*' and input[i + 1] == '/') {
                    buf[i] = ' ';
                    buf[i + 1] = ' ';
                    i += 2;
                    break;
                }
                buf[i] = if (input[i] == '\n') '\n' else ' ';
                i += 1;
            }
            continue;
        }
        buf[i] = c;
        i += 1;
    }

    // Pass 2: strip trailing commas before `}` or `]`.
    i = 0;
    in_str = false;
    escaped = false;
    while (i < buf.len) : (i += 1) {
        const c = buf[i];
        if (in_str) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == ',') {
            var j = i + 1;
            while (j < buf.len and isJsonWs(buf[j])) : (j += 1) {}
            if (j < buf.len and (buf[j] == '}' or buf[j] == ']')) {
                buf[i] = ' ';
            }
        }
    }

    return .{ .slice = buf, .owned = buf };
}
