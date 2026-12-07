//! Zero-Allocation Lexical Syntax Tokenizer & Palette (`src/graphics/syntax.zig`).
//! Shared between the native AppKit `NSTextStorage` highlighter and the abstract `Painter` fallback
//! while maintaining the `graphics -> platform -> ui` dependency DAG.

const std = @import("std");
const ux = @import("ux.zig");

pub const SyntaxLanguage = enum(u8) {
    plain = 0,
    zig = 1,
    c_cpp = 2,
    rust = 3,
    python = 4,
    js_ts = 5,
    go = 6,
    json = 7,
    markdown = 8,
    shell = 9,
    toml_yaml = 10,
    diff = 11,
    markdown_rich = 12,
    ansi_spans = 13,

    pub fn fromPath(path: []const u8) SyntaxLanguage {
        const lower_eq = std.ascii.eqlIgnoreCase;
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse {
            const base = std.fs.path.basename(path);
            if (lower_eq(base, "Makefile") or lower_eq(base, "Containerfile")) return .shell;
            return .plain;
        };
        const ext = path[dot..];
        if (lower_eq(ext, ".zig") or lower_eq(ext, ".zon")) return .zig;
        if (lower_eq(ext, ".c") or lower_eq(ext, ".h") or lower_eq(ext, ".cpp") or
            lower_eq(ext, ".hpp") or lower_eq(ext, ".cc") or lower_eq(ext, ".cxx") or
            lower_eq(ext, ".m") or lower_eq(ext, ".mm") or lower_eq(ext, ".S") or
            lower_eq(ext, ".s") or lower_eq(ext, ".ld")) return .c_cpp;
        if (lower_eq(ext, ".rs")) return .rust;
        if (lower_eq(ext, ".py") or lower_eq(ext, ".pyi")) return .python;
        if (lower_eq(ext, ".js") or lower_eq(ext, ".jsx") or lower_eq(ext, ".ts") or
            lower_eq(ext, ".tsx") or lower_eq(ext, ".mjs") or lower_eq(ext, ".cjs")) return .js_ts;
        if (lower_eq(ext, ".go")) return .go;
        if (lower_eq(ext, ".json") or lower_eq(ext, ".jsonl") or lower_eq(ext, ".jsonc")) return .json;
        if (lower_eq(ext, ".md") or lower_eq(ext, ".markdown")) return .markdown;
        if (lower_eq(ext, ".sh") or lower_eq(ext, ".zsh") or lower_eq(ext, ".bash")) return .shell;
        if (lower_eq(ext, ".toml") or lower_eq(ext, ".yaml") or lower_eq(ext, ".yml") or
            lower_eq(ext, ".ini") or lower_eq(ext, ".cfg")) return .toml_yaml;
        return .plain;
    }

    pub fn label(self: SyntaxLanguage) []const u8 {
        return switch (self) {
            .plain => "Plain Text",
            .zig => "Zig",
            .c_cpp => "C/C++",
            .rust => "Rust",
            .python => "Python",
            .js_ts => "TS/JS",
            .go => "Go",
            .json => "JSON",
            .markdown => "Markdown",
            .shell => "Shell",
            .toml_yaml => "TOML/YAML",
            .diff => "Diff",
            .markdown_rich => "Markdown",
            .ansi_spans => "Terminal",
        };
    }
};

pub const AnsiStyleSpan = extern struct {
    start: u32 = 0,
    end: u32 = 0,
    fg: u32 = 0,
    bg: u32 = 0,
    flags: u8 = 0,
    _pad: [3]u8 = @splat(0),

    pub const FlagBold: u8 = 0x01;
};

