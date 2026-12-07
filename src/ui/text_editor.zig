//! Reusable Multi-Line Native-Backed Text Editor Component (`src/ui/text_editor.zig`).
//!
//! Composes a card container with an optional header toolbar (title, word-wrap toggle,
//! Body/Mono font toggle, Read Only badge), a multi-line dual-backend body (`textAreaEx` ->
//! AppKit `NSTextView` in `.native`/`.hybrid`, abstract `Painter`/Skia in `.skia`/`renderToPng`),
//! and a live document status bar (`Ln X, Col Y`, active selection count, lines, words, chars).

const std = @import("std");
const platform = @import("platform");
const root = @import("root.zig");
const Context = root.Context;
const Padding = root.Padding;
const Size = root.Size;
const graphics = @import("graphics");
const ColorUtil = graphics.Color;

pub const DefaultBufferCapacity: usize = 8192;
pub const TextEditorState = TextEditorBuffer(DefaultBufferCapacity);

/// Fixed-capacity UTF-8 text buffer safe to embed in host `StateStore` or `.dylib` hot-reload snapshots.
pub fn TextEditorBuffer(comptime MaxBytes: usize) type {
    return struct {
        const Self = @This();
        pub const Capacity: usize = MaxBytes;

        buf: [MaxBytes]u8 = @splat(0),
        len: usize = 0,

        pub fn init(text: []const u8) Self {
            var self = Self{};
            self.set(text);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..@min(self.len, MaxBytes)];
        }

        pub fn set(self: *Self, text: []const u8) void {
            var n = @min(text.len, MaxBytes);
            if (n < text.len) {
                while (n > 0 and (text[n] & 0b1100_0000) == 0b1000_0000) : (n -= 1) {}
            }
            if (n > 0) @memcpy(self.buf[0..n], text[0..n]);
            self.len = n;
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }
    };
}

pub const TextEditorOptions = struct {
    w: Size = .fill,
    h: f32 = 220.0,
    title: []const u8 = "",
    placeholder: []const u8 = "",
    use_body_font: bool = true,
    word_wrap: bool = true,
    read_only: bool = false,
    show_toolbar: bool = true,
    show_status_bar: bool = true,
    borderless: bool = false,
    show_line_numbers: bool = false,
    syntax_lang: graphics.SyntaxLanguage = .plain,
    pending_selection: ?graphics.NativeWidgetSelection = null,
    line_h: f32 = 19.0,
};

pub const TextEditorResult = struct {
    changed: bool = false,
    submitted: bool = false,
    save_requested: bool = false,
    focused: bool = false,
    escaped: bool = false,
    right_clicked: bool = false,
    pasted_image: ?platform.ClipboardImage = null,
    cursor_line: usize = 1,
    cursor_col: usize = 1,
    line_count: usize = 1,
    word_count: usize = 0,
    char_count: usize = 0,
    selection_len: usize = 0,
    word_wrap: bool = true,
    use_body_font: bool = true,
    body_wid: u64 = 0,
};

pub const DocumentMetrics = struct {
    line_count: usize = 1,
    word_count: usize = 0,
    char_count: usize = 0,
    cursor_line: usize = 1,
    cursor_col: usize = 1,
    selection_len: usize = 0,
};

const ToolbarPrefs = struct {
    initialized: bool = false,
    word_wrap: bool = true,
    use_body_font: bool = true,
};

fn countUtf8Codepoints(bytes: []const u8) usize {
    var count: usize = 0;
    for (bytes) |b| {
        if ((b & 0b1100_0000) != 0b1000_0000) {
            count += 1;
        }
    }
    return count;
}

