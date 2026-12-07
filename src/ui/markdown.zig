//! Rich Markdown Parser & Skia Renderer Component for `ui.Context`.
//!
//! Supported Markdown features:
//!   - ATX Headings (`# H1` through `#### H4`) with section divider rules
//!   - Word-wrapped Paragraphs with inline formatting:
//!     `**bold**`, `*italic*`, `` `inline code` ``, `[links](url)`, and `~~strikethrough~~`
//!   - GitHub-style Callout Alerts (`> [!NOTE]`, `> [!TIP]`, `> [!IMPORTANT]`, `> [!WARNING]`, `> [!CAUTION]`)
//!   - Blockquotes (`> quote`) with vertical accent bars
//!   - Unordered Lists (`-`, `*`, `+`), Ordered Lists (`1.`, `2.`), and Task Lists (`- [ ]`, `- [x]`)
//!   - Fenced Code Blocks (` ```zig ... ``` `) with language header badge, line numbers & syntax highlighting
//!   - Pipe Tables (`| Col A | Col B |`) with column alignment (`:---`, `:---:`, `---:`) and alternating rows
//!   - Images (`![alt](url)`, `[![alt](img)](link)`, `![alt|WxH](url "title")`, `<img src="...">`, `data:image/...` URIs, Shields.io badges)
//!   - Horizontal Rules (`---`, `***`, `___`)

const std = @import("std");
const skia = @import("skia");
const platform = @import("platform");
const root = @import("root.zig");
const mermaid = @import("mermaid.zig");
const c = skia.c;
const Color = skia.Color;
const Rect = skia.Rect;
const Font = skia.Font;
const PathBuilder = skia.PathBuilder;
const Context = root.Context;
const Padding = root.Padding;

pub const MarkdownOptions = struct {
    font_h1: ?Font = null,
    font_h2: ?Font = null,
    font_h3: ?Font = null,
    font_title: ?Font = null,
    font_body: ?Font = null,
    font_body_bold: ?Font = null,
    font_body_italic: ?Font = null,
    font_body_bold_italic: ?Font = null,
    font_mono: ?Font = null,
    line_height: f32 = 22.0,
    code_line_height: f32 = 20.0,
    show_code_line_numbers: bool = true,
    syntax_highlight_code: bool = true,
    id_salt: []const u8 = "md",
    scroll_to_heading: []const u8 = "",
    scroll_to_block_idx: ?usize = null,
    base_dir: []const u8 = "",
    enable_insert_action: bool = false,
    search_query: []const u8 = "",
    zoom_scale: f32 = 1.0,
};

pub const MarkdownViewState = struct {
    zoom: f32 = 1.0,
    show_outline: bool = false,
    readable_width: bool = true,
    sync_scroll: bool = true,
    last_synced_src_line: u32 = 0,
    scroll_pct: u8 = 0,
    active_heading_block_idx: usize = 0,
    prev_hovered_link_hash: u64 = 0,
    pending_toc_block_idx: ?usize = null,
};

pub const MarkdownViewerOptions = struct {
    title: []const u8 = "Markdown Preview",
    is_dirty: bool = false,
    is_bound: bool = false,
    base_dir: []const u8 = "",
    scroll_to_heading: []const u8 = "",
    search_query: []const u8 = "",
    src_cursor_line: u32 = 0,
    src_line_count: u32 = 0,
    extra_focus_id: root.WidgetId = 0,
};

pub const MarkdownViewerResult = struct {
    clicked_link: ?[]const u8 = null,
    hovered_link: ?[]const u8 = null,
    inserted_code: ?[]const u8 = null,
    copied_code: bool = false,
    toggled_task_line: ?usize = null,
    open_source_requested: bool = false,
    block_count: usize = 0,
};

pub const ScaledMarkdownFonts = struct {
    zoom_pct: u16 = 100,
    key_sig: u64 = 0,
    h1: Font,
    h2: Font,
    h3: Font,
    title: Font,
    body: Font,
    body_bold: ?Font = null,
    body_italic: ?Font = null,
    body_bold_italic: ?Font = null,
    mono: Font,

    pub fn deinit(self: *ScaledMarkdownFonts) void {
        self.h1.deinit();
        self.h2.deinit();
        self.h3.deinit();
        self.title.deinit();
        self.body.deinit();
        if (self.body_bold) |f| f.deinit();
        if (self.body_italic) |f| f.deinit();
        if (self.body_bold_italic) |f| f.deinit();
        self.mono.deinit();
    }
};

pub const MarkdownBubbleOptions = struct {
    bg_color: u32 = Color.rgb(34, 35, 38),
    text_color: ?u32 = null,
    border_color: u32 = Color.transparent,
    border_width: f32 = 0.0,
    left_accent_color: u32 = Color.transparent,
    left_accent_width: f32 = 0.0,
    pad_x: f32 = 14.0,
    pad_y: f32 = 10.0,
    line_height: f32 = 20.0,
    blank_gap_h: f32 = 8.0,
    corner_radius: f32 = 10.0,
    id_salt: []const u8 = "md_bubble",
    base_dir: []const u8 = "",
};

pub const MarkdownResult = struct {
    clicked_link: ?[]const u8 = null,
    hovered_link: ?[]const u8 = null,
    block_count: usize = 0,
    target_scroll_y: ?f32 = null,
    inserted_code: ?[]const u8 = null,
    copied_code: bool = false,
    toggled_task_line: ?usize = null,
    active_heading_block_idx: usize = 0,
};

pub const InlineStyle = enum {
    plain,
    bold,
    italic,
    bold_italic,
    code,
    kbd,
    link,
    image,
    strikethrough,
    line_break,
};

pub const InlineSpan = struct {
    style: InlineStyle,
    text: []const u8,
    link_url: []const u8 = "",
    image_url: []const u8 = "",
};

pub const CalloutKind = enum {
    note,
    tip,
    important,
    warning,
    caution,

    pub fn label(self: CalloutKind) []const u8 {
        return switch (self) {
            .note => "NOTE",
            .tip => "TIP",
            .important => "IMPORTANT",
            .warning => "WARNING",
            .caution => "CAUTION",
        };
    }

    pub fn accentColor(self: CalloutKind) u32 {
        return switch (self) {
            .note => Color.rgb(56, 189, 248),
            .tip => Color.rgb(16, 185, 129),
            .important => Color.rgb(168, 85, 247),
            .warning => Color.rgb(245, 158, 11),
            .caution => Color.rgb(244, 63, 94),
        };
    }

    pub fn bgColor(self: CalloutKind) u32 {
        return switch (self) {
            .note => Color.argb(28, 56, 189, 248),
            .tip => Color.argb(28, 16, 185, 129),
            .important => Color.argb(28, 168, 85, 247),
            .warning => Color.argb(28, 245, 158, 11),
            .caution => Color.argb(28, 244, 63, 94),
        };
    }
};

pub const TableAlign = enum {
    left,
    center,
    right,
};

pub const ListMarker = union(enum) {
    bullet,
    ordered: u32,
    task: bool,
};

pub const QuoteItemKind = union(enum) {
    blank,
    prose,
    heading: u8,
    list_item: struct {
        indent: u8,
        marker: ListMarker,
    },
};

pub const QuoteWrappedEntry = struct {
    kind: QuoteItemKind,
    wline: WrappedLine,
    is_first_of_item: bool = false,
};

pub const Block = union(enum) {
    heading: struct {
        level: u8,
        text: []const u8,
        source_line: u32 = 0,
        cached_width_q: i32 = 0,
        cached_wrapped: []const WrappedLine = &.{},
        cached_height: f32 = 0.0,
    },
    paragraph: struct {
        text: []const u8,
        source_line: u32 = 0,
        cached_width_q: i32 = 0,
        cached_wrapped: []const WrappedLine = &.{},
        cached_height: f32 = 0.0,
    },
    blockquote: struct {
        callout: ?CalloutKind,
        lines: []const []const u8,
        source_line: u32 = 0,
        cached_width_q: i32 = 0,
        cached_wrapped: []const WrappedLine = &.{},
        cached_entries: []const QuoteWrappedEntry = &.{},
        cached_height: f32 = 0.0,
    },
    list_item: struct {
        indent: u8,
        marker: ListMarker,
        text: []const u8,
        source_line: u32 = 0,
        cached_width_q: i32 = 0,
        cached_wrapped: []const WrappedLine = &.{},
        cached_height: f32 = 0.0,
    },
    code_block: struct {
        language: []const u8,
        lines: []const []const u8,
        source_line: u32 = 0,
        cached_max_line_w: f32 = -1.0,
    },
    math_block: struct {
        raw_latex: []const u8,
        formatted_lines: []const []const u8,
        source_line: u32 = 0,
    },
    table: struct {
        headers: []const []const u8,
        alignments: []const TableAlign,
        rows: []const []const []const u8,
        is_header_row: []const bool = &.{},
        source_line: u32 = 0,
        cached_width_q: i32 = 0,
        cached_height: f32 = 0.0,
    },
    image: struct {
        alt: []const u8,
        url: []const u8,
        title: []const u8 = "",
        link_url: []const u8 = "",
        spec_width: f32 = 0.0,
        spec_height: f32 = 0.0,
        source_line: u32 = 0,
        cached_width_q: i32 = 0,
        cached_height: f32 = 0.0,
        cached_img_w: f32 = 0.0,
        cached_img_h: f32 = 0.0,
        cached_resolved_path: []const u8 = "",
        cached_has_image: bool = false,
        cached_is_badge: bool = false,
    },
    thematic_break,
};

pub const WrappedFragment = struct {
    style: InlineStyle,
    text: []const u8,
    link_url: []const u8,
    image_url: []const u8 = "",
    x_offset: f32,
    width: f32,
};

pub const WrappedLine = struct {
    fragments: []const WrappedFragment,
    total_width: f32,
};

pub const BubbleLineItem = union(enum) {
    blank,
    wrapped: WrappedLine,
    code_header: []const u8,
    code_line: struct {
        line_num: u32,
        text: []const u8,
        lang: root.CodeLanguage,
    },
    image: struct {
        alt: []const u8,
        url: []const u8,
        link_url: []const u8,
        resolved_path: []const u8,
        disp_w: f32,
        disp_h: f32,
        box_h: f32,
        has_image: bool,
    },
};

pub const MdBlockCacheSlot = struct {
    source_ptr: ?[*]const u8 = null,
    source_len: usize = 0,
    blocks: []Block = &.{},
};

pub const MdBubbleCacheSlot = struct {
    source_ptr: ?[*]const u8 = null,
    source_len: usize = 0,
    text_max_w_q: i32 = 0,
    items: []const BubbleLineItem = &.{},
    total_content_h: f32 = 0.0,
};

pub const CodeBlockScrollState = struct {
    scroll_x: f32 = 0.0,
    drag_grab_offset_x: f32 = 0.0,
};

// ============================================================================
// Public Entry Points
// ============================================================================

fn lookupOrParseBlocks(uic: *Context, source: []const u8) []Block {
    if (uic.last_md_source_ptr == source.ptr and uic.last_md_source_len == source.len and uic.last_md_blocks.len > 0) {
        return uic.last_md_blocks;
    }
    for (&uic.md_cache_slots) |*slot| {
        if (slot.source_ptr == source.ptr and slot.source_len == source.len and slot.blocks.len > 0) {
            uic.last_md_source_ptr = source.ptr;
            uic.last_md_source_len = source.len;
            uic.last_md_blocks = slot.blocks;
            return slot.blocks;
        }
    }
    const parsed = parseBlocks(uic.arena, source) catch return &.{};
    uic.last_md_source_ptr = source.ptr;
    uic.last_md_source_len = source.len;
    uic.last_md_blocks = parsed;
    const slot_idx = uic.md_cache_next % @as(u8, @intCast(uic.md_cache_slots.len));
    uic.md_cache_next +%= 1;
    uic.md_cache_slots[slot_idx] = .{
        .source_ptr = source.ptr,
        .source_len = source.len,
        .blocks = parsed,
    };
    return parsed;
}

const ResolvedMarkdownFonts = struct {
    h1: Font,
    h2: Font,
    h3: Font,
    title: Font,
    body: Font,
    body_bold: ?Font,
    body_italic: ?Font,
    body_bold_italic: ?Font,
    mono: Font,
    has_true_heading_fonts: bool,
};

fn makeScaledSkiaFont(tf_ptr: ?*c.sk_typeface_t, size: f32, skew_x: f32) ?Font {
    const f = Font.initFromRawTypeface(tf_ptr, @max(7.0, size), skew_x) catch return null;
    f.setEdging(.antialias);
    f.setSubpixel(true);
    return f;
}

fn resolveMarkdownFonts(uic: *Context, options: MarkdownOptions) ResolvedMarkdownFonts {
    const base_h1 = options.font_h1 orelse uic.font_h1 orelse uic.font_title;
    const base_h2 = options.font_h2 orelse uic.font_h2 orelse uic.font_title;
    const base_h3 = options.font_h3 orelse uic.font_h3 orelse uic.font_body;
    const base_title = options.font_title orelse uic.font_title;
    const base_body = options.font_body orelse uic.font_body;
    const base_bold = options.font_body_bold orelse uic.font_body_bold;
    const base_italic = options.font_body_italic orelse uic.font_body_italic;
    const base_bi = options.font_body_bold_italic orelse uic.font_body_bold_italic;
    const base_mono = options.font_mono orelse uic.font_mono;
    const has_true_headings = (options.font_h1 != null or uic.font_h1 != null);

    const zoom_pct: u16 = @intFromFloat(@round(std.math.clamp(options.zoom_scale, 0.75, 1.50) * 100.0));
    if (zoom_pct == 100) {
        return .{
            .h1 = base_h1,
            .h2 = base_h2,
            .h3 = base_h3,
            .title = base_title,
            .body = base_body,
            .body_bold = base_bold,
            .body_italic = base_italic,
            .body_bold_italic = base_bi,
            .mono = base_mono,
            .has_true_heading_fonts = has_true_headings,
        };
    }

    const key_sig: u64 = @intFromPtr(base_h1.ptr) ^
        (@intFromPtr(base_body.ptr) *% 31) ^
        (@intFromPtr(base_mono.ptr) *% 131);

    if (uic.md_zoom_fonts) |*zf| {
        if (zf.zoom_pct == zoom_pct and zf.key_sig == key_sig) {
            return .{
                .h1 = zf.h1,
                .h2 = zf.h2,
                .h3 = zf.h3,
                .title = zf.title,
                .body = zf.body,
                .body_bold = zf.body_bold,
                .body_italic = zf.body_italic,
                .body_bold_italic = zf.body_bold_italic,
                .mono = zf.mono,
                .has_true_heading_fonts = has_true_headings,
            };
        }
        zf.deinit();
        uic.md_zoom_fonts = null;
    }

    const scale = @as(f32, @floatFromInt(zoom_pct)) / 100.0;
    const z_h1 = makeScaledSkiaFont(base_h1.getTypefacePtr(), base_h1.getSize() * scale, 0.0) orelse base_h1;
    const z_h2 = makeScaledSkiaFont(base_h2.getTypefacePtr(), base_h2.getSize() * scale, 0.0) orelse base_h2;
    const z_h3 = makeScaledSkiaFont(base_h3.getTypefacePtr(), base_h3.getSize() * scale, 0.0) orelse base_h3;
    const z_title = makeScaledSkiaFont(base_title.getTypefacePtr(), base_title.getSize() * scale, 0.0) orelse base_title;
    const z_body = makeScaledSkiaFont(base_body.getTypefacePtr(), base_body.getSize() * scale, 0.0) orelse base_body;
    const z_mono = makeScaledSkiaFont(base_mono.getTypefacePtr(), base_mono.getSize() * scale, 0.0) orelse base_mono;

    const z_bold: ?Font = if (base_bold) |bf|
        makeScaledSkiaFont(bf.getTypefacePtr(), bf.getSize() * scale, 0.0)
    else
        null;

    const body_tf = base_body.getTypefacePtr();
    const z_italic: ?Font = if (base_italic) |itf| blk: {
        const it_tf = itf.getTypefacePtr();
        const skew: f32 = if (it_tf == body_tf) -0.20 else 0.0;
        break :blk makeScaledSkiaFont(it_tf, itf.getSize() * scale, skew);
    } else null;

    const bold_tf = if (base_bold) |bf| bf.getTypefacePtr() else body_tf;
    const z_bi: ?Font = if (base_bi) |bif| blk: {
        const bi_tf = bif.getTypefacePtr();
        const skew: f32 = if (bi_tf == bold_tf) -0.20 else 0.0;
        break :blk makeScaledSkiaFont(bi_tf, bif.getSize() * scale, skew);
    } else null;

    uic.md_zoom_fonts = .{
        .zoom_pct = zoom_pct,
        .key_sig = key_sig,
        .h1 = z_h1,
        .h2 = z_h2,
        .h3 = z_h3,
        .title = z_title,
        .body = z_body,
        .body_bold = z_bold,
        .body_italic = z_italic,
        .body_bold_italic = z_bi,
        .mono = z_mono,
    };
    return .{
        .h1 = z_h1,
        .h2 = z_h2,
        .h3 = z_h3,
        .title = z_title,
        .body = z_body,
        .body_bold = z_bold,
        .body_italic = z_italic,
        .body_bold_italic = z_bi,
        .mono = z_mono,
        .has_true_heading_fonts = has_true_headings,
    };
}

pub fn render(uic: *Context, source: []const u8, options: MarkdownOptions) MarkdownResult {
    const blocks = lookupOrParseBlocks(uic, source);
    var result = MarkdownResult{
        .block_count = blocks.len,
    };

    const fonts = resolveMarkdownFonts(uic, options);

    const has_col_parent = (uic.stack_len > 0 and uic.stack[uic.stack_len - 1].direction == .column);
    const saved_gap: f32 = if (has_col_parent) uic.stack[uic.stack_len - 1].gap else 0.0;
    defer if (has_col_parent) {
        uic.stack[uic.stack_len - 1].gap = saved_gap;
    };

    for (blocks, 0..) |*block, block_idx| {
        if (has_col_parent and block_idx > 0) {
            const prev = blocks[block_idx - 1];
            const base_gap: f32 = if (saved_gap > 0.0) saved_gap else 8.0;
            uic.stack[uic.stack_len - 1].gap = switch (block.*) {
                .list_item => |cur_li| switch (prev) {
                    .list_item => |prev_li| if (cur_li.indent > 0)
                        4.0
                    else if (prev_li.indent > 0)
                        @max(base_gap, 10.0)
                    else
                        6.0,
                    .paragraph => @min(base_gap, 6.0),
                    else => base_gap,
                },
                .heading => @max(base_gap, 14.0),
                else => saved_gap,
            };
        }
        switch (block.*) {
            .heading => |*h| renderHeading(uic, h, fonts, options, block_idx, &result),
            .paragraph => |*p| renderParagraph(uic, p, fonts, options, block_idx, &result),
            .blockquote => |*bq| renderBlockquote(uic, bq, fonts, options, block_idx, &result),
            .list_item => |*li| renderListItem(uic, li, fonts, options, block_idx, &result),
            .code_block => |*cb| renderCodeBlock(uic, cb, fonts.mono, fonts.body, options, block_idx, &result),
            .math_block => |*mb| renderMathBlock(uic, mb, fonts.body, fonts.mono, options, block_idx, &result),
            .table => |*tbl| renderTable(uic, tbl, fonts, options, block_idx, &result),
            .image => |*img| renderImageBlock(uic, img, fonts.body, fonts.mono, options, block_idx, &result),
            .thematic_break => renderThematicBreak(uic),
        }
    }

    return result;
}

/// Strips inline Markdown formatting delimiters and decodes entities for clean TOC Outline labels.
fn plainHeadingLabelAlloc(arena: std.mem.Allocator, raw: []const u8) []const u8 {
    const spans = parseInlineSpans(arena, raw) catch return raw;
    if (spans.len == 0) return raw;
    var total: usize = 0;
    for (spans) |sp| {
        if (sp.style != .line_break and sp.style != .image) total += sp.text.len;
    }
    if (total == 0) return raw;
    const out = arena.alloc(u8, total) catch return raw;
    var pos: usize = 0;
    for (spans) |sp| {
        if (sp.style != .line_break and sp.style != .image and sp.text.len > 0) {
            @memcpy(out[pos .. pos + sp.text.len], sp.text);
            pos += sp.text.len;
        }
    }
    return out[0..pos];
}

/// Counts approximate headings and words for viewer toolbar telemetry in O(n) with zero allocations.
fn countDocumentMetrics(source: []const u8, blocks: []const Block) struct { headings: usize, words: usize } {
    var headings: usize = 0;
    for (blocks) |blk| {
        if (blk == .heading) headings += 1;
    }
    var words: usize = 0;
    var in_word = false;
    for (source) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            words += 1;
        }
    }
    return .{ .headings = headings, .words = words };
}

/// Interactive two-phase Markdown Document Viewer with toolbar, collapsible TOC outline,
/// zoom controls (`75%`-`150%`), readable prose measure, source sync, and hovered-link pill.
pub fn renderViewer(
    uic: *Context,
    widget_id_str: []const u8,
    w_override: f32,
    h_override: f32,
    source: []const u8,
    view_state: *MarkdownViewState,
    options: MarkdownViewerOptions,
) MarkdownViewerResult {
    var result = MarkdownViewerResult{};
    var scope = uic.scopedState(widget_id_str);
    defer scope.end();

    const blocks = lookupOrParseBlocks(uic, source);
    result.block_count = blocks.len;

    const total_w = @max(120.0, if (w_override > 0.0) w_override else uic.availableWidth());
    const total_h = @max(80.0, if (h_override > 0.0) h_override else uic.availableHeight());
    const toolbar_h: f32 = 34.0;
    const body_h = @max(40.0, total_h - toolbar_h);

    var outer = uic.column(.{
        .w = .pixels(total_w),
        .h = .pixels(total_h),
        .gap = 0,
        .bg_color = uic.theme.bg_panel,
    });
    defer outer.end();

    const metrics = countDocumentMetrics(source, blocks);
    const has_headings = (metrics.headings > 0);
    const compact_bar = total_w < 680.0;
    const show_width_toggle = (total_w >= 540.0);
    const zoom_pct: u32 = @intFromFloat(@round(std.math.clamp(view_state.zoom, 0.75, 1.50) * 100.0));

    // 1. Top Document Toolbar (`34pt`)
    {
        var bar = uic.row(.{
            .h = .pixels(toolbar_h),
            .padding = Padding.xy(10, 5),
            .gap = 6,
            .bg_color = uic.theme.bg_canvas,
            .border_color = uic.theme.border_subtle,
            .border_width = 1.0,
            .border_edges = .bottom_only,
        });
        defer bar.end();

        uic.badge(
            if (options.is_bound) "PIN" else "MD",
            Color.argb(42, 56, 139, 253),
            Color.rgb(121, 192, 255),
        );

        const outline_lbl = if (compact_bar) "TOC##md_toc_btn" else "Outline##md_toc_btn";
        const outline_w = @max(48.0, uic.measureTextCached(uic.font_mono, if (compact_bar) "TOC" else "Outline") + 20.0);
        const width_lbl = if (view_state.readable_width) "Readable##md_width_btn" else "Full##md_width_btn";
        const width_w: f32 = if (show_width_toggle)
            @max(58.0, uic.measureTextCached(uic.font_mono, if (view_state.readable_width) "Readable" else "Full") + 20.0)
        else
            0.0;
        const zoom_pct_str = uic.fmt("{d}%##md_zoom_reset", .{zoom_pct});
        const zoom_lbl_str = uic.fmt("{d}%", .{zoom_pct});
        const zoom_lbl_w = @max(44.0, uic.measureTextCached(uic.font_mono, zoom_lbl_str) + 14.0);
        const zoom_step_w: f32 = 24.0;
        const edit_disp = if (compact_bar) "Edit" else "Edit Source";
        const edit_lbl = if (compact_bar) "Edit##md_edit_src_btn" else "Edit Source##md_edit_src_btn";
        const edit_w = @max(48.0, uic.measureTextCached(uic.font_mono, edit_disp) + 22.0);

        const gap_px: f32 = 6.0;
        const right_w: f32 = (if (has_headings and total_w >= 480.0) outline_w + gap_px else 0.0) +
            (if (show_width_toggle) width_w + gap_px else 0.0) +
            zoom_step_w + gap_px + zoom_lbl_w + gap_px + zoom_step_w + gap_px +
            edit_w;

        const stats_str = if (total_w >= 760.0)
            uic.fmt("{d} sec · {d}w", .{ metrics.headings, metrics.words })
        else
            "";
        const stats_w: f32 = if (stats_str.len > 0) uic.measureTextCached(uic.font_mono, stats_str) + 14.0 else 0.0;
        const title_raw = if (options.is_dirty)
            uic.fmt("{s} *", .{options.title})
        else
            options.title;
        const avail_title_w = @max(40.0, uic.availableWidth() - right_w - stats_w - 18.0);
        const disp_title = root.elideTextToWidth(uic, uic.font_mono, title_raw, avail_title_w);
        uic.monoLabel(disp_title, if (options.is_dirty) Color.rgb(251, 191, 36) else uic.theme.text_primary);
        if (stats_str.len > 0) {
            uic.monoLabel(stats_str, uic.theme.text_muted);
        }

        const rem_before_right = uic.availableWidth() - right_w;
        if (rem_before_right > gap_px + 1.0) {
            uic.spacer(rem_before_right - gap_px);
        }

        if (has_headings and total_w >= 480.0) {
            if (uic.chip(outline_lbl, .{
                .w = outline_w,
                .h = 22.0,
                .active = view_state.show_outline,
                .bordered = true,
                .mono = true,
            })) {
                view_state.show_outline = !view_state.show_outline;
                uic.invalidateWindow();
            }
        }
        if (show_width_toggle) {
            if (uic.chip(width_lbl, .{
                .w = width_w,
                .h = 22.0,
                .active = view_state.readable_width,
                .bordered = true,
                .mono = true,
            })) {
                view_state.readable_width = !view_state.readable_width;
                uic.invalidateWindow();
            }
        }
        if (uic.chip("-##md_zoom_out", .{ .w = zoom_step_w, .h = 22.0, .bordered = true, .mono = true, .pad_x = 4.0 })) {
            view_state.zoom = std.math.clamp(view_state.zoom - 0.10, 0.75, 1.50);
            uic.invalidateWindow();
        }
        if (uic.chip(zoom_pct_str, .{ .w = zoom_lbl_w, .h = 22.0, .bordered = true, .mono = true, .pad_x = 4.0 })) {
            view_state.zoom = 1.0;
            uic.invalidateWindow();
        }
        if (uic.chip("+##md_zoom_in", .{ .w = zoom_step_w, .h = 22.0, .bordered = true, .mono = true, .pad_x = 4.0 })) {
            view_state.zoom = std.math.clamp(view_state.zoom + 0.10, 0.75, 1.50);
            uic.invalidateWindow();
        }
        if (uic.chip(edit_lbl, .{ .w = edit_w, .h = 22.0, .bordered = true, .mono = true })) {
            result.open_source_requested = true;
            uic.invalidateWindow();
        }
    }

    // 2. Body: Optional Left TOC Outline Rail + Centered Readable Document Surface
    const latched_outline = uic.latch(bool, view_state.show_outline and has_headings and total_w >= 480.0);
    const latched_readable = uic.latch(bool, view_state.readable_width);
    const latched_active_heading = uic.latch(usize, view_state.active_heading_block_idx);

    var body_row = uic.row(.{
        .w = .pixels(total_w),
        .h = .pixels(body_h),
        .gap = 0,
    });
    defer body_row.end();

    const outline_w: f32 = if (latched_outline) @min(220.0, total_w * 0.28) else 0.0;
    const doc_w: f32 = @max(120.0, total_w - outline_w);

    if (latched_outline) {
        var toc = uic.scrollPanel(uic.fmt("{s}_toc_scroll", .{widget_id_str}), .{
            .w = .pixels(outline_w),
            .h = .pixels(body_h),
            .padding = Padding.xy(8, 10),
            .gap = 3,
            .bg_color = uic.theme.bg_canvas,
            .border_color = uic.theme.border_subtle,
            .border_width = 1.0,
            .border_edges = .right_only,
        });
        defer toc.end();

        uic.sectionHeader("OUTLINE");
        for (blocks, 0..) |blk, b_idx| {
            switch (blk) {
                .heading => |h| {
                    if (h.level > 4) continue;
                    var hid = uic.scopedId(b_idx + 5000);
                    defer hid.end();
                    const is_sel = (b_idx == latched_active_heading);
                    const clean_lbl = plainHeadingLabelAlloc(uic.arena, h.text);
                    const item_res = uic.listItemEx(.{
                        .label = clean_lbl,
                        .selected = is_sel,
                        .height = 24.0,
                        .indent_level = @min(@as(usize, h.level -| 1), 3),
                        .mono_label = (h.level >= 3),
                        .text_color = if (is_sel)
                            Color.rgb(121, 192, 255)
                        else if (h.level == 1)
                            uic.theme.text_primary
                        else
                            uic.theme.text_muted,
                    });
                    if (item_res.clicked) {
                        view_state.pending_toc_block_idx = b_idx;
                        view_state.active_heading_block_idx = b_idx;
                        uic.invalidateWindow();
                    }
                },
                else => {},
            }
        }
    }

    // Center readable prose column (`~820pt` max measure on wide panes)
    const pad_x: f32 = if (latched_readable and doc_w > 860.0)
        @floor((doc_w - 820.0) * 0.5)
    else
        22.0;
    const pad_y: f32 = 20.0;
    const zoom = std.math.clamp(view_state.zoom, 0.75, 1.50);
    const doc_scroll_id = uic.fmt("{s}_doc_scroll", .{widget_id_str});

    // Source cursor sync (only when source cursor line changes and no TOC jump is pending)
    var target_block_idx: ?usize = view_state.pending_toc_block_idx;
    if (uic.pass == .input and target_block_idx == null and options.scroll_to_heading.len == 0 and
        view_state.sync_scroll and options.src_cursor_line > 0 and options.src_cursor_line != view_state.last_synced_src_line)
    {
        view_state.last_synced_src_line = options.src_cursor_line;
        var matched_blk: ?usize = null;
        for (blocks, 0..) |blk, b_idx| {
            const sl: u32 = switch (blk) {
                .heading => |h| h.source_line,
                .paragraph => |p| p.source_line,
                .blockquote => |bq| bq.source_line,
                .list_item => |li| li.source_line,
                .code_block => |cb| cb.source_line,
                .math_block => |mb| mb.source_line,
                .table => |tbl| tbl.source_line,
                .image => |img| img.source_line,
                .thematic_break => 0,
            };
            if (sl > 0 and sl <= options.src_cursor_line) {
                matched_blk = b_idx;
            }
        }
        if (options.src_cursor_line <= 1) {
            if (uic.platform_ctx != null) {
                const ds = uic.useState(root.ScrollState, doc_scroll_id, .{});
                ds.scroll_y = 0.0;
            }
        } else if (matched_blk) |mb| {
            target_block_idx = mb;
        }
    }

    var doc_scroll = uic.scrollPanel(doc_scroll_id, .{
        .w = .pixels(doc_w),
        .h = .pixels(body_h),
        .padding = Padding{ .left = pad_x, .right = pad_x, .top = pad_y, .bottom = pad_y + 24.0 },
        .gap = 10.0 * zoom,
        .bg_color = uic.theme.bg_panel,
    });

    if (blocks.len == 0) {
        uic.label("Empty Markdown document — switch to Edit Source to add content.", uic.theme.text_muted);
    }

    const md_res = render(uic, source, .{
        .id_salt = uic.fmt("{s}_md", .{widget_id_str}),
        .base_dir = options.base_dir,
        .scroll_to_heading = options.scroll_to_heading,
        .scroll_to_block_idx = target_block_idx,
        .search_query = options.search_query,
        .line_height = 22.0 * zoom,
        .code_line_height = 20.0 * zoom,
        .zoom_scale = zoom,
    });
    doc_scroll.end();
    const doc_rect = doc_scroll.rect;

    result.clicked_link = md_res.clicked_link;
    result.hovered_link = md_res.hovered_link;
    result.inserted_code = md_res.inserted_code;
    result.copied_code = md_res.copied_code;
    result.toggled_task_line = md_res.toggled_task_line;

    if (uic.pass == .input) {
        const ds = if (uic.platform_ctx != null)
            uic.useState(root.ScrollState, doc_scroll_id, .{})
        else
            &uic.fallback_scroll_state;
        const max_y = @max(0.0, ds.content_height - @max(1.0, body_h - pad_y * 2.0));
        if (md_res.target_scroll_y) |ty| {
            ds.scroll_y = std.math.clamp(ty, 0.0, max_y);
            view_state.pending_toc_block_idx = null;
            uic.invalidateWindow();
        } else {
            view_state.pending_toc_block_idx = null;
        }
        view_state.scroll_pct = if (max_y <= 1.0)
            100
        else
            @intCast(@min(@as(usize, 100), @as(usize, @intFromFloat(@round((ds.scroll_y / max_y) * 100.0)))));
        if (md_res.active_heading_block_idx != 0 or ds.scroll_y <= 10.0) {
            view_state.active_heading_block_idx = md_res.active_heading_block_idx;
        }

        const link_hash: u64 = if (md_res.hovered_link) |lnk| std.hash.Fnv1a_64.hash(lnk) else 0;
        if (link_hash != view_state.prev_hovered_link_hash) {
            view_state.prev_hovered_link_hash = link_hash;
            uic.markDirty(Rect.xywh(doc_rect.left, @max(doc_rect.top, doc_rect.bottom - 34.0), doc_rect.right - doc_rect.left, 34.0));
        }

        // Trackpad pinch-to-zoom (`magnify_delta`) and keyboard zoom (`Cmd+-`, `Cmd+0`)
        if (uic.isHovered(doc_rect) and @abs(uic.magnify_delta) > 0.001) {
            const factor = std.math.clamp(1.0 + uic.magnify_delta, 0.5, 2.0);
            view_state.zoom = std.math.clamp(view_state.zoom * factor, 0.75, 1.50);
            uic.invalidateWindow();
        }
        const is_target = (options.extra_focus_id != 0 and uic.focused_id == options.extra_focus_id) or uic.isHovered(doc_rect);
        if (is_target) {
            for (uic.key_events) |kev| {
                if (kev.cmd or kev.ctrl) {
                    if (kev.key == .key_minus) {
                        view_state.zoom = std.math.clamp(view_state.zoom - 0.10, 0.75, 1.50);
                        uic.invalidateWindow();
                    } else if (kev.key == .key_0) {
                        view_state.zoom = 1.0;
                        uic.invalidateWindow();
                    }
                }
            }
        }
    } else if (md_res.hovered_link) |url| {
        const pill_max_w = @max(60.0, @min(460.0, (doc_rect.right - doc_rect.left) - 28.0));
        const disp_url = root.elideTextToWidth(uic, uic.font_mono, url, pill_max_w - 16.0);
        const pill_w = @min(pill_max_w, uic.measureTextCached(uic.font_mono, disp_url) + 18.0);
        const pill_r = Rect.xywh(doc_rect.left + 12.0, doc_rect.bottom - 28.0, pill_w, 20.0);
        if (uic.shouldPaint(pill_r)) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(Color.argb(235, 20, 22, 26));
            uic.canvas.drawRoundRect(pill_r, 5.0, 5.0, uic.paint);
            uic.paint.setStyle(.stroke);
            uic.paint.setStrokeWidth(1.0);
            uic.paint.setColor(uic.theme.border_subtle);
            uic.canvas.drawRoundRect(pill_r, 5.0, 5.0, uic.paint);
            uic.paint.setStyle(.fill);
            uic.paint.setColor(Color.rgb(88, 166, 255));
            uic.drawTextCached(uic.font_mono, disp_url, pill_r.left + 9.0, pill_r.top + 14.0);
        }
    }

    return result;
}

/// Toggles `[ ]` <-> `[x]` on the given 1-based line inside a `CodeEditorBuffer` with undo checkpointing.
pub fn toggleTaskListLineInBuffer(buf: anytype, one_based_line: usize) bool {
    if (one_based_line == 0) return false;
    const line_idx = one_based_line - 1;
    if (line_idx >= buf.lineCount()) return false;
    const range = buf.lineRangeByIndex(line_idx);
    const full = buf.slice();
    if (range.end <= range.start or range.end > full.len) return false;
    const line_bytes = full[range.start..range.end];
    var i: usize = 0;
    while (i < line_bytes.len and (line_bytes[i] == ' ' or line_bytes[i] == '\t')) : (i += 1) {}
    if (i + 5 > line_bytes.len) return false;
    if ((line_bytes[i] != '-' and line_bytes[i] != '*' and line_bytes[i] != '+') or
        (line_bytes[i + 1] != ' ' and line_bytes[i + 1] != '\t'))
    {
        return false;
    }
    var j = i + 2;
    while (j < line_bytes.len and (line_bytes[j] == ' ' or line_bytes[j] == '\t')) : (j += 1) {}
    if (j + 2 >= line_bytes.len or line_bytes[j] != '[' or line_bytes[j + 2] != ']') return false;
    const mark_ch = line_bytes[j + 1];
    if (mark_ch != ' ' and mark_ch != 'x' and mark_ch != 'X') return false;
    const repl: []const u8 = if (mark_ch == ' ') "x" else " ";
    const target_offset = range.start + j + 1;
    buf.saveUndoCheckpoint();
    return buf.replaceRange(target_offset, target_offset + 1, repl);
}