pub fn adaptAnsiFgForTheme(fg: u32, has_custom_bg: bool, is_dark: bool) u32 {
    if (has_custom_bg or (fg >> 24) == 0) return fg;
    const a: u32 = (fg >> 24) & 0xFF;
    const r: u32 = (fg >> 16) & 0xFF;
    const g: u32 = (fg >> 8) & 0xFF;
    const b: u32 = fg & 0xFF;
    const lum: u32 = (r * 299 + g * 587 + b * 114) / 1000;
    if (is_dark) {
        if (lum < 48) {
            const nr: u32 = @min(@as(u32, 255), r + 72);
            const ng: u32 = @min(@as(u32, 255), g + 78);
            const nb: u32 = @min(@as(u32, 255), b + 88);
            return (a << 24) | (nr << 16) | (ng << 8) | nb;
        }
        return fg;
    } else {
        if (lum > 145) {
            const max_c = @max(r, @max(g, b));
            const min_c = @min(r, @min(g, b));
            if (max_c - min_c < 28) {
                return (a << 24) | 0x001E293B;
            }
            const nr: u32 = @min(@as(u32, 255), (r * 135) / @max(lum, 1));
            const ng: u32 = @min(@as(u32, 255), (g * 135) / @max(lum, 1));
            const nb: u32 = @min(@as(u32, 255), (b * 135) / @max(lum, 1));
            return (a << 24) | (nr << 16) | (ng << 8) | nb;
        }
        return fg;
    }
}

pub const TokenKind = enum(u8) {
    normal = 0,
    keyword = 1,
    type_or_builtin = 2,
    func_call = 3,
    string = 4,
    number = 5,
    comment = 6,
    heading = 7,
};

pub const TokenSpan = struct {
    start: u32,
    end: u32,
    kind: TokenKind,
};