/// Computes 1-based cursor line/column, total lines, word count, codepoint count, and selection length.
pub fn computeDocumentMetrics(text: []const u8, cursor_raw: usize, anchor_raw: usize) DocumentMetrics {
    const cursor = @min(cursor_raw, text.len);
    const anchor = @min(anchor_raw, text.len);

    var line_count: usize = 1;
    var word_count: usize = 0;
    var in_word = false;
    for (text) |b| {
        if (b == '\n') line_count += 1;
        const is_ws = (b == ' ' or b == '\t' or b == '\n' or b == '\r');
        if (is_ws) {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            word_count += 1;
        }
    }

    var cursor_line: usize = 1;
    var last_nl: usize = 0;
    var saw_nl = false;
    for (text[0..cursor], 0..) |b, i| {
        if (b == '\n') {
            cursor_line += 1;
            last_nl = i + 1;
            saw_nl = true;
        }
    }
    const line_slice = text[if (saw_nl) last_nl else 0..cursor];
    const cursor_col = countUtf8Codepoints(line_slice) + 1;

    const sel_s = @min(cursor, anchor);
    const sel_e = @max(cursor, anchor);
    const selection_len = if (sel_e > sel_s) countUtf8Codepoints(text[sel_s..sel_e]) else 0;

    return .{
        .line_count = line_count,
        .word_count = word_count,
        .char_count = countUtf8Codepoints(text),
        .cursor_line = cursor_line,
        .cursor_col = cursor_col,
        .selection_len = selection_len,
    };
}

/// Resolves the inner `textAreaEx` (`text_view`) widget ID used by `render` for focus or test queries.
pub fn resolveBodyWid(ctx: *Context, raw_id: []const u8) u64 {
    ctx.pushId(raw_id);
    defer ctx.popId();
    return ctx.resolveIdAndLabel("##body").wid;
}