/// Renders a padded, rounded message bubble containing word-wrapped inline Markdown lines
/// (such as chat prompt bubbles with `` `code` ``, **bold**, and clickable `file://` links).
pub fn renderBubble(uic: *Context, source: []const u8, opts: MarkdownBubbleOptions) MarkdownResult {
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0) return .{};

    const avail_w = @max(120.0, uic.availableWidth());
    const text_max_w = @max(80.0, avail_w - opts.pad_x * 2.0);
    const text_max_w_q: i32 = @intFromFloat(@round(text_max_w * 4.0));

    var cached_items: ?[]const BubbleLineItem = null;
    var total_content_h: f32 = 0;

    for (&uic.md_bubble_slots) |*slot| {
        if (slot.source_ptr == trimmed.ptr and slot.source_len == trimmed.len and slot.text_max_w_q == text_max_w_q and slot.items.len > 0) {
            cached_items = slot.items;
            total_content_h = slot.total_content_h;
            break;
        }
    }

    const line_items: []const BubbleLineItem = cached_items orelse blk: {
        var items: std.ArrayListUnmanaged(BubbleLineItem) = .empty;
        var line_it = std.mem.splitScalar(u8, trimmed, '\n');
        var in_fence = false;
        var fence_ch: u8 = '`';
        var fence_len: usize = 3;
        var fence_lang: root.CodeLanguage = .plain;
        var code_line_num: u32 = 0;

        while (line_it.next()) |raw_line| {
            const no_cr = std.mem.trimEnd(u8, raw_line, "\r");
            const clean_line = std.mem.trim(u8, no_cr, " \t");

            if (!in_fence and (std.mem.startsWith(u8, clean_line, "```") or std.mem.startsWith(u8, clean_line, "~~~"))) {
                fence_ch = clean_line[0];
                fence_len = 0;
                while (fence_len < clean_line.len and clean_line[fence_len] == fence_ch) : (fence_len += 1) {}
                const lang_str = std.mem.trim(u8, clean_line[fence_len..], " \t");
                fence_lang = if (lang_str.len > 0) root.CodeLanguage.fromFence(lang_str) else .zig;
                code_line_num = 0;
                in_fence = true;
                items.append(uic.arena, .{ .code_header = if (lang_str.len > 0) lang_str else "text" }) catch {};
                total_content_h += opts.line_height + 4.0;
                continue;
            }

            if (in_fence) {
                if (isClosingFence(clean_line, fence_ch, fence_len)) {
                    in_fence = false;
                    continue;
                }
                code_line_num += 1;
                items.append(uic.arena, .{
                    .code_line = .{
                        .line_num = code_line_num,
                        .text = no_cr,
                        .lang = fence_lang,
                    },
                }) catch {};
                total_content_h += opts.line_height;
                continue;
            }

            if (clean_line.len == 0) {
                if (items.items.len > 0 and items.items[items.items.len - 1] != .blank) {
                    items.append(uic.arena, .blank) catch {};
                    total_content_h += opts.blank_gap_h;
                }
                continue;
            }
            if (parseStandaloneImageLine(clean_line)) |img_spec| {
                const resolved_path = resolveMarkdownImagePath(uic.arena, img_spec.url, opts.base_dir);
                const max_img_w = @max(60.0, text_max_w - 8.0);
                const layout_sz = computeImageDisplaySize(resolved_path, img_spec.spec_width, img_spec.spec_height, max_img_w, 260.0);
                const box_h: f32 = if (layout_sz.has_image) layout_sz.disp_h + 6.0 else 38.0;
                const disp_w: f32 = if (layout_sz.has_image) layout_sz.disp_w else @min(text_max_w, 320.0);
                const disp_h: f32 = if (layout_sz.has_image) layout_sz.disp_h else 34.0;
                items.append(uic.arena, .{
                    .image = .{
                        .alt = img_spec.alt,
                        .url = img_spec.url,
                        .link_url = img_spec.link_url,
                        .resolved_path = resolved_path,
                        .disp_w = disp_w,
                        .disp_h = disp_h,
                        .box_h = box_h,
                        .has_image = layout_sz.has_image,
                    },
                }) catch {};
                total_content_h += box_h;
                continue;
            }
            const spans = parseInlineSpans(uic.arena, clean_line) catch continue;
            const wlines = wrapInlineSpansEx(uic, spans, uic.font_body, uic.font_mono, text_max_w, opts.base_dir);
            for (wlines) |wl| {
                items.append(uic.arena, .{ .wrapped = wl }) catch {};
                total_content_h += opts.line_height;
            }
        }
        while (items.items.len > 0 and items.items[items.items.len - 1] == .blank) {
            _ = items.pop();
            total_content_h = @max(0.0, total_content_h - opts.blank_gap_h);
        }
        const slice = items.items;
        if (slice.len > 0) {
            const slot_idx = uic.md_bubble_next % @as(u8, @intCast(uic.md_bubble_slots.len));
            uic.md_bubble_next +%= 1;
            uic.md_bubble_slots[slot_idx] = .{
                .source_ptr = trimmed.ptr,
                .source_len = trimmed.len,
                .text_max_w_q = text_max_w_q,
                .items = slice,
                .total_content_h = total_content_h,
            };
        }
        break :blk slice;
    };

    if (line_items.len == 0) return .{};

    const bubble_h: f32 = total_content_h + opts.pad_y * 2.0;
    const r = uic.nextRect(0, bubble_h);
    if (!uic.isRectInViewport(r)) return .{ .block_count = 1 };

    if (uic.shouldPaint(r)) {
        uic.paint.setStyle(.fill);
        uic.paint.setColor(opts.bg_color);
        uic.canvas.drawRoundRect(r, opts.corner_radius, opts.corner_radius, uic.paint);

        if (opts.border_width > 0.0 and opts.border_color != Color.transparent) {
            uic.paint.setStyle(.stroke);
            uic.paint.setStrokeWidth(opts.border_width);
            uic.paint.setColor(opts.border_color);
            uic.canvas.drawRoundRect(r, opts.corner_radius, opts.corner_radius, uic.paint);
        }

        if (opts.left_accent_width > 0.0 and opts.left_accent_color != Color.transparent) {
            uic.paint.setStyle(.fill);
            uic.paint.setColor(opts.left_accent_color);
            uic.canvas.drawRoundRect(
                Rect.xywh(r.left, r.top + 3.0, opts.left_accent_width, @max(1.0, (r.bottom - r.top) - 6.0)),
                opts.left_accent_width * 0.5,
                opts.left_accent_width * 0.5,
                uic.paint,
            );
        }
    }

    const md_opts = MarkdownOptions{
        .line_height = opts.line_height,
        .id_salt = opts.id_salt,
        .base_dir = opts.base_dir,
    };
    var md_res = MarkdownResult{ .block_count = 1 };
    const fg = opts.text_color orelse uic.theme.text_primary;
    const vp = uic.activeViewportY();

    var cur_y: f32 = r.top + opts.pad_y;
    for (line_items, 0..) |item, line_idx| {
        switch (item) {
            .blank => {
                cur_y += opts.blank_gap_h;
            },
            .image => |img_item| {
                if (cur_y + img_item.box_h >= vp.top and cur_y <= vp.bottom) {
                    const img_r = Rect.xywh(r.left + opts.pad_x, cur_y + 2.0, img_item.disp_w, img_item.disp_h);
                    const click_target = if (img_item.link_url.len > 0)
                        img_item.link_url
                    else if (img_item.resolved_path.len > 0)
                        img_item.resolved_path
                    else
                        img_item.url;
                    const img_wid = uic.resolveIdAndLabel(uic.fmt("{s}_bimg_{d}", .{ opts.id_salt, line_idx })).wid;
                    const clicked = if (click_target.len > 0) uic.trackInteraction(img_wid, img_r, img_r) else false;
                    const hovered = (click_target.len > 0 and uic.hot_id == img_wid);
                    if (hovered) {
                        md_res.hovered_link = click_target;
                        uic.setCursor(.pointing_hand);
                    }
                    if (clicked) {
                        md_res.clicked_link = click_target;
                        uic.invalidateWindow();
                    }
                    if (uic.shouldPaint(img_r)) {
                        if (img_item.has_image) {
                            _ = root.drawMarkdownImage(uic, img_r, img_item.resolved_path, "", 5.0);
                            if (hovered) {
                                uic.paint.setStyle(.stroke);
                                uic.paint.setStrokeWidth(1.0);
                                uic.paint.setColor(uic.theme.accent);
                                uic.canvas.drawRoundRect(img_r, 5.0, 5.0, uic.paint);
                            }
                        } else {
                            drawFallbackImageCard(uic, img_r, img_item.alt, img_item.url, hovered, uic.font_body, uic.font_mono);
                        }
                    }
                }
                cur_y += img_item.box_h;
            },
            .wrapped => |wl| {
                if (cur_y + opts.line_height >= vp.top and cur_y <= vp.bottom) {
                    drawWrappedLine(
                        uic,
                        wl,
                        r.left + opts.pad_x,
                        cur_y,
                        opts.line_height,
                        fg,
                        false,
                        uic.font_body,
                        uic.font_mono,
                        md_opts,
                        0,
                        line_idx,
                        &md_res,
                    );
                }
                cur_y += opts.line_height;
            },
            .code_header => |lang_lbl| {
                const hdr_h = opts.line_height + 4.0;
                if (cur_y + hdr_h >= vp.top and cur_y <= vp.bottom) {
                    const hdr_r = Rect.xywh(r.left + opts.pad_x, cur_y + 1.0, text_max_w, hdr_h - 1.0);
                    if (uic.shouldPaint(hdr_r)) {
                        uic.paint.setStyle(.fill);
                        uic.paint.setColor(Color.rgb(29, 30, 33));
                        uic.canvas.drawRoundRect(hdr_r, 5.0, 5.0, uic.paint);
                        uic.canvas.drawRect(Rect.xywh(hdr_r.left, hdr_r.bottom - 5.0, text_max_w, 5.0), uic.paint);
                        uic.paint.setColor(uic.theme.accent_hover);
                        uic.canvas.drawCircle(hdr_r.left + 10.0, cur_y + hdr_h * 0.5, 3.0, uic.paint);
                        uic.paint.setColor(uic.theme.text_primary);
                        uic.drawTextCached(uic.font_mono, lang_lbl, hdr_r.left + 18.0, cur_y + hdr_h * 0.72);
                    }
                }
                cur_y += hdr_h;
            },
            .code_line => |cl| {
                if (cur_y + opts.line_height >= vp.top and cur_y <= vp.bottom) {
                    const row_r = Rect.xywh(r.left + opts.pad_x, cur_y, text_max_w, opts.line_height);
                    if (uic.shouldPaint(row_r)) {
                        uic.paint.setStyle(.fill);
                        uic.paint.setColor(Color.rgb(16, 17, 19));
                        uic.canvas.drawRect(row_r, uic.paint);

                        const by = cur_y + opts.line_height * 0.74;
                        const num_str = uic.fmt("{d:>2}", .{cl.line_num});
                        uic.paint.setColor(Color.rgb(108, 112, 120));
                        uic.drawTextCached(uic.font_mono, num_str, row_r.left + 8.0, by);

                        const code_x = row_r.left + 32.0;
                        const clip_r = Rect.ltrb(code_x - 2.0, cur_y, row_r.right - 4.0, cur_y + opts.line_height);
                        const save_cnt = uic.canvas.save();
                        uic.canvas.clipRect(clip_r, .intersect, false);
                        if (cl.lang != .plain) {
                            root.drawSyntaxHighlightedLine(uic, uic.font_mono, cl.text, code_x, by, cl.lang);
                        } else {
                            uic.paint.setStyle(.fill);
                            uic.paint.setColor(uic.theme.text_primary);
                            uic.drawTextCached(uic.font_mono, cl.text, code_x, by);
                        }
                        uic.canvas.restoreToCount(save_cnt);
                    }
                }
                cur_y += opts.line_height;
            },
        }
    }

    return md_res;
}

// ============================================================================
// Block-Level Markdown Parser
// ============================================================================

pub fn parseBlocks(arena: std.mem.Allocator, source: []const u8) ![]Block {
    var blocks: std.ArrayListUnmanaged(Block) = .empty;
    var lines_list: std.ArrayListUnmanaged([]const u8) = .empty;
    try lines_list.ensureTotalCapacity(arena, @max(16, source.len / 48));
    try blocks.ensureTotalCapacity(arena, @max(16, source.len / 96));

    var line_it = std.mem.splitScalar(u8, source, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        try lines_list.append(arena, line);
    }

    const lines = lines_list.items;
    var i: usize = 0;

    while (i < lines.len) {
        const start_line_1based: u32 = @intCast(i + 1);
        const line = lines[i];
        const trimmed = std.mem.trim(u8, line, " \t");

        // 1. Skip blank lines
        if (trimmed.len == 0) {
            i += 1;
            continue;
        }

        // 2. Fenced Code Block (``` or ~~~)
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            const fence_ch = trimmed[0];
            var fence_len: usize = 0;
            while (fence_len < trimmed.len and trimmed[fence_len] == fence_ch) : (fence_len += 1) {}
            const lang = std.mem.trim(u8, trimmed[fence_len..], " \t");
            var fence_indent: usize = 0;
            while (fence_indent < line.len and line[fence_indent] == ' ') : (fence_indent += 1) {}
            i += 1;
            var code_lines: std.ArrayListUnmanaged([]const u8) = .empty;
            while (i < lines.len) {
                const candidate = std.mem.trim(u8, lines[i], " \t");
                if (isClosingFence(candidate, fence_ch, fence_len)) {
                    i += 1;
                    break;
                }
                var strip_n: usize = 0;
                while (strip_n < fence_indent and strip_n < lines[i].len and lines[i][strip_n] == ' ') : (strip_n += 1) {}
                try code_lines.append(arena, lines[i][strip_n..]);
                i += 1;
            }
            try blocks.append(arena, .{
                .code_block = .{
                    .language = lang,
                    .lines = code_lines.items,
                    .source_line = start_line_1based,
                },
            });
            continue;
        }

        // 2b. Display Math Block ($$ ... $$ or \[ ... \])
        if (std.mem.startsWith(u8, trimmed, "$$") or std.mem.startsWith(u8, trimmed, "\\[")) {
            const close_delim: []const u8 = if (std.mem.startsWith(u8, trimmed, "$$")) "$$" else "\\]";
            const after_open = std.mem.trim(u8, trimmed[2..], " \t");
            var raw_math_joined: []const u8 = "";
            if (after_open.len >= close_delim.len and std.mem.endsWith(u8, after_open, close_delim)) {
                raw_math_joined = std.mem.trim(u8, after_open[0 .. after_open.len - close_delim.len], " \t");
                i += 1;
            } else {
                i += 1;
                var math_parts: std.ArrayListUnmanaged([]const u8) = .empty;
                if (after_open.len > 0) {
                    try math_parts.append(arena, after_open);
                }
                while (i < lines.len) {
                    const m_trimmed = std.mem.trim(u8, lines[i], " \t");
                    if (std.mem.endsWith(u8, m_trimmed, close_delim)) {
                        const before_close = std.mem.trim(u8, m_trimmed[0 .. m_trimmed.len - close_delim.len], " \t");
                        if (before_close.len > 0) {
                            try math_parts.append(arena, before_close);
                        }
                        i += 1;
                        break;
                    }
                    if (m_trimmed.len > 0) {
                        try math_parts.append(arena, m_trimmed);
                    }
                    i += 1;
                }
                raw_math_joined = try joinWithSpaces(arena, math_parts.items);
            }
            if (raw_math_joined.len > 0) {
                var fmt_lines: std.ArrayListUnmanaged([]const u8) = .empty;
                var row_it = std.mem.splitSequence(u8, raw_math_joined, "\\\\");
                while (row_it.next()) |raw_row| {
                    const clean_row = std.mem.trim(u8, raw_row, " \t");
                    if (clean_row.len == 0) continue;
                    const formatted = try formatLatexMath(arena, clean_row);
                    if (formatted.len > 0) {
                        try fmt_lines.append(arena, formatted);
                    }
                }
                if (fmt_lines.items.len > 0) {
                    try blocks.append(arena, .{
                        .math_block = .{
                            .raw_latex = raw_math_joined,
                            .formatted_lines = fmt_lines.items,
                            .source_line = start_line_1based,
                        },
                    });
                }
            }
            continue;
        }

        // 3. ATX Heading (# to ######)
        if (parseHeadingLine(trimmed)) |h| {
            try blocks.append(arena, .{
                .heading = .{
                    .level = h.level,
                    .text = h.text,
                    .source_line = start_line_1based,
                },
            });
            i += 1;
            continue;
        }

        // 4. Thematic Break (---, ***, ___)
        if (isThematicBreak(trimmed)) {
            try blocks.append(arena, .thematic_break);
            i += 1;
            continue;
        }

        // 5. Pipe Table (| Header | ... followed by | --- | ... OR consecutive | Row | lines)
        if (isTableRow(trimmed) and i + 1 < lines.len and (isTableSeparatorRow(std.mem.trim(u8, lines[i + 1], " \t")) or isTableRow(std.mem.trim(u8, lines[i + 1], " \t")))) {
            const has_sep = isTableSeparatorRow(std.mem.trim(u8, lines[i + 1], " \t"));
            const headers = try parseTableCells(arena, trimmed);
            const alignments = if (has_sep)
                try parseTableAlignments(arena, std.mem.trim(u8, lines[i + 1], " \t"), headers.len)
            else blk: {
                const aligns = try arena.alloc(TableAlign, headers.len);
                @memset(aligns, .left);
                break :blk aligns;
            };
            i += if (has_sep) 2 else 1;

            var table_rows: std.ArrayListUnmanaged([]const []const u8) = .empty;
            var is_header_list: std.ArrayListUnmanaged(bool) = .empty;
            while (i < lines.len) {
                const row_trimmed = std.mem.trim(u8, lines[i], " \t");
                if (!isTableRow(row_trimmed)) break;
                if (isTableSeparatorRow(row_trimmed)) {
                    i += 1;
                    continue;
                }

                var is_hdr = false;
                if (i + 1 < lines.len and isTableSeparatorRow(std.mem.trim(u8, lines[i + 1], " \t"))) {
                    is_hdr = true;
                }

                const cells = try parseTableCells(arena, row_trimmed);
                try table_rows.append(arena, cells);
                try is_header_list.append(arena, is_hdr);
                i += if (is_hdr) 2 else 1;
            }

            try blocks.append(arena, .{
                .table = .{
                    .headers = headers,
                    .alignments = alignments,
                    .rows = table_rows.items,
                    .is_header_row = is_header_list.items,
                    .source_line = start_line_1based,
                },
            });
            continue;
        }

        // 6. Blockquote / Callout Alert (> ...)
        if (std.mem.startsWith(u8, trimmed, ">")) {
            var raw_items: std.ArrayListUnmanaged([]const u8) = .empty;
            var callout: ?CalloutKind = null;

            while (i < lines.len) {
                const cur_line = lines[i];
                var lead_idx: usize = 0;
                while (lead_idx < cur_line.len and (cur_line[lead_idx] == ' ' or cur_line[lead_idx] == '\t')) {
                    lead_idx += 1;
                }
                if (lead_idx >= cur_line.len or cur_line[lead_idx] != '>') break;

                // Content after '>'
                var after_gt = cur_line[lead_idx + 1 ..];
                if (after_gt.len > 0 and (after_gt[0] == ' ' or after_gt[0] == '\t')) {
                    after_gt = after_gt[1..];
                }

                // Check for Callout header (e.g. > [!TIP], > [!NOTE]) on the first line
                const trimmed_content = std.mem.trim(u8, after_gt, " \t\r");
                if (raw_items.items.len == 0 and callout == null) {
                    if (parseCalloutTag(trimmed_content)) |parsed_callout| {
                        callout = parsed_callout.kind;
                        if (parsed_callout.remainder.len > 0) {
                            try raw_items.append(arena, parsed_callout.remainder);
                        }
                        i += 1;
                        continue;
                    }
                }

                const no_cr = if (after_gt.len > 0 and after_gt[after_gt.len - 1] == '\r')
                    after_gt[0 .. after_gt.len - 1]
                else
                    after_gt;
                try raw_items.append(arena, no_cr);
                i += 1;
            }

            var quote_lines: std.ArrayListUnmanaged([]const u8) = .empty;
            var cur_buf: ?[]const u8 = null;

            for (raw_items.items) |raw_item| {
                const item_trimmed = std.mem.trim(u8, raw_item, " \t");
                if (item_trimmed.len == 0) {
                    if (cur_buf) |cb| {
                        const trimmed_cb = if (cb.len >= 1 and cb[cb.len - 1] == '\\')
                            cb[0 .. cb.len - 1]
                        else
                            std.mem.trimEnd(u8, cb, " ");
                        try quote_lines.append(arena, trimmed_cb);
                        cur_buf = null;
                    }
                    try quote_lines.append(arena, "");
                    continue;
                }

                const is_list = (parseListItemLine(item_trimmed) != null);
                const is_heading = (parseHeadingLine(item_trimmed) != null);
                const is_img = (parseStandaloneImageLine(item_trimmed) != null);

                if (cur_buf) |cb| {
                    const prev_hard_break = (cb.len >= 2 and cb[cb.len - 1] == ' ' and cb[cb.len - 2] == ' ') or
                        (cb.len >= 1 and cb[cb.len - 1] == '\\');

                    if (is_list or is_heading or is_img or prev_hard_break) {
                        const trimmed_cb = if (cb.len >= 1 and cb[cb.len - 1] == '\\')
                            cb[0 .. cb.len - 1]
                        else
                            std.mem.trimEnd(u8, cb, " ");
                        try quote_lines.append(arena, trimmed_cb);
                        cur_buf = raw_item;
                    } else {
                        const joined = try std.fmt.allocPrint(arena, "{s} {s}", .{ std.mem.trimEnd(u8, cb, " \t"), item_trimmed });
                        cur_buf = joined;
                    }
                } else {
                    cur_buf = raw_item;
                }
            }

            if (cur_buf) |cb| {
                const trimmed_cb = if (cb.len >= 1 and cb[cb.len - 1] == '\\')
                    cb[0 .. cb.len - 1]
                else
                    std.mem.trimEnd(u8, cb, " ");
                try quote_lines.append(arena, trimmed_cb);
            }

            try blocks.append(arena, .{
                .blockquote = .{
                    .callout = callout,
                    .lines = quote_lines.items,
                    .source_line = start_line_1based,
                },
            });
            continue;
        }

        // 7. List Item (-, *, +, 1., - [ ], - [x])
        if (parseListItemLine(line)) |li| {
            i += 1;
            // Fast path: check if next line is an indented or lazy continuation line before allocating `item_parts`
            var item_parts: std.ArrayListUnmanaged([]const u8) = .empty;
            while (i < lines.len) {
                const next_line = lines[i];
                const next_trimmed = std.mem.trim(u8, next_line, " \t");
                if (next_trimmed.len == 0) break;
                if (std.mem.startsWith(u8, next_trimmed, "```") or std.mem.startsWith(u8, next_trimmed, "~~~")) break;
                if (std.mem.startsWith(u8, next_trimmed, "$$") or std.mem.startsWith(u8, next_trimmed, "\\[")) break;
                if (parseHeadingLine(next_trimmed) != null) break;
                if (isThematicBreak(next_trimmed)) break;
                if (std.mem.startsWith(u8, next_trimmed, ">")) break;
                if (parseListItemLine(next_line) != null) break;
                if (isTableRow(next_trimmed)) break;
                if (parseStandaloneImageLine(next_trimmed) != null) break;

                if (item_parts.items.len == 0 and li.text.len > 0) {
                    try item_parts.append(arena, li.text);
                }
                try item_parts.append(arena, next_trimmed);
                i += 1;
            }
            const joined_item = if (item_parts.items.len == 0) li.text else try joinWithSpaces(arena, item_parts.items);
            try blocks.append(arena, .{
                .list_item = .{
                    .indent = li.indent,
                    .marker = li.marker,
                    .text = joined_item,
                    .source_line = start_line_1based,
                },
            });
            continue;
        }

        // 7b. Standalone Image Block (`![alt](url)`, `[![alt](img)](link)`, `<img src="...">`)
        if (parseStandaloneImageLine(trimmed)) |img_spec| {
            try blocks.append(arena, .{
                .image = .{
                    .alt = img_spec.alt,
                    .url = img_spec.url,
                    .title = img_spec.title,
                    .link_url = img_spec.link_url,
                    .spec_width = img_spec.spec_width,
                    .spec_height = img_spec.spec_height,
                    .source_line = start_line_1based,
                },
            });
            i += 1;
            continue;
        }

        // 8. Paragraph or Setext Heading (`===` / `---`)
        const first_para_line = trimmed;
        i += 1;
        if (i < lines.len) {
            const next_trimmed = std.mem.trim(u8, lines[i], " \t");
            if (parseSetextUnderline(next_trimmed)) |setext_lvl| {
                try blocks.append(arena, .{
                    .heading = .{
                        .level = setext_lvl,
                        .text = first_para_line,
                        .source_line = start_line_1based,
                    },
                });
                i += 1;
                continue;
            }
        }
        var para_parts: std.ArrayListUnmanaged([]const u8) = .empty;
        while (i < lines.len) {
            const p_line = lines[i];
            const p_trimmed = std.mem.trim(u8, p_line, " \t");
            if (p_trimmed.len == 0) break;
            if (std.mem.startsWith(u8, p_trimmed, "```") or std.mem.startsWith(u8, p_trimmed, "~~~")) break;
            if (std.mem.startsWith(u8, p_trimmed, "$$") or std.mem.startsWith(u8, p_trimmed, "\\[")) break;
            if (parseHeadingLine(p_trimmed) != null) break;
            if (isThematicBreak(p_trimmed)) break;
            if (std.mem.startsWith(u8, p_trimmed, ">")) break;
            if (parseListItemLine(p_line) != null) break;
            if (isTableRow(p_trimmed) and i + 1 < lines.len and isTableSeparatorRow(std.mem.trim(u8, lines[i + 1], " \t"))) break;
            if (parseStandaloneImageLine(p_trimmed) != null) break;

            if (para_parts.items.len == 0) {
                try para_parts.append(arena, first_para_line);
            }
            try para_parts.append(arena, p_trimmed);
            i += 1;
        }

        const para_text = if (para_parts.items.len == 0) first_para_line else try joinWithSpaces(arena, para_parts.items);
        if (para_text.len > 0) {
            try blocks.append(arena, .{
                .paragraph = .{
                    .text = para_text,
                    .source_line = start_line_1based,
                },
            });
        }
    }

    return blocks.items;
}

fn parseSetextUnderline(trimmed: []const u8) ?u8 {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '=' and ch != '-') return null;
    for (trimmed) |c_byte| {
        if (c_byte != ch) return null;
    }
    return if (ch == '=') 1 else 2;
}

fn isClosingFence(candidate: []const u8, fence_ch: u8, min_len: usize) bool {
    if (candidate.len < min_len) return false;
    var count: usize = 0;
    while (count < candidate.len and candidate[count] == fence_ch) : (count += 1) {}
    if (count < min_len) return false;
    const rest = std.mem.trim(u8, candidate[count..], " \t\r");
    return rest.len == 0;
}

fn inferUntaggedCodeLanguage(lines: []const []const u8) root.CodeLanguage {
    for (lines) |raw_line| {
        const t = std.mem.trimStart(u8, raw_line, " \t");
        if (std.mem.startsWith(u8, t, "module ") or
            std.mem.startsWith(u8, t, "endmodule") or
            std.mem.startsWith(u8, t, "package ") or
            std.mem.startsWith(u8, t, "endpackage") or
            std.mem.startsWith(u8, t, "always_ff") or
            std.mem.startsWith(u8, t, "always_comb") or
            std.mem.startsWith(u8, t, "always_latch") or
            std.mem.startsWith(u8, t, "logic ") or
            std.mem.startsWith(u8, t, "assign ") or
            std.mem.indexOf(u8, t, "$display(") != null or
            std.mem.indexOf(u8, t, "$finish") != null)
        {
            return .systemverilog;
        }
    }
    return .zig;
}

fn parseHeadingLine(trimmed: []const u8) ?struct { level: u8, text: []const u8 } {
    var hashes: u8 = 0;
    while (hashes < trimmed.len and hashes < 6 and trimmed[hashes] == '#') {
        hashes += 1;
    }
    if (hashes == 0 or hashes >= trimmed.len) return null;
    if (trimmed[hashes] != ' ' and trimmed[hashes] != '\t') return null;
    const text = std.mem.trim(u8, trimmed[hashes..], " \t#");
    if (text.len == 0) return null;
    return .{ .level = @min(hashes, 6), .text = text };
}

fn normalizeSlugBuf(input: []const u8, out_buf: *[192]u8) []const u8 {
    var len: usize = 0;
    var prev_dash = true;
    for (input) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            if (len < out_buf.len) {
                out_buf[len] = std.ascii.toLower(ch);
                len += 1;
            }
            prev_dash = false;
        } else if ((ch == ' ' or ch == '-' or ch == '_') and !prev_dash) {
            if (len < out_buf.len) {
                out_buf[len] = '-';
                len += 1;
            }
            prev_dash = true;
        }
    }
    while (len > 0 and out_buf[len - 1] == '-') {
        len -= 1;
    }
    return out_buf[0..len];
}

/// Checks whether a Markdown heading title (`heading_text`) matches a target heading title or `#anchor` slug.
pub fn headingMatchesSlug(heading_text: []const u8, target: []const u8) bool {
    const clean_target = std.mem.trim(u8, target, " \t\r\n#");
    const clean_heading = std.mem.trim(u8, heading_text, " \t\r\n#");
    if (clean_target.len == 0 or clean_heading.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(clean_heading, clean_target)) return true;

    var h_buf: [192]u8 = undefined;
    var t_buf: [192]u8 = undefined;
    const h_slug = normalizeSlugBuf(clean_heading, &h_buf);
    const t_slug = normalizeSlugBuf(clean_target, &t_buf);
    if (h_slug.len == 0 or t_slug.len == 0) return false;
    return std.mem.eql(u8, h_slug, t_slug);
}

/// Finds the 1-based line number of the first ATX heading in `source` matching `target_slug_or_title`
/// (skipping lines inside fenced code blocks).
pub fn findHeadingLine(source: []const u8, target_slug_or_title: []const u8) ?usize {
    const clean_target = std.mem.trim(u8, target_slug_or_title, " \t\r\n#");
    if (clean_target.len == 0) return null;

    var in_fence = false;
    var fence_prefix: [3]u8 = .{ '`', '`', '`' };
    var line_it = std.mem.splitScalar(u8, source, '\n');
    var line_num: usize = 1;
    while (line_it.next()) |raw_line| : (line_num += 1) {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            if (!in_fence) {
                in_fence = true;
                @memcpy(&fence_prefix, trimmed[0..3]);
            } else if (std.mem.startsWith(u8, trimmed, &fence_prefix)) {
                in_fence = false;
            }
            continue;
        }
        if (in_fence) continue;
        if (parseHeadingLine(trimmed)) |h| {
            if (headingMatchesSlug(h.text, clean_target)) return line_num;
        }
    }
    return null;
}

fn isThematicBreak(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const ch = trimmed[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    var count: usize = 0;
    for (trimmed) |c_byte| {
        if (c_byte == ch) {
            count += 1;
        } else if (c_byte != ' ' and c_byte != '\t') {
            return false;
        }
    }
    return count >= 3;
}

fn parseCalloutTag(text: []const u8) ?struct { kind: CalloutKind, remainder: []const u8 } {
    const tags = [_]struct { prefix: []const u8, kind: CalloutKind }{
        .{ .prefix = "[!NOTE]", .kind = .note },
        .{ .prefix = "[!TIP]", .kind = .tip },
        .{ .prefix = "[!IMPORTANT]", .kind = .important },
        .{ .prefix = "[!WARNING]", .kind = .warning },
        .{ .prefix = "[!CAUTION]", .kind = .caution },
    };
    for (tags) |t| {
        if (std.ascii.startsWithIgnoreCase(text, t.prefix)) {
            const rem = std.mem.trim(u8, text[t.prefix.len..], " \t");
            return .{ .kind = t.kind, .remainder = rem };
        }
    }
    return null;
}

fn parseListItemLine(raw_line: []const u8) ?struct { indent: u8, marker: ListMarker, text: []const u8 } {
    var spaces: usize = 0;
    var visual_cols: usize = 0;
    while (spaces < raw_line.len and (raw_line[spaces] == ' ' or raw_line[spaces] == '\t')) {
        visual_cols += if (raw_line[spaces] == '\t') 4 else 1;
        spaces += 1;
    }
    const indent: u8 = if (visual_cols < 2)
        0
    else if (visual_cols <= 4)
        1
    else if (visual_cols <= 8)
        2
    else if (visual_cols <= 12)
        3
    else
        4;
    const rest = raw_line[spaces..];
    if (rest.len < 2) return null;

    // Unordered or Task list (-, *, +)
    if ((rest[0] == '-' or rest[0] == '*' or rest[0] == '+') and (rest[1] == ' ' or rest[1] == '\t')) {
        const after_bullet = std.mem.trimStart(u8, rest[2..], " \t");
        if (after_bullet.len >= 3 and after_bullet[0] == '[' and after_bullet[2] == ']') {
            const check_ch = after_bullet[1];
            if (check_ch == ' ' or check_ch == 'x' or check_ch == 'X') {
                const task_text = std.mem.trim(u8, after_bullet[3..], " \t");
                return .{
                    .indent = indent,
                    .marker = .{ .task = (check_ch == 'x' or check_ch == 'X') },
                    .text = task_text,
                };
            }
        }
        return .{
            .indent = indent,
            .marker = .bullet,
            .text = std.mem.trim(u8, after_bullet, " \t"),
        };
    }

    // Ordered list (1. , 2. , etc.)
    var digit_end: usize = 0;
    while (digit_end < rest.len and std.ascii.isDigit(rest[digit_end])) {
        digit_end += 1;
    }
    if (digit_end > 0 and digit_end + 1 < rest.len and (rest[digit_end] == '.' or rest[digit_end] == ')') and (rest[digit_end + 1] == ' ' or rest[digit_end + 1] == '\t')) {
        const num = std.fmt.parseInt(u32, rest[0..digit_end], 10) catch 1;
        const item_text = std.mem.trim(u8, rest[digit_end + 2 ..], " \t");
        return .{
            .indent = indent,
            .marker = .{ .ordered = num },
            .text = item_text,
        };
    }

    return null;
}

fn isTableRow(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    return trimmed[0] == '|' and std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null;
}

fn isTableSeparatorRow(trimmed: []const u8) bool {
    if (!isTableRow(trimmed)) return false;
    var has_dash = false;
    for (trimmed) |ch| {
        switch (ch) {
            '-' => has_dash = true,
            '|', ':', ' ', '\t' => {},
            else => return false,
        }
    }
    return has_dash;
}

fn unescapeTablePipe(arena: std.mem.Allocator, cell: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, cell, "\\|") == null) return cell;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < cell.len) {
        if (cell[i] == '\\' and i + 1 < cell.len and cell[i + 1] == '|') {
            try out.append(arena, '|');
            i += 2;
        } else {
            try out.append(arena, cell[i]);
            i += 1;
        }
    }
    return out.items;
}

fn parseTableCells(arena: std.mem.Allocator, trimmed: []const u8) ![]const []const u8 {
    var inner = trimmed;
    if (std.mem.startsWith(u8, inner, "|")) inner = inner[1..];
    if (std.mem.endsWith(u8, inner, "|") and (inner.len < 2 or inner[inner.len - 2] != '\\')) {
        inner = inner[0 .. inner.len - 1];
    }

    var cells: std.ArrayListUnmanaged([]const u8) = .empty;
    var cell_start: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            i += 2;
            continue;
        }
        if (inner[i] == '`') {
            var tick_len: usize = 1;
            while (i + tick_len < inner.len and inner[i + tick_len] == '`') : (tick_len += 1) {}
            if (findBacktickRun(inner, i + tick_len, tick_len)) |close_tick| {
                i = close_tick + tick_len;
                continue;
            }
            i += tick_len;
            continue;
        }
        if (inner[i] == '|') {
            const raw_cell = std.mem.trim(u8, inner[cell_start..i], " \t");
            try cells.append(arena, try unescapeTablePipe(arena, raw_cell));
            cell_start = i + 1;
        }
        i += 1;
    }
    const last_cell = std.mem.trim(u8, inner[cell_start..], " \t");
    try cells.append(arena, try unescapeTablePipe(arena, last_cell));
    return cells.items;
}