pub const SyntaxPalette = struct {
    normal: u32 = 0xFFD4D4D4,
    keyword: u32,
    type_or_builtin: u32,
    func_call: u32,
    string: u32,
    number: u32,
    comment: u32,
    heading: u32,
    directive: u32 = 0xFFC586C0,
    json_key: u32 = 0xFF9CDCFE,

    pub fn forTheme(is_dark: bool) SyntaxPalette {
        return if (is_dark)
            .{
                .normal = 0xFFD4D4D4,
                .keyword = 0xFF569CD6,
                .type_or_builtin = 0xFF4EC9B0,
                .func_call = 0xFFDCDCAA,
                .string = 0xFFCE9178,
                .number = 0xFFB5CEA8,
                .comment = 0xFF6A9955,
                .heading = 0xFF818CF8,
                .directive = 0xFFC586C0,
                .json_key = 0xFF9CDCFE,
            }
        else
            .{
                .normal = 0xFF1E1E1E,
                .keyword = 0xFF0000FF,
                .type_or_builtin = 0xFF267F99,
                .func_call = 0xFF795E26,
                .string = 0xFFA31515,
                .number = 0xFF098658,
                .comment = 0xFF008000,
                .heading = 0xFF0451A5,
                .directive = 0xFFAF00DB,
                .json_key = 0xFF0451A5,
            };
    }

    pub fn forPreset(preset: ux.ThemePreset) SyntaxPalette {
        return switch (preset) {
            .default_dark => forTheme(true),
            .default_light => forTheme(false),
            .macos_dark => .{
                .normal = 0xFFF5F5F7,
                .keyword = 0xFFFF7AB2,
                .type_or_builtin = 0xFF6BDFFF,
                .func_call = 0xFF67B7A4,
                .string = 0xFFFF8170,
                .number = 0xFFD9C97C,
                .comment = 0xFF7F8C98,
                .heading = 0xFF4EB0CC,
                .directive = 0xFFFF7AB2,
                .json_key = 0xFF6BDFFF,
            },
            .macos_light => .{
                .normal = 0xFF1D1D1F,
                .keyword = 0xFF9B2393,
                .type_or_builtin = 0xFF1C464A,
                .func_call = 0xFF326D74,
                .string = 0xFFC41A16,
                .number = 0xFF1C00CF,
                .comment = 0xFF5D6C79,
                .heading = 0xFF0B4F79,
                .directive = 0xFF9B2393,
                .json_key = 0xFF0B4F79,
            },
            .catppuccin_mocha => .{
                .normal = 0xFFCDD6F4,
                .keyword = 0xFFCBA6F7,
                .type_or_builtin = 0xFFF9E2AF,
                .func_call = 0xFF89B4FA,
                .string = 0xFFA6E3A1,
                .number = 0xFFFAB387,
                .comment = 0xFF6C7086,
                .heading = 0xFF89B4FA,
                .directive = 0xFFF38BA8,
                .json_key = 0xFF94E2D5,
            },
            .catppuccin_latte => .{
                .normal = 0xFF4C4F69,
                .keyword = 0xFF8839EF,
                .type_or_builtin = 0xFFDF8E1D,
                .func_call = 0xFF1E66F5,
                .string = 0xFF40A02B,
                .number = 0xFFFE640B,
                .comment = 0xFF9CA0B0,
                .heading = 0xFF1E66F5,
                .directive = 0xFFD20F39,
                .json_key = 0xFF179299,
            },
            .tokyo_night => .{
                .normal = 0xFFC0CAF5,
                .keyword = 0xFFBB9AF7,
                .type_or_builtin = 0xFF2AC3DE,
                .func_call = 0xFF7AA2F7,
                .string = 0xFF9ECE6A,
                .number = 0xFFFF9E64,
                .comment = 0xFF565F89,
                .heading = 0xFF7AA2F7,
                .directive = 0xFF7DCFFF,
                .json_key = 0xFF73DACA,
            },
            .dracula => .{
                .normal = 0xFFF8F8F2,
                .keyword = 0xFFFF79C6,
                .type_or_builtin = 0xFF8BE9FD,
                .func_call = 0xFF50FA7B,
                .string = 0xFFF1FA8C,
                .number = 0xFFBD93F9,
                .comment = 0xFF6272A4,
                .heading = 0xFFBD93F9,
                .directive = 0xFFFFB86C,
                .json_key = 0xFF8BE9FD,
            },
            .nord => .{
                .normal = 0xFFD8DEE9,
                .keyword = 0xFF81A1C1,
                .type_or_builtin = 0xFF8FBCBB,
                .func_call = 0xFF88C0D0,
                .string = 0xFFA3BE8C,
                .number = 0xFFB48EAD,
                .comment = 0xFF616E88,
                .heading = 0xFF88C0D0,
                .directive = 0xFFD08770,
                .json_key = 0xFF8FBCBB,
            },
            .gruvbox_dark => .{
                .normal = 0xFFEBDBB2,
                .keyword = 0xFFFB4934,
                .type_or_builtin = 0xFFFABD2F,
                .func_call = 0xFFB8BB26,
                .string = 0xFFB8BB26,
                .number = 0xFFD3869B,
                .comment = 0xFF928374,
                .heading = 0xFF83A598,
                .directive = 0xFFFE8019,
                .json_key = 0xFF8EC07C,
            },
            .one_dark => .{
                .normal = 0xFFABB2BF,
                .keyword = 0xFFC678DD,
                .type_or_builtin = 0xFFE5C07B,
                .func_call = 0xFF61AFEF,
                .string = 0xFF98C379,
                .number = 0xFFD19A66,
                .comment = 0xFF5C6370,
                .heading = 0xFF61AFEF,
                .directive = 0xFFE06C75,
                .json_key = 0xFFE06C75,
            },
            .rose_pine => .{
                .normal = 0xFFE0DEF4,
                .keyword = 0xFF31748F,
                .type_or_builtin = 0xFF9CCFD8,
                .func_call = 0xFFEBBCBA,
                .string = 0xFFF6C177,
                .number = 0xFFC4A7E7,
                .comment = 0xFF6E6A86,
                .heading = 0xFFC4A7E7,
                .directive = 0xFFEB6F92,
                .json_key = 0xFF9CCFD8,
            },
            .solarized_dark => .{
                .normal = 0xFF93A1A1,
                .keyword = 0xFF859900,
                .type_or_builtin = 0xFFB58900,
                .func_call = 0xFF268BD2,
                .string = 0xFF2AA198,
                .number = 0xFFD33682,
                .comment = 0xFF586E75,
                .heading = 0xFF268BD2,
                .directive = 0xFFCB4B16,
                .json_key = 0xFF268BD2,
            },
            .solarized_light => .{
                .normal = 0xFF586E75,
                .keyword = 0xFF859900,
                .type_or_builtin = 0xFFB58900,
                .func_call = 0xFF268BD2,
                .string = 0xFF2AA198,
                .number = 0xFFD33682,
                .comment = 0xFF93A1A1,
                .heading = 0xFF268BD2,
                .directive = 0xFFCB4B16,
                .json_key = 0xFF268BD2,
            },
        };
    }

    pub fn colorFor(self: SyntaxPalette, kind: TokenKind, default_fg: u32) u32 {
        return switch (kind) {
            .normal => default_fg,
            .keyword => self.keyword,
            .type_or_builtin => self.type_or_builtin,
            .func_call => self.func_call,
            .string => self.string,
            .number => self.number,
            .comment => self.comment,
            .heading => self.heading,
        };
    }
};

