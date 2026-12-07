//! Zero-allocation text scanning helpers, span-aware line iterators, and ASCII search primitives.
//! Complements `zhigh.String` and `zhigh.fs.lines` for editors, parsers, and search tools.

const std = @import("std");

/// One line slice together with its 1-based line number and byte offsets into the source buffer.
pub const LineSpan = struct {
    line_num: u32,
    start: usize,
    /// End byte offset excluding any trailing `\r` or `\n`.
    end: usize,
    /// End byte offset at the `\n` (or `source.len`), including any `\r`.
    raw_end: usize,
    /// Raw slice `source[start..raw_end]`.
    raw: []const u8,
    /// Line slice with optional trailing `\r` trimmed (`source[start..end]`).
    text: []const u8,
};

/// Lazily iterates lines of `bytes` while yielding 1-based line numbers and byte offsets.
pub const LineSpanIterator = struct {
    bytes: []const u8,
    pos: usize = 0,
    limit_end: ?usize = null,
    line_num: u32 = 1,
    done: bool = false,

    pub fn next(self: *LineSpanIterator) ?LineSpan {
        if (self.done) return null;
        if (self.limit_end == null and self.pos >= self.bytes.len) {
            self.done = true;
            return null;
        }
        if (self.pos > self.bytes.len) {
            self.done = true;
            return null;
        }

        const nl = std.mem.indexOfScalarPos(u8, self.bytes, self.pos, '\n') orelse self.bytes.len;
        const end = if (nl > self.pos and self.bytes[nl - 1] == '\r') nl - 1 else nl;
        const span: LineSpan = .{
            .line_num = self.line_num,
            .start = self.pos,
            .end = end,
            .raw_end = nl,
            .raw = self.bytes[self.pos..nl],
            .text = self.bytes[self.pos..end],
        };

        if (nl >= self.bytes.len) {
            self.done = true;
        } else if (self.limit_end) |lim| {
            if (nl >= lim) {
                self.done = true;
            } else {
                self.pos = nl + 1;
                self.line_num += 1;
            }
        } else if (nl + 1 >= self.bytes.len) {
            self.done = true;
        } else {
            self.pos = nl + 1;
            self.line_num += 1;
        }
        return span;
    }
};

/// Byte offset result for 1-based `(line, column)` resolution.
pub const LineColPosition = struct {
    start: usize,
    line_end: usize,
};

/// Iterates every line in `bytes`, yielding 1-based line numbers and byte spans.
pub fn lineSpans(bytes: []const u8) LineSpanIterator {
    return .{ .bytes = bytes };
}

/// Iterates every line overlapping the byte range `[range_start, range_end]`.
/// Yields at least the line containing `range_start` when `bytes` is non-empty (or a single empty line if `bytes` is empty).
pub fn lineSpansInRange(bytes: []const u8, range_start: usize, range_end: usize) LineSpanIterator {
    const start_pos = lineStartAt(bytes, range_start);
    var line_num: u32 = 1;
    for (bytes[0..start_pos]) |ch| {
        if (ch == '\n') line_num += 1;
    }
    const clamped_end = @max(start_pos, @min(range_end, bytes.len));
    return .{
        .bytes = bytes,
        .pos = start_pos,
        .limit_end = clamped_end,
        .line_num = line_num,
    };
}

/// Returns the byte offset of the start of the line containing `pos_raw`.
pub fn lineStartAt(bytes: []const u8, pos_raw: usize) usize {
    var i = @min(pos_raw, bytes.len);
    while (i > 0 and bytes[i - 1] != '\n') : (i -= 1) {}
    return i;
}

/// Returns the byte offset of the `\n` ending the line at `pos_raw`, or `bytes.len`.
pub fn lineEndAt(bytes: []const u8, pos_raw: usize) usize {
    const pos = @min(pos_raw, bytes.len);
    return std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse bytes.len;
}

/// Resolves 1-based `(line_1based, col_1based)` (counting UTF-8 codepoints within the line)
/// into clamped byte offsets `{ start, line_end }`.
pub fn lineColOffset(bytes: []const u8, line_1based: usize, col_1based: usize) LineColPosition {
    const target_line = @max(@as(usize, 1), line_1based);
    const target_col = @max(@as(usize, 1), col_1based);
    var cur_line: usize = 1;
    var pos: usize = 0;
    while (pos < bytes.len and cur_line < target_line) : (pos += 1) {
        if (bytes[pos] == '\n') cur_line += 1;
    }
    const line_end = lineEndAt(bytes, pos);
    var col_pos = pos;
    var col_idx: usize = 1;
    while (col_pos < line_end and col_idx < target_col) : (col_idx += 1) {
        col_pos += 1;
        while (col_pos < line_end and (bytes[col_pos] & 0b1100_0000) == 0b1000_0000) : (col_pos += 1) {}
    }
    return .{
        .start = col_pos,
        .line_end = @max(col_pos, line_end),
    };
}