fn parseTableAlignments(arena: std.mem.Allocator, sep_row: []const u8, expected_cols: usize) ![]const TableAlign {
    const raw_cells = try parseTableCells(arena, sep_row);
    var aligns = try arena.alloc(TableAlign, @max(expected_cols, raw_cells.len));
    for (0..aligns.len) |col_idx| {
        if (col_idx < raw_cells.len) {
            const cell = raw_cells[col_idx];
            const left_colon = std.mem.startsWith(u8, cell, ":");
            const right_colon = std.mem.endsWith(u8, cell, ":");
            aligns[col_idx] = if (left_colon and right_colon)
                .center
            else if (right_colon)
                .right
            else
                .left;
        } else {
            aligns[col_idx] = .left;
        }
    }
    return aligns;
}

fn joinWithSpaces(arena: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    if (parts.len == 0) return "";
    if (parts.len == 1) return parts[0];
    var total_len: usize = 0;
    for (parts, 0..) |p, idx| {
        total_len += p.len;
        if (idx + 1 < parts.len) total_len += 1;
    }
    var buf = try arena.alloc(u8, total_len);
    var pos: usize = 0;
    for (parts, 0..) |p, idx| {
        @memcpy(buf[pos .. pos + p.len], p);
        pos += p.len;
        if (idx + 1 < parts.len) {
            buf[pos] = ' ';
            pos += 1;
        }
    }
    return buf;
}

// ============================================================================
// Inline Span Parser (`**bold**`, `*italic*`, `` `code` ``, `[link](url)`, `~~strike~~`)
// ============================================================================

pub fn parseInlineSpans(arena: std.mem.Allocator, text: []const u8) ![]const InlineSpan {
    var spans: std.ArrayListUnmanaged(InlineSpan) = .empty;
    try parseInlineSpansInto(arena, text, .plain, &spans);
    return spans.items;
}

fn appendOrCoalesceSpan(
    arena: std.mem.Allocator,
    spans: *std.ArrayListUnmanaged(InlineSpan),
    new_span: InlineSpan,
) !void {
    if (new_span.text.len == 0 and new_span.style != .line_break) return;
    if (new_span.style != .code and
        new_span.style != .kbd and
        new_span.style != .link and
        new_span.style != .image and
        new_span.style != .line_break and
        spans.items.len > 0)
    {
        const last = &spans.items[spans.items.len - 1];
        if (last.style == new_span.style and last.link_url.len == 0 and last.image_url.len == 0) {
            const combined = try arena.alloc(u8, last.text.len + new_span.text.len);
            @memcpy(combined[0..last.text.len], last.text);
            @memcpy(combined[last.text.len..], new_span.text);
            last.text = combined;
            return;
        }
    }
    try spans.append(arena, new_span);
}

fn matchHtmlEntity(text: []const u8, amp_pos: usize) ?struct { repl: []const u8, end_pos: usize } {
    if (amp_pos >= text.len or text[amp_pos] != '&') return null;
    const max_end = @min(text.len, amp_pos + 12);
    const semi = std.mem.indexOfScalarPos(u8, text[0..max_end], amp_pos + 1, ';') orelse return null;
    const name = text[amp_pos + 1 .. semi];
    const entries = [_]struct { name: []const u8, repl: []const u8 }{
        .{ .name = "amp", .repl = "&" },
        .{ .name = "lt", .repl = "<" },
        .{ .name = "gt", .repl = ">" },
        .{ .name = "quot", .repl = "\"" },
        .{ .name = "#39", .repl = "'" },
        .{ .name = "apos", .repl = "'" },
        .{ .name = "nbsp", .repl = " " },
        .{ .name = "mdash", .repl = "—" },
        .{ .name = "ndash", .repl = "–" },
        .{ .name = "rarr", .repl = "→" },
        .{ .name = "larr", .repl = "←" },
        .{ .name = "harr", .repl = "↔" },
        .{ .name = "times", .repl = "×" },
        .{ .name = "copy", .repl = "©" },
        .{ .name = "hellip", .repl = "…" },
    };
    for (entries) |e| {
        if (std.mem.eql(u8, name, e.name)) {
            return .{ .repl = e.repl, .end_pos = semi + 1 };
        }
    }
    return null;
}

fn matchKbdTag(text: []const u8, pos: usize) ?struct { label: []const u8, end_pos: usize } {
    if (pos + 11 > text.len or !std.ascii.startsWithIgnoreCase(text[pos..], "<kbd>")) return null;
    var scan = pos + 5;
    while (scan + 6 <= text.len) : (scan += 1) {
        if (text[scan] == '\n' or text[scan] == '\r') return null;
        if (std.ascii.startsWithIgnoreCase(text[scan..], "</kbd>")) {
            const inner = std.mem.trim(u8, text[pos + 5 .. scan], " \t");
            if (inner.len > 0) {
                return .{ .label = inner, .end_pos = scan + 6 };
            }
            return null;
        }
    }
    return null;
}

fn matchBrTag(text: []const u8, pos: usize) ?usize {
    if (pos + 4 > text.len or !std.ascii.startsWithIgnoreCase(text[pos..], "<br")) return null;
    const after = text[pos + 3 ..];
    if (after.len >= 1 and after[0] == '>') return pos + 4;
    if (after.len >= 2 and after[0] == '/' and after[1] == '>') return pos + 5;
    if (after.len >= 3 and after[0] == ' ' and after[1] == '/' and after[2] == '>') return pos + 6;
    return null;
}

fn matchAngleAutolink(text: []const u8, pos: usize) ?struct { url: []const u8, end_pos: usize } {
    if (pos + 8 >= text.len or text[pos] != '<') return null;
    const rest = text[pos + 1 ..];
    if (!std.ascii.startsWithIgnoreCase(rest, "https://") and
        !std.ascii.startsWithIgnoreCase(rest, "http://") and
        !std.ascii.startsWithIgnoreCase(rest, "file://"))
    {
        return null;
    }
    const gt = std.mem.indexOfScalarPos(u8, text, pos + 1, '>') orelse return null;
    const inner = text[pos + 1 .. gt];
    if (std.mem.indexOfAny(u8, inner, " \t\r\n") != null or inner.len < 8) return null;
    return .{ .url = inner, .end_pos = gt + 1 };
}

fn matchBareAutolink(text: []const u8, pos: usize) ?struct { url: []const u8, end_pos: usize } {
    if (pos + 8 >= text.len or (text[pos] != 'h' and text[pos] != 'H')) return null;
    if (pos > 0 and (std.ascii.isAlphanumeric(text[pos - 1]) or text[pos - 1] == '_' or text[pos - 1] == '/')) return null;
    if (!std.ascii.startsWithIgnoreCase(text[pos..], "https://") and
        !std.ascii.startsWithIgnoreCase(text[pos..], "http://"))
    {
        return null;
    }
    var end = pos;
    var paren_balance: usize = 0;
    while (end < text.len) : (end += 1) {
        const ch = text[end];
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '<' or ch == '>' or ch == '"' or ch == '\'') break;
        if (ch == '(') {
            paren_balance += 1;
        } else if (ch == ')') {
            if (paren_balance == 0) break;
            paren_balance -= 1;
        }
    }
    while (end > pos) {
        const last = text[end - 1];
        if (last == '.' or last == ',' or last == ';' or last == ':' or last == '!' or last == '?') {
            end -= 1;
        } else {
            break;
        }
    }
    if (end <= pos + 8) return null;
    return .{ .url = text[pos..end], .end_pos = end };
}

const MatchedMath = struct {
    content: []const u8,
    end_pos: usize,
};

fn matchInlineMath(text: []const u8, start: usize) ?MatchedMath {
    if (start >= text.len) return null;

    // 1. Display/inline math `$$...$$`
    if (text[start] == '$' and start + 1 < text.len and text[start + 1] == '$') {
        if (start > 0 and text[start - 1] == '\\') return null;
        var i: usize = start + 2;
        while (i + 1 < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
                continue;
            }
            if (text[i] == '$' and text[i + 1] == '$') {
                const inner = std.mem.trim(u8, text[start + 2 .. i], " \t");
                if (inner.len > 0) {
                    return .{ .content = inner, .end_pos = i + 2 };
                }
                return null;
            }
        }
        return null;
    }

    // 2. LaTeX inline `\( ... \)` or display `\[ ... \]`
    if (text[start] == '\\' and start + 1 < text.len and (text[start + 1] == '(' or text[start + 1] == '[')) {
        const close_ch: u8 = if (text[start + 1] == '(') ')' else ']';
        var i: usize = start + 2;
        while (i + 1 < text.len) : (i += 1) {
            if (text[i] == '\\' and text[i + 1] == close_ch) {
                const inner = std.mem.trim(u8, text[start + 2 .. i], " \t");
                if (inner.len > 0) {
                    return .{ .content = inner, .end_pos = i + 2 };
                }
                return null;
            }
        }
        return null;
    }

    // 3. Single-dollar inline math `$...$`
    if (text[start] == '$') {
        if (start > 0 and (text[start - 1] == '\\' or text[start - 1] == '$' or std.ascii.isAlphanumeric(text[start - 1]))) {
            return null;
        }
        if (start + 1 >= text.len) return null;
        const first_ch = text[start + 1];
        if (first_ch == ' ' or first_ch == '\t' or first_ch == '\n' or first_ch == '\r' or first_ch == '$' or first_ch == '`') {
            return null;
        }

        var i: usize = start + 1;
        var has_space = false;
        var has_math_indicator = false;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch == '\n' or ch == '\r' or ch == '`') return null;
            if (ch == '\\') {
                has_math_indicator = true;
                i += 1;
                continue;
            }
            if (ch == ' ' or ch == '\t') {
                has_space = true;
                continue;
            }
            if (ch == '^' or ch == '_' or ch == '=' or ch == '<' or ch == '>' or ch == '+' or ch == '-' or ch == '*' or ch == '/' or ch == '(' or ch == ')' or ch == '{' or ch == '}') {
                has_math_indicator = true;
            }
            if (ch == '$') {
                if (text[i - 1] == ' ' or text[i - 1] == '\t') return null;
                if (i + 1 < text.len and (std.ascii.isAlphanumeric(text[i + 1]) or text[i + 1] == '_' or text[i + 1] == '$')) return null;
                // Guard against prose currency pairs like "$100 and $200"
                if (std.ascii.isDigit(first_ch) and has_space and !has_math_indicator) return null;
                return .{
                    .content = text[start + 1 .. i],
                    .end_pos = i + 1,
                };
            }
        }
    }

    return null;
}

fn extractBracedGroup(text: []const u8, start: usize) ?struct { inner: []const u8, end_pos: usize } {
    var i = start;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
    if (i >= text.len or text[i] != '{') return null;
    var depth: usize = 1;
    const content_start = i + 1;
    i += 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == '{') {
            depth += 1;
        } else if (text[i] == '}') {
            depth -= 1;
            if (depth == 0) {
                return .{ .inner = text[content_start..i], .end_pos = i + 1 };
            }
        }
    }
    return null;
}

fn mapSuperscriptChar(ch: u8) ?[]const u8 {
    return switch (ch) {
        '0' => "⁰",
        '1' => "¹",
        '2' => "²",
        '3' => "³",
        '4' => "⁴",
        '5' => "⁵",
        '6' => "⁶",
        '7' => "⁷",
        '8' => "⁸",
        '9' => "⁹",
        '+' => "⁺",
        '-' => "⁻",
        '=' => "⁼",
        '(' => "⁽",
        ')' => "⁾",
        'n' => "ⁿ",
        'i' => "ⁱ",
        'k' => "ᵏ",
        'm' => "ᵐ",
        'T' => "ᵀ",
        else => null,
    };
}

fn mapSubscriptChar(ch: u8) ?[]const u8 {
    return switch (ch) {
        '0' => "₀",
        '1' => "₁",
        '2' => "₂",
        '3' => "₃",
        '4' => "₄",
        '5' => "₅",
        '6' => "₆",
        '7' => "₇",
        '8' => "₈",
        '9' => "₉",
        '+' => "₊",
        '-' => "₋",
        '=' => "₌",
        '(' => "₍",
        ')' => "₎",
        'a' => "ₐ",
        'e' => "ₑ",
        'h' => "ₕ",
        'i' => "ᵢ",
        'j' => "ⱼ",
        'k' => "ₖ",
        'l' => "ₗ",
        'm' => "ₘ",
        'n' => "ₙ",
        'o' => "ₒ",
        'p' => "ₚ",
        'r' => "ᵣ",
        's' => "ₛ",
        't' => "ₜ",
        'u' => "ᵤ",
        'v' => "ᵥ",
        'x' => "ₓ",
        else => null,
    };
}

const LatexSymbolEntry = struct {
    cmd: []const u8,
    repl: []const u8,
    is_relation: bool = false,
};

const LATEX_SYMBOLS = [_]LatexSymbolEntry{
    // Arrows
    .{ .cmd = "rightarrow", .repl = "→", .is_relation = true },
    .{ .cmd = "to", .repl = "→", .is_relation = true },
    .{ .cmd = "longrightarrow", .repl = "→", .is_relation = true },
    .{ .cmd = "leftarrow", .repl = "←", .is_relation = true },
    .{ .cmd = "gets", .repl = "←", .is_relation = true },
    .{ .cmd = "longleftarrow", .repl = "←", .is_relation = true },
    .{ .cmd = "leftrightarrow", .repl = "↔", .is_relation = true },
    .{ .cmd = "longleftrightarrow", .repl = "↔", .is_relation = true },
    .{ .cmd = "Rightarrow", .repl = "⇒", .is_relation = true },
    .{ .cmd = "implies", .repl = "⇒", .is_relation = true },
    .{ .cmd = "Longrightarrow", .repl = "⇒", .is_relation = true },
    .{ .cmd = "Leftarrow", .repl = "⇐", .is_relation = true },
    .{ .cmd = "impliedby", .repl = "⇐", .is_relation = true },
    .{ .cmd = "Longleftarrow", .repl = "⇐", .is_relation = true },
    .{ .cmd = "Leftrightarrow", .repl = "⇔", .is_relation = true },
    .{ .cmd = "iff", .repl = "⇔", .is_relation = true },
    .{ .cmd = "Longleftrightarrow", .repl = "⇔", .is_relation = true },
    .{ .cmd = "mapsto", .repl = "↦", .is_relation = true },
    .{ .cmd = "longmapsto", .repl = "↦", .is_relation = true },
    .{ .cmd = "uparrow", .repl = "↑" },
    .{ .cmd = "downarrow", .repl = "↓" },
    .{ .cmd = "updownarrow", .repl = "↕" },
    .{ .cmd = "hookrightarrow", .repl = "↪", .is_relation = true },
    .{ .cmd = "hookleftarrow", .repl = "↩", .is_relation = true },
    .{ .cmd = "nearrow", .repl = "↗" },
    .{ .cmd = "searrow", .repl = "↘" },
    .{ .cmd = "swarrow", .repl = "↙" },
    .{ .cmd = "nwarrow", .repl = "↖" },
    // Binary operators & relations
    .{ .cmd = "times", .repl = "×", .is_relation = true },
    .{ .cmd = "cdot", .repl = "·", .is_relation = true },
    .{ .cmd = "bullet", .repl = "•" },
    .{ .cmd = "div", .repl = "÷", .is_relation = true },
    .{ .cmd = "pm", .repl = "±" },
    .{ .cmd = "mp", .repl = "∓" },
    .{ .cmd = "le", .repl = "≤", .is_relation = true },
    .{ .cmd = "leq", .repl = "≤", .is_relation = true },
    .{ .cmd = "leqslant", .repl = "≤", .is_relation = true },
    .{ .cmd = "ge", .repl = "≥", .is_relation = true },
    .{ .cmd = "geq", .repl = "≥", .is_relation = true },
    .{ .cmd = "geqslant", .repl = "≥", .is_relation = true },
    .{ .cmd = "ne", .repl = "≠", .is_relation = true },
    .{ .cmd = "neq", .repl = "≠", .is_relation = true },
    .{ .cmd = "approx", .repl = "≈", .is_relation = true },
    .{ .cmd = "thickapprox", .repl = "≈", .is_relation = true },
    .{ .cmd = "equiv", .repl = "≡", .is_relation = true },
    .{ .cmd = "sim", .repl = "∼", .is_relation = true },
    .{ .cmd = "thicksim", .repl = "∼", .is_relation = true },
    .{ .cmd = "simeq", .repl = "≃", .is_relation = true },
    .{ .cmd = "cong", .repl = "≅", .is_relation = true },
    .{ .cmd = "propto", .repl = "∝", .is_relation = true },
    .{ .cmd = "ll", .repl = "≪", .is_relation = true },
    .{ .cmd = "gg", .repl = "≫", .is_relation = true },
    .{ .cmd = "prec", .repl = "≺", .is_relation = true },
    .{ .cmd = "succ", .repl = "≻", .is_relation = true },
    .{ .cmd = "preceq", .repl = "≼", .is_relation = true },
    .{ .cmd = "succeq", .repl = "≽", .is_relation = true },
    .{ .cmd = "oplus", .repl = "⊕", .is_relation = true },
    .{ .cmd = "ominus", .repl = "⊖", .is_relation = true },
    .{ .cmd = "otimes", .repl = "⊗", .is_relation = true },
    .{ .cmd = "odot", .repl = "⊙", .is_relation = true },
    .{ .cmd = "land", .repl = "∧", .is_relation = true },
    .{ .cmd = "wedge", .repl = "∧", .is_relation = true },
    .{ .cmd = "lor", .repl = "∨", .is_relation = true },
    .{ .cmd = "vee", .repl = "∨", .is_relation = true },
    .{ .cmd = "neg", .repl = "¬" },
    .{ .cmd = "lnot", .repl = "¬" },
    .{ .cmd = "forall", .repl = "∀" },
    .{ .cmd = "exists", .repl = "∃" },
    .{ .cmd = "nexists", .repl = "∄" },
    .{ .cmd = "in", .repl = "∈", .is_relation = true },
    .{ .cmd = "notin", .repl = "∉", .is_relation = true },
    .{ .cmd = "ni", .repl = "∋", .is_relation = true },
    .{ .cmd = "subset", .repl = "⊂", .is_relation = true },
    .{ .cmd = "supset", .repl = "⊃", .is_relation = true },
    .{ .cmd = "subseteq", .repl = "⊆", .is_relation = true },
    .{ .cmd = "supseteq", .repl = "⊇", .is_relation = true },
    .{ .cmd = "cup", .repl = "∪", .is_relation = true },
    .{ .cmd = "cap", .repl = "∩", .is_relation = true },
    .{ .cmd = "setminus", .repl = "∖", .is_relation = true },
    .{ .cmd = "emptyset", .repl = "∅" },
    .{ .cmd = "varnothing", .repl = "∅" },
    .{ .cmd = "infty", .repl = "∞" },
    .{ .cmd = "partial", .repl = "∂" },
    .{ .cmd = "nabla", .repl = "∇" },
    .{ .cmd = "sum", .repl = "∑" },
    .{ .cmd = "prod", .repl = "∏" },
    .{ .cmd = "int", .repl = "∫" },
    .{ .cmd = "oint", .repl = "∮" },
    .{ .cmd = "mid", .repl = "∣", .is_relation = true },
    .{ .cmd = "parallel", .repl = "∥", .is_relation = true },
    .{ .cmd = "perp", .repl = "⊥", .is_relation = true },
    .{ .cmd = "angle", .repl = "∠" },
    .{ .cmd = "dots", .repl = "…" },
    .{ .cmd = "ldots", .repl = "…" },
    .{ .cmd = "cdots", .repl = "⋯" },
    .{ .cmd = "lceil", .repl = "⌈" },
    .{ .cmd = "rceil", .repl = "⌉" },
    .{ .cmd = "lfloor", .repl = "⌊" },
    .{ .cmd = "rfloor", .repl = "⌋" },
    .{ .cmd = "langle", .repl = "⟨" },
    .{ .cmd = "rangle", .repl = "⟩" },
    .{ .cmd = "circ", .repl = "∘" },
    .{ .cmd = "degree", .repl = "°" },
    .{ .cmd = "star", .repl = "⋆" },
    .{ .cmd = "ast", .repl = "∗" },
    .{ .cmd = "checkmark", .repl = "✓" },
    .{ .cmd = "dagger", .repl = "†" },
    .{ .cmd = "ddagger", .repl = "‡" },
    // Named math functions
    .{ .cmd = "log", .repl = "log" },
    .{ .cmd = "ln", .repl = "ln" },
    .{ .cmd = "lg", .repl = "lg" },
    .{ .cmd = "exp", .repl = "exp" },
    .{ .cmd = "sin", .repl = "sin" },
    .{ .cmd = "cos", .repl = "cos" },
    .{ .cmd = "tan", .repl = "tan" },
    .{ .cmd = "sec", .repl = "sec" },
    .{ .cmd = "csc", .repl = "csc" },
    .{ .cmd = "cot", .repl = "cot" },
    .{ .cmd = "arcsin", .repl = "arcsin" },
    .{ .cmd = "arccos", .repl = "arccos" },
    .{ .cmd = "arctan", .repl = "arctan" },
    .{ .cmd = "sinh", .repl = "sinh" },
    .{ .cmd = "cosh", .repl = "cosh" },
    .{ .cmd = "tanh", .repl = "tanh" },
    .{ .cmd = "min", .repl = "min" },
    .{ .cmd = "max", .repl = "max" },
    .{ .cmd = "sup", .repl = "sup" },
    .{ .cmd = "inf", .repl = "inf" },
    .{ .cmd = "lim", .repl = "lim" },
    .{ .cmd = "det", .repl = "det" },
    .{ .cmd = "dim", .repl = "dim" },
    .{ .cmd = "ker", .repl = "ker" },
    .{ .cmd = "deg", .repl = "deg" },
    .{ .cmd = "gcd", .repl = "gcd" },
    .{ .cmd = "lcm", .repl = "lcm" },
    .{ .cmd = "mod", .repl = "mod" },
    .{ .cmd = "bmod", .repl = " mod " },
    .{ .cmd = "pmod", .repl = " mod " },
    // Lowercase Greek
    .{ .cmd = "alpha", .repl = "α" },
    .{ .cmd = "beta", .repl = "β" },
    .{ .cmd = "gamma", .repl = "γ" },
    .{ .cmd = "delta", .repl = "δ" },
    .{ .cmd = "epsilon", .repl = "ε" },
    .{ .cmd = "varepsilon", .repl = "ε" },
    .{ .cmd = "zeta", .repl = "ζ" },
    .{ .cmd = "eta", .repl = "η" },
    .{ .cmd = "theta", .repl = "θ" },
    .{ .cmd = "vartheta", .repl = "ϑ" },
    .{ .cmd = "iota", .repl = "ι" },
    .{ .cmd = "kappa", .repl = "κ" },
    .{ .cmd = "lambda", .repl = "λ" },
    .{ .cmd = "mu", .repl = "μ" },
    .{ .cmd = "nu", .repl = "ν" },
    .{ .cmd = "xi", .repl = "ξ" },
    .{ .cmd = "pi", .repl = "π" },
    .{ .cmd = "varpi", .repl = "ϖ" },
    .{ .cmd = "rho", .repl = "ρ" },
    .{ .cmd = "varrho", .repl = "ϱ" },
    .{ .cmd = "sigma", .repl = "σ" },
    .{ .cmd = "varsigma", .repl = "ς" },
    .{ .cmd = "tau", .repl = "τ" },
    .{ .cmd = "upsilon", .repl = "υ" },
    .{ .cmd = "phi", .repl = "φ" },
    .{ .cmd = "varphi", .repl = "ϕ" },
    .{ .cmd = "chi", .repl = "χ" },
    .{ .cmd = "psi", .repl = "ψ" },
    .{ .cmd = "omega", .repl = "ω" },
    // Uppercase Greek
    .{ .cmd = "Gamma", .repl = "Γ" },
    .{ .cmd = "Delta", .repl = "Δ" },
    .{ .cmd = "Theta", .repl = "Θ" },
    .{ .cmd = "Lambda", .repl = "Λ" },
    .{ .cmd = "Xi", .repl = "Ξ" },
    .{ .cmd = "Pi", .repl = "Π" },
    .{ .cmd = "Sigma", .repl = "Σ" },
    .{ .cmd = "Upsilon", .repl = "Υ" },
    .{ .cmd = "Phi", .repl = "Φ" },
    .{ .cmd = "Psi", .repl = "Ψ" },
    .{ .cmd = "Omega", .repl = "Ω" },
    // Spacing
    .{ .cmd = "quad", .repl = "  " },
    .{ .cmd = "qquad", .repl = "    " },
    .{ .cmd = "enspace", .repl = " " },
    .{ .cmd = "thinspace", .repl = " " },
    .{ .cmd = "colon", .repl = ":" },
};

/// Converts inline/display LaTeX math (`\rightarrow`, `O(\log L)`, `2^8`, `x_0`, `\frac{a}{b}`, etc.)
/// into clean UTF-8 Unicode math text for Skia rendering.
pub fn formatLatexMath(arena: std.mem.Allocator, raw_math: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;

    while (i < raw_math.len) {
        const ch = raw_math[i];

        // 1. LaTeX control sequences (`\command` or `\{`, `\,`, etc.)
        if (ch == '\\') {
            if (i + 1 >= raw_math.len) {
                i += 1;
                break;
            }
            const next_ch = raw_math[i + 1];
            if (!std.ascii.isAlphabetic(next_ch)) {
                switch (next_ch) {
                    '{', '}', '_', '%', '&', '#', '$' => try out.append(arena, next_ch),
                    ',', ';', ':', ' ' => try out.append(arena, ' '),
                    '!' => {},
                    '|' => try out.appendSlice(arena, "∥"),
                    '\\' => try out.append(arena, ' '),
                    else => try out.append(arena, next_ch),
                }
                i += 2;
                continue;
            }

            var cmd_end = i + 1;
            while (cmd_end < raw_math.len and std.ascii.isAlphabetic(raw_math[cmd_end])) : (cmd_end += 1) {}
            const cmd = raw_math[i + 1 .. cmd_end];
            i = cmd_end;

            // Sizing modifiers (`\left`, `\right`, `\big`, `\Big`, `\bigg`, `\Bigg`)
            if (std.mem.eql(u8, cmd, "left") or std.mem.eql(u8, cmd, "right") or
                std.mem.eql(u8, cmd, "big") or std.mem.eql(u8, cmd, "Big") or
                std.mem.eql(u8, cmd, "bigg") or std.mem.eql(u8, cmd, "Bigg") or
                std.mem.eql(u8, cmd, "bigl") or std.mem.eql(u8, cmd, "bigr"))
            {
                while (i < raw_math.len and (raw_math[i] == ' ' or raw_math[i] == '\t')) : (i += 1) {}
                if (i < raw_math.len and raw_math[i] == '.') {
                    i += 1;
                }
                continue;
            }

            // Fractions (`\frac{num}{den}`, `\dfrac`, `\tfrac`, `\cfrac`)
            if (std.mem.eql(u8, cmd, "frac") or std.mem.eql(u8, cmd, "dfrac") or
                std.mem.eql(u8, cmd, "tfrac") or std.mem.eql(u8, cmd, "cfrac"))
            {
                if (extractBracedGroup(raw_math, i)) |num_grp| {
                    if (extractBracedGroup(raw_math, num_grp.end_pos)) |den_grp| {
                        const num_str = try formatLatexMath(arena, num_grp.inner);
                        const den_str = try formatLatexMath(arena, den_grp.inner);
                        const wrap_num = std.mem.indexOfAny(u8, num_str, " +-") != null;
                        const wrap_den = std.mem.indexOfAny(u8, den_str, " +-*/") != null;
                        if (wrap_num) try out.append(arena, '(');
                        try out.appendSlice(arena, num_str);
                        if (wrap_num) try out.append(arena, ')');
                        try out.append(arena, '/');
                        if (wrap_den) try out.append(arena, '(');
                        try out.appendSlice(arena, den_str);
                        if (wrap_den) try out.append(arena, ')');
                        i = den_grp.end_pos;
                        continue;
                    }
                }
            }

            // Square / nth root (`\sqrt{x}` or `\sqrt[n]{x}`)
            if (std.mem.eql(u8, cmd, "sqrt")) {
                var root_idx = i;
                while (root_idx < raw_math.len and (raw_math[root_idx] == ' ' or raw_math[root_idx] == '\t')) : (root_idx += 1) {}
                if (root_idx < raw_math.len and raw_math[root_idx] == '[') {
                    if (std.mem.indexOfScalarPos(u8, raw_math, root_idx + 1, ']')) |close_br| {
                        const deg_raw = raw_math[root_idx + 1 .. close_br];
                        for (deg_raw) |dch| {
                            if (mapSuperscriptChar(dch)) |sup| {
                                try out.appendSlice(arena, sup);
                            }
                        }
                        root_idx = close_br + 1;
                    }
                }
                try out.appendSlice(arena, "√");
                if (extractBracedGroup(raw_math, root_idx)) |rad_grp| {
                    const rad_str = try formatLatexMath(arena, rad_grp.inner);
                    const needs_parens = rad_str.len > 2 and std.mem.indexOfAny(u8, rad_str, " +-*/=") != null;
                    if (needs_parens) try out.append(arena, '(');
                    try out.appendSlice(arena, rad_str);
                    if (needs_parens) try out.append(arena, ')');
                    i = rad_grp.end_pos;
                }
                continue;
            }

            // Blackboard bold (`\mathbb{R}`, `\mathbb{Z}`, etc.)
            if (std.mem.eql(u8, cmd, "mathbb")) {
                if (extractBracedGroup(raw_math, i)) |grp| {
                    const inner = std.mem.trim(u8, grp.inner, " \t");
                    const bb = if (std.mem.eql(u8, inner, "R"))
                        "ℝ"
                    else if (std.mem.eql(u8, inner, "N"))
                        "ℕ"
                    else if (std.mem.eql(u8, inner, "Z"))
                        "ℤ"
                    else if (std.mem.eql(u8, inner, "Q"))
                        "ℚ"
                    else if (std.mem.eql(u8, inner, "C"))
                        "ℂ"
                    else if (std.mem.eql(u8, inner, "F"))
                        "𝔽"
                    else if (std.mem.eql(u8, inner, "E"))
                        "𝔼"
                    else if (std.mem.eql(u8, inner, "P"))
                        "ℙ"
                    else
                        inner;
                    try out.appendSlice(arena, bb);
                    i = grp.end_pos;
                    continue;
                }
            }

            // Combining accents (`\hat{x}`, `\bar{x}`, `\overline{x}`, `\tilde{x}`, `\vec{x}`)
            if (std.mem.eql(u8, cmd, "hat") or std.mem.eql(u8, cmd, "bar") or
                std.mem.eql(u8, cmd, "overline") or std.mem.eql(u8, cmd, "tilde") or
                std.mem.eql(u8, cmd, "vec"))
            {
                if (extractBracedGroup(raw_math, i)) |grp| {
                    const inner_fmt = try formatLatexMath(arena, grp.inner);
                    try out.appendSlice(arena, inner_fmt);
                    if (inner_fmt.len == 1) {
                        const comb = if (std.mem.eql(u8, cmd, "hat"))
                            "\u{0302}"
                        else if (std.mem.eql(u8, cmd, "tilde"))
                            "\u{0303}"
                        else if (std.mem.eql(u8, cmd, "vec"))
                            "\u{20D7}"
                        else
                            "\u{0304}";
                        try out.appendSlice(arena, comb);
                    }
                    i = grp.end_pos;
                    continue;
                }
            }

            // Text & font style wrappers (`\text{...}`, `\mathrm{...}`, `\mathbf{...}`, `\mathtt{...}`, etc.)
            if (std.mem.eql(u8, cmd, "text") or std.mem.eql(u8, cmd, "textrm") or
                std.mem.eql(u8, cmd, "textbf") or std.mem.eql(u8, cmd, "textit") or
                std.mem.eql(u8, cmd, "texttt") or std.mem.eql(u8, cmd, "mathrm") or
                std.mem.eql(u8, cmd, "mathbf") or std.mem.eql(u8, cmd, "mathit") or
                std.mem.eql(u8, cmd, "mathsf") or std.mem.eql(u8, cmd, "mathtt") or
                std.mem.eql(u8, cmd, "mathcal") or std.mem.eql(u8, cmd, "mathfrak") or
                std.mem.eql(u8, cmd, "bm") or std.mem.eql(u8, cmd, "boldsymbol") or
                std.mem.eql(u8, cmd, "operatorname") or std.mem.eql(u8, cmd, "underline"))
            {
                if (extractBracedGroup(raw_math, i)) |grp| {
                    if (std.mem.startsWith(u8, cmd, "text")) {
                        try out.appendSlice(arena, grp.inner);
                    } else {
                        const inner_fmt = try formatLatexMath(arena, grp.inner);
                        try out.appendSlice(arena, inner_fmt);
                    }
                    i = grp.end_pos;
                    continue;
                }
            }

            // Lookup in symbol table
            var matched_sym: ?LatexSymbolEntry = null;
            for (LATEX_SYMBOLS) |entry| {
                if (std.mem.eql(u8, cmd, entry.cmd)) {
                    matched_sym = entry;
                    break;
                }
            }
            if (matched_sym) |sym| {
                if (sym.is_relation and out.items.len > 0) {
                    const prev = out.items[out.items.len - 1];
                    if (prev != ' ' and prev != '(' and prev != '[' and prev != '{') {
                        try out.append(arena, ' ');
                    }
                }
                try out.appendSlice(arena, sym.repl);
                if (sym.is_relation and i < raw_math.len) {
                    const next_c = raw_math[i];
                    if (next_c != ' ' and next_c != '\t' and next_c != ')' and next_c != ']' and next_c != '}' and next_c != ',' and next_c != ';' and next_c != '_' and next_c != '^') {
                        try out.append(arena, ' ');
                    }
                }
            } else {
                // Unknown macro: if followed by `{...}`, unwrap group; otherwise emit command name
                if (extractBracedGroup(raw_math, i)) |grp| {
                    const inner_fmt = try formatLatexMath(arena, grp.inner);
                    try out.appendSlice(arena, inner_fmt);
                    i = grp.end_pos;
                } else {
                    try out.appendSlice(arena, cmd);
                }
            }
            continue;
        }

        // 2. Superscripts (`^`) and Subscripts (`_`)
        if (ch == '^' or ch == '_') {
            const is_sup = (ch == '^');
            i += 1;
            while (i < raw_math.len and (raw_math[i] == ' ' or raw_math[i] == '\t')) : (i += 1) {}
            if (i >= raw_math.len) break;

            var target_slice: []const u8 = "";
            if (raw_math[i] == '{') {
                if (extractBracedGroup(raw_math, i)) |grp| {
                    target_slice = try formatLatexMath(arena, grp.inner);
                    i = grp.end_pos;
                }
            } else if (raw_math[i] == '\\') {
                var c_end = i + 1;
                while (c_end < raw_math.len and std.ascii.isAlphabetic(raw_math[c_end])) : (c_end += 1) {}
                target_slice = try formatLatexMath(arena, raw_math[i..c_end]);
                i = c_end;
            } else {
                target_slice = raw_math[i .. i + 1];
                i += 1;
            }

            if (target_slice.len > 0) {
                var all_mappable = true;
                for (target_slice) |tch| {
                    const mapped = if (is_sup) mapSuperscriptChar(tch) else mapSubscriptChar(tch);
                    if (mapped == null) {
                        all_mappable = false;
                        break;
                    }
                }
                if (all_mappable) {
                    for (target_slice) |tch| {
                        const mapped = if (is_sup) mapSuperscriptChar(tch).? else mapSubscriptChar(tch).?;
                        try out.appendSlice(arena, mapped);
                    }
                } else {
                    try out.append(arena, ch);
                    if (target_slice.len > 1 and is_sup) {
                        try out.append(arena, '(');
                        try out.appendSlice(arena, target_slice);
                        try out.append(arena, ')');
                    } else {
                        try out.appendSlice(arena, target_slice);
                    }
                }
            }
            continue;
        }

        // 3. Unwrap bare `{` and `}` grouping braces in math mode
        if (ch == '{' or ch == '}') {
            i += 1;
            continue;
        }

        // 4. Non-breaking tilde `~` in math mode -> space
        if (ch == '~') {
            try out.append(arena, ' ');
            i += 1;
            continue;
        }

        try out.append(arena, ch);
        i += 1;
    }

    return out.items;
}

fn findBacktickRun(text: []const u8, start: usize, tick_len: usize) ?usize {
    var i = start;
    while (i + tick_len <= text.len) {
        if (text[i] == '`') {
            var run: usize = 1;
            while (i + run < text.len and text[i + run] == '`') : (run += 1) {}
            if (run == tick_len) return i;
            i += run;
        } else {
            i += 1;
        }
    }
    return null;
}

const MatchedLink = struct {
    label: []const u8,
    url: []const u8,
    end_pos: usize,
};