/// Renders a reusable multi-line dual-backend text editor card with optional toolbar and status bar.
pub fn render(
    ctx: *Context,
    raw_id: []const u8,
    buf: []u8,
    len: *usize,
    options: TextEditorOptions,
) TextEditorResult {
    const resolved = ctx.resolveIdAndLabel(raw_id);
    var sc = ctx.scopedState(raw_id);
    defer sc.end();

    const body_wid = ctx.resolveIdAndLabel("##body").wid;
    const prefs_opt: ?*ToolbarPrefs = if (ctx.platform_ctx != null)
        ctx.useState(ToolbarPrefs, "text_editor_prefs", .{
            .initialized = true,
            .word_wrap = options.word_wrap,
            .use_body_font = options.use_body_font,
        })
    else
        null;

    if (prefs_opt) |prefs| {
        if (!prefs.initialized) {
            prefs.* = .{
                .initialized = true,
                .word_wrap = options.word_wrap,
                .use_body_font = options.use_body_font,
            };
        }
    }

    const cur_wrap = ctx.latch(bool, if (prefs_opt) |p| p.word_wrap else options.word_wrap);
    const cur_body_font = ctx.latch(bool, if (prefs_opt) |p| p.use_body_font else options.use_body_font);

    const toolbar_h: f32 = if (options.show_toolbar) 36.0 else 0.0;
    const status_h: f32 = if (options.show_status_bar) 28.0 else 0.0;
    const dividers_h: f32 = (if (options.show_toolbar) @as(f32, 1.0) else 0.0) + (if (options.show_status_bar) @as(f32, 1.0) else 0.0);
    const total_h: f32 = @max(88.0, options.h);
    const body_h: f32 = @max(44.0, total_h - toolbar_h - status_h - dividers_h);

    var card = ctx.column(.{
        .preset = .surface_card,
        .w = options.w,
        .h = .pixels(total_h),
        .corner_radius = if (options.borderless) 0.0 else 10.0,
        .padding = Padding.all(0),
        .gap = 0,
        .border_width = if (options.borderless) 0.0 else 1.0,
    });
    defer card.end();

    if (options.show_toolbar) {
        {
            var tb = ctx.row(.{
                .h = .pixels(toolbar_h),
                .padding = Padding.xy(12, 5),
                .gap = 6,
                .bg_color = ColorUtil.transparent,
            });
            defer tb.end();
            const reserve_w: f32 = if (options.read_only) 232.0 else 160.0;
            {
                var title_col = ctx.column(.{ .w = .fillMinus(reserve_w), .h = .pixels(24) });
                defer title_col.end();
                const title_txt = if (options.title.len > 0)
                    options.title
                else if (resolved.display.len > 0)
                    resolved.display
                else
                    "Editor";
                ctx.label(title_txt, ctx.theme.text_primary);
            }
            if (options.read_only) {
                ctx.badge("Read Only", ctx.theme.bg_panel, ctx.theme.text_muted);
            }
            const wrap_lbl = if (cur_wrap) "Wrap: On##wrap" else "Wrap: Off##wrap";
            if (ctx.btn(wrap_lbl, .{ .w = .pixels(84), .h = 26, .variant = if (cur_wrap) .primary else .secondary })) {
                if (prefs_opt) |prefs| {
                    prefs.word_wrap = !prefs.word_wrap;
                    ctx.invalidateWindow();
                }
            }
            const font_lbl = if (cur_body_font) "Body##font" else "Mono##font";
            if (ctx.btn(font_lbl, .{ .w = .pixels(64), .h = 26 })) {
                if (prefs_opt) |prefs| {
                    prefs.use_body_font = !prefs.use_body_font;
                    ctx.invalidateWindow();
                }
            }
        }
        ctx.divider();
    }

    const ta_res = ctx.textAreaEx("##body", buf, len, options.placeholder, .{
        .w = .fill,
        .h = body_h,
        .line_h = options.line_h,
        .pad_x = 10.0,
        .pad_y = 8.0,
        .borderless = true,
        .use_body_font = cur_body_font,
        .word_wrap = cur_wrap,
        .read_only = options.read_only,
        .show_line_numbers = options.show_line_numbers,
        .syntax_lang = options.syntax_lang,
        .pending_selection = options.pending_selection,
        .placeholder = options.placeholder,
    });

    const slice = buf[0..@min(len.*, buf.len)];
    const st = ctx.getTextInputState("##body");
    const metrics = computeDocumentMetrics(slice, st.cursor, st.anchor);

    if (options.show_status_bar) {
        ctx.divider();
        var sb = ctx.row(.{
            .h = .pixels(status_h),
            .padding = Padding.xy(12, 4),
            .gap = 8,
            .bg_color = ColorUtil.transparent,
        });
        defer sb.end();
        {
            var left_col = ctx.column(.{ .w = .fillMinus(146), .h = .pixels(20) });
            defer left_col.end();
            if (metrics.selection_len > 0) {
                ctx.label(ctx.fmt("Ln {d}, Col {d} ({d} selected)", .{
                    metrics.cursor_line,
                    metrics.cursor_col,
                    metrics.selection_len,
                }), null);
            } else {
                ctx.label(ctx.fmt("Ln {d}, Col {d}", .{ metrics.cursor_line, metrics.cursor_col }), null);
            }
        }
        ctx.label(ctx.fmt("{d} ln · {d} w · {d} ch", .{
            metrics.line_count,
            metrics.word_count,
            metrics.char_count,
        }), null);
    }

    var save_requested = false;
    if (ctx.pass == .input and (ta_res.focused or ctx.focused_id == body_wid)) {
        for (ctx.key_events) |kev| {
            if ((kev.cmd or kev.ctrl) and kev.key == .key_s) {
                save_requested = true;
                break;
            }
        }
    }

    return .{
        .changed = ta_res.changed,
        .submitted = ta_res.submitted,
        .save_requested = save_requested,
        .focused = ta_res.focused,
        .escaped = ta_res.escaped,
        .right_clicked = ta_res.right_clicked,
        .pasted_image = ta_res.pasted_image,
        .cursor_line = metrics.cursor_line,
        .cursor_col = metrics.cursor_col,
        .line_count = metrics.line_count,
        .word_count = metrics.word_count,
        .char_count = metrics.char_count,
        .selection_len = metrics.selection_len,
        .word_wrap = cur_wrap,
        .use_body_font = cur_body_font,
        .body_wid = body_wid,
    };
}

test "TextEditorBuffer and computeDocumentMetrics handle multi-line UTF-8 text and selections" {
    var doc = TextEditorState.init("First line\nSecond café line");
    const m1 = computeDocumentMetrics(doc.slice(), 11 + 12, 11 + 7);
    try std.testing.expectEqual(@as(usize, 2), m1.line_count);
    try std.testing.expectEqual(@as(usize, 5), m1.word_count);
    try std.testing.expectEqual(@as(usize, 2), m1.cursor_line);
    try std.testing.expectEqual(@as(usize, 12), m1.cursor_col);
    try std.testing.expectEqual(@as(usize, 4), m1.selection_len);
    doc.clear();
    try std.testing.expectEqual(@as(usize, 0), doc.slice().len);
}
