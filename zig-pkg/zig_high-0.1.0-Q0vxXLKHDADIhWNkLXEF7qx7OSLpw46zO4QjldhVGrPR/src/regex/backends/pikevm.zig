//! Pure-Zig linear-time non-backtracking PikeVM regex engine (`-Dregex=zig`).
//! Supports literals, `.`, `^`, `$`, `*`, `+`, `?`, `|`, character classes `[a-z0-9_]` / `[^...]`,
//! escapes (`\d`, `\D`, `\w`, `\W`, `\s`, `\S`, `\n`, `\r`, `\t`), and capture groups `(...)` / `(?:...)`.

const std = @import("std");

pub const CompileOptions = struct {
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    unicode: bool = true,
};

const MAX_GROUPS: usize = 16;

const CharClass = struct {
    negated: bool = false,
    bits: [4]u64 = .{ 0, 0, 0, 0 }, // 256-bit ASCII/byte bitmap

    fn setByte(self: *CharClass, b: u8) void {
        self.bits[b >> 6] |= (@as(u64, 1) << @intCast(b & 63));
    }

    fn setRange(self: *CharClass, lo: u8, hi: u8) void {
        var c: usize = lo;
        while (c <= hi) : (c += 1) {
            self.setByte(@intCast(c));
        }
    }

    fn matches(self: *const CharClass, b: u8, ignore_case: bool) bool {
        var hit = (self.bits[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) != 0;
        if (!hit and ignore_case) {
            const lo = std.ascii.toLower(b);
            const hi = std.ascii.toUpper(b);
            hit = ((self.bits[lo >> 6] & (@as(u64, 1) << @intCast(lo & 63))) != 0) or
                ((self.bits[hi >> 6] & (@as(u64, 1) << @intCast(hi & 63))) != 0);
        }
        return if (self.negated) !hit else hit;
    }
};

const Inst = union(enum) {
    char: u8,
    any_char,
    class: usize, // index into classes
    bol,
    eol,
    save: usize,
    jmp: usize,
    split: struct { a: usize, b: usize },
    match,
};

const Frag = struct {
    start: usize,
    exits: std.ArrayList(Patch),
};

const Patch = struct {
    inst: usize,
    branch: enum { jmp_target, split_a, split_b },
};

const Compiler = struct {
    alloc: std.mem.Allocator,
    pattern: []const u8,
    pos: usize = 0,
    next_group: usize = 1,
    insts: std.ArrayList(Inst) = .empty,
    classes: std.ArrayList(CharClass) = .empty,
    ignore_case: bool,

    fn deinit(self: *Compiler) void {
        self.insts.deinit(self.alloc);
        self.classes.deinit(self.alloc);
    }

    fn emit(self: *Compiler, inst: Inst) !usize {
        const idx = self.insts.items.len;
        try self.insts.append(self.alloc, inst);
        return idx;
    }

    fn patchList(self: *Compiler, list: []const Patch, target: usize) void {
        for (list) |p| {
            switch (p.branch) {
                .jmp_target => self.insts.items[p.inst].jmp = target,
                .split_a => self.insts.items[p.inst].split.a = target,
                .split_b => self.insts.items[p.inst].split.b = target,
            }
        }
    }

    fn parseAlt(self: *Compiler) anyerror!Frag {
        var left = try self.parseSeq();
        errdefer left.exits.deinit(self.alloc);

        while (self.pos < self.pattern.len and self.pattern[self.pos] == '|') {
            self.pos += 1;
            var right = try self.parseSeq();
            errdefer right.exits.deinit(self.alloc);

            const split_idx = try self.emit(.{ .split = .{ .a = left.start, .b = right.start } });
            _ = split_idx;

            var merged: std.ArrayList(Patch) = .empty;
            try merged.appendSlice(self.alloc, left.exits.items);
            try merged.appendSlice(self.alloc, right.exits.items);
            left.exits.deinit(self.alloc);
            right.exits.deinit(self.alloc);
            left = .{
                .start = self.insts.items.len - 1,
                .exits = merged,
            };
        }
        return left;
    }

    fn parseSeq(self: *Compiler) anyerror!Frag {
        var has_first = false;
        var first_start: usize = 0;
        var prev_exits: std.ArrayList(Patch) = .empty;
        errdefer prev_exits.deinit(self.alloc);

        while (self.pos < self.pattern.len) {
            const ch = self.pattern[self.pos];
            if (ch == '|' or ch == ')') break;
            const atom = try self.parseRepeat();
            if (!has_first) {
                has_first = true;
                first_start = atom.start;
                prev_exits = atom.exits;
            } else {
                self.patchList(prev_exits.items, atom.start);
                prev_exits.deinit(self.alloc);
                prev_exits = atom.exits;
            }
        }

        if (!has_first) {
            const j = try self.emit(.{ .jmp = 0 });
            try prev_exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
            return .{ .start = j, .exits = prev_exits };
        }
        return .{ .start = first_start, .exits = prev_exits };
    }

    fn parseRepeat(self: *Compiler) anyerror!Frag {
        var atom = try self.parseAtom();
        errdefer atom.exits.deinit(self.alloc);

        if (self.pos < self.pattern.len) {
            const q = self.pattern[self.pos];
            if (q == '*' or q == '+' or q == '?') {
                self.pos += 1;
                // Consume optional non-greedy '?'
                var lazy = false;
                if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') {
                    self.pos += 1;
                    lazy = true;
                }
                if (q == '?') {
                    const s = try self.emit(.{ .split = .{
                        .a = if (lazy) 0 else atom.start,
                        .b = if (lazy) atom.start else 0,
                    } });
                    try atom.exits.append(self.alloc, .{
                        .inst = s,
                        .branch = if (lazy) .split_a else .split_b,
                    });
                    return .{ .start = s, .exits = atom.exits };
                } else if (q == '*') {
                    const s = try self.emit(.{ .split = .{
                        .a = if (lazy) 0 else atom.start,
                        .b = if (lazy) atom.start else 0,
                    } });
                    self.patchList(atom.exits.items, s);
                    atom.exits.clearRetainingCapacity();
                    try atom.exits.append(self.alloc, .{
                        .inst = s,
                        .branch = if (lazy) .split_a else .split_b,
                    });
                    return .{ .start = s, .exits = atom.exits };
                } else {
                    const s = try self.emit(.{ .split = .{
                        .a = if (lazy) 0 else atom.start,
                        .b = if (lazy) atom.start else 0,
                    } });
                    self.patchList(atom.exits.items, s);
                    atom.exits.clearRetainingCapacity();
                    try atom.exits.append(self.alloc, .{
                        .inst = s,
                        .branch = if (lazy) .split_a else .split_b,
                    });
                    return .{ .start = atom.start, .exits = atom.exits };
                }
            }
        }
        return atom;
    }

    fn addClassEscape(cc: *CharClass, esc: u8) bool {
        switch (esc) {
            'd' => cc.setRange('0', '9'),
            'D' => {
                var i: usize = 0;
                while (i < 256) : (i += 1) {
                    if (i < '0' or i > '9') cc.setByte(@intCast(i));
                }
            },
            'w' => {
                cc.setRange('a', 'z');
                cc.setRange('A', 'Z');
                cc.setRange('0', '9');
                cc.setByte('_');
            },
            'W' => {
                var i: usize = 0;
                while (i < 256) : (i += 1) {
                    const b: u8 = @intCast(i);
                    if (!(std.ascii.isAlphanumeric(b) or b == '_')) cc.setByte(b);
                }
            },
            's' => {
                cc.setByte(' ');
                cc.setByte('\t');
                cc.setByte('\n');
                cc.setByte('\r');
                cc.setByte('\x0b');
                cc.setByte('\x0c');
            },
            'S' => {
                var i: usize = 0;
                while (i < 256) : (i += 1) {
                    const b: u8 = @intCast(i);
                    if (!std.ascii.isWhitespace(b)) cc.setByte(b);
                }
            },
            else => return false,
        }
        return true;
    }

    fn parseEscapeChar(esc: u8) u8 {
        return switch (esc) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => esc,
        };
    }

    fn parseAtom(self: *Compiler) anyerror!Frag {
        if (self.pos >= self.pattern.len) return error.InvalidRegex;
        const ch = self.pattern[self.pos];
        self.pos += 1;

        var exits: std.ArrayList(Patch) = .empty;
        errdefer exits.deinit(self.alloc);

        switch (ch) {
            '^' => {
                const idx = try self.emit(.bol);
                const j = try self.emit(.{ .jmp = 0 });
                _ = idx;
                try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                return .{ .start = self.insts.items.len - 2, .exits = exits };
            },
            '$' => {
                const idx = try self.emit(.eol);
                const j = try self.emit(.{ .jmp = 0 });
                _ = idx;
                try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                return .{ .start = self.insts.items.len - 2, .exits = exits };
            },
            '.' => {
                const idx = try self.emit(.any_char);
                const j = try self.emit(.{ .jmp = 0 });
                _ = idx;
                try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                return .{ .start = self.insts.items.len - 2, .exits = exits };
            },
            '(' => {
                var group_idx: ?usize = null;
                if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '?' and self.pattern[self.pos + 1] == ':') {
                    self.pos += 2;
                } else {
                    if (self.next_group < MAX_GROUPS) {
                        group_idx = self.next_group;
                        self.next_group += 1;
                    }
                }
                var inner = try self.parseAlt();
                if (self.pos >= self.pattern.len or self.pattern[self.pos] != ')') {
                    inner.exits.deinit(self.alloc);
                    return error.InvalidRegex;
                }
                self.pos += 1;

                if (group_idx) |g| {
                    const s_open = try self.emit(.{ .save = g * 2 });
                    const j_open = try self.emit(.{ .jmp = inner.start });
                    _ = j_open;
                    const s_close = try self.emit(.{ .save = g * 2 + 1 });
                    const j_close = try self.emit(.{ .jmp = 0 });
                    self.patchList(inner.exits.items, s_close);
                    inner.exits.deinit(self.alloc);
                    try exits.append(self.alloc, .{ .inst = j_close, .branch = .jmp_target });
                    return .{ .start = s_open, .exits = exits };
                }
                exits.deinit(self.alloc);
                return inner;
            },
            '[' => {
                var cc: CharClass = .{};
                if (self.pos < self.pattern.len and self.pattern[self.pos] == '^') {
                    cc.negated = true;
                    self.pos += 1;
                }
                var first = true;
                while (self.pos < self.pattern.len and (first or self.pattern[self.pos] != ']')) {
                    first = false;
                    var c1 = self.pattern[self.pos];
                    self.pos += 1;
                    if (c1 == '\\' and self.pos < self.pattern.len) {
                        const esc = self.pattern[self.pos];
                        self.pos += 1;
                        if (addClassEscape(&cc, esc)) continue;
                        c1 = parseEscapeChar(esc);
                    }
                    if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '-' and self.pattern[self.pos + 1] != ']') {
                        self.pos += 1;
                        var c2 = self.pattern[self.pos];
                        self.pos += 1;
                        if (c2 == '\\' and self.pos < self.pattern.len) {
                            c2 = parseEscapeChar(self.pattern[self.pos]);
                            self.pos += 1;
                        }
                        if (c1 <= c2) cc.setRange(c1, c2);
                    } else {
                        cc.setByte(c1);
                    }
                }
                if (self.pos >= self.pattern.len or self.pattern[self.pos] != ']') {
                    return error.InvalidRegex;
                }
                self.pos += 1;
                const cc_idx = self.classes.items.len;
                try self.classes.append(self.alloc, cc);
                const idx = try self.emit(.{ .class = cc_idx });
                const j = try self.emit(.{ .jmp = 0 });
                _ = idx;
                try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                return .{ .start = self.insts.items.len - 2, .exits = exits };
            },
            '\\' => {
                if (self.pos >= self.pattern.len) return error.InvalidRegex;
                const esc = self.pattern[self.pos];
                self.pos += 1;
                var cc: CharClass = .{};
                if (addClassEscape(&cc, esc)) {
                    const cc_idx = self.classes.items.len;
                    try self.classes.append(self.alloc, cc);
                    const idx = try self.emit(.{ .class = cc_idx });
                    const j = try self.emit(.{ .jmp = 0 });
                    _ = idx;
                    try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                    return .{ .start = self.insts.items.len - 2, .exits = exits };
                }
                const lit = parseEscapeChar(esc);
                const idx = try self.emit(.{ .char = lit });
                const j = try self.emit(.{ .jmp = 0 });
                _ = idx;
                try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                return .{ .start = self.insts.items.len - 2, .exits = exits };
            },
            '*', '+', '?', ')' => return error.InvalidRegex,
            else => {
                const idx = try self.emit(.{ .char = ch });
                const j = try self.emit(.{ .jmp = 0 });
                _ = idx;
                try exits.append(self.alloc, .{ .inst = j, .branch = .jmp_target });
                return .{ .start = self.insts.items.len - 2, .exits = exits };
            },
        }
    }
};