fn isIdentStart(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_';
}

fn isIdentCont(ch: u8) bool {
    return isIdentStart(ch) or (ch >= '0' and ch <= '9');
}

fn containsWord(haystack: []const []const u8, word: []const u8) bool {
    for (haystack) |kw| {
        if (std.mem.eql(u8, kw, word)) return true;
    }
    return false;
}

const zig_keywords = [_][]const u8{
    "addrspace",   "align",   "allowzero", "and",       "anyframe", "asm",         "async",          "await",
    "break",       "catch",   "comptime",  "const",     "continue", "defer",       "else",           "enum",
    "errdefer",    "error",   "export",    "extern",    "false",    "fn",          "for",            "if",
    "inline",      "noalias", "noinline",  "nosuspend", "null",     "opaque",      "or",             "orelse",
    "packed",      "pub",     "resume",    "return",    "struct",   "suspend",     "switch",         "test",
    "threadlocal", "true",    "try",       "undefined", "union",    "unreachable", "usingnamespace", "var",
    "volatile",    "while",
};

const zig_types = [_][]const u8{
    "anyerror", "anyopaque", "anytype",  "bool",           "c_char",       "c_int", "c_long", "c_short",
    "c_uint",   "c_ulong",   "c_ushort", "comptime_float", "comptime_int", "f16",   "f32",    "f64",
    "f80",      "f128",      "i8",       "i16",            "i32",          "i64",   "i128",   "isize",
    "noreturn", "type",      "u0",       "u1",             "u8",           "u16",   "u32",    "u64",
    "u128",     "usize",     "void",
};

const c_keywords = [_][]const u8{
    "auto",      "bool",     "break",   "case",      "catch",  "char",     "class",   "const",
    "constexpr", "continue", "default", "delete",    "do",     "double",   "else",    "enum",
    "explicit",  "extern",   "false",   "float",     "for",    "friend",   "goto",    "if",
    "inline",    "int",      "long",    "namespace", "new",    "noexcept", "nullptr", "NULL",
    "operator",  "override", "private", "protected", "public", "register", "return",  "short",
    "signed",    "sizeof",   "static",  "struct",    "switch", "template", "this",    "throw",
    "true",      "try",      "typedef", "typename",  "union",  "unsigned", "using",   "virtual",
    "void",      "volatile", "while",
};

const rust_keywords = [_][]const u8{
    "as",   "async",  "await",  "break", "const",  "continue", "crate", "dyn",
    "else", "enum",   "extern", "false", "fn",     "for",      "if",    "impl",
    "in",   "let",    "loop",   "match", "mod",    "move",     "mut",   "pub",
    "ref",  "return", "self",   "Self",  "static", "struct",   "super", "trait",
    "true", "type",   "unsafe", "use",   "where",  "while",
};

const python_keywords = [_][]const u8{
    "False",   "None",     "True",     "and",    "as",   "assert", "async",  "await",
    "break",   "class",    "continue", "def",    "del",  "elif",   "else",   "except",
    "finally", "for",      "from",     "global", "if",   "import", "in",     "is",
    "lambda",  "nonlocal", "not",      "or",     "pass", "raise",  "return", "self",
    "try",     "while",    "with",     "yield",
};

const js_keywords = [_][]const u8{
    "as",       "async",    "await",      "break",     "case",   "catch",    "class",     "const",
    "continue", "debugger", "default",    "delete",    "do",     "else",     "enum",      "export",
    "extends",  "false",    "finally",    "for",       "from",   "function", "if",        "implements",
    "import",   "in",       "instanceof", "interface", "let",    "new",      "null",      "of",
    "package",  "private",  "protected",  "public",    "return", "static",   "super",     "switch",
    "this",     "throw",    "true",       "try",       "type",   "typeof",   "undefined", "var",
    "void",     "while",    "with",       "yield",
};