/// Advances `start` past any bytes contained in `chars`.
pub fn skipBytes(bytes: []const u8, start: usize, chars: []const u8) usize {
    var i = @min(start, bytes.len);
    while (i < bytes.len and std.mem.indexOfScalar(u8, chars, bytes[i]) != null) : (i += 1) {}
    return i;
}

/// Advances `start` while `pred(bytes[i])` is true.
pub fn skipWhile(bytes: []const u8, start: usize, pred: *const fn (u8) bool) usize {
    var i = @min(start, bytes.len);
    while (i < bytes.len and pred(bytes[i])) : (i += 1) {}
    return i;
}

/// Returns the contiguous slice starting at `start` whose bytes satisfy `pred`.
pub fn takeWhile(bytes: []const u8, start: usize, pred: *const fn (u8) bool) []const u8 {
    const s = @min(start, bytes.len);
    return bytes[s..skipWhile(bytes, s, pred)];
}

/// Extracts the maximal contiguous slice matching `pred` at `cursor_raw` (or immediately before it).
pub fn sliceAround(bytes: []const u8, cursor_raw: usize, pred: *const fn (u8) bool) ?[]const u8 {
    if (bytes.len == 0) return null;
    var pos = @min(cursor_raw, bytes.len);
    if (pos == bytes.len or !pred(bytes[pos])) {
        if (pos > 0 and pred(bytes[pos - 1])) {
            pos -= 1;
        } else {
            return null;
        }
    }
    var start = pos;
    while (start > 0 and pred(bytes[start - 1])) : (start -= 1) {}
    const end = skipWhile(bytes, pos + 1, pred);
    if (end <= start) return null;
    return bytes[start..end];
}

/// Trims an incomplete trailing multi-byte UTF-8 sequence from `bytes` without cloning.
pub fn trimIncompleteUtf8Tail(bytes: []const u8) []const u8 {
    if (bytes.len == 0) return bytes;

    // Walk back across any continuation bytes (10xxxxxx) at the boundary (max 3).
    var lead = bytes.len - 1;
    var steps: usize = 0;
    while (lead > 0 and steps < 3 and (bytes[lead] & 0b1100_0000) == 0b1000_0000) : (steps += 1) {
        lead -= 1;
    }
    if ((bytes[lead] & 0b1100_0000) == 0b1000_0000) {
        return bytes[0..lead];
    }
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[lead]) catch return bytes[0..lead];
    if (lead + seq_len > bytes.len) {
        return bytes[0..lead];
    }
    return bytes;
}

/// Returns a prefix of `bytes` of length `<= max_len` guaranteed not to end mid-UTF-8 codepoint.
pub fn truncateValidUtf8(bytes: []const u8, max_len: usize) []const u8 {
    if (bytes.len <= max_len) return bytes;
    return trimIncompleteUtf8Tail(bytes[0..max_len]);
}