fn matchMarkdownLink(text: []const u8, start_bracket: usize) ?MatchedLink {
    if (start_bracket >= text.len or text[start_bracket] != '[') return null;

    // Find matching `]` that is followed by `(`, skipping nested `[...]` and `` `...` ``
    var i: usize = start_bracket + 1;
    var bracket_depth: usize = 1;
    var close_bracket_opt: ?usize = null;

    while (i < text.len) {
        if (text[i] == '`') {
            var tick_len: usize = 1;
            while (i + tick_len < text.len and text[i + tick_len] == '`') : (tick_len += 1) {}
            if (findBacktickRun(text, i + tick_len, tick_len)) |close_tick| {
                i = close_tick + tick_len;
                continue;
            }
            i += tick_len;
            continue;
        }
        if (text[i] == '[') {
            bracket_depth += 1;
        } else if (text[i] == ']') {
            bracket_depth -= 1;
            if (bracket_depth == 0) {
                close_bracket_opt = i;
                break;
            }
        }
        i += 1;
    }

    const close_bracket = close_bracket_opt orelse return null;
    if (close_bracket + 1 >= text.len or text[close_bracket + 1] != '(') return null;

    // Find matching `)` for URL, supporting balanced parentheses inside the URL
    var p = close_bracket + 2;
    var paren_depth: usize = 1;
    var close_paren_opt: ?usize = null;
    while (p < text.len) : (p += 1) {
        if (text[p] == '\n' or text[p] == '\r') return null;
        if (text[p] == '(') {
            paren_depth += 1;
        } else if (text[p] == ')') {
            paren_depth -= 1;
            if (paren_depth == 0) {
                close_paren_opt = p;
                break;
            }
        }
    }

    const close_paren = close_paren_opt orelse return null;
    return .{
        .label = text[start_bracket + 1 .. close_bracket],
        .url = std.mem.trim(u8, text[close_bracket + 2 .. close_paren], " \t"),
        .end_pos = close_paren + 1,
    };
}

const MatchedImage = struct {
    alt: []const u8,
    url: []const u8,
    title: []const u8 = "",
    link_url: []const u8 = "",
    spec_width: f32 = 0.0,
    spec_height: f32 = 0.0,
    end_pos: usize = 0,
};

fn splitMarkdownUrlAndTitle(raw: []const u8) struct { url: []const u8, title: []const u8 } {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .{ .url = "", .title = "" };
    if (trimmed[0] == '<') {
        if (std.mem.indexOfScalarPos(u8, trimmed, 1, '>')) |close_ang| {
            const url_inner = std.mem.trim(u8, trimmed[1..close_ang], " \t");
            const rest = std.mem.trim(u8, trimmed[close_ang + 1 ..], " \t");
            return .{ .url = url_inner, .title = stripOptionalTitleQuotes(rest) };
        }
    }
    if (std.mem.indexOfAny(u8, trimmed, " \t")) |ws_idx| {
        const rest = std.mem.trim(u8, trimmed[ws_idx + 1 ..], " \t");
        if (rest.len >= 2 and (rest[0] == '"' or rest[0] == '\'' or rest[0] == '(')) {
            return .{
                .url = trimmed[0..ws_idx],
                .title = stripOptionalTitleQuotes(rest),
            };
        }
    }
    return .{ .url = trimmed, .title = "" };
}

fn stripOptionalTitleQuotes(raw: []const u8) []const u8 {
    if (raw.len >= 2) {
        if ((raw[0] == '"' and raw[raw.len - 1] == '"') or
            (raw[0] == '\'' and raw[raw.len - 1] == '\'') or
            (raw[0] == '(' and raw[raw.len - 1] == ')'))
        {
            return raw[1 .. raw.len - 1];
        }
    }
    return "";
}

fn splitImageAltAndSize(raw_alt: []const u8) struct { alt: []const u8, w: f32, h: f32 } {
    const trimmed = std.mem.trim(u8, raw_alt, " \t");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '|')) |pipe_idx| {
        const size_spec = std.mem.trim(u8, trimmed[pipe_idx + 1 ..], " \t");
        if (size_spec.len > 0) {
            if (std.mem.indexOfAny(u8, size_spec, "xX")) |x_idx| {
                const w_str = std.mem.trim(u8, size_spec[0..x_idx], " \t");
                const h_str = std.mem.trim(u8, size_spec[x_idx + 1 ..], " \t");
                if (std.fmt.parseFloat(f32, w_str)) |w_val| {
                    if (std.fmt.parseFloat(f32, h_str)) |h_val| {
                        if (w_val > 0.0 and h_val > 0.0) {
                            return .{
                                .alt = std.mem.trim(u8, trimmed[0..pipe_idx], " \t"),
                                .w = std.math.clamp(w_val, 8.0, 4096.0),
                                .h = std.math.clamp(h_val, 8.0, 4096.0),
                            };
                        }
                    } else |_| {}
                } else |_| {}
            } else {
                if (std.fmt.parseFloat(f32, size_spec)) |w_val| {
                    if (w_val > 0.0) {
                        return .{
                            .alt = std.mem.trim(u8, trimmed[0..pipe_idx], " \t"),
                            .w = std.math.clamp(w_val, 8.0, 4096.0),
                            .h = 0.0,
                        };
                    }
                } else |_| {}
            }
        }
    }
    return .{ .alt = trimmed, .w = 0.0, .h = 0.0 };
}

fn matchMarkdownImage(text: []const u8, start_bang: usize) ?MatchedImage {
    if (start_bang + 1 >= text.len or text[start_bang] != '!' or text[start_bang + 1] != '[') return null;
    const lnk = matchMarkdownLink(text, start_bang + 1) orelse return null;
    const url_title = splitMarkdownUrlAndTitle(lnk.url);
    if (url_title.url.len == 0) return null;
    const alt_sz = splitImageAltAndSize(lnk.label);
    return .{
        .alt = alt_sz.alt,
        .url = url_title.url,
        .title = url_title.title,
        .spec_width = alt_sz.w,
        .spec_height = alt_sz.h,
        .end_pos = lnk.end_pos,
    };
}

fn matchLinkedMarkdownImage(text: []const u8, start_bracket: usize) ?MatchedImage {
    if (start_bracket + 2 >= text.len or text[start_bracket] != '[' or text[start_bracket + 1] != '!' or text[start_bracket + 2] != '[') {
        return null;
    }
    const inner_img = matchMarkdownImage(text, start_bracket + 1) orelse return null;
    var close_br = inner_img.end_pos;
    while (close_br < text.len and (text[close_br] == ' ' or text[close_br] == '\t')) : (close_br += 1) {}
    if (close_br + 1 >= text.len or text[close_br] != ']' or text[close_br + 1] != '(') return null;

    var p = close_br + 2;
    var paren_depth: usize = 1;
    var close_paren_opt: ?usize = null;
    while (p < text.len) : (p += 1) {
        if (text[p] == '\n' or text[p] == '\r') return null;
        if (text[p] == '(') {
            paren_depth += 1;
        } else if (text[p] == ')') {
            paren_depth -= 1;
            if (paren_depth == 0) {
                close_paren_opt = p;
                break;
            }
        }
    }
    const close_paren = close_paren_opt orelse return null;
    const link_split = splitMarkdownUrlAndTitle(text[close_br + 2 .. close_paren]);
    var res = inner_img;
    res.link_url = link_split.url;
    res.end_pos = close_paren + 1;
    return res;
}

fn extractHtmlAttr(tag: []const u8, attr_name: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (pos + attr_name.len + 2 < tag.len) {
        const idx = root.indexOfIgnoreCasePos(tag, pos, attr_name) orelse return null;
        pos = idx + attr_name.len;
        if (idx > 0 and !std.ascii.isWhitespace(tag[idx - 1]) and tag[idx - 1] != '<') continue;
        while (pos < tag.len and std.ascii.isWhitespace(tag[pos])) : (pos += 1) {}
        if (pos >= tag.len or tag[pos] != '=') continue;
        pos += 1;
        while (pos < tag.len and std.ascii.isWhitespace(tag[pos])) : (pos += 1) {}
        if (pos >= tag.len) return null;
        const quote = tag[pos];
        if (quote != '"' and quote != '\'') continue;
        pos += 1;
        const val_start = pos;
        const val_end = std.mem.indexOfScalarPos(u8, tag, val_start, quote) orelse return null;
        return tag[val_start..val_end];
    }
    return null;
}

fn stripSingleLineHtmlWrapper(line: []const u8, open_prefix: []const u8, close_tag: []const u8) []const u8 {
    if (line.len > open_prefix.len + close_tag.len and
        std.ascii.startsWithIgnoreCase(line, open_prefix) and
        (line[open_prefix.len] == '>' or std.ascii.isWhitespace(line[open_prefix.len])))
    {
        if (std.mem.indexOfScalarPos(u8, line, open_prefix.len, '>')) |open_gt| {
            const after_open = std.mem.trimStart(u8, line[open_gt + 1 ..], " \t");
            if (after_open.len >= close_tag.len and
                std.ascii.eqlIgnoreCase(after_open[after_open.len - close_tag.len ..], close_tag))
            {
                return std.mem.trim(u8, after_open[0 .. after_open.len - close_tag.len], " \t");
            }
        }
    }
    return line;
}

fn parseHtmlImgLine(trimmed: []const u8) ?MatchedImage {
    var inner = std.mem.trim(u8, trimmed, " \t");
    inner = stripSingleLineHtmlWrapper(inner, "<p", "</p>");
    inner = stripSingleLineHtmlWrapper(inner, "<div", "</div>");
    inner = stripSingleLineHtmlWrapper(inner, "<center", "</center>");
    if (inner.len < 8 or !std.ascii.startsWithIgnoreCase(inner, "<img") or !std.ascii.isWhitespace(inner[4])) {
        return null;
    }
    const gt = std.mem.indexOfScalarPos(u8, inner, 4, '>') orelse return null;
    if (gt + 1 != inner.len) return null;

    const src = std.mem.trim(u8, extractHtmlAttr(inner, "src") orelse return null, " \t");
    if (src.len == 0) return null;
    const alt = std.mem.trim(u8, extractHtmlAttr(inner, "alt") orelse "", " \t");
    const title = std.mem.trim(u8, extractHtmlAttr(inner, "title") orelse "", " \t");
    var spec_w: f32 = 0.0;
    var spec_h: f32 = 0.0;
    if (extractHtmlAttr(inner, "width")) |ws| {
        const w_clean = std.mem.trim(u8, ws, " \tpxPX");
        if (std.mem.indexOfScalar(u8, w_clean, '%') == null) {
            if (std.fmt.parseFloat(f32, w_clean)) |wv| {
                if (wv > 0.0) spec_w = std.math.clamp(wv, 8.0, 4096.0);
            } else |_| {}
        }
    }
    if (extractHtmlAttr(inner, "height")) |hs| {
        const h_clean = std.mem.trim(u8, hs, " \tpxPX");
        if (std.mem.indexOfScalar(u8, h_clean, '%') == null) {
            if (std.fmt.parseFloat(f32, h_clean)) |hv| {
                if (hv > 0.0) spec_h = std.math.clamp(hv, 8.0, 4096.0);
            } else |_| {}
        }
    }
    return .{
        .alt = alt,
        .url = src,
        .title = title,
        .spec_width = spec_w,
        .spec_height = spec_h,
        .end_pos = trimmed.len,
    };
}

fn parseStandaloneImageLine(trimmed: []const u8) ?MatchedImage {
    if (std.mem.startsWith(u8, trimmed, "[![")) {
        if (matchLinkedMarkdownImage(trimmed, 0)) |m| {
            if (m.end_pos == trimmed.len) return m;
        }
    } else if (std.mem.startsWith(u8, trimmed, "![")) {
        if (matchMarkdownImage(trimmed, 0)) |m| {
            if (m.end_pos == trimmed.len) return m;
        }
    } else if (std.mem.startsWith(u8, trimmed, "<")) {
        return parseHtmlImgLine(trimmed);
    }
    return null;
}

fn fileExistsAsRegular(path: []const u8) bool {
    if (path.len == 0 or path.len >= 510) return false;
    var path_z: [512:0]u8 = @splat(0);
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    return platform.fs_util.regularFileSizeOnDisk(&path_z) != null;
}

fn joinAndNormalizePath(arena: std.mem.Allocator, base_dir: []const u8, rel_path: []const u8) ![]const u8 {
    const is_abs = (base_dir.len > 0 and base_dir[0] == '/');
    var segs: std.ArrayListUnmanaged([]const u8) = .empty;

    var it_base = std.mem.tokenizeScalar(u8, base_dir, '/');
    while (it_base.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0 and !std.mem.eql(u8, segs.items[segs.items.len - 1], "..")) {
                _ = segs.pop();
            } else if (!is_abs) {
                try segs.append(arena, seg);
            }
            continue;
        }
        try segs.append(arena, seg);
    }

    var it_rel = std.mem.tokenizeScalar(u8, rel_path, '/');
    while (it_rel.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0 and !std.mem.eql(u8, segs.items[segs.items.len - 1], "..")) {
                _ = segs.pop();
            } else if (!is_abs) {
                try segs.append(arena, seg);
            }
            continue;
        }
        try segs.append(arena, seg);
    }

    if (segs.items.len == 0) return if (is_abs) "/" else ".";
    var total_len: usize = if (is_abs) 1 else 0;
    for (segs.items, 0..) |s, idx| {
        total_len += s.len;
        if (idx + 1 < segs.items.len) total_len += 1;
    }
    const out = try arena.alloc(u8, total_len);
    var pos: usize = 0;
    if (is_abs) {
        out[0] = '/';
        pos = 1;
    }
    for (segs.items, 0..) |s, idx| {
        @memcpy(out[pos .. pos + s.len], s);
        pos += s.len;
        if (idx + 1 < segs.items.len) {
            out[pos] = '/';
            pos += 1;
        }
    }
    return out;
}

pub fn resolveMarkdownImagePath(arena: std.mem.Allocator, raw_url: []const u8, base_dir: []const u8) []const u8 {
    var path = std.mem.trim(u8, raw_url, " \t\r\n\"'");
    if (path.len == 0) return "";
    if (std.ascii.startsWithIgnoreCase(path, "data:image/")) return path;
    if (std.ascii.startsWithIgnoreCase(path, "http://") or std.ascii.startsWithIgnoreCase(path, "https://")) {
        return path;
    }

    if (std.ascii.startsWithIgnoreCase(path, "file://")) {
        path = path["file://".len..];
        if (path.len >= 3 and path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == ':') {
            path = path[1..];
        }
    }
    if (std.mem.indexOfAny(u8, path, "?#")) |q_idx| {
        path = path[0..q_idx];
    }
    if (std.mem.indexOf(u8, path, "%20") != null) {
        if (arena.alloc(u8, path.len)) |unesc_buf| {
            var u_len: usize = 0;
            var k: usize = 0;
            while (k < path.len) {
                if (k + 2 < path.len and path[k] == '%' and path[k + 1] == '2' and path[k + 2] == '0') {
                    unesc_buf[u_len] = ' ';
                    u_len += 1;
                    k += 3;
                } else {
                    unesc_buf[u_len] = path[k];
                    u_len += 1;
                    k += 1;
                }
            }
            path = unesc_buf[0..u_len];
        } else |_| {}
    }
    if (std.mem.indexOfScalar(u8, path, '\\') != null) {
        if (arena.alloc(u8, path.len)) |slash_buf| {
            for (path, 0..) |ch, idx| {
                slash_buf[idx] = if (ch == '\\') '/' else ch;
            }
            path = slash_buf;
        } else |_| {}
    }
    if (std.mem.startsWith(u8, path, "~/") or std.mem.eql(u8, path, "~")) {
        if (platform.fs_util.getenv("HOME")) |home_z| {
            const home = std.mem.sliceTo(home_z, 0);
            const rest = if (path.len > 1) path[1..] else "";
            if (std.fmt.allocPrint(arena, "{s}{s}", .{ home, rest })) |expanded| {
                path = expanded;
            } else |_| {}
        }
    }
    while (std.mem.startsWith(u8, path, "./")) {
        path = path[2..];
    }
    if (path.len == 0) return "";

    const is_abs = path[0] == '/' or (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '/');
    if (is_abs) return path;

    if (base_dir.len > 0 and !std.mem.eql(u8, base_dir, ".")) {
        if (joinAndNormalizePath(arena, base_dir, path)) |joined| {
            if (fileExistsAsRegular(joined)) return joined;
            if (fileExistsAsRegular(path)) return path;
            return joined;
        } else |_| {}
    }
    return path;
}

const ImageDisplaySize = struct {
    disp_w: f32,
    disp_h: f32,
    raw_w: u32,
    raw_h: u32,
    has_image: bool,
};

fn computeImageDisplaySize(
    resolved_path: []const u8,
    spec_width: f32,
    spec_height: f32,
    max_w: f32,
    max_h: f32,
) ImageDisplaySize {
    const dims = root.queryImageDimensions(resolved_path, "") orelse return .{
        .disp_w = 0.0,
        .disp_h = 0.0,
        .raw_w = 0,
        .raw_h = 0,
        .has_image = false,
    };
    if (dims.width == 0 or dims.height == 0) {
        return .{
            .disp_w = 0.0,
            .disp_h = 0.0,
            .raw_w = 0,
            .raw_h = 0,
            .has_image = false,
        };
    }

    const raw_w: f32 = @floatFromInt(dims.width);
    const raw_h: f32 = @floatFromInt(dims.height);
    var target_w: f32 = raw_w;
    var target_h: f32 = raw_h;
    if (spec_width > 0.0 and spec_height > 0.0) {
        target_w = spec_width;
        target_h = spec_height;
    } else if (spec_width > 0.0) {
        target_w = spec_width;
        target_h = spec_width * (raw_h / raw_w);
    } else if (spec_height > 0.0) {
        target_h = spec_height;
        target_w = spec_height * (raw_w / raw_h);
    }

    const safe_max_w = @max(40.0, max_w);
    const safe_max_h = @max(40.0, max_h);
    const scale = @min(@as(f32, 1.0), @min(safe_max_w / @max(1.0, target_w), safe_max_h / @max(1.0, target_h)));
    return .{
        .disp_w = @max(16.0, target_w * scale),
        .disp_h = @max(12.0, target_h * scale),
        .raw_w = dims.width,
        .raw_h = dims.height,
        .has_image = true,
    };
}

fn cleanLinkLabel(arena: std.mem.Allocator, raw_label: []const u8) ![]const u8 {
    var trimmed = std.mem.trim(u8, raw_label, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '`' and trimmed[trimmed.len - 1] == '`') {
        trimmed = trimmed[1 .. trimmed.len - 1];
    }
    if (trimmed.len >= 4 and
        ((std.mem.startsWith(u8, trimmed, "**") and std.mem.endsWith(u8, trimmed, "**")) or
            (std.mem.startsWith(u8, trimmed, "__") and std.mem.endsWith(u8, trimmed, "__"))))
    {
        trimmed = trimmed[2 .. trimmed.len - 2];
    }
    if (std.mem.indexOfScalar(u8, trimmed, '`') == null) return trimmed;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (trimmed) |ch| {
        if (ch != '`') try out.append(arena, ch);
    }
    return out.items;
}

/// Finds the closing delimiter `delim` (`***`, `___`, `**`, `__`, `~~`, `*`, `_`) starting at `start`,
/// skipping over inline code spans (`` `...` ``), markdown links (`[...](...)`), and inline math (`$...$`)
/// so characters inside URLs, math, or code spans never prematurely close emphasis.
fn findClosingDelimiter(text: []const u8, start: usize, delim: []const u8) ?usize {
    var i = start;
    while (i + delim.len <= text.len) {
        if (text[i] == '\\' and i + 1 < text.len) {
            if (matchInlineMath(text, i)) |m| {
                i = m.end_pos;
                continue;
            }
            i += 2;
            continue;
        }
        if (text[i] == '`') {
            var tick_len: usize = 1;
            while (i + tick_len < text.len and text[i + tick_len] == '`') : (tick_len += 1) {}
            if (findBacktickRun(text, i + tick_len, tick_len)) |close_tick| {
                i = close_tick + tick_len;
                continue;
            }
            i += tick_len;
            continue;
        }
        if (text[i] == '!') {
            if (matchMarkdownImage(text, i)) |img| {
                i = img.end_pos;
                continue;
            }
        }
        if (text[i] == '[') {
            if (matchLinkedMarkdownImage(text, i)) |limg| {
                i = limg.end_pos;
                continue;
            }
            if (matchMarkdownLink(text, i)) |lnk| {
                i = lnk.end_pos;
                continue;
            }
        }
        if (text[i] == '$') {
            if (matchInlineMath(text, i)) |m| {
                i = m.end_pos;
                continue;
            }
        }
        if (std.mem.eql(u8, text[i .. i + delim.len], delim)) {
            if (i > start and (text[i - 1] == ' ' or text[i - 1] == '\t')) {
                i += 1;
                continue;
            }
            // For single `*` or `_`, don't match `**` or `__` as a single closing delimiter
            if (delim.len == 1) {
                if (i + 1 < text.len and text[i + 1] == delim[0]) {
                    i += 2;
                    continue;
                }
                if (delim[0] == '_' and i + 1 < text.len and std.ascii.isAlphanumeric(text[i + 1])) {
                    i += 1;
                    continue;
                }
            } else if (delim.len == 2 and (delim[0] == '*' or delim[0] == '_')) {
                if (delim[0] == '_' and i + 2 < text.len and std.ascii.isAlphanumeric(text[i + 2])) {
                    i += 1;
                    continue;
                }
            }
            return i;
        }
        i += 1;
    }
    return null;
}

fn parseInlineSpansInto(
    arena: std.mem.Allocator,
    text: []const u8,
    default_style: InlineStyle,
    spans: *std.ArrayListUnmanaged(InlineSpan),
) !void {
    var plain_start: usize = 0;
    var i: usize = 0;

    while (i < text.len) {
        // 0. Backslash escapes (`\$`, `\*`, `\_`, etc.) and LaTeX inline math (`\(...\)`, `\[...\]`)
        if (text[i] == '\\' and i + 1 < text.len) {
            if (matchInlineMath(text, i)) |m| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                const formatted = try formatLatexMath(arena, m.content);
                if (formatted.len > 0) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = formatted });
                }
                i = m.end_pos;
                plain_start = i;
                continue;
            }
            const next_ch = text[i + 1];
            if (next_ch == '$' or next_ch == '*' or next_ch == '_' or next_ch == '~' or next_ch == '`' or next_ch == '\\' or next_ch == '[' or next_ch == ']' or next_ch == '!') {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[i + 1 .. i + 2] });
                i += 2;
                plain_start = i;
                continue;
            }
        }

        // 1. Inline code (`...` or ``...``)
        if (text[i] == '`') {
            var tick_len: usize = 1;
            while (i + tick_len < text.len and text[i + tick_len] == '`') : (tick_len += 1) {}
            if (findBacktickRun(text, i + tick_len, tick_len)) |close_idx| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                var code_slice = text[i + tick_len .. close_idx];
                if (tick_len > 1 and code_slice.len >= 2 and code_slice[0] == ' ' and code_slice[code_slice.len - 1] == ' ') {
                    code_slice = code_slice[1 .. code_slice.len - 1];
                }
                try spans.append(arena, .{ .style = .code, .text = code_slice });
                i = close_idx + tick_len;
                plain_start = i;
                continue;
            }
            i += tick_len;
            continue;
        }

        // 1b. Inline LaTeX math (`$...$` or `$$...$$`)
        if (text[i] == '$') {
            if (matchInlineMath(text, i)) |m| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                const formatted = try formatLatexMath(arena, m.content);
                if (formatted.len > 0) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = formatted });
                }
                i = m.end_pos;
                plain_start = i;
                continue;
            }
        }

        // 1c. Inline Image (![alt](url))
        if (text[i] == '!') {
            if (matchMarkdownImage(text, i)) |img| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                const disp = if (img.alt.len > 0) img.alt else if (img.title.len > 0) img.title else "image";
                try spans.append(arena, .{
                    .style = .image,
                    .text = disp,
                    .link_url = img.link_url,
                    .image_url = img.url,
                });
                i = img.end_pos;
                plain_start = i;
                continue;
            }
        }

        // 1d. HTML tags: `<kbd>...</kbd>`, `<br>`, `<https://...>` autolinks
        if (text[i] == '<') {
            if (matchKbdTag(text, i)) |kbd| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                try spans.append(arena, .{ .style = .kbd, .text = kbd.label });
                i = kbd.end_pos;
                plain_start = i;
                continue;
            }
            if (matchBrTag(text, i)) |br_end| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                try spans.append(arena, .{ .style = .line_break, .text = "" });
                i = br_end;
                plain_start = i;
                continue;
            }
            if (matchAngleAutolink(text, i)) |auto_lnk| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                try spans.append(arena, .{ .style = .link, .text = auto_lnk.url, .link_url = auto_lnk.url });
                i = auto_lnk.end_pos;
                plain_start = i;
                continue;
            }
        }

        // 1e. Bare HTTP/HTTPS autolinks
        if (text[i] == 'h' or text[i] == 'H') {
            if (matchBareAutolink(text, i)) |bare_lnk| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                try spans.append(arena, .{ .style = .link, .text = bare_lnk.url, .link_url = bare_lnk.url });
                i = bare_lnk.end_pos;
                plain_start = i;
                continue;
            }
        }

        // 1f. HTML named entities (`&mdash;`, `&rarr;`, `&amp;`, etc.)
        if (text[i] == '&') {
            if (matchHtmlEntity(text, i)) |ent| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = ent.repl });
                i = ent.end_pos;
                plain_start = i;
                continue;
            }
        }

        // 2. Linked Image ([![alt](img_url)](link_url)) or Link ([label](url))
        if (text[i] == '[') {
            if (matchLinkedMarkdownImage(text, i)) |limg| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                const disp = if (limg.alt.len > 0) limg.alt else if (limg.title.len > 0) limg.title else "image";
                try spans.append(arena, .{
                    .style = .image,
                    .text = disp,
                    .link_url = limg.link_url,
                    .image_url = limg.url,
                });
                i = limg.end_pos;
                plain_start = i;
                continue;
            }
            if (matchMarkdownLink(text, i)) |lnk| {
                if (i > plain_start) {
                    try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                }
                const label = try cleanLinkLabel(arena, lnk.label);
                try spans.append(arena, .{
                    .style = .link,
                    .text = if (label.len > 0) label else lnk.url,
                    .link_url = lnk.url,
                });
                i = lnk.end_pos;
                plain_start = i;
                continue;
            }
        }

        // 2b. Bold-Italic (***...*** or ___...___)
        if (i + 2 < text.len and ((text[i] == '*' and text[i + 1] == '*' and text[i + 2] == '*') or (text[i] == '_' and text[i + 1] == '_' and text[i + 2] == '_'))) {
            const is_underscore = (text[i] == '_');
            const word_boundary_ok = !is_underscore or (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]));
            if (word_boundary_ok and i + 3 < text.len and text[i + 3] != ' ' and text[i + 3] != '\t') {
                const delim3 = text[i .. i + 3];
                if (findClosingDelimiter(text, i + 3, delim3)) |close_idx| {
                    if (close_idx > i + 3) {
                        if (i > plain_start) {
                            try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                        }
                        try parseInlineSpansInto(arena, text[i + 3 .. close_idx], .bold_italic, spans);
                        i = close_idx + 3;
                        plain_start = i;
                        continue;
                    }
                }
            }
        }

        // 3. Bold (**...** or __...__) — recursively parses links, math & code inside bold!
        if (i + 1 < text.len and ((text[i] == '*' and text[i + 1] == '*') or (text[i] == '_' and text[i + 1] == '_'))) {
            const is_underscore = (text[i] == '_');
            const word_boundary_ok = !is_underscore or (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]));
            if (word_boundary_ok and i + 2 < text.len and text[i + 2] != ' ' and text[i + 2] != '\t') {
                const delim = text[i .. i + 2];
                if (findClosingDelimiter(text, i + 2, delim)) |close_idx| {
                    if (close_idx > i + 2) {
                        if (i > plain_start) {
                            try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                        }
                        const inner_style: InlineStyle = if (default_style == .italic or default_style == .bold_italic) .bold_italic else .bold;
                        try parseInlineSpansInto(arena, text[i + 2 .. close_idx], inner_style, spans);
                        i = close_idx + 2;
                        plain_start = i;
                        continue;
                    }
                }
            }
        }

        // 4. Strikethrough (~~...~~)
        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (i + 2 < text.len and text[i + 2] != ' ' and text[i + 2] != '\t') {
                if (findClosingDelimiter(text, i + 2, "~~")) |close_idx| {
                    if (close_idx > i + 2) {
                        if (i > plain_start) {
                            try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                        }
                        try parseInlineSpansInto(arena, text[i + 2 .. close_idx], .strikethrough, spans);
                        i = close_idx + 2;
                        plain_start = i;
                        continue;
                    }
                }
            }
        }

        // 5. Italic (*...* or _..._) — avoids intraword `snake_case` underscores
        if (text[i] == '*' or text[i] == '_') {
            const delim_ch = text[i];
            const word_boundary_ok = (delim_ch != '_') or (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]));
            if (word_boundary_ok and i + 1 < text.len and text[i + 1] != ' ' and text[i + 1] != '\t' and text[i + 1] != delim_ch) {
                if (findClosingDelimiter(text, i + 1, text[i .. i + 1])) |close_idx| {
                    if (close_idx > i + 1) {
                        if (i > plain_start) {
                            try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..i] });
                        }
                        const inner_style: InlineStyle = if (default_style == .bold or default_style == .bold_italic) .bold_italic else .italic;
                        try parseInlineSpansInto(arena, text[i + 1 .. close_idx], inner_style, spans);
                        i = close_idx + 1;
                        plain_start = i;
                        continue;
                    }
                }
            }
        }

        i += 1;
    }

    if (plain_start < text.len) {
        try appendOrCoalesceSpan(arena, spans, .{ .style = default_style, .text = text[plain_start..] });
    }
}

// ============================================================================
// Word-Wrapping Inline Layout Engine
// ============================================================================

fn attachedSuffixWidth(uic: *Context, spans: []const InlineSpan, after_idx: usize, font_body: Font) f32 {
    if (after_idx >= spans.len) return 0.0;
    const next_span = spans[after_idx];
    if (next_span.style == .code or next_span.style == .image or next_span.text.len == 0 or next_span.text[0] == ' ') return 0.0;
    var end: usize = 0;
    while (end < next_span.text.len and next_span.text[end] != ' ') : (end += 1) {}
    if (end == 0 or end > 6) return 0.0;
    return uic.measureTextCached(font_body, next_span.text[0..end]);
}

pub fn wrapInlineSpans(
    uic: *Context,
    spans: []const InlineSpan,
    font_body: Font,
    font_mono: Font,
    max_width: f32,
) []const WrappedLine {
    return wrapInlineSpansEx(uic, spans, font_body, font_mono, max_width, "");
}

fn spanMeasureFont(
    style: InlineStyle,
    font_body: Font,
    font_bold: ?Font,
    font_italic: ?Font,
    font_bold_italic: ?Font,
) struct { font: Font, extra_pad: f32 } {
    return switch (style) {
        .bold => if (font_bold) |bf|
            .{ .font = bf, .extra_pad = 0.0 }
        else
            .{ .font = font_body, .extra_pad = 0.5 },
        .italic => if (font_italic) |itf|
            .{ .font = itf, .extra_pad = 0.0 }
        else
            .{ .font = font_body, .extra_pad = 0.0 },
        .bold_italic => if (font_bold_italic) |bif|
            .{ .font = bif, .extra_pad = 0.0 }
        else if (font_bold) |bf|
            .{ .font = bf, .extra_pad = 0.0 }
        else
            .{ .font = font_body, .extra_pad = 0.5 },
        else => .{ .font = font_body, .extra_pad = 0.0 },
    };
}

pub fn wrapInlineSpansEx(
    uic: *Context,
    spans: []const InlineSpan,
    font_body: Font,
    font_mono: Font,
    max_width: f32,
    base_dir: []const u8,
) []const WrappedLine {
    const is_zoom_body = if (uic.md_zoom_fonts) |zf| (font_body.ptr == zf.body.ptr) else false;
    const is_body_base = (font_body.ptr == uic.font_body.ptr);
    return wrapInlineSpansStyled(
        uic,
        spans,
        font_body,
        if (is_zoom_body) uic.md_zoom_fonts.?.body_bold else if (is_body_base) uic.font_body_bold else null,
        if (is_zoom_body) uic.md_zoom_fonts.?.body_italic else if (is_body_base) uic.font_body_italic else null,
        if (is_zoom_body) uic.md_zoom_fonts.?.body_bold_italic else if (is_body_base) uic.font_body_bold_italic else null,
        font_mono,
        max_width,
        base_dir,
    );
}

fn inlinePillMargins(cursor_x: f32, prev_text: []const u8, next_text: []const u8) struct { left: f32, right: f32 } {
    var left_m: f32 = if (cursor_x > 0.5) 2.0 else 0.0;
    if (prev_text.len > 0) {
        const last_ch = prev_text[prev_text.len - 1];
        if (last_ch == '(' or last_ch == '[' or last_ch == '/' or last_ch == '"' or last_ch == '\'') {
            left_m = 0.0;
        }
    }
    var right_m: f32 = 2.0;
    if (next_text.len > 0) {
        const first_ch = next_text[0];
        if (first_ch == ')' or first_ch == ']' or first_ch == ',' or first_ch == '.' or
            first_ch == ':' or first_ch == ';' or first_ch == '?' or first_ch == '!' or first_ch == '"')
        {
            right_m = 0.0;
        }
    }
    return .{ .left = left_m, .right = right_m };
}