const go_keywords = [_][]const u8{
    "break",       "case",  "chan", "const",   "continue", "default", "defer",  "else",
    "fallthrough", "false", "for",  "func",    "go",       "goto",    "if",     "import",
    "interface",   "map",   "nil",  "package", "range",    "return",  "select", "struct",
    "switch",      "true",  "type", "var",
};

const shell_keywords = [_][]const u8{
    "case", "do", "done",  "elif",     "else",   "esac",   "export", "fi",    "for",   "function",
    "if",   "in", "local", "readonly", "return", "select", "then",   "until", "while",
};

const json_keywords = [_][]const u8{ "false", "null", "true" };

pub const SyntaxTokenizer = struct {
    source: []const u8,
    lang: SyntaxLanguage,
    pos: usize = 0,
    line_start: bool = true,

    pub fn init(source: []const u8, lang: SyntaxLanguage) SyntaxTokenizer {
        return .{
            .source = source,
            .lang = lang,
            .pos = 0,
            .line_start = true,
        };
    }

    /// Emits the next non-plain (`kind != .normal`) lexical span in ascending non-overlapping order.
    pub fn next(self: *SyntaxTokenizer) ?TokenSpan {
        if (self.lang == .plain or self.lang == .ansi_spans) return null;
        const src = self.source;
        const limit = @min(src.len, std.math.maxInt(u32));

        while (self.pos < limit) {
            const start = self.pos;
            const ch = src[start];

            if (ch == '\n' or ch == '\r') {
                self.pos += 1;
                self.line_start = true;
                continue;
            }
            if (ch == ' ' or ch == '\t') {
                self.pos += 1;
                continue;
            }

            const was_line_start = self.line_start;
            self.line_start = false;

            // Diff rules (`+`, `-`, `@@`, `diff`, `---`, `+++`)
            if (self.lang == .diff and was_line_start) {
                var i = start;
                while (i < limit and src[i] != '\n') : (i += 1) {}
                self.pos = i;
                if (std.mem.startsWith(u8, src[start..i], "@@")) {
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .heading };
                }
                if (std.mem.startsWith(u8, src[start..i], "diff ") or
                    std.mem.startsWith(u8, src[start..i], "index ") or
                    std.mem.startsWith(u8, src[start..i], "---") or
                    std.mem.startsWith(u8, src[start..i], "+++"))
                {
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .type_or_builtin };
                }
                if (ch == '+') {
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .string };
                }
                if (ch == '-') {
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .keyword };
                }
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .comment };
            }

            // Markdown rules
            if (self.lang == .markdown or self.lang == .markdown_rich) {
                if (was_line_start and ch == '#') {
                    var i = start;
                    while (i < limit and src[i] != '\n') : (i += 1) {}
                    self.pos = i;
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .heading };
                }
                if (was_line_start and std.mem.startsWith(u8, src[start..limit], "```")) {
                    var i = start + 3;
                    while (i < limit and src[i] != '\n') : (i += 1) {}
                    self.pos = i;
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .comment };
                }
                if (ch == '`') {
                    var i = start + 1;
                    while (i < limit and src[i] != '`' and src[i] != '\n') : (i += 1) {}
                    if (i < limit and src[i] == '`') i += 1;
                    self.pos = i;
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .string };
                }
                self.pos += 1;
                continue;
            }

            // Line comments (`//` or `#`)
            if ((ch == '/' and start + 1 < limit and src[start + 1] == '/' and
                (self.lang == .zig or self.lang == .c_cpp or self.lang == .rust or self.lang == .js_ts or self.lang == .go or self.lang == .json)) or
                (ch == '#' and (self.lang == .python or self.lang == .shell or self.lang == .toml_yaml)))
            {
                var i = start + 1;
                while (i < limit and src[i] != '\n') : (i += 1) {}
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .comment };
            }

            // Block comments (`/* ... */`)
            if (ch == '/' and start + 1 < limit and src[start + 1] == '*' and
                (self.lang == .c_cpp or self.lang == .rust or self.lang == .js_ts or self.lang == .go or self.lang == .json))
            {
                var i = start + 2;
                while (i + 1 < limit and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
                i = if (i + 1 < limit) i + 2 else limit;
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .comment };
            }

            // TOML section `[table]`
            if (self.lang == .toml_yaml and was_line_start and ch == '[') {
                var i = start + 1;
                while (i < limit and src[i] != '\n') : (i += 1) {}
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .heading };
            }

            // C preprocessor `#include` / `#define`
            if (self.lang == .c_cpp and was_line_start and ch == '#') {
                var i = start + 1;
                while (i < limit and (isIdentCont(src[i]) or src[i] == ' ')) : (i += 1) {
                    if (src[i] == ' ' and i > start + 1) break;
                }
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .keyword };
            }

            // Zig multiline string literal `\\...`
            if (self.lang == .zig and ch == '\\' and start + 1 < limit and src[start + 1] == '\\') {
                var i = start + 2;
                while (i < limit and src[i] != '\n') : (i += 1) {}
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .string };
            }

            // Zig `@builtin`
            if (self.lang == .zig and ch == '@' and start + 1 < limit and isIdentStart(src[start + 1])) {
                var i = start + 2;
                while (i < limit and isIdentCont(src[i])) : (i += 1) {}
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .type_or_builtin };
            }

            // Strings (`"..."`, `'...'`, `` `...` ``)
            if (ch == '"' or (ch == '\'' and self.lang != .rust) or (ch == '`' and (self.lang == .js_ts or self.lang == .go))) {
                const quote = ch;
                var i = start + 1;
                if (self.lang == .python and i + 1 < limit and src[i] == quote and src[i + 1] == quote) {
                    i += 2;
                    while (i + 2 < limit and !(src[i] == quote and src[i + 1] == quote and src[i + 2] == quote)) : (i += 1) {}
                    i = if (i + 2 < limit) i + 3 else limit;
                    self.pos = i;
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = .string };
                }
                while (i < limit) {
                    if (src[i] == '\\' and i + 1 < limit) {
                        i += 2;
                        continue;
                    }
                    if (src[i] == quote) {
                        i += 1;
                        break;
                    }
                    if (src[i] == '\n' and quote != '`') break;
                    i += 1;
                }
                self.pos = i;
                var kind: TokenKind = .string;
                if (self.lang == .json and quote == '"') {
                    var k = i;
                    while (k < limit and (src[k] == ' ' or src[k] == '\t')) : (k += 1) {}
                    if (k < limit and src[k] == ':') kind = .keyword;
                }
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = kind };
            }

            // Numeric literals
            if (ch >= '0' and ch <= '9') {
                var i = start + 1;
                while (i < limit) : (i += 1) {
                    const nc = src[i];
                    if ((nc >= '0' and nc <= '9') or (nc >= 'a' and nc <= 'f') or (nc >= 'A' and nc <= 'F') or
                        nc == 'x' or nc == 'X' or nc == 'b' or nc == 'B' or nc == 'o' or nc == 'O' or
                        nc == '_' or (nc == '.' and i + 1 < limit and src[i + 1] >= '0' and src[i + 1] <= '9'))
                    {
                        continue;
                    }
                    break;
                }
                self.pos = i;
                return .{ .start = @intCast(start), .end = @intCast(i), .kind = .number };
            }

            // Identifiers, keywords, types, function calls
            if (isIdentStart(ch)) {
                var i = start + 1;
                while (i < limit and isIdentCont(src[i])) : (i += 1) {}
                self.pos = i;
                const word = src[start..i];

                if (self.classifyIdentifier(word, i, limit, was_line_start)) |kind| {
                    return .{ .start = @intCast(start), .end = @intCast(i), .kind = kind };
                }
                continue;
            }

            self.pos += 1;
        }
        return null;
    }

    fn classifyIdentifier(self: *const SyntaxTokenizer, word: []const u8, end_pos: usize, limit: usize, was_line_start: bool) ?TokenKind {
        const is_kw = switch (self.lang) {
            .zig => containsWord(&zig_keywords, word),
            .c_cpp => containsWord(&c_keywords, word),
            .rust => containsWord(&rust_keywords, word),
            .python => containsWord(&python_keywords, word),
            .js_ts => containsWord(&js_keywords, word),
            .go => containsWord(&go_keywords, word),
            .json => containsWord(&json_keywords, word),
            .shell => containsWord(&shell_keywords, word),
            .toml_yaml => containsWord(&json_keywords, word) or blk: {
                if (was_line_start) {
                    var k = end_pos;
                    while (k < limit and (self.source[k] == ' ' or self.source[k] == '\t')) : (k += 1) {}
                    if (k < limit and (self.source[k] == '=' or self.source[k] == ':')) break :blk true;
                }
                break :blk false;
            },
            .plain, .markdown, .markdown_rich, .diff, .ansi_spans => false,
        };
        if (is_kw) return .keyword;

        if (self.lang == .zig and containsWord(&zig_types, word)) {
            return .type_or_builtin;
        }
        if (word.len > 0 and word[0] >= 'A' and word[0] <= 'Z' and self.lang != .json and self.lang != .toml_yaml) {
            return .type_or_builtin;
        }

        // Function invocation (`foo(...)`)
        var k = end_pos;
        while (k < limit and self.source[k] == ' ') : (k += 1) {}
        if (k < limit and self.source[k] == '(') return .func_call;
        return null;
    }
};