pub const CompiledRegex = struct {
    insts: []Inst,
    classes: []CharClass,
    group_count: usize,
    opts: CompileOptions,

    pub fn compile(alloc: std.mem.Allocator, pattern: []const u8, opts: CompileOptions) !CompiledRegex {
        var c: Compiler = .{
            .alloc = alloc,
            .pattern = pattern,
            .ignore_case = opts.ignore_case,
        };
        errdefer c.deinit();

        // Wrap pattern in implicit `.*?` unanchored search? No, keep exact program and run unanchored loop or wrap in group 0!
        const s0 = try c.emit(.{ .save = 0 });
        _ = s0;
        const j0 = try c.emit(.{ .jmp = 0 });
        var body = try c.parseAlt();
        if (c.pos != pattern.len) {
            body.exits.deinit(alloc);
            return error.InvalidRegex;
        }
        c.insts.items[j0].jmp = body.start;
        const s1 = try c.emit(.{ .save = 1 });
        c.patchList(body.exits.items, s1);
        body.exits.deinit(alloc);
        _ = try c.emit(.match);

        return .{
            .insts = try c.insts.toOwnedSlice(alloc),
            .classes = try c.classes.toOwnedSlice(alloc),
            .group_count = c.next_group,
            .opts = opts,
        };
    }

    pub fn deinit(self: *CompiledRegex, alloc: std.mem.Allocator) void {
        alloc.free(self.insts);
        alloc.free(self.classes);
        self.* = undefined;
    }

    const Thread = struct {
        pc: usize,
        saved: [MAX_GROUPS * 2]usize,
    };

    const UNSET: usize = ~@as(usize, 0);

    fn addThread(
        self: *const CompiledRegex,
        alloc: std.mem.Allocator,
        list: *std.ArrayList(Thread),
        visited: []usize,
        gen: usize,
        pc: usize,
        saved: [MAX_GROUPS * 2]usize,
        input: []const u8,
        pos: usize,
    ) !void {
        if (visited[pc] == gen) return;
        visited[pc] = gen;

        switch (self.insts[pc]) {
            .jmp => |target| try self.addThread(alloc, list, visited, gen, target, saved, input, pos),
            .split => |sp| {
                try self.addThread(alloc, list, visited, gen, sp.a, saved, input, pos);
                try self.addThread(alloc, list, visited, gen, sp.b, saved, input, pos);
            },
            .save => |slot| {
                var next_saved = saved;
                next_saved[slot] = pos;
                try self.addThread(alloc, list, visited, gen, pc + 1, next_saved, input, pos);
            },
            .bol => {
                const at_bol = (pos == 0) or (self.opts.multiline and pos > 0 and input[pos - 1] == '\n');
                if (at_bol) {
                    try self.addThread(alloc, list, visited, gen, pc + 1, saved, input, pos);
                }
            },
            .eol => {
                const at_eol = (pos == input.len) or (self.opts.multiline and pos < input.len and input[pos] == '\n');
                if (at_eol) {
                    try self.addThread(alloc, list, visited, gen, pc + 1, saved, input, pos);
                }
            },
            else => {
                try list.append(alloc, .{ .pc = pc, .saved = saved });
            },
        }
    }

    fn runAt(
        self: *const CompiledRegex,
        alloc: std.mem.Allocator,
        input: []const u8,
        start_pos: usize,
    ) !?[MAX_GROUPS * 2]usize {
        const visited = try alloc.alloc(usize, self.insts.len);
        defer alloc.free(visited);
        @memset(visited, 0);

        var cur: std.ArrayList(Thread) = .empty;
        defer cur.deinit(alloc);
        var next: std.ArrayList(Thread) = .empty;
        defer next.deinit(alloc);

        var gen: usize = 1;
        const init_saved: [MAX_GROUPS * 2]usize = @splat(UNSET);
        try self.addThread(alloc, &cur, visited, gen, 0, init_saved, input, start_pos);

        var best: ?[MAX_GROUPS * 2]usize = null;
        var pos = start_pos;
        while (pos <= input.len) : (pos += 1) {
            if (cur.items.len == 0) break;
            gen += 1;
            for (cur.items) |t| {
                switch (self.insts[t.pc]) {
                    .match => {
                        best = t.saved;
                        break; // Leftmost-first priority
                    },
                    .char => |c| {
                        if (pos < input.len) {
                            const b = input[pos];
                            const eq = if (self.opts.ignore_case)
                                std.ascii.toLower(b) == std.ascii.toLower(c)
                            else
                                b == c;
                            if (eq) {
                                try self.addThread(alloc, &next, visited, gen, t.pc + 1, t.saved, input, pos + 1);
                            }
                        }
                    },
                    .any_char => {
                        if (pos < input.len and (self.opts.dot_all or input[pos] != '\n')) {
                            try self.addThread(alloc, &next, visited, gen, t.pc + 1, t.saved, input, pos + 1);
                        }
                    },
                    .class => |cc_idx| {
                        if (pos < input.len and self.classes[cc_idx].matches(input[pos], self.opts.ignore_case)) {
                            try self.addThread(alloc, &next, visited, gen, t.pc + 1, t.saved, input, pos + 1);
                        }
                    },
                    else => {},
                }
            }
            cur.clearRetainingCapacity();
            const tmp = cur;
            cur = next;
            next = tmp;
            if (pos == input.len) break;
        }
        return best;
    }

    pub fn isMatch(self: *const CompiledRegex, input: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var start: usize = 0;
        while (start <= input.len) : (start += 1) {
            if (self.runAt(alloc, input, start) catch return false) |_| return true;
        }
        return false;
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
        var pos = start_offset;
        while (pos <= input.len) : (pos += 1) {
            if (try self.runAt(alloc, input, pos)) |saved| {
                const groups = try alloc.alloc(?[]const u8, self.group_count);
                for (0..self.group_count) |i| {
                    const s = saved[i * 2];
                    const e = saved[i * 2 + 1];
                    if (s == UNSET or e == UNSET or s > e or e > input.len) {
                        groups[i] = null;
                    } else {
                        groups[i] = input[s..e];
                    }
                }
                return .{
                    .start = saved[0],
                    .end = saved[1],
                    .groups = groups,
                };
            }
        }
        return null;
    }

    pub fn namedGroupIndex(self: *const CompiledRegex, alloc: std.mem.Allocator, name: []const u8) ?usize {
        _ = self;
        _ = alloc;
        _ = name;
        return null;
    }

    pub fn replace(
        self: *const CompiledRegex,
        alloc: std.mem.Allocator,
        input: []const u8,
        replacement: []const u8,
        global: bool,
    ) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        var pos: usize = 0;
        var replaced_any = false;
        while (pos <= input.len) {
            if (replaced_any and !global) break;
            if (try self.findAt(alloc, input, pos)) |m| {
                defer alloc.free(m.groups);
                try out.appendSlice(alloc, input[pos..m.start]);
                try appendExpandedReplacement(alloc, &out, replacement, m.groups);
                replaced_any = true;
                if (m.end == pos) {
                    if (pos < input.len) try out.append(alloc, input[pos]);
                    pos += 1;
                } else {
                    pos = m.end;
                }
            } else {
                break;
            }
        }
        if (pos <= input.len) {
            try out.appendSlice(alloc, input[pos..]);
        }
        return out.toOwnedSlice(alloc);
    }

    fn appendExpandedReplacement(
        alloc: std.mem.Allocator,
        out: *std.ArrayList(u8),
        replacement: []const u8,
        groups: []const ?[]const u8,
    ) !void {
        var i: usize = 0;
        while (i < replacement.len) {
            if (replacement[i] == '$' and i + 1 < replacement.len) {
                const next_ch = replacement[i + 1];
                if (next_ch == '$') {
                    try out.append(alloc, '$');
                    i += 2;
                    continue;
                }
                if (std.ascii.isDigit(next_ch)) {
                    const idx: usize = next_ch - '0';
                    if (idx < groups.len) {
                        if (groups[idx]) |g| try out.appendSlice(alloc, g);
                    }
                    i += 2;
                    continue;
                }
            }
            try out.append(alloc, replacement[i]);
            i += 1;
        }
    }
};