pub fn wrapInlineSpansStyled(
    uic: *Context,
    spans: []const InlineSpan,
    font_body: Font,
    font_bold: ?Font,
    font_italic: ?Font,
    font_bold_italic: ?Font,
    font_mono: Font,
    max_width: f32,
    base_dir: []const u8,
) []const WrappedLine {
    const safe_max_w = @max(60.0, max_width);
    const space_w = uic.measureTextCached(font_body, " ");

    var lines: std.ArrayListUnmanaged(WrappedLine) = .empty;
    var cur_frags: std.ArrayListUnmanaged(WrappedFragment) = .empty;
    var cursor_x: f32 = 0;

    for (spans, 0..) |span, span_idx| {
        if (span.style == .line_break) {
            lines.append(uic.arena, .{
                .fragments = cur_frags.toOwnedSlice(uic.arena) catch &.{},
                .total_width = cursor_x,
            }) catch {};
            cur_frags = .empty;
            cursor_x = 0;
            continue;
        }
        if (span.text.len == 0 and span.style != .image) continue;

        if (span.style == .image) {
            const inline_h: f32 = 20.0;
            const resolved = resolveMarkdownImagePath(uic.arena, span.image_url, base_dir);
            const img_w: f32 = if (root.queryImageDimensions(resolved, "")) |dims| blk: {
                if (dims.width > 0 and dims.height > 0) {
                    const aspect = @as(f32, @floatFromInt(dims.width)) / @as(f32, @floatFromInt(dims.height));
                    break :blk std.math.clamp(inline_h * aspect, 16.0, @min(safe_max_w, 260.0));
                }
                const lbl = if (span.text.len > 0) span.text else "image";
                break :blk std.math.clamp(uic.measureTextCached(font_body, lbl) + 22.0, 48.0, safe_max_w);
            } else blk: {
                const lbl = if (span.text.len > 0) span.text else "image";
                break :blk std.math.clamp(uic.measureTextCached(font_body, lbl) + 22.0, 48.0, safe_max_w);
            };

            if (cursor_x > 0.0 and cursor_x + img_w > safe_max_w and cur_frags.items.len > 0) {
                lines.append(uic.arena, .{
                    .fragments = cur_frags.toOwnedSlice(uic.arena) catch &.{},
                    .total_width = cursor_x,
                }) catch {};
                cur_frags = .empty;
                cursor_x = 0.0;
            }

            cur_frags.append(uic.arena, .{
                .style = .image,
                .text = span.text,
                .link_url = span.link_url,
                .image_url = span.image_url,
                .x_offset = cursor_x,
                .width = img_w,
            }) catch {};
            cursor_x += img_w + 3.0;
            continue;
        }

        if (span.style == .code or span.style == .kbd) {
            const code_text_w = uic.measureTextCached(font_mono, span.text);
            const suffix_w = attachedSuffixWidth(uic, spans, span_idx + 1, font_body);
            const prev_frag_txt: []const u8 = if (cur_frags.items.len > 0) cur_frags.items[cur_frags.items.len - 1].text else "";
            const next_span_txt: []const u8 = if (span_idx + 1 < spans.len) spans[span_idx + 1].text else "";
            const margins_pre = inlinePillMargins(cursor_x, prev_frag_txt, next_span_txt);
            const pad_extra: f32 = if (span.style == .kbd) 14.0 else 9.0;
            const inline_pill_w = code_text_w + pad_extra + margins_pre.left + margins_pre.right;

            if (cursor_x > 0 and cursor_x + inline_pill_w + suffix_w > safe_max_w) {
                var carried_prefix: ?WrappedFragment = null;
                if (cur_frags.items.len > 0) {
                    const last_f = cur_frags.items[cur_frags.items.len - 1];
                    if (last_f.style != .code and last_f.style != .kbd and
                        last_f.x_offset + last_f.width >= cursor_x - 0.1 and
                        last_f.text.len >= 1 and last_f.text.len <= 2 and
                        (last_f.text[0] == '(' or last_f.text[0] == '['))
                    {
                        carried_prefix = cur_frags.pop();
                        cursor_x = last_f.x_offset;
                    }
                }
                if (cur_frags.items.len > 0) {
                    lines.append(uic.arena, .{
                        .fragments = cur_frags.toOwnedSlice(uic.arena) catch &.{},
                        .total_width = cursor_x,
                    }) catch {};
                    cur_frags = .empty;
                }
                cursor_x = 0;
                if (carried_prefix) |cp| {
                    cur_frags.append(uic.arena, .{
                        .style = cp.style,
                        .text = cp.text,
                        .link_url = cp.link_url,
                        .x_offset = 0,
                        .width = cp.width,
                    }) catch {};
                    cursor_x = cp.width;
                }
            }

            const post_prev_txt: []const u8 = if (cur_frags.items.len > 0) cur_frags.items[cur_frags.items.len - 1].text else "";
            const margins = inlinePillMargins(cursor_x, post_prev_txt, next_span_txt);
            const pill_w = code_text_w + pad_extra + margins.left + margins.right;

            cur_frags.append(uic.arena, .{
                .style = span.style,
                .text = span.text,
                .link_url = "",
                .x_offset = cursor_x,
                .width = pill_w,
            }) catch {};
            cursor_x += pill_w;
            continue;
        }

        const mf = spanMeasureFont(span.style, font_body, font_bold, font_italic, font_bold_italic);

        // Group consecutive words of this span that fit on the current line into a single slice
        var pos: usize = 0;
        var run_start: ?usize = null;
        var run_end: usize = 0;
        var run_x: f32 = cursor_x;
        var run_w: f32 = 0;

        while (pos < span.text.len) {
            // Preserve leading space if at the start of a span after another inline span
            if (span.text[pos] == ' ') {
                if (run_start == null and cursor_x > 0) {
                    cursor_x += space_w;
                    run_x = cursor_x;
                }
                pos += 1;
                continue;
            }

            var word_end = pos;
            while (word_end < span.text.len and span.text[word_end] != ' ') {
                word_end += 1;
            }
            const has_trailing_space = (word_end < span.text.len and span.text[word_end] == ' ');
            const word_slice = span.text[pos..word_end];

            // If this word is a trailing opening parenthesis/bracket right before a `.code` or `.kbd` span,
            // flush the preceding words in `run_start` first so the opening delimiter can wrap with it.
            if (!has_trailing_space and word_end == span.text.len and
                span_idx + 1 < spans.len and (spans[span_idx + 1].style == .code or spans[span_idx + 1].style == .kbd) and
                word_slice.len >= 1 and word_slice.len <= 2 and
                (word_slice[0] == '(' or word_slice[0] == '[') and
                run_start != null)
            {
                cur_frags.append(uic.arena, .{
                    .style = span.style,
                    .text = span.text[run_start.?..run_end],
                    .link_url = span.link_url,
                    .x_offset = run_x,
                    .width = run_w,
                }) catch {};
                cursor_x = run_x + run_w + space_w;
                run_start = null;
                run_x = cursor_x;
                run_w = 0;
            }

            const candidate_start = run_start orelse pos;
            const candidate_slice = span.text[candidate_start..word_end];
            const candidate_w = uic.measureTextCached(mf.font, candidate_slice) + mf.extra_pad;

            if (run_x + candidate_w > safe_max_w and (run_start != null or cursor_x > 0)) {
                // Flush active run if any
                if (run_start) |rs| {
                    cur_frags.append(uic.arena, .{
                        .style = span.style,
                        .text = span.text[rs..run_end],
                        .link_url = span.link_url,
                        .x_offset = run_x,
                        .width = run_w,
                    }) catch {};
                    cursor_x = run_x + run_w;
                }

                // Flush current line and wrap to next line
                lines.append(uic.arena, .{
                    .fragments = cur_frags.toOwnedSlice(uic.arena) catch &.{},
                    .total_width = cursor_x,
                }) catch {};
                cur_frags = .empty;
                cursor_x = 0;

                // Start new run on the new line with the current word
                run_start = pos;
                run_end = word_end;
                run_x = 0;
                run_w = uic.measureTextCached(mf.font, word_slice) + mf.extra_pad;
            } else {
                run_start = candidate_start;
                run_end = word_end;
                run_w = candidate_w;
            }

            // If a single word on a fresh line still exceeds `safe_max_w`, split it at grapheme boundaries
            if (run_start != null and run_start.? == pos and run_x == 0 and run_w > safe_max_w) {
                var sub_start = pos;
                while (sub_start < word_end) {
                    const rem = span.text[sub_start..word_end];
                    const rem_w = uic.measureTextCached(mf.font, rem);
                    if (rem_w <= safe_max_w) {
                        run_start = sub_start;
                        run_end = word_end;
                        run_x = 0;
                        run_w = rem_w;
                        break;
                    }
                    var split_pos = root.code_editor_mod.nextGraphemeBoundary(span.text, sub_start);
                    var fit_end = split_pos;
                    var fit_w = uic.measureTextCached(mf.font, span.text[sub_start..fit_end]);
                    while (split_pos < word_end) {
                        const next_p = root.code_editor_mod.nextGraphemeBoundary(span.text, split_pos);
                        const w = uic.measureTextCached(mf.font, span.text[sub_start..next_p]);
                        if (w > safe_max_w) break;
                        fit_end = next_p;
                        fit_w = w;
                        split_pos = next_p;
                    }
                    cur_frags.append(uic.arena, .{
                        .style = span.style,
                        .text = span.text[sub_start..fit_end],
                        .link_url = span.link_url,
                        .x_offset = 0,
                        .width = fit_w,
                    }) catch {};
                    lines.append(uic.arena, .{
                        .fragments = cur_frags.toOwnedSlice(uic.arena) catch &.{},
                        .total_width = fit_w,
                    }) catch {};
                    cur_frags = .empty;
                    cursor_x = 0;
                    sub_start = fit_end;
                }
                if (sub_start >= word_end) {
                    run_start = null;
                }
            }

            pos = word_end;
            if (has_trailing_space) {
                while (pos < span.text.len and span.text[pos] == ' ') {
                    pos += 1;
                }
                if (pos == span.text.len) {
                    // Trailing space(s) at the very end of the span
                    if (run_start) |rs| {
                        cur_frags.append(uic.arena, .{
                            .style = span.style,
                            .text = span.text[rs..run_end],
                            .link_url = span.link_url,
                            .x_offset = run_x,
                            .width = run_w,
                        }) catch {};
                        cursor_x = run_x + run_w + space_w;
                        run_start = null;
                    }
                }
            }
        }

        if (run_start) |rs| {
            cur_frags.append(uic.arena, .{
                .style = span.style,
                .text = span.text[rs..run_end],
                .link_url = span.link_url,
                .x_offset = run_x,
                .width = run_w,
            }) catch {};
            cursor_x = run_x + run_w;
        }
    }

    if (cur_frags.items.len > 0) {
        lines.append(uic.arena, .{
            .fragments = cur_frags.toOwnedSlice(uic.arena) catch &.{},
            .total_width = cursor_x,
        }) catch {};
    }

    return lines.items;
}

fn drawSearchHighlights(
    uic: *Context,
    font: Font,
    text: []const u8,
    draw_x: f32,
    row_top: f32,
    line_h: f32,
    query: []const u8,
) void {
    if (query.len == 0 or text.len < query.len) return;
    var pos: usize = 0;
    while (root.indexOfIgnoreCasePos(text, pos, query)) |m_start| {
        const m_end = m_start + query.len;
        const prefix_w = if (m_start > 0) uic.measureTextCached(font, text[0..m_start]) else 0.0;
        const match_w = uic.measureTextCached(font, text[m_start..m_end]);
        uic.paint.setStyle(.fill);
        uic.paint.setColor(Color.argb(95, 245, 158, 11));
        uic.canvas.drawRoundRect(
            Rect.xywh(draw_x + prefix_w - 1.0, row_top + 2.0, @max(4.0, match_w + 2.0), @max(6.0, line_h - 4.0)),
            2.5,
            2.5,
            uic.paint,
        );
        pos = m_end;
    }
}

pub fn drawWrappedLine(
    uic: *Context,
    wline: WrappedLine,
    base_x: f32,
    row_top: f32,
    line_height: f32,
    default_text_color: u32,
    force_bold: bool,
    font_body: Font,
    font_mono: Font,
    options: MarkdownOptions,
    block_idx: usize,
    line_idx: usize,
    result: *MarkdownResult,
) void {
    const baseline_y = row_top + line_height * 0.72;
    const paint = uic.paint;
    const canvas = uic.canvas;
    const is_zoom_body = if (uic.md_zoom_fonts) |zf| (font_body.ptr == zf.body.ptr) else false;
    const is_body_base = (font_body.ptr == (options.font_body orelse uic.font_body).ptr);
    const bold_font: ?Font = if (is_zoom_body)
        uic.md_zoom_fonts.?.body_bold
    else if (is_body_base)
        (options.font_body_bold orelse uic.font_body_bold)
    else
        null;
    const italic_font: ?Font = if (is_zoom_body)
        uic.md_zoom_fonts.?.body_italic
    else if (is_body_base)
        (options.font_body_italic orelse uic.font_body_italic)
    else
        null;
    const bold_italic_font: ?Font = if (is_zoom_body)
        uic.md_zoom_fonts.?.body_bold_italic
    else if (is_body_base)
        (options.font_body_bold_italic orelse uic.font_body_bold_italic)
    else
        null;

    for (wline.fragments, 0..) |frag, frag_idx| {
        if (uic.pass == .input and frag.style != .link and frag.style != .image) continue;
        const fx = base_x + frag.x_offset;

        if (frag.style == .image) {
            const img_rect = Rect.xywh(fx, row_top + 1.0, @max(12.0, frag.width), @max(12.0, line_height - 2.0));
            const resolved_path = resolveMarkdownImagePath(uic.arena, frag.image_url, options.base_dir);
            const click_target = if (frag.link_url.len > 0)
                frag.link_url
            else if (resolved_path.len > 0)
                resolved_path
            else
                frag.image_url;
            const img_wid = uic.resolveIdAndLabel(uic.fmt("{s}_img_{d}_{d}_{d}", .{ options.id_salt, block_idx, line_idx, frag_idx })).wid;
            const clicked = if (click_target.len > 0) uic.trackInteraction(img_wid, img_rect, img_rect) else false;
            const hovered = (click_target.len > 0 and uic.hot_id == img_wid);
            if (hovered) {
                result.hovered_link = click_target;
                uic.setCursor(.pointing_hand);
            }
            if (clicked) {
                result.clicked_link = click_target;
                uic.invalidateWindow();
            }

            if (uic.shouldPaint(img_rect)) {
                if (root.drawMarkdownImage(uic, img_rect, resolved_path, "", 3.5)) {
                    if (hovered) {
                        paint.setStyle(.stroke);
                        paint.setStrokeWidth(1.0);
                        paint.setColor(uic.theme.accent);
                        canvas.drawRoundRect(img_rect, 3.5, 3.5, paint);
                    }
                } else {
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(29, 30, 33));
                    canvas.drawRoundRect(img_rect, 4.0, 4.0, paint);
                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(1.0);
                    paint.setColor(if (hovered) uic.theme.accent else uic.theme.border_subtle);
                    canvas.drawRoundRect(img_rect, 4.0, 4.0, paint);

                    const save_cnt = canvas.save();
                    defer canvas.restoreToCount(save_cnt);
                    canvas.clipRect(Rect.ltrb(img_rect.left + 4.0, img_rect.top, img_rect.right - 4.0, img_rect.bottom), .intersect, false);
                    paint.setStyle(.fill);
                    paint.setColor(uic.theme.text_muted);
                    const pill_lbl = if (frag.text.len > 0) frag.text else "image";
                    uic.drawTextCached(font_body, pill_lbl, img_rect.left + 6.0, baseline_y);
                }
            }
            continue;
        }

        if (frag.style == .link) {
            const link_rect = Rect.xywh(fx, row_top, frag.width, line_height);
            const link_wid = root.id(uic.fmt("{s}_lnk_{d}_{d}_{d}", .{ options.id_salt, block_idx, line_idx, frag_idx }));
            const clicked = uic.trackInteraction(link_wid, link_rect, link_rect);
            const hovered = (uic.hot_id == link_wid);
            if (hovered) {
                result.hovered_link = frag.link_url;
                uic.setCursor(.pointing_hand);
            }
            if (clicked) {
                result.clicked_link = frag.link_url;
                uic.invalidateWindow();
            }

            if (uic.shouldPaint(link_rect)) {
                drawSearchHighlights(uic, font_body, frag.text, fx, row_top, line_height, options.search_query);
                const link_color = if (hovered) Color.rgb(121, 192, 255) else uic.theme.accent_hover;
                paint.setStyle(.fill);
                paint.setColor(link_color);
                uic.drawTextCached(font_body, frag.text, fx, baseline_y);

                // Underline
                const underline_y = baseline_y + 2.5;
                paint.setColor(if (hovered) link_color else Color.argb(145, 56, 139, 253));
                canvas.drawRect(Rect.xywh(fx, underline_y, frag.width, 1.2), paint);
            }
            continue;
        }

        const frag_rect = Rect.xywh(fx, row_top, frag.width, line_height);
        if (!uic.shouldPaint(frag_rect)) continue;

        switch (frag.style) {
            .plain => {
                drawSearchHighlights(uic, font_body, frag.text, fx, row_top, line_height, options.search_query);
                paint.setStyle(.fill);
                paint.setColor(default_text_color);
                uic.drawTextCached(font_body, frag.text, fx, baseline_y);
                if (force_bold) {
                    uic.drawTextCached(font_body, frag.text, fx + 0.45, baseline_y);
                }
            },
            .bold => {
                const bf = bold_font orelse font_body;
                drawSearchHighlights(uic, bf, frag.text, fx, row_top, line_height, options.search_query);
                paint.setStyle(.fill);
                paint.setColor(Color.white);
                uic.drawTextCached(bf, frag.text, fx, baseline_y);
                if (bold_font == null) {
                    uic.drawTextCached(font_body, frag.text, fx + 0.45, baseline_y);
                }
            },
            .italic => {
                if (italic_font) |itf| {
                    drawSearchHighlights(uic, itf, frag.text, fx, row_top, line_height, options.search_query);
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(214, 220, 230));
                    uic.drawTextCached(itf, frag.text, fx, baseline_y);
                } else {
                    drawSearchHighlights(uic, font_body, frag.text, fx, row_top, line_height, options.search_query);
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(214, 220, 230));
                    const save_cnt = canvas.save();
                    canvas.translate(fx, baseline_y);
                    canvas.skew(-0.20, 0.0);
                    uic.drawTextCached(font_body, frag.text, 0.0, 0.0);
                    canvas.restoreToCount(save_cnt);
                }
            },
            .bold_italic => {
                if (bold_italic_font) |bif| {
                    drawSearchHighlights(uic, bif, frag.text, fx, row_top, line_height, options.search_query);
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(244, 246, 250));
                    uic.drawTextCached(bif, frag.text, fx, baseline_y);
                } else {
                    const bf = bold_font orelse font_body;
                    drawSearchHighlights(uic, bf, frag.text, fx, row_top, line_height, options.search_query);
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(244, 246, 250));
                    const save_cnt = canvas.save();
                    canvas.translate(fx, baseline_y);
                    canvas.skew(-0.20, 0.0);
                    uic.drawTextCached(bf, frag.text, 0.0, 0.0);
                    if (bold_font == null) {
                        uic.drawTextCached(bf, frag.text, 0.45, 0.0);
                    }
                    canvas.restoreToCount(save_cnt);
                }
            },
            .code => {
                const prev_ft = if (frag_idx > 0) wline.fragments[frag_idx - 1].text else "";
                const next_ft = if (frag_idx + 1 < wline.fragments.len) wline.fragments[frag_idx + 1].text else "";
                const margins = inlinePillMargins(frag.x_offset, prev_ft, next_ft);
                const pill_h = @min(line_height - 4.0, @max(17.0, font_mono.getSize() * 1.75));
                const pill_top = @max(row_top + 1.5, baseline_y - font_mono.getSize() * 0.36 - pill_h * 0.5);
                const pill_r = Rect.xywh(
                    fx + margins.left,
                    pill_top,
                    @max(8.0, frag.width - margins.left - margins.right),
                    pill_h,
                );
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(40, 42, 46));
                canvas.drawRoundRect(pill_r, 4.5, 4.5, paint);

                paint.setStyle(.stroke);
                paint.setStrokeWidth(1.0);
                paint.setColor(Color.argb(120, 74, 77, 84));
                canvas.drawRoundRect(pill_r, 4.5, 4.5, paint);

                drawSearchHighlights(uic, font_mono, frag.text, fx + margins.left + 4.5, pill_top, pill_h, options.search_query);
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(125, 211, 252));
                uic.drawTextCached(font_mono, frag.text, fx + margins.left + 4.5, baseline_y - 0.5);
            },
            .kbd => {
                const prev_ft = if (frag_idx > 0) wline.fragments[frag_idx - 1].text else "";
                const next_ft = if (frag_idx + 1 < wline.fragments.len) wline.fragments[frag_idx + 1].text else "";
                const margins = inlinePillMargins(frag.x_offset, prev_ft, next_ft);
                const key_w = @max(14.0, frag.width - margins.left - margins.right);
                const key_h = @min(line_height - 3.5, @max(15.0, font_mono.getSize() * 1.65));
                const key_top = @max(row_top + 1.0, baseline_y - font_mono.getSize() * 0.36 - key_h * 0.5);
                const key_r = Rect.xywh(fx + margins.left, key_top, key_w, key_h);

                // Raised 2px bottom bevel shadow
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(22, 23, 26));
                canvas.drawRoundRect(Rect.xywh(key_r.left, key_r.top + 1.5, key_w, key_h), 4.0, 4.0, paint);

                paint.setColor(Color.rgb(44, 47, 52));
                canvas.drawRoundRect(key_r, 4.0, 4.0, paint);

                paint.setStyle(.stroke);
                paint.setStrokeWidth(1.0);
                paint.setColor(Color.rgb(86, 91, 100));
                canvas.drawRoundRect(key_r, 4.0, 4.0, paint);

                paint.setStyle(.fill);
                paint.setColor(Color.rgb(232, 236, 242));
                uic.drawTextCached(font_mono, frag.text, fx + margins.left + 7.0, baseline_y - 0.5);
            },
            .strikethrough => {
                drawSearchHighlights(uic, font_body, frag.text, fx, row_top, line_height, options.search_query);
                paint.setStyle(.fill);
                paint.setColor(uic.theme.text_muted);
                uic.drawTextCached(font_body, frag.text, fx, baseline_y);
                const strike_y = baseline_y - 4.5;
                canvas.drawRect(Rect.xywh(fx, strike_y, frag.width, 1.2), paint);
            },
            .link, .image, .line_break => unreachable,
        }
    }
}

// ============================================================================
// Block Renderers
// ============================================================================

fn maybeRecordScrollTarget(
    uic: *const Context,
    r: c.sk_rect_t,
    block_idx: usize,
    options: MarkdownOptions,
    result: *MarkdownResult,
) void {
    if (options.scroll_to_block_idx) |target_idx| {
        if (target_idx == block_idx and result.target_scroll_y == null) {
            result.target_scroll_y = uic.scrollOffsetForRectTop(r.top);
        }
    }
}

fn renderHeading(
    uic: *Context,
    h: anytype,
    fonts: ResolvedMarkdownFonts,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const level = h.level;
    const text = h.text;
    const zoom = std.math.clamp(options.zoom_scale, 0.75, 1.50);
    const font = switch (level) {
        1 => fonts.h1,
        2 => fonts.h2,
        3 => fonts.h3,
        4 => fonts.title,
        5 => fonts.body_bold orelse fonts.body,
        else => fonts.body_italic orelse fonts.body,
    };
    const row_h: f32 = switch (level) {
        1 => @max(34.0 * zoom, font.getSize() * 1.55),
        2 => @max(30.0 * zoom, font.getSize() * 1.68),
        3 => @max(25.0 * zoom, font.getSize() * 1.72),
        4 => @max(23.0 * zoom, options.line_height * 1.04),
        else => @max(21.0 * zoom, options.line_height),
    };
    const left_inset: f32 = switch (level) {
        1 => 12.0,
        2 => 10.0,
        else => 0.0,
    };
    const avail_w = @max(60.0, uic.availableWidth() - left_inset);
    const font_q: i32 = @intFromFloat(@round(font.getSize() * 10.0));
    const width_q: i32 = @as(i32, @intFromFloat(@round(avail_w * 4.0))) ^ (font_q *% 131);

    const extra_bottom: f32 = if (level <= 2) 4.0 * zoom else 0.0;
    const est_lines = estimateWrappedLineCount(text, avail_w);
    const est_h = @as(f32, @floatFromInt(est_lines)) * row_h + extra_bottom;

    if (options.scroll_to_heading.len == 0 and options.scroll_to_block_idx != block_idx and !isBlockNearViewport(uic, est_h) and h.cached_width_q != width_q) {
        const est_r = uic.nextRect(0, est_h);
        if (est_r.top <= uic.activeViewportY().top + 36.0) {
            result.active_heading_block_idx = block_idx;
        }
        return;
    }

    if (h.cached_width_q != width_q or h.cached_height <= 0.0 or h.cached_wrapped.len == 0) {
        const spans = parseInlineSpans(uic.arena, text) catch &[_]InlineSpan{.{ .style = .plain, .text = text }};
        const wrapped = wrapInlineSpansStyled(uic, spans, font, null, null, null, fonts.mono, avail_w, options.base_dir);
        const line_count = @max(wrapped.len, 1);
        h.cached_width_q = width_q;
        h.cached_wrapped = wrapped;
        h.cached_height = @as(f32, @floatFromInt(line_count)) * row_h + extra_bottom;
    }

    const total_h = h.cached_height;
    const wrapped = h.cached_wrapped;

    const r = uic.nextRect(0, total_h);
    if (r.top <= uic.activeViewportY().top + 36.0) {
        result.active_heading_block_idx = block_idx;
    }
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (options.scroll_to_heading.len > 0 and result.target_scroll_y == null) {
        if (headingMatchesSlug(text, options.scroll_to_heading)) {
            result.target_scroll_y = uic.scrollOffsetForRectTop(r.top);
        }
    }
    if (!uic.isRectInViewport(r)) return;
    if (uic.pass == .paint and !uic.shouldPaint(r)) return;

    const paint = uic.paint;
    const canvas = uic.canvas;

    if (uic.shouldPaint(r)) {
        // Left accent bar for H1 and H2
        if (level == 1) {
            paint.setStyle(.fill);
            paint.setColor(uic.theme.accent);
            canvas.drawRoundRect(Rect.xywh(r.left, r.top + 5.0, 4.0, @max(12.0, total_h - 12.0)), 2.0, 2.0, paint);
        } else if (level == 2) {
            paint.setStyle(.fill);
            paint.setColor(uic.theme.accent_hover);
            canvas.drawRoundRect(Rect.xywh(r.left, r.top + 6.0, 3.0, @max(10.0, total_h - 13.0)), 1.5, 1.5, paint);
        }
    }

    const fg = switch (level) {
        1 => Color.rgb(248, 250, 252),
        2 => Color.rgb(236, 242, 248),
        3 => Color.rgb(226, 232, 240),
        4 => Color.rgb(203, 213, 225),
        5 => Color.rgb(176, 188, 206),
        else => uic.theme.text_muted,
    };
    const need_faux_bold = (level <= 2 and !fonts.has_true_heading_fonts) or (level == 5 and fonts.body_bold == null);
    for (wrapped, 0..) |wline, line_idx| {
        const line_top = r.top + @as(f32, @floatFromInt(line_idx)) * row_h;
        drawWrappedLine(
            uic,
            wline,
            r.left + left_inset,
            line_top,
            row_h,
            fg,
            need_faux_bold,
            font,
            fonts.mono,
            options,
            block_idx,
            line_idx,
            result,
        );
    }

    // Subtle bottom divider rule for H1 and H2
    if (level <= 2 and uic.shouldPaint(r)) {
        paint.setStyle(.fill);
        paint.setColor(uic.theme.border_subtle);
        canvas.drawRect(Rect.xywh(r.left, r.bottom - 1.0, r.right - r.left, 1.0), paint);
    }
}

/// Fast zero-allocation line count estimator for off-screen blocks.
/// Returns `1` in O(1) when `text.len` cannot wrap within `avail_w`, or counts visible characters
/// (excluding Markdown link URLs and delimiter characters) for longer off-screen paragraphs.
fn estimateWrappedLineCount(text: []const u8, avail_w: f32) usize {
    if (text.len == 0) return 0;
    const safe_w = @max(60.0, avail_w);
    if (@as(f32, @floatFromInt(text.len)) * 8.5 + 16.0 <= safe_w) return 1;

    var vis_chars: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == ']' and i + 1 < text.len and text[i + 1] == '(') {
            if (std.mem.indexOfScalarPos(u8, text, i + 2, ')')) |close_paren| {
                i = close_paren + 1;
                continue;
            }
        }
        if (text[i] != '*' and text[i] != '`' and text[i] != '~' and text[i] != '[' and text[i] != ']') {
            vis_chars += 1;
        }
        i += 1;
    }
    const chars_per_line = @max(8.0, @floor(safe_w / 7.5));
    const lines_f = @ceil(@as(f32, @floatFromInt(@max(vis_chars, 1))) / chars_per_line);
    return @max(1, @as(usize, @intFromFloat(lines_f)));
}

fn isBlockNearViewport(uic: *const Context, est_height: f32) bool {
    const vp = uic.activeViewportY();
    const cur_y = uic.nextCursorY();
    const margin: f32 = 240.0;
    return (cur_y + est_height >= vp.top - margin) and (cur_y <= vp.bottom + margin);
}

fn renderParagraph(
    uic: *Context,
    p: anytype,
    fonts: ResolvedMarkdownFonts,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const text = p.text;
    const avail_w = uic.availableWidth();
    const font_q: i32 = @intFromFloat(@round(fonts.body.getSize() * 10.0));
    const width_q: i32 = @as(i32, @intFromFloat(@round(avail_w * 4.0))) ^ (font_q *% 131);
    const need_target = (options.scroll_to_block_idx == block_idx);

    if (p.cached_width_q == width_q and p.cached_height > 0.0 and
        (p.cached_wrapped.len > 0 or (!need_target and !isBlockNearViewport(uic, p.cached_height))))
    {
        if (p.cached_wrapped.len == 0) {
            _ = uic.nextRect(0, p.cached_height);
            return;
        }
        const r = uic.nextRect(0, p.cached_height);
        maybeRecordScrollTarget(uic, r, block_idx, options, result);
        if (!uic.isRectInViewport(r)) return;
        if (uic.pass == .paint and !uic.shouldPaint(r)) return;
        for (p.cached_wrapped, 0..) |wline, line_idx| {
            const row_top = r.top + @as(f32, @floatFromInt(line_idx)) * options.line_height;
            drawWrappedLine(
                uic,
                wline,
                r.left,
                row_top,
                options.line_height,
                Color.rgb(226, 232, 240),
                false,
                fonts.body,
                fonts.mono,
                options,
                block_idx,
                line_idx,
                result,
            );
        }
        return;
    }

    const est_lines = estimateWrappedLineCount(text, avail_w);
    if (est_lines == 0) return;
    const est_h = @as(f32, @floatFromInt(est_lines)) * options.line_height;
    if (!need_target and !isBlockNearViewport(uic, est_h)) {
        p.cached_width_q = width_q;
        p.cached_wrapped = &.{};
        p.cached_height = est_h;
        _ = uic.nextRect(0, est_h);
        return;
    }

    const spans = parseInlineSpans(uic.arena, text) catch return;
    const wrapped = wrapInlineSpansStyled(
        uic,
        spans,
        fonts.body,
        fonts.body_bold,
        fonts.body_italic,
        fonts.body_bold_italic,
        fonts.mono,
        avail_w,
        options.base_dir,
    );
    if (wrapped.len == 0) return;

    const total_h = @as(f32, @floatFromInt(wrapped.len)) * options.line_height;
    p.cached_width_q = width_q;
    p.cached_wrapped = wrapped;
    p.cached_height = total_h;

    const r = uic.nextRect(0, total_h);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (!uic.isRectInViewport(r)) return;
    if (uic.pass == .paint and !uic.shouldPaint(r)) return;

    for (wrapped, 0..) |wline, line_idx| {
        const row_top = r.top + @as(f32, @floatFromInt(line_idx)) * options.line_height;
        drawWrappedLine(
            uic,
            wline,
            r.left,
            row_top,
            options.line_height,
            Color.rgb(226, 232, 240),
            false,
            fonts.body,
            fonts.mono,
            options,
            block_idx,
            line_idx,
            result,
        );
    }
}