/// Fast ASCII case-insensitive search and matching utilities.
pub const ascii = struct {
    /// Iterator yielding byte start offsets of non-overlapping ASCII case-insensitive matches.
    pub const MatchIgnoreCaseIterator = struct {
        haystack: []const u8,
        needle: []const u8,
        pos: usize = 0,

        pub fn next(self: *MatchIgnoreCaseIterator) ?usize {
            const hit = indexOfIgnoreCasePos(self.haystack, self.pos, self.needle) orelse return null;
            self.pos = hit + self.needle.len;
            return hit;
        }
    };

    /// Finds the first ASCII case-insensitive occurrence of `needle` at or after `start_pos`.
    pub fn indexOfIgnoreCasePos(haystack: []const u8, start_pos: usize, needle: []const u8) ?usize {
        if (needle.len == 0 or needle.len > haystack.len or start_pos > haystack.len - needle.len) return null;
        var i = start_pos;
        const limit = haystack.len - needle.len;
        while (i <= limit) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
        }
        return null;
    }

    /// Finds the first ASCII case-insensitive occurrence of `needle` in `haystack`.
    pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
        return indexOfIgnoreCasePos(haystack, 0, needle);
    }

    /// Finds the last ASCII case-insensitive occurrence of `needle` in `haystack`.
    pub fn lastIndexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
        if (needle.len == 0 or needle.len > haystack.len) return null;
        var i: usize = haystack.len - needle.len + 1;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
        }
        return null;
    }

    /// Returns true if `haystack` contains `needle` (ASCII case-insensitive; empty needle returns true).
    pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        return indexOfIgnoreCasePos(haystack, 0, needle) != null;
    }

    /// Counts non-overlapping ASCII case-insensitive occurrences of `needle` in `haystack`.
    pub fn countIgnoreCase(haystack: []const u8, needle: []const u8) usize {
        var it = matchIndicesIgnoreCase(haystack, needle);
        var count: usize = 0;
        while (it.next() != null) count += 1;
        return count;
    }

    /// Iterates start byte indices of all non-overlapping ASCII case-insensitive matches.
    pub fn matchIndicesIgnoreCase(haystack: []const u8, needle: []const u8) MatchIgnoreCaseIterator {
        return .{ .haystack = haystack, .needle = needle };
    }

    /// Returns true if every byte of `needle` appears in order inside `haystack` (ASCII case-insensitive).
    pub fn fuzzyMatchIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        var ni: usize = 0;
        for (haystack) |hc| {
            if (std.ascii.toLower(hc) == std.ascii.toLower(needle[ni])) {
                ni += 1;
                if (ni >= needle.len) return true;
            }
        }
        return false;
    }
};

fn testIsIdent(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
}

test "scan.lineSpans, lineSpansInRange, lineColOffset, scanners, and truncateValidUtf8" {
    const src = "alpha\r\nbeta gamma\n  # heading\n";
    var it = lineSpans(src);
    const l1 = it.next().?;
    try std.testing.expectEqual(@as(u32, 1), l1.line_num);
    try std.testing.expectEqualStrings("alpha", l1.text);
    try std.testing.expectEqual(@as(usize, 0), l1.start);
    try std.testing.expectEqual(@as(usize, 5), l1.end);
    try std.testing.expectEqual(@as(usize, 6), l1.raw_end);

    const l2 = it.next().?;
    try std.testing.expectEqual(@as(u32, 2), l2.line_num);
    try std.testing.expectEqualStrings("beta gamma", l2.text);

    const l3 = it.next().?;
    try std.testing.expectEqual(@as(u32, 3), l3.line_num);
    try std.testing.expectEqualStrings("  # heading", l3.text);
    try std.testing.expect(it.next() == null);

    var range_it = lineSpansInRange(src, l2.start + 1, l3.start + 2);
    const r1 = range_it.next().?;
    const r2 = range_it.next().?;
    try std.testing.expectEqual(@as(u32, 2), r1.line_num);
    try std.testing.expectEqual(@as(u32, 3), r2.line_num);
    try std.testing.expect(range_it.next() == null);

    const lc = lineColOffset(src, 2, 6);
    try std.testing.expectEqualStrings("gamma", src[lc.start..lc.line_end]);

    try std.testing.expectEqual(@as(usize, 2), skipBytes(l3.text, 0, " \t"));
    try std.testing.expectEqualStrings("beta", takeWhile(src, 7, testIsIdent));
    try std.testing.expectEqualStrings("gamma", sliceAround(src, 14, testIsIdent).?);

    const utf8_sample = "ab😀cd"; // '😀' is 4 bytes at indices 2..6
    try std.testing.expectEqualStrings("ab", truncateValidUtf8(utf8_sample, 4));
    try std.testing.expectEqualStrings("ab😀", truncateValidUtf8(utf8_sample, 6));
    try std.testing.expectEqualStrings("ab😀", truncateValidUtf8("ab😀", 6));
}

test "scan.ascii case-insensitive forward/backward search and fuzzy match" {
    const text = "foo Bar BAZ bar";
    try std.testing.expectEqual(@as(?usize, 4), ascii.indexOfIgnoreCase(text, "bar"));
    try std.testing.expectEqual(@as(?usize, 12), ascii.lastIndexOfIgnoreCase(text, "BAR"));
    try std.testing.expect(ascii.containsIgnoreCase(text, "baz"));
    try std.testing.expectEqual(@as(usize, 2), ascii.countIgnoreCase(text, "bar"));
    try std.testing.expect(ascii.fuzzyMatchIgnoreCase("EditorPane.zig", "epz"));
    try std.testing.expect(!ascii.fuzzyMatchIgnoreCase("EditorPane.zig", "zzz"));
}