test "SyntaxLanguage.fromPath and SyntaxTokenizer classify Zig, JSON, and Markdown spans cleanly" {
    try std.testing.expectEqual(SyntaxLanguage.zig, SyntaxLanguage.fromPath("src/main.zig"));
    try std.testing.expectEqual(SyntaxLanguage.zig, SyntaxLanguage.fromPath("build.zig.zon"));
    try std.testing.expectEqual(SyntaxLanguage.markdown, SyntaxLanguage.fromPath("README.md"));
    try std.testing.expectEqual(SyntaxLanguage.json, SyntaxLanguage.fromPath("config.json"));
    try std.testing.expectEqual(SyntaxLanguage.plain, SyntaxLanguage.fromPath("LICENSE"));

    const zig_src =
        \\// café comment
        \\pub fn greet(count: usize) void {
        \\    const name = "world";
        \\    _ = @min(count, 42);
        \\}
    ;
    var tok = SyntaxTokenizer.init(zig_src, .zig);
    var prev_end: u32 = 0;
    var saw_comment = false;
    var saw_kw = false;
    var saw_builtin = false;
    var saw_str = false;
    var saw_num = false;
    var saw_type = false;
    while (tok.next()) |sp| {
        try std.testing.expect(sp.start < sp.end);
        try std.testing.expect(sp.start >= prev_end);
        prev_end = sp.end;
        const lex = zig_src[sp.start..sp.end];
        if (sp.kind == .comment and std.mem.eql(u8, lex, "// café comment")) saw_comment = true;
        if (sp.kind == .keyword and std.mem.eql(u8, lex, "pub")) saw_kw = true;
        if (sp.kind == .type_or_builtin and std.mem.eql(u8, lex, "@min")) saw_builtin = true;
        if (sp.kind == .type_or_builtin and std.mem.eql(u8, lex, "usize")) saw_type = true;
        if (sp.kind == .string and std.mem.eql(u8, lex, "\"world\"")) saw_str = true;
        if (sp.kind == .number and std.mem.eql(u8, lex, "42")) saw_num = true;
    }
    try std.testing.expect(saw_comment and saw_kw and saw_builtin and saw_type and saw_str and saw_num);

    const json_src = "{\"enabled\": true, \"limit\": 16}";
    var jtok = SyntaxTokenizer.init(json_src, .json);
    const first_j = jtok.next().?;
    try std.testing.expectEqual(TokenKind.keyword, first_j.kind);
    try std.testing.expectEqualStrings("\"enabled\"", json_src[first_j.start..first_j.end]);
}

test "AnsiStyleSpan layout and adaptAnsiFgForTheme contrast" {
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(AnsiStyleSpan));
    const dark_black_fg = adaptAnsiFgForTheme(0xFF1E2530, false, true);
    try std.testing.expect(dark_black_fg != 0xFF1E2530);
    const light_bright_cyan = adaptAnsiFgForTheme(0xFF7DD3FC, false, false);
    const lr = (light_bright_cyan >> 16) & 0xFF;
    const lg = (light_bright_cyan >> 8) & 0xFF;
    const lb = light_bright_cyan & 0xFF;
    try std.testing.expect((lr * 299 + lg * 587 + lb * 114) / 1000 < 160);
    // Custom background preserves exact RGB without luminance shifting.
    try std.testing.expectEqual(@as(u32, 0xFF7DD3FC), adaptAnsiFgForTheme(0xFF7DD3FC, true, false));
}