fn drawCalloutIcon(canvas: anytype, paint: anytype, ck: CalloutKind, cx: f32, cy: f32, color: u32) void {
    paint.setColor(color);
    paint.setStrokeWidth(1.5);
    switch (ck) {
        .note => {
            paint.setStyle(.stroke);
            canvas.drawCircle(cx, cy, 6.0, paint);
            paint.setStyle(.fill);
            canvas.drawCircle(cx, cy - 2.6, 1.0, paint);
            canvas.drawRect(Rect.xywh(cx - 0.75, cy - 0.6, 1.5, 4.0), paint);
        },
        .tip => {
            if (PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx, cy - 6.0);
                pb.lineTo(cx + 4.4, cy - 1.4);
                pb.lineTo(cx + 2.5, cy + 3.0);
                pb.lineTo(cx - 2.5, cy + 3.0);
                pb.lineTo(cx - 4.4, cy - 1.4);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            paint.setStyle(.fill);
            canvas.drawRect(Rect.xywh(cx - 2.2, cy + 4.6, 4.4, 1.4), paint);
        },
        .important => {
            if (PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx - 5.5, cy - 5.0);
                pb.lineTo(cx + 5.5, cy - 5.0);
                pb.lineTo(cx + 5.5, cy + 3.0);
                pb.lineTo(cx + 1.0, cy + 3.0);
                pb.lineTo(cx - 2.5, cy + 6.0);
                pb.lineTo(cx - 2.5, cy + 3.0);
                pb.lineTo(cx - 5.5, cy + 3.0);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            paint.setStyle(.fill);
            canvas.drawRect(Rect.xywh(cx - 0.75, cy - 3.0, 1.5, 2.8), paint);
            canvas.drawCircle(cx, cy + 1.2, 0.9, paint);
        },
        .warning => {
            if (PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(cx, cy - 5.8);
                pb.lineTo(cx + 6.2, cy + 5.2);
                pb.lineTo(cx - 6.2, cy + 5.2);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            paint.setStyle(.fill);
            canvas.drawRect(Rect.xywh(cx - 0.75, cy - 2.0, 1.5, 3.5), paint);
            canvas.drawCircle(cx, cy + 3.2, 0.9, paint);
        },
        .caution => {
            if (PathBuilder.init()) |pb| {
                defer pb.deinit();
                const d: f32 = 2.6;
                const r: f32 = 6.0;
                pb.moveTo(cx - d, cy - r);
                pb.lineTo(cx + d, cy - r);
                pb.lineTo(cx + r, cy - d);
                pb.lineTo(cx + r, cy + d);
                pb.lineTo(cx + d, cy + r);
                pb.lineTo(cx - d, cy + r);
                pb.lineTo(cx - r, cy + d);
                pb.lineTo(cx - r, cy - d);
                pb.close();
                if (pb.detach()) |path| {
                    defer path.deinit();
                    paint.setStyle(.stroke);
                    canvas.drawPath(path, paint);
                } else |_| {}
            } else |_| {}
            paint.setStyle(.fill);
            canvas.drawRect(Rect.xywh(cx - 0.75, cy - 3.2, 1.5, 3.8), paint);
            canvas.drawCircle(cx, cy + 2.4, 0.95, paint);
        },
    }
}

fn renderBlockquote(
    uic: *Context,
    bq: anytype,
    fonts: ResolvedMarkdownFonts,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const callout = bq.callout;
    const lines = bq.lines;
    const avail_w = uic.availableWidth();
    const inner_pad_x: f32 = 16.0;
    const inner_pad_y: f32 = 10.0;
    const header_h: f32 = if (callout != null) 24.0 else 0.0;
    const text_avail_w = @max(60.0, avail_w - inner_pad_x * 2.0);
    const font_q: i32 = @intFromFloat(@round(fonts.body.getSize() * 10.0));
    const width_q: i32 = @as(i32, @intFromFloat(@round(avail_w * 4.0))) ^ (font_q *% 131);
    const need_target = (options.scroll_to_block_idx == block_idx);

    if (bq.cached_width_q != width_q or bq.cached_height <= 0.0 or
        (bq.cached_entries.len == 0 and (need_target or isBlockNearViewport(uic, bq.cached_height))))
    {
        var est_lines: usize = 0;
        for (lines) |line| {
            if (line.len == 0) {
                est_lines += 1;
            } else {
                est_lines += @max(estimateWrappedLineCount(line, text_avail_w), 1);
            }
        }
        const est_h = inner_pad_y * 2.0 + header_h + @as(f32, @floatFromInt(@max(est_lines, 1))) * options.line_height;
        if (!need_target and !isBlockNearViewport(uic, est_h)) {
            bq.cached_width_q = width_q;
            bq.cached_entries = &.{};
            bq.cached_height = est_h;
            _ = uic.nextRect(0, est_h);
            return;
        }

        var all_entries: std.ArrayListUnmanaged(QuoteWrappedEntry) = .empty;
        for (lines) |raw_line| {
            const trimmed = std.mem.trim(u8, raw_line, " \t\r");
            if (trimmed.len == 0) {
                all_entries.append(uic.arena, .{
                    .kind = .blank,
                    .wline = .{ .fragments = &.{}, .total_width = 0 },
                    .is_first_of_item = true,
                }) catch {};
                continue;
            }
            if (parseHeadingLine(trimmed)) |hd| {
                const h_font = if (hd.level <= 2) fonts.h3 else (fonts.body_bold orelse fonts.body);
                const spans = parseInlineSpans(uic.arena, hd.text) catch continue;
                const wlines = wrapInlineSpansStyled(uic, spans, h_font, null, null, null, fonts.mono, text_avail_w, options.base_dir);
                if (wlines.len == 0) {
                    all_entries.append(uic.arena, .{
                        .kind = .{ .heading = hd.level },
                        .wline = .{ .fragments = &.{}, .total_width = 0 },
                        .is_first_of_item = true,
                    }) catch {};
                } else {
                    for (wlines, 0..) |wl, wi| {
                        all_entries.append(uic.arena, .{
                            .kind = .{ .heading = hd.level },
                            .wline = wl,
                            .is_first_of_item = (wi == 0),
                        }) catch {};
                    }
                }
                continue;
            }
            if (parseListItemLine(raw_line)) |li_meta| {
                const indent_px = @as(f32, @floatFromInt(li_meta.indent)) * 14.0;
                const li_avail = @max(60.0, text_avail_w - indent_px - 20.0);
                const spans = parseInlineSpans(uic.arena, li_meta.text) catch continue;
                const wlines = wrapInlineSpansStyled(
                    uic,
                    spans,
                    fonts.body,
                    fonts.body_bold,
                    fonts.body_italic,
                    fonts.body_bold_italic,
                    fonts.mono,
                    li_avail,
                    options.base_dir,
                );
                if (wlines.len == 0) {
                    all_entries.append(uic.arena, .{
                        .kind = .{ .list_item = .{ .indent = li_meta.indent, .marker = li_meta.marker } },
                        .wline = .{ .fragments = &.{}, .total_width = 0 },
                        .is_first_of_item = true,
                    }) catch {};
                } else {
                    for (wlines, 0..) |wl, wi| {
                        all_entries.append(uic.arena, .{
                            .kind = .{ .list_item = .{ .indent = li_meta.indent, .marker = li_meta.marker } },
                            .wline = wl,
                            .is_first_of_item = (wi == 0),
                        }) catch {};
                    }
                }
                continue;
            }
            const spans = parseInlineSpans(uic.arena, trimmed) catch continue;
            const wlines = wrapInlineSpansStyled(
                uic,
                spans,
                fonts.body,
                fonts.body_bold,
                fonts.body_italic,
                fonts.body_bold_italic,
                fonts.mono,
                text_avail_w,
                options.base_dir,
            );
            if (wlines.len == 0) {
                all_entries.append(uic.arena, .{
                    .kind = .blank,
                    .wline = .{ .fragments = &.{}, .total_width = 0 },
                    .is_first_of_item = true,
                }) catch {};
            } else {
                for (wlines, 0..) |wl, wi| {
                    all_entries.append(uic.arena, .{
                        .kind = .prose,
                        .wline = wl,
                        .is_first_of_item = (wi == 0),
                    }) catch {};
                }
            }
        }
        const entries_slice = all_entries.items;
        const line_count = @max(entries_slice.len, 1);
        const body_h = @as(f32, @floatFromInt(line_count)) * options.line_height;
        bq.cached_width_q = width_q;
        bq.cached_entries = entries_slice;
        bq.cached_height = inner_pad_y * 2.0 + header_h + body_h;
    }

    if (bq.cached_entries.len == 0) {
        const empty_r = uic.nextRect(0, bq.cached_height);
        maybeRecordScrollTarget(uic, empty_r, block_idx, options, result);
        return;
    }

    const r = uic.nextRect(0, bq.cached_height);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (!uic.isRectInViewport(r)) return;
    if (uic.pass == .paint and !uic.shouldPaint(r)) return;
    const paint = uic.paint;
    const canvas = uic.canvas;

    const accent_col = if (callout) |ck| ck.accentColor() else uic.theme.accent;
    const bg_col = if (callout) |ck| ck.bgColor() else Color.argb(45, 42, 44, 48);

    if (uic.shouldPaint(r)) {
        paint.setStyle(.fill);
        paint.setColor(bg_col);
        canvas.drawRoundRect(r, 8, 8, paint);

        // Left vertical accent bar
        paint.setColor(accent_col);
        canvas.drawRoundRect(Rect.xywh(r.left, r.top, 4.0, r.bottom - r.top), 2.0, 2.0, paint);

        if (callout) |ck| {
            drawCalloutIcon(canvas, paint, ck, r.left + inner_pad_x + 7.0, r.top + inner_pad_y + 9.0, accent_col);
            paint.setStyle(.fill);
            paint.setColor(accent_col);
            uic.drawTextCached(fonts.mono, ck.label(), r.left + inner_pad_x + 19.0, r.top + inner_pad_y + 13.5);
        }
    }

    const text_top = r.top + inner_pad_y + header_h;
    const text_col = if (callout != null) uic.theme.text_primary else uic.theme.text_muted;
    for (bq.cached_entries, 0..) |entry, line_idx| {
        const row_top = text_top + @as(f32, @floatFromInt(line_idx)) * options.line_height;
        switch (entry.kind) {
            .blank => continue,
            .prose => {
                if (entry.wline.fragments.len == 0) continue;
                drawWrappedLine(
                    uic,
                    entry.wline,
                    r.left + inner_pad_x,
                    row_top,
                    options.line_height,
                    text_col,
                    false,
                    fonts.body,
                    fonts.mono,
                    options,
                    block_idx,
                    line_idx,
                    result,
                );
            },
            .heading => |hlvl| {
                if (entry.wline.fragments.len == 0) continue;
                const h_font = if (hlvl <= 2) fonts.h3 else (fonts.body_bold orelse fonts.body);
                drawWrappedLine(
                    uic,
                    entry.wline,
                    r.left + inner_pad_x,
                    row_top,
                    options.line_height,
                    Color.rgb(240, 244, 250),
                    hlvl > 2 and fonts.body_bold == null,
                    h_font,
                    fonts.mono,
                    options,
                    block_idx,
                    line_idx,
                    result,
                );
            },
            .list_item => |meta| {
                const indent_px = @as(f32, @floatFromInt(meta.indent)) * 14.0;
                const marker_x = r.left + inner_pad_x + indent_px;
                if (entry.is_first_of_item and uic.shouldPaint(r)) {
                    switch (meta.marker) {
                        .bullet => {
                            paint.setStyle(.fill);
                            paint.setColor(accent_col);
                            canvas.drawCircle(marker_x + 6.0, row_top + options.line_height * 0.52, 2.8, paint);
                        },
                        .ordered => |num| {
                            const num_str = uic.fmt("{d}.", .{num});
                            paint.setStyle(.fill);
                            paint.setColor(accent_col);
                            uic.drawTextCached(fonts.mono, num_str, marker_x, row_top + options.line_height * 0.72);
                        },
                        .task => |checked| {
                            const box_r = Rect.xywh(marker_x + 2.0, row_top + (options.line_height - 12.0) * 0.5, 12.0, 12.0);
                            paint.setStyle(.fill);
                            paint.setColor(if (checked) uic.theme.success else uic.theme.control_bg);
                            canvas.drawRoundRect(box_r, 3.0, 3.0, paint);
                            if (!checked) {
                                paint.setStyle(.stroke);
                                paint.setStrokeWidth(1.0);
                                paint.setColor(uic.theme.border_subtle);
                                canvas.drawRoundRect(box_r, 3.0, 3.0, paint);
                            }
                        },
                    }
                }
                if (entry.wline.fragments.len == 0) continue;
                drawWrappedLine(
                    uic,
                    entry.wline,
                    marker_x + 20.0,
                    row_top,
                    options.line_height,
                    text_col,
                    false,
                    fonts.body,
                    fonts.mono,
                    options,
                    block_idx,
                    line_idx,
                    result,
                );
            },
        }
    }
}

fn renderListItem(
    uic: *Context,
    li: anytype,
    fonts: ResolvedMarkdownFonts,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const indent = li.indent;
    const marker = li.marker;
    const text = li.text;
    const avail_w = uic.availableWidth();
    const indent_px: f32 = @as(f32, @floatFromInt(indent)) * 18.0;
    const gutter_w: f32 = 24.0;
    const text_avail_w = @max(60.0, avail_w - indent_px - gutter_w);
    const font_q: i32 = @intFromFloat(@round(fonts.body.getSize() * 10.0));
    const width_q: i32 = @as(i32, @intFromFloat(@round(avail_w * 4.0))) ^ (font_q *% 131);
    const need_target = (options.scroll_to_block_idx == block_idx);

    if (li.cached_width_q != width_q or li.cached_height <= 0.0 or
        (li.cached_wrapped.len == 0 and (need_target or isBlockNearViewport(uic, li.cached_height))))
    {
        const est_lines = @max(estimateWrappedLineCount(text, text_avail_w), 1);
        const est_h = @as(f32, @floatFromInt(est_lines)) * options.line_height;
        if (!need_target and !isBlockNearViewport(uic, est_h)) {
            li.cached_width_q = width_q;
            li.cached_wrapped = &.{};
            li.cached_height = est_h;
            _ = uic.nextRect(0, est_h);
            return;
        }

        const spans = parseInlineSpans(uic.arena, text) catch return;
        const wrapped = wrapInlineSpansStyled(
            uic,
            spans,
            fonts.body,
            fonts.body_bold,
            fonts.body_italic,
            fonts.body_bold_italic,
            fonts.mono,
            text_avail_w,
            options.base_dir,
        );
        const line_count = @max(wrapped.len, 1);
        li.cached_width_q = width_q;
        li.cached_wrapped = wrapped;
        li.cached_height = @as(f32, @floatFromInt(line_count)) * options.line_height;
    }

    if (li.cached_wrapped.len == 0) {
        const empty_r = uic.nextRect(0, li.cached_height);
        maybeRecordScrollTarget(uic, empty_r, block_idx, options, result);
        return;
    }

    const r = uic.nextRect(0, li.cached_height);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (!uic.isRectInViewport(r)) return;

    const marker_x = r.left + indent_px;
    const text_x = marker_x + gutter_w;

    // Interactive task-list checkbox hit testing (deterministic in both input & paint)
    var task_hovered = false;
    if (marker == .task) {
        const box_hit_r = Rect.xywh(marker_x, r.top, gutter_w, options.line_height);
        const task_wid = root.id(uic.fmt("{s}_task_{d}", .{ options.id_salt, block_idx }));
        const task_clicked = uic.trackInteraction(task_wid, box_hit_r, r);
        task_hovered = (uic.hot_id == task_wid);
        if (task_hovered) uic.setCursor(.pointing_hand);
        if (task_clicked and li.source_line > 0) {
            result.toggled_task_line = li.source_line;
            uic.invalidateWindow();
        }
    }

    if (uic.pass == .paint and !uic.shouldPaint(r)) return;

    if (uic.shouldPaint(r)) {
        const paint = uic.paint;
        const canvas = uic.canvas;

        switch (marker) {
            .bullet => {
                paint.setStyle(.fill);
                paint.setColor(uic.theme.accent_hover);
                const cy = r.top + options.line_height * 0.52;
                if (indent == 0) {
                    canvas.drawCircle(marker_x + 8.0, cy, 3.2, paint);
                } else {
                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(1.5);
                    canvas.drawCircle(marker_x + 8.0, cy, 2.8, paint);
                }
            },
            .ordered => |num| {
                const num_str = uic.fmt("{d}.", .{num});
                paint.setStyle(.fill);
                paint.setColor(uic.theme.accent_hover);
                const by = r.top + options.line_height * 0.72;
                uic.drawTextCached(fonts.mono, num_str, marker_x + 2.0, by);
                uic.drawTextCached(fonts.mono, num_str, marker_x + 2.4, by);
            },
            .task => |checked| {
                const box_size: f32 = 14.0;
                const box_x = marker_x + 3.0;
                const box_y = r.top + (options.line_height - box_size) * 0.5;
                const box_r = Rect.xywh(box_x, box_y, box_size, box_size);

                if (checked) {
                    paint.setStyle(.fill);
                    paint.setColor(uic.theme.success);
                    canvas.drawRoundRect(box_r, 3.5, 3.5, paint);
                    if (task_hovered) {
                        paint.setStyle(.stroke);
                        paint.setStrokeWidth(1.2);
                        paint.setColor(uic.theme.accent_hover);
                        canvas.drawRoundRect(box_r, 3.5, 3.5, paint);
                    }

                    // Vector checkmark inside task checkbox
                    if (PathBuilder.init()) |pb| {
                        defer pb.deinit();
                        pb.moveTo(box_x + 3.2, box_y + 7.2);
                        pb.lineTo(box_x + 6.0, box_y + 10.0);
                        pb.lineTo(box_x + 11.0, box_y + 4.2);
                        if (pb.detach()) |check_path| {
                            defer check_path.deinit();
                            paint.setStyle(.stroke);
                            paint.setStrokeWidth(1.8);
                            paint.setColor(Color.white);
                            canvas.drawPath(check_path, paint);
                        } else |_| {}
                    } else |_| {}
                } else {
                    paint.setStyle(.fill);
                    paint.setColor(if (task_hovered) uic.theme.control_hover else uic.theme.control_bg);
                    canvas.drawRoundRect(box_r, 3.5, 3.5, paint);

                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(if (task_hovered) 1.4 else 1.2);
                    paint.setColor(if (task_hovered) uic.theme.accent_hover else uic.theme.border_subtle);
                    canvas.drawRoundRect(box_r, 3.5, 3.5, paint);
                }
            },
        }
    }

    const default_col = switch (marker) {
        .task => |checked| if (checked) uic.theme.text_muted else Color.rgb(226, 232, 240),
        else => Color.rgb(226, 232, 240),
    };

    for (li.cached_wrapped, 0..) |wline, line_idx| {
        const row_top = r.top + @as(f32, @floatFromInt(line_idx)) * options.line_height;
        drawWrappedLine(
            uic,
            wline,
            text_x,
            row_top,
            options.line_height,
            default_col,
            false,
            fonts.body,
            fonts.mono,
            options,
            block_idx,
            line_idx,
            result,
        );
    }
}

fn joinCodeLinesAlloc(arena: std.mem.Allocator, lines: []const []const u8) []const u8 {
    if (lines.len == 0) return "";
    var total_len: usize = lines.len - 1;
    for (lines) |l| total_len += l.len;
    const buf = arena.alloc(u8, total_len) catch return "";
    var pos: usize = 0;
    for (lines, 0..) |l, idx| {
        if (idx > 0) {
            buf[pos] = '\n';
            pos += 1;
        }
        if (l.len > 0) {
            @memcpy(buf[pos .. pos + l.len], l);
            pos += l.len;
        }
    }
    return buf[0..pos];
}

fn renderCodeBlock(
    uic: *Context,
    cb: anytype,
    font_mono: Font,
    font_body: Font,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    if (cb.language.len > 0 and std.ascii.eqlIgnoreCase(cb.language, "mermaid")) {
        const pre_top = uic.nextCursorY();
        const mmd = mermaid.renderMermaidBlock(uic, cb.lines, font_body, font_mono, options.id_salt, block_idx, options.code_line_height);
        if (mmd.rendered) {
            if (mmd.copied_code) result.copied_code = true;
            if (options.scroll_to_block_idx) |target_idx| {
                if (target_idx == block_idx and result.target_scroll_y == null) {
                    result.target_scroll_y = uic.scrollOffsetForRectTop(pre_top);
                }
            }
            return;
        }
    }

    const language = cb.language;
    const lines = cb.lines;
    const header_h: f32 = 28.0;
    const pad_y: f32 = 8.0;
    const body_h = @as(f32, @floatFromInt(@max(lines.len, 1))) * options.code_line_height + pad_y * 2.0;
    const total_h = header_h + body_h;

    const r = uic.nextRect(0, total_h);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (!uic.isRectInViewport(r)) return;
    if (uic.pass == .paint and !uic.shouldPaint(r)) return;

    const header_r = Rect.xywh(r.left, r.top, r.right - r.left, header_h);
    const btn_h: f32 = 19.0;
    const btn_y = header_r.top + (header_h - btn_h) * 0.5;
    const copy_key = uic.fmt("{s}_cb_copy_{d}", .{ options.id_salt, block_idx });
    const copy_wid = uic.resolveIdAndLabel(uic.fmt("##cb_copy_{s}_{d}", .{ options.id_salt, block_idx })).wid;
    const copy_state_pre = uic.useCopyFeedbackState(copy_key, copy_wid);
    const copy_tw = uic.measureTextCached(font_mono, "Copy");
    const copied_tw = uic.measureTextCached(font_mono, "✓ Copied");
    const pre_copy_w = if (copy_state_pre.is_active) @max(68.0, copied_tw + 14.0) else @max(56.0, copy_tw + 26.0);
    const pre_copy_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - pre_copy_w - 8.0), btn_y, pre_copy_w, btn_h);
    const copy_act = uic.pollCopyFeedback(copy_key, copy_wid, pre_copy_r, header_r);
    if (copy_act.hovered) uic.setCursor(.pointing_hand);

    const copy_w = if (copy_act.show_copied) @max(68.0, copied_tw + 14.0) else @max(56.0, copy_tw + 26.0);
    const copy_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - copy_w - 8.0), btn_y, copy_w, btn_h);

    const insert_tw = if (options.enable_insert_action) uic.measureTextCached(font_mono, "Insert") else 0.0;
    const insert_w = if (options.enable_insert_action) @max(60.0, insert_tw + 24.0) else 0.0;
    const stable_copy_slot_w = @max(copy_w, @max(68.0, copied_tw + 14.0));
    const insert_r = Rect.xywh(
        @max(header_r.left + 8.0, header_r.right - stable_copy_slot_w - 8.0 - 6.0 - insert_w),
        btn_y,
        insert_w,
        btn_h,
    );
    var insert_hovered = false;
    if (options.enable_insert_action) {
        const insert_wid = uic.resolveIdAndLabel(uic.fmt("##cb_insert_{s}_{d}", .{ options.id_salt, block_idx })).wid;
        const insert_clicked = uic.trackInteraction(insert_wid, insert_r, header_r);
        insert_hovered = (uic.hot_id == insert_wid);
        if (insert_hovered) uic.setCursor(.pointing_hand);
        if (insert_clicked) {
            result.inserted_code = joinCodeLinesAlloc(uic.arena, lines);
            uic.invalidateWindow();
        }
    }
    if (copy_act.clicked) {
        const joined = joinCodeLinesAlloc(uic.arena, lines);
        if (uic.platform_ctx) |pctx| {
            _ = pctx.setClipboardText(joined);
        }
        result.copied_code = true;
        uic.invalidateWindow();
    }

    const is_default_zoom = std.math.approxEqAbs(f32, options.zoom_scale, 1.0, 0.01);
    var measured_max_w: f32 = cb.cached_max_line_w;
    if (!is_default_zoom or measured_max_w < 0.0) {
        var max_w: f32 = 0.0;
        for (lines) |code_line| {
            if (code_line.len > 0) {
                max_w = @max(max_w, uic.measureTextCached(font_mono, code_line));
            }
        }
        measured_max_w = max_w;
        if (is_default_zoom) cb.cached_max_line_w = max_w;
    }

    const gutter_w: f32 = if (options.show_code_line_numbers) 44.0 else 12.0;
    const code_start_x = r.left + gutter_w + 4.0;
    const code_right_pad: f32 = 12.0;
    const code_viewport_w = @max(1.0, (r.right - code_start_x) - code_right_pad);
    const max_scroll_x = @max(0.0, measured_max_w - code_viewport_w);
    const has_h_overflow = (max_scroll_x > 0.5);

    var scroll_x: f32 = 0.0;
    var h_thumb_wid: root.WidgetId = 0;
    var h_track_left: f32 = 0.0;
    var h_track_y: f32 = 0.0;
    var h_track_w: f32 = 0.0;
    const h_track_h: f32 = 4.5;
    var thumb_x: f32 = 0.0;
    var thumb_w: f32 = 0.0;

    if (has_h_overflow) {
        const scroll_id_str = uic.fmt("{s}_cb_scroll_{d}", .{ options.id_salt, block_idx });
        const scroll_wid = root.id(scroll_id_str);
        const scroll_state: *CodeBlockScrollState = if (uic.platform_ctx != null)
            uic.useState(CodeBlockScrollState, scroll_id_str, .{})
        else
            &uic.fallback_code_block_scroll_state;

        h_track_y = r.bottom - h_track_h - 3.0;
        h_track_left = code_start_x;
        const h_track_right = @max(h_track_left + 16.0, r.right - 8.0);
        h_track_w = @max(16.0, h_track_right - h_track_left);

        const visible_ratio_x = std.math.clamp(code_viewport_w / @max(1.0, measured_max_w), 0.1, 1.0);
        thumb_w = @max(24.0, h_track_w * visible_ratio_x);
        const scrollable_track_w = @max(1.0, h_track_w - thumb_w);

        h_thumb_wid = scroll_wid ^ 0x4342_4853;
        const h_thumb_hit_rect = Rect.xywh(h_track_left, h_track_y - 5.0, h_track_w, h_track_h + 8.0);

        if (uic.pass == .input) {
            const clamped_sx = std.math.clamp(scroll_state.scroll_x, 0.0, max_scroll_x);
            if (clamped_sx != scroll_state.scroll_x) {
                scroll_state.scroll_x = clamped_sx;
                uic.markDirty(r);
            }

            if (uic.isHovered(r)) {
                const eff_dx: f32 = if (uic.scroll_dx != 0.0)
                    root.snapScrollAxis(uic.scroll_dx, uic.scroll_dy).dx
                else if (uic.mouse_shift and uic.scroll_dy != 0.0)
                    uic.scroll_dy
                else
                    0.0;
                if (eff_dx != 0.0) {
                    const next_sx = std.math.clamp(scroll_state.scroll_x - eff_dx, 0.0, max_scroll_x);
                    if (next_sx != scroll_state.scroll_x) {
                        scroll_state.scroll_x = next_sx;
                        uic.markDirty(r);
                    }
                }
            }

            const cur_norm = if (max_scroll_x > 0.0) std.math.clamp(scroll_state.scroll_x / max_scroll_x, 0.0, 1.0) else 0.0;
            const cur_thumb_x = h_track_left + cur_norm * scrollable_track_w;
            const hovered_h = uic.isHovered(h_thumb_hit_rect);
            if (hovered_h) {
                uic.hot_id = h_thumb_wid;
                if (uic.mouse_pressed) {
                    uic.active_id = h_thumb_wid;
                    if (uic.mouse_x >= cur_thumb_x and uic.mouse_x <= cur_thumb_x + thumb_w) {
                        scroll_state.drag_grab_offset_x = uic.mouse_x - cur_thumb_x;
                    } else {
                        scroll_state.drag_grab_offset_x = thumb_w * 0.5;
                    }
                }
            }

            const hover_changed = (hovered_h and uic.prev_hot_id != h_thumb_wid) or (!hovered_h and uic.prev_hot_id == h_thumb_wid);
            const active_changed = (uic.active_id == h_thumb_wid and uic.mouse_pressed) or
                (uic.prev_active_id == h_thumb_wid and uic.mouse_released);
            if (hover_changed or active_changed) {
                uic.markDirty(h_thumb_hit_rect);
            }

            if (uic.active_id == h_thumb_wid and uic.mouse_down) {
                const target_thumb_left = uic.mouse_x - scroll_state.drag_grab_offset_x;
                const drag_norm = std.math.clamp((target_thumb_left - h_track_left) / scrollable_track_w, 0.0, 1.0);
                const new_sx = drag_norm * max_scroll_x;
                if (new_sx != scroll_state.scroll_x) {
                    scroll_state.scroll_x = new_sx;
                    uic.markDirty(r);
                }
            }
        }

        scroll_x = std.math.clamp(scroll_state.scroll_x, 0.0, max_scroll_x);
        const scroll_norm_x = if (max_scroll_x > 0.0) std.math.clamp(scroll_x / max_scroll_x, 0.0, 1.0) else 0.0;
        thumb_x = h_track_left + scroll_norm_x * scrollable_track_w;
    }

    if (!uic.shouldPaint(r)) return;

    const paint = uic.paint;
    const canvas = uic.canvas;

    // 1. Code block card container
    paint.setStyle(.fill);
    paint.setColor(Color.rgb(16, 17, 19));
    canvas.drawRoundRect(r, 8, 8, paint);

    // 2. Top header bar
    paint.setColor(Color.rgb(29, 30, 33));
    canvas.drawRoundRect(header_r, 8, 8, paint);
    // Square off bottom corners of header
    canvas.drawRect(Rect.xywh(r.left, r.top + header_h - 8, r.right - r.left, 8), paint);

    // Header separator line
    paint.setColor(Color.rgb(44, 46, 50));
    canvas.drawRect(Rect.xywh(r.left, r.top + header_h, r.right - r.left, 1.0), paint);

    // Language pill + line count + Copy / Insert actions in header
    const lang_display = if (language.len > 0) language else "text";
    const actions_left = if (options.enable_insert_action) insert_r.left else copy_r.left;
    const lang_x = r.left + 24.0;
    const lang_max_right = @max(lang_x, actions_left - 8.0);
    const avail_lang_w = @max(0.0, lang_max_right - lang_x);
    if (actions_left > r.left + 20.0) {
        paint.setColor(uic.theme.accent_hover);
        canvas.drawCircle(r.left + 14.0, r.top + 14.0, 3.5, paint);
    }
    const disp_lang = root.elideTextToWidth(uic, font_mono, lang_display, avail_lang_w);
    if (disp_lang.len > 0) {
        const save_lang = canvas.save();
        defer canvas.restoreToCount(save_lang);
        canvas.clipRect(Rect.ltrb(lang_x - 2.0, header_r.top, lang_max_right, header_r.bottom), .intersect, false);
        paint.setColor(uic.theme.text_primary);
        uic.drawTextCached(font_mono, disp_lang, lang_x, r.top + 18.5);
    }

    const lang_w = if (disp_lang.len > 0) uic.measureTextCached(font_mono, disp_lang) else 0.0;
    const lines_badge = uic.fmt("{d} lines", .{lines.len});
    const badge_w = uic.measureTextCached(font_mono, lines_badge);
    const badge_x = actions_left - badge_w - 10.0;
    if (badge_x > r.left + 32.0 + lang_w) {
        paint.setColor(uic.theme.text_muted);
        uic.drawTextCached(font_mono, lines_badge, badge_x, r.top + 18.5);
    }

    if (options.enable_insert_action) {
        paint.setStyle(.fill);
        paint.setColor(if (insert_hovered) uic.theme.control_hover else uic.theme.control_bg);
        canvas.drawRoundRect(insert_r, 4.0, 4.0, paint);

        paint.setStyle(.stroke);
        paint.setStrokeWidth(1.0);
        paint.setColor(if (insert_hovered) uic.theme.accent_hover else Color.rgb(58, 60, 65));
        canvas.drawRoundRect(insert_r, 4.0, 4.0, paint);

        const ins_fg = if (insert_hovered) uic.theme.text_primary else uic.theme.text_muted;
        uic.drawIcon(.insert_code, Rect.xywh(insert_r.left + 4.5, insert_r.top + 2.5, 14.0, 14.0), ins_fg);
        paint.setStyle(.fill);
        paint.setColor(ins_fg);
        uic.drawTextCached(font_mono, "Insert", insert_r.left + 20.0, insert_r.top + 13.5);
    }

    // Copy / ✓ Copied button
    paint.setStyle(.fill);
    paint.setColor(if (copy_act.show_copied)
        Color.withAlpha(uic.theme.success, 42)
    else if (copy_act.hovered)
        uic.theme.control_hover
    else
        uic.theme.control_bg);
    canvas.drawRoundRect(copy_r, 4.0, 4.0, paint);

    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(if (copy_act.show_copied)
        uic.theme.success
    else if (copy_act.hovered)
        Color.rgb(92, 95, 102)
    else
        Color.rgb(58, 60, 65));
    canvas.drawRoundRect(copy_r, 4.0, 4.0, paint);

    if (copy_act.show_copied) {
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(102, 224, 128));
        uic.drawTextCached(font_mono, "✓ Copied", copy_r.left + @max(4.0, (copy_w - copied_tw) * 0.5), copy_r.top + 13.5);
    } else {
        const copy_fg = if (copy_act.hovered) uic.theme.text_primary else uic.theme.text_muted;
        uic.drawIcon(.copy, Rect.xywh(copy_r.left + 4.5, copy_r.top + 2.5, 14.0, 14.0), copy_fg);
        paint.setStyle(.fill);
        paint.setColor(copy_fg);
        uic.drawTextCached(font_mono, "Copy", copy_r.left + 20.0, copy_r.top + 13.5);
    }

    // 3. Code lines with optional gutter numbers & syntax highlighting (virtualized to visible viewport rows)
    if (options.show_code_line_numbers) {
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(44, 46, 50));
        canvas.drawRect(Rect.xywh(r.left + gutter_w - 6.0, r.top + header_h + 1.0, 1.0, body_h - 1.0), paint);
    }

    const vp = uic.activeViewportY();
    const lines_base_y = r.top + header_h + pad_y;
    const start_idx: usize = if (vp.top > lines_base_y)
        @min(lines.len, @as(usize, @intFromFloat(@floor((vp.top - lines_base_y) / options.code_line_height))))
    else
        0;
    const end_idx: usize = if (vp.bottom > lines_base_y)
        @min(lines.len, @as(usize, @intFromFloat(@ceil((vp.bottom - lines_base_y) / options.code_line_height))) + 1)
    else
        0;

    if (options.show_code_line_numbers) {
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(108, 112, 120));
        for (start_idx..end_idx) |line_idx| {
            const line_top = lines_base_y + @as(f32, @floatFromInt(line_idx)) * options.code_line_height;
            const baseline_y = line_top + options.code_line_height * 0.74;
            const num_str = uic.fmt("{d:>2}", .{line_idx + 1});
            uic.drawTextCached(font_mono, num_str, r.left + 12.0, baseline_y);
        }
    }

    const code_lang: root.CodeLanguage = if (options.syntax_highlight_code)
        (if (language.len > 0) root.CodeLanguage.fromFence(language) else inferUntaggedCodeLanguage(lines))
    else
        .plain;

    const code_clip_left = if (options.show_code_line_numbers) r.left + gutter_w - 5.0 else r.left + 2.0;
    const code_clip_r = Rect.ltrb(
        code_clip_left,
        r.top + header_h + 1.0,
        @max(code_clip_left + 1.0, r.right - 2.0),
        r.bottom - 2.0,
    );
    const code_save = canvas.save();
    canvas.clipRect(code_clip_r, .intersect, false);
    for (lines[start_idx..end_idx], start_idx..) |code_line, line_idx| {
        const line_top = lines_base_y + @as(f32, @floatFromInt(line_idx)) * options.code_line_height;
        const baseline_y = line_top + options.code_line_height * 0.74;
        const code_x = code_start_x - scroll_x;
        if (options.search_query.len > 0) {
            drawSearchHighlights(uic, font_mono, code_line, code_x, line_top, options.code_line_height, options.search_query);
        }
        if (options.syntax_highlight_code and code_lang != .plain) {
            root.drawSyntaxHighlightedLine(uic, font_mono, code_line, code_x, baseline_y, code_lang);
        } else {
            paint.setStyle(.fill);
            paint.setColor(uic.theme.text_primary);
            uic.drawTextCached(font_mono, code_line, code_x, baseline_y);
        }
    }
    canvas.restoreToCount(code_save);

    // 3b. Horizontal scrollbar indicator & interactive thumb when code lines overflow horizontally
    if (has_h_overflow) {
        const h_track_rect = Rect.xywh(h_track_left, h_track_y, h_track_w, h_track_h);
        paint.setStyle(.fill);
        paint.setColor(Color.argb(60, 34, 35, 38));
        canvas.drawRoundRect(h_track_rect, h_track_h * 0.5, h_track_h * 0.5, paint);

        const h_thumb_rect = Rect.xywh(thumb_x, h_track_y, thumb_w, h_track_h);
        const is_h_dragging = (uic.active_id == h_thumb_wid and uic.mouse_down);
        const is_h_hovered = (uic.hot_id == h_thumb_wid);
        const h_thumb_color = if (is_h_dragging)
            uic.theme.accent
        else if (is_h_hovered)
            Color.rgb(120, 124, 132)
        else
            Color.rgb(82, 86, 94);
        paint.setColor(h_thumb_color);
        canvas.drawRoundRect(h_thumb_rect, h_track_h * 0.5, h_track_h * 0.5, paint);
    }

    // 4. Outer card border
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(Color.rgb(44, 46, 50));
    canvas.drawRoundRect(r, 8, 8, paint);
}

fn renderMathBlock(
    uic: *Context,
    mb: anytype,
    font_body: Font,
    font_mono: Font,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const lines = mb.formatted_lines;
    const header_h: f32 = 24.0;
    const pad_y: f32 = 10.0;
    const pad_x: f32 = 16.0;
    const eq_line_h: f32 = @max(22.0, options.line_height * 1.12);
    const body_h = @as(f32, @floatFromInt(@max(lines.len, 1))) * eq_line_h + pad_y * 2.0;
    const total_h = header_h + body_h;

    const r = uic.nextRect(0, total_h);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (!uic.isRectInViewport(r)) return;
    if (uic.pass == .paint and !uic.shouldPaint(r)) return;

    const header_r = Rect.xywh(r.left, r.top, r.right - r.left, header_h);
    const btn_h: f32 = 18.0;
    const btn_y = header_r.top + (header_h - btn_h) * 0.5;
    const copy_key = uic.fmt("{s}_math_copy_{d}", .{ options.id_salt, block_idx });
    const copy_wid = uic.resolveIdAndLabel(uic.fmt("##math_copy_{s}_{d}", .{ options.id_salt, block_idx })).wid;
    const copy_state_pre = uic.useCopyFeedbackState(copy_key, copy_wid);
    const copy_tw = uic.measureTextCached(font_mono, "Copy");
    const copied_tw = uic.measureTextCached(font_mono, "✓ Copied");
    const pre_copy_w = if (copy_state_pre.is_active) @max(68.0, copied_tw + 14.0) else @max(54.0, copy_tw + 24.0);
    const pre_copy_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - pre_copy_w - 8.0), btn_y, pre_copy_w, btn_h);
    const copy_act = uic.pollCopyFeedback(copy_key, copy_wid, pre_copy_r, header_r);
    if (copy_act.hovered) uic.setCursor(.pointing_hand);

    if (copy_act.clicked) {
        if (uic.platform_ctx) |pctx| {
            _ = pctx.setClipboardText(mb.raw_latex);
        }
        result.copied_code = true;
        uic.invalidateWindow();
    }

    if (!uic.shouldPaint(r)) return;

    const paint = uic.paint;
    const canvas = uic.canvas;
    const accent = Color.rgb(129, 140, 248);

    // Card background + top header strip
    paint.setStyle(.fill);
    paint.setColor(Color.rgb(20, 22, 27));
    canvas.drawRoundRect(r, 8, 8, paint);

    paint.setColor(Color.rgb(26, 28, 34));
    canvas.drawRoundRect(header_r, 8, 8, paint);
    canvas.drawRect(Rect.xywh(r.left, r.top + header_h - 6.0, r.right - r.left, 6.0), paint);

    // Subtle left math accent stripe
    paint.setColor(accent);
    canvas.drawRoundRect(Rect.xywh(r.left, r.top + 6.0, 3.0, @max(12.0, total_h - 12.0)), 1.5, 1.5, paint);

    paint.setColor(Color.rgb(44, 46, 52));
    canvas.drawRect(Rect.xywh(r.left + 3.0, r.top + header_h, r.right - r.left - 3.0, 1.0), paint);

    paint.setColor(Color.rgb(165, 180, 252));
    uic.drawTextCached(font_mono, "MATH", r.left + 14.0, r.top + 16.0);

    const copy_w = if (copy_act.show_copied) @max(68.0, copied_tw + 14.0) else @max(54.0, copy_tw + 24.0);
    const copy_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - copy_w - 8.0), btn_y, copy_w, btn_h);
    paint.setStyle(.fill);
    paint.setColor(if (copy_act.show_copied)
        Color.withAlpha(uic.theme.success, 42)
    else if (copy_act.hovered)
        uic.theme.control_hover
    else
        uic.theme.control_bg);
    canvas.drawRoundRect(copy_r, 4.0, 4.0, paint);
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(if (copy_act.show_copied) uic.theme.success else if (copy_act.hovered) Color.rgb(92, 95, 102) else Color.rgb(58, 60, 65));
    canvas.drawRoundRect(copy_r, 4.0, 4.0, paint);
    if (copy_act.show_copied) {
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(102, 224, 128));
        uic.drawTextCached(font_mono, "✓ Copied", copy_r.left + @max(4.0, (copy_w - copied_tw) * 0.5), copy_r.top + 13.0);
    } else {
        const copy_fg = if (copy_act.hovered) uic.theme.text_primary else uic.theme.text_muted;
        uic.drawIcon(.copy, Rect.xywh(copy_r.left + 4.0, copy_r.top + 2.0, 13.0, 13.0), copy_fg);
        paint.setStyle(.fill);
        paint.setColor(copy_fg);
        uic.drawTextCached(font_mono, "Copy", copy_r.left + 19.0, copy_r.top + 13.0);
    }

    const inner_left = r.left + pad_x;
    const inner_w = @max(40.0, (r.right - r.left) - pad_x * 2.0);
    const eq_clip = Rect.ltrb(r.left + 4.0, r.top + header_h + 1.0, r.right - 4.0, r.bottom - 2.0);
    const save_cnt = canvas.save();
    canvas.clipRect(eq_clip, .intersect, false);

    const text_y0 = r.top + header_h + pad_y;
    for (lines, 0..) |eq_line, line_idx| {
        const line_top = text_y0 + @as(f32, @floatFromInt(line_idx)) * eq_line_h;
        const baseline_y = line_top + eq_line_h * 0.72;
        const line_w = uic.measureTextCached(font_body, eq_line);
        const draw_x = if (line_w <= inner_w)
            inner_left + (inner_w - line_w) * 0.5
        else
            inner_left;
        if (options.search_query.len > 0) {
            drawSearchHighlights(uic, font_body, eq_line, draw_x, line_top, eq_line_h, options.search_query);
        }
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(241, 245, 249));
        uic.drawTextCached(font_body, eq_line, draw_x, baseline_y);
    }
    canvas.restoreToCount(save_cnt);

    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(Color.rgb(46, 49, 58));
    canvas.drawRoundRect(r, 8, 8, paint);
}

fn measureInlineMarkdownWidth(
    uic: *Context,
    text: []const u8,
    font_body: Font,
    font_bold: ?Font,
    font_italic: ?Font,
    font_bold_italic: ?Font,
    font_mono: Font,
    base_dir: []const u8,
) f32 {
    if (text.len == 0) return 0.0;
    const spans = parseInlineSpans(uic.arena, text) catch return uic.measureTextCached(font_body, text);
    var total_w: f32 = 0.0;
    for (spans) |span| {
        if (span.style == .line_break) continue;
        if (span.text.len == 0 and span.style != .image) continue;
        if (span.style == .code) {
            total_w += uic.measureTextCached(font_mono, span.text) + 14.0;
        } else if (span.style == .kbd) {
            total_w += uic.measureTextCached(font_mono, span.text) + 18.0;
        } else if (span.style == .image) {
            const resolved = resolveMarkdownImagePath(uic.arena, span.image_url, base_dir);
            if (root.queryImageDimensions(resolved, "")) |dims| {
                if (dims.width > 0 and dims.height > 0) {
                    const aspect = @as(f32, @floatFromInt(dims.width)) / @as(f32, @floatFromInt(dims.height));
                    total_w += std.math.clamp(20.0 * aspect, 16.0, 260.0) + 4.0;
                    continue;
                }
            }
            const lbl = if (span.text.len > 0) span.text else "image";
            total_w += uic.measureTextCached(font_body, lbl) + 22.0;
        } else {
            const mf = spanMeasureFont(span.style, font_body, font_bold, font_italic, font_bold_italic);
            total_w += uic.measureTextCached(mf.font, span.text) + mf.extra_pad;
        }
    }
    return total_w;
}

fn renderTable(
    uic: *Context,
    tbl: anytype,
    fonts: ResolvedMarkdownFonts,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const headers = tbl.headers;
    const alignments = tbl.alignments;
    const rows = tbl.rows;
    const is_header_row = tbl.is_header_row;
    var col_count = headers.len;
    for (rows) |row_cells| {
        col_count = @max(col_count, row_cells.len);
    }
    if (col_count == 0) return;

    const avail_w = uic.availableWidth();
    const font_q: i32 = @intFromFloat(@round(fonts.body.getSize() * 10.0));
    const width_q: i32 = @as(i32, @intFromFloat(@round(avail_w * 4.0))) ^ (font_q *% 131);
    const margin_bottom: f32 = 12.0;
    const need_target = (options.scroll_to_block_idx == block_idx);

    const est_table_h: f32 = 34.0 + @as(f32, @floatFromInt(rows.len)) * 32.0;
    if (!need_target and !isBlockNearViewport(uic, est_table_h) and (tbl.cached_width_q != width_q or tbl.cached_height <= 0.0)) {
        tbl.cached_width_q = width_q;
        tbl.cached_height = est_table_h;
        _ = uic.nextRect(0, est_table_h + margin_bottom);
        return;
    }

    if (uic.pass == .paint and tbl.cached_width_q == width_q and tbl.cached_height > 0.0) {
        const full_r_fast = uic.nextRect(0, tbl.cached_height + margin_bottom);
        const r_fast = Rect.xywh(full_r_fast.left, full_r_fast.top, full_r_fast.right - full_r_fast.left, tbl.cached_height);
        maybeRecordScrollTarget(uic, r_fast, block_idx, options, result);
        if (!uic.isRectInViewport(r_fast) or !uic.shouldPaint(r_fast)) return;
        uic.pass_rect_count -= 1;
        if (uic.stack_len > 0) {
            uic.stack[uic.stack_len - 1].cursor_y = full_r_fast.top;
        }
    }

    const pad_x: f32 = 10.0;
    const min_col_w: f32 = 36.0;

    // 1. Content-aware column width measurement
    const desired_widths = uic.arena.alloc(f32, col_count) catch return;
    var sum_desired: f32 = 0.0;
    var min_readable_sum: f32 = 0.0;
    for (0..col_count) |c_idx| {
        var max_tw: f32 = 0.0;
        if (c_idx < headers.len and headers[c_idx].len > 0) {
            max_tw = @max(max_tw, measureInlineMarkdownWidth(uic, headers[c_idx], fonts.body, fonts.body_bold, fonts.body_italic, fonts.body_bold_italic, fonts.mono, options.base_dir));
        }
        for (rows) |r_cells| {
            if (c_idx < r_cells.len and r_cells[c_idx].len > 0) {
                max_tw = @max(max_tw, measureInlineMarkdownWidth(uic, r_cells[c_idx], fonts.body, fonts.body_bold, fonts.body_italic, fonts.body_bold_italic, fonts.mono, options.base_dir));
            }
        }
        const dw = @max(min_col_w, max_tw + pad_x * 2.0);
        desired_widths[c_idx] = dw;
        sum_desired += dw;
        min_readable_sum += @min(dw, 108.0);
    }

    // Use horizontal scrolling only when fitting all columns in `avail_w` would squash readable widths
    const use_h_scroll = (col_count >= 4 and min_readable_sum > avail_w + 1.0);
    const max_col_cap: f32 = 240.0;
    var sum_capped_desired: f32 = 0.0;
    for (desired_widths) |dw| {
        sum_capped_desired += @min(dw, max_col_cap);
    }
    const table_content_w: f32 = if (use_h_scroll)
        @max(avail_w, @max(min_readable_sum, sum_capped_desired))
    else
        avail_w;

    // 2. Proportionally distribute widths across `table_content_w`
    const col_widths = uic.arena.alloc(f32, col_count) catch return;
    if (use_h_scroll) {
        var acc_w: f32 = 0.0;
        for (0..col_count) |col_i| {
            const target_w = @max(96.0, @min(desired_widths[col_i], max_col_cap));
            if (col_i == col_count - 1) {
                col_widths[col_i] = @max(96.0, table_content_w - acc_w);
            } else {
                const scaled_w = if (sum_capped_desired > 0.0)
                    @floor(target_w * (table_content_w / @max(sum_capped_desired, 1.0)))
                else
                    96.0;
                col_widths[col_i] = @max(96.0, scaled_w);
                acc_w += col_widths[col_i];
            }
        }
    } else if (sum_desired <= avail_w and sum_desired > 0.0) {
        const excess = avail_w - sum_desired;
        var acc_w: f32 = 0.0;
        for (0..col_count) |col_i| {
            if (col_i == col_count - 1) {
                col_widths[col_i] = @max(min_col_w, avail_w - acc_w);
            } else {
                const add = excess * (desired_widths[col_i] / sum_desired);
                const w = @floor(desired_widths[col_i] + add);
                col_widths[col_i] = w;
                acc_w += w;
            }
        }
    } else if (sum_desired > 0.0) {
        var acc_w: f32 = 0.0;
        for (0..col_count) |col_i| {
            if (col_i == col_count - 1) {
                col_widths[col_i] = @max(min_col_w, avail_w - acc_w);
            } else {
                const w = @floor(@max(min_col_w, avail_w * (desired_widths[col_i] / sum_desired)));
                col_widths[col_i] = w;
                acc_w += w;
            }
        }
    } else {
        const uniform_w = avail_w / @as(f32, @floatFromInt(col_count));
        @memset(col_widths, uniform_w);
    }

    var actual_table_w: f32 = 0.0;
    for (col_widths) |cw| actual_table_w += cw;

    // 3. Dynamic row heights based on multi-line text wrapping
    const line_h: f32 = @max(18.0, fonts.body.getSize() * 1.44);

    var max_header_lines: usize = 1;
    for (0..col_count) |c_idx| {
        if (c_idx < headers.len and headers[c_idx].len > 0) {
            const spans = parseInlineSpans(uic.arena, headers[c_idx]) catch continue;
            const wrapped = wrapInlineSpansStyled(uic, spans, fonts.body, fonts.body_bold, fonts.body_italic, fonts.body_bold_italic, fonts.mono, @max(20.0, col_widths[c_idx] - pad_x * 2.0), options.base_dir);
            max_header_lines = @max(max_header_lines, wrapped.len);
        }
    }
    const header_h = @max(30.0, 10.0 + @as(f32, @floatFromInt(max_header_lines)) * line_h);

    const row_heights = uic.arena.alloc(f32, rows.len) catch return;
    var total_h: f32 = header_h;
    for (rows, 0..) |row_cells, r_idx| {
        var max_row_lines: usize = 1;
        for (0..col_count) |c_idx| {
            if (c_idx < row_cells.len and row_cells[c_idx].len > 0) {
                const spans = parseInlineSpans(uic.arena, row_cells[c_idx]) catch continue;
                const wrapped = wrapInlineSpansStyled(uic, spans, fonts.body, fonts.body_bold, fonts.body_italic, fonts.body_bold_italic, fonts.mono, @max(20.0, col_widths[c_idx] - pad_x * 2.0), options.base_dir);
                max_row_lines = @max(max_row_lines, wrapped.len);
            }
        }
        const rh = @max(30.0, 10.0 + @as(f32, @floatFromInt(max_row_lines)) * line_h);
        row_heights[r_idx] = rh;
        total_h += rh;
    }

    const max_scroll_x = @max(0.0, actual_table_w - avail_w);
    const has_h_overflow = (max_scroll_x > 0.5);
    const h_bar_space: f32 = if (has_h_overflow) 12.0 else 0.0;
    total_h += h_bar_space;

    tbl.cached_width_q = width_q;
    tbl.cached_height = total_h;
    const full_r = uic.nextRect(0, total_h + margin_bottom);
    const r = Rect.xywh(full_r.left, full_r.top, full_r.right - full_r.left, total_h);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);

    var scroll_x: f32 = 0.0;
    var h_thumb_wid: root.WidgetId = 0;
    var h_track_left: f32 = 0.0;
    var h_track_y: f32 = 0.0;
    var h_track_w: f32 = 0.0;
    const h_track_h: f32 = 4.5;
    var thumb_x: f32 = 0.0;
    var thumb_w: f32 = 0.0;

    if (has_h_overflow) {
        const scroll_id_str = uic.fmt("{s}_tbl_scroll_{d}", .{ options.id_salt, block_idx });
        const scroll_wid = root.id(scroll_id_str);
        const scroll_state: *CodeBlockScrollState = if (uic.platform_ctx != null)
            uic.useState(CodeBlockScrollState, scroll_id_str, .{})
        else
            &uic.fallback_code_block_scroll_state;

        h_track_y = r.bottom - h_track_h - 3.5;
        h_track_left = r.left + 8.0;
        const h_track_right = @max(h_track_left + 16.0, r.right - 8.0);
        h_track_w = @max(16.0, h_track_right - h_track_left);
        const visible_ratio_x = std.math.clamp(avail_w / @max(1.0, actual_table_w), 0.1, 1.0);
        thumb_w = @max(24.0, h_track_w * visible_ratio_x);
        const scrollable_track_w = @max(1.0, h_track_w - thumb_w);
        h_thumb_wid = scroll_wid ^ 0x5442_4C53;
        const h_thumb_hit_rect = Rect.xywh(h_track_left, h_track_y - 5.0, h_track_w, h_track_h + 8.0);

        if (uic.pass == .input and uic.isRectInViewport(r)) {
            scroll_state.scroll_x = std.math.clamp(scroll_state.scroll_x, 0.0, max_scroll_x);
            if (uic.isHovered(r)) {
                const eff_dx: f32 = if (uic.scroll_dx != 0.0)
                    root.snapScrollAxis(uic.scroll_dx, uic.scroll_dy).dx
                else if (uic.mouse_shift and uic.scroll_dy != 0.0)
                    uic.scroll_dy
                else
                    0.0;
                if (eff_dx != 0.0) {
                    const next_sx = std.math.clamp(scroll_state.scroll_x - eff_dx, 0.0, max_scroll_x);
                    if (next_sx != scroll_state.scroll_x) {
                        scroll_state.scroll_x = next_sx;
                        uic.markDirty(r);
                    }
                }
            }
            const cur_norm = if (max_scroll_x > 0.0) std.math.clamp(scroll_state.scroll_x / max_scroll_x, 0.0, 1.0) else 0.0;
            const cur_thumb_x = h_track_left + cur_norm * scrollable_track_w;
            const hovered_h = uic.isHovered(h_thumb_hit_rect);
            if (hovered_h) {
                uic.hot_id = h_thumb_wid;
                if (uic.mouse_pressed) {
                    uic.active_id = h_thumb_wid;
                    scroll_state.drag_grab_offset_x = if (uic.mouse_x >= cur_thumb_x and uic.mouse_x <= cur_thumb_x + thumb_w)
                        uic.mouse_x - cur_thumb_x
                    else
                        thumb_w * 0.5;
                }
            }
            if (uic.active_id == h_thumb_wid and uic.mouse_down) {
                const target_thumb_left = uic.mouse_x - scroll_state.drag_grab_offset_x;
                const drag_norm = std.math.clamp((target_thumb_left - h_track_left) / scrollable_track_w, 0.0, 1.0);
                const new_sx = drag_norm * max_scroll_x;
                if (new_sx != scroll_state.scroll_x) {
                    scroll_state.scroll_x = new_sx;
                    uic.markDirty(r);
                }
            }
        }
        scroll_x = std.math.clamp(scroll_state.scroll_x, 0.0, max_scroll_x);
        const scroll_norm_x = if (max_scroll_x > 0.0) std.math.clamp(scroll_x / max_scroll_x, 0.0, 1.0) else 0.0;
        thumb_x = h_track_left + scroll_norm_x * scrollable_track_w;
    }

    const col_x = uic.arena.alloc(f32, col_count) catch return;
    var cur_col_x = r.left - scroll_x;
    for (0..col_count) |col_i| {
        col_x[col_i] = cur_col_x;
        cur_col_x += col_widths[col_i];
    }

    if (!uic.isRectInViewport(r)) return;
    if (uic.pass == .paint and !uic.shouldPaint(r)) return;

    const paint = uic.paint;
    const canvas = uic.canvas;

    if (uic.shouldPaint(r)) {
        // Table background
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(21, 22, 24));
        canvas.drawRoundRect(r, 8, 8, paint);

        // Header row background
        const header_r = Rect.xywh(r.left, r.top, r.right - r.left, header_h);
        paint.setColor(Color.rgb(32, 33, 36));
        canvas.drawRoundRect(header_r, 8, 8, paint);
        if (rows.len > 0 or has_h_overflow) {
            canvas.drawRect(Rect.xywh(r.left, r.top + header_h - 8, r.right - r.left, 8), paint);
        }
    }

    const table_clip_save = canvas.save();
    canvas.clipRect(Rect.ltrb(r.left + 1.0, r.top + 1.0, @max(r.left + 2.0, r.right - 1.0), r.bottom - h_bar_space), .intersect, false);

    // Draw header cells
    const header_row_r = Rect.xywh(r.left, r.top, r.right - r.left, header_h);
    if (uic.isRectInViewport(header_row_r)) {
        for (0..col_count) |col_idx| {
            const h_text = if (col_idx < headers.len) headers[col_idx] else "";
            const cell_x = col_x[col_idx];
            const cell_w = col_widths[col_idx];
            if (cell_x + cell_w < r.left or cell_x > r.right) continue;
            const align_mode = if (col_idx < alignments.len) alignments[col_idx] else .left;
            drawTableCell(
                uic,
                h_text,
                cell_x,
                r.top,
                cell_w,
                header_h,
                align_mode,
                true,
                fonts,
                options,
                block_idx,
                col_idx,
                result,
            );
        }
    }

    // Draw body rows
    var cur_y = r.top + header_h;
    for (rows, 0..) |row_cells, row_idx| {
        const row_h = row_heights[row_idx];
        const row_r = Rect.xywh(r.left, cur_y, r.right - r.left, row_h);
        const is_hdr = if (row_idx < is_header_row.len) is_header_row[row_idx] else false;

        if (uic.isRectInViewport(row_r)) {
            if (uic.shouldPaint(row_r)) {
                if (is_hdr) {
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(32, 33, 36));
                    canvas.drawRect(row_r, paint);
                } else if (row_idx % 2 == 1) {
                    paint.setStyle(.fill);
                    paint.setColor(Color.argb(40, 44, 46, 50));
                    canvas.drawRect(row_r, paint);
                }
                // Top horizontal row border
                paint.setStyle(.fill);
                paint.setColor(uic.theme.border_subtle);
                canvas.drawRect(Rect.xywh(r.left, cur_y, r.right - r.left, 1.0), paint);

                if (is_hdr) {
                    canvas.drawRect(Rect.xywh(r.left, cur_y + row_h - 1.0, r.right - r.left, 1.0), paint);
                }
            }

            for (0..col_count) |col_idx| {
                const cell_text = if (col_idx < row_cells.len) row_cells[col_idx] else "";
                const cell_x = col_x[col_idx];
                const cell_w = col_widths[col_idx];
                if (cell_x + cell_w < r.left or cell_x > r.right) continue;
                const align_mode = if (col_idx < alignments.len) alignments[col_idx] else .left;
                drawTableCell(
                    uic,
                    cell_text,
                    cell_x,
                    cur_y,
                    cell_w,
                    row_h,
                    align_mode,
                    is_hdr,
                    fonts,
                    options,
                    block_idx,
                    (row_idx + 1) * col_count + col_idx,
                    result,
                );
            }
        }
        cur_y += row_h;
    }

    if (uic.shouldPaint(r)) {
        paint.setStyle(.fill);
        paint.setColor(uic.theme.border_subtle);

        // Header vertical dividers
        for (1..col_count) |col_idx| {
            if (col_x[col_idx] > r.left and col_x[col_idx] < r.right) {
                canvas.drawRect(Rect.xywh(col_x[col_idx], r.top, 1.0, header_h), paint);
            }
        }

        // Body vertical dividers per row
        var div_y = r.top + header_h;
        for (rows, 0..) |row_cells, row_idx| {
            const rh = row_heights[row_idx];
            var last_non_empty: usize = 0;
            for (row_cells, 0..) |c_text, c_idx| {
                if (c_text.len > 0) last_non_empty = c_idx;
            }
            const div_limit = @min(col_count, last_non_empty + 1);
            for (1..div_limit) |col_idx| {
                if (col_x[col_idx] > r.left and col_x[col_idx] < r.right) {
                    canvas.drawRect(Rect.xywh(col_x[col_idx], div_y, 1.0, rh), paint);
                }
            }
            div_y += rh;
        }
    }

    canvas.restoreToCount(table_clip_save);

    if (uic.shouldPaint(r)) {
        if (has_h_overflow) {
            paint.setStyle(.fill);
            paint.setColor(Color.rgb(26, 28, 32));
            canvas.drawRect(Rect.xywh(r.left + 1.0, r.bottom - h_bar_space, r.right - r.left - 2.0, h_bar_space - 1.0), paint);
            paint.setColor(uic.theme.border_subtle);
            canvas.drawRect(Rect.xywh(r.left, r.bottom - h_bar_space, r.right - r.left, 1.0), paint);

            const h_track_rect = Rect.xywh(h_track_left, h_track_y, h_track_w, h_track_h);
            paint.setColor(Color.argb(70, 38, 40, 46));
            canvas.drawRoundRect(h_track_rect, h_track_h * 0.5, h_track_h * 0.5, paint);

            const h_thumb_rect = Rect.xywh(thumb_x, h_track_y, thumb_w, h_track_h);
            const is_h_dragging = (uic.active_id == h_thumb_wid and uic.mouse_down);
            const is_h_hovered = (uic.hot_id == h_thumb_wid);
            paint.setColor(if (is_h_dragging) uic.theme.accent else if (is_h_hovered) Color.rgb(120, 124, 132) else Color.rgb(82, 86, 94));
            canvas.drawRoundRect(h_thumb_rect, h_track_h * 0.5, h_track_h * 0.5, paint);
        }

        // Outer table border
        paint.setStyle(.stroke);
        paint.setStrokeWidth(1.0);
        paint.setColor(uic.theme.border_subtle);
        canvas.drawRoundRect(r, 8, 8, paint);
    }
}

fn drawTableCell(
    uic: *Context,
    cell_text: []const u8,
    cell_x: f32,
    cell_top: f32,
    cell_w: f32,
    cell_h: f32,
    align_mode: TableAlign,
    is_header: bool,
    fonts: ResolvedMarkdownFonts,
    options: MarkdownOptions,
    block_idx: usize,
    cell_id: usize,
    result: *MarkdownResult,
) void {
    if (cell_text.len == 0) return;
    const pad_x: f32 = 10.0;
    const spans = parseInlineSpans(uic.arena, cell_text) catch return;
    const wrapped = wrapInlineSpansStyled(
        uic,
        spans,
        fonts.body,
        fonts.body_bold,
        fonts.body_italic,
        fonts.body_bold_italic,
        fonts.mono,
        @max(20.0, cell_w - pad_x * 2.0),
        options.base_dir,
    );
    if (wrapped.len == 0) return;

    const line_h: f32 = @max(18.0, fonts.body.getSize() * 1.44);
    const total_text_h = @as(f32, @floatFromInt(wrapped.len)) * line_h;
    const base_y = cell_top + @max(4.0, (cell_h - total_text_h) * 0.5);

    const text_col = if (is_header) Color.white else Color.rgb(226, 232, 240);
    for (wrapped, 0..) |w_line, line_idx| {
        const line_y = base_y + @as(f32, @floatFromInt(line_idx)) * line_h;
        const start_x = switch (align_mode) {
            .left => cell_x + pad_x,
            .center => cell_x + @max(pad_x, (cell_w - w_line.total_width) * 0.5),
            .right => cell_x + @max(pad_x, cell_w - pad_x - w_line.total_width),
        };
        drawWrappedLine(
            uic,
            w_line,
            start_x,
            line_y,
            line_h,
            text_col,
            is_header and fonts.body_bold == null,
            if (is_header) (fonts.body_bold orelse fonts.body) else fonts.body,
            fonts.mono,
            options,
            block_idx,
            cell_id * 100 + line_idx,
            result,
        );
    }
}

fn drawFallbackImageCard(
    uic: *Context,
    card_r: c.sk_rect_t,
    alt: []const u8,
    url: []const u8,
    hovered: bool,
    font_body: Font,
    font_mono: Font,
) void {
    const paint = uic.paint;
    const canvas = uic.canvas;

    paint.setStyle(.fill);
    paint.setColor(if (hovered) Color.rgb(36, 38, 42) else Color.rgb(24, 25, 28));
    canvas.drawRoundRect(card_r, 8.0, 8.0, paint);

    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(if (hovered) uic.theme.accent else uic.theme.border_subtle);
    canvas.drawRoundRect(card_r, 8.0, 8.0, paint);

    // Small crisp vector image glyph on left
    const icon_r = Rect.xywh(card_r.left + 10.0, card_r.top + 11.0, 20.0, 20.0);
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.25);
    paint.setColor(Color.rgb(125, 211, 252));
    canvas.drawRoundRect(icon_r, 3.0, 3.0, paint);
    paint.setStyle(.fill);
    canvas.drawCircle(icon_r.left + 6.0, icon_r.top + 6.5, 2.0, paint);
    if (PathBuilder.init()) |pb| {
        defer pb.deinit();
        pb.moveTo(icon_r.left + 3.0, icon_r.bottom - 3.5);
        pb.lineTo(icon_r.left + 8.5, icon_r.top + 10.5);
        pb.lineTo(icon_r.left + 12.5, icon_r.top + 14.0);
        pb.lineTo(icon_r.left + 15.5, icon_r.top + 11.5);
        pb.lineTo(icon_r.right - 2.5, icon_r.bottom - 3.5);
        if (pb.detach()) |mtn_path| {
            defer mtn_path.deinit();
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.25);
            canvas.drawPath(mtn_path, paint);
        } else |_| {}
    } else |_| {}

    const text_left = icon_r.right + 10.0;
    const text_right = @max(text_left + 12.0, card_r.right - 10.0);
    const save_cnt = canvas.save();
    defer canvas.restoreToCount(save_cnt);
    canvas.clipRect(Rect.ltrb(text_left, card_r.top, text_right, card_r.bottom), .intersect, false);

    paint.setStyle(.fill);
    paint.setColor(uic.theme.text_primary);
    const title_txt = if (alt.len > 0) alt else "Image";
    uic.drawTextCached(font_body, title_txt, text_left, card_r.top + 18.0);

    paint.setColor(uic.theme.text_muted);
    uic.drawTextCached(font_mono, url, text_left, card_r.top + 34.0);
}

fn renderImageBlock(
    uic: *Context,
    img: anytype,
    font_body: Font,
    font_mono: Font,
    options: MarkdownOptions,
    block_idx: usize,
    result: *MarkdownResult,
) void {
    const avail_w = @max(80.0, uic.availableWidth());
    const font_q: i32 = @intFromFloat(@round(font_body.getSize() * 10.0));
    const width_q: i32 = @as(i32, @intFromFloat(@round(avail_w * 4.0))) ^ (font_q *% 131);

    if (img.cached_width_q != width_q or img.cached_height <= 0.0) {
        const resolved_path = resolveMarkdownImagePath(uic.arena, img.url, options.base_dir);
        const max_w = @max(60.0, avail_w - 16.0);
        const max_h: f32 = if (img.spec_height > 0.0) @max(img.spec_height, 420.0) else 420.0;
        const disp = computeImageDisplaySize(resolved_path, img.spec_width, img.spec_height, max_w, max_h);

        img.cached_width_q = width_q;
        img.cached_resolved_path = resolved_path;
        if (disp.has_image) {
            const is_badge = (disp.disp_h <= 36.0 and img.title.len == 0 and img.spec_width == 0.0 and img.spec_height == 0.0);
            const caption_text = if (img.title.len > 0) img.title else img.alt;
            const footer_h: f32 = if (!is_badge and caption_text.len > 0) 24.0 else 0.0;
            img.cached_has_image = true;
            img.cached_is_badge = is_badge;
            img.cached_img_w = disp.disp_w;
            img.cached_img_h = disp.disp_h;
            img.cached_height = if (is_badge) disp.disp_h + 4.0 else disp.disp_h + 16.0 + footer_h;
        } else {
            img.cached_has_image = false;
            img.cached_is_badge = false;
            img.cached_img_w = @min(@max(180.0, avail_w), 460.0);
            img.cached_img_h = 42.0;
            img.cached_height = 42.0;
        }
    }

    const r = uic.nextRect(0, img.cached_height);
    maybeRecordScrollTarget(uic, r, block_idx, options, result);
    if (!uic.isRectInViewport(r)) return;

    const caption_text = if (img.title.len > 0) img.title else img.alt;
    const card_w: f32 = if (img.cached_has_image)
        (if (img.cached_is_badge)
            img.cached_img_w
        else
            @min(avail_w, @max(img.cached_img_w + 16.0, if (caption_text.len > 0) @as(f32, 180.0) else img.cached_img_w + 16.0)))
    else
        @min(avail_w, img.cached_img_w);

    const card_r = if (img.cached_has_image and img.cached_is_badge)
        Rect.xywh(r.left, r.top + 2.0, card_w, img.cached_img_h)
    else
        Rect.xywh(r.left, r.top, card_w, img.cached_height);

    const click_target = if (img.link_url.len > 0)
        img.link_url
    else if (img.cached_resolved_path.len > 0)
        img.cached_resolved_path
    else
        img.url;
    const img_wid = uic.resolveIdAndLabel(uic.fmt("{s}_blk_img_{d}", .{ options.id_salt, block_idx })).wid;
    const clicked = if (click_target.len > 0) uic.trackInteraction(img_wid, card_r, card_r) else false;
    const hovered = (click_target.len > 0 and uic.hot_id == img_wid);
    if (hovered) {
        result.hovered_link = click_target;
        uic.setCursor(.pointing_hand);
    }
    if (clicked) {
        result.clicked_link = click_target;
        uic.invalidateWindow();
    }

    if (uic.pass != .paint or !uic.shouldPaint(r)) return;

    const paint = uic.paint;
    const canvas = uic.canvas;

    if (!img.cached_has_image) {
        drawFallbackImageCard(uic, card_r, img.alt, img.url, hovered, font_body, font_mono);
        return;
    }

    if (img.cached_is_badge) {
        _ = root.drawMarkdownImage(uic, card_r, img.cached_resolved_path, "", 4.0);
        if (hovered) {
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.0);
            paint.setColor(uic.theme.accent);
            canvas.drawRoundRect(card_r, 4.0, 4.0, paint);
        }
        return;
    }

    // Figure card container
    paint.setStyle(.fill);
    paint.setColor(Color.rgb(18, 19, 21));
    canvas.drawRoundRect(card_r, 8.0, 8.0, paint);

    const img_r = Rect.xywh(
        card_r.left + (card_w - img.cached_img_w) * 0.5,
        card_r.top + 8.0,
        img.cached_img_w,
        img.cached_img_h,
    );

    // Subtle dark checkerboard backdrop behind transparent figures
    {
        const save_bg = canvas.save();
        defer canvas.restoreToCount(save_bg);
        canvas.clipRect(img_r, .intersect, false);
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(24, 25, 28));
        canvas.drawRect(img_r, paint);
        paint.setColor(Color.rgb(30, 32, 35));
        const cell: f32 = 16.0;
        const cols: usize = @intFromFloat(@ceil((img_r.right - img_r.left) / cell));
        const rows: usize = @intFromFloat(@ceil((img_r.bottom - img_r.top) / cell));
        for (0..rows) |ry| {
            for (0..cols) |rx| {
                if ((rx + ry) % 2 == 1) {
                    const cx0 = img_r.left + @as(f32, @floatFromInt(rx)) * cell;
                    const cy0 = img_r.top + @as(f32, @floatFromInt(ry)) * cell;
                    const cw = @min(cell, img_r.right - cx0);
                    const ch = @min(cell, img_r.bottom - cy0);
                    if (cw > 0.0 and ch > 0.0) {
                        canvas.drawRect(Rect.xywh(cx0, cy0, cw, ch), paint);
                    }
                }
            }
        }
    }

    _ = root.drawMarkdownImage(uic, img_r, img.cached_resolved_path, "", 4.0);

    if (caption_text.len > 0) {
        const footer_top = img_r.bottom + 8.0;
        const dims_opt = root.queryImageDimensions(img.cached_resolved_path, "");
        const dims_txt = if (dims_opt) |d|
            uic.fmt("{d}×{d}", .{ d.width, d.height })
        else
            "";
        const dims_w: f32 = if (dims_txt.len > 0) uic.measureTextCached(font_mono, dims_txt) + 12.0 else 0.0;
        const cap_right = @max(card_r.left + 16.0, card_r.right - 10.0 - dims_w);

        const save_cap = canvas.save();
        canvas.clipRect(Rect.ltrb(card_r.left + 10.0, footer_top, cap_right, card_r.bottom), .intersect, false);
        paint.setStyle(.fill);
        paint.setColor(uic.theme.text_muted);
        uic.drawTextCached(font_body, caption_text, card_r.left + 10.0, footer_top + 11.0);
        canvas.restoreToCount(save_cap);

        if (dims_txt.len > 0) {
            paint.setStyle(.fill);
            paint.setColor(Color.rgb(100, 116, 139));
            uic.drawTextCached(font_mono, dims_txt, card_r.right - dims_w + 2.0, footer_top + 11.0);
        }
    }

    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(if (hovered) uic.theme.accent else uic.theme.border_subtle);
    canvas.drawRoundRect(card_r, 8.0, 8.0, paint);
}

fn renderThematicBreak(uic: *Context) void {
    const r = uic.nextRect(0, 12.0);
    if (!uic.shouldPaint(r)) return;
    const mid_y = r.top + 6.0;
    uic.paint.setStyle(.fill);
    uic.paint.setColor(uic.theme.border_subtle);
    uic.canvas.drawRect(Rect.xywh(r.left, mid_y, r.right - r.left, 1.0), uic.paint);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "markdown parser: blocks, callouts, lists, tables, and inline spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const sample_md =
        \\# Heading One
        \\
        \\Paragraph with **bold text**, *italic*, `inline_code()`, and [Skia Docs](https://skia.org).
        \\
        \\> [!TIP]
        \\> Use `zig build run-markdown` for live hot-reloading.
        \\
        \\- [x] Task completed
        \\- [ ] Task pending
        \\1. Ordered item
        \\
        \\| Module | Pass |
        \\| :--- | :---: |
        \\| `ui` | 2-phase |
        \\
        \\```zig
        \\const x: u32 = 42;
        \\```
        \\
        \\---
    ;

    const blocks = try parseBlocks(arena.allocator(), sample_md);
    try std.testing.expectEqual(@as(usize, 9), blocks.len);

    try std.testing.expect(blocks[0] == .heading);
    try std.testing.expectEqual(@as(u8, 1), blocks[0].heading.level);
    try std.testing.expectEqualStrings("Heading One", blocks[0].heading.text);

    try std.testing.expect(blocks[1] == .paragraph);
    const spans = try parseInlineSpans(arena.allocator(), blocks[1].paragraph.text);
    try std.testing.expect(spans.len >= 7);

    try std.testing.expect(blocks[2] == .blockquote);
    try std.testing.expectEqual(CalloutKind.tip, blocks[2].blockquote.callout.?);

    try std.testing.expect(blocks[3] == .list_item);
    try std.testing.expectEqual(ListMarker{ .task = true }, blocks[3].list_item.marker);

    try std.testing.expect(blocks[6] == .table);
    try std.testing.expectEqual(@as(usize, 2), blocks[6].table.headers.len);
    try std.testing.expectEqual(TableAlign.center, blocks[6].table.alignments[1]);

    try std.testing.expect(blocks[7] == .code_block);
    try std.testing.expectEqualStrings("zig", blocks[7].code_block.language);

    try std.testing.expect(blocks[8] == .thematic_break);
}

test "markdown component rendering and link click interaction" {
    const surface = try skia.Surface.initRasterN32Premul(480, 640);
    defer surface.deinit();

    const paint = try skia.Paint.init();
    defer paint.deinit();
    paint.setAntiAlias(true);

    const font = try Font.init(null, 14.0);
    defer font.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const doc =
        \\# Markdown Component
        \\Click [Open Docs](https://ziglang.org) or review the table below.
        \\> [!NOTE]
        \\> Hardware scissor clipping active.
        \\```zig
        \\pub fn main() void {}
        \\```
    ;

    const root_rect = Rect.xywh(0, 0, 480, 640);

    // Input pass + Paint pass
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    const res_input = uic.markdownEx(doc, .{});
    uic.endPass();
    try std.testing.expectEqual(@as(usize, 4), res_input.block_count);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    const res_paint = uic.markdownEx(doc, .{});
    uic.endPass();
    try std.testing.expectEqual(@as(usize, 4), res_paint.block_count);

    // Nested link inside bold `**Heading ([lines 3–19](file:///.../test.md#L3-L19))**` and backtick link label `[`EditorState`](file:///...)`
    const nested = "**Markdown Headings ([lines 3–19](file:///workspace/project/test.md#L3-L19))**: See [`EditorState`](file:///src/app/state.zig#L10) and read_file_name.";
    const nested_spans = try parseInlineSpans(arena.allocator(), nested);
    try std.testing.expectEqual(@as(usize, 6), nested_spans.len);
    try std.testing.expectEqual(InlineStyle.bold, nested_spans[0].style);
    try std.testing.expectEqualStrings("Markdown Headings (", nested_spans[0].text);
    try std.testing.expectEqual(InlineStyle.link, nested_spans[1].style);
    try std.testing.expectEqualStrings("lines 3–19", nested_spans[1].text);
    try std.testing.expectEqualStrings("file:///workspace/project/test.md#L3-L19", nested_spans[1].link_url);
    try std.testing.expectEqual(InlineStyle.bold, nested_spans[2].style);
    try std.testing.expectEqualStrings(")", nested_spans[2].text);
    try std.testing.expectEqual(InlineStyle.link, nested_spans[4].style);
    try std.testing.expectEqualStrings("EditorState", nested_spans[4].text);

    // Heading slug matching & line lookup
    const multi_sec =
        \\# Top Title
        \\Intro text
        \\```zig
        \\# Not A Heading Inside Fence
        \\```
        \\## Zig Standard Library
        \\Details here
    ;
    try std.testing.expect(headingMatchesSlug("Zig Standard Library", "#Zig-Standard-Library"));
    try std.testing.expectEqual(@as(?usize, 6), findHeadingLine(multi_sec, "#Zig-Standard-Library"));
}

test "markdown blockquotes: separate lines for ordered lists, hard breaks, and paragraphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // 1. User's ordered list within blockquote: must preserve separate lines
    const list_md =
        \\> 1. Prediction
        \\> 2. Caching
        \\> 3. Replication
    ;
    const list_blocks = try parseBlocks(arena.allocator(), list_md);
    try std.testing.expectEqual(@as(usize, 1), list_blocks.len);
    try std.testing.expect(list_blocks[0] == .blockquote);
    const bq_lines = list_blocks[0].blockquote.lines;
    try std.testing.expectEqual(@as(usize, 3), bq_lines.len);
    try std.testing.expectEqualStrings("1. Prediction", bq_lines[0]);
    try std.testing.expectEqualStrings("2. Caching", bq_lines[1]);
    try std.testing.expectEqualStrings("3. Replication", bq_lines[2]);

    // 2. Soft wrap joining vs hard break
    const soft_md =
        \\> First line of quote
        \\> that continues on second line
    ;
    const soft_blocks = try parseBlocks(arena.allocator(), soft_md);
    try std.testing.expectEqual(@as(usize, 1), soft_blocks.len);
    try std.testing.expectEqual(@as(usize, 1), soft_blocks[0].blockquote.lines.len);
    try std.testing.expectEqualStrings("First line of quote that continues on second line", soft_blocks[0].blockquote.lines[0]);

    // 3. Hard break with 2 trailing spaces
    const hard_md =
        \\> Line one  
        \\> Line two
    ;
    const hard_blocks = try parseBlocks(arena.allocator(), hard_md);
    try std.testing.expectEqual(@as(usize, 1), hard_blocks.len);
    try std.testing.expectEqual(@as(usize, 2), hard_blocks[0].blockquote.lines.len);
    try std.testing.expectEqualStrings("Line one", hard_blocks[0].blockquote.lines[0]);
    try std.testing.expectEqualStrings("Line two", hard_blocks[0].blockquote.lines[1]);

    // 4. Two-phase rendering determinism (Pass.input == Pass.paint)
    const surface = try skia.Surface.initRasterN32Premul(480, 640);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 14.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const root_rect = Rect.xywh(0, 0, 480, 640);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(list_md, .{});
    const input_rects = uic.last_input_rect_count;
    uic.endPass();

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(list_md, .{});
    const paint_rects = uic.last_paint_rect_count;
    uic.endPass();

    try std.testing.expectEqual(input_rects, paint_rects);
}

test "markdown split tables and tables without delimiter rows: parsing, proportional columns, and 2-phase rendering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const split_tables_md =
        \\| Bit 7 | Bit 6 | Bit 5 | Bit 4 | Bit 3 | Bit 2 | Bit 1 | Bit 0 |
        \\| ----- | ----- | ----- | ----- | ----- | ----- | ----- | ----- |
        \\| 1 | 0 | 0 | 1 | 1 | 0 | 0 | 1 |
        \\| IO Mode = 1 |  * Mode * | Mode (Mode 0 == 00) | Port A |
        \\
        \\| Bit 3 | Bit 2 | Bit 1 | Bit 0 |
        \\| 1 | 0 | 0 | 1 |
        \\| Port B Control (Bit 1) | Port C Upper Control (Bit 2) | Port C Lower Control (Bit 0) |
    ;

    // 1. Verify parseBlocks correctly identifies BOTH tables
    const blocks = try parseBlocks(arena.allocator(), split_tables_md);
    try std.testing.expectEqual(@as(usize, 2), blocks.len);

    // Table 1 (with standard separator row and variable column counts)
    try std.testing.expect(blocks[0] == .table);
    const tbl1 = blocks[0].table;
    try std.testing.expectEqual(@as(usize, 8), tbl1.headers.len);
    try std.testing.expectEqualStrings("Bit 7", tbl1.headers[0]);
    try std.testing.expectEqualStrings("Bit 0", tbl1.headers[7]);
    try std.testing.expectEqual(@as(usize, 2), tbl1.rows.len);
    try std.testing.expectEqual(@as(usize, 8), tbl1.rows[0].len);
    try std.testing.expectEqualStrings("1", tbl1.rows[0][0]);
    try std.testing.expectEqual(@as(usize, 4), tbl1.rows[1].len);
    try std.testing.expectEqualStrings("IO Mode = 1", tbl1.rows[1][0]);
    try std.testing.expectEqualStrings("* Mode *", tbl1.rows[1][1]);
    try std.testing.expectEqualStrings("Mode (Mode 0 == 00)", tbl1.rows[1][2]);
    try std.testing.expectEqualStrings("Port A", tbl1.rows[1][3]);

    // Table 2 (omitted separator row, split/continuation table)
    try std.testing.expect(blocks[1] == .table);
    const tbl2 = blocks[1].table;
    try std.testing.expectEqual(@as(usize, 4), tbl2.headers.len);
    try std.testing.expectEqualStrings("Bit 3", tbl2.headers[0]);
    try std.testing.expectEqualStrings("Bit 0", tbl2.headers[3]);
    try std.testing.expectEqual(@as(usize, 2), tbl2.rows.len);
    try std.testing.expectEqual(@as(usize, 4), tbl2.rows[0].len);
    try std.testing.expectEqualStrings("1", tbl2.rows[0][0]);
    try std.testing.expectEqualStrings("1", tbl2.rows[0][3]);
    try std.testing.expectEqual(@as(usize, 3), tbl2.rows[1].len);
    try std.testing.expectEqualStrings("Port B Control (Bit 1)", tbl2.rows[1][0]);
    try std.testing.expectEqualStrings("Port C Upper Control (Bit 2)", tbl2.rows[1][1]);
    try std.testing.expectEqualStrings("Port C Lower Control (Bit 0)", tbl2.rows[1][2]);

    // 2. Two-phase rendering determinism (Pass.input == Pass.paint)
    const surface = try skia.Surface.initRasterN32Premul(640, 600);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const root_rect = Rect.xywh(0, 0, 640, 600);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(split_tables_md, .{});
    uic.endPass();
    const input_rects = uic.last_input_rect_count;

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(split_tables_md, .{});
    uic.endPass();
    const paint_rects = uic.last_paint_rect_count;

    try std.testing.expectEqual(input_rects, paint_rects);
    try std.testing.expect(input_rects > 0);
}

test "markdown split tables with intermediate highlighted header row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const split_table_single_md =
        \\| Bit 7 | Bit 6 | Bit 5 | Bit 4 |
        \\| ----- | ----- | ----- | ----- |
        \\| 1 | 0 | 0 | 1 |
        \\| IO Mode = 1 |  * Mode * | Mode (Mode 0 == 00) | Port A |
        \\| Bit 3 | Bit 2 | Bit 1 | Bit 0 |
        \\| ----- | ----- | ----- | ----- |
        \\| 1 | 0 | 0 | 1 |
        \\| Port B Control (Bit 1) | Port C Upper Control (Bit 2) | Port C Lower Control (Bit 0) | - |
    ;

    const blocks = try parseBlocks(arena.allocator(), split_table_single_md);
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expect(blocks[0] == .table);
    const tbl = blocks[0].table;

    // Header 0
    try std.testing.expectEqual(@as(usize, 4), tbl.headers.len);
    try std.testing.expectEqualStrings("Bit 7", tbl.headers[0]);
    try std.testing.expectEqualStrings("Bit 4", tbl.headers[3]);

    // Rows: 5 rows total
    try std.testing.expectEqual(@as(usize, 5), tbl.rows.len);
    try std.testing.expectEqual(@as(usize, 5), tbl.is_header_row.len);

    // Row 0: body
    try std.testing.expectEqual(false, tbl.is_header_row[0]);
    try std.testing.expectEqualStrings("1", tbl.rows[0][0]);

    // Row 1: body
    try std.testing.expectEqual(false, tbl.is_header_row[1]);
    try std.testing.expectEqualStrings("IO Mode = 1", tbl.rows[1][0]);

    // Row 2: intermediate highlighted header row ("Bit 3 | Bit 2 | Bit 1 | Bit 0")
    try std.testing.expectEqual(true, tbl.is_header_row[2]);
    try std.testing.expectEqualStrings("Bit 3", tbl.rows[2][0]);
    try std.testing.expectEqualStrings("Bit 2", tbl.rows[2][1]);
    try std.testing.expectEqualStrings("Bit 1", tbl.rows[2][2]);
    try std.testing.expectEqualStrings("Bit 0", tbl.rows[2][3]);

    // Row 3: body
    try std.testing.expectEqual(false, tbl.is_header_row[3]);
    try std.testing.expectEqualStrings("1", tbl.rows[3][0]);

    // Row 4: body
    try std.testing.expectEqual(false, tbl.is_header_row[4]);
    try std.testing.expectEqualStrings("Port B Control (Bit 1)", tbl.rows[4][0]);
    try std.testing.expectEqualStrings("-", tbl.rows[4][3]);

    // 2-phase determinism
    const surface = try skia.Surface.initRasterN32Premul(640, 600);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const root_rect = Rect.xywh(0, 0, 640, 600);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(split_table_single_md, .{});
    uic.endPass();
    const in_rects = uic.last_input_rect_count;

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(split_table_single_md, .{});
    uic.endPass();
    const pt_rects = uic.last_paint_rect_count;

    try std.testing.expectEqual(in_rects, pt_rects);
    try std.testing.expect(in_rects > 0);
}

test "markdown LaTeX math (\\rightarrow, O(\\log L), superscripts/subscripts), nested list indentation, and code pill wrapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // 1. Direct LaTeX math formatting checks
    try std.testing.expectEqualStrings("→", try formatLatexMath(arena.allocator(), "\\rightarrow"));
    try std.testing.expectEqualStrings("O(log L)", try formatLatexMath(arena.allocator(), "O(\\log L)"));
    try std.testing.expectEqualStrings("2⁸ - 1", try formatLatexMath(arena.allocator(), "2^8 - 1"));
    try std.testing.expectEqualStrings("x₀ + x₁ ≤ yₙ", try formatLatexMath(arena.allocator(), "x_0 + x_1 \\le y_n"));
    try std.testing.expectEqualStrings("(a + b)/c", try formatLatexMath(arena.allocator(), "\\frac{a + b}{c}"));
    try std.testing.expectEqualStrings("√(x² + y²)", try formatLatexMath(arena.allocator(), "\\sqrt{x^2 + y^2}"));

    // 2. Inline spans with `\rightarrow` inside bold & plain text + currency preservation
    const rbs_line = "**`8'h00 - 8'h00` $\\rightarrow$ `diff = 8'h00, bout = 0` (All-Zeros / `borrow[0]` Check)**";
    const rbs_spans = try parseInlineSpans(arena.allocator(), rbs_line);
    try std.testing.expectEqual(@as(usize, 6), rbs_spans.len);
    try std.testing.expectEqual(InlineStyle.code, rbs_spans[0].style);
    try std.testing.expectEqualStrings("8'h00 - 8'h00", rbs_spans[0].text);
    try std.testing.expectEqual(InlineStyle.bold, rbs_spans[1].style);
    try std.testing.expectEqualStrings(" → ", rbs_spans[1].text);
    try std.testing.expectEqual(InlineStyle.code, rbs_spans[2].style);
    try std.testing.expectEqualStrings("diff = 8'h00, bout = 0", rbs_spans[2].text);

    const currency_line = "Costs $100 and $200 or \\$50 in total.";
    const currency_spans = try parseInlineSpans(arena.allocator(), currency_line);
    try std.testing.expectEqual(@as(usize, 1), currency_spans.len);
    try std.testing.expectEqualStrings("Costs $100 and $200 or $50 in total.", currency_spans[0].text);

    // 3. Table cells containing bitwise OR inside backticks (`a | b`) and escaped pipe (`\|`)
    const tbl_md =
        \\| Expression | Meaning |
        \\| :--- | :--- |
        \\| `(~a & b) | bin` | Borrow out \| carry |
    ;
    const tbl_blocks = try parseBlocks(arena.allocator(), tbl_md);
    try std.testing.expectEqual(@as(usize, 1), tbl_blocks.len);
    try std.testing.expect(tbl_blocks[0] == .table);
    try std.testing.expectEqual(@as(usize, 2), tbl_blocks[0].table.rows[0].len);
    try std.testing.expectEqualStrings("`(~a & b) | bin`", tbl_blocks[0].table.rows[0][0]);
    try std.testing.expectEqualStrings("Borrow out | carry", tbl_blocks[0].table.rows[0][1]);

    // 4. Full Ripple-Borrow Subtractor markdown (2-phase Pass.input & Pass.paint determinism)
    const rbs_doc =
        \\Here is what each of the 4 directed corner cases in [`tb_nbitRBS.sv`](file:///tb_nbitRBS.sv) specifically tests inside an 8-bit ripple-borrow chain:
        \\
        \\1. **`8'h00 - 8'h00` $\rightarrow$ `diff = 8'h00, bout = 0` (All-Zeros / `borrow[0]` Check)**
        \\   - **What it tests:** Every bit stage gets `a=0, b=0`.
        \\   - **What bug it catches:** If `borrow[0]` (the initial borrow-in to bit 0) were accidentally tied to `1` or left floating (`x`), `0 - 0` would fail immediately.
        \\
        \\2. **`8'hFF - 8'hFF` $\rightarrow$ `diff = 8'h00, bout = 0` (All-Ones Cancellation)**
        \\    - **What it tests:** Every bit stage gets `a=1, b=1, bin=0`.
        \\    - **What bug it catches:** Verifies that subtracting identical `1`s cancels to `0` at every bit position and never generates a false borrow (`(~a & b)` must be `0` when `a=1, b=1`).
    ;
    const rbs_blocks = try parseBlocks(arena.allocator(), rbs_doc);
    try std.testing.expectEqual(@as(usize, 7), rbs_blocks.len);
    try std.testing.expectEqual(@as(u8, 0), rbs_blocks[1].list_item.indent);
    try std.testing.expectEqual(@as(u8, 1), rbs_blocks[2].list_item.indent);
    try std.testing.expectEqual(@as(u8, 1), rbs_blocks[5].list_item.indent);

    const surface = try skia.Surface.initRasterN32Premul(420, 600);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const root_rect = Rect.xywh(0, 0, 420, 600);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(rbs_doc, .{});
    uic.endPass();
    const in_cnt = uic.last_input_rect_count;

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 10, 10, false, false, false);
    _ = uic.markdownEx(rbs_doc, .{});
    uic.endPass();
    const pt_cnt = uic.last_paint_rect_count;

    try std.testing.expectEqual(in_cnt, pt_cnt);
    try std.testing.expect(in_cnt > 0);
}

test "markdown overflowing code block horizontal scrolling (scroll_dx and Shift+scroll_dy) and 2-phase determinism" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const surface = try skia.Surface.initRasterN32Premul(320, 400);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const code_md =
        \\```zig
        \\pub fn extremelyLongFunctionDeclarationThatOverflowsTheNarrowViewportHorizontally(param_a: usize, param_b: []const u8, param_c: u64) !void {
        \\    return;
        \\}
        \\```
    ;

    const root_rect = Rect.xywh(0, 0, 320, 400);

    // Frame 1: Initial render (scroll_x starts at 0)
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 100, 50, false, false, false);
    _ = uic.markdownEx(code_md, .{});
    uic.endPass();
    try std.testing.expectEqual(@as(f32, 0.0), uic.fallback_code_block_scroll_state.scroll_x);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 100, 50, false, false, false);
    _ = uic.markdownEx(code_md, .{});
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 2: Horizontal trackpad scroll (`scroll_dx < 0` scrolls right) while hovering the code block
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 100, 50, false, false, false);
    uic.scroll_dx = -48.0;
    uic.scroll_dy = 0.0;
    _ = uic.markdownEx(code_md, .{});
    uic.endPass();
    try std.testing.expectApproxEqAbs(@as(f32, 48.0), uic.fallback_code_block_scroll_state.scroll_x, 0.1);
    try std.testing.expect(uic.dirty_rect != null);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 100, 50, false, false, false);
    _ = uic.markdownEx(code_md, .{});
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Frame 3: Shift + vertical scroll wheel (`mouse_shift = true`, `scroll_dy < 0`) scrolls further right
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 100, 50, false, false, false);
    uic.scroll_dx = 0.0;
    uic.scroll_dy = -32.0;
    uic.mouse_shift = true;
    _ = uic.markdownEx(code_md, .{});
    uic.endPass();
    uic.mouse_shift = false;
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), uic.fallback_code_block_scroll_state.scroll_x, 0.1);
}

test "markdown SystemVerilog fenced code blocks (systemverilog, system verilog, sv, verilog) and bubble code rendering" {
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("systemverilog"));
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("SystemVerilog"));
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("system verilog"));
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("system-verilog"));
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("system_verilog"));
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("verilog"));
    try std.testing.expectEqual(root.CodeLanguage.systemverilog, root.CodeLanguage.fromFence("sv"));
    try std.testing.expectEqual(root.CodeLanguage.plain, root.CodeLanguage.fromFence("text"));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const sv_md =
        \\## D1: Fixed-Length Array Semantics
        \\
        \\```systemverilog
        \\logic [3:0] a [0:7];
        \\logic [$clog2(8)-1:0] idx;
        \\initial begin
        \\    a = '{default: 4'h3};
        \\    a[0] = op_e'(3'd2);
        \\    $display("%0d %0d", $size(a), $dimensions(a));
        \\end
        \\```
        \\
        \\```text
        \\TODO
        \\```
    ;

    const blocks = try parseBlocks(arena.allocator(), sv_md);
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expect(blocks[1] == .code_block);
    try std.testing.expectEqualStrings("systemverilog", blocks[1].code_block.language);
    try std.testing.expectEqual(@as(usize, 7), blocks[1].code_block.lines.len);

    const surface = try skia.Surface.initRasterN32Premul(520, 480);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const root_rect = Rect.xywh(0, 0, 520, 480);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 20, 20, false, false, false);
    _ = uic.markdownEx(sv_md, .{});
    _ = uic.markdownBubble(sv_md, .{});
    uic.endPass();
    const in_rects = uic.last_input_rect_count;

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 20, 20, false, false, false);
    _ = uic.markdownEx(sv_md, .{});
    _ = uic.markdownBubble(sv_md, .{});
    uic.endPass();
    const pt_rects = uic.last_paint_rect_count;

    try std.testing.expectEqual(in_rects, pt_rects);
}

test "markdown images: block & inline parsing, path resolution, 2-phase rendering, and click interaction" {
    defer root.image_viewer_mod.clearImageCache();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // 1. Parse standalone image blocks (standard, sized with title, linked badge, HTML <img>)
    const img_md =
        \\# Images Showcase
        \\
        \\![Architecture](assets/diagram.png "System Diagram")
        \\
        \\![Scaled|120x60](icons/logo.svg)
        \\
        \\[![Zig Badge](https://img.shields.io/badge/zig-0.17.0-F7A41D)](https://ziglang.org)
        \\
        \\<p align="center"><img src="shots/preview.png" alt="Preview" width="240" height="120"></p>
        \\
        \\Paragraph with inline badge ![inline](https://img.shields.io/badge/status-ok-green) and text.
    ;
    const blocks = try parseBlocks(arena.allocator(), img_md);
    try std.testing.expectEqual(@as(usize, 6), blocks.len);

    try std.testing.expect(blocks[0] == .heading);
    try std.testing.expect(blocks[1] == .image);
    try std.testing.expectEqualStrings("Architecture", blocks[1].image.alt);
    try std.testing.expectEqualStrings("assets/diagram.png", blocks[1].image.url);
    try std.testing.expectEqualStrings("System Diagram", blocks[1].image.title);

    try std.testing.expect(blocks[2] == .image);
    try std.testing.expectEqualStrings("Scaled", blocks[2].image.alt);
    try std.testing.expectEqual(@as(f32, 120.0), blocks[2].image.spec_width);
    try std.testing.expectEqual(@as(f32, 60.0), blocks[2].image.spec_height);

    try std.testing.expect(blocks[3] == .image);
    try std.testing.expectEqualStrings("Zig Badge", blocks[3].image.alt);
    try std.testing.expectEqualStrings("https://img.shields.io/badge/zig-0.17.0-F7A41D", blocks[3].image.url);
    try std.testing.expectEqualStrings("https://ziglang.org", blocks[3].image.link_url);

    try std.testing.expect(blocks[4] == .image);
    try std.testing.expectEqualStrings("Preview", blocks[4].image.alt);
    try std.testing.expectEqualStrings("shots/preview.png", blocks[4].image.url);
    try std.testing.expectEqual(@as(f32, 240.0), blocks[4].image.spec_width);
    try std.testing.expectEqual(@as(f32, 120.0), blocks[4].image.spec_height);

    try std.testing.expect(blocks[5] == .paragraph);
    const p_spans = try parseInlineSpans(arena.allocator(), blocks[5].paragraph.text);
    try std.testing.expectEqual(@as(usize, 3), p_spans.len);
    try std.testing.expectEqual(InlineStyle.image, p_spans[1].style);
    try std.testing.expectEqualStrings("inline", p_spans[1].text);
    try std.testing.expectEqualStrings("https://img.shields.io/badge/status-ok-green", p_spans[1].image_url);

    // 2. Relative path resolution with `base_dir` including `..`
    const rel_resolved = resolveMarkdownImagePath(arena.allocator(), "../icons/app.png", "docs/guides");
    try std.testing.expectEqualStrings("docs/icons/app.png", rel_resolved);
    const data_uri = "data:image/svg+xml;utf8,%3Csvg%20width%3D%2264%22%20height%3D%2240%22%3E%3Crect%20x%3D%222%22%20y%3D%222%22%20width%3D%2260%22%20height%3D%2236%22%20fill%3D%22%2338BDF8%22/%3E%3C/svg%3E";
    try std.testing.expectEqualStrings(data_uri, resolveMarkdownImagePath(arena.allocator(), data_uri, "docs"));

    // 3. Create temporary PNG file on disk & test relative path resolution + rendering + click interaction
    const tmp_png_path = "/tmp/__md_preview_test_img__.png";
    {
        const img_surf = try skia.Surface.initRasterN32Premul(80, 50);
        defer img_surf.deinit();
        img_surf.canvas().clear(Color.rgb(56, 189, 248));
        const png = try img_surf.encodePng();
        defer png.deinit();
        const fp = std.c.fopen(tmp_png_path, "wb") orelse return error.InvalidOperation;
        defer _ = std.c.fclose(fp);
        _ = std.c.fwrite(png.slice().ptr, 1, png.slice().len, fp);
    }
    defer _ = platform.fs_util.unlink(tmp_png_path);

    const render_md =
        \\[![Badge](https://img.shields.io/badge/docs-pass-brightgreen)](https://ziglang.org)
        \\
        \\![Local PNG](__md_preview_test_img__.png "Temp PNG")
        \\
        \\![Embedded SVG](data:image/svg+xml;utf8,%3Csvg%20width%3D%2264%22%20height%3D%2240%22%3E%3Crect%20x%3D%222%22%20y%3D%222%22%20width%3D%2260%22%20height%3D%2236%22%20fill%3D%22%2338BDF8%22/%3E%3C/svg%3E)
        \\
        \\![Missing Asset](missing/does_not_exist.png)
    ;

    const surface = try skia.Surface.initRasterN32Premul(520, 480);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const root_rect = Rect.xywh(0, 0, 520, 480);
    const md_opts = MarkdownOptions{ .base_dir = "/tmp" };

    // Frame 1: Pass.input + Pass.paint determinism
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 20, 12, false, false, false);
    const res_in = uic.markdownEx(render_md, md_opts);
    _ = uic.markdownBubble(render_md, .{ .base_dir = "/tmp" });
    uic.endPass();
    const in_rects = uic.last_input_rect_count;
    try std.testing.expectEqual(@as(usize, 4), res_in.block_count);
    try std.testing.expectEqualStrings("https://ziglang.org", res_in.hovered_link.?);

    uic.beginPass(.paint, arena.allocator(), surface.canvas(), root_rect, 20, 12, false, false, false);
    const res_pt = uic.markdownEx(render_md, md_opts);
    _ = uic.markdownBubble(render_md, .{ .base_dir = "/tmp" });
    uic.endPass();
    const pt_rects = uic.last_paint_rect_count;
    try std.testing.expectEqual(in_rects, pt_rects);
    try std.testing.expectEqual(@as(usize, 4), res_pt.block_count);

    // Frame 2: Click on linked Shields.io badge (press then release at (20, 12))
    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 20, 12, true, true, false);
    _ = uic.markdownEx(render_md, md_opts);
    uic.endPass();

    uic.beginPass(.input, arena.allocator(), surface.canvas(), root_rect, 20, 12, false, false, true);
    const click_res = uic.markdownEx(render_md, md_opts);
    uic.endPass();
    try std.testing.expectEqualStrings("https://ziglang.org", click_res.clicked_link.?);
}

test "markdown code block Copy and Insert header actions, clipboard feedback, and 2-phase determinism" {
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();

    const MockClip = struct {
        var buf: [1024]u8 = undefined;
        var len: usize = 0;
        fn setClip(ptr: [*]const u8, count: usize) callconv(.c) void {
            const n = @min(count, buf.len);
            if (n > 0) @memcpy(buf[0..n], ptr[0..n]);
            len = n;
        }
    };
    MockClip.len = 0;

    var pctx = platform.PlatformContext{
        .width = 520.0,
        .height = 320.0,
        .host_set_clipboard = MockClip.setClip,
    };
    pctx.bindHostStores(&store, &snap);

    const surface = try skia.Surface.initRasterN32Premul(520, 320);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
        .platform_ctx = &pctx,
    };
    defer uic.deinit();

    const code_md =
        \\```zig
        \\const a = 1;
        \\const b = 2;
        \\```
    ;
    const win_r = Rect.xywh(0, 0, 520, 320);
    const md_opts = MarkdownOptions{
        .id_salt = "cb_act_test",
        .enable_insert_action = true,
    };

    // 1. Frame 1: Pass.input + Pass.paint 2-phase determinism
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    const res1 = uic.markdownEx(code_md, md_opts);
    uic.endPass();
    try std.testing.expectEqual(@as(usize, 1), res1.block_count);
    try std.testing.expect(!res1.copied_code);
    try std.testing.expectEqual(@as(?[]const u8, null), res1.inserted_code);

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    _ = uic.markdownEx(code_md, md_opts);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 2. Click Copy button in header_r top-right (win_r right=520, copy_r at right-8, top+4.5..23.5)
    const copy_x: f32 = 520.0 - 28.0;
    const copy_y: f32 = 14.0;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, copy_x, copy_y, true, true, false);
    _ = uic.markdownEx(code_md, md_opts);
    uic.endPass();

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, copy_x, copy_y, false, false, true);
    const copy_res = uic.markdownEx(code_md, md_opts);
    uic.endPass();

    try std.testing.expect(copy_res.copied_code);
    try std.testing.expectEqualStrings("const a = 1;\nconst b = 2;", MockClip.buf[0..MockClip.len]);
    const copy_wid = uic.resolveIdAndLabel("##cb_copy_cb_act_test_0").wid;
    const copy_st = uic.useCopyFeedbackState("cb_act_test_cb_copy_0", copy_wid);
    try std.testing.expect(copy_st.is_active);

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, copy_x, copy_y, false, false, false);
    _ = uic.markdownEx(code_md, md_opts);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // 3. Click Insert button just to the left of Copy slot
    const copied_tw = uic.measureTextCached(font, "✓ Copied");
    const copy_slot_w = @max(68.0, copied_tw + 14.0);
    const insert_x: f32 = 520.0 - copy_slot_w - 8.0 - 6.0 - 24.0;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, insert_x, copy_y, true, true, false);
    _ = uic.markdownEx(code_md, md_opts);
    uic.endPass();

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, insert_x, copy_y, false, false, true);
    const ins_res = uic.markdownEx(code_md, md_opts);
    uic.endPass();

    try std.testing.expect(ins_res.inserted_code != null);
    try std.testing.expectEqualStrings("const a = 1;\nconst b = 2;", ins_res.inserted_code.?);

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, insert_x, copy_y, false, false, false);
    _ = uic.markdownEx(code_md, md_opts);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "markdown code block narrow 260pt header language elision and 2-phase determinism" {
    const surface = try skia.Surface.initRasterN32Premul(260, 320);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const md_src =
        \\```systemverilog_extended
        \\module top(input logic clk);
        \\endmodule
        \\```
        \\
        \\```typescript
        \\export const answer = 42;
        \\```
    ;
    const win_r = Rect.xywh(0, 0, 260, 320);
    const md_opts = MarkdownOptions{
        .id_salt = "narrow_cb_test",
        .enable_insert_action = true,
    };

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    const res_in = uic.markdownEx(md_src, md_opts);
    uic.endPass();
    try std.testing.expectEqual(@as(usize, 2), res_in.block_count);

    surface.canvas().clear(Color.rgb(18, 19, 20));
    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, -100, -100, false, false, false);
    const res_pt = uic.markdownEx(md_src, md_opts);
    uic.endPass();

    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expectEqual(@as(usize, 2), res_pt.block_count);

    // At 260pt width with Copy + Insert buttons, long language tags elide with "…" inside avail_lang_w
    const copied_tw = uic.measureTextCached(font, "✓ Copied");
    const copy_slot_w = @max(68.0, copied_tw + 14.0);
    const insert_tw = uic.measureTextCached(font, "Insert");
    const insert_w = @max(60.0, insert_tw + 24.0);
    const actions_left = 260.0 - copy_slot_w - 8.0 - 6.0 - insert_w;
    const avail_lang_w = @max(0.0, (actions_left - 8.0) - 24.0);
    const elided_sv = root.elideTextToWidth(&uic, font, "systemverilog_extended", avail_lang_w);
    try std.testing.expect(std.mem.endsWith(u8, elided_sv, "…"));
    try std.testing.expect(uic.measureTextCached(font, elided_sv) <= avail_lang_w);

    // Verify the safety gutter directly before Insert button stays clean header fill (rgb(29, 30, 33))
    const gutter_x: i32 = @intFromFloat(@floor(actions_left - 4.0));
    for ([_]i32{ 10, 14, 18 }) |py| {
        try std.testing.expectEqual(Color.rgb(29, 30, 33), try surface.peekPixelColor(gutter_x, py));
    }
}

test "markdown headings H1-H6 + Setext, source_line, <kbd>, <br>, autolinks, HTML entities, and bold-italic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const md_doc =
        \\Setext Title
        \\============
        \\
        \\Setext Subtitle
        \\---------------
        \\
        \\### H3 Heading
        \\#### H4 Heading
        \\##### H5 Heading
        \\###### H6 Heading
        \\
        \\Press <kbd>Cmd+Shift+V</kbd><br>See <https://ziglang.org> or https://example.com/docs &mdash; A&nbsp;&rarr;&nbsp;B &copy; ***bold italic***.
    ;

    const blocks = try parseBlocks(arena.allocator(), md_doc);
    try std.testing.expectEqual(@as(usize, 7), blocks.len);

    try std.testing.expect(blocks[0] == .heading);
    try std.testing.expectEqual(@as(u8, 1), blocks[0].heading.level);
    try std.testing.expectEqualStrings("Setext Title", blocks[0].heading.text);
    try std.testing.expectEqual(@as(u32, 1), blocks[0].heading.source_line);

    try std.testing.expect(blocks[1] == .heading);
    try std.testing.expectEqual(@as(u8, 2), blocks[1].heading.level);
    try std.testing.expectEqualStrings("Setext Subtitle", blocks[1].heading.text);
    try std.testing.expectEqual(@as(u32, 4), blocks[1].heading.source_line);

    try std.testing.expectEqual(@as(u8, 3), blocks[2].heading.level);
    try std.testing.expectEqual(@as(u8, 4), blocks[3].heading.level);
    try std.testing.expectEqual(@as(u8, 5), blocks[4].heading.level);
    try std.testing.expectEqual(@as(u8, 6), blocks[5].heading.level);
    try std.testing.expectEqual(@as(u32, 10), blocks[5].heading.source_line);

    try std.testing.expect(blocks[6] == .paragraph);
    const spans = try parseInlineSpans(arena.allocator(), blocks[6].paragraph.text);
    var has_kbd = false;
    var has_br = false;
    var link_count: usize = 0;
    var has_bi = false;
    var saw_entities = false;
    for (spans) |sp| {
        if (sp.style == .kbd and std.mem.eql(u8, sp.text, "Cmd+Shift+V")) has_kbd = true;
        if (sp.style == .line_break) has_br = true;
        if (sp.style == .link) link_count += 1;
        if (sp.style == .bold_italic and std.mem.eql(u8, sp.text, "bold italic")) has_bi = true;
        if (std.mem.indexOf(u8, sp.text, "—") != null and
            std.mem.indexOf(u8, sp.text, "→") != null and
            std.mem.indexOf(u8, sp.text, "©") != null)
        {
            saw_entities = true;
        }
    }
    try std.testing.expect(has_kbd);
    try std.testing.expect(has_br);
    try std.testing.expectEqual(@as(usize, 2), link_count);
    try std.testing.expect(has_bi);
    try std.testing.expect(saw_entities);

    const surface = try skia.Surface.initRasterN32Premul(640, 520);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    const win_r = Rect.xywh(0, 0, 640, 520);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 10, 10, false, false, false);
    const r_in = uic.markdownEx(md_doc, .{ .search_query = "Heading" });
    uic.endPass();

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 10, 10, false, false, false);
    const r_pt = uic.markdownEx(md_doc, .{ .search_query = "Heading" });
    uic.endPass();

    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expectEqual(@as(usize, 7), r_in.block_count);
    try std.testing.expectEqual(@as(usize, 7), r_pt.block_count);
}

test "markdown display math blocks, Mermaid code fence dispatch, search highlight, and wide table horizontal scroll" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const rich_md =
        \\$$
        \\x_0 + x_1 = \frac{a + b}{c} \\
        \\\forall n \in \mathbb{N}, \; n \ge 0
        \\$$
        \\
        \\\[
        \\E = mc^2
        \\\]
        \\
        \\```mermaid
        \\flowchart LR
        \\    A[Parse] --> B{Mermaid?}
        \\    B --> C[Render Skia]
        \\```
        \\
        \\```zig
        \\const highlight_target = 42;
        \\```
        \\
        \\| Col Alpha | Col Bravo | Col Charlie | Col Delta | Col Echo |
        \\| :--- | :---: | :--- | ---: | :--- |
        \\| alpha_wide_cell_value | bravo_wide_cell_value | charlie_wide_cell_value | 123456 | echo_wide_cell_value |
    ;

    const blocks = try parseBlocks(arena.allocator(), rich_md);
    try std.testing.expectEqual(@as(usize, 5), blocks.len);
    try std.testing.expect(blocks[0] == .math_block);
    try std.testing.expectEqual(@as(usize, 2), blocks[0].math_block.formatted_lines.len);
    try std.testing.expect(blocks[1] == .math_block);
    try std.testing.expectEqualStrings("E = mc²", blocks[1].math_block.formatted_lines[0]);
    try std.testing.expect(blocks[2] == .code_block);
    try std.testing.expectEqualStrings("mermaid", blocks[2].code_block.language);
    try std.testing.expect(blocks[4] == .table);

    const surface = try skia.Surface.initRasterN32Premul(360, 760);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 360.0, .height = 760.0 };
    pctx.bindHostStores(&store, &snap);

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
        .platform_ctx = &pctx,
    };
    defer uic.deinit();

    const win_r = Rect.xywh(0, 0, 360, 760);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 180, 620, false, false, false);
    _ = uic.markdownEx(rich_md, .{ .id_salt = "rich_test", .search_query = "highlight_target" });
    uic.endPass();

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 180, 620, false, false, false);
    _ = uic.markdownEx(rich_md, .{ .id_salt = "rich_test", .search_query = "highlight_target" });
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    // Scroll horizontally over a standalone overflowing wide table
    const wide_tbl_md =
        \\| Col Alpha | Col Bravo | Col Charlie | Col Delta | Col Echo |
        \\| :--- | :---: | :--- | ---: | :--- |
        \\| alpha_wide_cell_value | bravo_wide_cell_value | charlie_wide_cell_value | 123456 | echo_wide_cell_value |
    ;
    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 180, 28, false, false, false);
    uic.scroll_dx = -40.0;
    _ = uic.markdownEx(wide_tbl_md, .{ .id_salt = "wide_tbl_test" });
    uic.endPass();
    const tbl_scroll = uic.useState(CodeBlockScrollState, "wide_tbl_test_tbl_scroll_0", .{});
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), tbl_scroll.scroll_x, 0.5);

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 180, 28, false, false, false);
    _ = uic.markdownEx(wide_tbl_md, .{ .id_salt = "wide_tbl_test" });
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}

test "markdown toggleTaskListLineInBuffer and interactive task click + renderViewer 2-phase determinism" {
    const initial =
        \\# Task List
        \\
        \\- [ ] First task
        \\  * [x] Nested checked item
        \\- Plain bullet
    ;
    var buf = root.CodeEditorBuffer(1024).initFromSlice(initial);
    try std.testing.expect(toggleTaskListLineInBuffer(&buf, 3));
    try std.testing.expectEqualStrings(
        \\# Task List
        \\
        \\- [x] First task
        \\  * [x] Nested checked item
        \\- Plain bullet
    , buf.slice());

    try std.testing.expect(toggleTaskListLineInBuffer(&buf, 4));
    try std.testing.expectEqualStrings(
        \\# Task List
        \\
        \\- [x] First task
        \\  * [ ] Nested checked item
        \\- Plain bullet
    , buf.slice());

    // Non-task lines & out-of-range lines safely return false
    try std.testing.expect(!toggleTaskListLineInBuffer(&buf, 5));
    try std.testing.expect(!toggleTaskListLineInBuffer(&buf, 0));
    try std.testing.expect(!toggleTaskListLineInBuffer(&buf, 99));

    // Undo restores previous state
    try std.testing.expect(buf.undo());
    try std.testing.expectEqualStrings(
        \\# Task List
        \\
        \\- [x] First task
        \\  * [x] Nested checked item
        \\- Plain bullet
    , buf.slice());

    // Interactive checkbox click inside renderViewer + Outline + Zoom + Link pill determinism
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const viewer_doc =
        \\# Viewer Guide
        \\
        \\## Tasks
        \\
        \\- [ ] Clickable item with [Reference Link](https://ziglang.org)
        \\
        \\```mermaid
        \\sequenceDiagram
        \\    Alice->>Bob: Render check
        \\    Bob-->>Alice: OK
        \\```
    ;

    const surface = try skia.Surface.initRasterN32Premul(920, 620);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 920.0, .height = 620.0 };
    pctx.bindHostStores(&store, &snap);

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
        .platform_ctx = &pctx,
    };
    defer uic.deinit();

    var view_state = MarkdownViewState{
        .show_outline = true,
        .readable_width = true,
        .zoom = 1.15,
    };
    const v_opts = MarkdownViewerOptions{
        .title = "Viewer Guide",
        .is_bound = true,
        .src_cursor_line = 3,
        .src_line_count = 11,
    };
    const win_r = Rect.xywh(0, 0, 920, 620);

    // Pass with outline visible + zoomed 115%
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 400, 200, false, false, false);
    const v_in = uic.markdownViewer("test_md_viewer", 920, 620, viewer_doc, &view_state, v_opts);
    uic.endPass();

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 400, 200, false, false, false);
    const v_pt = uic.markdownViewer("test_md_viewer", 920, 620, viewer_doc, &view_state, v_opts);
    uic.endPass();

    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expectEqual(@as(usize, 4), v_in.block_count);
    try std.testing.expectEqual(@as(usize, 4), v_pt.block_count);

    // Toggle outline off, switch to full width, zoom to 80%, verify determinism again
    view_state.show_outline = false;
    view_state.readable_width = false;
    view_state.zoom = 0.80;

    _ = arena.reset(.retain_capacity);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 400, 200, false, false, false);
    _ = uic.markdownViewer("test_md_viewer", 920, 620, viewer_doc, &view_state, v_opts);
    uic.endPass();

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 400, 200, false, false, false);
    _ = uic.markdownViewer("test_md_viewer", 920, 620, viewer_doc, &view_state, v_opts);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
}
